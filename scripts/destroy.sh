#!/usr/bin/env bash
# Tears sage down: deletes the deployment stack and everything it created, INCLUDING the storage account
# (saved conversations, scenarios, shares, advisor data are lost). The resource group is created and owned by the
# platform; remove apps/sage.yaml in the platform repo to delete it.
# Optional: AZ_SUBSCRIPTION (passed to every az call).
set -euo pipefail
cd "$(dirname "$0")/.."
SUB_ARGS=()
if [ -n "${AZ_SUBSCRIPTION:-}" ]; then SUB_ARGS=(--subscription "$AZ_SUBSCRIPTION"); fi
azs() { az "$@" "${SUB_ARGS[@]}"; }
req() { sed -n "s/^$1: *//p" .platform/request.yaml | head -1 | tr -d '"\r'; }
APP="$(req app)"; CLASS="$(req class)"
RG="rg-${APP}-${CLASS}"; STACK="stack-${APP}-${CLASS}"
azs stack group delete --name "$STACK" --resource-group "$RG" --action-on-unmanage deleteAll --yes
if [ "$(azs group show --name "$RG" --query tags.managedBy -o tsv 2>/dev/null)" = "opentofu" ]; then
  echo "$RG is managed by the platform repo; remove apps/$APP.yaml there to delete it."
else
  azs group delete --name "$RG" --yes
fi
