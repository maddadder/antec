#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="${SCRIPT_DIR}/deploy"
source "${SCRIPT_DIR}/lib/deploy-common.sh"

APP_SERVICES=(
  tnt86-nostr-rs-relay
  paintedravendesign-nostr-rs-relay
  shopstr-postgres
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
  docs [--check|--write] Verify or regenerate scripts/deploy/README.md from deploy.sh/deploy-common.sh
  self-test             Run offline negative-path tests for redaction, manifest contracts, and doc-sync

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

check_cross_chart_resources() {
  local track_file="$1"
  [[ -f "${track_file}" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "${track_file}" <<'PY'
import sys

track_file = sys.argv[1]
seen = {}
with open(track_file, "r", encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        svc, kind, ns, name = line.split("\t", 3)
        key = (kind, ns, name)
        if key in seen and seen[key] != svc:
            print(
                f"[ERROR] Cross-chart resource collision in namespace '{ns}': {kind}/{name} declared by both '{seen[key]}' and '{svc}'",
                file=sys.stderr,
            )
            sys.exit(1)
        seen[key] = svc
PY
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
  local track_file
  track_file="$(mktemp)"
  local svc
  for svc in "${APP_SERVICES[@]}"; do
    log_info "=== ${svc} ==="
    if ! ANTEC_RESOURCE_TRACK_FILE="${track_file}" "${DEPLOY_DIR}/${svc}.sh" "${forward_args[@]}"; then
      rm -f "${track_file}"
      return 1
    fi
    if ! check_cross_chart_resources "${track_file}"; then
      rm -f "${track_file}"
      die "Aborting: cross-chart resource name collision detected"
    fi
  done
  if [[ "${include_guarded}" == "1" ]]; then
    for svc in "${GUARDED_SERVICES[@]}"; do
      log_info "=== ${svc} (guarded) ==="
      if ! ANTEC_RESOURCE_TRACK_FILE="${track_file}" "${DEPLOY_DIR}/${svc}.sh" "${forward_args[@]}"; then
        rm -f "${track_file}"
        return 1
      fi
      if ! check_cross_chart_resources "${track_file}"; then
        rm -f "${track_file}"
        die "Aborting: cross-chart resource name collision detected"
      fi
    done
  fi
  rm -f "${track_file}"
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

render_runbook() {
  local svc_lines="" guarded_lines="" cmd_lines="" flag_lines="" svc extra
  for svc in "${APP_SERVICES[@]}"; do
    extra=""
    if grep -q '^REUSE_VALUES=1' "${DEPLOY_DIR}/${svc}.sh" 2>/dev/null; then
      extra=" --reuse-values"
    fi
    svc_lines="${svc_lines}"$'\n'"    ./scripts/deploy.sh apply ${svc}${extra}"
  done
  for svc in "${GUARDED_SERVICES[@]}"; do
    guarded_lines="${guarded_lines}"$'\n'"      ./scripts/deploy.sh apply ${svc} --guard-confirm"
  done
  cmd_lines="$(usage | awk '/^Commands:/{f=1;next} /^Legacy aliases/{f=0} f && NF{sub(/^  /,""); print "- " $0}')"
  flag_lines="$(usage_common | awk '/^Options:/{f=1;next} f && /^  -/{sub(/^  /,""); print "  " $0}')"

  cat <<EOF
Deployment Runbook (Zero-Trust Operator Workflow)
<!-- Generated by ./scripts/deploy.sh docs --write; do not edit by hand. -->

All scripts default to dry-run (\`helm lint\`, \`helm template\`, stale-registry check, manifest contract checks, and \`kubectl diff\`). Cluster/registry mutations require \`--apply\`. Every \`deploy.sh\` run (except \`scrub-keys\`, \`docs\`, and \`--help\`) writes a secret-redacted log to \`logs/deploy-<ts>.log\` (gitignored).

================================================================================
PART 1: LINEAR OPERATOR RUNBOOK
================================================================================

Recommended Single-Command Path (runs diagnose -> plan all -> apply -> verify -> guaranteed scrub-keys on EXIT, all in one redacted logs/deploy-<ts>.log):
  chmod 600 ~/.kube/config   # or your ephemeral kubeconfig path
  export ANTEC_EXPECTED_CONTEXT=microk8s
  ./scripts/deploy.sh release --apply --skip-build

  (Omit \`--apply\` for a full dry-run pass; omit \`--skip-build\` to run local tests, \`docker build\`, and \`docker push\` to \`localhost:32000\` via tunnel.)

Manual Step-by-Step Alternative (Steps 1 -> 5 in order):

Step 1 — Set kubeconfig & expected cluster context (on host)
  chmod 600 ~/.kube/config   # or your ephemeral kubeconfig path
  export ANTEC_KUBECONFIG=/path/to/ephemeral-kubeconfig.yaml   # optional; overrides KUBECONFIG / ~/.kube/config
  export ANTEC_EXPECTED_CONTEXT=microk8s

Step 2 — Capture read-only baseline & preview dry-run diffs
  ./scripts/deploy.sh diagnose
  ./scripts/deploy.sh plan all

  - \`diagnose\` writes a read-only snapshot into \`logs/deploy-<ts>.log\` (context, \`helm list -A --all\`, \`pods/pvc/ingress/certificate/order/challenge\`, non-Running pod describe/logs in \`default\`, \`Warning\` events, \`kubectl describe nodes\`, \`container-registry\`, \`whisper-live\`, redacted \`helm get values -a\`, and \`llm.example.invalid\` TLS/ingress probes).
  - \`plan all\` (or \`plan <service>\`) is strictly read-only (\`docs --check\`, \`helm lint\`, \`helm template\`, stale \`192.168.8.103\` check, manifest contract checks, and \`kubectl diff\`; rejects \`--apply\`).

Step 3 — Open registry tunnel & build/push custom images (skip to Step 4 with --skip-build if already pushed)
  In a separate terminal, open the encrypted loopback tunnel (zero \`insecure-registries\` needed):
    kubectl port-forward -n container-registry svc/registry 32000:5000
    (or: ssh -N -L 32000:127.0.0.1:32000 <node>)

  Before building \`whisper-live\`, download the Whisper model:
    bash ../WhisperLive/setup.sh

  Note: \`./scripts/deploy.sh apply <custom-app>\` automatically runs repo checks, \`docker build\`, \`verify_registry_ready\` (checks \`http://localhost:32000/v2/\`), and \`docker push\` before \`helm upgrade\`.

Step 4 — Roll out services one at a time
  Run one service at a time (add \`--skip-build\` if you already pushed in Step 3):${svc_lines}

  Notes for Step 4:
  - Stateful charts (\`open-webui\`, \`tnt86-nostr-rs-relay\`, \`paintedravendesign-nostr-rs-relay\`) back up SQLite to \`.sqlite.bak\` and enforce \`sqlite3 PRAGMA integrity_check == ok\`.
  - On single-GPU node \`aurus\`, \`open-webui\` is pinned to \`nvidia.com/gpu: 0\` in \`charts/open-webui/values-override.yaml\` so \`whisper-live\` holds the single GPU.
  - Guarded core infra (${GUARDED_SERVICES[*]}) is excluded from \`all\` and requires explicit \`--guard-confirm\`:${guarded_lines}
  - To roll back any release:
      ./scripts/deploy.sh <service> --rollback <PREV_REV>

Step 5 — Verify live endpoints, scrub credentials & hand back redacted log
  ./scripts/deploy.sh verify
  ./scripts/deploy.sh scrub-keys
  unset ANTEC_KUBECONFIG ANTEC_DOCKER_CONFIG

================================================================================
PART 2: REFERENCE APPENDIX
================================================================================

Host-vs-Sandbox Split (\`antec-sandbox\`):
- \`~/git/antec/.devcontainer/\` runs \`antec-sandbox\` with \`helm\`, \`kubectl\`, \`shellcheck\`, \`node\`, \`python3\`, and \`git\`, with \`/var/run/docker.sock\` intentionally unmounted and \`/home/antec/.kube/\` kept empty.
- Run \`helm\` / \`kubectl\` / \`shellcheck\` / \`plan\` checks inside \`antec-sandbox\` (zero production keys).
- Run \`docker build\`, \`docker push\` (to \`localhost:32000\` via tunnel), \`diagnose\`, and \`--apply\` on the host with ephemeral credentials.

Subcommands (\`scripts/deploy.sh\`):
${cmd_lines}

Services:
- App:     ${APP_SERVICES[*]}
- Guarded: ${GUARDED_SERVICES[*]}

Per-service flags (\`scripts/lib/deploy-common.sh\`):
${flag_lines}

Environment variables:
  ANTEC_KUBECONFIG, ANTEC_EXPECTED_CONTEXT, ANTEC_DOCKER_CONFIG, ANTEC_EPHEMERAL_CLEANUP, ANTEC_REGISTRY, ANTEC_REPO_BASE, ANTEC_NAMESPACE, ANTEC_TIMEOUT, ANTEC_BACKUP_DIR, ANTEC_AUTO_ROLLBACK, ANTEC_GUARD_CONFIRM, ANTEC_LOG_DIR, ANTEC_LOG_FILE, ANTEC_NO_LOG
EOF
}

check_docs_sync() {
  local readme="${DEPLOY_DIR}/README.md"
  [[ -f "${readme}" ]] || die "Missing ${readme}; run ./scripts/deploy.sh docs --write"
  local expected
  expected="$(render_runbook)"
  if ! diff -u "${readme}" <(printf '%s\n' "${expected}") >/dev/null 2>&1; then
    diff -u "${readme}" <(printf '%s\n' "${expected}") >&2 || true
    die "Runbook ${readme} is out of sync with scripts/deploy.sh; run ./scripts/deploy.sh docs --write"
  fi
}

run_self_test() {
  log_info "Running offline safety-gate self-tests..."

  # 1. redact_log_stream negative/redaction test
  local raw_secret_sample redacted
  raw_secret_sample=$'Authorization: Bearer tok_live_12345\nAKIAIOSFODNN7EXAMPLE\nnsec1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq\npassword=my_secret_pw_99\n-----BEGIN RSA PRIVATE KEY-----\nMIIBOgIBAAJBAL\n-----END RSA PRIVATE KEY-----'
  redacted="$(printf '%s\n' "${raw_secret_sample}" | redact_log_stream)"
  local leak
  for leak in tok_live_12345 AKIAIOSFODNN7EXAMPLE nsec1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq my_secret_pw_99 MIIBOgIBAAJBAL; do
    if printf '%s\n' "${redacted}" | grep -qF "${leak}"; then
      die "self-test failed: redact_log_stream leaked '${leak}'"
    fi
  done

  # 2. check_manifest_contracts negative-path tests
  local bad_nonroot bad_home bad_port bad_webui
  bad_nonroot=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: bad-nonroot\nspec:\n  template:\n    spec:\n      securityContext:\n        runAsNonRoot: true\n      containers:\n      - name: app\n        image: nginx:1.27'
  if (SVC_NAME="bad-nonroot" check_manifest_contracts "${bad_nonroot}" "" "1.0.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted runAsNonRoot without runAsUser"
  fi

  bad_home=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: bad-home\nspec:\n  template:\n    spec:\n      securityContext:\n        runAsUser: 1000\n      containers:\n      - name: app\n        env:\n        - name: HOME\n          value: /root'
  if (SVC_NAME="bad-home" check_manifest_contracts "${bad_home}" "" "1.0.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted HOME=/root under runAsUser 1000"
  fi

  bad_port=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: bad-port\nspec:\n  template:\n    spec:\n      securityContext:\n        runAsUser: 1000\n      containers:\n      - name: app\n        securityContext:\n          capabilities:\n            drop:\n            - ALL\n        ports:\n        - containerPort: 80'
  if (SVC_NAME="bad-port" check_manifest_contracts "${bad_port}" "" "1.0.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted containerPort 80 without NET_BIND_SERVICE"
  fi

  bad_webui=$'---\napiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: open-webui\nspec:\n  template:\n    spec:\n      securityContext:\n        runAsUser: 1001\n      containers:\n      - name: open-webui\n        image: ghcr.io/open-webui/open-webui:v0.14.0'
  if (SVC_NAME="open-webui" check_manifest_contracts "${bad_webui}" "" "0.14.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted open-webui without WEBUI_SECRET_KEY(_FILE)"
  fi

  local tmp_repo
  tmp_repo="$(mktemp -d)"
  mkdir -p "${tmp_repo}/utils/db"
  printf '%s\n' 'const url = process.env.DATABASE_URL;' > "${tmp_repo}/utils/db/db-service.ts"
  local  bad_db=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: tnt86-shopstr\nspec:\n  template:\n    spec:\n      securityContext:\n        runAsUser: 1001\n        runAsNonRoot: true\n      initContainers:\n      - name: init-db\n        env:\n        - name: DATABASE_URL\n          value: postgres://x\n      containers:\n      - name: shopstr\n        image: localhost:32000/tnt86-shopstr:1.0.17'
  if (SVC_NAME="tnt86-shopstr" check_manifest_contracts "${bad_db}" "${tmp_repo}" "1.0.17" 2>/dev/null); then
    rm -rf "${tmp_repo}"
    die "self-test failed: check_manifest_contracts accepted shopstr:1.0.17 without DATABASE_URL on main containers"
  fi
  rm -rf "${tmp_repo}"

  local bad_netpol bad_svc_tport
  bad_netpol=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web-client\nspec:\n  template:\n    metadata:\n      labels:\n        app: web-client\n    spec:\n      securityContext:\n        runAsNonRoot: true\n        runAsUser: 1000\n      containers:\n      - name: web\n        image: nginx:1.27\n        ports:\n        - containerPort: 8080\n---\napiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata:\n  name: web-client\nspec:\n  podSelector:\n    matchLabels:\n      app: web-client\n  ingress:\n  - ports:\n    - port: 80'
  if (SVC_NAME="web-client" check_manifest_contracts "${bad_netpol}" "" "1.0.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted NetworkPolicy ingress port 80 missing from pod containerPorts [8080]"
  fi

  bad_svc_tport=$'---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web-client\nspec:\n  template:\n    metadata:\n      labels:\n        app: web-client\n    spec:\n      securityContext:\n        runAsNonRoot: true\n        runAsUser: 1000\n      containers:\n      - name: web\n        image: nginx:1.27\n        ports:\n        - containerPort: 8080\n---\napiVersion: v1\nkind: Service\nmetadata:\n  name: web-client\nspec:\n  selector:\n    app: web-client\n  ports:\n  - port: 80\n    targetPort: 9090'
  if (SVC_NAME="web-client" check_manifest_contracts "${bad_svc_tport}" "" "1.0.0" 2>/dev/null); then
    die "self-test failed: check_manifest_contracts accepted Service targetPort 9090 missing from pod containerPorts [8080]"
  fi

  local tmp_track
  tmp_track="$(mktemp)"
  printf '%s\n' $'chart-a\tConfigMap\tdefault\tshared-schema\nchart-b\tConfigMap\tdefault\tshared-schema' > "${tmp_track}"
  if (check_cross_chart_resources "${tmp_track}" 2>/dev/null); then
    rm -f "${tmp_track}"
    die "self-test failed: check_cross_chart_resources accepted cross-chart ConfigMap collision in same namespace"
  fi
  printf '%s\n' $'chart-a\tConfigMap\tdefault\tshared-schema\nchart-b\tConfigMap\tother\tshared-schema' > "${tmp_track}"
  if ! (check_cross_chart_resources "${tmp_track}" 2>/dev/null); then
    rm -f "${tmp_track}"
    die "self-test failed: check_cross_chart_resources rejected same ConfigMap name in different namespaces"
  fi
  rm -f "${tmp_track}"

  # 3. docs --check negative drift test
  local expected_doc drifted_doc
  expected_doc="$(render_runbook)"
  drifted_doc="${expected_doc}
DRIFT_MARKER"
  if diff -u <(printf '%s\n' "${drifted_doc}") <(printf '%s\n' "${expected_doc}") >/dev/null 2>&1; then
    die "self-test failed: doc drift check did not detect synthetic drift"
  fi

  log_info "All offline safety-gate self-tests passed"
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

  check_docs_sync

  log_info "=== Release Step 1/4: diagnose ==="
  run_diagnose

  log_info "=== Release Step 2/4: plan all ==="
  run_all_services --dry-run

  if [[ "${apply_mode}" == "1" ]]; then
    export ANTEC_AUTO_ROLLBACK="${ANTEC_AUTO_ROLLBACK:-1}"
    log_info "=== Release Step 3/4: apply non-guarded services (auto-rollback=${ANTEC_AUTO_ROLLBACK}) ==="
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
    local -a failed_services=()
    for svc in "${APP_SERVICES[@]}"; do
      log_info "=== Applying ${svc} ==="
      if ! "${DEPLOY_DIR}/${svc}.sh" --apply "${extra_args[@]}"; then
        log_err "Service apply/verify failed: ${svc} (continuing remaining services)"
        failed_services+=("${svc}")
      fi
    done

    log_info "=== Release Step 4/4: verify ==="
    local verify_rc=0
    run_verify_all || verify_rc=$?
    if [[ "${#failed_services[@]}" -gt 0 || "${verify_rc}" -ne 0 ]]; then
      die "Release finished with failures (apply/verify failed services: ${failed_services[*]:-none}; verify_rc=${verify_rc})"
    fi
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
    check_docs_sync
    if [[ "${plan_target}" == "all" ]]; then
      run_self_test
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
  docs)
    docs_mode="${1:---check}"
    case "${docs_mode}" in
      --check) check_docs_sync; log_info "Runbook ${DEPLOY_DIR}/README.md is in sync" ;;
      --write) render_runbook > "${DEPLOY_DIR}/README.md"; log_info "Wrote ${DEPLOY_DIR}/README.md" ;;
      *) die "Usage: $(basename "$0") docs [--check|--write]" ;;
    esac
    ;;
  self-test)
    run_self_test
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
