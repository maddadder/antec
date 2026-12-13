Deployment Scripts (Ephemeral-Key Operator Workflow)

All scripts default to dry-run (`helm lint`, `helm template`, and `kubectl diff` when a cluster is reachable). Cluster/registry mutations require `--apply`. Guarded core infra (`leenet-ingress`, `hls-origin`) additionally requires `--guard-confirm`.

3-Step Operator Workflow:

1. Stage ephemeral credentials on this PC (never commit secrets or pass them via `--set`):
   - Copy your temporary kubeconfig to a `chmod 600` file and point `ANTEC_KUBECONFIG` (or `KUBECONFIG`) at it:
     `chmod 600 ~/.kube/antec-prod.yaml`
     `export ANTEC_KUBECONFIG=~/.kube/antec-prod.yaml`
     `export ANTEC_EXPECTED_CONTEXT=microk8s`
   - For `ddns-route53`, `leenet-ingress`, or `hls-origin` first-time/non-`--reuse-values` deploys, create gitignored `charts/<chart>/values.local.yaml` (`chmod 600`) or pre-create K8s Secrets.
   - If pushing to `192.168.8.103:32000`, stage registry auth in an isolated `DOCKER_CONFIG` if needed (`export ANTEC_DOCKER_CONFIG=/tmp/docker-antec`).

2. Review dry-run diff, then apply:
   - Preview all app charts (no cluster mutations):
     `./scripts/deploy.sh all`
   - Apply one service (runs local tests/build/push for custom apps, backs up SQLite/PVC for stateful charts, captures `PREV_REV`, and upgrades with `--wait`):
     `./scripts/deploy.sh tnt86-shopstr --apply`
     `./scripts/deploy.sh open-webui --apply`
   - Override tag or repo path for future upgrades without editing scripts:
     `./scripts/deploy.sh tnt86-shopstr --tag 1.0.18 --repo-dir ~/git/tnt86-shopstr --apply`
   - Roll back if needed:
     `./scripts/deploy.sh open-webui --rollback <PREV_REV>`
   - Guarded infra (`leenet-ingress`, `hls-origin`) requires explicit opt-in:
     `./scripts/deploy.sh leenet-ingress --apply --guard-confirm`

3. Scrub keys & verify endpoints:
   - Remove temporary kubeconfig/docker-config and check for any lingering local secret files:
     `./scripts/deploy.sh scrub-keys`
   - Verify all external TLS/HTTP/NIP-11/WS endpoints + `stream.example.invalid`:
     `./scripts/deploy.sh verify`
