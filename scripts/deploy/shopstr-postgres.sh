#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="shopstr-postgres"
CHART_NAME="shopstr-postgres"

parse_deploy_args "$@"
deploy_helm_service

if [[ "${ACTION}" == "deploy" && "${APPLY}" == "1" ]]; then
  log_info "Waiting for postgres-operator credential Secrets in ${NAMESPACE}..."
  local_try=0
  while (( local_try < 36 )); do
    if kubectl get secret tnt86-shopstr.shopstr-pg.credentials.[REDACTED-connstring]://.acid.zalan.do -n "${NAMESPACE}" >/dev/null 2>&1 && \
       kubectl get secret paintedravendesign-shopstr.shopstr-pg.credentials.[REDACTED-connstring]://.acid.zalan.do -n "${NAMESPACE}" >/dev/null 2>&1; then
      log_info "postgres-operator credential Secrets ready"
      exit 0
    fi
    local_try=$((local_try + 1))
    sleep 5
  done
  die "Timed out waiting for postgres-operator Secrets in ${NAMESPACE}"
fi
