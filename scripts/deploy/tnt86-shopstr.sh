#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="tnt86-shopstr"
CHART_NAME="tnt86-shopstr"
TIMEOUT="3m"
DEFAULT_REPO_DIR="${ANTEC_REPO_BASE:-$([[ -d /home/antec/workspace/tnt86-shopstr ]] && echo /home/antec/workspace || echo "${HOME}/git")}/tnt86-shopstr"
IMAGE_REPO="${ANTEC_REGISTRY:-localhost:32000}/tnt86-shopstr"

build_tnt86_shopstr() {
  local repo_dir="${REPO_DIR_OVERRIDE:-${DEFAULT_REPO_DIR}}"
  local tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${CHARTS_ROOT}/${CHART_NAME}/Chart.yaml")}"
  [[ -d "${repo_dir}/.git" ]] || die "Repo not found: ${repo_dir}"
  if [[ "${ALLOW_DIRTY}" == "0" && -n "$(git -C "${repo_dir}" status --porcelain)" ]]; then
    die "Dirty git working tree in ${repo_dir} (commit or pass --allow-dirty)"
  fi
  require_cmd npm
  require_cmd docker
  log_info "Running type-check & lint in ${repo_dir}..."
  (cd "${repo_dir}" && npm run type-check && npm run lint)
  log_info "Building & pushing ${IMAGE_REPO}:${tag}..."
  docker build -t "${IMAGE_REPO}:${tag}" "${repo_dir}"
  verify_registry_ready "${IMAGE_REPO}"
  docker push "${IMAGE_REPO}:${tag}"
}

verify_tnt86_shopstr() {
  local rc=0
  local active_tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${CHARTS_ROOT}/${CHART_NAME}/Chart.yaml")}"
  verify_https_endpoint "tnt86.com" "/" || rc=1
  if curl -sS --max-time 8 "https://tnt86.com/" 2>/dev/null | grep -qE '"/shop/_custom-domain"|Domain Not Configured'; then
    printf '[FAIL] https://tnt86.com/ rendered /shop/_custom-domain (Domain Not Configured)\n' >&2
    rc=1
  fi
  if [[ "${active_tag}" != "1.0.16" ]]; then
    verify_https_endpoint "tnt86.com" "/api/storefront/lookup?domain=tnt86.com" "^(200|404)$" "application/json" || rc=1
  fi
  return "${rc}"
}

BUILD_FN="build_tnt86_shopstr"
VERIFY_FN="verify_tnt86_shopstr"

parse_deploy_args "$@"
deploy_helm_service
