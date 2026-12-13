#!/usr/bin/env bash
# Shared deployment library for reference/antec services.
# Designed for ephemeral operator credentials: defaults to dry-run,
# never passes secrets via --set, and supports stateful backups & rollbacks.

set -euo pipefail
IFS=$'\n\t'

ANTEC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHARTS_ROOT="${ANTEC_ROOT}/charts"
DIAG_SCRIPT="${ANTEC_ROOT}/scripts/diag-readonly.sh"

# Defaults (overridden by CLI flags or per-service scripts)
ACTION="deploy"            # deploy | rollback | verify
APPLY=0                    # 0 = dry-run (default), 1 = mutate cluster/registry
TAG_OVERRIDE=""
REPO_DIR_OVERRIDE=""
SKIP_BUILD=0
ALLOW_DIRTY=0
ROLLBACK_REV=""
NAMESPACE="${ANTEC_NAMESPACE:-default}"
RELEASE_NAME=""
EXPECTED_CONTEXT="${ANTEC_EXPECTED_CONTEXT:-microk8s}"
ALLOW_ANY_CONTEXT=0
GUARD_CONFIRM="${ANTEC_GUARD_CONFIRM:-0}"
TIMEOUT="${ANTEC_TIMEOUT:-5m}"
REUSE_VALUES=0
BACKUP_DIR="${ANTEC_BACKUP_DIR:-${TMPDIR:-/tmp}/antec-backups}"

# Per-service metadata populated by caller before calling deploy_helm_service
SVC_NAME=""
CHART_NAME=""
IS_GUARDED=0
DEFAULT_REPO_DIR=""
IMAGE_REPO=""
EXTRA_VALUES_FILES=()
DRY_RUN_PLACEHOLDER_ARGS=()
BUILD_FN=""
STATEFUL_BACKUP_FN=""
VERIFY_FN=""

log_info()  { printf '[INFO]  %s\n' "$*"; }
log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
log_err()   { printf '[ERROR] %s\n' "$*" >&2; }
die()       { log_err "$*"; exit 1; }

antec_cleanup_ephemeral() {
  if [[ "${ANTEC_EPHEMERAL_CLEANUP:-0}" == "1" ]]; then
    if [[ -n "${ANTEC_EPHEMERAL_KUBECONFIG:-}" && -f "${ANTEC_EPHEMERAL_KUBECONFIG}" ]]; then
      rm -f "${ANTEC_EPHEMERAL_KUBECONFIG}"
      log_info "Removed ephemeral kubeconfig: ${ANTEC_EPHEMERAL_KUBECONFIG}"
    fi
    if [[ -n "${ANTEC_EPHEMERAL_DOCKER_CONFIG:-}" && -d "${ANTEC_EPHEMERAL_DOCKER_CONFIG}" ]]; then
      rm -rf "${ANTEC_EPHEMERAL_DOCKER_CONFIG}"
      log_info "Removed ephemeral docker config: ${ANTEC_EPHEMERAL_DOCKER_CONFIG}"
    fi
  fi
}
trap antec_cleanup_ephemeral EXIT

init_ephemeral_auth() {
  if [[ -n "${ANTEC_KUBECONFIG:-}" ]]; then
    export KUBECONFIG="${ANTEC_KUBECONFIG}"
  fi
  if [[ -n "${ANTEC_DOCKER_CONFIG:-}" ]]; then
    export DOCKER_CONFIG="${ANTEC_DOCKER_CONFIG}"
  fi
  if [[ -n "${KUBECONFIG:-}" && -f "${KUBECONFIG}" ]]; then
    local mode
    mode="$(stat -c '%a' "${KUBECONFIG}" 2>/dev/null || echo "")"
    if [[ -n "${mode}" && "${mode}" != "600" && "${mode}" != "400" ]]; then
      log_warn "KUBECONFIG (${KUBECONFIG}) permissions are ${mode}; recommend chmod 600"
    fi
  fi
}

usage_common() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --dry-run               Plan/lint/template/diff only (default)
  --apply                 Build/push (if custom) and upgrade Helm release
  --tag <ver>             Override image tag (passed as --set image.tag=<ver>)
  --repo-dir <path>       Override local app git repo path
  --skip-build            Skip local test/build/docker push even with --apply
  --allow-dirty           Allow docker build from dirty git working tree
  --rollback <rev>        Roll back Helm release to revision <rev>
  --verify                Run post-deploy endpoint verification only
  --namespace <ns>        Kubernetes namespace (default: ${NAMESPACE})
  --release <name>        Helm release name (default: ${SVC_NAME})
  --expected-context <re> Regex/substring for allowed kubectl context (default: ${EXPECTED_CONTEXT})
  --allow-any-context     Bypass kubectl context check
  --guard-confirm         Required for --apply/--rollback on guarded infra (hls-origin, leenet-ingress)
  --timeout <dur>         Helm --timeout duration (default: ${TIMEOUT})
  --reuse-values          Pass --reuse-values to helm upgrade
  --no-reuse-values       Do not pass --reuse-values to helm upgrade
  --backup-dir <dir>      Directory for pre-upgrade stateful backups
  -h, --help              Show this help
