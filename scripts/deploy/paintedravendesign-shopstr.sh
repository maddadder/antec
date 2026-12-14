#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="paintedravendesign-shopstr"
CHART_NAME="paintedravendesign-shopstr"
DEFAULT_REPO_DIR="${ANTEC_REPO_BASE:-$([[ -d /home/antec/workspace/paintedravendesign-shopstr ]] && echo /home/antec/workspace || echo "${HOME}/git")}/paintedravendesign-shopstr"
IMAGE_REPO="${ANTEC_REGISTRY:-localhost:32000}/paintedravendesign-shopstr"

build_prd_shopstr() {
  local repo_dir="${REPO_DIR_OVERRIDE:-${DEFAULT_REPO_DIR}}"
  local tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${CHARTS_ROOT}/${CHART_NAME}/Chart.yaml")}"
  [[ -d "${repo_dir}/.git" ]] || die "Repo not found: ${repo_dir}"
  if [[ "${ALLOW_DIRTY}" == "0" && -n "$(git -C "${repo_dir}" status --porcelain)" ]]; then
    die "Dirty git working tree in ${repo_dir} (commit or pass --allow-dirty)"
  fi
  require_cmd npm
  require_cmd docker
  log_info "Running type-check & tests in ${repo_dir}..."
  (cd "${repo_dir}" && npm run type-check && npx jest components/__tests__/dynamic-meta-head.test.tsx)
  log_info "Building & pushing ${IMAGE_REPO}:${tag}..."
  docker build -t "${IMAGE_REPO}:${tag}" "${repo_dir}"
  verify_registry_ready "${IMAGE_REPO}"
  docker push "${IMAGE_REPO}:${tag}"
}

verify_prd_shopstr() {
  local rc=0
  local active_tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${CHARTS_ROOT}/${CHART_NAME}/Chart.yaml")}"
  verify_https_endpoint "paintedravendesign.com" "/" || rc=1
  if curl -sS --max-time 8 "https://paintedravendesign.com/" 2>/dev/null | grep -qE '"/shop/_custom-domain"|Domain Not Configured'; then
    printf '[FAIL] https://paintedravendesign.com/ rendered /shop/_custom-domain (Domain Not Configured)\n' >&2
    rc=1
  fi
  if [[ "${active_tag}" != "1.0.16" ]]; then
    verify_https_endpoint "paintedravendesign.com" "/api/storefront/lookup?domain=paintedravendesign.com" "^(200|404)$" "application/json" || rc=1
  fi
  return "${rc}"
}

BUILD_FN="build_prd_shopstr"
VERIFY_FN="verify_prd_shopstr"

parse_deploy_args "$@"
deploy_helm_service
