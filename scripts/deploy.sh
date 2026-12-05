#!/usr/bin/env bash
# Deploys sage as a deployment stack: builds two images (api + web) in the shared registry, then deploys infra/main.bicep.
#
# Needs: `az login`, and these platform values:
#   PLATFORM_ACR, PLATFORM_ACR_RESOURCE_GROUP, PLATFORM_CONTAINER_APP_ENV_ID
# Optional: AZ_SUBSCRIPTION (subscription id passed to every az call; the active subscription is never changed),
#   IMAGE_TAG (skip the git-based tag), SKIP_BUILD=1 (reuse images already in the registry for IMAGE_TAG),
#   FOUNDRY_ACCOUNT_NAME, FOUNDRY_RESOURCE_GROUP, FOUNDRY_PROJECT_NAME, MODEL_DEPLOYMENT_NAME (bicep defaults otherwise).
#
# The frontend bakes the backend URL in at build time. The backend FQDN is predictable
# (<app name>.<environment default domain>), so it is computed here before the frontend image is built.
# This app generates no secrets, so redeploys never rotate anything.
set -euo pipefail
cd "$(dirname "$0")/.."

SUB_ARGS=()
if [ -n "${AZ_SUBSCRIPTION:-}" ]; then SUB_ARGS=(--subscription "$AZ_SUBSCRIPTION"); fi
azs() { az "$@" "${SUB_ARGS[@]}"; }

req() { sed -n "s/^$1: *//p" .platform/request.yaml | head -1 | tr -d '"\r'; }
APP="$(req app)"; CLASS="$(req class)"; OWNER="$(req owner)"; LOCATION="${LOCATION:-$(req location)}"
if [ "$CLASS" = "run" ]; then LIFECYCLE="$(req review_on)"; else LIFECYCLE="$(req expires_on)"; fi
RG="rg-${APP}-${CLASS}"; STACK="stack-${APP}-${CLASS}"

for v in PLATFORM_ACR PLATFORM_ACR_RESOURCE_GROUP PLATFORM_CONTAINER_APP_ENV_ID; do
  [ -n "${!v:-}" ] || { echo "missing $v" >&2; exit 1; }
done
[ -n "$LIFECYCLE" ] || { echo "review_on/expires_on is missing from .platform/request.yaml" >&2; exit 1; }

# The platform creates this group when the request is merged. Create it here only when it is missing.
if [ "$(azs group exists --name "$RG")" != "true" ]; then
  azs group create --name "$RG" --location "$LOCATION" --output none \
    --tags app="$APP" class="$CLASS" owner="$OWNER" managedBy=bicep SecurityControl=Ignore
fi

DOMAIN="$(azs resource show --ids "$PLATFORM_CONTAINER_APP_ENV_ID" --query properties.defaultDomain -o tsv | tr -d '\r')"
[ -n "$DOMAIN" ] || { echo "could not read the environment default domain" >&2; exit 1; }
API_FQDN="ca-${APP}-api.${DOMAIN}"

TAG="${IMAGE_TAG:-$(git rev-parse --short HEAD 2>/dev/null || date -u +%Y%m%d%H%M%S)}"
API_IMAGE="$PLATFORM_ACR.azurecr.io/$APP-api:$TAG"
WEB_IMAGE="$PLATFORM_ACR.azurecr.io/$APP-web:$TAG"

# Builds one image in the registry. Logs are not streamed: the Azure CLI on Windows crashes on the unicode
# characters in Next.js build output (cp1252), so we queue the build and poll the run instead.
acr_build() {
  local image="$1"; shift
  local out run_id status
  out="$(azs acr build --registry "$PLATFORM_ACR" --image "$image" --no-logs "$@" 2>&1)"
  run_id="$(echo "$out" | sed -n 's/.*Queued a build with ID: *\([A-Za-z0-9]*\).*/\1/p' | head -1)"
  [ -n "$run_id" ] || { echo "$out" >&2; echo "could not queue the build of $image" >&2; exit 1; }
  echo "building $image (run $run_id)"
  for _ in $(seq 1 90); do
    status="$(azs acr task show-run --registry "$PLATFORM_ACR" --run-id "$run_id" --query status -o tsv | tr -d '\r')"
    case "$status" in
      Succeeded) echo "built $image"; return 0 ;;
      Failed|Canceled|Error|Timeout) echo "build of $image ended with $status (az acr task logs --registry $PLATFORM_ACR --run-id $run_id)" >&2; exit 1 ;;
    esac
    sleep 10
  done
  echo "timed out waiting for build $run_id" >&2; exit 1
}

if [ -z "${SKIP_BUILD:-}" ]; then
  acr_build "$APP-api:$TAG" ./backend
  acr_build "$APP-web:$TAG" --build-arg "NEXT_PUBLIC_API_URL=https://$API_FQDN" .
fi

EXTRA=()
[ -z "${FOUNDRY_ACCOUNT_NAME:-}" ] || EXTRA+=(foundryAccountName="$FOUNDRY_ACCOUNT_NAME")
[ -z "${FOUNDRY_RESOURCE_GROUP:-}" ] || EXTRA+=(foundryResourceGroup="$FOUNDRY_RESOURCE_GROUP")
[ -z "${FOUNDRY_PROJECT_NAME:-}" ] || EXTRA+=(foundryProjectName="$FOUNDRY_PROJECT_NAME")
[ -z "${MODEL_DEPLOYMENT_NAME:-}" ] || EXTRA+=(modelDeploymentName="$MODEL_DEPLOYMENT_NAME")

azs stack group create --name "$STACK" --resource-group "$RG" \
  --template-file infra/main.bicep \
  --parameters owner="$OWNER" lifecycleDate="$LIFECYCLE" webImage="$WEB_IMAGE" apiImage="$API_IMAGE" \
    acrName="$PLATFORM_ACR" acrResourceGroup="$PLATFORM_ACR_RESOURCE_GROUP" \
    containerAppEnvironmentId="$PLATFORM_CONTAINER_APP_ENV_ID" environmentDefaultDomain="$DOMAIN" \
    budgetContactEmail="$OWNER" "${EXTRA[@]}" \
  --action-on-unmanage deleteAll --deny-settings-mode none --yes --output none

echo "web: $(azs stack group show --name "$STACK" --resource-group "$RG" --query 'outputs.webUrl.value' -o tsv)"
echo "api: $(azs stack group show --name "$STACK" --resource-group "$RG" --query 'outputs.apiUrl.value' -o tsv)"
