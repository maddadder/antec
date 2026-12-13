Deployment Runbook (Zero-Trust Operator Workflow)

All scripts default to dry-run (`helm lint`, `helm template`, stale-registry check, and `kubectl diff`). Cluster/registry mutations require `--apply`. Every `deploy.sh` run (except `scrub-keys` and `--help`) writes a secret-redacted log to `logs/deploy-<ts>.log` (gitignored).

================================================================================
PART 1: LINEAR OPERATOR RUNBOOK
================================================================================

Recommended Single-Command Path (runs diagnose -> plan all -> apply -> verify -> guaranteed scrub-keys on EXIT, all in one redacted logs/deploy-<ts>.log):
  chmod 600 ~/.kube/config   # or your ephemeral kubeconfig path
  export ANTEC_EXPECTED_CONTEXT=microk8s
  ./scripts/deploy.sh release --apply --skip-build

  (Omit `--apply` for a full dry-run pass; omit `--skip-build` to run local tests, `docker build`, and `docker push` to `localhost:32000` via tunnel.)

Manual Step-by-Step Alternative (Steps 1 -> 5 in order):

Step 1 — Set kubeconfig & expected cluster context (on host)
  chmod 600 ~/.kube/config   # or your ephemeral kubeconfig path
  export ANTEC_KUBECONFIG=/path/to/ephemeral-kubeconfig.yaml   # optional; overrides KUBECONFIG / ~/.kube/config
  export ANTEC_EXPECTED_CONTEXT=microk8s

Step 2 — Capture read-only baseline & preview dry-run diffs
  ./scripts/deploy.sh diagnose
  ./scripts/deploy.sh plan all

  - `diagnose` writes a read-only snapshot into `logs/deploy-<ts>.log` (context, `helm list -A`, `pods/pvc/ingress/certificate/order/challenge`, `Warning` events, `kubectl describe nodes` GPU/conditions, `container-registry` exposure, `whisper-live` pod summary, redacted `helm get values -a`, and `llm.example.invalid` TLS/ingress probes).
  - `plan all` (or `plan <service>`) is strictly read-only (`helm lint`, `helm template`, stale `192.168.8.103` check, and `kubectl diff`; rejects `--apply`).

Step 3 — Open registry tunnel & build/push custom images (skip to Step 4 with --skip-build if already pushed)
  In a separate terminal, open the encrypted loopback tunnel (zero `insecure-registries` needed):
    kubectl port-forward -n container-registry svc/registry 32000:5000
    (or: ssh -N -L 32000:127.0.0.1:32000 <node>)

  Before building `whisper-live`, download the Whisper model:
    bash ../WhisperLive/setup.sh

  Note: `./scripts/deploy.sh apply <custom-app>` automatically runs repo checks, `docker build`, `verify_registry_ready` (checks `http://localhost:32000/v2/`), and `docker push` before `helm upgrade`. If you prefer to build/push manually first, run:
    docker build --no-cache -t localhost:32000/tnt86-shopstr:1.0.17 ../tnt86-shopstr && docker push localhost:32000/tnt86-shopstr:1.0.17
    docker build --no-cache -t localhost:32000/paintedravendesign-shopstr:1.0.17 ../paintedravendesign-shopstr && docker push localhost:32000/paintedravendesign-shopstr:1.0.17
    docker build --no-cache -t localhost:32000/whisperlive-gpu:1.0.38 ../WhisperLive && docker push localhost:32000/whisperlive-gpu:1.0.38

Step 4 — Roll out services one at a time
  Run one service at a time (add `--skip-build` if you already pushed in Step 3):
    ./scripts/deploy.sh apply tnt86-nostr-rs-relay
    ./scripts/deploy.sh apply paintedravendesign-nostr-rs-relay
    ./scripts/deploy.sh apply tnt86-shopstr
    ./scripts/deploy.sh apply paintedravendesign-shopstr
    ./scripts/deploy.sh apply whisper-live
    ./scripts/deploy.sh apply open-webui
    ./scripts/deploy.sh apply mollysocket
    ./scripts/deploy.sh apply ddns-route53 --reuse-values

  Notes for Step 4:
  - Stateful charts (`open-webui`, `tnt86-nostr-rs-relay`, `paintedravendesign-nostr-rs-relay`) back up SQLite to `.sqlite.bak` (path + byte size) and enforce `sqlite3 PRAGMA integrity_check == ok` (aborting the deploy if integrity check fails).
  - On single-GPU node `aurus`, `open-webui` is pinned to `nvidia.com/gpu: 0` in `charts/open-webui/values-override.yaml` so `whisper-live` holds the single GPU.
  - Guarded core infra (`leenet-ingress`, `hls-origin`) is excluded from `all` and requires explicit `--guard-confirm`:
      ./scripts/deploy.sh apply leenet-ingress --guard-confirm
  - To roll back any release:
      ./scripts/deploy.sh <service> --rollback <PREV_REV>

