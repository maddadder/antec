# Antec Homelab Edge & MicroK8s Platform

Infrastructure-as-Code (Terraform on Azure) and Kubernetes Helm charts for a zero-trust homelab edge proxy, DDNS-backed origin cluster (MicroK8s), cert-manager DNS-01 TLS automation, and outbound-only encoder HLS live streaming (`hls-origin`).

## Architecture & Traffic / TLS / Ingest Flow

```
  Public Listeners / encoder host
              │
              │  HTTP :80 (301 -> HTTPS, /healthz)
              │  HTTPS :443 (TLS passthrough — never terminated at Azure)
              ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ Azure Edge (terraform/)                                             │
  │  Standard Public IP ─► Standard LB (disable_outbound_snat = true)   │
  │   ├─ HTTP Probe:  GET :80/healthz                                   │
  │   ├─ HTTPS Probe: TCP :443                                          │
  │   └─ ACI Nginx 1.27.3-alpine (10.10.0.0/24, NSG-hardened)           │
  │       └─ stream { resolver [REDACTED-public_ip]; proxy_pass $origin_upstream; }
  └───────────┬─────────────────────────────────────────────────────────┘
              │  TCP :443 (TLS SNI preserved)
              │  Resolves DDNS hostname (TF_VAR_origin_host) updated by ddns-route53
              ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ Home Router / NAT  ──►  MicroK8s Ingress LoadBalancer               │
  │  charts/leenet-ingress (namespace: ingress, externalTrafficPolicy:  │
  │  Local, ingressClassName: nginx)                                    │
  │   ├─ Terminates TLS using cert-manager Secrets in `default`:        │
  │   │   • example-dns-tls   (CloudDNS DNS-01)             │
  │   │   • leenet-link-route53-dns-tls   (Route53 DNS-01)              │
  │   │   • paintedravendesign-com-route53-dns-tls                      │
  │   │   • tnt86-com-route53-dns-tls                                   │
  │   └─ Routes by Host + Path to ClusterIP Services (namespace: default)
  └───────────┬─────────────────────────────────────────────────────────┘
              │  NetworkPolicy: Ingress ONLY from namespaces labeled
              │  kubernetes.io/metadata.name in {ingress-nginx, ingress}
              ▼
  ┌─────────────────────────────────────────────────────────────────────┐
  │ Workload Pods (non-root, readOnlyRootFilesystem/drop ALL caps)      │
  │  • hls-origin (stream.example.invalid, TCP :8080, Egress: [])          │
  │  • open-webui, whisper-live, mollysocket, nostr-rs-relay, shopstr   │
  │  • ddns-route53 (Ingress: [], Egress: UDP/TCP :53 & TCP :443 only)  │
  └─────────────────────────────────────────────────────────────────────┘
```

### End-to-End Dependency & Hardening Matrix (`origin/master..HEAD`)

