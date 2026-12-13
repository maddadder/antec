#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="hls-origin"
CHART_NAME="hls-origin"
IS_GUARDED=1
DRY_RUN_PLACEHOLDER_ARGS=(--set "ingest.existingSecretName=hls-origin-ingest-auth")

verify_hls_origin() {
  "${DIAG_SCRIPT}" --external stream.dankapps.app
}

VERIFY_FN="verify_hls_origin"

parse_deploy_args "$@"
deploy_helm_service