EOF
}

parse_deploy_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)           APPLY=0; shift ;;
      --apply)             APPLY=1; shift ;;
      --tag)               TAG_OVERRIDE="${2:?--tag requires a value}"; shift 2 ;;
      --repo-dir)          REPO_DIR_OVERRIDE="${2:?--repo-dir requires a value}"; shift 2 ;;
      --skip-build)        SKIP_BUILD=1; shift ;;
      --allow-dirty)       ALLOW_DIRTY=1; shift ;;
      --rollback)          ACTION="rollback"; ROLLBACK_REV="${2:?--rollback requires a revision}"; shift 2 ;;
      --verify)            ACTION="verify"; shift ;;
      --namespace)         NAMESPACE="${2:?--namespace requires a value}"; shift 2 ;;
      --release)           RELEASE_NAME="${2:?--release requires a value}"; shift 2 ;;
      --expected-context)  EXPECTED_CONTEXT="${2:?--expected-context requires a value}"; shift 2 ;;
      --allow-any-context) ALLOW_ANY_CONTEXT=1; shift ;;
      --guard-confirm)     GUARD_CONFIRM=1; shift ;;
      --timeout)           TIMEOUT="${2:?--timeout requires a value}"; shift 2 ;;
      --reuse-values)      REUSE_VALUES=1; shift ;;
      --no-reuse-values)   REUSE_VALUES=0; shift ;;
      --backup-dir)        BACKUP_DIR="${2:?--backup-dir requires a value}"; shift 2 ;;
      -h|--help)           usage_common; exit 0 ;;
      *)                   die "Unknown option: $1 (use --help)" ;;
    esac
  done
  RELEASE_NAME="${RELEASE_NAME:-${SVC_NAME}}"
  CHART_NAME="${CHART_NAME:-${SVC_NAME}}"
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
}

check_cluster_reachable() {
  command -v kubectl >/dev/null 2>&1 || return 1
  if [[ -z "${KUBECONFIG:-}" && ! -f "${HOME}/.kube/config" ]]; then
    return 1
  fi
  kubectl version --request-timeout=3s >/dev/null 2>&1
}

verify_kube_context() {
  if [[ "${ALLOW_ANY_CONTEXT}" == "1" ]]; then
    return 0
  fi
  local ctx
  ctx="$(kubectl config current-context 2>/dev/null || true)"
  [[ -n "${ctx}" ]] || die "No active kubectl context found"
  if [[ ! "${ctx}" =~ ${EXPECTED_CONTEXT} ]]; then
    die "Active kubectl context '${ctx}' does not match expected '${EXPECTED_CONTEXT}' (pass --expected-context or --allow-any-context)"
  fi
  log_info "Verified kubectl context: ${ctx}"
}

check_guard() {
  if [[ "${IS_GUARDED}" == "1" && "${GUARD_CONFIRM}" != "1" ]]; then
    die "Service '${SVC_NAME}' is guarded (live stream / ingress). Pass --guard-confirm to mutate."
  fi
}

backup_sqlite_pod() {
  local label_selector="$1"
  local container_db_path="$2"
  local label="$3"
  mkdir -p "${BACKUP_DIR}"
  local ts pod out_file
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  pod="$(kubectl get pods -n "${NAMESPACE}" -l "${label_selector}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "${pod}" ]]; then
    log_warn "No running pod found for '${label_selector}'; skipping pre-upgrade DB backup"
    return 0
  fi
  out_file="${BACKUP_DIR}/${label}-${ts}.sqlite.bak"
  log_info "Backing up ${pod}:${container_db_path} -> ${out_file}"
  if kubectl exec -n "${NAMESPACE}" "${pod}" -- sh -c "command -v sqlite3 >/dev/null 2>&1 && sqlite3 '${container_db_path}' '.backup /tmp/antec-backup.db' && cat /tmp/antec-backup.db && rm -f /tmp/antec-backup.db" > "${out_file}" 2>/dev/null; then
    chmod 600 "${out_file}"
    log_info "SQLite backup saved (${out_file})"
  else
    log_warn "sqlite3 not in container or DB missing at ${container_db_path}; trying raw tar copy"
    if kubectl exec -n "${NAMESPACE}" "${pod}" -- tar cf - -C "$(dirname "${container_db_path}")" "$(basename "${container_db_path}")" > "${out_file%.sqlite.bak}.tar" 2>/dev/null; then
      rm -f "${out_file}"
      chmod 600 "${out_file%.sqlite.bak}.tar"
      log_info "Raw tar backup saved (${out_file%.sqlite.bak}.tar)"
    else
      rm -f "${out_file}" "${out_file%.sqlite.bak}.tar"
      log_warn "Could not back up ${container_db_path} from ${pod}; continuing cautiously"
    fi
  fi
}

