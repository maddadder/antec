#!/usr/bin/env bash
# install-hermes.sh -- pinned, SHA-256 verified Hermes Agent install for antec-sandbox.
# Installs code into <prefix> (/opt/hermes-agent) and launcher into /usr/local/bin/hermes.
# Runtime state (~/.hermes) is NOT baked into the image.
set -euo pipefail

HERMES_COMMIT="fa4ed19da3468434d00d4bbc216f0790d57ea40c"
HERMES_VERSION="0.23.4+466.gfa4ed19"
INSTALLER_SHA256="c73dad4dcf7c9ecadb98578e28cc763d23d7be3fa1b513545319038795493214"
REPO_URL="https://github.com/NousResearch/hermes-agent.git"

PREFIX="${1:?usage: install-hermes.sh <prefix>}"
BIN_DIR="${HERMES_BIN_DIR:-/usr/local/bin}"
[[ ! -e "$PREFIX" ]] || { echo "install-hermes: $PREFIX exists" >&2; exit 1; }

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/home" "$SCRATCH/hermes-home"

# 1. Fetch & SHA-256 verify upstream installer
curl -fsSL -o "$SCRATCH/install.sh" \
  "https://raw.githubusercontent.com/NousResearch/hermes-agent/$HERMES_COMMIT/scripts/install.sh"
echo "$INSTALLER_SHA256  $SCRATCH/install.sh" | sha256sum -c -

# 2. Shallow-fetch ONLY the pinned commit
git init -q "$PREFIX"
git -C "$PREFIX" remote add origin "$REPO_URL"
git -C "$PREFIX" fetch --depth 1 origin "$HERMES_COMMIT"
git -C "$PREFIX" -c advice.detachedHead=false checkout --detach FETCH_HEAD

STATE_ROOT="$(dirname "$PREFIX")"
export UV_CACHE_DIR="${UV_CACHE_DIR:-${TMPDIR:-/tmp}/hermes-uv-cache}"
for stage in venv python-deps products; do
  env -u HERMES_HOME HOME="$SCRATCH/home" HERMES_HOME="$STATE_ROOT" \
    HERMES_RUNTIME_DIR="$STATE_ROOT/tools" \
    HERMES_REPO_URL="$REPO_URL" HERMES_INSTALL_VERBOSE=1 \
    bash "$SCRATCH/install.sh" --stage "$stage" --dir "$PREFIX" \
    --hermes-home "$STATE_ROOT" --non-interactive --skip-browser --skip-computer-use
done

[[ "$(git -C "$PREFIX" rev-parse HEAD)" == "$HERMES_COMMIT" ]] || \
  { echo "install-hermes: $PREFIX not at $HERMES_COMMIT" >&2; exit 1; }

# 3. Strip build-time runtime dirs from STATE_ROOT, keep installs/tools
rm -rf "$STATE_ROOT/cron" "$STATE_ROOT/sessions" "$STATE_ROOT/logs" \
  "$STATE_ROOT/pairing" "$STATE_ROOT/hooks" "$STATE_ROOT/image_cache" \
  "$STATE_ROOT/audio_cache" "$STATE_ROOT/memories" "$STATE_ROOT/skills" \
  "$STATE_ROOT/telemetry" "$STATE_ROOT/.env" "$STATE_ROOT/config.yaml" \
  "$PREFIX/tests" "$PREFIX/website" "$PREFIX/contributors" "$PREFIX/evals"
[[ -d "$STATE_ROOT/installs" ]] && chmod -R a+rX "$STATE_ROOT/installs"
[[ -d "$STATE_ROOT/tools" ]] && chmod -R a+rX "$STATE_ROOT/tools"
[[ -d "$PREFIX/ui-tui/dist" ]] && chmod -R a+rX "$PREFIX/ui-tui/dist"

mkdir -p "$BIN_DIR"
COMMITTED_VENV=""
for cand in "$STATE_ROOT"/installs/*/environments/*/venv; do
  [[ -x "$cand/bin/python" ]] && { COMMITTED_VENV="$cand"; break; }
done
if [[ -n "$COMMITTED_VENV" ]]; then
  [[ -e "$PREFIX/venv" ]] || ln -sfn "$COMMITTED_VENV" "$PREFIX/venv"
  if ! "$COMMITTED_VENV/bin/python" -c 'import yaml' 2>/dev/null; then
    uv_bin=$(command -v uv 2>/dev/null || true)
    if [[ -z "$uv_bin" ]]; then
      for cand in "$STATE_ROOT"/tools/uv-*/uv "$SCRATCH/home/.local/bin/uv"; do
        [[ -x "$cand" ]] && { uv_bin=$cand; break; }
      done
    fi
    [[ -x "${uv_bin:-}" ]] || { echo "install-hermes: uv not found" >&2; exit 1; }
    "$uv_bin" pip install --python "$COMMITTED_VENV/bin/python" pyyaml
    chmod -R a+rX "$COMMITTED_VENV"
  fi
  COMMITTED_STATE="$(dirname "$(dirname "$COMMITTED_VENV")")"
  cat >"$BIN_DIR/hermes" <<EOF
#!/usr/bin/env bash
unset PYTHONPATH
unset PYTHONHOME
export HERMES_RUNTIME_DIR="\${HERMES_RUNTIME_DIR:-$STATE_ROOT/tools}"
export HERMES_INSTALL_STATE_DIR="\${HERMES_INSTALL_STATE_DIR:-$COMMITTED_STATE}"
exec "$COMMITTED_VENV/bin/python" "$PREFIX/hermes" "\$@"
EOF
  chmod 0755 "$BIN_DIR/hermes"
elif [[ -x "$SCRATCH/home/.local/bin/hermes" ]]; then
  install -m 0755 "$SCRATCH/home/.local/bin/hermes" "$BIN_DIR/hermes"
fi

# 4. Smoke test with scratch HOME/HERMES_HOME
rm -rf "$SCRATCH"
SMOKE=$(mktemp -d)
trap 'rm -rf "$SMOKE"' EXIT
out=$(HOME="$SMOKE" HERMES_HOME="$SMOKE" "$BIN_DIR/hermes" --version 2>&1) || true
ver=${out%%$'\n'*}
echo "install-hermes: $ver"
case "$ver" in
  *"$HERMES_VERSION"*) ;;
  *) echo "install-hermes: expected $HERMES_VERSION, got: $ver" >&2; exit 1 ;;
esac
