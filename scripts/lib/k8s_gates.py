#!/usr/bin/env python3
"""Static and runtime Kubernetes manifest/pod gate checks for antec deploy scripts."""

import argparse
import datetime
import json
import os
import re
import sys
from typing import Any, Dict, List, Optional, Set, Tuple

import yaml

WORKLOAD_KINDS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Pod"}
TRACKED_RESOURCE_KINDS = {"ConfigMap", "Secret", "Service", "Deployment", "StatefulSet", "Ingress"}
FAST_FAIL_REASONS = {
    "CrashLoopBackOff",
    "CreateContainerConfigError",
    "ImagePullBackOff",
    "ErrImagePull",
    "InvalidImageName",
}
STALE_STS_REASONS = {"CrashLoopBackOff", "Error", "CreateContainerConfigError"}

HLS_REQUIRED_SECURITY_HEADERS: Dict[str, str] = {
    "strict-transport-security": "max-age=31536000; includeSubDomains",
    "x-content-type-options": "nosniff",
    "content-security-policy": "default-src 'none'; sandbox",
    "referrer-policy": "no-referrer",
    "x-frame-options": "DENY",
}

STATIC_WEB_CSP = (
    "default-src 'none'; script-src 'self'; style-src 'self'; "
    "media-src 'self' blob:; connect-src 'self'; img-src 'self' data:; "
    "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
)
STATIC_WEB_ROUTES: Set[str] = {
    "location = /",
    "location = /index.html",
    "location = /style.css",
    "location = /app.js",
}
STATIC_WEB_REQUIRED_HEADERS: Dict[str, str] = {
    **HLS_REQUIRED_SECURITY_HEADERS,
    "content-security-policy": STATIC_WEB_CSP,
}


