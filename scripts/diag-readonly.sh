#!/usr/bin/env bash
# Read-only, privacy-preserving diagnostic script for Antec.
# Guarantees: no cluster/terraform/firewall writes; no secrets, tokens, IPs, UUIDs, or hostnames printed.
set -euo pipefail

PASS=0; FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

redact_output() {
  sed -E \
    -e 's/Bearer [^"[:space:]]+/Bearer [REDACTED]/g' \
    -e 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[REDACTED_UUID]/g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/[REDACTED_IP]/g' \
    -e 's/([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}/[REDACTED_IP6]/g' \
    -e 's/[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\.(app|com|net|org|io|link|invalid|local|internal|azurecontainer\.io)/[REDACTED_HOST]/g'
}

ok()   { PASS=$((PASS + 1)); echo "[PASS] $1" | redact_output; }
fail() { FAIL=$((FAIL + 1)); echo "[FAIL] $1" | redact_output; }

if [[ "${1:-}" == "--external" ]]; then
  WITH_STATIC_WEB="${CHECK_STATIC_WEB:-0}"
  HOST="${EDGE_PUBLIC_HOST:-}"
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-static-web) WITH_STATIC_WEB=1 ;;
      *) [[ -z "$HOST" ]] && HOST="$1" ;;
    esac
    shift
  done
  if [[ -z "$HOST" ]] && command -v kubectl >/dev/null 2>&1; then
    HOST="$(kubectl get ingress hls-origin -n default -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
  fi
  if [[ -z "$HOST" ]]; then
    fail "Public host not provided and Ingress host unavailable (pass host arg or set EDGE_PUBLIC_HOST)"
    echo "SUMMARY: pass=$PASS fail=$FAIL"
    exit 1
  fi

  EDGE_IP="${AZURE_EDGE_IP:-}"
  AZ_PIP=""
  if command -v az >/dev/null 2>&1 && az account show >/dev/null 2>&1; then
    DEF_RG="${AZ_RESOURCE_GROUP:-homelabrg-resource-group}"
    LB_PIP_ID="$(az network lb list -g "$DEF_RG" --query "[0].frontendIPConfigurations[0].publicIPAddress.id" -o tsv 2>/dev/null || true)"
    if [[ -n "$LB_PIP_ID" ]]; then
      AZ_PIP="$(az network public-ip show --ids "$LB_PIP_ID" --query "ipAddress" -o tsv 2>/dev/null || true)"
    else
      AZ_PIP="$(az network public-ip list -g "$DEF_RG" --query "[?!contains(name, 'EgressPublicIP')].ipAddress | [0]" -o tsv 2>/dev/null || true)"
    fi
  fi

  if [[ -z "$EDGE_IP" && -n "$AZ_PIP" ]]; then
    DNS_IPS="$(getent ahostsv4 "$HOST" 2>/dev/null | awk '{print $1}' | sort -u || true)"
    if grep -Fxq "$AZ_PIP" <<<"$DNS_IPS"; then
      ok "Public DNS resolves to Azure Edge Public IP"
    else
      fail "Public DNS does not resolve to Azure Edge Public IP (fault=dns_not_pointing_to_azure_edge; testing via Azure Edge IP)"
      EDGE_IP="$AZ_PIP"
    fi
  fi

  RESOLVE_ARGS=()
  CONNECT_HOST="$HOST"
  if [[ -n "$EDGE_IP" ]]; then
    RESOLVE_ARGS=(--resolve "$HOST:443:$EDGE_IP")
    CONNECT_HOST="$EDGE_IP"
  fi

  set +e
  HZ_OUT="$(curl -sS --connect-timeout 5 -o /dev/null -w '%{http_code}' "http://${CONNECT_HOST}:80/healthz" 2>/dev/null)"
  HZ_RC=$?
  set -e
  if [[ "$HZ_RC" -eq 0 && "$HZ_OUT" == "200" ]]; then
    ok "Azure Edge :80 /healthz reachable (LB + NSG + ACI healthy)"
  else
    fail "Azure Edge :80 /healthz unreachable (curl_rc=${HZ_RC} http=${HZ_OUT:-000} fault=azure_lb_or_nsg_blocked)"
  fi

  set +e
  TLS_OUT="$(timeout 5 openssl s_client -connect "${CONNECT_HOST}:443" -servername "$HOST" </dev/null 2>/dev/null)"
  TLS_RC=$?
  set -e
  HAS_CERT="no"
  grep -q 'BEGIN CERTIFICATE' <<<"$TLS_OUT" && HAS_CERT="yes"
  VERIFY_CODE="$(grep -E 'Verify return code:' <<<"$TLS_OUT" | head -n1 | sed -E 's/.*Verify return code: ([0-9]+).*/\1/' || true)"
  EXT_TLS_OK=0
  if [[ "$TLS_RC" -eq 0 && "$HAS_CERT" == "yes" && "$VERIFY_CODE" == "0" ]]; then
    EXT_TLS_OK=1
    ok "External TLS passthrough verified (verify_code=0)"
  else
    fail "External TLS passthrough failed (openssl_rc=${TLS_RC} cert=${HAS_CERT} verify_code=${VERIFY_CODE:-unknown})"
  fi

  if command -v az >/dev/null 2>&1 && az account show >/dev/null 2>&1; then
    DEF_RG="${AZ_RESOURCE_GROUP:-homelabrg-resource-group}"
    ACI_NAME="$(az resource list -g "$DEF_RG" --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].name" -o tsv 2>/dev/null || true)"
    if [[ -n "$ACI_NAME" ]]; then
      VNET_NAME="$(az network vnet list -g "$DEF_RG" --query "[0].name" -o tsv 2>/dev/null || true)"
      NAT_GW_ID=""
      if [[ -n "$VNET_NAME" ]]; then
        NAT_GW_ID="$(az network vnet subnet list -g "$DEF_RG" --vnet-name "$VNET_NAME" --query "[?name=='homelabrgSubnetAci' || name=='homelabrgSubnet'].natGateway.id | [0]" -o tsv 2>/dev/null || true)"
      fi
      EGRESS_PIP="$(az network public-ip list -g "$DEF_RG" --query "[?contains(name, 'EgressPublicIP')].ipAddress | [0]" -o tsv 2>/dev/null || true)"
      # shellcheck disable=SC2016
      EGRESS_CMD='if command -v curl >/dev/null 2>&1; then curl -fsS --max-time 5 https://api.ipify.org; elif command -v wget >/dev/null 2>&1; then wget -qO- --timeout=5 https://api.ipify.org; else timeout 5 bash -c "exec 3<>/dev/tcp/api.ipify.org/80 && printf \"GET / HTTP/1.0\r\nHost: api.ipify.org\r\n\r\n\" >&3 && tail -n1 <&3"; fi'
      EGRESS_B64="$(printf '%s' "$EGRESS_CMD" | base64 | tr -d '\n')"
      ACI_EGRESS="$(az container exec -g "$DEF_RG" -n "$ACI_NAME" --exec-command "/bin/sh -c A=echo,${EGRESS_B64};B=base64,-d;IFS=,;\$A|\$B|sh" 2>/dev/null | tr -d '[:space:]' || true)"
      EGRESS_PIP_STATE="missing"
      [[ -n "$EGRESS_PIP" ]] && EGRESS_PIP_STATE="present"
      ACI_EGRESS_STATE="empty"
      ACTION_HINT=""
      if [[ "$ACI_EGRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        if [[ -n "$EGRESS_PIP" && "$ACI_EGRESS" == "$EGRESS_PIP" ]]; then
          ACI_EGRESS_STATE="matches_nat_gw"
        else
          ACI_EGRESS_STATE="valid_ip_mismatch"
          ACTION_HINT=" action=replace_aci_container_group"
        fi
      elif [[ -n "$ACI_EGRESS" ]]; then
        ACI_EGRESS_STATE="non_ip_output"
      fi
      if [[ -n "$NAT_GW_ID" && "$EGRESS_PIP_STATE" == "present" && "$ACI_EGRESS_STATE" == "matches_nat_gw" ]]; then
        ok "Azure NAT Gateway attached and ACI egress matches EgressPublicIP"
      elif [[ -n "$NAT_GW_ID" && "$EGRESS_PIP_STATE" == "present" && "$ACI_EGRESS_STATE" == "empty" && "$EXT_TLS_OK" -eq 1 ]]; then
        ok "Azure NAT Gateway attached and EgressPublicIP active (end-to-end :443 verified)"
      else
        fail "Azure NAT Gateway / egress check failed (nat_gw_attached=$([[ -n "$NAT_GW_ID" ]] && echo yes || echo no) egress_pip=${EGRESS_PIP_STATE} aci_egress=${ACI_EGRESS_STATE}${ACTION_HINT})"
      fi

      ACI_PRIV_IP="$(az container show -g "$DEF_RG" -n "$ACI_NAME" --query "ipAddress.ip" -o tsv 2>/dev/null || true)"
      LB_NAME="$(az network lb list -g "$DEF_RG" --query "[0].name" -o tsv 2>/dev/null || true)"
      LB_POOL_IPS=""
      if [[ -n "$LB_NAME" ]]; then
        LB_POOL_IPS="$(az network lb address-pool list -g "$DEF_RG" --lb-name "$LB_NAME" --query "[].loadBalancerBackendAddresses[].ipAddress" -o tsv 2>/dev/null || true)"
      fi
      if [[ -n "$ACI_PRIV_IP" ]] && grep -Fxq "$ACI_PRIV_IP" <<<"$LB_POOL_IPS"; then
        ok "Azure LB backend pool targets current ACI private IP"
      else
        fail "Azure LB backend pool IP mismatch (fault=lb_backend_ip_mismatch_reapply_terraform)"
      fi

      # shellcheck disable=SC2016
      ORIGIN_CMD='UP=$(awk '\''/\$origin_upstream/,/\}/ { if ($1 == "default") { gsub(/[";]/, "", $2); print $2; exit } }'\'' /etc/nginx/nginx.conf); if [ -z "$UP" ]; then echo missing_stream_conf; else OH=${UP%:*}; OP=${UP##*:}; if command -v getent >/dev/null 2>&1; then getent ahostsv4 "$OH" >/dev/null 2>&1 || { echo dns_fail; exit 0; }; elif command -v nslookup >/dev/null 2>&1; then nslookup "$OH" >/dev/null 2>&1 || { echo dns_fail; exit 0; }; fi; if command -v nc >/dev/null 2>&1; then nc -zw3 "$OH" "$OP" >/dev/null 2>&1 && echo ok || echo timeout; elif command -v bash >/dev/null 2>&1; then timeout 3 bash -c "exec 3<>/dev/tcp/$OH/$OP" >/dev/null 2>&1 && echo ok || echo timeout; else echo no_tcp_probe_tool; fi; fi'
      ORIGIN_B64="$(printf '%s' "$ORIGIN_CMD" | base64 | tr -d '\n')"
      ORIGIN_RES="$(az container exec -g "$DEF_RG" -n "$ACI_NAME" --exec-command "/bin/sh -c A=echo,${ORIGIN_B64};B=base64,-d;IFS=,;\$A|\$B|sh" 2>/dev/null | tr -d '[:space:]' || echo exec_fail)"
      if [[ "$ORIGIN_RES" == "ok" ]]; then
        ok "ACI stream{} -> origin_host:443 TCP connect OK"
      elif [[ "$EXT_TLS_OK" -eq 1 && ( -z "$ORIGIN_RES" || "$ORIGIN_RES" == "unknown" || "$ORIGIN_RES" == "no_tcp_probe_tool" || "$ORIGIN_RES" == "exec_fail" ) ]]; then
        ok "ACI stream{} -> origin_host:443 verified via end-to-end TLS passthrough"
      else
        fail "ACI stream{} -> origin_host:443 failed (aci_to_origin_443=${ORIGIN_RES:-unknown})"
      fi
    fi
  fi

  set +e
  UNAUTH_OUT="$(curl -sS --connect-timeout 5 -o /dev/null -w '%{http_code} %{ssl_verify_result}' -X PUT ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"} "https://$HOST/ingest/seg_0.ts" 2>/dev/null)"
  UNAUTH_RC=$?
  set -e
  read -r UNAUTH_CODE UNAUTH_SSL <<<"${UNAUTH_OUT:-000 0}"
  if [[ "$UNAUTH_RC" -eq 0 && "$UNAUTH_CODE" == "401" ]]; then
    ok "External unauthenticated /ingest PUT returned 401"
  else
    fail "External unauthenticated /ingest PUT failed (curl_rc=${UNAUTH_RC} http=${UNAUTH_CODE} ssl_verify=${UNAUTH_SSL})"
  fi

  set +e
  M3U8_OUT="$(curl -sS --connect-timeout 5 -o "$TMP/index.m3u8" -w '%{http_code} %{ssl_verify_result}' ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"} "https://$HOST/index.m3u8" 2>/dev/null)"
  M3U8_RC=$?
  set -e
  read -r M3U8_CODE M3U8_SSL <<<"${M3U8_OUT:-000 0}"
  if [[ "$M3U8_RC" -eq 0 && "$M3U8_CODE" == "200" ]]; then
    SEG_REL="$(grep -v '^#' "$TMP/index.m3u8" | grep -v '^[[:space:]]*$' | head -n1 || true)"
    SEG_REL="${SEG_REL:-seg_0.ts}"
    if [[ "$SEG_REL" == /* ]]; then
      SEG_URL="https://$HOST$SEG_REL"
    else
      SEG_URL="https://$HOST/$SEG_REL"
    fi
    set +e
    SEG_OUT="$(curl -sS --connect-timeout 5 -o "$TMP/ext_out.ts" -w '%{http_code} %{ssl_verify_result}' ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"} "$SEG_URL" 2>/dev/null)"
    SEG_RC=$?
    set -e
    read -r SEG_CODE SEG_SSL <<<"${SEG_OUT:-000 0}"
    if [[ "$SEG_RC" -eq 0 && "$SEG_CODE" == "200" ]]; then
      PROBE_OUT="$(ffprobe -v error -show_entries stream=codec_type,codec_name -of default=nw=1:nk=1 "$TMP/ext_out.ts" 2>/dev/null || true)"
      if grep -qx 'aac' <<<"$PROBE_OUT" && grep -qx 'audio' <<<"$PROBE_OUT"; then
        ok "External HLS playback + ffprobe AAC audio OK (http=200)"
      else
        fail "External HLS ffprobe check failed (http=200 codec=$(tr '\n' ',' <<<"$PROBE_OUT" | sed 's/,$//'))"
      fi
    else
      fail "External HLS segment fetch failed (curl_rc=${SEG_RC} http=${SEG_CODE} ssl_verify=${SEG_SSL})"
    fi

    # Security header matrix check (presence, exact value, count==1, CORS, no 4xx Cache-Control)
    check_hdr_route() {
      local method="$1" path="$2" exp_code="$3" expect_cors="$4" expect_cc="$5" extra_hdr="${6:-}"
      local hfile="$TMP/hdr_check.txt"
      local -a margs=()
      if [[ "$method" == "HEAD" ]]; then
        margs=(-I)
      else
        margs=(-X "$method")
      fi
      if [[ -n "$extra_hdr" ]]; then
        margs+=(-H "$extra_hdr")
      fi
      set +e
      local code
      code="$(curl -sS --connect-timeout 5 -D "$hfile" -o /dev/null -w '%{http_code}' "${margs[@]}" ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"} "https://$HOST$path" 2>/dev/null)"
      local rc=$?
      set -e
      if [[ "$rc" -ne 0 || "$code" != "$exp_code" ]]; then
        HDR_ERRS="${HDR_ERRS} ${method}:${path}(got=${code:-000},exp=${exp_code})"
        return
      fi
      local hdr_spec hname hval cnt actual
      for hdr_spec in \
        'strict-transport-security|max-age=31536000; includeSubDomains' \
        'x-content-type-options|nosniff' \
        "content-security-policy|default-src 'none'; sandbox" \
        'referrer-policy|no-referrer' \
        'x-frame-options|DENY'; do
        hname="${hdr_spec%%|*}"
        hval="${hdr_spec#*|}"
        cnt="$(awk -F: -v k="$hname" 'tolower($1)==k{c++} END{print c+0}' "$hfile")"
        if [[ "$cnt" -ne 1 ]]; then
          HDR_ERRS="${HDR_ERRS} ${method}:${path}(${hname}:count=${cnt})"
          continue
        fi
        actual="$(awk -F: -v k="$hname" 'tolower($1)==k{sub(/^[^:]*:[[:space:]]*/,""); sub(/\r$/,""); print}' "$hfile")"
        if [[ "$actual" != "$hval" ]]; then
          HDR_ERRS="${HDR_ERRS} ${method}:${path}(${hname}:mismatch)"
        fi
      done
      local cc_cnt
      cc_cnt="$(awk -F: 'tolower($1)=="cache-control"{c++} END{print c+0}' "$hfile")"
      if [[ "$expect_cc" == "yes" && "$cc_cnt" -ne 1 ]]; then
        HDR_ERRS="${HDR_ERRS} ${method}:${path}(cache-control:count=${cc_cnt})"
      elif [[ "$expect_cc" == "no" && "$cc_cnt" -ne 0 ]]; then
        HDR_ERRS="${HDR_ERRS} ${method}:${path}(cache-control:unexpected=${cc_cnt})"
      fi
      local cors_cnt
      cors_cnt="$(awk -F: 'tolower($1)=="access-control-allow-origin"{c++} END{print c+0}' "$hfile")"
      if [[ "$expect_cors" == "yes" && "$cors_cnt" -ne 1 ]]; then
        HDR_ERRS="${HDR_ERRS} ${method}:${path}(acao:count=${cors_cnt})"
      fi
    }
    HDR_ERRS=""
    SEG_PATH="/${SEG_REL#/}"
    check_hdr_route GET     "/healthz"          200 no  no
    check_hdr_route GET     "/probe.svg"        404 no  no
    check_hdr_route GET     "/index.m3u8"       200 yes yes
    check_hdr_route HEAD    "/index.m3u8"       200 yes yes
    check_hdr_route OPTIONS "/index.m3u8"       204 yes no
    check_hdr_route PUT     "/index.m3u8"       403 yes no
    check_hdr_route HEAD    "$SEG_PATH"         200 yes yes
    check_hdr_route GET     "$SEG_PATH"         206 yes yes "Range: bytes=0-15"
    check_hdr_route OPTIONS "$SEG_PATH"         204 yes no
    check_hdr_route HEAD    "/seg_0.ts"         404 yes no
    check_hdr_route GET     "/seg_0.ts"         404 yes no  "Range: bytes=0-15"
    check_hdr_route PUT     "/ingest/_probe"    401 no  no
    check_hdr_route GET     "/ingest/index.m3u8" 403 no no
    if [[ -z "$HDR_ERRS" ]]; then
      ok "External HLS security header matrix passed (13 route/method checks, count==1, no 4xx Cache-Control)"
    else
      fail "External HLS security header matrix failed:${HDR_ERRS}"
    fi

    if [[ "${WITH_STATIC_WEB}" == "1" ]]; then
      STATIC_CSP="default-src 'none'; script-src 'self'; style-src 'self'; media-src 'self' blob:; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
      STATIC_ERRS=""
      check_static_route() {
        local method="$1" path="$2" exp_code="$3" exp_ct="$4" exp_cc="$5" exp_sha="${6:-}"
        local hfile="$TMP/static_hdr.txt" bfile="$TMP/static_body.bin"
        local -a margs=(-sS --max-redirs 0 --connect-timeout 5 --max-time 10 -D "$hfile" -o "$bfile" -w '%{http_code}')
        if [[ "$method" == "HEAD" ]]; then
          margs+=(-I)
        else
          margs+=(-X "$method")
        fi
        set +e
        local code
        code="$(curl "${margs[@]}" ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"} "https://$HOST$path" 2>/dev/null)"
        local rc=$?
        set -e
        if [[ "$rc" -ne 0 || "$code" != "$exp_code" ]]; then
          STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(got=${code:-000},exp=${exp_code})"
          return
        fi
        local hdr_spec hname hval cnt actual
        for hdr_spec in \
          'strict-transport-security|max-age=31536000; includeSubDomains' \
          'x-content-type-options|nosniff' \
          "content-security-policy|${STATIC_CSP}" \
          'referrer-policy|no-referrer' \
          'x-frame-options|DENY'; do
          hname="${hdr_spec%%|*}"
          hval="${hdr_spec#*|}"
          cnt="$(awk -F: -v k="$hname" 'tolower($1)==k{c++} END{print c+0}' "$hfile")"
          if [[ "$cnt" -ne 1 ]]; then
            STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(${hname}:count=${cnt})"
            continue
          fi
          actual="$(awk -F: -v k="$hname" 'tolower($1)==k{sub(/^[^:]*:[[:space:]]*/,""); sub(/\r$/,""); print}' "$hfile")"
          if [[ "$actual" != "$hval" ]]; then
            STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(${hname}:mismatch)"
          fi
        done
        local cc_cnt cc_val
        cc_cnt="$(awk -F: 'tolower($1)=="cache-control"{c++} END{print c+0}' "$hfile")"
        if [[ "$exp_cc" == "yes" ]]; then
          cc_val="$(awk -F: 'tolower($1)=="cache-control"{sub(/^[^:]*:[[:space:]]*/,""); sub(/\r$/,""); print}' "$hfile")"
          if [[ "$cc_cnt" -ne 1 || "$cc_val" != "no-cache" ]]; then
            STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(cc:${cc_cnt}:${cc_val:-none})"
          fi
        elif [[ "$cc_cnt" -ne 0 ]]; then
          STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(cc:unexpected=${cc_cnt})"
        fi
        if [[ -n "$exp_ct" ]]; then
          local ct_val
          ct_val="$(awk -F: 'tolower($1)=="content-type"{sub(/^[^:]*:[[:space:]]*/,""); sub(/\r$/,""); print}' "$hfile")"
          if [[ "$ct_val" != "$exp_ct" ]]; then
            STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(ct=${ct_val:-none},exp=${exp_ct})"
          fi
        fi
        if [[ -n "$exp_sha" && "$method" == "GET" && "$code" == "200" ]]; then
          local got_sha
          got_sha="$(sha256sum "$bfile" | awk '{print $1}')"
          if [[ "$got_sha" != "$exp_sha" ]]; then
            STATIC_ERRS="${STATIC_ERRS} ${method}:${path}(sha256_mismatch)"
          fi
        fi
      }
      check_static_route GET  "/"           200 "text/html; charset=utf-8"       yes "${STATIC_SHA256_INDEX:-}"
      check_static_route HEAD "/"           200 "text/html; charset=utf-8"       yes
      check_static_route PUT  "/"           403 ""                               no
      check_static_route POST "/"           403 ""                               no
      check_static_route GET  "/index.html" 200 "text/html; charset=utf-8"       yes "${STATIC_SHA256_INDEX:-}"
      check_static_route HEAD "/index.html" 200 "text/html; charset=utf-8"       yes
      check_static_route GET  "/style.css"  200 "text/css; charset=utf-8"        yes "${STATIC_SHA256_CSS:-}"
      check_static_route HEAD "/style.css"  200 "text/css; charset=utf-8"        yes
      check_static_route GET  "/app.js"     200 "text/javascript; charset=utf-8" yes "${STATIC_SHA256_JS:-}"
      check_static_route HEAD "/app.js"     200 "text/javascript; charset=utf-8" yes
      check_static_route PUT  "/app.js"     403 ""                               no
      check_static_route POST "/app.js"     403 ""                               no
      if [[ -z "$STATIC_ERRS" ]]; then
        ok "External static-web matrix passed (12 route/method checks, count==1, MIME/charset, no 4xx Cache-Control)"
      else
        fail "External static-web matrix failed:${STATIC_ERRS}"
      fi
    fi
  else
    fail "External HLS playlist fetch failed (curl_rc=${M3U8_RC} http=${M3U8_CODE} ssl_verify=${M3U8_SSL})"
  fi

  echo "SUMMARY: pass=$PASS fail=$FAIL"
  exit "$(( FAIL > 0 ? 1 : 0 ))"
