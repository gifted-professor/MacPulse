"""Unit tests for scanner/llm_adapters.py (MF-05, MF-12, Astra §2.8)."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import http.server
import json
import os
from pathlib import Path
import socket
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

SCANNER = Path(__file__).resolve().parents[1] / "scanner"
sys.path.insert(0, str(SCANNER))
import llm_adapters as la


class _MockGatewayServer:
    def __init__(self, handler_fn):
        self._fn = handler_fn
        self._httpd = None
        self._thread = None
        self.port = 0
        self.requests: list[dict] = []

    def __enter__(self):
        fn = self._fn
        reqs = self.requests

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length else b""
                try:
                    parsed = json.loads(body.decode("utf-8"))
                except ValueError:
                    parsed = {}
                reqs.append({"path": self.path, "body": parsed})
                fn(self, parsed)

            def log_message(self, *_args):
                pass

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, *_exc):
        if self._httpd:
            self._httpd.shutdown()
            self._httpd.server_close()


def _write_stub(folder: Path, name: str, script_body: str) -> Path:
    stub = folder / name
    stub.write_text(f"#!{sys.executable}\nimport sys; sys.dont_write_bytecode = True\n" + script_body, encoding="utf-8")
    stub.chmod(0o700)
    return stub


class RegistryAndBudgetTests(unittest.TestCase):
    def test_registry_honest_isolation_metadata_and_opt_in(self):
        desc = la.DEFAULT_REGISTRY.describe_all()
        self.assertEqual(set(desc.keys()), {"gateway", "agy", "claude", "codex", "offline"})
        # Default enabled excludes opt-in claude & codex
        default_list = la.DEFAULT_REGISTRY.list_adapters(include_opt_in=False)
        self.assertIn("gateway", default_list)
        self.assertIn("agy", default_list)
        self.assertIn("offline", default_list)
        self.assertNotIn("claude", default_list)
        self.assertNotIn("codex", default_list)
        # External CLIs NEVER overclaim unproven zero-pollution; Codex documents MF-12 trust-state caveat!
        for aid in ("gateway", "agy", "claude", "codex"):
            self.assertIs(desc[aid]["claims_zero_pollution"], False, aid)
        self.assertIn("trust-state", desc["codex"]["persistence_caveat"])
        self.assertIn("--ephemeral", desc["codex"]["persistence_caveat"])
        self.assertIs(desc["offline"]["network_access"], False)
        self.assertIs(desc["offline"]["zero_cost"], True)

    def test_offline_adapter_zero_network_zero_cost(self):
        budget = la.RequestBudget(timeout_sec=10.0, max_calls=2)
        res = la.OfflineAdapter().invoke("hello", budget=budget)
        self.assertTrue(res.ok)
        self.assertEqual(res.adapter, "offline")
        self.assertEqual(res.model_used, "local-rules-offline")
        self.assertTrue(res.model_confirmed)
        self.assertEqual(res.parsed_json["mode"], "offline")
        self.assertEqual(budget.calls_made, 1)

    def test_budget_refuses_cross_provider_retry_when_quota_uncertain(self):
        # Even with allow_cross_provider_retry=True, quota_uncertain MUST block cross-provider retry!
        budget = la.RequestBudget(timeout_sec=30.0, max_calls=3, allow_cross_provider_retry=True)
        budget.record_attempt(
            adapter="gateway", provider="local_gateway", model="gemini-4-hydrogen",
            ok=False, error_kind="timeout", reason="gateway_timeout",
            quota_uncertain=True, elapsed_ms=1000, input_bytes=100, output_bytes=0,
        )
        allowed, err_kind, reason = budget.can_call("antigravity")
        self.assertFalse(allowed)
        self.assertEqual(err_kind, "unavailable")
        self.assertIn("quota_uncertain", reason)

        # When quota_uncertain is False (e.g., pre-submission connection refused), cross-provider retry
        # is governed by allow_cross_provider_retry
        b_no = la.RequestBudget(timeout_sec=30.0, max_calls=3, allow_cross_provider_retry=False)
        b_no.record_attempt(
            adapter="gateway", provider="local_gateway", model="gemini-4-hydrogen",
            ok=False, error_kind="unavailable", reason="gateway_unavailable",
            quota_uncertain=False, elapsed_ms=5, input_bytes=100, output_bytes=0,
        )
        self.assertFalse(b_no.can_call("antigravity")[0])

        b_yes = la.RequestBudget(timeout_sec=30.0, max_calls=3, allow_cross_provider_retry=True)
        b_yes.record_attempt(
            adapter="gateway", provider="local_gateway", model="gemini-4-hydrogen",
            ok=False, error_kind="unavailable", reason="gateway_unavailable",
            quota_uncertain=False, elapsed_ms=5, input_bytes=100, output_bytes=0,
        )
        self.assertTrue(b_yes.can_call("antigravity")[0])


class GatewayAdapterTests(unittest.TestCase):
    def _send(self, handler, code, body: bytes):
        handler.send_response(code)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(body)))
        handler.end_headers()
        handler.wfile.write(body)

    def test_gateway_bare_model_id_and_error_classifications(self):
        # 1. Success with bare model ID (strips agy/ prefix!)
        def ok_fn(h, body):
            self._send(h, 200, json.dumps({
                "model": "gemini-4-hydrogen",
                "choices": [{"message": {"content": '{"claims": []}'}}],
            }).encode())

        with _MockGatewayServer(ok_fn) as srv:
            adp = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}")
            res = adp.invoke("test", model="agy/gemini-4-hydrogen", budget=la.RequestBudget(timeout_sec=10, max_calls=1))
            self.assertTrue(res.ok)
            self.assertEqual(srv.requests[0]["body"]["model"], "gemini-4-hydrogen")
            self.assertTrue(res.model_confirmed)
            self.assertEqual(res.parsed_json, {"claims": []})

        # 2. Empty response -> empty_response (NEVER ok!)
        def empty_fn(h, _):
            self._send(h, 200, json.dumps({"model": "gemini-4-hydrogen", "choices": [{"message": {"content": "  "}}]}).encode())

        with _MockGatewayServer(empty_fn) as srv:
            res = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}").invoke("test", model="gemini-4-hydrogen")
            self.assertFalse(res.ok)
            self.assertEqual(res.error_kind, "empty_response")

        # 3. Invalid JSON when want_json=True -> invalid_json
        def bad_json_fn(h, _):
            self._send(h, 200, json.dumps({"model": "gemini-4-hydrogen", "choices": [{"message": {"content": "not json!"}}]}).encode())

        with _MockGatewayServer(bad_json_fn) as srv:
            res = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}").invoke("test", model="gemini-4-hydrogen", want_json=True)
            self.assertFalse(res.ok)
            self.assertEqual(res.error_kind, "invalid_json")

        # 4. Model mismatch -> model_mismatch
        def wrong_model_fn(h, _):
            self._send(h, 200, json.dumps({"model": "gemini-4-carbon", "choices": [{"message": {"content": '{"a":1}'}}]}).encode())

        with _MockGatewayServer(wrong_model_fn) as srv:
            res = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}").invoke("test", model="gemini-4-hydrogen")
            self.assertFalse(res.ok)
            self.assertEqual(res.error_kind, "model_mismatch")

        # 5. Quota exceeded -> quota_exceeded
        def quota_fn(h, _):
            self._send(h, 429, json.dumps({"error": {"message": "RESOURCE_EXHAUSTED"}}).encode())

        with _MockGatewayServer(quota_fn) as srv:
            res = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}").invoke("test", model="gemini-4-hydrogen")
            self.assertFalse(res.ok)
            self.assertEqual(res.error_kind, "quota_exceeded")

        # 6. Timeout sets quota_uncertain=True and blocks cross-provider retry!
        def slow_fn(h, _):
            time.sleep(2.5)
            try:
                self._send(h, 200, b"{}")
            except OSError:
                pass

        with _MockGatewayServer(slow_fn) as srv:
            budget = la.RequestBudget(timeout_sec=1.3, max_calls=3, allow_cross_provider_retry=True, min_call_sec=0.2)
            gw = la.GatewayAdapter(f"http://127.0.0.1:{srv.port}")
            offline = la.OfflineAdapter()
            res = la.invoke_with_budget([gw, offline], "test", model="gemini-4-hydrogen", budget=budget)
            self.assertFalse(res.ok)
            self.assertEqual(res.error_kind, "timeout")
            self.assertTrue(res.quota_uncertain)
            self.assertEqual(budget.calls_made, 1)  # Did NOT blindly retry second provider!


class CLIAdapterAndStreamingCapTests(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name).resolve()

    def test_agy_adapter_command_effort_mapping_and_gui_path_lookup(self):
        self.assertEqual(la.map_agy_cli_model("agy/gemini-4-hydrogen", effort="low"), "gemini-4-hydrogen-low")
        self.assertEqual(la.map_agy_cli_model("gemini-4-neon", effort="high"), "gemini-4-neon-high")
        self.assertEqual(la.map_agy_cli_model("gemini-4-carbon-medium", effort="low"), "gemini-4-carbon-medium")

        # Verified GUI PATH lookup when PATH is stripped
        fake_local = self.tmp / ".local/bin/agy"
        fake_local.parent.mkdir(parents=True)
        fake_local.write_text("#!/bin/sh\nexit 0\n")
        fake_local.chmod(0o700)
        with patch.object(la.Path, "home", return_value=self.tmp), patch.object(la.shutil, "which", return_value=None):
            with patch.object(os.path, "isfile", side_effect=lambda p: p == str(fake_local)):
                self.assertEqual(la.find_gui_binary("agy"), str(fake_local))

        # Stub verifies flags, isolated cwd, stdin delivery & JSON parsing
        agy_stub = _write_stub(self.tmp, "agy", """