| Layer | Component / File | Upstream Dependency | Downstream Target | Removed Hardcodes / RBAC / NetworkPolicy / Secrets |
|---|---|---|---|---|
| **Azure Edge** | `terraform/main.tf`, `terraform/app-variables.tf`, `terraform/terraform.tfvars.example` | Azure RM (`=4.47.0`), `ARM_*` env vars, `TF_VAR_origin_host` | Home router / DDNS (`var.origin_host:var.origin_port`, default `443`) | Removed `origin.example.invalid:443`, `YOUR_HOME_SERVER_PUBLIC_IP`, `nginx:latest` (pinned `public.ecr.aws/nginx/nginx:1.27.3-alpine`), unused `prefix`/`location` vars. Added Standard LB/IP (`disable_outbound_snat = true`), HTTP `/healthz` + TCP `:443` probes, NSG `Deny-All-Inbound/Outbound` on both subnets, `[REDACTED-public_ip]` DNS resolver in generated `stream {}`. |
| **Edge Static Ref** | `nginx/nginx.conf` | — | Reference `:80` `/healthz` + `301` HTTPS redirect config | Removed hardcoded `stream { proxy_pass example.com:<chosen_random_port>; }`; added `server_tokens off`, TLSv1.2/1.3, `/healthz`. |
| **DDNS Updater** | `charts/ddns-route53` | AWS Route53 API | Updates DNS A records read by Azure ACI `resolver [REDACTED-public_ip]` | Removed `Z0000000000000`, `origin.example.invalid.`/`*.origin.example.invalid.`, `Europe/Paris` TZ (now `UTC`), `:latest` tag (pinned `2.12.0`). Added `NetworkPolicy` (Ingress denied; Egress UDP/TCP `53` + TCP `443` only). Parameterized `route53.hostedZoneId` (required), `route53.recordsSet`, Secret `<release>-auth`. |
| **Ingress & TLS** | `charts/leenet-ingress` | MicroK8s `ingress` namespace (`nginx-ingress-microk8s`), `cert-manager` | Issues 4 wildcard TLS Secrets in `default`; routes `ingressClassName: nginx` | Deleted `clusterrolebinding.yaml` (`admin-user` -> `cluster-admin`). Added `externalTrafficPolicy: Local` on `LoadBalancer.yaml`; changed `gateway.yaml` `ingressClassName: public` -> `nginx`. Removed hardcoded ACME email, GCP project, AWS `accessKeyID`, `namespace: default` from `ClusterIssuer-*`. Parameterized `cert-manager/route53-secret` and `cert-manager/clouddns-dns01-solver-svc-acct`. |
| **HLS Origin** | `charts/hls-origin` | `leenet-ingress` (`stream.example.invalid`, `example-dns-tls`) | Local `emptyDir` `/srv/hls` (`256Mi`, pruned to `maxKeepSegments: 24`) | `automountServiceAccountToken: false`, non-root `101:101`, `readOnlyRootFilesystem: true`, `drop: [ALL]`, `RuntimeDefault` seccomp. `NetworkPolicy`: Ingress from `kubernetes.io/metadata.name in {ingress-nginx, ingress}` on TCP `8080`; `Egress: []`. Secret `hls-origin-ingest-auth` (`token` key) or `ingest.token`. |
| **App Workloads** | `charts/{mollysocket,whisper-live,*-shopstr,*-nostr-rs-relay}` | `ingress` / `ingress-nginx` namespace `NetworkPolicy` | ClusterIP Services (`service.port`) | Added `NetworkPolicy` restricting Ingress to `ingress-nginx` / `ingress` namespaces on `service.port`. Enabled `runAsNonRoot: true`, `RuntimeDefault` seccomp, `allowPrivilegeEscalation: false`, `drop: [ALL]`. Pinned `mollysocket` image tag `latest` -> `2.1.0`. |

---

## Clean-Room Bootstrap Prerequisites

Every step below includes the exact command and the verification check that proves it succeeded.

1. **Verify ingress namespace labels** (required by all workload `NetworkPolicy` manifests; Kubernetes >= 1.21 populates `kubernetes.io/metadata.name` automatically):
   ```bash
   kubectl get ns ingress ingress-nginx --show-labels 2>/dev/null || true
   # If your active ingress controller namespace lacks kubernetes.io/metadata.name:
   kubectl label namespace ingress kubernetes.io/metadata.name=ingress --overwrite
   # Verify:
   kubectl get ns ingress -o jsonpath='{.metadata.labels.kubernetes\.io/metadata\.name}{"\n"}'
   # Expected: ingress
   ```

2. **Provision cert-manager DNS-01 solver secrets** (in `cert-manager` namespace):
   ```bash
   kubectl create secret generic -n cert-manager route53-secret \
     --from-literal=secret-access-key="YOUR_KEY_FROM_AWS"
   kubectl create secret generic -n cert-manager clouddns-dns01-solver-svc-acct \
     --from-file=key.json=/path/to/key.json
   # Verify both secrets exist with expected keys:
   kubectl get secret -n cert-manager route53-secret -o jsonpath='{.data.secret-access-key}' | wc -c
   kubectl get secret -n cert-manager clouddns-dns01-solver-svc-acct -o jsonpath='{.data.key\.json}' | wc -c
   ```

3. **Create local gitignored Helm values and pre-create `hls-origin-ingest-auth`**:
   ```bash
   cp charts/leenet-ingress/values.example.yaml charts/leenet-ingress/values.local.yaml
   cp charts/hls-origin/values.example.yaml charts/hls-origin/values.local.yaml
   # Edit both values.local.yaml files with real values; keep ingest.existingSecretName: "hls-origin-ingest-auth" and ingest.token: ""

   INGEST_TOKEN="$(openssl rand -hex 32)"
   kubectl create secret generic hls-origin-ingest-auth \
     --namespace default \
     --from-literal=token="$INGEST_TOKEN"
   # Verify secret length (64 hex chars):
   kubectl get secret hls-origin-ingest-auth -n default -o jsonpath='{.data.token}' | base64 -d | wc -c
   ```