def _tokenize_nginx(text: str) -> List[str]:
    """Tokenize nginx config into words, quoted strings, '{', '}', and ';'."""
    tokens: List[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch.isspace():
            i += 1
        elif ch == "#":
            while i < n and text[i] != "\n":
                i += 1
        elif ch in "{};":
            tokens.append(ch)
            i += 1
        elif ch in ('"', "'"):
            quote = ch
            i += 1
            buf: List[str] = []
            while i < n and text[i] != quote:
                if text[i] == "\\" and i + 1 < n:
                    buf.append(text[i + 1])
                    i += 2
                else:
                    buf.append(text[i])
                    i += 1
            if i < n:
                i += 1
            tokens.append("".join(buf))
        else:
            buf = []
            while i < n and not text[i].isspace() and text[i] not in "{};#":
                buf.append(text[i])
                i += 1
            tokens.append("".join(buf))
    return tokens


def check_hls_nginx_headers(nginx_conf: str, doc_name: str = "ConfigMap/nginx") -> List[str]:
    """Enforce add_header inheritance, exact security headers, and no-4xx Cache-Control."""
    tokens = _tokenize_nginx(nginx_conf)
    errors: List[str] = []

    stack: List[Dict[str, Any]] = [
        {
            "header": "root",
            "add_headers": [],
            "returns": [],
            "directives": [],
            "inherit_mode": "on",
            "children": [],
        }
    ]
    current_stmt: List[str] = []

    for tok in tokens:
        if tok == "{":
            hdr = " ".join(current_stmt).strip()
            current_stmt = []
            parent = stack[-1]
            node = {
                "header": hdr,
                "add_headers": [],
                "returns": [],
                "directives": [],
                "inherit_mode": parent["inherit_mode"],
                "children": [],
            }
            parent["children"].append(node)
            stack.append(node)
        elif tok == "}":
            current_stmt = []
            if len(stack) > 1:
                stack.pop()
        elif tok == ";":
            if current_stmt:
                cmd = current_stmt[0]
                stack[-1]["directives"].append(list(current_stmt))
                if cmd == "add_header" and len(current_stmt) >= 3:
                    name = current_stmt[1]
                    val = current_stmt[2]
                    always = len(current_stmt) >= 4 and current_stmt[-1] == "always"
                    stack[-1]["add_headers"].append((name, val, always))
                elif cmd == "add_header_inherit" and len(current_stmt) >= 2:
                    stack[-1]["inherit_mode"] = current_stmt[1]
                elif cmd == "return" and len(current_stmt) >= 2:
                    stack[-1]["returns"].append(current_stmt[1])
            current_stmt = []
        else:
            current_stmt.append(tok)

    def _has_directive(node: Dict[str, Any], name: str, value: Optional[str] = None) -> bool:
        for d in node["directives"]:
            if d[0] == name:
                if value is None:
                    return True
                if len(d) >= 2 and d[1] == value:
                    return True
        return False

    def _has_type_map(node: Dict[str, Any], mime: str, ext: str) -> bool:
        for ch in node["children"]:
            if ch["header"] == "types":
                for d in ch["directives"]:
                    if d[0] == mime and ext in d[1:]:
                        return True
        return False

    def _has_charset_type(node: Dict[str, Any], mime: str) -> bool:
        for d in node["directives"]:
            if d[0] == "charset_types" and mime in d[1:]:
                return True
        return False

    def validate_block(node: Dict[str, Any], path: str, in_server: bool) -> None:
        hdr = node["header"]
        is_server = hdr == "server"
        now_in_server = in_server or is_server
        is_static_loc = in_server and hdr in STATIC_WEB_ROUTES
        label = f"{path} > {hdr}" if path else hdr

        if is_server:
            if _has_directive(node, "charset"):
                errors.append(
                    f"{doc_name} [{label}]: sets 'charset' at server scope (mutates /healthz and HLS media Content-Type)"
                )
            has_static_child = any(ch["header"] in STATIC_WEB_ROUTES for ch in node["children"])
            if has_static_child:
                if not _has_directive(node, "absolute_redirect", "off"):
                    errors.append(
                        f"{doc_name} [{label}]: missing 'absolute_redirect off;' with static-web routes"
                    )
                if not _has_directive(node, "port_in_redirect", "off"):
                    errors.append(
                        f"{doc_name} [{label}]: missing 'port_in_redirect off;' with static-web routes"
                    )

        headers = node["add_headers"]
        if now_in_server and (is_server or headers or is_static_loc):
            seen: Dict[str, List[Tuple[str, bool]]] = {}
            for name, val, always in headers:
                kl = name.lower()
                seen.setdefault(kl, []).append((val, always))
                if kl == "cache-control" and always:
                    errors.append(
                        f"{doc_name} [{label}]: add_header Cache-Control uses 'always' (caches 4xx/5xx responses)"
                    )
                if kl == "content-length" and "204" in node["returns"]:
                    errors.append(
                        f"{doc_name} [{label}]: sets add_header Content-Length on 204 response (RFC 9110)"
                    )

            required_headers = (
                STATIC_WEB_REQUIRED_HEADERS if is_static_loc else HLS_REQUIRED_SECURITY_HEADERS
            )
            must_declare_all = is_server or is_static_loc or (node["inherit_mode"] != "merge")
            if must_declare_all:
                for req_name, req_val in required_headers.items():
                    hits = seen.get(req_name, [])
                    if not hits:
                        errors.append(
                            f"{doc_name} [{label}]: missing required security header '{req_name}' (dropped by add_header non-inheritance or omitted)"
                        )
                    elif len(hits) > 1:
                        errors.append(
                            f"{doc_name} [{label}]: duplicate security header '{req_name}' ({len(hits)} declarations)"
                        )
                    else:
                        actual_val, actual_always = hits[0]
                        if actual_val != req_val:
                            errors.append(
                                f"{doc_name} [{label}]: header '{req_name}' value '{actual_val}' != expected '{req_val}'"
                            )
                        if not actual_always:
                            errors.append(
                                f"{doc_name} [{label}]: header '{req_name}' missing 'always' flag"
                            )

            if is_static_loc:
                cc_hits = seen.get("cache-control", [])
                if len(cc_hits) != 1 or cc_hits[0][0] != "no-cache" or cc_hits[0][1]:
                    errors.append(
                        f"{doc_name} [{label}]: static route must declare single add_header Cache-Control \"no-cache\" without 'always'"
                    )
                limit_blocks = [
                    ch["header"] for ch in node["children"] if ch["header"].startswith("limit_except ")
                ]
                if not limit_blocks:
                    errors.append(
                        f"{doc_name} [{label}]: static route missing 'limit_except GET HEAD'"
                    )
                else:
                    methods = set(limit_blocks[0].split()[1:])
                    if methods != {"GET", "HEAD"}:
                        errors.append(
                            f"{doc_name} [{label}]: static route limit_except allows {sorted(methods)} (expected ['GET', 'HEAD'])"
                        )
                if not _has_directive(node, "charset", "utf-8"):
                    errors.append(
                        f"{doc_name} [{label}]: static route missing 'charset utf-8;'"
                    )
                if hdr == "location = /" and _has_directive(node, "alias"):
                    errors.append(
                        f"{doc_name} [{label}]: uses 'alias' on 'location = /' (triggers nginx 500 via index module; use root + rewrite ^ /index.html break;)"
                    )
                if hdr == "location = /app.js":
                    if not _has_type_map(node, "text/javascript", "js"):
                        errors.append(
                            f"{doc_name} [{label}]: missing 'types {{ text/javascript js; }}'"
                        )
                    if not _has_charset_type(node, "text/javascript"):
                        errors.append(
                            f"{doc_name} [{label}]: missing 'charset_types text/javascript;'"
                        )
                if hdr == "location = /style.css":
                    if not _has_type_map(node, "text/css", "css"):
                        errors.append(
                            f"{doc_name} [{label}]: missing 'types {{ text/css css; }}'"
                        )
                    if not _has_charset_type(node, "text/css"):
                        errors.append(
                            f"{doc_name} [{label}]: missing 'charset_types text/css;'"
                        )

        for child in node["children"]:
            validate_block(child, label, now_in_server)

    for top in stack[0]["children"]:
        validate_block(top, "", False)

    return errors


def _as_int_port(val: Any) -> Optional[int]:
    if isinstance(val, int) and not isinstance(val, bool):
        return val
    if isinstance(val, str) and val.isdigit():
        return int(val)
    return None


def _iter_pod_specs(doc: Dict[str, Any]) -> List[Dict[str, Any]]:
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind == "Pod":
        return [spec] if isinstance(spec, dict) else []
    if kind == "CronJob":
        tpl = ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}
        ps = tpl.get("spec")
        return [ps] if isinstance(ps, dict) else []
    tpl = spec.get("template") or {}
    ps = tpl.get("spec")
    return [ps] if isinstance(ps, dict) else []


