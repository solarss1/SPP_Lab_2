#!/usr/bin/env bash
set -euo pipefail

# Automated Azure deployment for the Linguistic Lab NLP API.
# Inspired by a VM-style deployment script: defensive checks, provider registration,
# idempotent resource creation, diagnostics, and clear final instructions.
#
# Usage:
#   az login
#   ./scripts/deploy-azure.sh
#
# Optional debug mode:
#   DEBUG=1 ./scripts/deploy-azure.sh
#
# Common overrides:
#   RG=ling-lab-rg REGION=westeurope SKU=B2 ./scripts/deploy-azure.sh
#   DEPLOY_TARGET=containerapps CPU=1 MEMORY=2Gi MIN_REPLICAS=0 MAX_REPLICAS=1 ./scripts/deploy-azure.sh
#   RESOURCE_GROUP=ling-lab-rg LOCATION=westeurope APP_NAME=my-ling-api ./scripts/deploy-azure.sh
#
# Build modes:
#   BUILD_MODE=auto  # default: try ACR Tasks first, fallback to local Docker build + push
#   BUILD_MODE=local # always build locally and push to ACR
#   BUILD_MODE=acr   # only use az acr build

if [[ "${DEBUG:-0}" == "1" ]]; then
  set -x
fi

# Support both the concise variable names from the provided example and the
# more descriptive names from the previous version of this project.
RG="${RG:-${RESOURCE_GROUP:-ling-lab-rg}}"
LOCATION="${LOCATION:-${REGION:-westeurope}}"
PLAN_NAME="${PLAN_NAME:-ling-lab-plan}"
ACR_SKU="${ACR_SKU:-Basic}"
SKU="${SKU:-B2}"
IMAGE_TAG="${IMAGE_TAG:-v1}"
IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-ling-lab-api}"
MAX_LENGTH="${MAX_LENGTH:-512}"
AZURE_LANGUAGE_ENDPOINT="${AZURE_LANGUAGE_ENDPOINT:-}"
AZURE_LANGUAGE_KEY="${AZURE_LANGUAGE_KEY:-}"
AZURE_LANGUAGE_API_VERSION="${AZURE_LANGUAGE_API_VERSION:-2023-04-01}"
# auto | acr | local
# Some Azure subscriptions block ACR Tasks with TasksOperationsNotAllowed.
# In that case auto mode falls back to local docker build + docker push.
BUILD_MODE="${BUILD_MODE:-auto}"
PLATFORM="${PLATFORM:-linux/amd64}"
# appservice | containerapps
DEPLOY_TARGET="${DEPLOY_TARGET:-appservice}"
CPU="${CPU:-1}"
MEMORY="${MEMORY:-2Gi}"
MIN_REPLICAS="${MIN_REPLICAS:-0}"
MAX_REPLICAS="${MAX_REPLICAS:-1}"
CONTAINERAPP_ENV="${CONTAINERAPP_ENV:-ling-lab-env}"
LOG_WORKSPACE="${LOG_WORKSPACE:-ling-lab-logs}"

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="${LOG_DIR:-/tmp/ling-lab-azure-deploy}"
mkdir -p "$LOG_DIR"

log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: Missing command: $1"; exit 1; }; }

require_cmd az
require_cmd python3

if [[ "$BUILD_MODE" != "auto" && "$BUILD_MODE" != "acr" && "$BUILD_MODE" != "local" ]]; then
  echo "ERROR: BUILD_MODE must be one of: auto, acr, local. Current: $BUILD_MODE"
  exit 1
fi

if [[ "$DEPLOY_TARGET" != "appservice" && "$DEPLOY_TARGET" != "containerapps" ]]; then
  echo "ERROR: DEPLOY_TARGET must be one of: appservice, containerapps. Current: $DEPLOY_TARGET"
  exit 1
fi

if ! az account show >/dev/null 2>&1; then
  echo "Please run: az login"
  exit 1
fi

