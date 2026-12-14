#!/usr/bin/env bash
# Shared deployment library for reference/antec services.
# Designed for ephemeral operator credentials: defaults to dry-run,
# never passes secrets via --set, and supports stateful backups & rollbacks.

set -euo pipefail
IFS=$'\n\t'

ANTEC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHARTS_ROOT="${ANTEC_ROOT}/charts"
DIAG_SCRIPT="${ANTEC_ROOT}/scripts/diag-readonly.sh"
LOG_DIR="${ANTEC_LOG_DIR:-${ANTEC_ROOT}/logs}"
ANTEC_LOG_OWNER=0

# Defaults (overridden by CLI flags or per-service scripts)
ACTION="deploy"            # deploy | rollback | verify | diagnose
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
TIMEOUT="${ANTEC_TIMEOUT:-2m}"
ROLLBACK_TIMEOUT="${ANTEC_ROLLBACK_TIMEOUT:-90s}"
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

redact_log_stream() {
  sed -u -E \
    -e 's/Bearer [^"[:space:]]+/Bearer [REDACTED]/g' \
    -e 's/([Aa]uthorization:[[:space:]]*)[^[:space:]]+/\1[REDACTED]/g' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/(ghp_|github_pat_|sk-)[A-Za-z0-9_-]{12,}/[REDACTED_TOKEN]/g' \
    -e 's/nsec1[0-9a-z]{20,}/[REDACTED_NSEC]/g' \
    -e 's/(https?:\/\/)[^:@\/[:space:]]+:[^@\/[:space:]]+@/\1[REDACTED]@/g' \
    -e 's/([A-Za-z0-9_.-]*(password|passwd|secret|token|private[-_]?key|access[-_]?key|api[-_]?key|credential|vapid|client-key-data|client-certificate-data|certificate-authority-data)[A-Za-z0-9_.-]*)([[:space:]]*[:=][[:space:]]*)("[^"]*"|'\''[^'\'']*'\''|[^[:space:]]+)/\1\3[REDACTED]/Ig' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/c\[REDACTED_PRIVATE_KEY]'
}

init_deploy_log() {
  if [[ "${ANTEC_NO_LOG:-0}" == "1" ]]; then
    return 0
  fi
  if [[ -z "${ANTEC_LOG_ACTIVE:-}" ]]; then
    mkdir -p "${LOG_DIR}"
    if [[ -z "${ANTEC_LOG_FILE:-}" ]]; then
      ANTEC_LOG_FILE="${LOG_DIR}/deploy-$(date -u +%Y%m%dT%H%M%SZ).log"
    fi
    umask 077
    : > "${ANTEC_LOG_FILE}"
    chmod 600 "${ANTEC_LOG_FILE}"
    export ANTEC_LOG_FILE
    export ANTEC_LOG_ACTIVE=1
    ANTEC_LOG_OWNER=1
    exec > >(tee >(redact_log_stream >> "${ANTEC_LOG_FILE}")) 2>&1
    local git_sha
    git_sha="$(git -C "${ANTEC_ROOT}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
    log_info "Logging (secret-redacted) to ${ANTEC_LOG_FILE} (antec@${git_sha})"
  fi
}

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
  if [[ "${ANTEC_LOG_OWNER}" == "1" ]]; then
    exec 1>&- 2>&-
    sleep 0.1
  fi
}
trap antec_cleanup_ephemeral EXIT

