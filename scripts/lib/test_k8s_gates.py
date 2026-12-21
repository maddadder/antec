#!/usr/bin/env python3
"""Unit tests for scripts/lib/k8s_gates.py."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

import k8s_gates


class TestK8sGates(unittest.TestCase):
    def test_valid_port_graph_and_security(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-client
spec:
  template:
    metadata:
      labels:
        app: web-client
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
      containers:
      - name: web
        image: nginx:1.27
        ports:
        - containerPort: 8080
        securityContext:
          capabilities:
            drop:
            - ALL
---
apiVersion: v1
kind: Service
metadata:
  name: web-client
spec:
  selector:
    app: web-client
  ports:
  - port: 80
    targetPort: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web-client
spec:
  podSelector:
    matchLabels:
      app: web-client
  ingress:
  - ports:
    - port: 8080
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "web-client")
        self.assertEqual(errors, [])

    def test_rejects_nonroot_without_uid(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bad-nonroot
spec:
  template:
    spec:
      securityContext:
        runAsNonRoot: true
      containers:
      - name: app
        image: nginx:1.27
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "bad-nonroot")
        self.assertTrue(any("runAsNonRoot" in e for e in errors))

    def test_rejects_home_root_for_nonroot(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bad-home
spec:
  template:
    spec:
      securityContext:
        runAsUser: 1000
      containers:
      - name: app
        env:
        - name: HOME
          value: /root
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "bad-home")
        self.assertTrue(any("HOME=/root" in e for e in errors))

    def test_rejects_privileged_port_without_net_bind_service(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: bad-port
spec:
  template:
    spec:
      securityContext:
        runAsUser: 1000
      containers:
      - name: app
        securityContext:
          capabilities:
            drop:
            - ALL
        ports:
        - containerPort: 80
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "bad-port")
        self.assertTrue(any("containerPort 80 < 1024" in e for e in errors))

    def test_rejects_open_webui_without_secret_key(self):
        manifest = """---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: open-webui
