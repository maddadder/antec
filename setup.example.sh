#!/usr/bin/env bash
set -euo pipefail

# Verify ingress namespace label required by workload NetworkPolicies (K8s >= 1.21 sets this automatically)
# kubectl get ns ingress ingress-nginx --show-labels
# kubectl label namespace ingress kubernetes.io/metadata.name=ingress --overwrite

# Align MetalLB IPAddressPool + L2Advertisement in metallb-system to an unused range in the node's /24 LAN subnet
# NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
# for i in $(seq 240 250); do ping -c1 -W1 "${NODE_IP%.*}.$i" >/dev/null 2>&1 && echo "IN USE: ${NODE_IP%.*}.$i" || true; done
# POOL_NAME="$(kubectl get ipaddresspools.metallb.io -n metallb-system -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
# POOL_NAME="${POOL_NAME:-default-addresspool}"
# METALLB_RANGE="${NODE_IP%.*}.240-${NODE_IP%.*}.250"   # adjust if any IP printed IN USE or overlaps router DHCP
# cat <<EOF | kubectl apply -f -
# apiVersion: metallb.io/v1beta1
# kind: IPAddressPool
# metadata:
#   name: ${POOL_NAME}
#   namespace: metallb-system
# spec:
#   addresses:
#   - ${METALLB_RANGE}
# ---
# apiVersion: metallb.io/v1beta1
# kind: L2Advertisement
# metadata:
#   name: default-advertise-all-pools
#   namespace: metallb-system
# spec:
#   ipAddressPools:
#   - ${POOL_NAME}
# EOF
# VIP="$(kubectl get svc -n ingress ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
# if [[ -n "$VIP" && "${VIP%.*}" != "${NODE_IP%.*}" ]]; then
#   kubectl delete svc -n ingress ingress
#   # (then run the helm upgrade --install leenet-ingress step below)
# fi

# Provision DNS-01 solver secrets once (replace placeholders before running)
# kubectl create secret generic -n cert-manager route53-secret \
#   --from-literal=secret-access-key="YOUR_KEY_FROM_AWS"
# kubectl create secret generic -n cert-manager clouddns-dns01-solver-svc-acct \
#   --from-file=key.json

# Copy .example values files to gitignored values.local.yaml and edit locally:
# cp ./charts/leenet-ingress/values.example.yaml ./charts/leenet-ingress/values.local.yaml
# cp ./charts/hls-origin/values.example.yaml ./charts/hls-origin/values.local.yaml

# Install/upgrade ingress & cert-manager issuers
# (Use --reuse-values on brownfield upgrades to preserve live values; omit on clean-room first install)
# helm upgrade --install leenet-ingress ./charts/leenet-ingress \
#   --namespace default \
#   --reuse-values \
#   -f ./charts/leenet-ingress/values.local.yaml

# Create ingest auth secret once (preferred over passing token via Helm values)
# INGEST_TOKEN="$(openssl rand -hex 32)"
# kubectl create secret generic hls-origin-ingest-auth \
#   --namespace default \
#   --from-literal=token="$INGEST_TOKEN"

# Install/upgrade outbound-only HLS origin/ingest pod for stream.example.invalid
# helm upgrade --install hls-origin ./charts/hls-origin \
#   --namespace default \
#   -f ./charts/hls-origin/values.local.yaml

# Optional: Install/upgrade DDNS updater for Route53
# helm upgrade --install ddns-route53 ./charts/ddns-route53 \
#   --namespace default \
#   --set route53.hostedZoneId="Z_YOUR_HOSTED_ZONE_ID" \
#   --set 'route53.recordsSet[0].name=origin.example.com.' \
#   --set Route53AccessKeyId="YOUR_ROUTE53_KEY_ID" \
#   --set Route53SecretAccessKey="YOUR_ROUTE53_KEY_SECRET"

echo "Review and uncomment the target install commands in setup.example.sh before running."