import json, os
argv = sys.argv[1:]
prompt = sys.stdin.read()
assert "--output-format" in argv and argv[argv.index("--output-format")+1] == "json"
assert "--disable-slash-commands" in argv
assert "--mode" in argv and argv[argv.index("--mode")+1] == "plan"
assert "--sandbox" in argv
assert "--model" in argv and argv[argv.index("--model")+1] == "gemini-4-hydrogen-low"
assert os.listdir(".") == []  # isolated TemporaryDirectory!
print(json.dumps({"status": "SUCCESS", "model": "gemini-4-hydrogen-low", "response": json.dumps({"seen": prompt})}))
""")
        adp = la.AgyAdapter(binary_path=str(agy_stub))
        res = adp.invoke("inspect disk", model="agy/gemini-4-hydrogen", effort="low",
                         budget=la.RequestBudget(timeout_sec=10, max_calls=1))
        self.assertTrue(res.ok, res)
        self.assertTrue(res.model_confirmed)
        self.assertEqual(res.parsed_json, {"seen": "inspect disk"})

        # Explicit -p flag mode passes -p <prompt>
        cmd_p = la.AgyAdapter(binary_path=str(agy_stub), use_print_flag=True).build_command(
            str(agy_stub), "gemini-4-hydrogen-low", 20.0, "hi"
        )
        self.assertIn("-p", cmd_p)
        self.assertEqual(cmd_p[cmd_p.index("-p") + 1], "hi")

    def test_claude_adapter_opt_in_and_isolated_flags(self):
        claude_stub = _write_stub(self.tmp, "claude", """
