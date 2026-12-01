# azure_windows_vm

## Deploy

Run `./deploy_vm_azure.sh` from any directory. The script requires the Azure CLI
and Python 3, signs in with `az login` if needed, and prompts for the resource
group, Azure region, RDP source IP/CIDR, Windows image, administrator username,
and password. Defaults are Windows Server 2022 Datacenter Azure Edition,
`Standard_B2s`, and `StandardSSD_LRS` for the OS disk. Other disk options are
`Standard_LRS` and `Premium_LRS`.

The password prompt defaults to generating a secure password. The script shows
the generated password after successful deployment; alternatively, enter your
own password, which must meet Azure's length and complexity requirements.

## Idle shutdown

The deployment asks whether to deploy the periodic idle-shutdown Azure Function;
the default is **yes**. Choose **no** to skip the Function and its supporting
resources.

When enabled, the Function checks the VM every five minutes. It uses Windows
interactive-session idle time and deallocates the VM when all active sessions
have been idle for at least 30 minutes. It also deallocates after 30 minutes
without active sessions or when the guest agent cannot respond to its check.
VMs Azure reports as stopped, hibernated, or suspended are deallocated on the
next check. Deallocation stops compute charges, but attached disks and other
resources may continue to incur charges.

The Function runs with a system-assigned identity granted `Virtual Machine
Contributor` access scoped to this VM. It uses its Function storage account to
persist idle-check timing between invocations. The Function App and storage
account may incur additional Azure charges. Windows sleep itself is not exposed
as a reliable Azure power state; an unresponsive guest agent is treated as
unavailable only after the 30-minute threshold.

Keep `deploy_vm_azure.sh` and `azurevm-arm-template.json` together. The script
creates the resource group, deploys the template, and prints the VM's public IP.
Azure resource names use a `vm-` prefix with the region and a subscription-derived
unique suffix. The default Windows computer name is `azurevm`, and the default
resource group name is `rg-azurevm-<region>`.