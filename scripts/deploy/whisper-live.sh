#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="whisper-live"
CHART_NAME="whisper-live"
DEFAULT_REPO_DIR="${ANTEC_REPO_BASE:-$([[ -d /home/antec/workspace/WhisperLive ]] && echo /home/antec/workspace || echo "${HOME}/git")}/WhisperLive"
IMAGE_REPO="${ANTEC_REGISTRY:-localhost:32000}/whisperlive-gpu"

build_whisper_live() {
  local repo_dir="${REPO_DIR_OVERRIDE:-${DEFAULT_REPO_DIR}}"
  local tag="${TAG_OVERRIDE:-$(awk '/^appVersion:/ {gsub(/["'\'' ]/, "", $2); print $2}' "${CHARTS_ROOT}/${CHART_NAME}/Chart.yaml")}"
  [[ -d "${repo_dir}/.git" ]] || die "Repo not found: ${repo_dir}"
  if [[ "${ALLOW_DIRTY}" == "0" && -n "$(git -C "${repo_dir}" status --porcelain)" ]]; then
    die "Dirty git working tree in ${repo_dir} (commit or pass --allow-dirty)"
  fi
  [[ -d "${repo_dir}/models/large-v3-turbo" ]] || die "Missing ${repo_dir}/models/large-v3-turbo (run setup.sh first)"
  require_cmd python3
  require_cmd docker
  log_info "Checking Python syntax in ${repo_dir}..."
  python3 -m py_compile "${repo_dir}/run_server.py"
  log_info "Building & pushing ${IMAGE_REPO}:${tag}..."
  docker build -t "${IMAGE_REPO}:${tag}" "${repo_dir}"
  verify_registry_ready "${IMAGE_REPO}"
  docker push "${IMAGE_REPO}:${tag}"
}

verify_whisper_live() {
  verify_https_endpoint "whisper.dankapps.app" "/"
  verify_ws_upgrade "whisper-live.dankapps.app"
}

BUILD_FN="build_whisper_live"
VERIFY_FN="verify_whisper_live"

parse_deploy_args "$@"
deploy_helm_service
