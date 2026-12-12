#!/usr/bin/env bash
set -euo pipefail

# Verify ingress namespace label required by workload NetworkPolicies (K8s >= 1.21 sets this automatically)
# kubectl get ns ingress ingress-nginx --show-labels
# kubectl label namespace ingress kubernetes.io/metadata.name=ingress --overwrite

# Align MetalLB IPAddressPool in metallb-system to the node's InternalIP (<node-ip>-<node-ip> or an unused /24 LAN IP):
# kubectl patch ipaddresspool -n metallb-system default-addresspool --type=merge -p '{"spec":{"addresses":["<node-ip>-<node-ip>"]}}'
# If svc/ingress still holds an outdated VIP, delete it before running helm upgrade below:
# kubectl delete svc -n ingress ingress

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
