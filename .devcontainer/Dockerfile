FROM debian:bookworm-slim

ARG DEBIAN_FRONTEND=noninteractive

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

# kubeconform (Kubernetes manifest schema validation)
ARG KUBECONFORM_VER=v0.6.7
RUN curl -fsSL "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VER}/kubeconform-linux-amd64.tar.gz" \
  | tar -xz -C /usr/local/bin kubeconform \
  && chmod 0755 /usr/local/bin/kubeconform

# Pinned Hermes Agent (isolated; no marmot/wn-agent/open-brain)
COPY install-hermes.sh /tmp/install-hermes.sh
RUN chmod 0755 /tmp/install-hermes.sh \
  && /tmp/install-hermes.sh /opt/hermes-agent \
  && rm -f /tmp/install-hermes.sh

# Non-root operator user (UID/GID 1000)
RUN groupadd --gid 1000 antec \
  && useradd --uid 1000 --gid 1000 -m -s /bin/bash antec \
  && mkdir -p /home/antec/workspace/antec /home/antec/.hermes /home/antec/.kube \
  && chown -R antec:antec /home/antec

USER antec
WORKDIR /home/antec/workspace/antec