init_ephemeral_auth() {
  local -a kube_paths=()
  if [[ -n "${ANTEC_KUBECONFIG:-}" ]]; then
    export KUBECONFIG="${ANTEC_KUBECONFIG}"
  fi
  if [[ -n "${ANTEC_DOCKER_CONFIG:-}" ]]; then
    export DOCKER_CONFIG="${ANTEC_DOCKER_CONFIG}"
  fi
  if [[ -n "${KUBECONFIG:-}" ]]; then
    IFS=':' read -r -a kube_paths <<< "${KUBECONFIG}"
  elif [[ -f "${HOME}/.kube/config" ]]; then
    kube_paths=("${HOME}/.kube/config")
  fi

  local kc mode
  for kc in "${kube_paths[@]:-}"; do
    [[ -n "${kc}" && -f "${kc}" ]] || continue
    mode="$(stat -c '%a' "${kc}" 2>/dev/null || echo "")"
    if [[ "${mode}" =~ ^[0-7]+$ ]] && (( (8#${mode} & 8#177) != 0 )); then
      log_warn "Kubeconfig (${kc}) permissions are ${mode} (looser than 0600); recommend chmod 600"
    fi
  done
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
  --diagnose              Capture read-only cluster/cert/ollama TLS snapshot into log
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
      --diagnose)          ACTION="diagnose"; shift ;;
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
    local sz integrity
    sz="$(stat -c '%s' "${out_file}" 2>/dev/null || wc -c < "${out_file}")"
    if command -v sqlite3 >/dev/null 2>&1; then
      integrity="$(sqlite3 "${out_file}" "PRAGMA integrity_check;" 2>/dev/null | head -n1 || echo "error")"
      [[ "${integrity}" == "ok" ]] || die "SQLite backup integrity_check failed for ${out_file}: ${integrity}"
      log_info "SQLite backup saved: ${out_file} (${sz} bytes, PRAGMA integrity_check=${integrity})"
    else
      log_info "SQLite backup saved: ${out_file} (${sz} bytes, local sqlite3 missing for integrity_check)"
    fi
  else
    log_warn "sqlite3 not in container or DB missing at ${container_db_path}; trying raw tar copy"
    if kubectl exec -n "${NAMESPACE}" "${pod}" -- tar cf - -C "$(dirname "${container_db_path}")" "$(basename "${container_db_path}")" > "${out_file%.sqlite.bak}.tar" 2>/dev/null; then
      rm -f "${out_file}"
      chmod 600 "${out_file%.sqlite.bak}.tar"
      local sz
      sz="$(stat -c '%s' "${out_file%.sqlite.bak}.tar" 2>/dev/null || wc -c < "${out_file%.sqlite.bak}.tar")"
      log_info "Raw tar backup saved: ${out_file%.sqlite.bak}.tar (${sz} bytes)"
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
  local content_type_re="${4:-}"
  local max_attempts="${ANTEC_VERIFY_RETRIES:-4}"
  local attempt=1 tls_rc probe code ctype
  tls_rc="$(timeout 8 openssl s_client -connect "${host}:443" -servername "${host}" </dev/null 2>/dev/null | grep -E 'Verify return code:' | head -n1 | xargs || echo "TLS_ERR")"
  while true; do
    probe="$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}\t%{content_type}' "https://${host}${path}" 2>/dev/null || true)"
    code="${probe%%$'\t'*}"
    ctype="${probe#*$'\t'}"
    code="${code:-000}"
    [[ "${probe}" == *$'\t'* ]] || ctype=""
    if [[ "${tls_rc}" == *"0 (ok)"* ]] && [[ "${code}" =~ ${expected_re} ]] && { [[ -z "${content_type_re}" ]] || [[ "${ctype}" =~ ${content_type_re} ]]; }; then
      printf '[PASS] https://%s%s (HTTP %s, %s)\n' "${host}" "${path}" "${code}" "${tls_rc}"
      return 0
    fi
    if (( attempt < max_attempts )) && [[ "${code}" =~ ^(000|502|503|504)$ ]]; then
      attempt=$((attempt + 1))
      sleep 4
      continue
    fi
    printf '[FAIL] https://%s%s (HTTP %s, content-type=%s, %s)\n' "${host}" "${path}" "${code}" "${ctype:-none}" "${tls_rc}" >&2
    return 1
  done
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
  local max_attempts="${ANTEC_VERIFY_RETRIES:-4}"
  local attempt=1 tls_rc code
  tls_rc="$(timeout 8 openssl s_client -connect "${host}:443" -servername "${host}" </dev/null 2>/dev/null | grep -E 'Verify return code:' | head -n1 | xargs || echo "TLS_ERR")"
  while true; do
    code="$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}' "https://${host}/" 2>/dev/null || true)"
    code="${code:-000}"
    if [[ "${tls_rc}" == *"0 (ok)"* ]] && [[ "${code}" =~ ^(101|200|400|426)$ ]]; then
      printf '[PASS] wss://%s/ endpoint reachable (HTTP %s, %s)\n' "${host}" "${code}" "${tls_rc}"
      return 0
    fi
    if (( attempt < max_attempts )) && [[ "${code}" =~ ^(000|502|503|504)$ ]]; then
      attempt=$((attempt + 1))
      sleep 4
      continue
    fi
    printf '[FAIL] wss://%s/ endpoint check failed (HTTP %s, %s)\n' "${host}" "${code}" "${tls_rc}" >&2
    return 1
  done
}

verify_registry_ready() {
  local image_repo="$1"
  local reg="${image_repo%%/*}"
  if [[ "${reg}" == localhost:* || "${reg}" == 127.0.0.1:* ]]; then
    if ! curl -sf --max-time 3 "http://${reg}/v2/" >/dev/null 2>&1; then
      die "Loopback registry http://${reg}/v2/ is not reachable. Start a tunnel first: kubectl port-forward -n container-registry svc/registry 32000:5000 (or ssh -N -L 32000:127.0.0.1:32000 <node>)"
    fi
  fi
}

check_manifest_contracts() {
  local rendered="$1"
  local repo_dir="${2:-}"
  local target_tag="${3:-}"
  command -v python3 >/dev/null 2>&1 || return 0

  ANTEC_RENDERED_MANIFEST="${rendered}" python3 - "${SVC_NAME}" "${repo_dir}" "${target_tag}" <<'PY'
import os
import re
import sys

svc_name = sys.argv[1]
repo_dir = sys.argv[2]
target_tag = sys.argv[3]
raw = os.environ.get("ANTEC_RENDERED_MANIFEST", "")

workload_kinds = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Pod"}
errors = []
warnings = []

has_any_nonroot = False
has_any_uid = False
has_db_env_or_envfrom = False

for doc in re.split(r"(?m)^---\s*$", raw):
    kind_m = re.search(r"(?m)^kind:\s*(\S+)", doc)
    if not kind_m or kind_m.group(1) not in workload_kinds:
        continue
    name_m = re.search(r"(?m)^  name:\s*(\S+)", doc)
    doc_name = f"{kind_m.group(1)}/{name_m.group(1) if name_m else svc_name}"

    nonroot = bool(re.search(r"(?m)^\s*runAsNonRoot:\s*true\b", doc))
    uids = [int(m.group(1)) for m in re.finditer(r"(?m)^\s*runAsUser:\s*(\d+)\b", doc)]
    if nonroot:
        has_any_nonroot = True
    if any(u > 0 for u in uids):
        has_any_uid = True

    if nonroot and not any(u > 0 for u in uids):
        errors.append(f"{doc_name}: sets runAsNonRoot: true without numeric runAsUser > 0")

    if any(u > 0 for u in uids):
        if re.search(r"(?ms)-\s*name:\s*HOME\s*\n\s*value:\s*[\"']?/root(?:/|[\"']?\s*$)", doc):
            errors.append(f"{doc_name}: sets HOME=/root under non-root runAsUser {uids}")

    if re.search(r"image:\s*[\"']?ghcr\.io/open-webui/open-webui:", doc) and any(u > 0 for u in uids):
        if not re.search(r"\bWEBUI_SECRET_KEY(?:_FILE)?\b", doc):
            errors.append(f"{doc_name}: open-webui with runAsUser > 0 requires WEBUI_SECRET_KEY or WEBUI_SECRET_KEY_FILE")

    if any(u > 0 for u in uids) and re.search(r"(?ms)drop:\s*\n\s*-\s*ALL\b", doc):
        if not re.search(r"(?ms)add:\s*\n(?:\s*-\s*[^\n]+\n)*?\s*-\s*NET_BIND_SERVICE\b", doc):
            for pm in re.finditer(r"(?m)^\s*-?\s*containerPort:\s*(\d+)\b", doc):
                port = int(pm.group(1))
                if port < 1024:
                    errors.append(
                        f"{doc_name}: sets runAsUser > 0 with capabilities.drop: [ALL] (no NET_BIND_SERVICE) and containerPort {port} < 1024"
                    )

    containers_section = doc
    cm = re.search(r"(?m)^([ \t]*)containers:\s*$", doc)
    if cm:
        containers_section = doc[cm.start():]
    if re.search(r"\bDATABASE_URL\b|\benvFrom:", containers_section):
        has_db_env_or_envfrom = True

try:
    import yaml
except ImportError as exc:
    print(f"[ERROR] PyYAML (python3-yaml) is required for manifest contract checks: {exc}", file=sys.stderr)
    sys.exit(1)

pod_templates = []
services = []
netpols = []
for doc in yaml.safe_load_all(raw):
    if not isinstance(doc, dict):
        continue
    kind = doc.get("kind")
    if not kind:
        continue
    mname = str((doc.get("metadata") or {}).get("name") or svc_name)
    spec = doc.get("spec") or {}
    if kind in ("Deployment", "StatefulSet"):
        tpl = spec.get("template") or {}
        labels = {str(k): str(v) for k, v in ((tpl.get("metadata") or {}).get("labels") or {}).items()}
        cports = set()
        for c in ((tpl.get("spec") or {}).get("containers") or []):
            if isinstance(c, dict):
                for p in (c.get("ports") or []):
                    if isinstance(p, dict):
                        cp = p.get("containerPort")
                        if isinstance(cp, int):
                            cports.add(cp)
                        elif isinstance(cp, str) and cp.isdigit():
                            cports.add(int(cp))
        pod_templates.append((f"{kind}/{mname}", labels, cports))
    elif kind == "Service":
        sel = {str(k): str(v) for k, v in (spec.get("selector") or {}).items()}
        tports = []
        for p in (spec.get("ports") or []):
            if isinstance(p, dict):
                tp = p.get("targetPort")
                if isinstance(tp, int):
                    tports.append(tp)
                elif isinstance(tp, str) and tp.isdigit():
                    tports.append(int(tp))
        services.append((mname, sel, tports))
    elif kind == "NetworkPolicy":
        ml = {str(k): str(v) for k, v in ((spec.get("podSelector") or {}).get("matchLabels") or {}).items()}
        iports = []
        for rule in (spec.get("ingress") or []):
            if isinstance(rule, dict):
                for p in (rule.get("ports") or []):
                    if isinstance(p, dict):
                        pv = p.get("port")
                        if isinstance(pv, int):
                            iports.append(pv)
                        elif isinstance(pv, str) and pv.isdigit():
                            iports.append(int(pv))
        netpols.append((mname, ml, iports))

for sname, sel, tports in services:
    if not sel or not tports:
        continue
    matched = [p for p in pod_templates if all(p[1].get(k) == v for k, v in sel.items())]
    for pod_name, _, cports in matched:
        for tp in tports:
            if tp not in cports:
                errors.append(
                    f"Service/{sname}: targetPort {tp} is missing from matched {pod_name} containerPorts {sorted(cports)}"
                )

for npname, ml, iports in netpols:
    if not ml or not iports:
        continue
    matched = [p for p in pod_templates if all(p[1].get(k) == v for k, v in ml.items())]
    for pod_name, _, cports in matched:
        for ip in iports:
            if ip not in cports:
                errors.append(
                    f"NetworkPolicy/{npname}: ingress port {ip} is missing from matched {pod_name} containerPorts {sorted(cports)}"
                )

if repo_dir and os.path.isdir(repo_dir):
    dockerfile = os.path.join(repo_dir, "Dockerfile")
    if os.path.isfile(dockerfile):
        with open(dockerfile, "r", encoding="utf-8", errors="replace") as fh:
            users = re.findall(r"(?mi)^\s*USER\s+(\S+)", fh.read())
        if users and users[-1].lower() not in ("root", "0"):
            if not (has_any_nonroot and has_any_uid):
                errors.append(
                    f"{svc_name}: Dockerfile USER is '{users[-1]}' (non-root) but rendered manifest lacks runAsNonRoot: true + numeric runAsUser > 0"
                )
    db_file = os.path.join(repo_dir, "utils", "db", "db-service.ts")
    if os.path.isfile(db_file):
        with open(db_file, "r", encoding="utf-8", errors="replace") as fh:
            if "DATABASE_URL" in fh.read() and not has_db_env_or_envfrom:
                if target_tag == "1.0.16":
                    print(
                        f"[INFO]  {svc_name}: pinned to 1.0.16 (1.0.17+ requires DATABASE_URL or envFrom)",
                        file=sys.stderr,
                    )
                else:
                    errors.append(
                        f"{svc_name}:{target_tag or 'latest'} requires DATABASE_URL in utils/db/db-service.ts, but rendered manifest defines no DATABASE_URL or envFrom"
                    )

for w in warnings:
    print(f"[WARN]  {w}", file=sys.stderr)
if errors:
    for e in errors:
        print(f"[ERROR] Manifest contract failed: {e}", file=sys.stderr)
    sys.exit(1)
PY
}

check_k8s_refs_exist() {
  local rendered="$1"
  command -v python3 >/dev/null 2>&1 || return 0
  local refs
  refs="$(ANTEC_RENDERED_MANIFEST="${rendered}" python3 - <<'PY'
import os, re
raw = os.environ.get("ANTEC_RENDERED_MANIFEST", "")
seen = set()
for m in re.finditer(r"(?m)(secretKeyRef|configMapKeyRef):\s*\n(?:[ \t]+[^\n]+\n){0,3}[ \t]+name:\s*[\"']?([A-Za-z0-9_.-]+)[\"']?", raw):
    kind = "secret" if m.group(1) == "secretKeyRef" else "configmap"
    key = (kind, m.group(2))
    if key not in seen:
        seen.add(key)
        print(f"{kind}\t{m.group(2)}")
PY
)"
  [[ -n "${refs}" ]] || return 0
  local kind name
  while IFS=$'\t' read -r kind name; do
    [[ -n "${kind}" && -n "${name}" ]] || continue
    if ! kubectl get "${kind}" "${name}" -n "${NAMESPACE}" >/dev/null 2>&1; then
      die "Missing ${kind}/${name} in namespace ${NAMESPACE} (referenced by ${RELEASE_NAME})"
    fi
  done <<< "${refs}"
}

log_post_deploy_snapshot() {
  log_info "--- Post-deploy snapshot (ns=${NAMESPACE}) ---"
  kubectl get pods,certificates,ingress -n "${NAMESPACE}" -o wide 2>&1 || true
  log_info "--- Recent warning events (ns=${NAMESPACE}) ---"
  kubectl get events -n "${NAMESPACE}" --field-selector type=Warning --sort-by='.lastTimestamp' 2>&1 | tail -n 20 || true
  if [[ -n "${RELEASE_NAME:-}" ]]; then
    local rel_pods rp
    rel_pods="$(kubectl get pods -n "${NAMESPACE}" -l "app.kubernetes.io/instance=${RELEASE_NAME}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
    while IFS= read -r rp; do
      [[ -n "${rp}" ]] || continue
      log_info "--- Pre-rollback pod logs: ${rp} ---"
      kubectl logs "${rp}" -n "${NAMESPACE}" --all-containers --previous --tail=40 2>&1 | redact_log_stream || true
      kubectl logs "${rp}" -n "${NAMESPACE}" --all-containers --tail=40 2>&1 | redact_log_stream || true
    done <<< "${rel_pods}"
  fi
}

wait_for_release_ready() {
  local release="$1"
  local ns="$2"
  local timeout_dur="${3:-2m}"
  local max_secs=120
  if [[ "${timeout_dur}" =~ ^([0-9]+)m$ ]]; then
    max_secs=$((BASH_REMATCH[1] * 60))
  elif [[ "${timeout_dur}" =~ ^([0-9]+)s$ ]]; then
    max_secs="${BASH_REMATCH[1]}"
  fi

  local workloads wl
  workloads="$(kubectl get deploy,sts -n "${ns}" -l "app.kubernetes.io/instance=${release}" -o name 2>/dev/null || true)"
  if [[ -z "${workloads}" ]]; then
    workloads="$(kubectl get deploy,sts -n "${ns}" -o name 2>/dev/null | grep -E "/${release}(-|$)" || true)"
  fi
  [[ -n "${workloads}" ]] || return 0

  local start_ts now_ts elapsed bad_state
  start_ts="$(date +%s)"
  while true; do
    local all_ready=1
    while IFS= read -r wl; do
      [[ -n "${wl}" ]] || continue
      if ! kubectl rollout status "${wl}" -n "${ns}" --timeout=5s >/dev/null 2>&1; then
        all_ready=0
      fi
    done <<< "${workloads}"

    if [[ "${all_ready}" == "1" ]]; then
      return 0
    fi

    now_ts="$(date +%s)"
    elapsed=$((now_ts - start_ts))

    # Fast-fail after 25s grace if any NEW pod created during this rollout hits a terminal waiting reason
    if [[ "${elapsed}" -ge 25 ]]; then
      local pods_json
      pods_json="$(kubectl get pods -n "${ns}" -l "app.kubernetes.io/instance=${release}" -o json 2>/dev/null || true)"
      bad_state="$(ANTEC_PODS_JSON="${pods_json}" python3 - "${start_ts}" <<'PY' 2>/dev/null || true
import datetime, json, os, sys
start_ts = int(sys.argv[1]) - 5
bad_reasons = {"CrashLoopBackOff", "CreateContainerConfigError", "ImagePullBackOff", "ErrImagePull", "InvalidImageName"}
raw_json = os.environ.get("ANTEC_PODS_JSON", "")
if not raw_json:
    sys.exit(0)
data = json.loads(raw_json)
for pod in data.get("items", []):
    cts = pod.get("metadata", {}).get("creationTimestamp", "")
    if not cts:
        continue
    ts = int(datetime.datetime.fromisoformat(cts.replace("Z", "+00:00")).timestamp())
    if ts < start_ts:
        continue
    for cs in pod.get("status", {}).get("containerStatuses", []) + pod.get("status", {}).get("initContainerStatuses", []):
        reason = cs.get("state", {}).get("waiting", {}).get("reason", "")
        if reason in bad_reasons:
            print(f"{pod['metadata']['name']} ({reason})")
            sys.exit(0)
PY
)"
      if [[ -n "${bad_state}" ]]; then
        log_err "Fast-failing rollout for ${release}: pod ${bad_state}"
        return 1
      fi
    fi

    if [[ "${elapsed}" -ge "${max_secs}" ]]; then
      log_err "Rollout timed out after ${elapsed}s for ${release}"
      return 1
    fi
    sleep 5
  done
}