verify_https_endpoint() {
  local host="$1"
  local path="${2:-/}"
  local expected_re="${3:-^(200|204|301|302|307|308)$}"
  local tls_rc code
  tls_rc="$(timeout 8 openssl s_client -connect "${host}:443" -servername "${host}" </dev/null 2>/dev/null | grep -E 'Verify return code:' | head -n1 | xargs || echo "TLS_ERR")"
  code="$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}' "https://${host}${path}" 2>/dev/null || echo "000")"
  if [[ "${tls_rc}" == *"0 (ok)"* ]] && [[ "${code}" =~ ${expected_re} ]]; then
    printf '[PASS] https://%s%s (HTTP %s, %s)\n' "${host}" "${path}" "${code}" "${tls_rc}"
    return 0
  else
    printf '[FAIL] https://%s%s (HTTP %s, %s)\n' "${host}" "${path}" "${code}" "${tls_rc}" >&2
    return 1
  fi
}

verify_nip11() {
  local host="$1"
  local body
  body="$(curl -fsS --max-time 8 -H 'Accept: application/nostr+json' "https://${host}/" 2>/dev/null || true)"
  if printf '%s' "${body}" | jq -e '.supported_nips or .name' >/dev/null 2>&1; then
    printf '[PASS] NIP-11 https://%s/ valid JSON\n' "${host}"
  else
    printf '[FAIL] NIP-11 https://%s/ invalid or unreachable\n' "${host}" >&2
    return 1
  fi
  if command -v websocat >/dev/null 2>&1; then
    local ws_out
    ws_out="$(printf '["REQ","probe",{"limit":1}]\n' | timeout 6 websocat -n1 "wss://${host}/" 2>/dev/null || true)"
    if [[ -n "${ws_out}" ]]; then
      printf '[PASS] wss://%s/ WebSocket REQ responded\n' "${host}"
    else
      printf '[FAIL] wss://%s/ WebSocket REQ failed\n' "${host}" >&2
      return 1
    fi
  fi
}

verify_ws_upgrade() {
  local host="$1"
  local tls_rc code
  tls_rc="$(timeout 8 openssl s_client -connect "${host}:443" -servername "${host}" </dev/null 2>/dev/null | grep -E 'Verify return code:' | head -n1 | xargs || echo "TLS_ERR")"
  code="$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}' "https://${host}/" 2>/dev/null || echo "000")"
  if [[ "${tls_rc}" == *"0 (ok)"* ]] && [[ "${code}" =~ ^(101|200|400|426)$ ]]; then
    printf '[PASS] wss://%s/ endpoint reachable (HTTP %s, %s)\n' "${host}" "${code}" "${tls_rc}"
    return 0
  else
    printf '[FAIL] wss://%s/ endpoint check failed (HTTP %s, %s)\n' "${host}" "${code}" "${tls_rc}" >&2
    return 1
  fi
}