4. **Install `leenet-ingress`, `hls-origin`, and (optionally) `ddns-route53`**:
   ```bash
   helm upgrade --install leenet-ingress ./charts/leenet-ingress \
     --namespace default \
     -f ./charts/leenet-ingress/values.local.yaml

   helm upgrade --install hls-origin ./charts/hls-origin \
     --namespace default \
     -f ./charts/hls-origin/values.local.yaml

   # Prove no plaintext ingest token or Secret resource was stored in the Helm release manifest:
   test "$(helm get manifest hls-origin -n default | grep -c '^kind: Secret$')" -eq 0
   helm get manifest hls-origin -n default | grep -A3 'name: INGEST_TOKEN'
   # Expected: [REDACTED-kv_secret]Ref.name: hls-origin-ingest-auth, key: token

   # Optional DDNS updater:
   helm upgrade --install ddns-route53 ./charts/ddns-route53 \
     --namespace default \
     --set route53.hostedZoneId="Z_YOUR_HOSTED_ZONE_ID" \
     --set 'route53.recordsSet[0].name=origin.example.com.' \
     --set Route53AccessKeyId="YOUR_KEY_ID" \
     --set Route53SecretAccessKey="YOUR_KEY_SECRET"
   ```

5. **Provision Azure Edge with Terraform**:
   ```bash
   export ARM_CLIENT_ID="YOUR_CLIENT_ID"
   export ARM_SUBSCRIPTION_ID="YOUR_SUBSCRIPTION_ID"
   export ARM_TENANT_ID="YOUR_TENANT_ID"
   export ARM_CLIENT_SECRET="YOUR_CLIENT_SECRET"
   # TF_VAR_origin_host must be non-empty so terraform/main.tf generates nginx stream {} on :443.
   export TF_VAR_origin_host="your-ddns-hostname.example"

   cd terraform
   terraform init
   terraform plan -out=tfplan
   terraform apply tfplan
   # Verify azurerm_subnet.homelabrg-subnet retains ACI delegation and Microsoft.ContainerInstance/containerGroups is provisioned:
   terraform state list | grep -E 'azurerm_subnet\.homelabrg-subnet|azurerm_container_group\.homelab_container_group'
   ACI_NAME="$(az resource list -g homelabrg-resource-group --resource-type Microsoft.ContainerInstance/containerGroups --query "[0].name" -o tsv)"
   az container show -g homelabrg-resource-group -n "$ACI_NAME" --query instanceView.state -o tsv
   # Expected: Running (dry-docked in Azure; no home router ports need to be open yet)
   ```

6. **Align MetalLB `IPAddressPool` to the MicroK8s node `/24` LAN subnet**:
   MetalLB `L2Advertisement` ARP only resolves from LAN clients when the `IPAddressPool` range shares the MicroK8s node's `/24` LAN subnet.
   ```bash
   # 1. Inspect the node InternalIP /24 prefix and current MetalLB pool/L2Advertisement:
   NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
   echo "Node /24 prefix: ${NODE_IP%.*}.0/24"
   kubectl get ipaddresspools.metallb.io,l2advertisements.metallb.io -n metallb-system -o yaml

   # 2. Check that the target sub-range (.240-.250) has no active LAN hosts or DHCP overlap:
   for i in $(seq 240 250); do
     ping -c1 -W1 "${NODE_IP%.*}.$i" >/dev/null 2>&1 && echo "IN USE: ${NODE_IP%.*}.$i" || true
   done

   # 3. Update the IPAddressPool (and L2Advertisement) to an unused range in the node's /24 LAN subnet
   #    (adjust .240-.250 if any address printed IN USE or overlaps your router DHCP pool):
   POOL_NAME="$(kubectl get ipaddresspools.metallb.io -n metallb-system -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
   POOL_NAME="${POOL_NAME:-default-addresspool}"
   METALLB_RANGE="${NODE_IP%.*}.240-${NODE_IP%.*}.250"
   cat <<EOF | kubectl apply -f -
   apiVersion: metallb.io/v1beta1
   kind: IPAddressPool
   metadata:
     name: ${POOL_NAME}
     namespace: metallb-system
   spec:
     addresses:
     - ${METALLB_RANGE}
   ---
   apiVersion: metallb.io/v1beta1
   kind: L2Advertisement
   metadata:
     name: default-advertise-all-pools
     namespace: metallb-system
   spec:
     ipAddressPools:
     - ${POOL_NAME}
   EOF

   # 4. Verify svc/ingress (managed by charts/leenet-ingress/templates/LoadBalancer.yaml) receives an EXTERNAL-IP inside ${NODE_IP%.*}.0/24:
   VIP="$(kubectl get svc -n ingress ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
   echo "VIP /24: ${VIP%.*}.0/24  Node /24: ${NODE_IP%.*}.0/24"
   # If VIP /24 != Node /24, delete the stale LoadBalancer Service and re-run Helm so MetalLB allocates from the new pool:
   if [[ "${VIP%.*}" != "${NODE_IP%.*}" ]]; then
     kubectl delete svc -n ingress ingress
     helm upgrade --install leenet-ingress ./charts/leenet-ingress --namespace default --reuse-values -f ./charts/leenet-ingress/values.local.yaml
     kubectl get svc -n ingress ingress
   fi
   ```

