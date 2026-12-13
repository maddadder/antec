Deployment Scripts (Ephemeral-Key Operator Workflow)

All scripts default to dry-run (`helm lint`, `helm template`, and `kubectl diff` when a cluster is reachable). Cluster/registry mutations require `--apply`. Guarded core infra (`leenet-ingress`, `hls-origin`) additionally requires `--guard-confirm`. Every `deploy.sh` run (except `scrub-keys` and `--help`) writes a secret-redacted log to `logs/deploy-<ts>.log` (gitignored).

Host-vs-Sandbox Split (`antec-sandbox`):
- `~/git/antec/.devcontainer/` runs `antec-sandbox` with `helm`, `kubectl`, `shellcheck`, `node`, `python3`, and `git`, with `/var/run/docker.sock` intentionally unmounted and zero shared mounts/networks with Nostr/Marmot sandboxes.
- Run `helm` / `kubectl` / `shellcheck` / dry-run checks inside `antec-sandbox` (with zero production keys staged).
- Run `docker build`, `docker push` (to `localhost:32000` over an encrypted tunnel — zero `insecure-registries` needed), and `--apply` / `diagnose` on the host with ephemeral credentials, then scrub keys and hand back only the redacted `logs/deploy-<ts>.log` for post-deploy verification.
  - Before pushing to `localhost:32000`, open a tunnel in another terminal:
    `kubectl port-forward -n container-registry svc/registry 32000:5000` (or `ssh -N -L 32000:127.0.0.1:32000 <node>`).

Kubeconfig Resolution & Permissions:
- `init_ephemeral_auth` resolves the active kubeconfig in precedence order:
  1. `$ANTEC_KUBECONFIG` (overrides `$KUBECONFIG` when set)
  2. `$KUBECONFIG` (supports single paths and colon-separated lists)
  3. `${HOME}/.kube/config` (default fallback when neither env var is set)
- Any existing resolved kubeconfig file with permissions looser than `0600` (e.g. `0644`) triggers a warning; always run `chmod 600` on kubeconfig files.

4-Step Zero-Trust Operator Workflow:

1. Capture read-only baseline & TLS diagnostics on host (before any mutations):
   - Stage credentials using one of the supported kubeconfig setups (`chmod 600`):
     - `export ANTEC_KUBECONFIG=/path/to/ephemeral-kubeconfig.yaml` (recommended for ephemeral runs), OR
     - `export KUBECONFIG=/path/to/kubeconfig.yaml` (or colon-separated paths), OR
     - `${HOME}/.kube/config`
   - `export ANTEC_EXPECTED_CONTEXT=microk8s`
   - `./scripts/deploy.sh diagnose` (captures `helm list -A`, `pods/pvc/ingress/certificate/order/challenge`, warning events, and `llm.example.invalid` TLS/ingress details into `logs/deploy-<ts>.log`).

2. Review dry-run diff, then apply (one service at a time):
   - Preview all app charts (no cluster mutations):
     `./scripts/deploy.sh all`
   - Apply one service (runs local tests/build/push for custom apps or `--skip-build` if already pushed, logs `PREV_REV` & `kubectl diff` summary, backs up SQLite/PVC for stateful charts with path/size, and upgrades with `--wait`):
     `./scripts/deploy.sh tnt86-shopstr --apply --skip-build`
     `./scripts/deploy.sh open-webui --apply`
   - Override tag or repo path for future upgrades without editing scripts:
     `./scripts/deploy.sh tnt86-shopstr --tag 1.0.18 --repo-dir ~/git/tnt86-shopstr --apply`
   - Roll back if needed:
     `./scripts/deploy.sh open-webui --rollback <PREV_REV>`
   - Guarded infra (`leenet-ingress`, `hls-origin`) requires explicit opt-in:
     `./scripts/deploy.sh leenet-ingress --apply --guard-confirm`

3. Scrub keys & verify endpoints:
   - Remove temporary kubeconfig/docker-config and audit for any lingering local secret files:
     `./scripts/deploy.sh scrub-keys`
     - Deletes explicit ephemeral paths (`$ANTEC_KUBECONFIG`, `~/.kube/antec-prod.yaml`, `~/.kube/antec-prod.tmp`, `$ANTEC_DOCKER_CONFIG`).
     - Audits and warns (without deleting) if `~/.kube/config`, any existing `$KUBECONFIG` file, `~/.docker/config.json`, `charts/*/values.local.y*ml`, `key.json`, or a dirty git working tree remain.
   - Verify all external TLS/HTTP/NIP-11/WS endpoints + `stream.example.invalid`:
     `./scripts/deploy.sh verify`

4. Share `logs/deploy-<ts>.log` (secret-redacted) for post-deploy verification.