def _collect_security_uids(pod_spec: Dict[str, Any]) -> Tuple[bool, List[int]]:
    nonroot = False
    uids: List[int] = []

    def inspect_sc(sc: Any) -> None:
        nonlocal nonroot
        if not isinstance(sc, dict):
            return
        if sc.get("runAsNonRoot") is True:
            nonroot = True
        uid = sc.get("runAsUser")
        if isinstance(uid, int) and not isinstance(uid, bool):
            uids.append(uid)

    inspect_sc(pod_spec.get("securityContext"))
    for c in (pod_spec.get("containers") or []) + (pod_spec.get("initContainers") or []):
        if isinstance(c, dict):
            inspect_sc(c.get("securityContext"))
    return nonroot, uids


def check_manifest_contracts(
    raw_yaml: str,
    svc_name: str,
    repo_dir: str = "",
    target_tag: str = "",
) -> Tuple[List[str], List[str], List[str]]:
    """Return (errors, warnings, infos) for rendered Helm manifests."""
    errors: List[str] = []
    warnings: List[str] = []
    infos: List[str] = []

    has_any_nonroot = False
    has_any_uid = False
    has_db_env_or_envfrom = False

    pod_templates: List[Tuple[str, Dict[str, str], Set[int], Dict[str, int]]] = []
    services: List[Tuple[str, Dict[str, str], List[Any]]] = []
    services_by_name: Dict[str, Tuple[Set[int], Set[str]]] = {}
    netpols: List[Tuple[str, Dict[str, str], List[Any]]] = []
    ingresses: List[Tuple[str, Dict[str, Any]]] = []
    declared_cms: Set[str] = set()
    referenced_cms: List[Tuple[str, str]] = []

    for doc in yaml.safe_load_all(raw_yaml):
        if not isinstance(doc, dict):
            continue
        kind = doc.get("kind")
        if not kind:
            continue
        mname = str((doc.get("metadata") or {}).get("name") or svc_name)
        spec = doc.get("spec") or {}

        if kind == "ConfigMap":
            declared_cms.add(mname)
            nginx_tpl = (doc.get("data") or {}).get("nginx.conf.template")
            if isinstance(nginx_tpl, str) and "server {" in nginx_tpl:
                errors.extend(check_hls_nginx_headers(nginx_tpl, f"ConfigMap/{mname}"))

        if kind in WORKLOAD_KINDS:
            doc_name = f"{kind}/{mname}"
            for pod_spec in _iter_pod_specs(doc):
                nonroot, uids = _collect_security_uids(pod_spec)
                if nonroot:
                    has_any_nonroot = True
                if any(u > 0 for u in uids):
                    has_any_uid = True

                if nonroot and not any(u > 0 for u in uids):
                    errors.append(f"{doc_name}: sets runAsNonRoot: true without numeric runAsUser > 0")

                containers = [c for c in (pod_spec.get("containers") or []) if isinstance(c, dict)]
                init_containers = [c for c in (pod_spec.get("initContainers") or []) if isinstance(c, dict)]

                for vol in (pod_spec.get("volumes") or []):
                    if isinstance(vol, dict):
                        cm_obj = vol.get("configMap")
                        if isinstance(cm_obj, dict) and cm_obj.get("name"):
                            referenced_cms.append((doc_name, str(cm_obj["name"])))

                for c in containers + init_containers:
                    for ef in (c.get("envFrom") or []):
                        if isinstance(ef, dict):
                            cm_ref = ef.get("configMapRef")
                            if isinstance(cm_ref, dict) and cm_ref.get("name"):
                                referenced_cms.append((doc_name, str(cm_ref["name"])))
                    for env_entry in (c.get("env") or []):
                        if isinstance(env_entry, dict):
                            cm_key_ref = (env_entry.get("valueFrom") or {}).get("configMapKeyRef")
                            if isinstance(cm_key_ref, dict) and cm_key_ref.get("name"):
                                referenced_cms.append((doc_name, str(cm_key_ref["name"])))

                if any(u > 0 for u in uids):
                    for c in containers + init_containers:
                        for env_entry in (c.get("env") or []):
                            if (
                                isinstance(env_entry, dict)
                                and env_entry.get("name") == "HOME"
                                and str(env_entry.get("value", "")).rstrip("/") == "/root"
                            ):
                                errors.append(f"{doc_name}: sets HOME=/root under non-root runAsUser {uids}")

                        sc = c.get("securityContext") or {}
                        caps = sc.get("capabilities") or {}
                        dropped = [str(x) for x in (caps.get("drop") or [])]
                        added = [str(x) for x in (caps.get("add") or [])]
                        if "ALL" in dropped and "NET_BIND_SERVICE" not in added:
                            for p in (c.get("ports") or []):
                                if isinstance(p, dict):
                                    cp = _as_int_port(p.get("containerPort"))
                                    if cp is not None and cp < 1024:
                                        errors.append(
                                            f"{doc_name}: sets runAsUser > 0 with capabilities.drop: [ALL] (no NET_BIND_SERVICE) and containerPort {cp} < 1024"
                                        )

                if any(u > 0 for u in uids):
                    for c in containers:
                        image = str(c.get("image") or "")
                        if image.startswith("ghcr.io/open-webui/open-webui:"):
                            env_names = {
                                e.get("name") for e in (c.get("env") or []) if isinstance(e, dict)
                            }
                            if "WEBUI_SECRET_KEY" not in env_names and "WEBUI_SECRET_KEY_FILE" not in env_names:
                                errors.append(
                                    f"{doc_name}: open-webui with runAsUser > 0 requires WEBUI_SECRET_KEY or WEBUI_SECRET_KEY_FILE"
                                )

                for c in containers:
                    if c.get("envFrom"):
                        has_db_env_or_envfrom = True
                    for env_entry in (c.get("env") or []):
                        if isinstance(env_entry, dict) and env_entry.get("name") == "DATABASE_URL":
                            has_db_env_or_envfrom = True

        if kind in ("Deployment", "StatefulSet"):
            tpl = spec.get("template") or {}
            labels = {str(k): str(v) for k, v in ((tpl.get("metadata") or {}).get("labels") or {}).items()}
            cports_num: Set[int] = set()
            cports_named: Dict[str, int] = {}
            for c in ((tpl.get("spec") or {}).get("containers") or []):
                if isinstance(c, dict):
                    for p in (c.get("ports") or []):
                        if isinstance(p, dict):
                            cp = _as_int_port(p.get("containerPort"))
                            if cp is not None:
                                cports_num.add(cp)
                                if p.get("name"):
                                    cports_named[str(p["name"])] = cp
            pod_templates.append((f"{kind}/{mname}", labels, cports_num, cports_named))
        elif kind == "Service":
            sel = {str(k): str(v) for k, v in (spec.get("selector") or {}).items()}
            tports: List[Any] = []
            svc_port_nums: Set[int] = set()
            svc_port_names: Set[str] = set()
            for p in (spec.get("ports") or []):
                if isinstance(p, dict):
                    sp_num = _as_int_port(p.get("port"))
                    if sp_num is not None:
                        svc_port_nums.add(sp_num)
                    if p.get("name"):
                        svc_port_names.add(str(p["name"]))
                    tp = p.get("targetPort")
                    tp_int = _as_int_port(tp)
                    if tp_int is not None:
                        tports.append(tp_int)
                    elif isinstance(tp, str) and tp.strip():
                        tports.append(tp.strip())
            services.append((mname, sel, tports))
            services_by_name[mname] = (svc_port_nums, svc_port_names)
        elif kind == "NetworkPolicy":
            ml = {str(k): str(v) for k, v in ((spec.get("podSelector") or {}).get("matchLabels") or {}).items()}
            iports: List[Any] = []
            for rule in (spec.get("ingress") or []):
                if isinstance(rule, dict):
                    for p in (rule.get("ports") or []):
                        if isinstance(p, dict):
                            pv = p.get("port")
                            pv_int = _as_int_port(pv)
                            if pv_int is not None:
                                iports.append(pv_int)
                            elif isinstance(pv, str) and pv.strip():
                                iports.append(pv.strip())
            netpols.append((mname, ml, iports))
        elif kind == "Ingress":
            ingresses.append((mname, spec))

    if declared_cms:
        for doc_name, cm_name in referenced_cms:
            if cm_name not in declared_cms:
                errors.append(
                    f"{doc_name}: references ConfigMap '{cm_name}' which is missing from chart ConfigMaps {sorted(declared_cms)}"
                )

    for sname, sel, tports in services:
        if not sel or not tports:
            continue
        matched = [p for p in pod_templates if all(p[1].get(k) == v for k, v in sel.items())]
        for pod_name, _, cports_num, cports_named in matched:
            for tp in tports:
                if isinstance(tp, int):
                    if tp not in cports_num:
                        errors.append(
                            f"Service/{sname}: targetPort {tp} is missing from matched {pod_name} containerPorts {sorted(cports_num)}"
                        )
                elif tp not in cports_named:
                    errors.append(
                        f"Service/{sname}: named targetPort '{tp}' is missing from matched {pod_name} named containerPorts {sorted(cports_named)}"
                    )

    for npname, ml, iports in netpols:
        if not ml or not iports:
            continue
        matched = [p for p in pod_templates if all(p[1].get(k) == v for k, v in ml.items())]
        for pod_name, _, cports_num, cports_named in matched:
            for ip in iports:
                if isinstance(ip, int):
                    if ip not in cports_num:
                        errors.append(
                            f"NetworkPolicy/{npname}: ingress port {ip} is missing from matched {pod_name} containerPorts {sorted(cports_num)}"
                        )
                elif ip not in cports_named:
                    errors.append(
                        f"NetworkPolicy/{npname}: named ingress port '{ip}' is missing from matched {pod_name} named containerPorts {sorted(cports_named)}"
                    )

    for iname, ispec in ingresses:
        backends: List[Dict[str, Any]] = []
        default_be = (ispec.get("defaultBackend") or {}).get("service")
        if isinstance(default_be, dict):
            backends.append(default_be)
        for rule in (ispec.get("rules") or []):
            if not isinstance(rule, dict):
                continue
            for path in ((rule.get("http") or {}).get("paths") or []):
                if isinstance(path, dict):
                    bsvc = (path.get("backend") or {}).get("service")
                    if isinstance(bsvc, dict):
                        backends.append(bsvc)
        for bsvc in backends:
            bname = str(bsvc.get("name") or "")
            if not bname:
                continue
            if bname not in services_by_name:
                errors.append(
                    f"Ingress/{iname}: backend service '{bname}' not found in chart Services {sorted(services_by_name)}"
                )
                continue
            svc_nums, svc_names = services_by_name[bname]
            bport = bsvc.get("port") or {}
            bport_num = _as_int_port(bport.get("number"))
            bport_name = bport.get("name")
            if bport_num is not None and bport_num not in svc_nums:
                errors.append(
                    f"Ingress/{iname}: backend service '{bname}' port {bport_num} not found in Service ports {sorted(svc_nums)}"
                )
            elif bport_name and str(bport_name) not in svc_names:
                errors.append(
                    f"Ingress/{iname}: backend service '{bname}' named port '{bport_name}' not found in Service port names {sorted(svc_names)}"
                )

    if repo_dir and os.path.isdir(repo_dir):
        dockerfile = os.path.join(repo_dir, "Dockerfile")
        if os.path.isfile(dockerfile):
            with open(dockerfile, "r", encoding="utf-8", errors="replace") as fh:
                users = re.findall(r"(?mi)^\s*USER\s+(\S+)", fh.read())
            if users and users[-1].lower() not in ("root", "0"):
                if not (has_any_nonroot and has_any_uid):
                    errors.append(
                        f"{svc_name}: Dockerfile USER is '{users[-1]}' (non-root) but rendered manifest lacks runAsNonRoot: true + numeric runAsUser > 0"
                    )
        db_file = os.path.join(repo_dir, "utils", "db", "db-service.ts")
        if os.path.isfile(db_file):
            with open(db_file, "r", encoding="utf-8", errors="replace") as fh:
                if "DATABASE_URL" in fh.read() and not has_db_env_or_envfrom:
                    if target_tag == "1.0.16":
                        infos.append(f"{svc_name}: pinned to 1.0.16 (1.0.17+ requires DATABASE_URL or envFrom)")
                    else:
                        errors.append(
                            f"{svc_name}:{target_tag or 'latest'} requires DATABASE_URL in utils/db/db-service.ts, but rendered manifest defines no DATABASE_URL or envFrom"
                        )

    return errors, warnings, infos