Step 5 — Verify live endpoints, scrub credentials & hand back redacted log
  ./scripts/deploy.sh verify
  ./scripts/deploy.sh scrub-keys
  unset ANTEC_KUBECONFIG ANTEC_DOCKER_CONFIG

  - `verify` checks `stream.example.invalid` + TLS/HTTP/NIP-11/WS across all services.
  - `scrub-keys` deletes explicit ephemeral files and audits for lingering credentials.
  - Share `logs/deploy-<ts>.log` (secret-redacted) for post-deploy verification.

================================================================================
PART 2: REFERENCE APPENDIX
================================================================================

Host-vs-Sandbox Split (`antec-sandbox`):
- `~/git/antec/.devcontainer/` runs `antec-sandbox` with `helm`, `kubectl`, `shellcheck`, `node`, `python3`, and `git`, with `/var/run/docker.sock` intentionally unmounted and `/home/antec/.kube/` kept empty.
- Run `helm` / `kubectl` / `shellcheck` / dry-run checks inside `antec-sandbox` (zero production keys).
- Run `docker build`, `docker push` (to `localhost:32000` via tunnel), `diagnose`, and `--apply` on the host with ephemeral credentials.

Kubeconfig Precedence & Permissions:
- `init_ephemeral_auth` resolves the active kubeconfig in order:
  1. `$ANTEC_KUBECONFIG` (overrides `$KUBECONFIG` when set)
  2. `$KUBECONFIG` (single path or colon-separated list)
  3. `${HOME}/.kube/config`
- Any existing resolved kubeconfig file looser than `0600` (e.g. `0644`) triggers a warning.

Failure, Backup & Scrubbing Gates:
- `verify_registry_ready`: aborts `docker push` if `http://localhost:32000/v2/` is unreachable.
- Stale-IP gate: aborts `deploy_helm_service` if `192.168.8.103` appears in rendered manifests.
- `backup_sqlite_pod`: aborts stateful upgrade if `sqlite3 PRAGMA integrity_check` != `ok`.
- Post-deploy snapshot: logs `kubectl get pods,certificates,ingress` and `Warning` events on both success and failure (`ANTEC_AUTO_ROLLBACK=1` auto-rolls back to `PREV_REV` on failure).
- `scrub-keys`: deletes `$ANTEC_KUBECONFIG`, `~/.kube/antec-prod.yaml`, `~/.kube/antec-prod.tmp`, and `$ANTEC_DOCKER_CONFIG`; audits and warns (without deleting) if `~/.kube/config`, `$KUBECONFIG`, `~/.docker/config.json`, `charts/*/values.local.y*ml`, `key.json`, or a dirty git tree remain.

CLI Flags & Environment Variables:
- Subcommands (`deploy.sh`): `release [--apply] [--skip-build]`, `plan [all|<service>]`, `apply <service>`, `diagnose`, `verify`, `scrub-keys`, `-h|--help` (legacy: `all [--include-guarded]`, `<service>`).
- Per-service flags (`deploy-common.sh`): `--dry-run`, `--apply`, `--tag <ver>`, `--repo-dir <path>`, `--skip-build`, `--allow-dirty`, `--rollback <rev>`, `--verify`, `--diagnose`, `--namespace <ns>`, `--release <name>`, `--expected-context <re>`, `--allow-any-context`, `--reuse-values`, `--no-reuse-values`, `--timeout <dur>`, `--backup-dir <dir>`, `--guard-confirm`.
- Environment variables: `ANTEC_KUBECONFIG`, `ANTEC_EXPECTED_CONTEXT`, `ANTEC_DOCKER_CONFIG`, `ANTEC_EPHEMERAL_CLEANUP`, `ANTEC_REGISTRY`, `ANTEC_REPO_BASE`, `ANTEC_NAMESPACE`, `ANTEC_TIMEOUT`, `ANTEC_BACKUP_DIR`, `ANTEC_AUTO_ROLLBACK`, `ANTEC_GUARD_CONFIRM`, `ANTEC_LOG_DIR`, `ANTEC_LOG_FILE`, `ANTEC_NO_LOG`.
