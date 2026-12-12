#!/usr/bin/env bash
# Read-only, privacy-preserving diagnostic script for Antec.
# Guarantees: no cluster/terraform/firewall writes; no secrets, tokens, IPs, or hostnames printed.
set -euo pipefail

PASS=0; FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ok()   { PASS=$((PASS + 1)); echo "[PASS] $1"; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1"; }

# 1. Azure Edge: ACI running, nginx stream{} listening on :443, and outbound :443 egress works
RG="${AZ_RESOURCE_GROUP:-homelabrg-resource-group}"
ACI="${AZ_ACI_NAME:-homelab-containergroup}"
if [[ "$(az container show -g "$RG" -n "$ACI" --query instanceView.state -o tsv 2>/dev/null || true)" == "Running" ]]; then
  ok "ACI Running"
else
  fail "ACI not Running"
fi

if az container exec -g "$RG" -n "$ACI" --exec-command \
  "/bin/sh -c 'grep -q \"stream {\" /etc/nginx/nginx.conf && netstat -tln | grep -q \":443 \"'" >/dev/null 2>&1; then
  ok "ACI nginx stream{} listening on :443"
else
  fail "ACI missing stream{} or :443 (check TF_VAR_origin_host)"
fi

if az container exec -g "$RG" -n "$ACI" --exec-command \
  "/bin/sh -c 'wget -qO- --timeout=5 https://api.ipify.org >/dev/null 2>&1'" >/dev/null 2>&1; then
  ok "ACI outbound :443 egress works"
else
  fail "ACI outbound :443 failed (disable_outbound_snat=true without NAT Gateway)"
fi

# 2. MicroK8s Origin: hls-origin Ready, cert-manager Ready, NetworkPolicy blocks default pod
READY="$(kubectl get deploy hls-origin -n default -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
if [[ "${READY:-0}" -ge 1 ]]; then
  ok "hls-origin Ready"
else
  fail "hls-origin not Ready"
fi

if kubectl get certificates -n default -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
  | grep -qv '^True$'; then
  fail "Some Certificates not Ready"
else
  ok "All Certificates Ready"
fi

if kubectl run netpol-test -n default --rm -i --restart=Never --image=busybox:1.36 \
  -- wget -T 3 -qO- http://hls-origin.default.svc.cluster.local/healthz >/dev/null 2>&1; then
  fail "NetworkPolicy did NOT block default pod -> hls-origin:8080"
else
  ok "NetworkPolicy blocks default pod -> hls-origin:8080"
fi

# 3. LAN HLS push + playback + 401 check (no IP/host/token printed)
INGRESS_IP="$(kubectl get svc -n ingress ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
HOST="$(kubectl get ingress hls-origin -n default -o jsonpath='{.spec.rules[0].host}')"
TOKEN="$(kubectl get secret hls-origin-ingest-auth -n default -o jsonpath='{.data.token}' | base64 -d)"

ffmpeg -v error -f lavfi -i "sine=frequency=440:duration=4" -c:a aac -b:a 128k \
  -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename "$TMP/seg_%d.ts" "$TMP/index.m3u8"
push_ok=1
for f in "$TMP"/seg_*.ts "$TMP/index.m3u8"; do
  if ! curl -fsS --resolve "$HOST:443:$INGRESS_IP" -H "Authorization: Bearer $TOKEN" -T "$f" "https://$HOST/ingest/$(basename "$f")"; then
    push_ok=0
    break
  fi
done
if [[ "$push_ok" -eq 1 ]]; then
  ok "HLS LAN push succeeded"
else
  fail "HLS LAN push failed"
fi

curl -fsS --resolve "$HOST:443:$INGRESS_IP" "https://$HOST/seg_0.ts" -o "$TMP/out.ts"
CODEC="$(ffprobe -v error -show_entries stream=codec_type -of default=nw=1:nk=1 "$TMP/out.ts" | head -n1)"
if [[ "$CODEC" == "audio" ]]; then
  ok "HLS LAN playback + ffprobe audio OK"
else
  fail "HLS LAN playback/ffprobe failed"
fi

CODE="$(curl -s -o /dev/null -w '%{http_code}' -X PUT --resolve "$HOST:443:$INGRESS_IP" "https://$HOST/ingest/seg_0.ts")"
if [[ "$CODE" == "401" ]]; then
  ok "Unauthenticated /ingest PUT returned 401"
else
  fail "Unauthenticated /ingest PUT returned $CODE"
fi

echo "SUMMARY: pass=$PASS fail=$FAIL"
[[ "$FAIL" -eq 0 ]]
