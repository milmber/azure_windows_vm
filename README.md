# azure_windows_vm

## Deploy

Run `./deploy_vm_azure.sh` from any directory. The script requires the Azure CLI
and Python 3, signs in with `az login` if needed, and prompts for the resource
group, Azure region, RDP source IP/CIDR, Windows image, administrator username,
and password. The default image is Windows Server 2022 Datacenter Azure Edition;
the VM size is `Standard_B2s`, as configured in the ARM template.
The OS disk storage prompt offers `Standard_LRS`, `StandardSSD_LRS`, and
`Premium_LRS`, defaulting to `StandardSSD_LRS`.
The administrator password prompt defaults to generating a secure password;
the generated password is shown after successful deployment. Enter a password
instead to use your own (it must meet Azure's length and complexity requirements).

Keep `deploy_vm_azure.sh` and `azurevm-arm-template.json` together. The script
creates the resource group, deploys the template, and prints the VM's public IP.
Azure resource names use a `vm-` prefix with the region and a subscription-derived
unique suffix. The default Windows computer name is `azurevm`, and the default
resource group name is `rg-azurevm-<region>`.