def extract_k8s_refs(raw_yaml: str) -> List[Tuple[str, str]]:
    """Return unique external (secret|configmap, name) pairs referenced by workloads."""
    refs: List[Tuple[str, str]] = []
    seen: Set[Tuple[str, str]] = set()
    declared: Set[Tuple[str, str]] = set()

    def add_ref(ref_kind: str, name: Any) -> None:
        if not name:
            return
        pair = (ref_kind, str(name))
        if pair not in seen:
            seen.add(pair)
            refs.append(pair)

    def walk(node: Any) -> None:
        if isinstance(node, dict):
            for key, ref_kind in (
                ("[REDACTED-kv_secret]Ref", "secret"),
                ("configMapKeyRef", "configmap"),
                ("secretRef", "secret"),
                ("configMapRef", "configmap"),
            ):
                ref_obj = node.get(key)
                if isinstance(ref_obj, dict):
                    add_ref(ref_kind, ref_obj.get("name"))
            cm_vol = node.get("configMap")
            if isinstance(cm_vol, dict):
                add_ref("configmap", cm_vol.get("name"))
            sec_vol = node.get("secret")
            if isinstance(sec_vol, dict):
                add_ref("secret", sec_vol.get("secretName"))
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    for doc in yaml.safe_load_all(raw_yaml):
        if not isinstance(doc, dict):
            continue
        kind = doc.get("kind")
        mname = (doc.get("metadata") or {}).get("name")
        if kind == "ConfigMap" and mname:
            declared.add(("configmap", str(mname)))
        elif kind == "Secret" and mname:
            declared.add(("secret", str(mname)))
        walk(doc)
    return [pair for pair in refs if pair not in declared]


