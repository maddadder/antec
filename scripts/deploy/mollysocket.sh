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
  kubectl patch deploy "${RELEASE_NAME}" -n "${NAMESPACE}" --type=json \
    -p='[{"op":"remove","path":"/spec/strategy/rollingUpdate"}]' 2>/dev/null || true
fi
deploy_helm_service
