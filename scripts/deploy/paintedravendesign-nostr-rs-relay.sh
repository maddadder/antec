#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="paintedravendesign-nostr-rs-relay"
CHART_NAME="paintedravendesign-nostr-rs-relay"

backup_prd_relay() {
  backup_sqlite_pod "app.kubernetes.io/instance=${RELEASE_NAME}" "/usr/src/app/db/nostr.db" "paintedravendesign-nostr-rs-relay"
}

verify_prd_relay() {
  verify_https_endpoint "relay.paintedravendesign.com" "/"
  verify_nip11 "relay.paintedravendesign.com"
}

STATEFUL_BACKUP_FN="backup_prd_relay"
VERIFY_FN="verify_prd_relay"

parse_deploy_args "$@"
deploy_helm_service