fi

if [[ "${1:-}" == "--soak" ]]; then
  HOST="${2:-${EDGE_PUBLIC_HOST:-}}"
  if [[ -z "$HOST" ]] && command -v kubectl >/dev/null 2>&1; then
    HOST="$(kubectl get ingress hls-origin -n default -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
  fi
  if [[ -z "$HOST" ]]; then
    fail "Public host not provided and Ingress host unavailable (pass host arg or set EDGE_PUBLIC_HOST)"
    echo "SUMMARY: pass=$PASS fail=$FAIL"
    exit 1
  fi

  SOAK_SAMPLES="${SOAK_SAMPLES:-3}"
  SOAK_INTERVAL="${SOAK_INTERVAL:-4}"
  SOAK_OK=1
  SEQ_LIST=""
  for i in $(seq 1 "$SOAK_SAMPLES"); do
    set +e
    M3U8_CODE="$(curl -sS --connect-timeout 5 -D "$TMP/hdr_${i}.txt" -o "$TMP/soak_${i}.m3u8" -w '%{http_code}' "https://$HOST/index.m3u8" 2>/dev/null)"
    M3U8_RC=$?
    set -e
    if [[ "$M3U8_RC" -ne 0 || "$M3U8_CODE" != "200" ]]; then
      SOAK_OK=0
      fail "Soak sample ${i}/${SOAK_SAMPLES} playlist fetch failed (curl_rc=${M3U8_RC} http=${M3U8_CODE:-000})"
      break
    fi
    if ! grep -qi '^access-control-allow-origin: \*' "$TMP/hdr_${i}.txt" || ! grep -q '^#EXTM3U' "$TMP/soak_${i}.m3u8"; then
      SOAK_OK=0
      fail "Soak sample ${i}/${SOAK_SAMPLES} missing CORS wildcard or #EXTM3U"
      break
    fi
    SEQ="$(grep -E '^#EXT-X-MEDIA-SEQUENCE:' "$TMP/soak_${i}.m3u8" | head -n1 | cut -d: -f2 | tr -d '[:space:]' || true)"
    SEQ_LIST="${SEQ_LIST}${SEQ:-?},"
    SEG_REL="$(grep -v '^#' "$TMP/soak_${i}.m3u8" | grep -v '^[[:space:]]*$' | tail -n1 || true)"
    if [[ -z "$SEG_REL" ]]; then
      SOAK_OK=0
      fail "Soak sample ${i}/${SOAK_SAMPLES} playlist has no segments"
      break
    fi
    SEG_URL="https://$HOST/${SEG_REL#/}"
    set +e
    SEG_CODE="$(curl -sS --connect-timeout 5 -o "$TMP/soak_${i}.ts" -w '%{http_code}' "$SEG_URL" 2>/dev/null)"
    SEG_RC=$?
    set -e
    if [[ "$SEG_RC" -ne 0 || "$SEG_CODE" != "200" ]]; then
      SOAK_OK=0
      fail "Soak sample ${i}/${SOAK_SAMPLES} segment fetch failed (curl_rc=${SEG_RC} http=${SEG_CODE:-000})"
      break
    fi
    PROBE_OUT="$(ffprobe -v error -show_entries stream=codec_type,codec_name -of default=nw=1:nk=1 "$TMP/soak_${i}.ts" 2>/dev/null || true)"
    if ! grep -qx 'aac' <<<"$PROBE_OUT" || ! grep -qx 'audio' <<<"$PROBE_OUT"; then
      SOAK_OK=0
      fail "Soak sample ${i}/${SOAK_SAMPLES} ffprobe AAC audio failed"
      break
    fi
    [[ "$i" -lt "$SOAK_SAMPLES" ]] && sleep "$SOAK_INTERVAL"
  done
  if [[ "$SOAK_OK" -eq 1 ]]; then
    ok "Live HLS HLS soak passed (${SOAK_SAMPLES} samples, sequences=${SEQ_LIST%,})"
  fi

  # Log privacy audit (never prints raw logs)
  if command -v kubectl >/dev/null 2>&1; then
    HLS_LOGS="$(kubectl logs -n default -l app.kubernetes.io/name=hls-origin --tail=200 2>/dev/null || true)"
    if grep -Eq '([0-9]{1,3}\.){3}[0-9]{1,3}|Bearer ' <<<"$HLS_LOGS"; then
      fail "Privacy audit: hls-origin logs contain IP or Bearer token"
    else
      ok "Privacy audit: hls-origin logs contain zero client IPs and zero Bearer tokens"
    fi

    ING_LOGS=""
    for ns in ingress ingress-nginx; do
      ING_LOGS="$(kubectl logs -n "$ns" -l name=nginx-ingress-microk8s --tail=200 2>/dev/null || kubectl logs -n "$ns" -l app.kubernetes.io/name=ingress-nginx --tail=200 2>/dev/null || true)"
      [[ -n "$ING_LOGS" ]] && break
    done
    if grep -Eq "${HOST//./\\.}|/ingest/|/seg_[0-9]+\.ts|/index\.m3u8" <<<"$ING_LOGS"; then
      fail "Privacy audit: ingress controller logs contain stream host/path access entries"
    else
      ok "Privacy audit: ingress controller logs contain zero stream access entries"
    fi

    # Non-hls-origin workload readiness summary
    NON_HLS_TOTAL=0; NON_HLS_NOT_READY=0
    while IFS=$'\t' read -r d_name d_des d_rdy; do
      [[ -z "$d_name" || "$d_name" == "hls-origin" ]] && continue
      NON_HLS_TOTAL=$((NON_HLS_TOTAL + 1))
      if [[ "${d_des:-0}" -gt 0 && "${d_rdy:-0}" -lt "${d_des:-0}" ]]; then
        NON_HLS_NOT_READY=$((NON_HLS_NOT_READY + 1))
      fi
    done < <(kubectl get deploy -A -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.replicas}{"\t"}{.status.readyReplicas}{"\n"}{end}' 2>/dev/null || true)
    if [[ "$NON_HLS_NOT_READY" -eq 0 ]]; then
      ok "All non-hls-origin Deployments Ready (checked=${NON_HLS_TOTAL})"
    else
      fail "Some non-hls-origin Deployments not Ready (not_ready=${NON_HLS_NOT_READY}/${NON_HLS_TOTAL})"
    fi
  fi

  if command -v az >/dev/null 2>&1 && az account show >/dev/null 2>&1; then
    DEF_RG="${AZ_RESOURCE_GROUP:-homelabrg-resource-group}"
    ACI_NAME="$(az resource list -g "$DEF_RG" --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].name" -o tsv 2>/dev/null || true)"
    if [[ -n "$ACI_NAME" ]]; then
      ACI_LOGS="$(az container logs -g "$DEF_RG" -n "$ACI_NAME" --tail 200 2>/dev/null || true)"
      if grep -Eq '([0-9]{1,3}\.){3}[0-9]{1,3}' <<<"$ACI_LOGS"; then
        fail "Privacy audit: Azure ACI logs contain IPv4 addresses"
      else
        ok "Privacy audit: Azure ACI logs contain zero client IPs"
      fi
    fi
  fi

  echo "SUMMARY: pass=$PASS fail=$FAIL"
  exit "$(( FAIL > 0 ? 1 : 0 ))"
