"""Unit tests for scanner/session_context.py (MF-10, MF-11, MF-13)."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import datetime as dt
import http.server
import json
import os
from pathlib import Path
import sqlite3
import stat
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

SCANNER = Path(__file__).resolve().parents[1] / "scanner"
sys.path.insert(0, str(SCANNER))
import session_context as sc


class _LocalJSONServer:
    def __init__(self, handler_fn):
        self._handler_fn = handler_fn
        self._httpd = None
        self._thread = None
        self.port = 0

    def __enter__(self):
        fn = self._handler_fn

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                fn(self)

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


class ConsentStoreTests(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name).resolve()
        self.consent_file = self.tmp / "cfg/context_consent.json"
        self.db_path = self.tmp / "cache/context_index.sqlite"

    def test_defaults_all_false_and_single_source(self):
        cfg = sc.load_consent(self.consent_file)
        for flag in sc.CONSENT_FLAGS:
            self.assertIs(cfg[flag], False)
        self.assertEqual(cfg["sources"], {"antigravity": True, "codex": False, "claude": False, "session_mesh": False})
        self.assertIs(cfg["include_memories"], False)
        self.assertIs(cfg["include_archived"], False)
        self.assertEqual(cfg["retention_days"], 90)

    def test_4way_consent_strict_isolation(self):
        # Enabling discovery NEVER implies session_read, cloud_summary, or mcp_context
        saved = sc.save_consent({"allow_project_discovery": True}, self.consent_file)
        self.assertEqual(stat.S_IMODE(os.lstat(self.consent_file).st_mode), 0o600)
        loaded = sc.load_consent(self.consent_file)
        self.assertIs(loaded["allow_project_discovery"], True)
        self.assertIs(loaded["allow_session_read"], False)
        self.assertIs(loaded["allow_cloud_summary"], False)
        self.assertIs(loaded["allow_mcp_context"], False)
        self.assertIs(sc.check_mcp_context_allowed(loaded), False)
        self.assertEqual(saved, loaded)

        # Read denied even though discovery is enabled
        read_res = sc.read_session_evidence("antigravity:c1", consent=loaded, db_path=self.db_path)
        self.assertTrue(read_res["denied"])
        self.assertIn("allow_session_read", read_res["reason"])

        # Outbound payload denied even though discovery is enabled
        prev = sc.preview_outbound_payload({"active_projects": []}, [], consent=loaded)
        self.assertIs(prev["allowed"], False)
        self.assertIn("allow_cloud_summary", prev["reason"])

        # Enabling session_read alone does NOT allow discovery or sync
        read_only = {"allow_session_read": True}
        sync_res = sc.sync_context_index(consent=read_only, db_path=self.db_path)
        self.assertTrue(sync_res["denied"])
        find_res = sc.find_sessions_for_path("demo", consent=read_only, db_path=self.db_path)
        self.assertTrue(find_res["denied"])
        self.assertIs(sc.check_mcp_context_allowed(read_only), False)

        # Enabling mcp_context alone allows only MCP gate, not discovery/read/cloud
        mcp_only = {"allow_mcp_context": True}
        self.assertIs(sc.check_mcp_context_allowed(mcp_only), True)
        self.assertTrue(sc.sync_context_index(consent=mcp_only, db_path=self.db_path)["denied"])
        self.assertIs(sc.preview_outbound_payload({}, [], consent=mcp_only)["allowed"], False)

    def test_consent_rejects_bad_mode_symlink_and_non_bools(self):
        sc.save_consent({"allow_project_discovery": True}, self.consent_file)
        os.chmod(self.consent_file, 0o644)
        with self.assertRaises(sc.ConsentStoreError):
            sc.load_consent(self.consent_file)

        # Symlink target rejected
        real_f = self.tmp / "real.json"
        real_f.write_text("{}")
        os.chmod(real_f, 0o600)
        sym = self.tmp / "cfg/sym_consent.json"
        os.symlink(real_f, sym)
        with self.assertRaises(sc.ConsentStoreError):
            sc.load_consent(sym)
        with self.assertRaises(sc.ConsentStoreError):
            sc.save_consent({"allow_project_discovery": True}, sym)

        # Non-bool flags and unknown keys rejected
        with self.assertRaises(sc.ConsentStoreError):
            sc.save_consent({"allow_project_discovery": 1}, self.consent_file)  # type: ignore[arg-type]
        with self.assertRaises(sc.ConsentStoreError):
            sc.save_consent({"unknown_flag": True}, self.consent_file)


class CredentialAndAdapterTests(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name).resolve()
        self.db_path = self.tmp / "context/context_index.sqlite"

    def _make_antigravity_fixture(self):
        ag = self.tmp / "ag_home"
        ag.mkdir(parents=True)
        db = ag / "conversation_summaries.db"
        conn = sqlite3.connect(str(db))
        conn.execute(
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                preview TEXT NOT NULL DEFAULT '',
                last_modified_time TEXT NOT NULL,
                workspace_uris TEXT NOT NULL DEFAULT '[]',
                status TEXT NOT NULL DEFAULT '',
                project_id TEXT NOT NULL DEFAULT ''
            )
            """
        )
        now_iso = dt.datetime.now(dt.timezone.utc).isoformat()
        old_iso = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=200)).isoformat()
        proj_path = str(self.tmp / "work/MacPulseWindow")
        cjk_path = str(self.tmp / "work/春源妹妹广告")
        conn.executemany(
            "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                ("cid-active", "优化 MacPulseWindow 启动与渲染", "联系 user@secret.example 使用 sk-abc1234567890SECRET 调试 wxid_secret999",
                 now_iso, json.dumps([f"file://{proj_path}"]), "active", "proj-1"),
                ("cid-cjk", "春源妹妹广告终版交付与返工", "这版母版别删，客户下周还要继续改",
                 now_iso, json.dumps([f"file://{cjk_path}"]), "active", ""),
                ("cid-arch", "已归档旧对话", "这是归档内容", now_iso, "[]", "archived", ""),
                ("cid-expired", "过期对话", "超过保留期", old_iso, "[]", "active", ""),
            ],
        )
        conn.commit()
        conn.close()

        # Projects JSON + credential traps inside projects dir
        pdir = ag / "projects"
        pdir.mkdir()
        (pdir / "proj-1.json").write_text(json.dumps({
            "id": "proj-1",
            "name": "MacPulseApp",
            "workspace_uris": [f"file://{proj_path}"],
        }))
        (pdir / "auth.json").write_text(json.dumps({"token": "sk-MUSTNEVERBEREAD99999"}))
        (pdir / ".env").write_text("API_KEY=sk-NEVERREAD12345\n")

        # Brain artifacts
        brain = ag / "brain/cid-active"
        brain.mkdir(parents=True)
        (brain / "task.md").write_text("# Task\nMacPulseWindow 内存优化\nBearer super_secret_bearer_token\n")
        (brain / "implementation_plan.md").write_text("Plan details with https://api.example.com/v1?api_key=leakme\n")
        (brain / "auth.json").write_text('{"secret":"never_read_brain_cred"}')

        return {"db_path": db, "projects_dirs": [pdir], "brain_dir": ag / "brain"}

    def test_hard_credential_deny(self):
        for bad in (
            "/Users/me/.codex/auth.json",
            "/Users/me/.codex/config.toml",
            "/Users/me/proj/.env",
            "/Users/me/proj/.env.production",
            "/Users/me/certs/server.key",
            "/Users/me/certs/root.pem",
            "/Users/me/Library/Cookies/Cookies",
            "/Users/me/Library/Keychains/login.keychain-db",
            "/Users/me/Library/Application Support/Google/Chrome/Default/Login Data",
        ):
            self.assertTrue(sc.is_credential_path(bad), bad)
        self.assertFalse(sc.is_credential_path(str(self.tmp / "work/project/task.md")))

        # Symlink pointing to auth.json is also denied
        real_auth = self.tmp / "auth.json"
        real_auth.write_text("{}")
        innocent_link = self.tmp / "harmless.md"
        os.symlink(real_auth, innocent_link)
        self.assertTrue(sc.is_credential_path(innocent_link))

    def test_shared_parent_token_does_not_imply_a_project_conflict(self):
        self.tmp = self.tmp / "tmp_fixture"
        target = self.tmp / "work/tmp_ablation_exp_04"
        source = self._make_antigravity_fixture()
        db = sqlite3.connect(source["db_path"])
        try:
            db.execute("UPDATE conversation_summaries SET workspace_uris = ? WHERE conversation_id = ?",
                       (json.dumps([target.as_uri()]), "cid-active"))
            db.commit()
        finally:
            db.close()
        consent = {"allow_project_discovery": True}
        sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"antigravity": source})
        hits = sc.find_sessions_for_path(target.name, path=str(target), consent=consent, db_path=self.db_path)
        self.assertEqual([(r["session_ref"], r["match_kind"]) for r in hits["items"]],
                         [("antigravity:cid-active", "path_exact")])
        self.assertEqual(sc._fts_query_terms("tmp", str(self.tmp / "tmp")), ["tmp"])

    def test_antigravity_ro_sync_tokenizer_redaction_and_brain_read(self):
        ag_ovr = self._make_antigravity_fixture()
        before_stat = os.stat(ag_ovr["db_path"])

        # Discovery only (allow_session_read=False)
        consent = {"allow_project_discovery": True, "allow_session_read": False}
        res = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"antigravity": ag_ovr})
        self.assertTrue(res["ok"])
        self.assertEqual(res["indexed"], 2)  # active + cjk; archived & expired excluded!
        self.assertEqual(res["source_statuses"]["antigravity"]["status"], "ok")
        self.assertEqual(res["source_statuses"]["codex"]["status"], "disabled")
        # Upstream DB was NEVER modified (no WAL/VACUUM/checkpoint)
        after_stat = os.stat(ag_ovr["db_path"])
        self.assertEqual((before_stat.st_mtime_ns, before_stat.st_size), (after_stat.st_mtime_ns, after_stat.st_size))
        # Private cache dir is 0700 and DB file is 0600
        self.assertEqual(stat.S_IMODE(os.lstat(self.db_path.parent).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.lstat(self.db_path).st_mode), 0o600)

        # CamelCase query matches MacPulseWindow
        found_camel = sc.find_sessions_for_path("pulse", consent=consent, db_path=self.db_path)
        self.assertEqual(len(found_camel["items"]), 1)
        self.assertEqual(found_camel["items"][0]["session_ref"], "antigravity:cid-active")
        self.assertEqual(found_camel["items"][0]["preview"], "")  # allow_session_read=False!

        # CJK bigram query matches 春源妹妹广告
        found_cjk = sc.find_sessions_for_path("妹妹", consent=consent, db_path=self.db_path)
        self.assertEqual(len(found_cjk["items"]), 1)
        self.assertEqual(found_cjk["items"][0]["session_ref"], "antigravity:cid-cjk")

        # Same-name unrelated project detection!
        unrelated = sc.find_sessions_for_path(
            "MacPulseWindow", path=str(self.tmp / "other_disk/MacPulseWindow"),
            consent=consent, db_path=self.db_path,
        )
        self.assertEqual(len(unrelated["items"]), 1)
        self.assertTrue(unrelated["items"][0]["same_name_conflict"])

        # Now enable allow_session_read=True and re-sync -> double redaction strips all secrets!
        consent_read = {"allow_project_discovery": True, "allow_session_read": True}
        sc.sync_context_index(consent=consent_read, db_path=self.db_path, source_overrides={"antigravity": ag_ovr})
        raw_db_bytes = self.db_path.read_bytes()
        for secret in (b"sk-abc1234567890SECRET", b"wxid_secret999", b"user@secret.example", b"sk-MUSTNEVERBEREAD99999"):
            self.assertNotIn(secret, raw_db_bytes)

        # Read brain artifacts via read_session_evidence
        ev = sc.read_session_evidence(
            "antigravity:cid-active", focus="内存", max_chars=800,
            consent=consent_read, db_path=self.db_path, source_overrides={"antigravity": ag_ovr},
        )
        self.assertTrue(ev["ok"])
        self.assertTrue(ev["untrusted_data"])
        self.assertEqual(ev["sampling"], "brain_artifacts")
        self.assertIn("内存优化", ev["excerpt"])
        self.assertNotIn("super_secret_bearer_token", ev["excerpt"])
        self.assertNotIn("leakme", ev["excerpt"])
        self.assertNotIn("never_read_brain_cred", ev["excerpt"])

        # Outbound preview double-redacts and honors allow_cloud_summary
        profile = sc.build_work_profile(30, consent=consent_read, db_path=self.db_path)
        preview = sc.preview_outbound_payload(profile, [{
            "id": "item_01",
            "path": str(self.tmp / "work/MacPulseWindow"),
            "physical_bytes": 1000,
            "evidence": [{"id": "e1", "kind": "note", "source": "s", "summary": "token=sk-outboundLeak12345 wxid_xyz99"}],
        }], consent={**consent_read, "allow_cloud_summary": True})
        self.assertTrue(preview["allowed"])
        self.assertEqual(preview["redaction_passes"], 2)
        blob = json.dumps(preview["payload"], ensure_ascii=False)
        self.assertNotIn("sk-outboundLeak12345", blob)
        self.assertNotIn("wxid_xyz99", blob)

    def test_antigravity_graceful_unavailable_on_corrupt_or_locked_db(self):
        bad_db = self.tmp / "corrupt.db"
        bad_db.write_bytes(b"not a sqlite database")
        res = sc.sync_context_index(
            consent={"allow_project_discovery": True},
            db_path=self.db_path,
            source_overrides={"antigravity": {"db_path": bad_db, "projects_dirs": []}},
        )
        self.assertTrue(res["ok"])
        self.assertEqual(res["source_statuses"]["antigravity"]["status"], "source_unavailable")
        self.assertFalse(res["coverage"]["complete"])

    def test_codex_head_tail_sampling_archived_memories_and_6tuple_fingerprint(self):
        codex_root = self.tmp / "codex"
        (codex_root / "sessions/2026").mkdir(parents=True)
        (codex_root / "archived_sessions").mkdir(parents=True)
        (codex_root / "memories").mkdir(parents=True)
        # Credential traps inside codex root
        (codex_root / "auth.json").write_text('{"OPENAI_API_KEY":"sk-codexTrapSecret"}')
        (codex_root / "config.toml").write_text('api_key = "sk-codexTomlSecret"\n')

        # Large >100KB session triggers head(16KB) + tail(64KB) sampling!
        large_file = codex_root / "sessions/2026/big_session.jsonl"
        ws = str(self.tmp / "proj_big")
        head_line = json.dumps({"session_id": "codex-big", "cwd": ws, "text": "开始排查渲染缓存"}) + "\n"
        middle_filler = (json.dumps({"text": "中间占位日志 " + ("x" * 1000)}) + "\n") * 120
        tail_line = json.dumps({"session_id": "codex-big", "cwd": ws, "text": "等等先别动，客户还在验收"}) + "\n"
        large_file.write_text(head_line + middle_filler + tail_line, encoding="utf-8")

        (codex_root / "archived_sessions/old.jsonl").write_text(
            json.dumps({"session_id": "codex-arch", "cwd": ws, "text": "归档旧实验"}) + "\n"
        )
        (codex_root / "memories/pref.md").write_text("偏好保留母版")

        consent = {
            "allow_project_discovery": True,
            "allow_session_read": True,
            "sources": {"antigravity": False, "codex": True, "claude": False, "session_mesh": False},
            "include_archived": False,
            "include_memories": False,
        }
        res1 = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"codex": {"root_dir": codex_root}})
        self.assertEqual(res1["indexed"], 1)
        self.assertEqual(res1["source_statuses"]["codex"]["sampling"], "head_tail")
        self.assertFalse(res1["coverage"]["complete"])
        self.assertIn("head_tail", res1["coverage"]["reason"])

        # Second sync with unchanged file skips re-reading via 6-tuple fingerprint
        res2 = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"codex": {"root_dir": codex_root}})
        self.assertEqual(res2["skipped_unchanged"], 1)
        self.assertEqual(res2["updated"], 0)

        # In-place content change preserving EXACT same mtime_ns and size MUST still trigger re-sync!
        st_before = os.stat(large_file)
        same_size_head = json.dumps({"session_id": "codex-big", "cwd": ws, "text": "改为检查磁盘空间"}) + "\n"
        assert len(same_size_head.encode("utf-8")) == len(head_line.encode("utf-8"))
        large_file.write_text(same_size_head + middle_filler + tail_line, encoding="utf-8")
        os.utime(large_file, ns=(st_before.st_atime_ns, st_before.st_mtime_ns))
        st_after = os.stat(large_file)
        self.assertEqual((st_before.st_mtime_ns, st_before.st_size), (st_after.st_mtime_ns, st_after.st_size))

        res3 = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"codex": {"root_dir": codex_root}})
        self.assertEqual(res3["updated"], 1)
        self.assertEqual(res3["skipped_unchanged"], 0)

        # Read evidence explicitly marks head_tail & complete=False
        ev = sc.read_session_evidence("codex:codex-big", focus="验收", consent=consent, db_path=self.db_path)
        self.assertTrue(ev["ok"])
        self.assertEqual(ev["sampling"], "head_tail")
        self.assertFalse(ev["coverage"]["complete"])
        self.assertIn("验收", ev["excerpt"])

        # Enabling archived + memories picks up both extra files
        consent_all = {**consent, "include_archived": True, "include_memories": True}
        res4 = sc.sync_context_index(consent=consent_all, db_path=self.db_path, source_overrides={"codex": {"root_dir": codex_root}})
        self.assertEqual(res4["indexed"], 2)  # archived + memory (big_session unchanged!)

        # Credential traps never stored
        raw_bytes = self.db_path.read_bytes()
        self.assertNotIn(b"sk-codexTrapSecret", raw_bytes)
        self.assertNotIn(b"sk-codexTomlSecret", raw_bytes)

    def test_claude_symlink_local_ok_and_network_or_unowned_rejected(self):
        real_claude = self.tmp / "external_volume/.claude"
        proj = real_claude / "projects/-Users-dev-video-app"
        proj.mkdir(parents=True)
        (proj / "sess1.jsonl").write_text(
            json.dumps({"cwd": str(self.tmp / "video-app"), "message": {"content": "剪辑素材目录分析"}}) + "\n"
        )
        (proj / "MEMORY.md").write_text("Claude private memory")
        sym_claude = self.tmp / "home_claude_link"
        os.symlink(real_claude, sym_claude)

        consent = {
            "allow_project_discovery": True,
            "sources": {"antigravity": False, "codex": False, "claude": True, "session_mesh": False},
            "include_memories": False,
        }
        res = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"claude": {"root_dir": sym_claude}})
        self.assertEqual(res["indexed"], 1)

        # Reject network mount target!
        with patch.object(sc, "_is_network_path", return_value=True):
            res_net = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"claude": {"root_dir": sym_claude}})
        self.assertEqual(res_net["source_statuses"]["claude"]["status"], "source_unavailable")
        self.assertEqual(res_net["source_statuses"]["claude"]["reason"], "network_mount_rejected")

        # Reject non-owned directory target!
        orig_stat = os.stat
        target_real = os.path.realpath(sym_claude)

        def fake_stat(p, *args, **kwargs):
            st = orig_stat(p, *args, **kwargs)
            if os.fspath(p) == target_real:
                class _ForeignStat:
                    st_mode = st.st_mode
                    st_uid = os.getuid() + 999
                    st_flags = getattr(st, "st_flags", 0)
                return _ForeignStat()
            return st

        with patch.object(sc.os, "stat", side_effect=fake_stat):
            res_uid = sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"claude": {"root_dir": sym_claude}})
        self.assertEqual(res_uid["source_statuses"]["claude"]["status"], "source_unavailable")
        self.assertEqual(res_uid["source_statuses"]["claude"]["reason"], "unowned_target_rejected")

    def test_session_mesh_local_only_and_rejects_remote_host(self):
        def handler(h):
            payload = {
                "nodes": [
                    {"is_local": True, "sessions": [
                        {"id": "sm-local-1", "title": "本地桌面对话", "cwd": str(self.tmp / "local_proj"), "is_local": True},
                        {"id": "sm-remote-flag", "title": "远端设备会话", "cwd": "/remote", "remote": True},
                    ]},
                    {"is_local": False, "sessions": [
                        {"id": "sm-remote-node", "title": "另一台Mac会话", "cwd": "/other"},
                    ]},
                ]
            }
            raw = json.dumps(payload).encode("utf-8")
            h.send_response(200)
            h.send_header("Content-Type", "application/json")
            h.send_header("Content-Length", str(len(raw)))
            h.end_headers()
            h.wfile.write(raw)

        consent = {
            "allow_project_discovery": True,
            "sources": {"antigravity": False, "codex": False, "claude": False, "session_mesh": True},
        }
        with _LocalJSONServer(handler) as srv:
            res = sc.sync_context_index(
                consent=consent, db_path=self.db_path,
                source_overrides={"session_mesh": {"endpoint": f"http://127.0.0.1:{srv.port}/api/desktop-tree"}},
            )
            self.assertEqual(res["indexed"], 1)
            found = sc.find_sessions_for_path("本地桌面", consent=consent, db_path=self.db_path)
            self.assertEqual([x["session_ref"] for x in found["items"]], ["session_mesh:sm-local-1"])

        # Reject non-localhost endpoint
        res_bad = sc.sync_context_index(
            consent=consent, db_path=self.db_path,
            source_overrides={"session_mesh": {"endpoint": "http://10.0.0.5:47660/api/desktop-tree"}},
        )
        self.assertEqual(res_bad["source_statuses"]["session_mesh"]["reason"], "non_localhost_rejected")

    def test_revoke_source_and_purge_secure_delete(self):
        ag_ovr = self._make_antigravity_fixture()
        consent = {"allow_project_discovery": True, "allow_session_read": True}
        sc.sync_context_index(consent=consent, db_path=self.db_path, source_overrides={"antigravity": ag_ovr})

        rev = sc.revoke_source("antigravity", db_path=self.db_path)
        self.assertTrue(rev["ok"])
        self.assertEqual(rev["removed_sessions"], 2)
        # After secure_delete + VACUUM, deleted titles must not remain in DB bytes!
        self.assertNotIn("春源妹妹广告".encode("utf-8"), self.db_path.read_bytes())

        purge = sc.purge_context_store(db_path=self.db_path)
        self.assertTrue(purge["ok"])
        for suffix in ("", "-wal", "-shm"):
            self.assertFalse(Path(str(self.db_path) + suffix).exists())


if __name__ == "__main__":
    unittest.main()