run_diagnose() {
  init_deploy_log
  init_ephemeral_auth
  log_info "=== Read-only cluster & TLS diagnostics ($(date -u +%Y-%m-%dT%H:%M:%SZ)) ==="

  if check_cluster_reachable; then
    local ctx
    ctx="$(kubectl config current-context 2>/dev/null || echo "unknown")"
    log_info "kubectl context: ${ctx}"

    if command -v helm >/dev/null 2>&1; then
      log_info "--- helm list -A -a ---"
      helm list -A -a 2>&1 || true
    fi

    log_info "--- kubectl get pods,pvc,ingress,certificate,order,challenge -A ---"
    kubectl get pods,pvc,ingress,certificate,order,challenge -A 2>&1 || true

    log_info "--- Postgres operator & DB services (kubectl get postgresql,svc -A) ---"
    kubectl get postgresql,svc -A 2>&1 || true

    log_info "--- Non-Running pods in default (describe + logs) ---"
    local bad_pods bad_pod
    bad_pods="$(kubectl get pods -n default --no-headers 2>/dev/null | awk '$3 != "Running" && $3 != "Completed" {print $1}' || true)"
    if [[ -n "${bad_pods}" ]]; then
      while IFS= read -r bad_pod; do
        [[ -n "${bad_pod}" ]] || continue
        log_info ">>> kubectl describe pod ${bad_pod} -n default"
        kubectl describe pod "${bad_pod}" -n default 2>&1 | redact_log_stream || true
        log_info ">>> kubectl logs ${bad_pod} -n default --all-containers --previous --tail=60"
        kubectl logs "${bad_pod}" -n default --all-containers --previous --tail=60 2>&1 | redact_log_stream || true
        log_info ">>> kubectl logs ${bad_pod} -n default --all-containers --tail=60 (current)"
        kubectl logs "${bad_pod}" -n default --all-containers --tail=60 2>&1 | redact_log_stream || true
      done <<< "${bad_pods}"
    else
      log_info "All pods in default are Running/Completed"
    fi

    log_info "--- Recent cluster Warning events ---"
    kubectl get events -A --field-selector type=Warning --sort-by='.lastTimestamp' 2>&1 | tail -n 30 || true

    log_info "--- Node capacity, conditions & GPU allocation (kubectl describe nodes) ---"
    kubectl describe nodes 2>&1 || true

    log_info "--- Container registry state (container-registry) ---"
    kubectl get deploy,svc,ingress,pvc,netpol -n container-registry -o wide 2>&1 || true
    kubectl get svc,ingress -n container-registry -o yaml 2>&1 | redact_log_stream || true

    log_info "--- whisper-live Deployment, ReplicaSet & pod status summary ---"
    kubectl get deploy,rs -n default -l app.kubernetes.io/name=whisper-live -o wide 2>&1 || true
    kubectl describe deploy whisper-live -n default 2>&1 || true
    kubectl get pods -n default -l app.kubernetes.io/name=whisper-live --no-headers 2>&1 | awk '{print $3}' | sort | uniq -c || true
    local sample_dead_pod
    sample_dead_pod="$(kubectl get pods -n default -l app.kubernetes.io/name=whisper-live --no-headers 2>/dev/null | awk '($3=="ContainerStatusUnknown" || $3=="Unknown") && !found {print $1; found=1}' || true)"
    if [[ -n "${sample_dead_pod}" ]]; then
      log_info "--- Sample dead whisper-live pod (${sample_dead_pod}) ---"
      kubectl describe pod "${sample_dead_pod}" -n default 2>&1 || true
    fi

    if command -v helm >/dev/null 2>&1; then
      log_info "--- Live Helm values summary (redacted) ---"
      local rel
      for rel in tnt86-nostr-rs-relay paintedravendesign-nostr-rs-relay tnt86-shopstr paintedravendesign-shopstr whisper-live open-webui mollysocket ddns-route53; do
        if helm status "${rel}" -n default >/dev/null 2>&1; then
          log_info ">>> helm get values ${rel} -n default -a"
          helm get values "${rel}" -n default -a 2>&1 | redact_log_stream || true
        else
          log_info ">>> helm release ${rel} (ns=default): not installed"
        fi
      done
    fi

    log_info "--- ollama.dankapps.app / dankapps-app-gcloud-dns-tls cluster state ---"
    kubectl get ingress -A -o wide 2>&1 | grep -E 'NAMESPACE|ollama|open-webui|dankapps' || true
    kubectl describe ingress open-webui -n default 2>&1 || true
    kubectl describe certificate dankapps-app-gcloud-dns -n default 2>&1 || true
    kubectl get secret dankapps-app-gcloud-dns-tls -n default -o jsonpath='{.metadata.namespace}{"/"}{.metadata.name}{"\ttype="}{.type}{"\n"}' 2>&1 || true
    local cert_b64
    cert_b64="$(kubectl get secret dankapps-app-gcloud-dns-tls -n default -o jsonpath='{.data.tls\.crt}' 2>/dev/null || true)"
    if [[ -n "${cert_b64}" ]]; then
      log_info "--- secret/dankapps-app-gcloud-dns-tls (default) public cert info ---"
      printf '%s' "${cert_b64}" | base64 -d 2>/dev/null | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>&1 || true
    else
      log_warn "secret/dankapps-app-gcloud-dns-tls not found or empty in namespace default"
    fi
  else
    log_warn "Cluster unreachable; skipping in-cluster kubectl/helm snapshot"
  fi

  log_info "--- External TLS probe: ollama.dankapps.app:443 ---"
  local sclient_out
  sclient_out="$(timeout 8 openssl s_client -connect ollama.dankapps.app:443 -servername ollama.dankapps.app </dev/null 2>/dev/null || true)"
  printf '%s\n' "${sclient_out}" | grep -E 'Verify return code:|subject=|issuer=' || true
  printf '%s\n' "${sclient_out}" | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>/dev/null || true
  log_info "--- External HTTP probe: https://ollama.dankapps.app/ ---"
  curl -sSI --max-time 8 https://ollama.dankapps.app/ 2>&1 | head -n 15 || true
}

