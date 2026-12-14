#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="mollysocket"
CHART_NAME="mollysocket"

verify_mollysocket() {
  verify_https_endpoint "mollysocket.dankapps.app" "/"
}

VERIFY_FN="verify_mollysocket"

parse_deploy_args "$@"
if [[ "${ACTION}" == "deploy" && "${APPLY}" == "1" ]]; then
  init_ephemeral_auth
  kubectl delete pod -l "app.kubernetes.io/name=mollysocket,app.kubernetes.io/instance=${RELEASE_NAME}" -n "${NAMESPACE}" --wait=true --ignore-not-found >/dev/null 2>&1 || true
fi
deploy_helm_service
