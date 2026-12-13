#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="open-webui"
CHART_NAME="open-webui"
TIMEOUT="10m"
EXTRA_VALUES_FILES=("values-override.yaml")

backup_open_webui() {
  backup_sqlite_pod "app.kubernetes.io/name=open-webui" "/app/backend/data/webui.db" "open-webui"
}

verify_open_webui() {
  verify_https_endpoint "ollama.dankapps.app" "/"
}

STATEFUL_BACKUP_FN="backup_open_webui"
VERIFY_FN="verify_open_webui"

parse_deploy_args "$@"
if [[ "${ACTION}" == "deploy" && "${APPLY}" == "1" ]]; then
  init_ephemeral_auth
  if ! kubectl get secret open-webui-secret -n "${NAMESPACE}" >/dev/null 2>&1; then
    log_info "Creating missing open-webui-secret in namespace ${NAMESPACE}..."
    kubectl create secret generic open-webui-secret \
      -n "${NAMESPACE}" \
      --from-literal=webui-secret-key="$(python3 -c 'import secrets; print(secrets.token_hex(32))')" >/dev/null
  fi
fi
deploy_helm_service