deploy_helm_service() {
  init_deploy_log
  init_ephemeral_auth
  require_cmd helm

  local chart_dir="${CHARTS_ROOT}/${CHART_NAME}"
  [[ -d "${chart_dir}" ]] || die "Chart directory not found: ${chart_dir}"

  if [[ "${ACTION}" == "diagnose" ]]; then
    run_diagnose
    return 0
  fi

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
  if [[ "${has_local_values}" == "0" && ( "${APPLY}" == "0" || "${REUSE_VALUES}" == "1" ) && "${#DRY_RUN_PLACEHOLDER_ARGS[@]}" -gt 0 ]]; then
    log_info "No values.local.yaml present; using lint/template placeholders (not passed to helm upgrade)"
    render_args+=("${DRY_RUN_PLACEHOLDER_ARGS[@]}")
  fi

  log_info "Linting chart: ${chart_dir}"
  helm lint "${chart_dir}" "${render_args[@]}"

  log_info "Rendering template: ${RELEASE_NAME} (${chart_dir})"
  local rendered
  rendered="$(helm template "${RELEASE_NAME}" "${chart_dir}" -n "${NAMESPACE}" "${render_args[@]}")"
  printf '%s\n' "${rendered}" >/dev/null

  if printf '%s\n' "${rendered}" | grep -q '192\.168\.8\.103'; then
    die "Stale registry IP 192.168.8.103 found in rendered manifests for ${SVC_NAME}; expected ${ANTEC_REGISTRY:-localhost:32000}"
  fi

  local target_tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${chart_dir}/Chart.yaml")}"
  check_manifest_contracts "${rendered}" "${REPO_DIR_OVERRIDE:-${DEFAULT_REPO_DIR}}" "${target_tag}"

  if [[ -n "${ANTEC_RESOURCE_TRACK_FILE:-}" ]] && command -v python3 >/dev/null 2>&1; then
    ANTEC_RENDERED_MANIFEST="${rendered}" python3 - "${SVC_NAME}" "${NAMESPACE}" "${ANTEC_RESOURCE_TRACK_FILE}" <<'PY'
import os, sys, yaml

svc_name, default_ns, track_file = sys.argv[1], sys.argv[2], sys.argv[3]
raw = os.environ.get("ANTEC_RENDERED_MANIFEST", "")
tracked_kinds = {"ConfigMap", "Secret", "Service", "Deployment", "StatefulSet", "Ingress"}

with open(track_file, "a", encoding="utf-8") as fh:
    for doc in yaml.safe_load_all(raw):
        if not isinstance(doc, dict):
            continue
        kind = doc.get("kind")
        if kind not in tracked_kinds:
            continue
        meta = doc.get("metadata") or {}
        name = meta.get("name")
        if not name:
            continue
        ns = meta.get("namespace") or default_ns
        fh.write(f"{svc_name}\t{kind}\t{ns}\t{name}\n")
PY
  fi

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

  log_info "Running pre-apply kubectl diff summary for ${RELEASE_NAME}..."
  local diff_out diff_rc=0
  diff_out="$(printf '%s\n' "${rendered}" | kubectl diff -n "${NAMESPACE}" -f - 2>&1)" || diff_rc=$?
  if [[ "${diff_rc}" -eq 0 ]]; then
    log_info "kubectl diff summary: no changes (rc=0)"
  elif [[ "${diff_rc}" -eq 1 ]]; then
    log_info "kubectl diff summary: changes detected (rc=1)"
    printf '%s\n' "${diff_out}" | grep -E '^(diff |--- |\+\+\+ |@@ )' | head -n 40 || true
  else
    log_warn "kubectl diff returned rc=${diff_rc} (continuing with helm upgrade)"
  fi

  if [[ -n "${STATEFUL_BACKUP_FN}" ]]; then
    "${STATEFUL_BACKUP_FN}"
  fi

  check_k8s_refs_exist "${rendered}"

  local upgrade_args=(upgrade --install "${RELEASE_NAME}" "${chart_dir}" -n "${NAMESPACE}")
  if [[ "${REUSE_VALUES}" == "1" ]]; then
    upgrade_args+=(--reuse-values)
  fi
  upgrade_args+=("${helm_args[@]}")

  log_info "Deploying ${RELEASE_NAME} (ns=${NAMESPACE}, rollout timeout=${TIMEOUT})..."
  local upgrade_start_ts
  upgrade_start_ts="$(date +%s)"
  if ! helm "${upgrade_args[@]}"; then
    log_err "Helm upgrade failed for ${RELEASE_NAME}"
    log_post_deploy_snapshot
    if [[ -n "${prev_rev}" ]]; then
      if [[ "${ANTEC_AUTO_ROLLBACK:-0}" == "1" ]]; then
        log_warn "Auto-rolling back ${RELEASE_NAME} to revision ${prev_rev} (timeout=${ROLLBACK_TIMEOUT})"
        helm rollback "${RELEASE_NAME}" "${prev_rev}" -n "${NAMESPACE}" --wait --timeout "${ROLLBACK_TIMEOUT}" || true
      else
        log_warn "To roll back manually: $0 --rollback ${prev_rev}"
      fi
    fi
    return 1
  fi

  # If a StatefulSet pod was already in CrashLoopBackOff/Error before this upgrade, delete the stale pod so StatefulSet immediately recreates it with the new template.
  local stale_sts_pods stale_pod pods_raw_json
  pods_raw_json="$(kubectl get pods -n "${NAMESPACE}" -l "app.kubernetes.io/instance=${RELEASE_NAME}" -o json 2>/dev/null || true)"
  stale_sts_pods="$(ANTEC_PODS_JSON="${pods_raw_json}" python3 - "${upgrade_start_ts}" <<'PY' 2>/dev/null || true
import datetime, json, os, sys
cutoff = int(sys.argv[1])
raw = os.environ.get("ANTEC_PODS_JSON", "")
if not raw:
    sys.exit(0)
for pod in json.loads(raw).get("items", []):
    owners = [o.get("kind", "") for o in pod.get("metadata", {}).get("ownerReferences", [])]
    if "StatefulSet" not in owners:
        continue
    cts = pod.get("metadata", {}).get("creationTimestamp", "")
    if not cts:
        continue
    ts = int(datetime.datetime.fromisoformat(cts.replace("Z", "+00:00")).timestamp())
    if ts >= cutoff:
        continue
    for cs in pod.get("status", {}).get("containerStatuses", []):
        reason = cs.get("state", {}).get("waiting", {}).get("reason", "")
        if reason in ("CrashLoopBackOff", "Error", "CreateContainerConfigError"):
            print(pod["metadata"]["name"])
            break
PY
)"
  while IFS= read -r stale_pod; do
    [[ -n "${stale_pod}" ]] || continue
    log_info "Deleting stale crashing StatefulSet pod ${stale_pod} so ${RELEASE_NAME} recreates it with updated template"
    kubectl delete pod "${stale_pod}" -n "${NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
  done <<< "${stale_sts_pods}"

  if ! wait_for_release_ready "${RELEASE_NAME}" "${NAMESPACE}" "${TIMEOUT}"; then
    log_err "Rollout failed for ${RELEASE_NAME}"
    log_post_deploy_snapshot
    if [[ -n "${prev_rev}" ]]; then
      if [[ "${ANTEC_AUTO_ROLLBACK:-0}" == "1" ]]; then
        log_warn "Auto-rolling back ${RELEASE_NAME} to revision ${prev_rev} (timeout=${ROLLBACK_TIMEOUT})"
        helm rollback "${RELEASE_NAME}" "${prev_rev}" -n "${NAMESPACE}" --wait --timeout "${ROLLBACK_TIMEOUT}" || true
      else
        log_warn "To roll back manually: $0 --rollback ${prev_rev}"
      fi
    fi
    return 1
  fi

  log_info "Deployment succeeded for ${RELEASE_NAME}"
  log_post_deploy_snapshot
  if [[ -n "${VERIFY_FN}" ]]; then
    if ! "${VERIFY_FN}"; then
      log_err "Post-deploy verification failed for ${RELEASE_NAME}"
      if [[ -n "${prev_rev}" && "${ANTEC_AUTO_ROLLBACK:-0}" == "1" ]]; then
        log_warn "Auto-rolling back ${RELEASE_NAME} to revision ${prev_rev} after verify failure (timeout=${ROLLBACK_TIMEOUT})"
        helm rollback "${RELEASE_NAME}" "${prev_rev}" -n "${NAMESPACE}" --wait --timeout "${ROLLBACK_TIMEOUT}" || true
      fi
      return 1
    fi
  fi
}
