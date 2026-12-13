#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="mollysocket"
CHART_NAME="mollysocket"

verify_mollysocket() {
  verify_https_endpoint "mollysocket.dankapps.app" "/"
}

VERIFY_FN="verify_mollysocket"

parse_deploy_args "$@"
deploy_helm_service