SUB_ID="$(az account show --query id -o tsv)"
SUB_SUFFIX="$(printf '%s' "$SUB_ID" | python3 -c 'import hashlib,sys; print(hashlib.sha1(sys.stdin.read().encode()).hexdigest()[:8])')"

# ACR name must be globally unique, lowercase alphanumeric, 5-50 chars.
ACR_NAME="${ACR_NAME:-linglabacr${SUB_SUFFIX}}"
# Web App name must be globally unique in azurewebsites.net.
APP_NAME="${APP_NAME:-ling-lab-api-${SUB_SUFFIX}}"
IMAGE_NAME="${IMAGE_REPOSITORY}:${IMAGE_TAG}"

validate_names() {
  if ! [[ "$ACR_NAME" =~ ^[a-zA-Z0-9]{5,50}$ ]]; then
    echo "ERROR: ACR_NAME must be 5-50 alphanumeric characters only. Current: $ACR_NAME"
    echo "Example: ACR_NAME=linglabacr12345 ./scripts/deploy-azure.sh"
    exit 1
  fi
  # Azure Container Registry requires lowercase.
  if [[ "$ACR_NAME" =~ [A-Z] ]]; then
    echo "ERROR: ACR_NAME must be lowercase for Azure Container Registry. Current: $ACR_NAME"
    exit 1
  fi
  if ! [[ "$APP_NAME" =~ ^[a-zA-Z0-9-]{2,60}$ ]]; then
    echo "ERROR: APP_NAME must be 2-60 characters and contain only letters, numbers, and hyphens. Current: $APP_NAME"
    exit 1
  fi
}

register_provider() {
  local ns="$1"
  local state
  state="$(az provider show --namespace "$ns" --query registrationState -o tsv 2>/dev/null || echo NotRegistered)"
  if [[ "$state" == "Registered" ]]; then
    log "Provider $ns already registered"
    return 0
  fi

  log "Registering provider $ns. This can take several minutes on a new subscription..."
  az provider register --namespace "$ns" --only-show-errors >/dev/null || true

  for _ in $(seq 1 60); do
    state="$(az provider show --namespace "$ns" --query registrationState -o tsv 2>/dev/null || echo Registering)"
    log "Provider $ns state: $state"
    if [[ "$state" == "Registered" ]]; then
      return 0
    fi
    sleep 10
  done

  echo "ERROR: Provider $ns was not registered after waiting. Try again later or register it manually in Azure Portal."
  exit 1
}

ensure_resource_group() {
  local state
  log "Creating or reusing resource group: $RG ($LOCATION)"
  state="$(az group show --name "$RG" --query properties.provisioningState -o tsv 2>/dev/null || true)"
  if [[ "$state" == "Deleting" ]]; then
    echo "ERROR: Resource group $RG is still being deleted. Wait until this returns false:"
    echo "  az group exists --name $RG"
    exit 1
  fi
  az group create --name "$RG" --location "$LOCATION" --only-show-errors -o none
}

wait_for_acr() {
  for _ in $(seq 1 60); do
    if az acr show -g "$RG" -n "$ACR_NAME" --query name -o tsv 2>/dev/null | grep -qx "$ACR_NAME"; then
      return 0
    fi
    sleep 5
  done
  echo "ERROR: ACR $ACR_NAME was not visible after creation."
  exit 1
}

ensure_acr() {
  local existing_location
  if az acr show -g "$RG" -n "$ACR_NAME" >/dev/null 2>&1; then
    existing_location="$(az acr show -g "$RG" -n "$ACR_NAME" --query location -o tsv)"
    if [[ "$existing_location" != "$LOCATION" ]]; then
      echo "ERROR: ACR $ACR_NAME already exists in $existing_location, but selected location is $LOCATION."
      echo "Use the existing region or choose another ACR_NAME."
      exit 1
    fi
    log "Azure Container Registry $ACR_NAME already exists, skipping creation"
  else
    log "Creating Azure Container Registry: $ACR_NAME ($ACR_SKU)"
    az acr create \
      -g "$RG" \
      -n "$ACR_NAME" \
      --location "$LOCATION" \
      --sku "$ACR_SKU" \
      --admin-enabled true \
      --only-show-errors \
      -o none
  fi

  wait_for_acr
  log "Ensuring ACR admin user is enabled"
  az acr update -g "$RG" -n "$ACR_NAME" --admin-enabled true --only-show-errors -o none
}

