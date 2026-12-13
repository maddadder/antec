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
  release [OPTIONS]     End-to-end run: diagnose -> plan all -> (apply if --apply) -> verify -> scrub-keys on EXIT
  plan [all|<service>]  Dry-run preview (helm lint, template, kubectl diff; rejects --apply)
  apply <service>       Deploy/upgrade one service (forwards --apply; guarded infra needs --guard-confirm)
  diagnose              Capture read-only cluster/cert/ollama TLS snapshot into logs/deploy-<ts>.log
  verify                Run diag-readonly.sh --external + all endpoint TLS/HTTP/NIP-11/WS checks
  scrub-keys            Remove/check ephemeral kubeconfig, docker auth, and local secret files

Legacy aliases (dry-run unless --apply is passed):
  all [--include-guarded] | <service> [OPTIONS]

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
  # ddns-route53 is a background DNS updater with no external HTTP/TLS/WS endpoint.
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

run_all_services() {
  local include_guarded=0
  local -a forward_args=()
  local arg
  for arg in "$@"; do
    if [[ "${arg}" == "--include-guarded" ]]; then
      include_guarded=1
    else
      forward_args+=("${arg}")
    fi
  done
  local svc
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
}

has_mutating_or_alt_flag() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --apply|--verify|--diagnose|--rollback) return 0 ;;
    esac
  done
  return 1
}

run_release() {
  local apply_mode=0
  local -a extra_args=()
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --apply) apply_mode=1 ;;
      --dry-run) apply_mode=0 ;;
      --skip-build|--allow-dirty|--allow-any-context) extra_args+=("${arg}") ;;
      *) die "Unsupported flag for 'release': ${arg} (supported: --dry-run, --apply, --skip-build, --allow-dirty, --allow-any-context)" ;;
    esac
  done

  init_deploy_log
  # Always scrub ephemeral credentials when 'release' exits (success or failure).
  trap 'run_scrub_keys; antec_cleanup_ephemeral' EXIT

  log_info "=== Release Step 1/4: diagnose ==="
  run_diagnose

  log_info "=== Release Step 2/4: plan all ==="
  run_all_services --dry-run

  if [[ "${apply_mode}" == "1" ]]; then
    log_info "=== Release Step 3/4: apply non-guarded services ==="
    if command -v helm >/dev/null 2>&1 && check_cluster_reachable; then
      local pending_list rel last_ok
      pending_list="$(helm list -n default -a --pending -o json 2>/dev/null | jq -r '.[].name // empty' || true)"
      for rel in ${pending_list}; do
        last_ok="$(helm history "${rel}" -n default -o json 2>/dev/null | jq -r '[.[] | select(.status=="deployed")][-1].revision // empty' || true)"
        if [[ -n "${last_ok}" ]]; then
          log_warn "Clearing pending Helm lock on ${rel} by rolling back to last deployed revision ${last_ok}"
          helm rollback "${rel}" "${last_ok}" -n default --wait || log_warn "Rollback of ${rel} failed; continuing"
        else
          log_warn "Release ${rel} is in pending state with no prior deployed revision"
        fi
      done
    fi

    local svc
    for svc in "${APP_SERVICES[@]}"; do
      log_info "=== Applying ${svc} ==="
      "${DEPLOY_DIR}/${svc}.sh" --apply "${extra_args[@]}"
    done

    log_info "=== Release Step 4/4: verify ==="
    run_verify_all
  else
    log_info "=== Release dry-run mode (skipping apply; running non-fatal external verify) ==="
    run_verify_all || log_warn "External verify reported failures during dry-run"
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
  release)
    run_release "$@"
    ;;
  plan)
    [[ $# -ge 1 ]] || die "Usage: $(basename "$0") plan <all|service> [OPTIONS]"
    plan_target="$1"
    shift
    for arg in "$@"; do
      [[ "${arg}" == "--apply" ]] && die "'plan' is strictly read-only and does not accept --apply (use 'apply <service>' to mutate)"
    done
    init_deploy_log
    if [[ "${plan_target}" == "all" ]]; then
      run_all_services --dry-run "$@"
    else
      script="${DEPLOY_DIR}/${plan_target}.sh"
      [[ -x "${script}" ]] || die "Unknown service '${plan_target}' (expected ${script})"
      "${script}" --dry-run "$@"
    fi
    ;;
  apply)
    [[ $# -ge 1 ]] || die "Usage: $(basename "$0") apply <service> [OPTIONS]"
    apply_target="$1"
    shift
    [[ "${apply_target}" != "all" ]] || die "Refusing bulk 'apply all'; roll out services one at a time with 'apply <service>'"
    init_deploy_log
    script="${DEPLOY_DIR}/${apply_target}.sh"
    [[ -x "${script}" ]] || die "Unknown service '${apply_target}' (expected ${script})"
    "${script}" --apply "$@"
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
    if ! has_mutating_or_alt_flag "$@"; then
      log_info "Running 'all' in dry-run mode (prefer 'plan all' for explicit dry-run or 'apply <service>' to mutate)"
    fi
    run_all_services "$@"
    ;;
  *)
    init_deploy_log
    script="${DEPLOY_DIR}/${TARGET}.sh"
    [[ -x "${script}" ]] || die "Unknown service '${TARGET}' (expected ${script})"
    if ! has_mutating_or_alt_flag "$@"; then
      log_info "Running '${TARGET}' in dry-run mode (prefer 'plan ${TARGET}' for explicit dry-run or 'apply ${TARGET}' to mutate)"
    fi
    "${script}" "$@"
    ;;
esac