7. **Verify LAN Feature Plane & Azure Dry-Dock Readiness (`fail=0` gate)**:
   Run the read-only, privacy-redacted diagnostic script on the LAN with zero WAN ports opened on the home router:
   ```bash
   bash scripts/diag-readonly.sh
   ```
   This verifies:
   - Azure Edge (dry-docked): `Microsoft.ContainerInstance/containerGroups` is `Running` (or lists sanitized provider types via `az resource list --query "[].type"` with `fault=azure_rg_present_aci_missing` if missing), `nginx` `stream {}` is listening on `:443`, and outbound `:443` egress succeeds.
   - MicroK8s Origin: `hls-origin` ConfigMap/Deployment/Ingress match the hardened chart, pod is Ready, all `cert-manager` Certificates are Ready, and `NetworkPolicy` blocks default-namespace pods from `hls-origin:8080`.
   - LAN Streaming Path (MetalLB VIP `:443`): TLS handshake succeeds (or flags `fault=metallb_vip_unreachable_node_ip_ok` with `subnet=different_24 pool_cidr_mismatch=true action=update_metallb_ipaddresspool_to_node_lan_24_subnet`), Bearer-authenticated `PUT /ingest` of AAC HLS segments and `index.m3u8` succeeds, unauthenticated `PUT /ingest/seg_0.ts` returns `401`, and `ffprobe` decodes `codec_type=audio` / `codec_name=aac`.
   - **Gate:** Do not open any home router port-forward or run `--external` until `bash scripts/diag-readonly.sh` prints `SUMMARY: pass=... fail=0`.

---

## Brownfield Upgrade Path (Preserving Live Secrets & Certs)

1. **Inspect live cluster state and `cluster-admin` removal impact before upgrading**:
   ```bash
   kubectl get clusterissuers,certificates,secrets -n default
   kubectl get secrets -n cert-manager
   helm list -n default
   helm get values leenet-ingress -n default -o yaml
   # Check if anything relies on the old admin-user ClusterRoleBinding (deleted in this branch):
   kubectl get clusterrolebinding admin-user -o yaml 2>/dev/null || echo "not present"
   kubectl get pods -A -o jsonpath='{range .items[?(@.spec.serviceAccountName=="admin-user")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'
   ```

2. **Pre-create `hls-origin-ingest-auth` before installing `hls-origin`** (and verify no `Secret` is emitted by Helm):
   ```bash
   INGEST_TOKEN="$(openssl rand -hex 32)"
   kubectl create secret generic hls-origin-ingest-auth \
     --namespace default \
     --from-literal=token="$INGEST_TOKEN" \
     --dry-run=client -o yaml | kubectl apply -f -
   # Verify existingSecretName suppresses charts/hls-origin/templates/secret.yaml:
   test "$(helm template hls-origin ./charts/hls-origin -f ./charts/hls-origin/values.local.yaml | grep -c '^kind: Secret$')" -eq 0
   ```