spec:
  template:
    spec:
      securityContext:
        runAsUser: 1001
      containers:
      - name: open-webui
        image: ghcr.io/open-webui/open-webui:v0.14.0
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "open-webui")
        self.assertTrue(any("WEBUI_SECRET_KEY" in e for e in errors))

    def test_rejects_shopstr_missing_main_container_database_url(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            db_dir = os.path.join(tmpdir, "utils", "db")
            os.makedirs(db_dir)
            with open(os.path.join(db_dir, "db-service.ts"), "w", encoding="utf-8") as fh:
                fh.write("const url = process.env.DATABASE_URL;\n")
            manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: tnt86-shopstr
spec:
  template:
    spec:
      securityContext:
        runAsUser: 1001
        runAsNonRoot: true
      initContainers:
      - name: init-db
        env:
        - name: DATABASE_URL
          value: postgres://x
      containers:
      - name: shopstr
        image: localhost:32000/tnt86-shopstr:1.0.17
"""
            errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "tnt86-shopstr", tmpdir, "1.0.17")
            self.assertTrue(any("DATABASE_URL" in e for e in errors))

    def test_rejects_networkpolicy_port_drift(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-client
spec:
  template:
    metadata:
      labels:
        app: web-client
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
      containers:
      - name: web
        image: nginx:1.27
        ports:
        - containerPort: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web-client
spec:
  podSelector:
    matchLabels:
      app: web-client
  ingress:
  - ports:
    - port: 80
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "web-client")
        self.assertTrue(any("NetworkPolicy/web-client: ingress port 80" in e for e in errors))

    def test_rejects_service_targetport_drift(self):
        manifest = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-client
spec:
  template:
    metadata:
      labels:
        app: web-client
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
      containers:
      - name: web
        image: nginx:1.27
        ports:
        - containerPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: web-client
spec:
  selector:
    app: web-client
  ports:
  - port: 80
    targetPort: 9090
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(manifest, "web-client")
        self.assertTrue(any("Service/web-client: targetPort 9090" in e for e in errors))

    def test_extract_k8s_refs(self):
        manifest = """---
apiVersion: v1
kind: Secret
metadata:
  name: self-declared-secret
---
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    spec:
      volumes:
      - name: cfg
        configMap:
          name: ext-cm
      - name: sec
        secret:
          secretName: vol-secret
      containers:
      - name: app
        envFrom:
        - secretRef:
            name: envfrom-secret
        - configMapRef:
            name: envfrom-cm
        env:
        - name: A
          valueFrom:
            [REDACTED-kv_secret]Ref:
              name: my-secret
              key: a
        - name: B
          valueFrom:
            configMapKeyRef:
              name: my-cm
              key: b
        - name: C
          valueFrom:
            [REDACTED-kv_secret]Ref:
              name: self-declared-secret
              key: c
"""
        self.assertEqual(
            k8s_gates.extract_k8s_refs(manifest),
            [
                ("configmap", "ext-cm"),
                ("secret", "vol-secret"),
                ("secret", "envfrom-secret"),
                ("configmap", "envfrom-cm"),
                ("secret", "my-secret"),
                ("configmap", "my-cm"),
            ],
        )

    def test_rejects_named_targetport_and_ingress_drift(self):
        bad_named = """---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
spec:
  template:
    metadata:
      labels:
        app: app
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
      containers:
      - name: app
        ports:
        - name: http
          containerPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: app
spec:
  selector:
    app: app
  ports:
  - name: http
    port: 80
    targetPort: grpc
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app
spec:
  rules:
  - host: example.com
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: app
            port:
              number: 8080
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(bad_named, "app")
        self.assertTrue(any("named targetPort 'grpc'" in e for e in errors))
        self.assertTrue(any("Ingress/app: backend service 'app' port 8080" in e for e in errors))

    def test_rejects_dangling_ingress_service_and_missing_chart_configmap(self):
        bad_refs = """---
apiVersion: v1
kind: ConfigMap
metadata:
  name: app-schema
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
spec:
  template:
    spec:
      volumes:
      - name: schema
        configMap:
          name: wrong-schema
      containers:
      - name: app
        image: nginx:1.27
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app
spec:
  rules:
  - host: example.com
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: missing-svc
            port:
              number: 80
"""
        errors, _, _ = k8s_gates.check_manifest_contracts(bad_refs, "app")
        self.assertTrue(any("references ConfigMap 'wrong-schema'" in e for e in errors))
        self.assertTrue(any("backend service 'missing-svc' not found" in e for e in errors))

    def test_real_helm_charts_pass_contracts(self):
        repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
        charts = [
            ("tnt86-nostr-rs-relay", []),
            ("paintedravendesign-nostr-rs-relay", []),
            ("shopstr-postgres", []),
            ("tnt86-shopstr", []),
            ("paintedravendesign-shopstr", []),
            ("whisper-live", []),
            ("open-webui", ["-f", os.path.join(repo_root, "charts/open-webui/values-override.yaml")]),
            ("mollysocket", []),
            ("ddns-route53", ["--set", "route53.hostedZoneId=ZDRYRUNPLACEHOLDER"]),
            (
                "leenet-ingress",
                [
                    "--set", "acme.email=dryrun@example.com",
                    "--set", "route53.accessKeyID=AKIA_DRYRUN_PLACEHOLDER",
                    "--set", "gcloud.project=dryrun-project",
                ],
            ),
            ("hls-origin", ["--set", "ingest.existingSecretName=hls-origin-ingest-auth"]),
        ]
        for name, extra in charts:
            chart_dir = os.path.join(repo_root, "charts", name)
            res = subprocess.run(
                ["helm", "template", name, chart_dir, "-n", "default"] + extra,
                capture_output=True,
                text=True,
                check=True,
            )
            errors, _, _ = k8s_gates.check_manifest_contracts(res.stdout, name)
            self.assertEqual(errors, [], f"Chart {name} failed contracts: {errors}")

    def test_cross_chart_resource_collisions(self):
        with tempfile.NamedTemporaryFile("w+", encoding="utf-8") as tf:
            k8s_gates.record_tracked_resources(
                "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: shared-schema\n",
                "chart-a",
                "default",
                tf.name,
            )
            k8s_gates.record_tracked_resources(
                "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: shared-schema\n",
                "chart-b",
                "default",
                tf.name,
            )
            errors = k8s_gates.check_cross_chart_collisions(tf.name)
            self.assertEqual(len(errors), 1)
            self.assertIn("ConfigMap/shared-schema", errors[0])

        with tempfile.NamedTemporaryFile("w+", encoding="utf-8") as tf:
            k8s_gates.record_tracked_resources(
                "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: shared-schema\n",
                "chart-a",
                "default",
                tf.name,
            )
            k8s_gates.record_tracked_resources(
                "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: shared-schema\n  namespace: other\n",
                "chart-b",
                "default",
                tf.name,
            )
            self.assertEqual(k8s_gates.check_cross_chart_collisions(tf.name), [])

    def test_cross_chart_producer_consumer_edges(self):
        with tempfile.NamedTemporaryFile("w+", encoding="utf-8") as tf:
            k8s_gates.record_tracked_resources(
                "---\napiVersion: cert-manager.io/v1\nkind: Certificate\nmetadata:\n  name: cert\nspec:\n  secretName: valid-tls\n",
                "leenet-ingress",
                "default",
                tf.name,
            )
            k8s_gates.record_tracked_resources(
                "---\napiVersion: acid.zalan.do/v1\nkind: [REDACTED-connstring]://\nmetadata:\n  name: shopstr-pg\nspec:\n  users:\n    tnt86_shopstr: []\n",
                "shopstr-postgres",
                "default",
                tf.name,
            )
            k8s_gates.record_tracked_resources(
                "---\napiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n  name: app\nspec:\n  tls:\n  - secretName: valid-tls\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: app\nspec:\n  template:\n    spec:\n      containers:\n      - name: app\n        env:\n        - name: DB_USER\n          valueFrom:\n            [REDACTED-kv_secret]Ref:\n              name: tnt86-shopstr.shopstr-pg.credentials.[REDACTED-connstring]://.acid.zalan.do\n              key: username\n",
                "tnt86-shopstr",
                "default",
                tf.name,
            )
            self.assertEqual(k8s_gates.check_cross_chart_edges(tf.name), [])

            k8s_gates.record_tracked_resources(
                "---\napiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n  name: bad-app\nspec:\n  tls:\n  - secretName: missing-tls\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: bad-app\nspec:\n  template:\n    spec:\n      containers:\n      - name: app\n        env:\n        - name: DB_USER\n          valueFrom:\n            [REDACTED-kv_secret]Ref:\n              name: wrong-user.shopstr-pg.credentials.[REDACTED-connstring]://.acid.zalan.do\n              key: username\n",
                "bad-chart",
                "default",
                tf.name,
            )
            errors = k8s_gates.check_cross_chart_edges(tf.name)
            self.assertEqual(len(errors), 2)
            self.assertTrue(any("TLS_SECRET 'missing-tls'" in e for e in errors))
            self.assertTrue(any("PG_CRED 'wrong-user.shopstr-pg.credentials.[REDACTED-connstring]://.acid.zalan.do'" in e for e in errors))

    def test_kubeconform_rejects_invalid_crd_schema(self):
        if not shutil.which("kubeconform"):
            self.skipTest("kubeconform not installed")
        repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
        schema_loc = os.path.join(
            repo_root,
            "scripts/lib/schemas/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json",
        )
        bad_crd = """---
apiVersion: acid.zalan.do/v1
kind: [REDACTED-connstring]://
metadata:
  name: shopstr-pg
spec:
  teamId: shopstr
  volume:
    size: 5Gi
  numberOfInstances: 1
  [REDACTED-connstring]://:
    version: "16"
  bogusUnknownField: true
"""
        res = subprocess.run(
            [
                "kubeconform",
                "-strict",
                "-kubernetes-version",
                "1.33.0",
                "-schema-location",
                "default",
                "-schema-location",
                schema_loc,
            ],
            input=bad_crd,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("bogusUnknownField", res.stdout + res.stderr)

    def test_fast_fail_and_stale_sts_pods(self):
        pods_json = json.dumps(
            {
                "items": [
                    {
                        "metadata": {
                            "name": "sts-0",
                            "creationTimestamp": "2026-12-14T00:00:00Z",
                            "ownerReferences": [{"kind": "StatefulSet"}],
                        },
                        "status": {
                            "containerStatuses": [
                                {"state": {"waiting": {"reason": "CrashLoopBackOff"}}}
                            ]
                        },
                    },
                    {
                        "metadata": {
                            "name": "new-pod",
                            "creationTimestamp": "2026-12-14T00:02:00Z",
                            "ownerReferences": [{"kind": "ReplicaSet"}],
                        },
                        "status": {
                            "containerStatuses": [
                                {"state": {"waiting": {"reason": "CreateContainerConfigError"}}}
                            ]
                        },
                    },
                ]
            }
        )
        # 2026-12-14T00:01:00Z == 1797206460
        cutoff = 1797206460
        self.assertEqual(k8s_gates.find_stale_sts_pods(pods_json, cutoff), ["sts-0"])
        self.assertEqual(k8s_gates.find_fast_fail_pod(pods_json, cutoff), "new-pod (CreateContainerConfigError)")

    def test_hls_nginx_headers_rejects_dropped_location_if_and_404_cache_control(self):
        bad_conf = """
        http {
            server {
                listen 8080;
                add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
                add_header X-Content-Type-Options "nosniff" always;
                add_header Content-Security-Policy "default-src 'none'; sandbox" always;
                add_header Referrer-Policy "no-referrer" always;
                add_header X-Frame-Options "DENY" always;

                location = /index.m3u8 {
                    if ($request_method = OPTIONS) {
                        add_header Access-Control-Allow-Origin "*" always;
                        add_header Content-Length 0;
                        return 204;
                    }
                    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
                    add_header X-Content-Type-Options "nosniff" always;
                    add_header Content-Security-Policy "default-src 'none'; sandbox" always;
                    add_header Referrer-Policy "no-referrer" always;
                    add_header X-Frame-Options "DENY" always;
                    add_header Cache-Control "public, max-age=1, s-maxage=1" always;
                }
            }
        }
        """
        errs = k8s_gates.check_hls_nginx_headers(bad_conf, "ConfigMap/hls-origin-nginx-conf")
        self.assertTrue(any("if ($request_method = OPTIONS)" in e and "x-content-type-options" in e for e in errs), errs)
        self.assertTrue(any("Content-Length on 204" in e for e in errs), errs)
        self.assertTrue(any("Cache-Control uses 'always'" in e for e in errs), errs)

    def test_hls_nginx_headers_rejects_missing_always_and_duplicates(self):
        bad_conf = """
        http {
            server {
                listen 8080;
                add_header Strict-Transport-Security "max-age=31536000; includeSubDomains";
                add_header X-Content-Type-Options "nosniff" always;
                add_header X-Content-Type-Options "nosniff" always;
                add_header Content-Security-Policy "default-src 'none'; sandbox" always;
                add_header Referrer-Policy "no-referrer" always;
                add_header X-Frame-Options "SAMEORIGIN" always;
            }
        }
        """
        errs = k8s_gates.check_hls_nginx_headers(bad_conf)
        self.assertTrue(any("missing 'always'" in e and "strict-transport-security" in e for e in errs), errs)
        self.assertTrue(any("duplicate security header 'x-content-type-options'" in e for e in errs), errs)
        self.assertTrue(any("x-frame-options" in e and "SAMEORIGIN" in e for e in errs), errs)

    def test_static_web_helm_template_passes_contracts_and_sha256_roundtrip(self):
        import hashlib
        import subprocess
        import tempfile
        import yaml

        repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
        chart_dir = os.path.join(repo_root, "charts", "hls-origin")
        samples = {
            "index.html": "<!doctype html><html><body>ok &amp; <test></body></html>\n",
            "style.css": "body { color: #fff; }\n",
            "app.js": "console.log('ok');\n",
        }
        with tempfile.TemporaryDirectory() as td:
            args = [
                "helm", "template", "hls-origin", chart_dir, "-n", "default",
                "--set", "ingest.existingSecretName=hls-origin-ingest-auth",
                "--set", "staticWeb.enabled=true",
            ]
            expected_hashes = {}
            for name, content in samples.items():
                p = os.path.join(td, name)
                with open(p, "w", encoding="utf-8", newline="") as fh:
                    fh.write(content)
                expected_hashes[name] = hashlib.sha256(content.encode("utf-8")).hexdigest()
                escaped = name.replace(".", "\\.")
                args += ["--set-file", f"staticWeb.files.{escaped}={p}"]
            res = subprocess.run(args, capture_output=True, text=True, check=True)
            errors, _, _ = k8s_gates.check_manifest_contracts(res.stdout, "hls-origin")
            self.assertEqual(errors, [], f"unexpected errors: {errors}")
            docs = [d for d in yaml.safe_load_all(res.stdout) if isinstance(d, dict)]
            dep = next(d for d in docs if d.get("kind") == "Deployment")
            ann = dep["spec"]["template"]["metadata"]["annotations"]
            self.assertTrue(ann.get("checksum/static"), "missing checksum/static annotation")
            mounts = dep["spec"]["template"]["spec"]["containers"][0]["volumeMounts"]
            static_mount = next(m for m in mounts if m.get("name") == "static-web")
            self.assertEqual(static_mount.get("mountPath"), "/srv/static")
            self.assertTrue(static_mount.get("readOnly"))
            self.assertNotIn("subPath", static_mount)
            scm = next(
                d for d in docs
                if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "hls-origin-static-web"
            )
            for name, exp_hash in expected_hashes.items():
                actual_hash = hashlib.sha256(scm["data"][name].encode("utf-8")).hexdigest()
                self.assertEqual(actual_hash, exp_hash, f"byte mismatch for {name}")

    def test_static_web_nginx_rejects_route_class_and_redirect_regressions(self):
        bad_conf = """
        http {
            server {
                listen 8080;
                charset utf-8;
                add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
                add_header X-Content-Type-Options "nosniff" always;
                add_header Content-Security-Policy "default-src 'none'; script-src 'self'" always;
                add_header Referrer-Policy "no-referrer" always;
                add_header X-Frame-Options "DENY" always;

                location = / {
                    alias /srv/static/index.html;
                    charset utf-8;
                    limit_except GET HEAD {
                        deny all;
                    }
                    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
                    add_header X-Content-Type-Options "nosniff" always;
                    add_header Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self'; media-src 'self' blob:; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;
                    add_header Referrer-Policy "no-referrer" always;
                    add_header X-Frame-Options "DENY" always;
                    add_header Cache-Control "no-cache";
                }

                location = /app.js {
                    limit_except GET HEAD POST {
                        deny all;
                    }
                    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
                    add_header X-Content-Type-Options "nosniff" always;
                    add_header Content-Security-Policy "default-src 'none'; sandbox" always;
                    add_header Referrer-Policy "no-referrer" always;
                    add_header X-Frame-Options "DENY" always;
                    add_header Cache-Control "no-cache" always;
                }
            }
        }
        """
        errs = k8s_gates.check_hls_nginx_headers(bad_conf, "ConfigMap/hls-origin-nginx-conf")
        self.assertTrue(any("'charset' at server scope" in e for e in errs), errs)
        self.assertTrue(any("missing 'absolute_redirect off;'" in e for e in errs), errs)
        self.assertTrue(any("missing 'port_in_redirect off;'" in e for e in errs), errs)
        self.assertTrue(any("server" in e and "content-security-policy" in e for e in errs), errs)
        self.assertTrue(any("/app.js" in e and "content-security-policy" in e for e in errs), errs)
        self.assertTrue(any("Cache-Control uses 'always'" in e for e in errs), errs)
        self.assertTrue(any("limit_except allows" in e and "POST" in e for e in errs), errs)
        self.assertTrue(any("text/javascript js" in e for e in errs), errs)
        self.assertTrue(any("charset_types text/javascript" in e for e in errs), errs)
        self.assertTrue(any("uses 'alias' on 'location = /'" in e for e in errs), errs)


if __name__ == "__main__":
    unittest.main()
