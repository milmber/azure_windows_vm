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

read -r -p "Windows computer name [azurevm]: " vm_name
vm_name="${vm_name:-azurevm}"
if [[ ! "$vm_name" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,14}$ ]]; then
  echo "Windows computer name must be 1-15 characters, start with a letter or number, and contain only letters, numbers, or hyphens." >&2
  exit 1
fi

default_resource_group="rg-azurevm-${location}"
read -r -p "Resource group [$default_resource_group]: " resource_group
resource_group="${resource_group:-$default_resource_group}"
if [[ ${#resource_group} -gt 90 || ! "$resource_group" =~ ^[A-Za-z0-9_.()-]+$ || "$resource_group" == *"." ]]; then
  echo "Resource group name must be 1-90 characters, use only letters, numbers, underscores, periods, hyphens, or parentheses, and not end with a period." >&2
  exit 1
fi

read -r -p "Image publisher [MicrosoftWindowsServer]: " publisher
publisher="${publisher:-MicrosoftWindowsServer}"
read -r -p "Image offer [WindowsServer]: " offer
offer="${offer:-WindowsServer}"
read -r -p "Image SKU [2022-datacenter-azure-edition]: " sku
sku="${sku:-2022-datacenter-azure-edition}"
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
if (( generated_password )); then
  printf 'Administrator username: %s\nGenerated administrator password: %s\n' "$admin_username" "$admin_password"
fi
unset admin_password
