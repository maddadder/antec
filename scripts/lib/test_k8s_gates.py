#!/usr/bin/env python3
"""Unit tests for scripts/lib/k8s_gates.py."""

import json
import os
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
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    spec:
      containers:
      - name: app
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
              name: my-secret
              key: c
"""
        self.assertEqual(
            k8s_gates.extract_k8s_refs(manifest),
            [("secret", "my-secret"), ("configmap", "my-cm")],
        )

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


if __name__ == "__main__":
    unittest.main()
