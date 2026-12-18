"""MacPulse M0 policy and Fleet regression tests. No live service or user data."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, redirect_stderr
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scanner"))
import agent_tools
import safe_executor
import scan_safety as policy
from scan_tree import file_identity

spec = importlib.util.spec_from_file_location("macpulse_fleet", ROOT / "scripts/macpulse-fleet.py")
fleet = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fleet)


def context():
    return dict(launchd_paths={}, symlink_targets={}, running_apps=set(), running_cmds=[])


class Safety(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.tmp = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.stack.enter_context(patch.object(policy, "HARD_PROTECTED_PREFIXES", ()))
        self.stack.enter_context(patch.object(policy, "LINK_DIRS", ()))
        self.stack.enter_context(patch.object(policy, "PLIST_DIRS", ()))
        self.stack.enter_context(patch.object(safe_executor, "collect_safety_context", side_effect=context))
        self.stack.enter_context(patch.object(safe_executor, "FORBIDDEN_OFFLOAD_PREFIXES", ()))
        self.stack.enter_context(patch.object(safe_executor, "_move_to_macos_trash",
                                             side_effect=AssertionError("real Trash forbidden")))

    def test_package_internals_never_actionable(self):
        for ext in ("app", "photoslibrary", "musiclibrary", "tvlibrary", "fcpbundle", "logicx",
                    "xcodeproj", "xcworkspace", "sparsebundle", "framework", "appex", "prefPane",
                    "qlgenerator"):
            with self.subTest(ext=ext):
                folder = self.tmp / f"Library.{ext.upper()}" / "Contents"
                folder.mkdir(parents=True)
                with patch.object(policy, "INSTALLER_OWNERS", {self.tmp: ("Example",)}), \
                     patch.object(policy, "MEDIA_DIRS", {folder}), \
                     patch.object(safe_executor, "_destination", side_effect=AssertionError("offload forbidden")):
                    update = folder / "update.dmg"
                    video = folder / "video.mov"
                    for p in (update, video):
                        p.write_bytes(b"keep")
                        self.assertIn("封装包", policy.evaluate_safety(p, context())["hard_reason"])
                        self.assertEqual(policy.file_action(str(p)), "keep")
                    result = safe_executor.preflight_trash(str(update), file_identity(update.lstat()))
                    self.assertIn("封装包", result["error"])
                    result = safe_executor.cmd_offload(str(video), "/Volumes/Dest", "trash", False,
                                                       file_identity(video.lstat()))
                    self.assertIn("封装包", result["error"])

    def test_alias_and_user_applications(self):
        alias = self.tmp / "link"
        alias.symlink_to(self.tmp / "Name.App/Contents")
        for path in [alias / "Cache", policy.HOME / "Applications", "~/Applications/cache",
                     "/System/Volumes/Data" + str(policy.HOME / "applications/file")]:
            self.assertIn("封装包", policy.evaluate_safety(path, context())["hard_reason"])
        self.assertFalse(policy.evaluate_safety(self.tmp / "Name.app.backup/file", context())["hard_protected"])

    def test_optional_studio_policy(self):
        path = self.tmp / ".config/macpulse/safety_policy.json"
        path.parent.mkdir(parents=True)
        defaults, invalid = policy._load_studio_policy(path)
        self.assertFalse(invalid)
        path.write_text(json.dumps({"service_trees": ["/Volumes/New/Projects", "~/Storage"]}))
        code = ("import scan_safety as s; "
                "print(s.evaluate_safety('/volumes/new/Projects/file',"
                "dict(launchd_paths={},symlink_targets={},running_apps=set(),running_cmds=[]))['hard_protected'])")
        got = subprocess.check_output([sys.executable, "-B", "-c", code], text=True,
                                      env={**os.environ, "HOME": str(self.tmp)}, cwd=ROOT / "scanner")
        self.assertEqual(got.strip(), "True")
        path.write_text('{"service_trees":[null]}')
        self.assertEqual(policy._load_studio_policy(path), (defaults, True))

    def test_process_comm_preserves_spaces_and_excludes_arguments(self):
        target = self.tmp / "file"
        exe = "/Applications/My Application.app/Contents/MacOS/My Application"
        outputs = [subprocess.CompletedProcess([], 0, f" 1234 {cmd}\n", "")
                   for cmd in (exe, f"{exe} {target} --private-arg")]
        with patch.object(subprocess, "run", side_effect=outputs):
            result = policy.evaluate_safety(target, policy.collect_safety_context())
        self.assertEqual(result["active_procs"], ["My Application"])

    def test_lock_timeout_and_firmlink_normalization(self):
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 2)):
            result = agent_tools.tool_check_active_locks(str(self.tmp))
        self.assertFalse(result["ok"])
        self.assertTrue(result["is_actively_held"])
        ctx = {"launchd_paths": {"/users/é": ["fixture"]}}
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "")):
            result = agent_tools.tool_check_active_locks("/System/Volumes/Data/Users/E\u0301/file", ctx)
        self.assertTrue(result["ok"])
        self.assertEqual(result["launchd_refs"], ["fixture"])


class Fleet(unittest.TestCase):
    def test_loopback_keepalive_and_etag(self):
        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                etag = f'"{self.path}"'
                hit = self.headers.get("If-None-Match") == etag
                body = b"" if hit else json.dumps({"path": self.path}).encode()
                self.send_response(304 if hit else 200)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("ETag", etag)
                self.end_headers()
                self.wfile.write(body)

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            worker = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
            worker.start()
            client = fleet.FleetClient(port=server.server_port, use_circuit=False, timeout=3)
            try:
                paths = [f"/api/v1/{i % 4}" for i in range(400)]
                with ThreadPoolExecutor(16) as pool:
                    rows = list(pool.map(lambda path: client.get_json("127.0.0.1", path), paths))
                self.assertEqual([data["path"] for data, _ in rows], paths)
                self.assertEqual(sum(hit for _, hit in rows), 396)
            finally:
                client.close()
                server.shutdown()
                worker.join(timeout=3)
            self.assertFalse(worker.is_alive())

    def test_concurrent_etag_and_shared_connection(self):
        barrier = threading.Barrier(2, timeout=3)

        class Connection:
            def __init__(self, host, port, timeout):
                self.host = host
                self.version = 0
                self.busy = False

            def request(self, method, path, headers):
                if self.busy:
                    raise AssertionError("overlapping HTTP/1.1 request")
                self.busy = True
                if not self.version:
                    barrier.wait()
                hit = headers.get("If-None-Match") == str(self.version)
                self.status = 304 if hit else 200
                if not hit:
                    self.version += 1
                time.sleep(0.001)

            def getresponse(self):
                return self

            def read(self):
                return b"" if self.status == 304 else json.dumps(
                    {"host": self.host, "version": self.version}).encode()

            def getheader(self, name):
                self.busy = False
                return str(self.version)

            def close(self):
                if self.busy:
                    raise AssertionError("closed in-flight connection")

        client = fleet.FleetClient(use_circuit=False)
        with patch.object(fleet.http.client, "HTTPConnection", Connection), ThreadPoolExecutor(8) as pool:
            hosts = ["one", "two"] * 40
            results = list(pool.map(lambda h: client.get_json(h, "/all"), hosts))
            self.assertEqual(sum(hit for _, hit in results), len(hosts) - 2)
            for host, (data, _) in zip(hosts, results):
                self.assertEqual(data, {"host": host, "version": 1})
            client.get_raw("one", "/all", use_etag=False)
            data, hit = client.get_json("one", "/all")
            self.assertFalse(hit)
            self.assertEqual(data["version"], 3)
            client.close()
        self.assertFalse(client._conns)

    def test_probe_peer_health_before_bearer_and_401_no_circuit(self):
        non_mp_seen = []

        class NonMacPulse(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                non_mp_seen.append((self.path, self.headers.get("Authorization")))
                body = json.dumps({"service": "other-app"}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        auth_seen = []

        class UnauthorizedMacPulse(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                auth_seen.append((self.path, self.headers.get("Authorization")))
                if self.path == "/health":
                    body = json.dumps({"ok": True, "service": "macpulse", "host": "peer-auth"}).encode()
                    self.send_response(200)
                else:
                    body = json.dumps({"ok": False, "error": "unauthorized"}).encode()
                    self.send_response(401)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        with ThreadingHTTPServer(("127.0.0.1", 0), NonMacPulse) as srv1, \
                ThreadingHTTPServer(("127.0.0.1", 0), UnauthorizedMacPulse) as srv2:
            t1 = threading.Thread(target=srv1.serve_forever, args=(0.05,), daemon=True)
            t2 = threading.Thread(target=srv2.serve_forever, args=(0.05,), daemon=True)
            t1.start()
            t2.start()
            try:
                c1 = fleet.FleetClient(port=srv1.server_port, token="secret-tok", use_circuit=True, timeout=2.0)
                try:
                    r1 = fleet._probe_peer(c1, {"ip": "127.0.0.1", "host_name": "other", "online": True})
                    self.assertEqual(r1["skipped"], "no_macpulse")
                    self.assertEqual(non_mp_seen, [("/health", None)])
                    # Circuit breaker is keyed by ip:port, not bare ip.
                    self.assertTrue(c1.is_circuit_open("127.0.0.1"))
                    self.assertIn(f"127.0.0.1:{srv1.server_port}", c1._circuit)
                    c1.port = srv2.server_port
                    self.assertFalse(c1.is_circuit_open("127.0.0.1"))
                finally:
                    c1.close()

                c2 = fleet.FleetClient(port=srv2.server_port, token="wrong-tok", use_circuit=True, timeout=2.0)
                try:
                    r2 = fleet._probe_peer(c2, {"ip": "127.0.0.1", "host_name": "peer-auth", "online": True})
                    self.assertEqual(r2["skipped"], "unauthorized")
                    self.assertTrue(r2["macpulse"])
                    self.assertEqual(auth_seen, [("/health", None), ("/api/v1/all", "Bearer wrong-tok")])
                    # 401 must NOT trip circuit breaker.
                    self.assertFalse(c2.is_circuit_open("127.0.0.1"))
                    # Non-200 raises explicit error in get_json() and exits non-zero on --metrics.
                    with self.assertRaisesRegex(RuntimeError, "HTTP 401"):
                        c2.get_json("127.0.0.1", "/api/v1/all")
                    err_buf = io.StringIO()
                    with redirect_stderr(err_buf):
                        rc = fleet.main(["--host", "127.0.0.1", "--port", str(srv2.server_port), "--metrics", "--timeout", "1.0"])
                    self.assertNotEqual(rc, 0)
                    self.assertIn("HTTP 401", err_buf.getvalue())
                finally:
                    c2.close()
            finally:
                srv1.shutdown()
                srv2.shutdown()
                t1.join(timeout=3)
                t2.join(timeout=3)

        # format_human displays all 4 AI quota pools and handles unauthorized fleet rows cleanly.
        rendered = fleet.format_human({
            "local": {
                "host": "mac-studio", "tailscale_ip": "100.64.0.1", "telemetry": {},
                "ai_quota": {
                    "claude": {"primary_remaining_pct": 80, "plan_label": "Max"},
                    "codex": {"primary_remaining_pct": 70, "plan_label": "Pro"},
                    "agy_gemini": {"primary_remaining_pct": 90, "plan_label": "AGY"},
                    "agy_claude_gpt": {"primary_remaining_pct": 60, "plan_label": "3P"},
                },
            },
            "tailscale_summary": {"online_peers": 1, "total_peers": 1, "direct_peers": 1},
            "fleet": [{"host_name": "peer-auth", "ip": "100.64.0.2", "online": True, "macpulse": True, "skipped": "unauthorized"}],
        })
        for needle in ("Claude", "Codex", "AGY Gemini", "AGY Claude/GPT", "unauthorized"):
            self.assertIn(needle, rendered)

    def test_fresh_connection_does_not_retry_and_benchmark_respects_no_circuit(self):
        attempts = 0

        class FailConn:
            def __init__(self, *args, **kwargs):
                pass

            def request(self, *args, **kwargs):
                nonlocal attempts
                attempts += 1
                raise ConnectionRefusedError("refused")

            def close(self):
                pass

        client = fleet.FleetClient(use_circuit=False, timeout=0.5)
        with patch.object(fleet.http.client, "HTTPConnection", FailConn):
            with self.assertRaises(ConnectionRefusedError):
                client.get_raw("127.0.0.1", "/api/v1/all")
        self.assertEqual(attempts, 1)

        with tempfile.TemporaryDirectory() as td:
            cpath = os.path.join(td, "fleet_circuit.json")
            bench_client = fleet.FleetClient(circuit_path=cpath, use_circuit=False)
            with patch.object(bench_client, "get_json", return_value=({"peers": []}, False)), \
                    patch.object(bench_client, "get_raw", return_value=(200, "", b"{}", False)):
                fleet.run_benchmark(bench_client, "127.0.0.1", 1)
            self.assertFalse(os.path.exists(cpath))


if __name__ == "__main__":
    unittest.main()