import json, os
argv = sys.argv[1:]
prompt = sys.stdin.read()
assert "-p" in argv
assert "--no-session-persistence" in argv
assert "--strict-mcp-config" in argv
assert "--mcp-config" in argv and argv[argv.index("--mcp-config")+1] == '{"mcpServers":{}}'
assert os.listdir(".") == []  # isolated TemporaryDirectory!
print(json.dumps({"type": "result", "is_error": False, "model": "claude-sonnet-4", "result": json.dumps({"ok": True, "len": len(prompt)})}))
""")
        adp = la.ClaudeAdapter(binary_path=str(claude_stub))
        # Refused by invoke_with_budget without explicit opt-in!
        refused = la.invoke_with_budget([adp], "hello", model="claude-sonnet-4")
        self.assertFalse(refused.ok)
        self.assertIn("opt_in_required", refused.reason)

        # Succeeds when explicitly opted in!
        res = la.invoke_with_budget([adp], "hello", model="claude-sonnet-4", enabled_opt_ins=("claude",))
        self.assertTrue(res.ok, res)
        self.assertEqual(res.parsed_json, {"ok": True, "len": 5})

    def test_codex_adapter_opt_in_ndjson_and_isolated_flags(self):
        codex_stub = _write_stub(self.tmp, "codex", """
import json, os
argv = sys.argv[1:]
prompt = sys.stdin.read()
assert argv[0] == "exec"
assert "--ephemeral" in argv
assert "--skip-git-repo-check" in argv
assert "--sandbox" in argv and argv[argv.index("--sandbox")+1] == "read-only"
assert "--json" in argv
assert argv[-1] == "-"
assert os.listdir(".") == []  # isolated TemporaryDirectory!
print(json.dumps({"type": "thread.started", "model": "gpt-5-codex"}))
print(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": json.dumps({"codex_ok": True, "p": prompt})}}))
""")
        adp = la.CodexAdapter(binary_path=str(codex_stub))
        # Opt-in enforced
        refused = la.invoke_with_budget([adp], "check", model="gpt-5-codex")
        self.assertFalse(refused.ok)
        self.assertIn("opt_in_required", refused.reason)

        res = la.invoke_with_budget([adp], "check", model="gpt-5-codex", enabled_opt_ins=("codex",))
        self.assertTrue(res.ok, res)
        self.assertEqual(res.parsed_json, {"codex_ok": True, "p": "check"})
        self.assertEqual(res.model_used, "gpt-5-codex")

    def test_bounded_streaming_pipe_kills_flooding_child_at_cap(self):
        pid_file = self.tmp / "flood.pid"
        flood_stub = _write_stub(self.tmp, "flood", f"""
import os
open({str(pid_file)!r}, "w").write(str(os.getpid()))
while True:
    os.write(1, b"A" * 65536)
""")
        budget = la.RequestBudget(timeout_sec=10.0, max_calls=1, max_output_bytes=128 * 1024)
        adp = la.AgyAdapter(binary_path=str(flood_stub))
        t0 = time.monotonic()
        res = adp.invoke("flood", model="gemini-4-hydrogen", budget=budget)
        elapsed = time.monotonic() - t0
        self.assertFalse(res.ok)
        self.assertEqual(res.reason, "response_too_large")
        self.assertTrue(res.quota_uncertain)
        self.assertLess(elapsed, 5.0)
        # Verify child process was actually killed!
        with self.assertRaises(ProcessLookupError):
            os.kill(int(pid_file.read_text()), 0)
        self.assertFalse(la._ACTIVE_PGIDS)


if __name__ == "__main__":
    unittest.main()
