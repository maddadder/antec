#!/usr/bin/env bash
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/deploy-common.sh"

SVC_NAME="tnt86-nostr-rs-relay"
CHART_NAME="tnt86-nostr-rs-relay"

backup_tnt86_relay() {
  backup_sqlite_pod "app.kubernetes.io/instance=${RELEASE_NAME}" "/usr/src/app/db/nostr.db" "tnt86-nostr-rs-relay"
}

verify_tnt86_relay() {
  verify_https_endpoint "relay.tnt86.com" "/"
  verify_nip11 "relay.tnt86.com"
}

STATEFUL_BACKUP_FN="backup_tnt86_relay"
VERIFY_FN="verify_tnt86_relay"

parse_deploy_args "$@"
deploy_helm_service