def record_tracked_resources(raw_yaml: str, svc_name: str, default_ns: str, track_file: str) -> None:
    """Append tracked resource rows and cross-chart producer/consumer edges."""
    with open(track_file, "a", encoding="utf-8") as fh:
        for doc in yaml.safe_load_all(raw_yaml):
            if not isinstance(doc, dict):
                continue
            kind = doc.get("kind")
            meta = doc.get("metadata") or {}
            name = meta.get("name")
            ns = meta.get("namespace") or default_ns
            spec = doc.get("spec") or {}

            if kind in TRACKED_RESOURCE_KINDS and name:
                fh.write(f"{svc_name}\t{kind}\t{ns}\t{name}\n")

            if kind == "Certificate" and spec.get("secretName"):
                fh.write(f"EDGE\tPRODUCER\t{svc_name}\tTLS_SECRET\t{ns}\t{spec['secretName']}\n")
            elif kind == "[REDACTED-connstring]://" and name:
                for user in (spec.get("users") or {}):
                    cred = f"{str(user).replace('_', '-')}.{name}.credentials.[REDACTED-connstring]://.acid.zalan.do"
                    fh.write(f"EDGE\tPRODUCER\t{svc_name}\tPG_CRED\t{ns}\t{cred}\n")
            elif kind == "Ingress":
                for tls in (spec.get("tls") or []):
                    if isinstance(tls, dict) and tls.get("secretName"):
                        fh.write(f"EDGE\tCONSUMER\t{svc_name}\tTLS_SECRET\t{ns}\t{tls['secretName']}\n")

            for ref_kind, ref_name in extract_k8s_refs(yaml.safe_dump(doc)):
                if ref_kind == "secret" and ref_name.endswith(".credentials.[REDACTED-connstring]://.acid.zalan.do"):
                    fh.write(f"EDGE\tCONSUMER\t{svc_name}\tPG_CRED\t{ns}\t{ref_name}\n")


