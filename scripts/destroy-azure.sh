#!/usr/bin/env bash
set -euo pipefail

# Deletes all Azure resources created by scripts/deploy-azure.sh by removing the resource group.
# Usage:
#   ./scripts/destroy-azure.sh
#   RG=my-resource-group ./scripts/destroy-azure.sh
#   CONFIRM_DELETE=1 ./scripts/destroy-azure.sh

if [[ "${DEBUG:-0}" == "1" ]]; then
  set -x
fi

RG="${RG:-${RESOURCE_GROUP:-ling-lab-rg}}"
WAIT="${WAIT:-0}"

log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: Missing command: $1"; exit 1; }; }

require_cmd az

if ! az account show >/dev/null 2>&1; then
  echo "Please run: az login"
  exit 1
fi

if ! az group show --name "$RG" >/dev/null 2>&1; then
  log "Resource group $RG does not exist; nothing to delete"
  exit 0
fi

if [[ "${CONFIRM_DELETE:-0}" != "1" ]]; then
  echo "This will delete the entire Azure resource group: $RG"
  echo "Run with CONFIRM_DELETE=1 to confirm:"
  echo "  CONFIRM_DELETE=1 ./scripts/destroy-azure.sh"
  exit 1
fi

log "Deleting resource group: $RG"
if [[ "$WAIT" == "1" ]]; then
  az group delete --name "$RG" --yes
else
  az group delete --name "$RG" --yes --no-wait
  log "Deletion started. Check status with: az group exists --name $RG"
fi