build_image_with_acr_tasks() {
  local log_file="$LOG_DIR/acr-build.log"
  : >"$log_file"
  log "Building Docker image with ACR Tasks: $ACR_NAME/$IMAGE_NAME"
  log "Build log: $log_file"

  set +e
  az acr build \
    --registry "$ACR_NAME" \
    --image "$IMAGE_NAME" \
    "$PROJECT_DIR" \
    --only-show-errors \
    >>"$log_file" 2>&1
  local rc=$?
  set -e

  if [[ $rc -eq 0 ]]; then
    return 0
  fi

  echo "ACR Tasks build failed. Last 80 log lines:"
  tail -n 80 "$log_file" || true
  return "$rc"
}

build_image_locally_and_push() {
  local login_server="$1"
  local full_image="$login_server/$IMAGE_NAME"
  local log_file="$LOG_DIR/local-docker-build.log"

  require_cmd docker
  : >"$log_file"

  log "Logging in to ACR for local Docker push: $ACR_NAME"
  az acr login -n "$ACR_NAME" --only-show-errors -o none

  log "Building Docker image locally: $full_image"
  log "Build log: $log_file"

  # --platform keeps the image compatible with Linux App Service even when the
  # script is run on Apple Silicon / ARM machines.
  set +e
  docker build \
    --platform "$PLATFORM" \
    -t "$full_image" \
    "$PROJECT_DIR" \
    >>"$log_file" 2>&1
  local rc=$?
  set -e

  if [[ $rc -ne 0 ]]; then
    echo "ERROR: Local Docker build failed. Last 80 log lines:"
    tail -n 80 "$log_file" || true
    exit "$rc"
  fi

  log "Pushing Docker image to ACR: $full_image"
  docker push "$full_image"
}

build_image() {
  local login_server
  login_server="$(acr_login_server)"

  case "$BUILD_MODE" in
    acr)
      build_image_with_acr_tasks
      ;;
    local)
      build_image_locally_and_push "$login_server"
      ;;
    auto)
      set +e
      build_image_with_acr_tasks
      local rc=$?
      set -e
      if [[ $rc -eq 0 ]]; then
        return 0
      fi

      if grep -q 'TasksOperationsNotAllowed' "$LOG_DIR/acr-build.log"; then
        log "ACR Tasks are not allowed for this subscription. Falling back to local Docker build + push."
      else
        log "ACR Tasks failed. Falling back to local Docker build + push."
      fi
      build_image_locally_and_push "$login_server"
      ;;
  esac
}

ensure_plan() {
  local existing_location
  if az appservice plan show -g "$RG" -n "$PLAN_NAME" >/dev/null 2>&1; then
    existing_location="$(az appservice plan show -g "$RG" -n "$PLAN_NAME" --query location -o tsv)"
    if [[ "$existing_location" != "$LOCATION" ]]; then
      echo "ERROR: App Service plan $PLAN_NAME already exists in $existing_location, but selected location is $LOCATION."
      echo "Use the existing region or choose another PLAN_NAME."
      exit 1
    fi
    log "App Service plan $PLAN_NAME already exists, skipping creation"
  else
    log "Creating Linux App Service plan: $PLAN_NAME ($SKU)"
    az appservice plan create \
      -g "$RG" \
      -n "$PLAN_NAME" \
      --location "$LOCATION" \
      --is-linux \
      --sku "$SKU" \
      --only-show-errors \
      -o none
  fi
}

acr_login_server() {
  az acr show -g "$RG" -n "$ACR_NAME" --query loginServer -o tsv
}

