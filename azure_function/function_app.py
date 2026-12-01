import json
import logging
import os
import re
from datetime import datetime, timedelta, timezone

import azure.functions as func
from azure.core.exceptions import ResourceExistsError, ResourceNotFoundError
from azure.identity import DefaultAzureCredential
from azure.mgmt.compute import ComputeManagementClient
from azure.mgmt.compute.models import RunCommandInput
from azure.storage.blob import BlobServiceClient


app = func.FunctionApp()
STATE_CONTAINER = "vm-idle-state"
STATE_BLOB = "idle-state.json"
IDLE_CHECK_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
$idleThresholdMinutes = __IDLE_THRESHOLD_MINUTES__
$rows = @(& "$env:SystemRoot\System32\quser.exe" 2>$null)
if ($LASTEXITCODE -ne 0 -or $rows.Count -le 1) {
    Write-Output 'IDLE_STATUS=no-active-sessions'
    exit 0
}

$activeIdleMinutes = @()
foreach ($row in ($rows | Select-Object -Skip 1)) {
    $fields = ($row.Trim() -replace '^\s*>', '') -split '\s+'
    $stateIndex = -1
    for ($i = 0; $i -lt $fields.Count; $i++) {
        if ($fields[$i] -ieq 'Active') {
            $stateIndex = $i
            break
        }
    }
    if ($stateIndex -lt 0 -or $stateIndex + 1 -ge $fields.Count) {
        continue
    }

    $idleText = $fields[$stateIndex + 1]
    if ($idleText -eq 'none' -or $idleText -eq '.') {
        $minutes = 0
    } else {
        $match = [regex]::Match($idleText, '^(?:(?<days>\d+)\+)?(?:(?<hours>\d+):)?(?<minutes>\d+)$')
        if (-not $match.Success) {
            throw "Could not parse session idle time: $idleText"
        }
        $minutes = 0
        if ($match.Groups['days'].Success) {
            $minutes += [int]$match.Groups['days'].Value * 1440
        }
        if ($match.Groups['hours'].Success) {
            $minutes += [int]$match.Groups['hours'].Value * 60
        }
        $minutes += [int]$match.Groups['minutes'].Value
    }
    $activeIdleMinutes += $minutes
}

if ($activeIdleMinutes.Count -eq 0) {
    Write-Output 'IDLE_STATUS=no-active-sessions'
} elseif (($activeIdleMinutes | Measure-Object -Minimum).Minimum -ge $idleThresholdMinutes) {
    Write-Output 'IDLE_STATUS=idle'
} else {
    Write-Output 'IDLE_STATUS=active'
}
"""


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _state_blob():
    connection_string = os.environ["AzureWebJobsStorage"]
    service = BlobServiceClient.from_connection_string(connection_string)
    container = service.get_container_client(STATE_CONTAINER)
    try:
        container.create_container()
    except ResourceExistsError:
        pass
    return service, container.get_blob_client(STATE_BLOB)


def _load_state(blob) -> dict:
    try:
        return json.loads(blob.download_blob().readall())
    except ResourceNotFoundError:
        return {}


def _save_state(blob, state: dict) -> None:
    blob.upload_blob(json.dumps(state), overwrite=True)


def _idle_timeout_elapsed(state: dict, key: str, now: datetime, threshold: timedelta) -> bool:
    started_at = state.get(key)
    if not started_at:
        state[key] = now.isoformat()
        return False
    started = datetime.fromisoformat(started_at)
    if started.tzinfo is None:
        started = started.replace(tzinfo=timezone.utc)
    return now - started >= threshold


def _deallocate(client: ComputeManagementClient, resource_group: str, vm_name: str) -> None:
    logging.warning("Deallocating idle VM %s/%s", resource_group, vm_name)
    client.virtual_machines.begin_deallocate(resource_group, vm_name).result()


def _run_guest_idle_check(
    client: ComputeManagementClient,
    resource_group: str,
    vm_name: str,
    idle_threshold_minutes: int,
) -> str:
    idle_script = IDLE_CHECK_SCRIPT.replace(
        "__IDLE_THRESHOLD_MINUTES__", str(idle_threshold_minutes)
    )
    result = client.virtual_machines.begin_run_command(
        resource_group,
        vm_name,
        RunCommandInput(command_id="RunPowerShellScript", script=[idle_script]),
    ).result()
    output = "\n".join(item.message or "" for item in (result.value or []))
    match = re.search(
        r"IDLE_STATUS=(idle|active|no-active-sessions)", output, re.IGNORECASE
    )
    if not match:
        raise RuntimeError(f"Windows idle check returned no status marker: {output}")
    return match.group(1).lower()


@app.timer_trigger(
    schedule="0 */5 * * * *",
    arg_name="timer",
    run_on_startup=False,
    use_monitor=True,
)
def manage_vm_idle(timer: func.TimerRequest) -> None:
    if timer.past_due:
        logging.warning("Idle-shutdown timer invocation is past due")

    subscription_id = os.environ["VM_SUBSCRIPTION_ID"]
    resource_group = os.environ["VM_RESOURCE_GROUP"]
    vm_name = os.environ["VM_NAME"]
    threshold = timedelta(
        minutes=int(os.environ.get("VM_IDLE_THRESHOLD_MINUTES", "30"))
    )
    credential = DefaultAzureCredential()
    client = ComputeManagementClient(credential, subscription_id)
    storage_service = None

    try:
        storage_service, state_blob = _state_blob()
        state = _load_state(state_blob)
        now = _utc_now()
        instance_view = client.virtual_machines.instance_view(resource_group, vm_name)
        power_states = [
            status.code.lower()
            for status in (instance_view.statuses or [])
            if status.code and status.code.lower().startswith("powerstate/")
        ]
        power_state = power_states[-1] if power_states else ""

        if power_state == "powerstate/deallocated":
            logging.info("VM %s/%s is already deallocated", resource_group, vm_name)
            _save_state(state_blob, {})
            return
        if power_state in (
            "powerstate/stopped",
            "powerstate/hibernated",
            "powerstate/suspended",
        ):
            _deallocate(client, resource_group, vm_name)
            _save_state(state_blob, {})
            return
        if power_state != "powerstate/running":
            logging.warning(
                "VM %s/%s is in unhandled power state %s; leaving it unchanged",
                resource_group,
                vm_name,
                power_state or "unknown",
            )
            return

        try:
            idle_status = _run_guest_idle_check(
                client,
                resource_group,
                vm_name,
                int(threshold.total_seconds() // 60),
            )
        except Exception:
            logging.exception(
                "Unable to read Windows interactive-session activity for %s/%s",
                resource_group,
                vm_name,
            )
            if _idle_timeout_elapsed(state, "guest_unresponsive_since", now, threshold):
                _deallocate(client, resource_group, vm_name)
                state = {}
            _save_state(state_blob, state)
            return

        state.pop("guest_unresponsive_since", None)
        if idle_status == "idle":
            _deallocate(client, resource_group, vm_name)
            state = {}
        elif idle_status == "active":
            logging.info(
                "VM %s/%s has an active interactive session within the idle threshold",
                resource_group,
                vm_name,
            )
            state = {}
        elif _idle_timeout_elapsed(state, "no_active_sessions_since", now, threshold):
            _deallocate(client, resource_group, vm_name)
            state = {}

        _save_state(state_blob, state)
    finally:
        if storage_service is not None:
            storage_service.close()
        client.close()
        credential.close()
