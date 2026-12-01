#!/usr/bin/env bash

set -eo pipefail

if ! command -v az >/dev/null 2>&1; then
  echo "Azure CLI ('az') is required. Install it from https://aka.ms/InstallAzureCLI." >&2
  exit 1
fi

if ! az account show --only-show-errors >/dev/null 2>&1; then
  echo "You are not signed in to Azure. Starting 'az login'..."
  az login --only-show-errors
fi

template_file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/azurevm-arm-template.json"
if [[ ! -f "$template_file" ]]; then
  echo "ARM template not found: $template_file" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "Python 3 is required to format Azure VM size availability results." >&2
  exit 1
fi

detected_ip=""
if command -v curl >/dev/null 2>&1; then
  detected_ip="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
fi

is_ipv4_cidr() {
  local input="$1"
  local address="$input"
  local prefix=""
  local octet
  local -a octets

  if [[ "$input" == */* ]]; then
    [[ "$input" != */*/* ]] || return 1
    address="${input%%/*}"
    prefix="${input#*/}"
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
    (( 10#$prefix <= 32 )) || return 1
  fi

  [[ "$address" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

if [[ -n "$detected_ip" ]] && ! is_ipv4_cidr "$detected_ip"; then
  detected_ip=""
fi
if [[ -z "$detected_ip" ]]; then
  echo "Could not automatically detect your public IPv4 address; enter it manually."
fi

while :; do
  if [[ -n "$detected_ip" ]]; then
    read -r -p "RDP source IPv4 address or CIDR [$detected_ip]: " source_ip
    source_ip="${source_ip:-$detected_ip}"
  else
    read -r -p "RDP source IPv4 address or CIDR: " source_ip
  fi

  if is_ipv4_cidr "$source_ip"; then
    break
  fi
  echo "Enter a valid IPv4 address, optionally followed by a CIDR prefix (for example, 203.0.113.10/32)." >&2
done

if [[ "$source_ip" != */* ]]; then
  source_ip="$source_ip/32"
fi

locations="$(az account list-locations \
  --query "[?metadata.regionType=='Physical'].name" \
  --output tsv \
  --only-show-errors)"
if [[ -z "$locations" ]]; then
  echo "Azure returned no available regions for this account." >&2
  exit 1
fi

printf 'Available Azure regions:\n%s\n' "$locations"
while :; do
  read -r -p "Azure region: " location
  if grep -Fxq -- "$location" <<< "$locations"; then
    break
  fi
  echo "Choose one of the region names listed above." >&2
done

echo "Checking available VM sizes in '$location'..."
vm_sku_json="$(az vm list-skus \
  --location "$location" \
  --resource-type virtualMachines \
  --query "[?starts_with(name, 'Standard_')].[name, restrictions, capabilities]" \
  --output json \
  --only-show-errors)"
vm_sku_rows="$(python3 -c '
import json
import sys

location = sys.argv[1].lower()
rows = json.load(sys.stdin)
available = []
for name, restrictions, capabilities in rows:
    is_restricted = False
    for restriction in restrictions or []:
        if restriction.get("type") != "Location":
            continue
        info = restriction.get("restrictionInfo") or {}
        restricted_locations = {
            value.lower()
            for value in (restriction.get("values") or []) + (info.get("locations") or [])
        }
        if location in restricted_locations:
            is_restricted = True
            break
    if is_restricted:
        continue

    capability_values = {
        capability.get("name"): capability.get("value")
        for capability in capabilities or []
    }
    vcpus = capability_values.get("vCPUs", "?")
    memory = capability_values.get("MemoryGB", "?")
    available.append((name, vcpus, memory))

for name, vcpus, memory in sorted(available):
    print(f"{name}\t{vcpus}\t{memory}")
' "$location" <<< "$vm_sku_json")"
available_vm_sizes=()
default_vm_size="Standard_B2s_v2"
default_vm_size_available=0
printf 'Available VM sizes in %s:\n' "$location"
while IFS=$'\t' read -r size vcpus memory; do
  [[ -n "$size" ]] || continue
  printf '  %-28s %3s vCPU  %s GiB RAM\n' "$size" "$vcpus" "$memory"
  available_vm_sizes+=("$size")
  if [[ "$size" == "$default_vm_size" ]]; then
    default_vm_size_available=1
  fi
done <<< "$vm_sku_rows"
if (( ${#available_vm_sizes[@]} == 0 )); then
  echo "Azure returned no available Standard VM sizes in '$location'." >&2
  exit 1
fi
if (( default_vm_size_available == 0 )); then
  echo "$default_vm_size is not available in '$location'; defaulting to '${available_vm_sizes[0]}'." >&2
  default_vm_size="${available_vm_sizes[0]}"
fi
while :; do
  read -r -p "VM size [$default_vm_size]: " vm_size
  vm_size="${vm_size:-$default_vm_size}"
  for available_size in "${available_vm_sizes[@]}"; do
    if [[ "$vm_size" == "$available_size" ]]; then
      break 2
    fi
  done
  echo "Choose one of the available VM sizes listed above." >&2
done

read -r -p "Windows computer name [azurevm]: " vm_name
vm_name="${vm_name:-azurevm}"
if [[ ! "$vm_name" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,14}$ ]]; then
  echo "Windows computer name must be 1-15 characters, start with a letter or number, and contain only letters, numbers, or hyphens." >&2
  exit 1
fi

while :; do
  read -r -p "Deploy the periodic idle-shutdown Azure Function? [Y/n]: " deploy_idle_function
  case "$deploy_idle_function" in
    ""|y|Y|yes|YES|Yes)
      deploy_idle_function=1
      break
      ;;
    n|N|no|NO|No)
      deploy_idle_function=0
      break
      ;;
    *)
      echo "Enter yes or no." >&2
      ;;
  esac
done
function_source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/azure_function"
if (( deploy_idle_function )) &&
  [[ ! -f "$function_source_dir/function_app.py" ||
    ! -f "$function_source_dir/host.json" ||
    ! -f "$function_source_dir/requirements.txt" ]]; then
  echo "Azure Function source files are missing from: $function_source_dir" >&2
  exit 1
fi

default_resource_group="rg-azurevm-${location}"
read -r -p "Resource group [$default_resource_group]: " resource_group
resource_group="${resource_group:-$default_resource_group}"
resource_group="$(printf '%s' "$resource_group" | tr '[:upper:]' '[:lower:]')"
if [[ ${#resource_group} -gt 90 || ! "$resource_group" =~ ^[A-Za-z0-9_.()-]+$ || "$resource_group" == *"." ]]; then
  echo "Resource group name must be 1-90 characters, use only letters, numbers, underscores, periods, hyphens, or parentheses, and not end with a period." >&2
  exit 1
fi

all_image_publishers="$(az vm image list-publishers \
  --location "$location" \
  --query "[].name" \
  --output tsv \
  --only-show-errors)"
image_publishers="$(python3 -c '
import sys

for publisher in sys.stdin:
    publisher = publisher.rstrip("\r\n")
    if "windows" in publisher.casefold():
        print(publisher)
' <<< "$all_image_publishers")"
if [[ -z "$image_publishers" ]]; then
  echo "Azure returned no Windows image publishers for '$location'." >&2
  exit 1
fi
printf 'Available Windows image publishers in %s:\n%s\n' "$location" "$image_publishers"
default_image_publisher="MicrosoftWindowsDesktop"
if ! grep -Fxq -- "$default_image_publisher" <<< "$image_publishers"; then
  default_image_publisher="${image_publishers%%$'\n'*}"
  echo "MicrosoftWindowsDesktop is not available in this region; defaulting to '$default_image_publisher'."
fi
while :; do
  read -r -p "Image publisher [$default_image_publisher]: " publisher
  publisher="${publisher:-$default_image_publisher}"
  if grep -Fxq -- "$publisher" <<< "$image_publishers"; then
    break
  fi
  echo "Choose one of the Windows image publishers listed above." >&2
done

image_offers="$(az vm image list-offers \
  --location "$location" \
  --publisher "$publisher" \
  --query "[].name" \
  --output tsv \
  --only-show-errors)"
if [[ -z "$image_offers" ]]; then
  echo "Azure returned no image offers for publisher '$publisher' in '$location'." >&2
  exit 1
fi
printf 'Available image offers for %s in %s:\n%s\n' "$publisher" "$location" "$image_offers"
default_image_offer="windows-11"
if ! grep -Fxq -- "$default_image_offer" <<< "$image_offers"; then
  default_image_offer="${image_offers%%$'\n'*}"
  echo "windows-11 is not available for this publisher; defaulting to '$default_image_offer'."
fi
while :; do
  read -r -p "Image offer [$default_image_offer]: " offer
  offer="${offer:-$default_image_offer}"
  if grep -Fxq -- "$offer" <<< "$image_offers"; then
    break
  fi
  echo "Choose one of the image offers listed above." >&2
done

image_skus="$(az vm image list-skus \
  --location "$location" \
  --publisher "$publisher" \
  --offer "$offer" \
  --query "[].name" \
  --output tsv \
  --only-show-errors)"
if [[ -z "$image_skus" ]]; then
  echo "Azure returned no image SKUs for publisher '$publisher' and offer '$offer' in '$location'." >&2
  exit 1
fi
printf 'Available image SKUs in %s:\n%s\n' "$location" "$image_skus"
default_image_sku="win11-26h2-pro"
if ! grep -Fxq -- "$default_image_sku" <<< "$image_skus"; then
  default_image_sku="${image_skus%%$'\n'*}"
  echo "The usual Windows Server SKU is not available in this region; defaulting to '$default_image_sku'."
fi
while :; do
  read -r -p "Image SKU [$default_image_sku]: " sku
  sku="${sku:-$default_image_sku}"
  if grep -Fxq -- "$sku" <<< "$image_skus"; then
    break
  fi
  echo "Choose one of the image SKUs listed above." >&2
done
storage_account_types=("Standard_LRS" "StandardSSD_LRS" "Premium_LRS")
printf 'OS disk storage options: %s\n' "${storage_account_types[*]}"
while :; do
  read -r -p "OS disk storage account type [StandardSSD_LRS]: " storage_account_type
  storage_account_type="${storage_account_type:-StandardSSD_LRS}"
  for option in "${storage_account_types[@]}"; do
    if [[ "$storage_account_type" == "$option" ]]; then
      break 2
    fi
  done
  echo "Choose one of the listed OS disk storage account types." >&2
done
read -r -p "Administrator username [azureuser]: " admin_username
admin_username="${admin_username:-azureuser}"
if [[ ! "$admin_username" =~ ^[A-Za-z][A-Za-z0-9._-]{0,19}$ ]]; then
  echo "Administrator username must start with a letter and contain 1-20 letters, numbers, periods, underscores, or hyphens." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Python 3 is required to safely write the temporary deployment parameters file." >&2
  exit 1
fi

generate_password() {
  python3 - <<'PY'
import secrets
import string

groups = (
    string.ascii_lowercase,
    string.ascii_uppercase,
    string.digits,
    "!@#$%^&*()-_=+[]{}:,.?",
)
password = [secrets.choice(group) for group in groups]
alphabet = "".join(groups)
password.extend(secrets.choice(alphabet) for _ in range(20))
secrets.SystemRandom().shuffle(password)
print("".join(password))
PY
}

read -r -s -p "Administrator password [press Enter to generate]: " admin_password
printf '\n'
generated_password=0
if [[ -z "$admin_password" ]]; then
  admin_password="$(generate_password)"
  generated_password=1
else
  while :; do
    if (( ${#admin_password} < 12 || ${#admin_password} > 123 )); then
      echo "Password must be 12-123 characters long." >&2
    else
      password_types=0
      [[ "$admin_password" =~ [a-z] ]] && ((password_types += 1)) || true
      [[ "$admin_password" =~ [A-Z] ]] && ((password_types += 1)) || true
      [[ "$admin_password" =~ [0-9] ]] && ((password_types += 1)) || true
      [[ "$admin_password" =~ [^A-Za-z0-9] ]] && ((password_types += 1)) || true
      if (( password_types >= 3 )); then
        break
      fi
      echo "Password must include at least 3 of lowercase, uppercase, numeric, and special characters." >&2
    fi

    read -r -s -p "Administrator password [press Enter to generate]: " admin_password
    printf '\n'
    if [[ -z "$admin_password" ]]; then
      admin_password="$(generate_password)"
      generated_password=1
      break
    fi
  done

  if (( generated_password == 0 )); then
    read -r -s -p "Confirm administrator password: " admin_password_confirm
    printf '\n'
    if [[ "$admin_password" != "$admin_password_confirm" ]]; then
      echo "Passwords do not match." >&2
      exit 1
    fi
    unset admin_password_confirm
  fi
fi

parameters_file="$(mktemp)"
trap 'rm -f -- "$parameters_file"' EXIT
umask 077
ALLOWED_SOURCE_IP="$source_ip" \
VM_NAME="$vm_name" \
PUBLISHER="$publisher" \
OFFER="$offer" \
SKU="$sku" \
STORAGE_ACCOUNT_TYPE="$storage_account_type" \
ADMIN_USERNAME="$admin_username" \
ADMIN_PASSWORD="$admin_password" \
LOCATION="$location" \
VM_SIZE="$vm_size" \
python3 - "$parameters_file" <<'PY'
import json
import os
import sys

values = {
    "allowedSourceIp": os.environ["ALLOWED_SOURCE_IP"],
    "vmName": os.environ["VM_NAME"],
    "publisher": os.environ["PUBLISHER"],
    "offer": os.environ["OFFER"],
    "sku": os.environ["SKU"],
    "storageAccountType": os.environ["STORAGE_ACCOUNT_TYPE"],
    "adminUsername": os.environ["ADMIN_USERNAME"],
    "adminPassword": os.environ["ADMIN_PASSWORD"],
    "location": os.environ["LOCATION"],
    "vmSize": os.environ["VM_SIZE"],
}
parameters = {
    "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
    "contentVersion": "1.0.0.0",
    "parameters": {name: {"value": value} for name, value in values.items()},
}
with open(sys.argv[1], "w", encoding="utf-8") as parameter_file:
    json.dump(parameters, parameter_file)
PY

az group create \
  --name "$resource_group" \
  --location "$location" \
  --output none \
  --only-show-errors

deployment_name="azurevm-$(date -u +%Y%m%d%H%M%S)"
echo "Deploying VM '$vm_name' to resource group '$resource_group' in '$location'..."
public_ip="$(az deployment group create \
  --name "$deployment_name" \
  --resource-group "$resource_group" \
  --template-file "$template_file" \
  --parameters "@$parameters_file" \
  --query "properties.outputs.publicIpAddress.value" \
  --output tsv \
  --only-show-errors)"
printf 'VM public IP: %s\n' "$public_ip"
vm_resource_name="$(az deployment group show \
  --name "$deployment_name" \
  --resource-group "$resource_group" \
  --query "properties.outputs.vmResourceName.value" \
  --output tsv \
  --only-show-errors)"
if (( generated_password )); then
  printf 'Administrator username: %s\nGenerated administrator password: %s\n' "$admin_username" "$admin_password"
fi
unset admin_password

if (( deploy_idle_function )); then
  function_suffix="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
  function_app_name="func-azurevm-${function_suffix}"
  function_storage_name="stazurevm${function_suffix}"
  subscription_id="$(az account show --query id --output tsv --only-show-errors)"
  vm_resource_id="$(az vm show \
    --resource-group "$resource_group" \
    --name "$vm_resource_name" \
    --query id \
    --output tsv \
    --only-show-errors)"

  echo "Creating storage account '$function_storage_name' for the idle-shutdown function..."
  az storage account create \
    --name "$function_storage_name" \
    --resource-group "$resource_group" \
    --location "$location" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --min-tls-version TLS1_2 \
    --allow-blob-public-access false \
    --output none \
    --only-show-errors

  echo "Creating idle-shutdown Function App '$function_app_name'..."
  az functionapp create \
    --name "$function_app_name" \
    --resource-group "$resource_group" \
    --consumption-plan-location "$location" \
    --runtime python \
    --runtime-version 3.11 \
    --functions-version 4 \
    --storage-account "$function_storage_name" \
    --os-type Linux \
    --output none \
    --only-show-errors

  az functionapp identity assign \
    --name "$function_app_name" \
    --resource-group "$resource_group" \
    --output none \
    --only-show-errors

  function_principal_id="$(az functionapp identity show \
    --name "$function_app_name" \
    --resource-group "$resource_group" \
    --query principalId \
    --output tsv \
    --only-show-errors)"
  az role assignment create \
    --assignee-object-id "$function_principal_id" \
    --assignee-principal-type ServicePrincipal \
    --role "Virtual Machine Contributor" \
    --scope "$vm_resource_id" \
    --output none \
    --only-show-errors

  az functionapp config appsettings set \
    --name "$function_app_name" \
    --resource-group "$resource_group" \
    --settings \
      "VM_SUBSCRIPTION_ID=$subscription_id" \
      "VM_RESOURCE_GROUP=$resource_group" \
      "VM_NAME=$vm_resource_name" \
      "VM_IDLE_THRESHOLD_MINUTES=30" \
      "FUNCTIONS_WORKER_RUNTIME=python" \
      "FUNCTIONS_EXTENSION_VERSION=~4" \
      "SCM_DO_BUILD_DURING_DEPLOYMENT=true" \
      "ENABLE_ORYX_BUILD=true" \
    --output none \
    --only-show-errors

  function_package_file="$(python3 -c 'import tempfile; print(tempfile.mkstemp(suffix=".zip")[1])')"
  trap 'rm -f -- "$parameters_file" "$function_package_file"' EXIT
  python3 - "$function_source_dir" "$function_package_file" <<'PY'
import pathlib
import sys
import zipfile

source_dir = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as package:
    for name in ("function_app.py", "host.json", "requirements.txt"):
        package.write(source_dir / name, arcname=name)
PY
  az functionapp deployment source config-zip \
    --name "$function_app_name" \
    --resource-group "$resource_group" \
    --src "$function_package_file" \
    --build-remote true \
    --only-show-errors
  echo "Idle-shutdown function enabled: checks every 5 minutes and deallocates after 30 minutes idle."
  echo "Function App: $function_app_name"
fi