ensure_webapp() {
  local full_image="$1"
  if az webapp show -g "$RG" -n "$APP_NAME" >/dev/null 2>&1; then
    log "Web App $APP_NAME already exists, skipping creation"
  else
    log "Creating Web App: $APP_NAME"
    # Some Azure CLI versions use --deployment-container-image-name for Linux
    # custom containers. Keeping this form maximizes compatibility.
    az webapp create \
      -g "$RG" \
      -p "$PLAN_NAME" \
      -n "$APP_NAME" \
      --deployment-container-image-name "$full_image" \
      --only-show-errors \
      -o none
  fi
}

configure_webapp() {
  local login_server="$1"
  local full_image="$2"
  local acr_user acr_pass
  acr_user="$(az acr credential show -n "$ACR_NAME" --query username -o tsv)"
  acr_pass="$(az acr credential show -n "$ACR_NAME" --query 'passwords[0].value' -o tsv)"

  log "Configuring container image and registry credentials"
  az webapp config container set \
    -g "$RG" \
    -n "$APP_NAME" \
    --container-image-name "$full_image" \
    --container-registry-url "https://$login_server" \
    --container-registry-user "$acr_user" \
    --container-registry-password "$acr_pass" \
    --only-show-errors \
    -o none

  log "Configuring runtime settings"
  az webapp config appsettings set \
    -g "$RG" \
    -n "$APP_NAME" \
    --settings \
      WEBSITES_PORT=8000 \
      PORT=8000 \
      MAX_LENGTH="$MAX_LENGTH" \
      AZURE_LANGUAGE_ENDPOINT="$AZURE_LANGUAGE_ENDPOINT" \
      AZURE_LANGUAGE_KEY="$AZURE_LANGUAGE_KEY" \
      AZURE_LANGUAGE_API_VERSION="$AZURE_LANGUAGE_API_VERSION" \
      SCM_DO_BUILD_DURING_DEPLOYMENT=false \
      WEBSITES_CONTAINER_START_TIME_LIMIT=1800 \
      HF_HOME=/models/huggingface \
      TRANSFORMERS_CACHE=/models/huggingface \
    --only-show-errors \
    -o none

  log "Enabling container logs"
  az webapp log config \
    -g "$RG" \
    -n "$APP_NAME" \
    --docker-container-logging filesystem \
    --only-show-errors \
    -o none || true
}


ensure_containerapps_extension() {
  if az containerapp --help >/dev/null 2>&1; then
    return 0
  fi

  log "Azure Container Apps CLI extension is missing; installing it"
  az extension add --name containerapp --upgrade --only-show-errors -o none
}

ensure_log_analytics_workspace() {
  if az monitor log-analytics workspace show -g "$RG" -n "$LOG_WORKSPACE" >/dev/null 2>&1; then
    log "Log Analytics workspace $LOG_WORKSPACE already exists, skipping creation"
  else
    log "Creating Log Analytics workspace: $LOG_WORKSPACE"
    az monitor log-analytics workspace create \
      -g "$RG" \
      -n "$LOG_WORKSPACE" \
      --location "$LOCATION" \
      --only-show-errors \
      -o none
  fi
}

ensure_containerapp_environment() {
  local workspace_id workspace_key
  ensure_containerapps_extension
  ensure_log_analytics_workspace

  if az containerapp env show -g "$RG" -n "$CONTAINERAPP_ENV" >/dev/null 2>&1; then
    log "Container Apps environment $CONTAINERAPP_ENV already exists, skipping creation"
    return 0
  fi

  workspace_id="$(az monitor log-analytics workspace show -g "$RG" -n "$LOG_WORKSPACE" --query customerId -o tsv)"
  workspace_key="$(az monitor log-analytics workspace get-shared-keys -g "$RG" -n "$LOG_WORKSPACE" --query primarySharedKey -o tsv)"

  log "Creating Container Apps environment: $CONTAINERAPP_ENV"
  az containerapp env create \
    -g "$RG" \
    -n "$CONTAINERAPP_ENV" \
    --location "$LOCATION" \
    --logs-workspace-id "$workspace_id" \
    --logs-workspace-key "$workspace_key" \
    --only-show-errors \
    -o none
}