def check_cross_chart_collisions(track_file: str) -> List[str]:
    """Return collision error strings if two charts declare the same resource in a namespace."""
    if not os.path.isfile(track_file):
        return []
    seen: Dict[Tuple[str, str, str], str] = {}
    errors: List[str] = []
    with open(track_file, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line or line.startswith("EDGE\t"):
                continue
            svc, kind, ns, name = line.split("\t", 3)
            key = (kind, ns, name)
            if key in seen and seen[key] != svc:
                errors.append(
                    f"Cross-chart resource collision in namespace '{ns}': {kind}/{name} declared by both '{seen[key]}' and '{svc}'"
                )
            else:
                seen[key] = svc
    return errors


def check_cross_chart_edges(track_file: str) -> List[str]:
    """Verify cross-chart producer/consumer edges (TLS secrets, Zalando PG credentials)."""
    if not os.path.isfile(track_file):
        return []
    producers: Dict[str, Set[Tuple[str, str]]] = {}
    consumers: List[Tuple[str, str, str, str]] = []
    with open(track_file, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line.startswith("EDGE\t"):
                continue
            _, role, svc, edge_type, ns, val = line.split("\t", 5)
            if role == "PRODUCER":
                producers.setdefault(edge_type, set()).add((ns, val))
            elif role == "CONSUMER":
                consumers.append((svc, edge_type, ns, val))
    errors: List[str] = []
    for svc, edge_type, ns, val in consumers:
        if edge_type not in producers:
            continue
        if (ns, val) not in producers[edge_type]:
            errors.append(
                f"{svc}: dangling {edge_type} '{val}' in namespace '{ns}' (no matching producer in plan)"
            )
    return errors


def find_fast_fail_pod(raw_json: str, start_ts: int) -> Optional[str]:
    """Return '<pod> (<reason>)' for any new pod hitting a terminal waiting reason."""
    if not raw_json.strip():
        return None
    cutoff = start_ts - 5
    data = json.loads(raw_json)
    for pod in data.get("items", []):
        cts = (pod.get("metadata") or {}).get("creationTimestamp", "")
        if not cts:
            continue
        ts = int(datetime.datetime.fromisoformat(cts.replace("Z", "+00:00")).timestamp())
        if ts < cutoff:
            continue
        status = pod.get("status") or {}
        for cs in status.get("containerStatuses", []) + status.get("initContainerStatuses", []):
            reason = ((cs.get("state") or {}).get("waiting") or {}).get("reason", "")
            if reason in FAST_FAIL_REASONS:
                return f"{pod['metadata']['name']} ({reason})"
    return None


def find_stale_sts_pods(raw_json: str, cutoff_ts: int) -> List[str]:
    """Return names of pre-existing StatefulSet pods stuck in CrashLoopBackOff/Error."""
    if not raw_json.strip():
        return []
    stale: List[str] = []
    data = json.loads(raw_json)
    for pod in data.get("items", []):
        meta = pod.get("metadata") or {}
        owners = [o.get("kind", "") for o in meta.get("ownerReferences", [])]
        if "StatefulSet" not in owners:
            continue
        cts = meta.get("creationTimestamp", "")
        if not cts:
            continue
        ts = int(datetime.datetime.fromisoformat(cts.replace("Z", "+00:00")).timestamp())
        if ts >= cutoff_ts:
            continue
        for cs in (pod.get("status") or {}).get("containerStatuses", []):
            reason = ((cs.get("state") or {}).get("waiting") or {}).get("reason", "")
            if reason in STALE_STS_REASONS:
                stale.append(meta["name"])
                break
    return stale


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="antec Kubernetes manifest & rollout gate helpers")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_contracts = sub.add_parser("check-contracts")
    p_contracts.add_argument("--svc", required=True)
    p_contracts.add_argument("--repo-dir", default="")
    p_contracts.add_argument("--target-tag", default="")

    sub.add_parser("extract-refs")

    p_track = sub.add_parser("track-resources")
    p_track.add_argument("--svc", required=True)
    p_track.add_argument("--default-ns", required=True)
    p_track.add_argument("--track-file", required=True)

    p_collide = sub.add_parser("check-collisions")
    p_collide.add_argument("--track-file", required=True)

    p_edges = sub.add_parser("check-edges")
    p_edges.add_argument("--track-file", required=True)

    p_fast = sub.add_parser("fast-fail-pods")
    p_fast.add_argument("--start-ts", type=int, required=True)

    p_stale = sub.add_parser("stale-sts-pods")
    p_stale.add_argument("--cutoff-ts", type=int, required=True)

    args = parser.parse_args(argv)

    if args.cmd == "check-contracts":
        errors, warnings, infos = check_manifest_contracts(
            sys.stdin.read(), args.svc, args.repo_dir, args.target_tag
        )
        for info in infos:
            print(f"[INFO]  {info}", file=sys.stderr)
        for warn in warnings:
            print(f"[WARN]  {warn}", file=sys.stderr)
        if errors:
            for err in errors:
                print(f"[ERROR] Manifest contract failed: {err}", file=sys.stderr)
            return 1
        return 0

    if args.cmd == "extract-refs":
        for kind, name in extract_k8s_refs(sys.stdin.read()):
            print(f"{kind}\t{name}")
        return 0

    if args.cmd == "track-resources":
        record_tracked_resources(sys.stdin.read(), args.svc, args.default_ns, args.track_file)
        return 0

    if args.cmd == "check-collisions":
        errors = check_cross_chart_collisions(args.track_file)
        if errors:
            for err in errors:
                print(f"[ERROR] {err}", file=sys.stderr)
            return 1
        return 0

    if args.cmd == "check-edges":
        errors = check_cross_chart_edges(args.track_file)
        if errors:
            for err in errors:
                print(f"[ERROR] {err}", file=sys.stderr)
            return 1
        return 0

    if args.cmd == "fast-fail-pods":
        hit = find_fast_fail_pod(sys.stdin.read(), args.start_ts)
        if hit:
            print(hit)
        return 0

    if args.cmd == "stale-sts-pods":
        for name in find_stale_sts_pods(sys.stdin.read(), args.cutoff_ts):
            print(name)
        return 0

    return 1


if __name__ == "__main__":
    sys.exit(main())
