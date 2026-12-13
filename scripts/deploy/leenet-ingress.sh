#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="leenet-ingress"
CHART_NAME="leenet-ingress"
IS_GUARDED=1
REUSE_VALUES=1
DRY_RUN_PLACEHOLDER_ARGS=(
  --set "acme.email=dryrun@example.com"
  --set "route53.accessKeyID=AKIA_DRYRUN_PLACEHOLDER"
  --set "gcloud.project=dryrun-project"
)

parse_deploy_args "$@"
deploy_helm_service