3. **Dry-run and upgrade `leenet-ingress` with `--reuse-values`** (use `--reuse-values` only when upgrading an existing release so prior live values are preserved; omit `--reuse-values` on a clean-room first install):
   ```bash
   helm upgrade leenet-ingress ./charts/leenet-ingress \
     --namespace default \
     --reuse-values \
     -f ./charts/leenet-ingress/values.local.yaml \
     --dry-run --debug | head -n 40

   helm upgrade leenet-ingress ./charts/leenet-ingress \
     --namespace default \
     --reuse-values \
     -f ./charts/leenet-ingress/values.local.yaml

   # Verify issuers and certificates remain Ready:
   kubectl get clusterissuers,certificates -n default
   ```

4. **Rollback if an upgrade breaks ingress or issuers**:
   ```bash
   helm history leenet-ingress -n default
   helm rollback leenet-ingress <PREVIOUS_REVISION> -n default
   kubectl get clusterissuers,certificates,ingress -n default
   ```

---

## encoder Outbound HLS Push Contract (`hls-origin`)

`hls-origin` (`https://stream.example.invalid` by default) accepts **outbound HTTPS pushes from encoder** and serves **public CORS-enabled HLS playback** without any inbound port-forwarding to the DJ PC.

### Authentication & Limits
- **Header:** `Authorization: Bearer <INGEST_TOKEN>` (read from `hls-origin-ingest-auth` secret key `token`). Missing or invalid tokens return `401 Unauthorized`.
- **Max upload size:** `16m` (`ingest.maxBodySize`, enforced on both the Ingress via `proxy-body-size: "16m"` and Nginx `client_max_body_size`). Request/response buffering is disabled on the Ingress.
- **Segment retention:** A background pruner in the pod retains the newest `24` segments (`ingest.maxKeepSegments`) and removes older `/srv/hls/seg_*.ts` files every 10s.

### Endpoints

| Method(s) | Path | Auth | Behavior |
|---|---|---|---|
| `PUT`, `POST` | `/ingest/_probe` | Bearer required | Bandwidth probe (`BandwidthProbe`); returns `204 No Content`. |
| `PUT`, `DELETE` | `/ingest/index.m3u8` | Bearer required | WebDAV upload/delete of HLS playlist (`/srv/hls/index.m3u8`). |
| `PUT`, `DELETE` | `/ingest/seg_<N>.ts` | Bearer required | WebDAV upload/delete of MPEG-TS segment (`^/ingest/(index\.m3u8\|seg_[0-9]+\.ts)$`). |
| `GET`, `HEAD`, `OPTIONS` | `/index.m3u8` | Public | Serves `application/vnd.apple.mpegurl` with `Cache-Control: no-cache, no-store, must-revalidate` and CORS headers. |
| `GET`, `HEAD`, `OPTIONS` | `/seg_<N>.ts` | Public | Serves `video/mp2t` with `Cache-Control: public, max-age=60` and CORS headers. |
| `GET` | `/healthz` | Public | Pod liveness/readiness check; returns `200 "ok\n"`. |

Public playback responses include `Access-Control-Allow-Origin: *`, `Access-Control-Allow-Methods: GET, HEAD, OPTIONS`, `Access-Control-Allow-Headers: Range, Origin, Accept, Content-Type`, and `Access-Control-Expose-Headers: Content-Length, Content-Range`. Hidden paths (`/.`) and `*.tmp` files return `404`.

---

## Local Verification (Docker)

All checks below run against committed `.example` files and dummy placeholders:

```bash
# 1. ShellCheck on setup.example.sh
docker run --rm -v "$(pwd):/mnt:ro" koalaman/shellcheck:stable /mnt/setup.example.sh

# 2. Terraform fmt, init, validate, and nginx -t on the Terraform-generated stream {} config
docker run --rm -v "$(pwd)/terraform:/workspace:ro" -w /workspace \
  hashicorp/terraform:latest fmt -check -recursive
cp -r terraform /tmp/tf-verify
docker run --rm --entrypoint /bin/sh -v /tmp/tf-verify:/workspace -w /workspace \
  hashicorp/terraform:latest -c 'terraform init -backend=false && terraform validate'

# 3. Helm strict lint, template, and Secret suppression check across all charts
docker run --rm --entrypoint /bin/sh -v "$(pwd)/charts:/charts:ro" \
  alpine/helm:latest -c '
  set -e
  helm lint --strict /charts/hls-origin -f /charts/hls-origin/values.example.yaml
  test "$(helm template hls-origin /charts/hls-origin -f /charts/hls-origin/values.example.yaml | grep -c "^kind: Secret$")" -eq 0
  helm lint --strict /charts/leenet-ingress -f /charts/leenet-ingress/values.example.yaml
  helm template leenet-ingress /charts/leenet-ingress -f /charts/leenet-ingress/values.example.yaml > /dev/null
  helm lint --strict /charts/ddns-route53 --set route53.hostedZoneId=Z0000000000000
  helm template ddns-route53 /charts/ddns-route53 --set route53.hostedZoneId=Z0000000000000 > /dev/null
  for c in mollysocket paintedravendesign-nostr-rs-relay paintedravendesign-shopstr tnt86-nostr-rs-relay tnt86-shopstr whisper-live open-webui; do
    helm lint --strict "/charts/$c"
    helm template "$c" "/charts/$c" > /dev/null
  done
'

# 4. Nginx syntax check (nginx/nginx.conf + rendered hls-origin ConfigMap) + live curl contract test
docker run --rm -v "$(pwd)/nginx/nginx.conf:/etc/nginx/nginx.conf:ro" \
  nginx:1.27.3-alpine nginx -t

docker run --rm --entrypoint /bin/sh -v "$(pwd)/charts:/charts:ro" alpine/helm:latest -c \
  'helm template hls-origin /charts/hls-origin -f /charts/hls-origin/values.example.yaml -s templates/configmap.yaml' \
  | awk '/nginx\.conf\.template: \|/{flag=1; next} flag{sub(/^    /, ""); print}' \
  | sed 's/__INGEST_TOKEN__/dummy-test-token/g' > /tmp/hls-nginx.conf

CID=$(docker run -d --rm -p 127.0.0.1:18080:8080 -v /tmp/hls-nginx.conf:/etc/nginx/hls.conf:ro nginx:1.27.3-alpine \
  sh -c 'mkdir -p /srv/hls/.tmp /tmp/client_temp /tmp/proxy_temp /tmp/fastcgi_temp /tmp/uwsgi_temp /tmp/scgi_temp && chown -R nginx:nginx /srv/hls /tmp && exec nginx -c /etc/nginx/hls.conf -g "daemon off;"')
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT
sleep 1
curl -sf http://127.0.0.1:18080/healthz
test "$(curl -s -o /dev/null -w '%{http_code}' -X PUT http://127.0.0.1:18080/ingest/_probe)" -eq 401
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Authorization: Bearer dummy-test-token' http://127.0.0.1:18080/ingest/_probe)" -eq 204
test "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'Authorization: Bearer dummy-test-token' -d '#EXTM3U' http://127.0.0.1:18080/ingest/index.m3u8)" -eq 201
curl -si http://127.0.0.1:18080/index.m3u8 | grep -qi 'Access-Control-Allow-Origin: \*'
```

---

## Post-Cutover External Verification (VPN / Off-LAN)

Run this section **only after** `bash scripts/diag-readonly.sh` passes with `fail=0` on the LAN.

1. **Enable the single-IP Azure-outbound-only router rule**:
   - Forward external TCP `443` on the home router to the MicroK8s MetalLB LoadBalancer VIP on port `443`.
   - Restrict the firewall/port-forward source IP allowlist to **only** the Azure egress Public IP used by `homelab-containergroup`.

2. **Verify external TLS passthrough, `401` auth, and AAC playback over VPN / off-LAN**:
   ```bash
   # Uses kubectl ingress host if kubeconfig is reachable, or pass EDGE_PUBLIC_HOST explicitly:
   EDGE_PUBLIC_HOST="stream.example.com" bash scripts/diag-readonly.sh --external
   # Optional: set AZURE_EDGE_IP="<azure-lb-public-ip>" to test via --resolve before DNS propagation.
   ```
   Expected output:
   - `[PASS] External TLS passthrough verified (verify_code=0)` (`openssl s_client` against `:443`)
   - `[PASS] External unauthenticated /ingest PUT returned 401`
   - `[PASS] External HLS playback + ffprobe AAC audio OK (http=200)`
   - `SUMMARY: pass=3 fail=0`