ensure_containerapp() {
  local login_server="$1"
  local full_image="$2"
  local acr_user acr_pass
  acr_user="$(az acr credential show -n "$ACR_NAME" --query username -o tsv)"
  acr_pass="$(az acr credential show -n "$ACR_NAME" --query 'passwords[0].value' -o tsv)"

  ensure_containerapp_environment

  if az containerapp show -g "$RG" -n "$APP_NAME" >/dev/null 2>&1; then
    log "Container App $APP_NAME already exists, updating image/configuration"
    az containerapp registry set \
      -g "$RG" \
      -n "$APP_NAME" \
      --server "$login_server" \
      --username "$acr_user" \
      --password "$acr_pass" \
      --only-show-errors \
      -o none

    az containerapp update \
      -g "$RG" \
      -n "$APP_NAME" \
      --image "$full_image" \
      --cpu "$CPU" \
      --memory "$MEMORY" \
      --min-replicas "$MIN_REPLICAS" \
      --max-replicas "$MAX_REPLICAS" \
      --set-env-vars \
        PORT=8000 \
        MAX_LENGTH="$MAX_LENGTH" \
        AZURE_LANGUAGE_ENDPOINT="$AZURE_LANGUAGE_ENDPOINT" \
        AZURE_LANGUAGE_KEY="$AZURE_LANGUAGE_KEY" \
        AZURE_LANGUAGE_API_VERSION="$AZURE_LANGUAGE_API_VERSION" \
        HF_HOME=/models/huggingface \
        TRANSFORMERS_CACHE=/models/huggingface \
      --only-show-errors \
      -o none
  else
    log "Creating Container App: $APP_NAME"
    az containerapp create \
      -g "$RG" \
      -n "$APP_NAME" \
      --environment "$CONTAINERAPP_ENV" \
      --image "$full_image" \
      --target-port 8000 \
      --ingress external \
      --registry-server "$login_server" \
      --registry-username "$acr_user" \
      --registry-password "$acr_pass" \
      --cpu "$CPU" \
      --memory "$MEMORY" \
      --min-replicas "$MIN_REPLICAS" \
      --max-replicas "$MAX_REPLICAS" \
      --env-vars \
        PORT=8000 \
        MAX_LENGTH="$MAX_LENGTH" \
        AZURE_LANGUAGE_ENDPOINT="$AZURE_LANGUAGE_ENDPOINT" \
        AZURE_LANGUAGE_KEY="$AZURE_LANGUAGE_KEY" \
        AZURE_LANGUAGE_API_VERSION="$AZURE_LANGUAGE_API_VERSION" \
        HF_HOME=/models/huggingface \
        TRANSFORMERS_CACHE=/models/huggingface \
      --only-show-errors \
      -o none
  fi
}

containerapp_url() {
  local fqdn
  fqdn="$(az containerapp show -g "$RG" -n "$APP_NAME" --query properties.configuration.ingress.fqdn -o tsv 2>/dev/null || true)"
  if [[ -n "$fqdn" && "$fqdn" != "None" ]]; then
    printf 'https://%s' "$fqdn"
  fi
}

show_containerapps_summary() {
  local full_image="$1"
  local url
  url="$(containerapp_url)"
  log "Deployment finished"
  echo "Deployment target: Azure Container Apps"
  echo "Resource group: $RG"
  echo "Location: $LOCATION"
  echo "ACR: $ACR_NAME"
  echo "Image: $full_image"
  echo "Container Apps environment: $CONTAINERAPP_ENV"
  echo "Container App: $APP_NAME"
  echo "CPU / memory: $CPU / $MEMORY"
  echo "Replicas: min=$MIN_REPLICAS max=$MAX_REPLICAS"
  if [[ -n "$url" ]]; then
    echo "UI: $url/"
    echo "Swagger: $url/docs"
    echo "Health: $url/health"
  else
    echo "URL: not available yet; run: az containerapp show -g $RG -n $APP_NAME --query properties.configuration.ingress.fqdn -o tsv"
  fi
  echo ""
  echo "Stream logs:"
  echo "  az containerapp logs show --name $APP_NAME --resource-group $RG --follow"
  echo ""
  echo "Redeploy with a new image tag:"
  echo "  DEPLOY_TARGET=containerapps IMAGE_TAG=v4 ./scripts/deploy-azure.sh"
  echo ""
  echo "Destroy all resources:"
  echo "  ./scripts/destroy-azure.sh"
  echo "  # or: az group delete --name $RG --yes --no-wait"
}

