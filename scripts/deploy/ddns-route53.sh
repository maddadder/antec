#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="ddns-route53"
CHART_NAME="ddns-route53"
REUSE_VALUES=1
DRY_RUN_PLACEHOLDER_ARGS=(--set "route53.hostedZoneId=ZDRYRUNPLACEHOLDER")

parse_deploy_args "$@"
if [[ "${APPLY}" == "1" && "${REUSE_VALUES}" == "0" && ! -f "${CHARTS_ROOT}/${CHART_NAME}/values.local.yaml" ]]; then
  die "charts/${CHART_NAME}/values.local.yaml (or --reuse-values) is required for --apply; never pass secrets via --set"
fi
deploy_helm_service
