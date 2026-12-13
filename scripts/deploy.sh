#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="${SCRIPT_DIR}/deploy"
source "${SCRIPT_DIR}/lib/deploy-common.sh"

APP_SERVICES=(
  tnt86-nostr-rs-relay
  paintedravendesign-nostr-rs-relay
  tnt86-shopstr
  paintedravendesign-shopstr
  whisper-live
  open-webui
  mollysocket
  ddns-route53
)
GUARDED_SERVICES=(
  leenet-ingress
  hls-origin
)

usage() {
  cat <<EOF
Usage: $(basename "$0") <command|service> [OPTIONS]

Commands:
  <service>           Run deploy script for one service (dry-run by default)
  all                 Run all non-guarded services (add --include-guarded --guard-confirm for infra)
  diagnose            Capture read-only cluster/cert/ollama TLS snapshot into logs/deploy-<ts>.log
  verify              Run diag-readonly.sh --external + all endpoint TLS/HTTP/NIP-11/WS checks
  scrub-keys          Remove/check ephemeral kubeconfig, docker auth, and local secret files

Services:
  App:     ${APP_SERVICES[*]}
  Guarded: ${GUARDED_SERVICES[*]}

Common flags forwarded to service scripts:
  --dry-run | --apply | --tag <ver> | --repo-dir <path> | --skip-build | --rollback <rev> | --guard-confirm
EOF
}

run_verify_all() {
  local failures=0
  log_info "Running live stream external diagnostics..."
  "${DIAG_SCRIPT}" --external stream.example.invalid || failures=$((failures + 1))

  local svc
  for svc in tnt86-nostr-rs-relay paintedravendesign-nostr-rs-relay tnt86-shopstr paintedravendesign-shopstr whisper-live open-webui mollysocket; do
    "${DEPLOY_DIR}/${svc}.sh" --verify || failures=$((failures + 1))
  done

  if [[ "${failures}" -gt 0 ]]; then
    die "Verification failed (${failures} check group(s) failed)"
  fi
  log_info "All external endpoint verifications passed"
}

run_scrub_keys() {
  log_info "Scrubbing ephemeral credentials and checking for lingering secrets..."
  local found=0
  local p
  local -a ephemeral_kube_paths=("${HOME}/.kube/antec-prod.yaml" "${HOME}/.kube/antec-prod.tmp")
  if [[ -n "${ANTEC_KUBECONFIG:-}" ]]; then
    local -a antec_kc_entries=()
    IFS=':' read -r -a antec_kc_entries <<< "${ANTEC_KUBECONFIG}"
    ephemeral_kube_paths=("${antec_kc_entries[@]}" "${ephemeral_kube_paths[@]}")
  fi
  for p in "${ephemeral_kube_paths[@]}"; do
    if [[ -n "${p}" && -f "${p}" ]]; then
      rm -f "${p}"
      log_info "Removed kubeconfig: ${p}"
    fi
  done
  if [[ -n "${ANTEC_DOCKER_CONFIG:-}" && -d "${ANTEC_DOCKER_CONFIG}" ]]; then
    rm -rf "${ANTEC_DOCKER_CONFIG}"
    log_info "Removed ephemeral docker config: ${ANTEC_DOCKER_CONFIG}"
  fi

  if [[ -f "${HOME}/.kube/config" ]]; then
    log_warn "Host kubeconfig still present (not deleted): ${HOME}/.kube/config"
    found=1
  fi
  if [[ -n "${KUBECONFIG:-}" ]]; then
    local -a kc_entries=()
    IFS=':' read -r -a kc_entries <<< "${KUBECONFIG}"
    for p in "${kc_entries[@]}"; do
      if [[ -n "${p}" && -f "${p}" && "${p}" != "${HOME}/.kube/config" ]]; then
        log_warn "KUBECONFIG file still present (not deleted): ${p}"
        found=1
      fi
    done
  fi
  if [[ -f "${HOME}/.docker/config.json" ]]; then
    log_warn "Docker config still present (not deleted): ${HOME}/.docker/config.json"
    found=1
  fi

  while IFS= read -r -d '' p; do
    log_warn "Local values file still present (gitignored): ${p}"
    found=1
  done < <(find "${CHARTS_ROOT}" -maxdepth 2 -name 'values.local.y*ml' -print0 2>/dev/null || true)

  if [[ -f "${ANTEC_ROOT}/key.json" ]]; then
    log_warn "Found ${ANTEC_ROOT}/key.json — remove it when done"
    found=1
  fi
  if [[ -n "$(git -C "${ANTEC_ROOT}" status --porcelain)" ]]; then
    log_warn "Git working tree in ${ANTEC_ROOT} is not clean"
    found=1
  else
    log_info "Git working tree in ${ANTEC_ROOT} is clean"
  fi
  if [[ "${found}" == "0" ]]; then
    log_info "Zero-residue credential check passed"
  fi
}

[[ $# -ge 1 ]] || { usage; exit 1; }
TARGET="$1"
shift

case "${TARGET}" in
  -h|--help)
    usage
    exit 0
    ;;
  diagnose|--diagnose)
    init_deploy_log
    run_diagnose
    ;;
  verify)
    init_deploy_log
    run_verify_all
    ;;
  scrub-keys)
    run_scrub_keys
    ;;
  all)
    init_deploy_log
    include_guarded=0
    forward_args=()
    for arg in "$@"; do
      if [[ "${arg}" == "--include-guarded" ]]; then
        include_guarded=1
      else
        forward_args+=("${arg}")
      fi
    done
    for svc in "${APP_SERVICES[@]}"; do
      log_info "=== ${svc} ==="
      "${DEPLOY_DIR}/${svc}.sh" "${forward_args[@]}"
    done
    if [[ "${include_guarded}" == "1" ]]; then
      for svc in "${GUARDED_SERVICES[@]}"; do
        log_info "=== ${svc} (guarded) ==="
        "${DEPLOY_DIR}/${svc}.sh" "${forward_args[@]}"
      done
    fi
    ;;
  *)
    init_deploy_log
    script="${DEPLOY_DIR}/${TARGET}.sh"
    [[ -x "${script}" ]] || die "Unknown service '${TARGET}' (expected ${script})"
    "${script}" "$@"
    ;;
esac
