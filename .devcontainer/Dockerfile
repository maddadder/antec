FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

# BUILD & CACHE INVARIANTS (do not regress when adding/bumping tools):
# 1. Layer order: keep base apt/node/kubectl/helm and install-hermes.sh (~2.5 GB, ~15m cold)
#    ABOVE volatile CLI tools (kubeconform, etc.) so tool bumps rebuild in <5s.
# 2. BuildKit cache mounts: keep --mount=type=cache on /opt/cache and /tmp/hermes-uv-cache
#    so 695 MB+ of pnpm/uv caches stay out of the exported layer (overlayfs/containerd).
# 3. Supply-chain pinning: pin version + sha256sum -c on downloaded binaries (like install-hermes.sh).
# 4. Overlayfs speed: keep useradd --no-log-init (avoids ~113s sparse lastlog/faillog copy-up).
# 5. Compose alignment: keep `name: antec_devcontainer` in docker-compose.yml so CLI Compose
#    and VS Code Dev Containers share one image and antec-hermes-home volume.

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    gnupg \
    jq \
    less \
    openssl \
    python3 \
    python3-pip \
    python3-venv \
    python3-yaml \
    ripgrep \
    shellcheck \
    sqlite3 \
    wget \
  && rm -rf /var/lib/apt/lists/*

# Node.js 22.x
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
  && apt-get install -y --no-install-recommends nodejs \
  && rm -rf /var/lib/apt/lists/*

# kubectl (client)
RUN KUBECTL_VER="$(curl -fsSL https://dl.k8s.io/release/stable.txt)" \
  && curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VER}/bin/linux/amd64/kubectl" -o /usr/local/bin/kubectl \
  && chmod 0755 /usr/local/bin/kubectl

# helm v3/v4 via official installer
RUN curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# Pinned Hermes Agent (isolated; no marmot/wn-agent/open-brain)
COPY install-hermes.sh /tmp/install-hermes.sh
RUN --mount=type=cache,target=/tmp/hermes-uv-cache \
  --mount=type=cache,target=/opt/cache \
  chmod 0755 /tmp/install-hermes.sh \
  && /tmp/install-hermes.sh /opt/hermes-agent \
  && rm -f /tmp/install-hermes.sh

# kubeconform (Kubernetes manifest schema validation; placed after Hermes so
# tool/version bumps do not invalidate the heavy Hermes build layer)
ARG KUBECONFORM_VER=v0.6.7
ARG KUBECONFORM_SHA256=95f14e87aa28c09d5941f11bd024c1d02fdc0303ccaa23f61cef67bc92619d73
RUN curl -fsSL "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VER}/kubeconform-linux-amd64.tar.gz" -o /tmp/kubeconform.tar.gz \
  && echo "${KUBECONFORM_SHA256}  /tmp/kubeconform.tar.gz" | sha256sum -c - \
  && tar -xz -C /usr/local/bin -f /tmp/kubeconform.tar.gz kubeconform \
  && rm -f /tmp/kubeconform.tar.gz \
  && chmod 0755 /usr/local/bin/kubeconform

# Non-root operator user (UID/GID 1000); --no-log-init avoids slow sparse lastlog/faillog writes on overlayfs
RUN groupadd --gid 1000 antec \
  && useradd --no-log-init --uid 1000 --gid 1000 -m -s /bin/bash antec \
  && mkdir -p /home/antec/workspace/antec /home/antec/.hermes /home/antec/.kube \
  && chown -R antec:antec /home/antec

USER antec
WORKDIR /home/antec/workspace/antec