deploy_helm_service() {
  init_ephemeral_auth
  require_cmd helm

  local chart_dir="${CHARTS_ROOT}/${CHART_NAME}"
  [[ -d "${chart_dir}" ]] || die "Chart directory not found: ${chart_dir}"

  if [[ "${ACTION}" == "verify" ]]; then
    if [[ -n "${VERIFY_FN}" ]]; then
      "${VERIFY_FN}"
    else
      log_info "No verify hook defined for ${SVC_NAME}"
    fi
    return 0
  fi

  if [[ "${ACTION}" == "rollback" ]]; then
    check_guard
    require_cmd kubectl
    check_cluster_reachable || die "Cluster not reachable for rollback"
    verify_kube_context
    log_info "Rolling back ${RELEASE_NAME} (ns=${NAMESPACE}) to revision ${ROLLBACK_REV}"
    helm rollback "${RELEASE_NAME}" "${ROLLBACK_REV}" -n "${NAMESPACE}" --wait --timeout "${TIMEOUT}"
    kubectl rollout status -n "${NAMESPACE}" --timeout="${TIMEOUT}" "deploy/${RELEASE_NAME}" 2>/dev/null || true
    return 0
  fi

  local helm_args=()
  local f
  for f in "${EXTRA_VALUES_FILES[@]:-}"; do
    [[ -n "${f}" && -f "${chart_dir}/${f}" ]] && helm_args+=(-f "${chart_dir}/${f}")
  done

  local has_local_values=0
  if [[ -f "${chart_dir}/values.local.yaml" ]]; then
    has_local_values=1
    helm_args+=(-f "${chart_dir}/values.local.yaml")
  fi

  if [[ -n "${TAG_OVERRIDE}" ]]; then
    helm_args+=(--set "image.tag=${TAG_OVERRIDE}")
  fi

  local render_args=("${helm_args[@]}")
  if [[ "${has_local_values}" == "0" && "${APPLY}" == "0" && "${#DRY_RUN_PLACEHOLDER_ARGS[@]}" -gt 0 ]]; then
    log_info "No values.local.yaml present; using dry-run-only placeholders for lint/template"
    render_args+=("${DRY_RUN_PLACEHOLDER_ARGS[@]}")
  fi

  log_info "Linting chart: ${chart_dir}"
  helm lint "${chart_dir}" "${render_args[@]}"

  log_info "Rendering template: ${RELEASE_NAME} (${chart_dir})"
  local rendered
  rendered="$(helm template "${RELEASE_NAME}" "${chart_dir}" -n "${NAMESPACE}" "${render_args[@]}")"
  printf '%s\n' "${rendered}" >/dev/null

  local cluster_up=0
  if check_cluster_reachable; then
    cluster_up=1
  fi

  if [[ "${APPLY}" == "0" ]]; then
    if [[ "${cluster_up}" == "1" ]]; then
      verify_kube_context
      log_info "Running kubectl diff (dry-run) for ${RELEASE_NAME}..."
      printf '%s\n' "${rendered}" | kubectl diff -n "${NAMESPACE}" -f - || true
    else
      log_info "Cluster unreachable; skipped kubectl diff (dry-run local validation passed)"
    fi
    log_info "[DRY-RUN COMPLETE] ${SVC_NAME} (pass --apply to deploy)"
    return 0
  fi

  # --apply path
  check_guard
  require_cmd kubectl
  [[ "${cluster_up}" == "1" ]] || die "Cluster is not reachable; stage KUBECONFIG before --apply"
  verify_kube_context

  if [[ -n "${BUILD_FN}" && "${SKIP_BUILD}" == "0" ]]; then
    if [[ -e /.dockerenv ]] || ! docker info >/dev/null 2>&1; then
      die "Docker daemon unavailable here (inside antec-sandbox, docker.sock is unmounted). Build & push on the host, then re-run with --skip-build."
    fi
    "${BUILD_FN}"
  fi

  if [[ -n "${IMAGE_REPO}" ]]; then
    local target_tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${chart_dir}/Chart.yaml")}"
    if [[ -n "${target_tag}" ]]; then
      log_info "Checking image availability: ${IMAGE_REPO}:${target_tag}"
      if command -v docker >/dev/null 2>&1; then
        docker manifest inspect "${IMAGE_REPO}:${target_tag}" >/dev/null 2>&1 || \
          log_warn "docker manifest inspect could not verify ${IMAGE_REPO}:${target_tag} (may be insecure LAN registry; proceeding)"
      fi
    fi
  fi

  local prev_rev=""
  prev_rev="$(helm history "${RELEASE_NAME}" -n "${NAMESPACE}" --max 1 -o json 2>/dev/null | jq -r '.[0].revision // empty' || true)"
  if [[ -n "${prev_rev}" ]]; then
    log_info "Captured previous Helm revision for ${RELEASE_NAME}: ${prev_rev}"
  fi

  if [[ -n "${STATEFUL_BACKUP_FN}" ]]; then
    "${STATEFUL_BACKUP_FN}"
  fi

  local upgrade_args=(upgrade --install "${RELEASE_NAME}" "${chart_dir}" -n "${NAMESPACE}" --wait --timeout "${TIMEOUT}")
  if [[ "${REUSE_VALUES}" == "1" ]]; then
    upgrade_args+=(--reuse-values)
  fi
  upgrade_args+=("${helm_args[@]}")

  log_info "Deploying ${RELEASE_NAME} (ns=${NAMESPACE})..."
  if ! helm "${upgrade_args[@]}"; then
    log_err "Helm upgrade failed for ${RELEASE_NAME}"
    if [[ -n "${prev_rev}" ]]; then
      if [[ "${ANTEC_AUTO_ROLLBACK:-0}" == "1" ]]; then
        log_warn "Auto-rolling back ${RELEASE_NAME} to revision ${prev_rev}"
        helm rollback "${RELEASE_NAME}" "${prev_rev}" -n "${NAMESPACE}" --wait --timeout "${TIMEOUT}"
      else
        log_warn "To roll back manually: $0 --rollback ${prev_rev}"
      fi
    fi
    return 1
  fi

  log_info "Deployment succeeded for ${RELEASE_NAME}"
  if [[ -n "${VERIFY_FN}" ]]; then
    "${VERIFY_FN}"
  fi
}