restart_and_probe() {
  local url="https://${APP_NAME}.azurewebsites.net"
  log "Restarting Web App"
  az webapp restart -g "$RG" -n "$APP_NAME" --only-show-errors -o none

  log "Deployment submitted. Azure may need a few minutes for the first cold start because ML models are downloaded lazily."
  echo "UI:      $url/"
  echo "Swagger: $url/docs"
  echo "Health:  $url/health"
}

show_summary() {
  local login_server="$1"
  local full_image="$2"
  local url="https://${APP_NAME}.azurewebsites.net"
  log "Deployment finished"
  echo "Resource group: $RG"
  echo "Location: $LOCATION"
  echo "ACR: $ACR_NAME"
  echo "Image: $full_image"
  echo "App Service plan: $PLAN_NAME ($SKU)"
  echo "Web App: $APP_NAME"
  echo "UI: $url/"
  echo "Swagger: $url/docs"
  echo "Health: $url/health"
  echo ""
  echo "Stream logs:"
  echo "  az webapp log tail --name $APP_NAME --resource-group $RG"
  echo ""
  echo "Redeploy with a new image tag:"
  echo "  IMAGE_TAG=v2 ./scripts/deploy-azure.sh"
  echo ""
  echo "Destroy all resources:"
  echo "  ./scripts/destroy-azure.sh"
  echo "  # or: az group delete --name $RG --yes --no-wait"
}

validate_names

log "Using Azure subscription: $SUB_ID"
log "Resource group: $RG"
log "Location: $LOCATION"
log "ACR name: $ACR_NAME"
log "App name: $APP_NAME"
log "Deployment target: $DEPLOY_TARGET"
if [[ "$DEPLOY_TARGET" == "appservice" ]]; then
  log "App Service plan: $PLAN_NAME"
  log "App Service SKU: $SKU"
else
  log "Container Apps environment: $CONTAINERAPP_ENV"
  log "Container App CPU / memory: $CPU / $MEMORY"
  log "Container App replicas: min=$MIN_REPLICAS max=$MAX_REPLICAS"
fi
log "Image: $IMAGE_NAME"
log "Build mode: $BUILD_MODE"
log "Docker platform: $PLATFORM"
if [[ -n "$AZURE_LANGUAGE_ENDPOINT" && -n "$AZURE_LANGUAGE_KEY" ]]; then
  log "Azure AI Language integration: enabled"
else
  log "Azure AI Language integration: not configured; set AZURE_LANGUAGE_ENDPOINT and AZURE_LANGUAGE_KEY to enable it"
fi

log "Registering required resource providers"
register_provider Microsoft.ContainerRegistry
register_provider Microsoft.OperationalInsights
if [[ "$DEPLOY_TARGET" == "appservice" ]]; then
  register_provider Microsoft.Web
else
  register_provider Microsoft.App
fi

ensure_resource_group
ensure_acr
build_image

LOGIN_SERVER="$(acr_login_server)"
FULL_IMAGE="$LOGIN_SERVER/$IMAGE_NAME"

if [[ "$DEPLOY_TARGET" == "appservice" ]]; then
  ensure_plan
  ensure_webapp "$FULL_IMAGE"
  configure_webapp "$LOGIN_SERVER" "$FULL_IMAGE"
  restart_and_probe
  show_summary "$LOGIN_SERVER" "$FULL_IMAGE"
else
  ensure_containerapp "$LOGIN_SERVER" "$FULL_IMAGE"
  show_containerapps_summary "$FULL_IMAGE"
fi