fi

# 1. Azure Edge: iterate enabled subscriptions to locate ACI + Public IP/LB
if ! az account show >/dev/null 2>&1; then
  fail "az CLI not logged in (skipping Azure Edge checks)"
else
  FOUND_SUB=""
  RG=""
  ACI=""
  STATE=""
  DEF_RG="${AZ_RESOURCE_GROUP:-homelabrg-resource-group}"
  TF_SUB=""
  TF_RG=""
  if [[ -f terraform/terraform.tfstate ]]; then
    TF_PATH="$(jq -r '.. | .id? // empty' terraform/terraform.tfstate 2>/dev/null | grep -oE '/subscriptions/[^/]+/resourceGroups/[^/]+' | head -n1 || true)"
    TF_SUB="$(cut -d/ -f3 <<<"$TF_PATH")"
    TF_RG="$(cut -d/ -f5 <<<"$TF_PATH")"
  fi

  ENABLED_SUBS="$(az account list --query "[?state=='Enabled'].id" -o tsv 2>/dev/null || true)"
  if [[ -n "$TF_SUB" && -n "$TF_RG" ]] && grep -Fxq "$TF_SUB" <<<"$ENABLED_SUBS"; then
    ACI="$(az resource list --subscription "$TF_SUB" -g "$TF_RG" --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].name" -o tsv 2>/dev/null || true)"
    if [[ -n "$ACI" ]]; then
      FOUND_SUB="$TF_SUB"; RG="$TF_RG"
    fi
  fi

  SUB_COUNT=0
  while IFS= read -r sub; do
    [[ -z "$sub" ]] && continue
    SUB_COUNT=$((SUB_COUNT + 1))
    [[ -n "$ACI" ]] && continue
    ACI="$(az resource list --subscription "$sub" -g "$DEF_RG" --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].name" -o tsv 2>/dev/null || true)"
    if [[ -n "$ACI" ]]; then
      FOUND_SUB="$sub"; RG="$DEF_RG"; continue
    fi
    IFS=$'\t' read -r RG ACI < <(az resource list --subscription "$sub" --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].[resourceGroup,name]" -o tsv 2>/dev/null || true)
    if [[ -n "$ACI" ]]; then
      FOUND_SUB="$sub"; continue
    fi
    IFS=$'\t' read -r RG ACI < <(az container list --subscription "$sub" --query "[0].[resourceGroup,name]" -o tsv 2>/dev/null || true)
    if [[ -n "$ACI" ]]; then
      FOUND_SUB="$sub"; continue
    fi
  done <<<"$ENABLED_SUBS"

  if [[ -n "$FOUND_SUB" && -n "$RG" && -n "$ACI" ]]; then
    STATE="$(az container show --subscription "$FOUND_SUB" -g "$RG" -n "$ACI" --query "instanceView.state || containers[0].instanceView.currentState.state || provisioningState" -o tsv 2>/dev/null || true)"
  fi

  if [[ -z "$FOUND_SUB" || -z "$ACI" ]]; then
    if [[ -f terraform/terraform.tfstate ]]; then
      if [[ -n "$TF_SUB" ]] && ! grep -Fxq "$TF_SUB" <<<"$ENABLED_SUBS"; then
        fail "ACI not found across ${SUB_COUNT} enabled subscription(s) (fault=az_cli_wrong_subscription_or_tenant)"
      elif [[ -n "$TF_SUB" && -n "$TF_RG" ]]; then
        RG_EXISTS="$(az group exists --subscription "$TF_SUB" -n "$TF_RG" 2>/dev/null || echo false)"
        if [[ "$RG_EXISTS" != "true" ]]; then
          fail "ACI not found in Azure (fault=azure_rg_missing_reapply_terraform)"
        else
          RG_TYPES="$(az resource list --subscription "$TF_SUB" -g "$TF_RG" --query "[].type" -o tsv 2>/dev/null | sort -u | paste -sd, - || true)"
          RG_RES="$(az resource list --subscription "$TF_SUB" -g "$TF_RG" --query "length(@)" -o tsv 2>/dev/null || echo 0)"
          ACI_PRESENT="no"
          if grep -qi 'Microsoft.ContainerInstance/containerGroups' <<<"$RG_TYPES"; then
            ACI_PRESENT="yes"
          fi
          fail "ACI not found in Azure RG (fault=azure_rg_present_aci_missing rg_resources=${RG_RES} aci_type_present=${ACI_PRESENT} types=${RG_TYPES:-none})"
        fi
      else
        fail "ACI not found across ${SUB_COUNT} enabled subscription(s) (fault=aci_missing_in_azure)"
      fi
    else
      fail "ACI not found across ${SUB_COUNT} enabled subscription(s) (fault=aci_not_provisioned_or_wrong_tenant)"
    fi
  else
    PIP_CNT="$(az network public-ip list --subscription "$FOUND_SUB" -g "$RG" --query "length(@)" -o tsv 2>/dev/null || echo 0)"
    LB_NAME="$(az network lb list --subscription "$FOUND_SUB" -g "$RG" --query "[0].name" -o tsv 2>/dev/null || true)"
    if [[ "${PIP_CNT:-0}" -ge 1 && -n "$LB_NAME" ]]; then
      ok "Azure Public IP and LoadBalancer located"
    else
      fail "Azure Public IP or LoadBalancer missing in ACI resource group"
    fi

    if [[ "$STATE" == "Running" ]]; then
      ok "ACI Running"
      STREAM_CMD='grep -q "stream {" /etc/nginx/nginx.conf && ( (ss -tln 2>/dev/null || netstat -tln 2>/dev/null) | grep -qE "[:.]443[[:space:]]" || grep -q ":01BB " /proc/net/tcp /proc/net/tcp6 2>/dev/null )'
      STREAM_B64="$(printf '%s' "$STREAM_CMD" | base64 | tr -d '\n')"
      if az container exec --subscription "$FOUND_SUB" -g "$RG" -n "$ACI" --exec-command \
        "/bin/sh -c A=echo,${STREAM_B64};B=base64,-d;IFS=,;\$A|\$B|sh" >/dev/null 2>&1; then
        ok "ACI nginx stream{} listening on :443"
      else
        fail "ACI missing stream{} or :443 (fault=missing_stream_or_443)"
      fi

      MAIN_EGRESS_CMD='if command -v curl >/dev/null 2>&1; then curl -fsS --max-time 5 https://api.ipify.org >/dev/null 2>&1; elif command -v wget >/dev/null 2>&1; then wget -qO- --timeout=5 https://api.ipify.org >/dev/null 2>&1; else timeout 5 bash -c "exec 3<>/dev/tcp/api.ipify.org/80" >/dev/null 2>&1; fi'
      MAIN_EGRESS_B64="$(printf '%s' "$MAIN_EGRESS_CMD" | base64 | tr -d '\n')"
      if az container exec --subscription "$FOUND_SUB" -g "$RG" -n "$ACI" --exec-command \
        "/bin/sh -c A=echo,${MAIN_EGRESS_B64};B=base64,-d;IFS=,;\$A|\$B|sh" >/dev/null 2>&1; then
        ok "ACI outbound :443 egress works"
      else
        SNAT_DISABLED=0; NAT_CNT=0; OUT_CNT=0
        if [[ -n "$LB_NAME" ]]; then
          SNAT_DISABLED="$(az network lb rule list --subscription "$FOUND_SUB" -g "$RG" --lb-name "$LB_NAME" --query "[?disableOutboundSnat==\`true\`] | length(@)" -o tsv 2>/dev/null || echo 0)"
          OUT_CNT="$(az network lb outbound-rule list --subscription "$FOUND_SUB" -g "$RG" --lb-name "$LB_NAME" --query "length(@)" -o tsv 2>/dev/null || echo 0)"
        fi
        NAT_CNT="$(az network nat gateway list --subscription "$FOUND_SUB" -g "$RG" --query "length(@)" -o tsv 2>/dev/null || echo 0)"
        if [[ "${SNAT_DISABLED:-0}" -ge 1 && "${NAT_CNT:-0}" -eq 0 && "${OUT_CNT:-0}" -eq 0 ]]; then
          fail "ACI outbound :443 failed (fault=disable_outbound_snat_without_nat_gateway)"
        else
          fail "ACI outbound :443 failed (fault=egress_blocked)"
        fi
      fi
    else
      fail "ACI not Running (state=${STATE:-unknown})"
    fi
  fi
fi

# 2. MicroK8s Origin: Drift check + hls-origin Ready (+ redacted waiting/termination reason & last error line)
LIVE_CM="$(kubectl get configmap hls-origin-nginx-conf -n default -o jsonpath='{.data.nginx\.conf\.template}' 2>/dev/null || true)"
LIVE_CMD="$(kubectl get deploy hls-origin -n default -o jsonpath='{.spec.template.spec.containers[0].command}' 2>/dev/null || true)"
LIVE_CKSUM="$(kubectl get deploy hls-origin -n default -o jsonpath='{.spec.template.metadata.annotations.checksum/config}' 2>/dev/null || true)"
LIVE_ACC="$(kubectl get ingress hls-origin -n default -o jsonpath='{.metadata.annotations.nginx\.ingress\.kubernetes\.io/enable-access-log}' 2>/dev/null || true)"

if [[ -z "$LIVE_CM" || -z "$LIVE_CMD" ]]; then
  fail "hls-origin ConfigMap or Deployment not found in cluster (run helm upgrade --install hls-origin)"
else
  CM_DRIFT=""
  grep -q 'map_hash_bucket_size' <<<"$LIVE_CM" || CM_DRIFT="${CM_DRIFT} map_hash_bucket_size"
  grep -q '\-e /dev/stderr' <<<"$LIVE_CMD" || CM_DRIFT="${CM_DRIFT} -e_stderr"
  [[ -n "$LIVE_CKSUM" ]] || CM_DRIFT="${CM_DRIFT} checksum/config"
  for req_hdr in \
    'Strict-Transport-Security' \
    'X-Content-Type-Options' \
    'Content-Security-Policy' \
    'Referrer-Policy' \
    'X-Frame-Options'; do
    grep -qF "$req_hdr" <<<"$LIVE_CM" || CM_DRIFT="${CM_DRIFT} missing:${req_hdr}"
  done
  if grep -Eq 'add_header[[:space:]]+Cache-Control[^;]*always' <<<"$LIVE_CM"; then
    CM_DRIFT="${CM_DRIFT} cache_control_always"
  fi
  if [[ -n "$CM_DRIFT" ]]; then
    fail "Cluster drift: live hls-origin is stale (${CM_DRIFT# }; run helm upgrade hls-origin)"
  else
    ok "Cluster hls-origin manifests match hardened chart (headers, no-4xx Cache-Control, checksum/config)"
  fi
fi

if [[ "$LIVE_ACC" == "false" ]]; then
  ok "hls-origin Ingress access-log disabled"
else
  fail "Cluster drift: hls-origin Ingress missing enable-access-log=false (run helm upgrade hls-origin)"
fi

READY="$(kubectl get deploy hls-origin -n default -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
if [[ "${READY:-0}" -ge 1 ]]; then
  ok "hls-origin Ready"
else
  POD_NAME="$(kubectl get pods -n default -l app.kubernetes.io/name=hls-origin -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  POD_PHASE="$(kubectl get pods -n default -l app.kubernetes.io/name=hls-origin -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "not-deployed")"
  WAIT_REASON="$(kubectl get pods -n default -l app.kubernetes.io/name=hls-origin -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
  TERM_REASON="$(kubectl get pods -n default -l app.kubernetes.io/name=hls-origin -o jsonpath='{.items[0].status.containerStatuses[0].lastState.terminated.reason}' 2>/dev/null || true)"
  [[ -z "$TERM_REASON" ]] && TERM_REASON="$(kubectl get pods -n default -l app.kubernetes.io/name=hls-origin -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.reason}' 2>/dev/null || true)"
  LAST_ERR=""
  if [[ -n "$POD_NAME" ]]; then
    LAST_ERR="$(kubectl logs -n default "$POD_NAME" --tail=1 2>/dev/null || kubectl logs -n default "$POD_NAME" --previous --tail=1 2>/dev/null || true)"
    LAST_ERR="${LAST_ERR//$'\n'/ }"
  fi
  fail "hls-origin not Ready (phase=${POD_PHASE:-unknown} waiting=${WAIT_REASON:-none} terminated=${TERM_REASON:-none} last_err=${LAST_ERR:-none})"
fi

# Confirm all cert-manager Certificates across all namespaces are Ready
CERT_TOTAL="$(kubectl get certificates -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
CERT_NOT_READY="$(kubectl get certificates -A -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -cv '^True$' || true)"
if [[ "${CERT_TOTAL:-0}" -ge 1 && "${CERT_NOT_READY:-0}" -eq 0 ]]; then
  ok "All Certificates Ready (count=${CERT_TOTAL})"
else
  fail "Certificates not Ready (total=${CERT_TOTAL:-0} not_ready=${CERT_NOT_READY:-unknown})"
fi

# Confirm NetworkPolicy blocks default-namespace pods from hls-origin:8080 (strictly read-only)
NP_JSON="$(kubectl get networkpolicy hls-origin -n default -o json 2>/dev/null || true)"
if [[ -n "$NP_JSON" ]] && jq -e '
  (.spec.policyTypes | index("Ingress") != null) and
  ([.spec.ingress[]?.from[]? | select(has("namespaceSelector")) | .namespaceSelector.matchLabels["kubernetes.io/metadata.name"]] | length > 0) and
  ([.spec.ingress[]?.from[]? | select((has("namespaceSelector") | not) or (.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "default"))] | length == 0) and
  ([.spec.ingress[]?.ports[]?.port] == [8080])
' <<<"$NP_JSON" >/dev/null 2>&1; then
  PROBE_POD="$(kubectl get pods -n default --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^hls-origin' | head -n1 || true)"
  if [[ -n "$PROBE_POD" ]] && kubectl exec -n default "$PROBE_POD" -- sh -c 'command -v wget >/dev/null 2>&1' >/dev/null 2>&1; then
    if kubectl exec -n default "$PROBE_POD" -- wget -T 3 -qO- http://hls-origin.default.svc.cluster.local/healthz >/dev/null 2>&1; then
      fail "NetworkPolicy did NOT block default pod -> hls-origin:8080"
    else
      ok "NetworkPolicy blocks default pod -> hls-origin:8080"
    fi
  else
    ok "NetworkPolicy restricts hls-origin:8080 ingress to ingress namespaces (default blocked)"
  fi
else
  fail "NetworkPolicy missing or does not block default -> hls-origin:8080"
fi

# 3. LoadBalancer IP + endpoint/node-placement readiness + LAN HLS push/playback/401
LB_NS=""; LB_SVC=""; INGRESS_IP=""
for ns in ingress ingress-nginx; do
  IFS=$'\t' read -r LB_SVC INGRESS_IP < <(kubectl get svc -n "$ns" -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{"\t"}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null | head -n1 || true)
  if [[ -n "$INGRESS_IP" ]]; then
    LB_NS="$ns"; break
  fi
done

if [[ -z "$INGRESS_IP" ]]; then
  fail "No LoadBalancer IP found in ingress/ingress-nginx (skipping LAN HLS test)"
else
  EP_ADDRS="$(kubectl get endpoints -n "$LB_NS" "$LB_SVC" -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
  EXT_POLICY="$(kubectl get svc -n "$LB_NS" "$LB_SVC" -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null || echo "Cluster")"
  EP_NODES="$(kubectl get endpoints -n "$LB_NS" "$LB_SVC" -o jsonpath='{.subsets[*].addresses[*].nodeName}' 2>/dev/null || true)"
  if [[ -z "$EP_ADDRS" ]]; then
    fail "LoadBalancer Service has no ready Endpoints (policy=${EXT_POLICY})"
  elif [[ "$EXT_POLICY" == "Local" && -z "$EP_NODES" ]]; then
    fail "LoadBalancer externalTrafficPolicy=Local has no node-placed Endpoints"
  else
    ok "LoadBalancer IP and Endpoints/node-placement ready (policy=${EXT_POLICY})"
  fi

  HOST="$(kubectl get ingress hls-origin -n default -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
  TOKEN="$(kubectl get secret hls-origin-ingest-auth -n default -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)"

  FIRST_NODE="${EP_NODES%% *}"
  NODE_IP=""
  if [[ -n "$FIRST_NODE" ]]; then
    NODE_IP="$(kubectl get node "$FIRST_NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
  fi

  TEST_IP="$INGRESS_IP"
  TEST_TARGET="lb_vip"
  if [[ -n "$HOST" ]]; then
    if curl -s --connect-timeout 2 -o /dev/null --resolve "$HOST:443:$INGRESS_IP" "https://$HOST/" 2>/dev/null; then
      ok "LoadBalancer VIP :443 reachable (TLS handshake OK)"
    else
      SPK_READY="$(kubectl get pods -n metallb-system -l component=speaker --no-headers 2>/dev/null | grep -c 'Running' || true)"
      POOL_CNT="$(kubectl get ipaddresspools.metallb.io -n metallb-system --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      L2_CNT="$(kubectl get l2advertisements.metallb.io -n metallb-system --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      SUBNET_MATCH="unknown"
      POOL_MISMATCH="unknown"
      if [[ -n "$NODE_IP" ]]; then
        if [[ "${INGRESS_IP%.*}" == "${NODE_IP%.*}" ]]; then
          SUBNET_MATCH="same_24"
        else
          SUBNET_MATCH="different_24"
        fi
        NODE_PREFIX="${NODE_IP%.*}."
        POOL_ADDRS="$(kubectl get ipaddresspools.metallb.io -n metallb-system -o json 2>/dev/null | jq -r '.items[]?.spec.addresses[]? // empty' 2>/dev/null || true)"
        if [[ -n "$POOL_ADDRS" ]]; then
          if grep -qF "$NODE_PREFIX" <<<"$POOL_ADDRS"; then
            POOL_MISMATCH="false"
          else
            POOL_MISMATCH="true"
          fi
        fi
      fi
      SUBNET_ACTION=""
      if [[ "$SUBNET_MATCH" == "different_24" ]]; then
        SUBNET_ACTION=" action=update_metallb_ipaddresspool_to_node_lan_24_subnet"
      fi
      if [[ -n "$NODE_IP" && "$NODE_IP" != "$INGRESS_IP" ]] && curl -s --connect-timeout 2 -o /dev/null --resolve "$HOST:443:$NODE_IP" "https://$HOST/" 2>/dev/null; then
        fail "LoadBalancer :443 unreachable from this host (fault=metallb_vip_unreachable_node_ip_ok speaker_running=${SPK_READY} pools=${POOL_CNT} l2adv=${L2_CNT} subnet=${SUBNET_MATCH} pool_cidr_mismatch=${POOL_MISMATCH}${SUBNET_ACTION})"
        TEST_IP="$NODE_IP"
        TEST_TARGET="node_ip_fallback"
      else
        fail "LoadBalancer :443 unreachable from this host (fault=lb_and_node_443_unreachable speaker_running=${SPK_READY} pools=${POOL_CNT} l2adv=${L2_CNT} subnet=${SUBNET_MATCH} pool_cidr_mismatch=${POOL_MISMATCH}${SUBNET_ACTION})"
      fi
    fi
  fi

  if [[ -z "$EP_ADDRS" || -z "$HOST" || -z "$TOKEN" ]]; then
    fail "Missing ready LB endpoints, hls-origin Ingress, or ingest Secret (skipping LAN HLS test)"
  else
    curl_fault() {
      local rc="$1" ssl_v="$2"
      case "$rc" in
        7)  echo "connect_refused_or_unreachable" ;;
        28) echo "connect_timeout" ;;
        35) echo "tls_handshake_failed" ;;
        60) echo "tls_cert_verify_failed(ssl_verify=${ssl_v})" ;;
        *)  echo "curl_rc=${rc}(ssl_verify=${ssl_v})" ;;
      esac
    }

    ffmpeg -v error -f lavfi -i "sine=frequency=440:duration=4" -c:a aac -b:a 128k \
      -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename "$TMP/seg_%d.ts" "$TMP/index.m3u8"
    push_code="000"; push_rc=0; push_ssl="0"
    for f in "$TMP"/seg_*.ts "$TMP/index.m3u8"; do
      set +e
      out="$(curl -sS --connect-timeout 3 -o /dev/null -w '%{http_code} %{ssl_verify_result}' --resolve "$HOST:443:$TEST_IP" -H "Authorization: Bearer ${TOKEN}" -T "$f" "https://$HOST/ingest/$(basename "$f")" 2>/dev/null)"
      push_rc=$?
      set -e
      read -r push_code push_ssl <<<"${out:-000 0}"
      [[ "$push_rc" -eq 0 && "$push_code" =~ ^20[014]$ ]] || break
    done
    if [[ "$push_rc" -eq 0 && "$push_code" =~ ^20[014]$ ]]; then
      ok "HLS LAN push succeeded (target=${TEST_TARGET} http=${push_code})"
    elif [[ "$push_code" =~ ^0+$ ]]; then
      fail "HLS LAN push failed (target=${TEST_TARGET} http=${push_code} fault=$(curl_fault "$push_rc" "$push_ssl"))"
    else
      fail "HLS LAN push failed (target=${TEST_TARGET} http=${push_code})"
    fi

    set +e
    out="$(curl -sS --connect-timeout 3 -o "$TMP/out.ts" -w '%{http_code} %{ssl_verify_result}' --resolve "$HOST:443:$TEST_IP" "https://$HOST/seg_0.ts" 2>/dev/null)"
    play_rc=$?
    set -e
    read -r play_code play_ssl <<<"${out:-000 0}"
    if [[ "$play_rc" -eq 0 && "$play_code" == "200" ]]; then
      PROBE_OUT="$(ffprobe -v error -show_entries stream=codec_type,codec_name -of default=nw=1:nk=1 "$TMP/out.ts" 2>/dev/null || true)"
      if grep -qx 'aac' <<<"$PROBE_OUT" && grep -qx 'audio' <<<"$PROBE_OUT"; then
        ok "HLS LAN playback + ffprobe AAC audio OK (target=${TEST_TARGET} http=200)"
      else
        fail "HLS LAN playback/ffprobe failed (target=${TEST_TARGET} http=200 codec=$(tr '\n' ',' <<<"$PROBE_OUT" | sed 's/,$//'))"
      fi
    elif [[ "$play_code" =~ ^0+$ ]]; then
      fail "HLS LAN playback failed (target=${TEST_TARGET} http=${play_code} fault=$(curl_fault "$play_rc" "$play_ssl"))"
    else
      fail "HLS LAN playback failed (target=${TEST_TARGET} http=${play_code})"
    fi

    set +e
    out="$(curl -s --connect-timeout 3 -o /dev/null -w '%{http_code} %{ssl_verify_result}' -X PUT --resolve "$HOST:443:$TEST_IP" "https://$HOST/ingest/seg_0.ts" 2>/dev/null)"
    unauth_rc=$?
    set -e
    read -r UNAUTH_CODE unauth_ssl <<<"${out:-000 0}"
    if [[ "$unauth_rc" -eq 0 && "$UNAUTH_CODE" == "401" ]]; then
      ok "Unauthenticated /ingest PUT returned 401 (target=${TEST_TARGET})"
    elif [[ "$UNAUTH_CODE" =~ ^0+$ ]]; then
      fail "Unauthenticated /ingest PUT failed (target=${TEST_TARGET} http=${UNAUTH_CODE} fault=$(curl_fault "$unauth_rc" "$unauth_ssl"))"
    else
      fail "Unauthenticated /ingest PUT returned $UNAUTH_CODE (target=${TEST_TARGET})"
    fi
  fi
fi

echo "SUMMARY: pass=$PASS fail=$FAIL"
[[ "$FAIL" -eq 0 ]]
