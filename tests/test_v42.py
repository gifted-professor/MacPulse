"""v4.2. Every path is a fixture, nothing reads or writes the real settings."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import closing, redirect_stderr, redirect_stdout
import ctypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import socket
import sqlite3
import stat
import subprocess
import threading
import time
from types import MappingProxyType, SimpleNamespace
from unittest.mock import patch
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scanner"), str(ROOT / "tests")]
import agent_tools
import app_uninstaller
import cockpit
import path_privacy
import safe_executor as executor
import scan_io
import scan_safety
import smart_disk_scan as scan
import targeted_cleanup as targeted
from test_targeted import DAY, EMPTY, HOUR, SAFE, Fixture, identity

_SPEC = importlib.util.spec_from_file_location("macpulse_fleet_v42", ROOT / "scripts/macpulse-fleet.py")
fleet = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(fleet)

GIB = 1 << 30
MARK = scan_safety.SENTINEL
DRAFTS = "Movies/JianyingPro/User Data/Projects/com.lveditor.draft"


class Guarded(Fixture):
    """Adds a pins file, the marker and the two shared checks."""

    def setUp(self):
        super().setUp()
        self.pins = scan_safety.PINS_PATH
        self.pins.parent.mkdir(parents=True, mode=0o700)

    def pin(self, mode=0o600, **data):
        self.pins.write_text(json.dumps(data))
        self.pins.chmod(mode)

    def assertGuarded(self, path, text):
        """Every entry point must refuse, not only the first one."""
        verdict = scan_safety.evaluate_safety(str(path), EMPTY)
        self.assertIs(verdict["hard_protected"], True)
        self.assertRegex(verdict["hard_reason"], text)
        if os.path.isdir(path):
            with self.assertRaisesRegex(ValueError, text):
                scan_safety.check_dir_offload(str(path), identity(path), SAFE)
        else:
            for action in ("trash", "move_external"):
                with self.assertRaisesRegex(ValueError, text):
                    scan_safety.check_file(str(path), identity(path), action, SAFE)


class Sentinel(Guarded):
    def test_marker_covers_the_whole_subtree_and_every_entry_point(self):
        clip = self.put(self.home / "Movies/client/job/render_tmp/overlay_a_rgba.mov")
        free = self.put(self.home / "Movies/other/render_tmp/overlay_b_rgba.mov")
        self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
        (self.home / "Movies/client" / MARK).touch()
        for path in (clip, clip.parent, self.home / "Movies/client"):
            self.assertGuarded(path, re.escape(MARK))
        self.refused(targeted.RENDER, clip, MARK)
        self.assertIsNone(scan_safety.user_protection(free))
        self.assertIn(MARK, scan_safety.user_protection(self.home / "Movies/client/not/yet/there.mov"))
        # A folder above the marker cannot be moved whole either.
        with patch.object(scan_safety, "DATA_ROOTS", (self.home,)), self.assertRaisesRegex(ValueError, "保护标记"):
            scan_safety.check_dir_offload(str(self.home / "Movies"), identity(self.home / "Movies"), SAFE,
                                          reviewed=True, partial=False)
        result = executor.cmd_trash_targeted(targeted.RENDER, str(clip), identity(clip))
        self.assertFalse(result["ok"])
        self.assertTrue(clip.exists())

    def test_marker_inside_an_allowlisted_folder_blocks_it(self):
        chunks = self.home / "Movies/job/overlay_chunks"
        self.put(chunks / "a/1.mov")
        self.assertTrue(targeted.inspect(targeted.RENDER, str(chunks)))
        self.put(chunks / "a" / MARK)
        self.refused(targeted.RENDER, chunks, MARK)

    def test_marker_is_found_through_a_link(self):
        real = self.put(self.home / "Movies/real/sub/a.mov")
        link = self.home / "Desktop/link"
        link.symlink_to(real.parent)
        self.assertIsNone(scan_safety.user_protection(link / "a.mov"))
        (self.home / "Movies/real" / MARK).touch()
        self.assertIn(MARK, scan_safety.user_protection(link / "a.mov"))
        # A marker next to the link protects the spelled path as well.
        (self.home / "Movies/real" / MARK).unlink()
        (self.home / "Desktop" / MARK).symlink_to("missing")
        self.assertIn(MARK, scan_safety.user_protection(link / "a.mov"))

    def test_walk_stops_at_the_mount_root_and_fails_closed(self):
        seen = []

        def fake(path):
            seen.append(path)
            if path.endswith(MARK):
                if path == "/outer/" + MARK:
                    return SimpleNamespace(st_dev=1)
                raise FileNotFoundError(path)
            return SimpleNamespace(st_dev=2 if path.startswith("/outer/disk") else 1)

        with patch.object(scan_safety.os, "lstat", fake):
            self.assertIsNone(scan_safety._sentinel_above("/outer/disk/a/b"))
            self.assertNotIn("/outer/" + MARK, seen)
            self.assertEqual(scan_safety._sentinel_above("/outer/plain"), "/outer")
        with patch.object(scan_safety, "_sentinel_above", side_effect=PermissionError("x")):
            self.assertIn("无法核对", scan_safety.user_protection("/outer/a"))

    def test_app_uninstaller_honours_it(self):
        app = self.home / "Applications/Demo.app"
        app.mkdir()
        doc = dict(app=dict(path=str(app), bundle_id="a.b", dev=1, ino=2, team_id="T", is_system=False), complete=True,
                   limited=False, team_refcount=0, active_pids=0, cross_uid_unknown=False, symlinks=[], launchd=[],
                   login_items=[], support=[], root_components=[], receipts=[])
        bundle = dict(bundle_id="a.b", identity=dict(device=1, inode=2))
        with patch.object(app_uninstaller, "HOME", self.home), patch.object(app_uninstaller, "TRASH", self.home / ".Trash"):
            self.assertEqual(app_uninstaller._gate(doc, app, bundle), [])
            (app.parent / MARK).touch()
            self.assertEqual(app_uninstaller._gate(doc, app, bundle), ["user_protected"])


class Pins(Guarded):
    def test_pins_protect_their_relatives(self):
        kept = self.put(self.home / "Movies/keep/final.mov")
        inside = self.put(self.home / "Movies/locked/render_tmp/overlay_a_rgba.mov")
        other = self.put(self.home / "Movies/locked2/render_tmp/overlay_a_rgba.mov")
        self.pin(version=1, keep_paths=[str(kept)], protected_dirs=[str(self.home / "Movies/locked")])
        self.assertGuarded(kept, "已由你设为保护")
        self.assertGuarded(inside, "已由你设为保护")
        self.assertGuarded(kept.parent, "内含你设为保护")
        self.refused(targeted.RENDER, inside, "已由你设为保护")
        self.assertIsNone(scan_safety.user_protection(other))
        link = self.home / "Desktop/alias"
        link.symlink_to(self.home / "Movies/locked")
        self.assertIn("已由你设为保护", scan_safety.user_protection(link / "x"))
        # The views leave it out of the eligible rows without failing.
        self.index()
        rows = self.listed(targeted.RENDER)
        self.assertEqual([p for p, r in rows.items() if r["eligible"]], [str(other)])

    def test_untrusted_file_protects_everything(self):
        path = self.put(self.home / "Movies/x/a.mov")
        good = dict(keep_paths=[str(self.home / "Movies/y/b.mov")])
        self.pin(**good)
        self.assertIsNone(scan_safety.user_protection(path))
        for mode in (0o620, 0o602, 0o666):
            with self.subTest(oct(mode)):
                self.pin(mode=mode, **good)
                self.assertGuarded(path, "读取失败")
        for text in ("[]", "{", '{"other":[]}', '{"keep_paths":["relative"]}', '{"keep_paths":["/Users"]}',
                     '{"keep_paths":"/a/b/c"}'):
            with self.subTest(text):
                self.pins.write_text(text)
                self.pins.chmod(0o600)
                self.assertIn("读取失败", scan_safety.user_protection(path))
        self.pin(**good)
        with patch.object(scan_safety.os, "getuid", return_value=os.getuid() + 1), self.assertRaises(ValueError):
            scan_safety.load_pins()
        elsewhere = self.home / "pins.json"
        self.pins.rename(elsewhere)
        self.pins.symlink_to(elsewhere)
        self.assertIn("读取失败", scan_safety.user_protection(path))
        self.pins.unlink()
        self.assertIsNone(scan_safety.user_protection(path))

    def test_protect_dir_marks_or_pins(self):
        folder, other = self.home / "Movies/client", self.home / "Movies/other"
        clip = self.put(folder / "a.mov")
        self.put(other / "b.mov")
        first = executor.cmd_protect_dir(str(folder))
        self.assertTrue(first["ok"], first)
        mark = folder / MARK
        self.assertEqual((mark.stat().st_size, stat.S_IMODE(mark.stat().st_mode)), (0, 0o600))
        self.assertTrue(executor.cmd_protect_dir(str(folder))["ok"])  # Repeating is harmless.
        self.assertFalse(self.pins.exists())
        for path in (other, other / "b.mov"):
            result = executor.cmd_protect_dir(str(path), "pin")
            self.assertTrue(result["ok"], result)
        executor.cmd_protect_dir(str(other), "pin")
        self.assertEqual(json.loads(self.pins.read_text()),
                         dict(version=1, keep_paths=[str(other / "b.mov")], protected_dirs=[str(other)]))
        self.assertEqual(stat.S_IMODE(self.pins.stat().st_mode), 0o600)
        self.assertEqual([p.name for p in self.pins.parent.iterdir()], [self.pins.name])  # No staging file left.
        self.assertFalse((other / MARK).exists())
        self.assertGuarded(clip, re.escape(MARK))
        self.assertGuarded(other / "b.mov", "已由你设为保护")

    def test_protect_dir_refuses_unsafe_targets(self):
        clip = self.put(self.home / "Movies/a.mov")
        package = self.home / "Movies/Lib.fcpbundle"
        package.mkdir()
        (self.home / "Movies/link").symlink_to(self.home / "Desktop")
        for path, text in ((clip, "pin"), (package, "封装包"), (self.home / "Movies/link", "软链"), ("/Users", "当前用户"),
                           (self.home, "范围过大"), (self.home / "missing", ""), ("Movies", "绝对路径"),
                           (str(self.home) + "/Movies/../Desktop", "绝对路径")):
            with self.subTest(str(path)):
                result = executor.cmd_protect_dir(str(path))
                self.assertFalse(result["ok"])
                self.assertIn(text, result["error"])
        self.assertEqual(list(self.home.rglob(MARK)), [])
        # An untrusted file is reported, never overwritten.
        self.pin(mode=0o666, keep_paths=[])
        self.assertFalse(executor.cmd_protect_dir(str(clip), "pin")["ok"])
        self.assertEqual(json.loads(self.pins.read_text()), {"keep_paths": []})

    def test_protect_dir_permits_pinning_top_level_applications_app(self):
        fake_app = Path("/Applications/Foo.app")
        fake_non_app = Path("/Applications/NotAnApp")
        real_resolve = Path.resolve
        real_lstat = Path.lstat
        real_is_mount = Path.is_mount
        fake_st = SimpleNamespace(st_uid=os.getuid(), st_mode=stat.S_IFDIR | 0o755, st_dev=1, st_ino=1)

        def _resolve(p, strict=False):
            if p in (fake_app, fake_non_app):
                return p
            return real_resolve(p, strict=strict)

        def _lstat(p):
            if p in (fake_app, fake_non_app):
                return fake_st
            return real_lstat(p)

        def _is_mount(p):
            if p in (fake_app, fake_non_app):
                return False
            return real_is_mount(p)

        with patch.object(Path, "resolve", _resolve), patch.object(Path, "lstat", _lstat), \
                patch.object(Path, "is_mount", _is_mount):
            res = executor.cmd_protect_dir(str(fake_app), "pin")
            self.assertTrue(res["ok"], res)
            self.assertIn(str(fake_app), json.loads(self.pins.read_text())["protected_dirs"])
            self.assertIn("已由你设为保护", scan_safety.user_protection(str(fake_app)))
            # Sentinel mode inside a .app bundle is still refused.
            sent = executor.cmd_protect_dir(str(fake_app), "sentinel")
            self.assertFalse(sent["ok"])
            self.assertIn("封装包", sent["error"])
            # Non-.app top-level folder under /Applications is still refused.
            non_app = executor.cmd_protect_dir(str(fake_non_app), "pin")
            self.assertFalse(non_app["ok"])
            self.assertIn("范围过大", non_app["error"])


class Policy(unittest.TestCase):
    def setUp(self):
        import tempfile
        scratch = tempfile.TemporaryDirectory(dir=ROOT / "build")
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name) / "safety_policy.json"

    def load(self, data, mode=0o600):
        self.path.write_text(json.dumps(data))
        self.path.chmod(mode)
        return scan_safety._load_studio_policy(self.path)

    def test_permissions(self):
        data = {"protected_globs": ["客户资料*"]}
        parsed, invalid = self.load(data)
        self.assertFalse(invalid)
        self.assertIn("客户资料*", parsed["protected_globs"])
        for mode in (0o620, 0o602, 0o622, 0o777):
            with self.subTest(oct(mode)):
                parsed, invalid = self.load(data, mode)
                self.assertTrue(invalid)
                self.assertNotIn("客户资料*", parsed["protected_globs"])
        self.assertFalse(self.load(data, 0o644)[1])  # Readable by others is not a risk here.
        with patch.object(scan_safety.os, "getuid", return_value=os.getuid() + 1):
            self.assertTrue(scan_safety._load_studio_policy(self.path)[1])

    def test_invalid_policy_locks_everything(self):
        with patch.object(scan_safety, "_POLICY_INVALID", True):
            self.assertTrue(scan_safety.evaluate_safety("/private/tmp/x/y.mov", EMPTY)["hard_protected"])

    def test_broad_artifact_globs_are_rejected(self):
        for glob in ("*", "**", "*.mov", "*.mp4", "**/*", "*.*", "?*.mov", "[a-z]*.mov", "**.tar.gz", "*_.mov", "a*", "..*"):
            with self.subTest(glob):
                self.assertTrue(self.load({"render_artifact_globs": [glob]})[1])
        for glob in ("chunk_*.mov", "overlay_v2_*", "*_alpha_tmp*.mov", "中间层*.mov"):
            with self.subTest(glob):
                parsed, invalid = self.load({"render_artifact_globs": [glob]})
                self.assertFalse(invalid)
                self.assertIn(glob.casefold(), [g.casefold() for g in parsed["render_artifact_globs"]])

    def test_protected_daemons_extend_the_defaults(self):
        defaults = self.load({})[0]["protected_daemons"]
        for name in ("tailscaled", "clash", "mihomo", "uuremote", "raft", "phone-publish", "session-bridge"):
            self.assertIn(name, defaults)
        parsed, invalid = self.load({"protected_daemons": ["studio-sync"]})
        self.assertFalse(invalid)
        self.assertEqual(parsed["protected_daemons"], (*defaults, "studio-sync"))
        for bad in (["*"], ["-"], ["a/b"], "raft", [7], ["x" * 65]):
            with self.subTest(bad):
                self.assertTrue(self.load({"protected_daemons": bad})[1])
        source = (ROOT / "v2/ui/MPProcInspector.m").read_text()
        native = re.search(r'mp_default_daemons\[\] =\s*"([^"]+)"', source)[1].split("\\n")
        self.assertEqual(tuple(filter(None, native)), scan_safety._PROTECTED_DAEMONS)


class Partitions(Guarded):
    def setUp(self):
        super().setUp()
        self.part = self.home / "Library/Application Support/Demo/Partitions/main"
        (self.apps / "Demo.app").mkdir()

    def test_roots_and_state_are_locked(self):
        for name in ("Local Storage/a", "IndexedDB/b", "Cookies", "Cache/data", "Code Cache/js"):
            self.put(self.part / name)
        for path in (self.part.parent, self.part, self.part / "Local Storage", self.part / "IndexedDB",
                     self.part / "Cookies", "/Volumes/X/Any/partitions", "/Volumes/X/Any/PARTITIONS/p"):
            with self.subTest(str(path)):
                verdict = scan_safety.evaluate_safety(str(path), EMPTY)
                self.assertTrue(verdict["hard_protected"])
                self.assertIn("Partitions", verdict["hard_reason"])
        self.refused(targeted.DEEP, self.part, "Partitions")
        self.assertFalse(scan_safety.is_partition_state(scan_safety._key(str(self.part / "Cache/data"))))

    def test_only_pure_caches_are_offered(self):
        with patch.object(targeted, "PARTITION_MIN_BYTES", 1):
            for name in ("Cache", "Code Cache", "IndexedDB", "Service Worker"):
                self.put(self.part / name / "x")
            self.put(self.home / "Library/Application Support/LarkShell/Partitions/p/Cache/x")
            self.index()
            rows = self.listed(targeted.DEEP)
            self.assertEqual({p for p, r in rows.items() if r["eligible"]},
                             {str(self.part / "Cache"), str(self.part / "Code Cache")})
        self.refused(targeted.DEEP, self.home / "Library/Application Support/LarkShell/Partitions/p/Cache", "同名应用")
        self.rows.append((9, "/Applications/Demo.app/Contents/MacOS/Demo", "Demo"))
        self.refused(targeted.DEEP, self.part / "Cache", "请先退出")


class Redaction(unittest.TestCase):
    CASES = (
        ("https://h.com/a.mp4?Signature=abc%2F&Expires=1 end", ("abc", "Expires"), "https://h.com/a.mp4"),
        ("GET https://h.com/x?token=T0K3N#frag", ("T0K3N", "frag"), "GET"),
        ("key sk-proj_AbC-123 used", ("AbC",), "used"),
        ("Authorization: Bearer abc.def-ghi", ("abc.def",), "Authorization"),
        ("API_KEY=hunter22 --password 'p w' next", ("hunter22",), "next"),
        ('{"client_secret": "s3cr3t v"}', ("s3cr3t",), "client_secret"),
        ("token=aaa secret=bbb password=ccc", ("aaa", "bbb", "ccc"), "secret="),
        ("/Users/x/wxid_abc123def/msg", ("wxid_abc",), "/Users/x/"),
        ("https://user:pw@host/path", ("pw@",), "host/path"),
        ("run --api-key ZZZ999 --fast", ("ZZZ999",), "--fast"),
    )

    def test_patterns_are_deterministic_and_idempotent(self):
        for text, gone, kept in self.CASES:
            with self.subTest(text):
                clean = path_privacy.redact_secrets(text)
                for word in gone:
                    self.assertNotIn(word, clean)
                self.assertIn(kept, clean)
                self.assertEqual(clean, path_privacy.redact_secrets(clean))
        for plain in ("渲染缓存 12.3 GB，3 天前", "/Volumes/素材/成片/final.mov", "overlay_01_rgba.mov", "risk-free desk-top"):
            self.assertEqual(path_privacy.redact_secrets(plain), plain)

    def test_tree(self):
        doc = {"path": "/Users/someone/Movies/a", "label": "com.someone.agent", "api_token": "zzz", "n": 3,
               "/Users/someone/k": ["Bearer qqq", {"cookie": {"a": "b"}}], "other": "/Users/someone2/x"}
        clean = path_privacy.redact_tree(doc, "/Users/someone")
        text = json.dumps(clean)
        for word in ("zzz", "qqq", '"b"', "com.someone."):
            self.assertNotIn(word, text)
        self.assertEqual((clean["path"], clean["n"], clean["other"]), ("~/Movies/a", 3, "/Users/someone2/x"))

    def test_long_input_stays_linear(self):
        start = time.monotonic()
        for blob in ("A" * 300_000, "key" * 100_000, "a@" * 150_000, "https://" * 40_000):
            path_privacy.redact_secrets(blob)
        self.assertLess(time.monotonic() - start, 5)


class DiagBundle(Guarded):
    def scan(self):
        row = dict(path=str(self.home / "Movies/job"), display_path=str(self.home / "Movies/job"), is_dir=True,
                   physical_bytes=5, size_human="5 B", file_count=1, newest_age_days=1, tier="safe")
        return dict(schema_version=4, generated_at="2026-12-15T10:00:00+08:00", items=[row], volume=dict(path="/", trash_bytes=7),
                    ledger=dict(unattributed_bytes=1, segments=[dict(label="x", bytes=2, detail="https://h/a?key=LEAK1")]))

    def build(self, data):
        live = dict(name="Macintosh HD", path="/", total_bytes=10, used_bytes=4, avail_bytes=6, used_pct=40,
                    local_snapshots=["com.apple.TimeMachine.x.local"], other_volumes=[], smbfs_targets=[])
        doctor = [dict(id="a", severity="high", title="t", detail="Bearer LEAK2", action_type="info")]
        proc = SimpleNamespace(stdout="")
        with patch.object(scan, "get_volume_overview", return_value=live), \
                patch.object(scan, "run_root_cause_doctor", return_value=doctor), \
                patch.object(scan, "collect_safety_context", return_value=EMPTY), \
                patch.object(scan, "_bundle_views", return_value={"v": {"notice": "wxid_leak3abc"}}), \
                patch.object(scan, "_index_db", side_effect=ValueError("没有索引")), \
                patch.object(scan.subprocess, "run", side_effect=lambda cmd, **_: SimpleNamespace(
                    **{**vars(proc), "stdout": self.ps.get(cmd[-1], "")})), \
                patch.object(scan, "HOME_STR", str(self.home)):
            return scan.build_diag_bundle(data)

    ps = {"pid=,%cpu=,rss=,comm=": "12 90.5 2048 /opt/bin/ffmpeg\n13 1.0 10 /bin/zsh\n",
          "pid=,args=": "12 ffmpeg -i /secret/CLIENT.mov -c:v libx264 out.mp4\n13 zsh LEAK4\n"}

    def test_sections_are_complete_and_clean(self):
        (self.home / "Movies/job").mkdir()
        (self.home / "Movies/job" / MARK).touch()
        doc = self.build(self.scan())
        text = json.dumps(doc, ensure_ascii=False)
        for word in ("LEAK", "leak3", "CLIENT", str(self.home)):
            self.assertNotIn(word, text)
        self.assertEqual(set(doc) & {"volume", "ledger", "top_items", "targeted", "doctor", "growth", "pressure", "processes"},
                         {"volume", "ledger", "top_items", "targeted", "doctor", "growth", "pressure", "processes"})
        self.assertIn("没有索引", doc["growth"]["error"])  # One failed section leaves the others intact.
        self.assertEqual(doc["volume"]["local_snapshots"], ["com.apple.TimeMachine.x.local"])
        self.assertEqual(doc["top_items"][0]["tier"], "protected")  # The marker is newer than the scan.
        process, = doc["processes"]
        self.assertEqual((process["program"], process["processes"], process["codecs"]), ("ffmpeg", 1, ["libx264"]))
        self.assertTrue(doc["generated_at"].endswith("+08:00"))

    def test_older_records_are_not_reused(self):
        self.assertEqual(self.build(dict(self.scan(), schema_version=3))["top_items"], [])

    def test_file_is_private_and_confined(self):
        out = self.home / "Desktop/out.json"
        self.patch(scan, "CACHE_DIR", self.cache)
        self.patch(scan, "build_diag_bundle", lambda data: {"volume": {}})
        out.write_text("old")
        out.chmod(0o644)
        self.assertTrue(scan.write_diag_bundle(str(out), None)["ok"])
        self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
        self.assertEqual(json.loads(out.read_text()), {"volume": {}})
        for bad in (self.cache / "x.json", self.home / "Desktop", self.home / "Desktop/x.txt"):
            with self.assertRaises(ValueError):
                scan.write_diag_bundle(str(bad), None)
        with self.assertRaises(ValueError):
            scan.write_diag_bundle(str(out), str(out))

    def test_command_line_on_an_empty_account(self):
        out = self.home / "Desktop/cli.json"
        data = dict(self.scan(), ledger=dict(segments=[dict(label="a", bytes=1, detail="token=LEAK5")]))
        proc = subprocess.run([sys.executable, "-B", str(ROOT / "scanner/smart_disk_scan.py"), "diag-bundle", "--out", str(out),
                               "--scan-file", "-"], input=json.dumps(data), capture_output=True, text=True, timeout=120,
                              env=dict(os.environ, HOME=str(self.home)))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(json.loads(proc.stdout)["ok"])
        text = out.read_text()
        self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
        self.assertNotIn("LEAK5", text)
        self.assertNotIn(str(self.home), text)
        self.assertEqual(json.loads(text)["schema"], "macpulse-diag/1")


class Doctor(Fixture):
    def doctor(self, background=None, encoders=None, trash=([], 0, True), effects=None, **volume):
        values = dict(count_chrome_code_sign_clones=0, chrome_framework_versions=["1"], spotlight_status="enabled",
                      network_store_tweak="off", render_temp_load=(0, []), software_encoders=encoders, recent_trash_files=trash,
                      accessibility_effects=effects or {"reduce_transparency": None},
                      chrome_local_state={"background": background, "profiles": {}})
        for name, value in values.items():
            self.patch(agent_tools, name, return_value=value)
        base = dict(path="/", other_volumes=[], local_snapshots=[], used_pct=10, avail_bytes=100 * GIB)
        return {r["id"]: r for r in agent_tools.run_root_cause_doctor({**base, **volume}, [])}

    def test_update_is_ordered_behind_space(self):
        pending = dict(msu_prepare_update_snapshots=["com.apple.os.update-MSUPrepareUpdate"])
        row = self.doctor(avail_bytes=45 * GIB, **pending)["fix_macos_pending_update"]
        self.assertEqual((row["action_type"], row["target_label"]), ("open_settings", "打开软件更新"))
        for avail in (45 * GIB - 1, 0):
            row = self.doctor(avail_bytes=avail, **pending)["fix_macos_pending_update"]
            self.assertEqual((row["severity"], row["action_type"], row["fix_id"], row["target_label"]), ("high", "info", "", ""))
            self.assertEqual(len(row["steps"]), 3)
            places = [row["detail"].index(t) for t in ("① 先清出 ≥50 GiB", "② 再重启完成系统更新", "③ 重启后复检 mdutil -s /")]
            self.assertEqual(places, sorted(places))
            self.assertIn("暂不要重启", row["title"])

    def test_chrome_background_and_nicknames(self):
        self.assertNotIn("info_chrome_background", {**self.doctor(background=False), **self.doctor(background=None)})
        row = self.doctor(background=True)["info_chrome_background"]
        self.assertEqual(row["action_type"], "info")
        self.assertIn("IndexedDB", row["detail"])
        state = self.put(self.home / "Local State", data=json.dumps({
            "background_mode": {"enabled": True}, "profile": {"info_cache": {
                "Default": {"name": "工作号", "user_name": "x@y.com"}, "Profile 1": {"name": "someone@mail.com"},
                "../x": {"name": "bad"}, "Profile 2": {"name": 7}}}}).encode())
        read = agent_tools.__dict__["chrome_local_state"]
        self.stack.close()  # Use the real reader again.
        read = agent_tools.chrome_local_state
        self.assertEqual(read(state), {"background": True, "profiles": {"Default": "工作号", "Profile 1": "s***"}})
        for data in (b"{", b"[]", b'{"profile":{"info_cache":[]},"background_mode":7}'):
            state.write_bytes(data)
            self.assertEqual(read(state), {"background": None, "profiles": {}})
        self.assertEqual(read(self.home / "none"), {"background": None, "profiles": {}})

    def test_render_doctor(self):
        none = dict(jobs=2, software=0, ram_bytes=16 * GIB)
        for calm in (None, none, dict(none, jobs=3, ram_bytes=64 * GIB)):
            self.assertNotIn("info_render_encoder", self.doctor(encoders=calm))
        for busy in (dict(none, software=1), dict(none, jobs=3)):
            row = self.doctor(encoders=busy)["info_render_encoder"]
            for text in ("h264_videotoolbox -q:v 78", "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
                         "libx264 -crf 16", "mkdtemp", "后台降级"):
                self.assertIn(text, row["detail"])
            self.assertNotRegex(row["detail"], r"(?i)\bkill")
            self.assertEqual(row["action_type"], "info")

    def test_window_effects_are_reported_and_never_written(self):
        self.assertNotIn("info_window_effects", self.doctor())
        self.assertNotIn("info_window_effects", self.doctor(effects=dict(reduce_transparency=None, reduce_motion=True)))
        for clear, motion in ((False, False), (True, False), (False, True)):
            row = self.doctor(effects=dict(reduce_transparency=clear, reduce_motion=motion))["info_window_effects"]
            self.assertIn(f"减少透明度{'已开启' if clear else '未开启'}，减弱动态效果{'已开启' if motion else '未开启'}", row["title"])
            self.assertEqual((row["severity"], row["action_type"], row["fix_id"]), ("low", "open_settings", "accessibility_effects"))
            self.assertIn("不代为修改", row["detail"])
        row = self.doctor(effects=dict(reduce_transparency=True, reduce_motion=True))["info_window_effects"]
        self.assertEqual((row["severity"], row["action_type"], row["fix_id"]), ("info", "info", ""))
        self.assertIn("无需处理", row["detail"])
        # There is no fix behind it, so the executor has nothing to apply.
        self.assertFalse(executor.cmd_apply_fix("accessibility_effects", "/")["ok"])

    def test_window_effects_reader(self):
        self.stack.close()
        calls, domains = [], {}

        def run(argv, **_):
            calls.append(argv)
            data = domains.get(argv[2])
            return SimpleNamespace(returncode=data is None, stdout=data or b"")
        none = dict(reduce_transparency=None, reduce_motion=None)
        own, mirror = "com.apple.universalaccess", "com.apple.Accessibility"
        with patch.object(agent_tools.subprocess, "run", side_effect=run):
            self.assertEqual(agent_tools.accessibility_effects(), none)
            domains[mirror] = plistlib.dumps({"EnhancedBackgroundContrastEnabled": 1, "ReduceMotionEnabled": 0})
            self.assertEqual(agent_tools.accessibility_effects(), dict(reduce_transparency=True, reduce_motion=False))
            domains[own] = plistlib.dumps({"reduceTransparency": False, "reduceMotion": True})
            self.assertEqual(agent_tools.accessibility_effects(), dict(reduce_transparency=False, reduce_motion=True))
            for bad in (b"junk", plistlib.dumps(["x"]), plistlib.dumps({"reduceTransparency": "yes", "reduceMotion": 7})):
                domains.update({own: bad, mirror: b""})
                self.assertEqual(agent_tools.accessibility_effects(), none)
        self.assertEqual({a[1] for a in calls}, {"export"})
        with patch.object(agent_tools.subprocess, "run", side_effect=subprocess.TimeoutExpired("defaults", 3)):
            self.assertEqual(agent_tools.accessibility_effects(), none)

    def test_encoder_probe_keeps_counts_only(self):
        rows = [(1, "/opt/bin/ffmpeg", "ffmpeg -i CLIENT.mov -c:v libx264 a"), (2, "/opt/bin/ffmpeg", "ffmpeg -c:v h264_videotoolbox"),
                (3, "/bin/zsh", "zsh -c ffmpeg libx265"), (4, "/opt/bin/ffmpeg-7", "x -c:v libx265")]
        with patch.object(targeted, "processes", return_value=rows), patch.object(agent_tools, "_sysctl", side_effect=(1, 16 * GIB)):
            self.assertEqual(agent_tools.software_encoders(), dict(jobs=3, software=2, ram_bytes=16 * GIB))
        with patch.object(agent_tools, "_sysctl", return_value=0):
            self.assertIsNone(agent_tools.software_encoders())

    def test_trash_names_recent_work(self):
        trash = self.home / ".Trash"
        for name, size in (("big.mov", 9000), ("job/mid.prproj", 5000), ("small.py", 100), ("tiny.wav", 10), ("old.txt", 9999)):
            self.put(trash / name, size=size)
        self.assertEqual(agent_tools.recent_trash_files(trash), (["big.mov", "mid.prproj", "small.py"], 4, True))
        with patch.object(agent_tools.time, "time", return_value=time.time() + 73 * HOUR):
            self.assertEqual(agent_tools.recent_trash_files(trash), ([], 0, True))
        self.assertFalse(agent_tools.recent_trash_files(self.home / "missing")[2])
        row = self.doctor(trash=(["big.mov", "a.py"], 5, True), trash_bytes=2_000_000_000, trash_human="2 GB")["fix_empty_trash"]
        for text in ("5 个", "72 小时", "big.mov", "a.py"):
            self.assertIn(text, row["detail"])


class ReclaimGap(Fixture):
    def gap(self, expected, gained, snaps=(), **kwargs):
        with patch.object(agent_tools, "list_local_snapshots", return_value=list(snaps)):
            return agent_tools.diagnose_reclaim_gap(expected, 10**12, 10**12 + gained, **kwargs)

    def test_statuses(self):
        self.assertIn("清空废纸篓后才释放物理空间", self.gap(10**9, 0, trashed=True)["message"])
        self.assertEqual(self.gap(10**9, 4 * 10**8)["status"], "ok")
        self.assertEqual(self.gap(0, 5)["status"], "unknown")
        gap = self.gap(10**9, 4 * 10**8 - 1, snaps=["com.apple.TimeMachine.a.local", "com.apple.os.update-" + "A" * 64])
        self.assertEqual((gap["status"], gap["snapshots"], gap["next_step"]), ("gap", 1, "diag-bundle"))
        self.assertIn("时间机器", gap["message"])
        self.assertIn("诊断包", gap["message"])
        gap = self.gap(10**9, -5 * 10**8, shared_bytes=7 * 10**8)
        self.assertEqual((gap["status"], gap["reclaimable_bytes"]), ("gap", 3 * 10**8))
        self.assertIn("预计释放 300 MB（已扣除 700 MB APFS 共享块）", gap["message"])
        self.assertIn("减少 500 MB", gap["message"])
        self.assertIn("未发现时间机器快照", self.gap(10**9, 0)["message"])
        with patch.object(agent_tools, "list_local_snapshots", side_effect=OSError("x")):
            self.assertEqual(agent_tools.diagnose_reclaim_gap(10**9, 5, 5)["status"], "gap")

    def test_shared_blocks_are_no_gap(self):
        """Clones were never going to release their blocks, so nothing is missing."""
        for expected, shared, gained, status in ((10**9, 9 * 10**8, 4 * 10**7, "ok"), (10**9, 9 * 10**8, 3 * 10**7, "gap"),
                                                 (10**9, 10**9, 0, "ok"), (10**9, 10**9, -10**7, "ok"),
                                                 (10**9, 2 * 10**9, 0, "ok"), (10**9, 0, 3 * 10**8, "gap")):
            with self.subTest(shared=shared, gained=gained):
                gap = self.gap(expected, gained, shared_bytes=shared)
                self.assertEqual((gap["status"], gap["expected_bytes"], gap["shared_bytes"]), (status, expected, shared))
        self.assertIn("1.00 GB 与其他文件共享", self.gap(10**9, 0, shared_bytes=10**9)["message"])

    def test_private_bytes_links_and_incomplete_answers(self):
        folder = self.home / "Movies/links"
        first = self.put(folder / "a.bin", data=os.urandom(1 << 20))
        size = first.stat().st_blocks * 512
        os.link(first, folder / "b.bin")
        self.assertEqual(agent_tools.private_bytes(str(folder)), (size, True))
        outside = self.home / "Movies/outside.bin"
        os.link(first, outside)
        self.assertEqual(agent_tools.private_bytes(str(folder)), (0, True))  # The outer name keeps the blocks.
        outside.unlink()
        other = self.put(folder / "locked/c.bin").parent
        other.chmod(0)
        self.addCleanup(other.chmod, 0o700)
        self.assertIs(agent_tools.private_bytes(str(folder))[1], False)
        other.chmod(0o700)
        self.assertIs(agent_tools.private_bytes(str(folder / "gone.bin"))[1], False)

        def short(path, wanted, buf, size, options):
            buf[0:4] = (4).to_bytes(4, sys.byteorder)  # Success, but the attribute was not filled in.
            return 0
        with patch.object(agent_tools.ctypes, "CDLL", return_value=SimpleNamespace(getattrlist=short)):
            self.assertEqual(agent_tools.private_bytes(str(self.put(self.home / "Movies/one.bin"))), (0, False))

    def test_private_bytes_sees_clones(self):
        a = self.put(self.home / "Movies/c/a.bin", data=os.urandom(1 << 20))
        self.assertEqual(agent_tools.private_bytes(str(a)), (a.stat().st_blocks * 512, True))
        clone = ctypes.CDLL(None, use_errno=True).clonefile
        if clone(os.fsencode(a), os.fsencode(a.with_name("b.bin")), 0) != 0:
            self.skipTest("no clonefile on this volume")
        os.sync()
        total, complete = agent_tools.private_bytes(str(a.parent))
        self.assertTrue(complete)
        self.assertLess(total, 1 << 20)

    def test_trash_reports_and_history_follows_up(self):
        clip = self.put(self.home / "Movies/job/render_tmp/overlay_a_rgba.mov", size=2_000_000)
        result = executor.cmd_trash_targeted(targeted.RENDER, str(clip), identity(clip))
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["reclaim"]["status"], "trashed")
        self.assertIn("清空废纸篓后才释放物理空间", result["message"])
        row, = json.loads((self.cache / "offload_ledger.json").read_text())
        self.assertIsInstance(row["avail_after"], int)
        self.assertIn("清空废纸篓后才释放物理空间", cockpit.history(False)[0]["detail"])
        Path(result["trash_path"]).unlink()
        free = SimpleNamespace(free=row["avail_after"])
        with patch.object(cockpit.shutil, "disk_usage", return_value=free), \
                patch.object(agent_tools, "list_local_snapshots", return_value=["com.apple.TimeMachine.a.local"]):
            detail = cockpit.history(False)[0]["detail"]
            self.assertIn("实际只增加 0 B", detail)
            self.assertIn("1 个时间机器本地快照", detail)
            with patch.object(cockpit.time, "time", return_value=time.time() + 2 * DAY):
                self.assertNotIn("实际只增加", cockpit.history(False)[0]["detail"])

    def test_commands_compare_with_what_the_tool_claims(self):
        for text, size in (("==> This operation has freed approximately 1.2GB of disk space.", 1_200_000_000),
                           ("Removed 12 files (3.0GiB)", 3 << 30), ("Files removed: 9 (5.6 MB)", 5_600_000), ("done", 0)):
            self.assertEqual(executor._claimed_bytes(text), size)
        name = next(iter(executor.SAFE_COMMANDS))
        spec = dict(argv=["/usr/bin/true"], display="x")
        done = subprocess.CompletedProcess([], 0, "freed approximately 1.2GB", "")
        with patch.dict(executor.SAFE_COMMANDS, {name: spec}), patch.object(executor, "_run_tracked", return_value=done), \
                patch.object(executor.shutil, "disk_usage", return_value=SimpleNamespace(free=5)), \
                patch.object(executor.time, "sleep"), patch.object(agent_tools, "list_local_snapshots", return_value=[]):
            result = executor.cmd_run_whitelisted(name)
            self.assertEqual((result["ok"], result["reclaim"]["status"]), (True, "gap"))
            self.assertIn("预计释放 1.20 GB", result["message"])
            done.stdout = "done"
            self.assertNotIn("message", executor.cmd_run_whitelisted(name))
            self.assertEqual(executor.cmd_run_whitelisted(name, 10**9)["reclaim"]["status"], "gap")

    def test_safe_commands_hardening_and_preflight_trash(self):
        # 1. xcode_sim_unavailable checks xcode-select -p and <dev_dir>/usr/bin/simctl before calling xcrun.
        calls = []

        def fake_run_absent(argv, **kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 2, "", "xcode-select: error")

        # Nothing below may reach the real tools of this Mac.
        tracked = self.patch(executor, "_run_tracked", side_effect=AssertionError("command must not run"))
        with patch.object(executor.subprocess, "run", side_effect=fake_run_absent):
            res = executor.cmd_run_whitelisted("xcode_sim_unavailable")
        self.assertFalse(res["ok"])
        self.assertEqual(calls, [["/usr/bin/xcode-select", "-p"]])

        calls.clear()
        clt_dir = self.home / "FakeCLT"
        clt_dir.mkdir()
        with patch.object(executor.subprocess, "run", side_effect=lambda argv, **kw: calls.append(argv) or
                          subprocess.CompletedProcess(argv, 0, str(clt_dir) + "\n", "")):
            res = executor.cmd_run_whitelisted("xcode_sim_unavailable")
        self.assertFalse(res["ok"])
        self.assertIn("simctl", res["error"])
        self.assertEqual(calls, [["/usr/bin/xcode-select", "-p"]])

        # When <dev_dir>/usr/bin/simctl exists, xcrun runs.
        calls.clear()
        simctl = clt_dir / "usr/bin/simctl"
        simctl.parent.mkdir(parents=True)
        simctl.write_text("#!/bin/sh\n")
        tracked.side_effect = lambda argv, **kw: calls.append(argv) or subprocess.CompletedProcess(argv, 0, "done", "")
        with patch.object(executor.subprocess, "run", side_effect=lambda argv, **kw: calls.append(argv) or
                          subprocess.CompletedProcess(argv, 0, str(clt_dir) + "\n", "")):
            res = executor.cmd_run_whitelisted("xcode_sim_unavailable")
        self.assertTrue(res["ok"], res)
        self.assertEqual(calls[1][:2], ["/usr/bin/xcrun", "simctl"])
        tracked.side_effect = AssertionError("command must not run")

        # 2. brew / uv resolution ignores untrusted PATH entries.
        decoy_bin = self.home / "evil_bin"
        decoy_bin.mkdir()
        for tool in ("brew", "uv"):
            p = decoy_bin / tool
            p.write_text("#!/bin/sh\nexit 0\n")
            p.chmod(0o700)
        with patch.dict(os.environ, {"PATH": str(decoy_bin)}), \
                patch.object(executor.os.path, "isfile", side_effect=lambda x: str(x).startswith(str(decoy_bin))):
            self.assertIsNone(executor._resolve_trusted_executable("brew"))
            self.assertIsNone(executor._resolve_trusted_executable("uv"))

        # 3. tm_thin_snapshots uses urgency "1" and pre-checks TCC.db FDA before running tmutil.
        self.assertEqual(executor.SAFE_COMMANDS["tm_thin_snapshots"]["argv"][-1], "1")
        with patch.object(executor.os, "open", side_effect=PermissionError(1, "Operation not permitted")), \
                patch.object(executor.subprocess, "run", side_effect=AssertionError("tmutil must not run without FDA")):
            res = executor.cmd_run_whitelisted("tm_thin_snapshots")
        self.assertFalse(res["ok"])
        self.assertIn("完全磁盘访问权限", res["error"])

        # 4. preflight_trash gates require_native_idle on helper_path("mp_locks"), not mp_transfer.
        pkg = self.put(self.home / "Library/Caches/com.lemon.lvpro/old.dmg", age=10 * DAY)
        seen_helpers = []

        def fake_helper(name):
            seen_helpers.append(name)
            return "/fake/mp_locks" if name == "mp_locks" else None

        with patch.object(executor, "collect_safety_context", return_value=EMPTY), \
                patch.object(executor, "evaluate_safety", return_value=SAFE), \
                patch.object(executor, "check_file"), \
                patch.object(executor, "helper_path", side_effect=fake_helper), \
                patch.object(executor, "require_native_idle") as native_idle:
            res = executor.preflight_trash(str(pkg), identity(pkg))
        self.assertTrue(res["ok"], res)
        self.assertEqual(seen_helpers, ["mp_locks"])
        native_idle.assert_called_once_with(pkg)

        # 5. FORBIDDEN_OFFLOAD_PREFIXES rejects APFS case-insensitive matches.
        ssh_dir = self.home / ".SSH"
        ssh_dir.mkdir()
        secret = self.put(ssh_dir / "id_rsa")
        with patch.object(executor, "FORBIDDEN_OFFLOAD_PREFIXES", (str(self.home / ".ssh"),)):
            out = executor.cmd_offload(str(secret), "/Volumes/Dest", "trash", False, identity(secret))
        self.assertFalse(out["ok"])
        self.assertIn("核心目录", out["error"])


class Sharing(Fixture):
    def setUp(self):
        super().setUp()
        self.hub = self.home / ".cache/huggingface/hub"

    def repo(self, name, links):
        repo = self.hub / name
        snap = repo / "snapshots/rev"
        snap.mkdir(parents=True)
        for link, blob in links.items():
            (snap / link).symlink_to(blob)
        return repo

    def test_both_directions_and_hard_links(self):
        blob = self.put(self.hub / "models--org--Voice-bf16/blobs/aa", size=9000)
        host = self.repo("models--org--Voice-bf16", {"own.bin": "../../blobs/aa"})
        user = self.repo("models--org--Voice-4bit", {"shared.bin": os.path.relpath(blob, self.hub / "a/snapshots/rev")})
        own = targeted.inspect_symlink_sharing(str(host), str(self.hub))
        self.assertIs(own["is_shared_blob_host"], True)
        self.assertEqual((own["links_in"], own["links_out"], own["complete"]), (1, 0, True))
        self.assertEqual(own["linked_from"], ["models--org--Voice-4bit/snapshots/rev/shared.bin"])
        other = targeted.inspect_symlink_sharing(str(user), str(self.hub))
        self.assertEqual((other["is_shared_blob_host"], other["links_out"]), (False, 1))
        self.assertEqual(own["hardlinked_files"], 0)
        os.link(blob, self.home / "Movies/outside.bin")
        os.link(blob, blob.with_name("bb"))
        linked = targeted.inspect_symlink_sharing(str(host), str(self.hub))
        self.assertEqual((linked["hardlinked_files"], linked["hardlinked_bytes"]), (1, blob.stat().st_blocks * 512))
        self.index()
        with patch.object(targeted, "code_roots", lambda: []):
            row, = self.view(targeted.MODELS)["rows"]
        self.assertEqual((row["is_shared_blob_host"], row["can_trash"], row["tier"]), (True, False, "review"))
        for text in ("共享数据宿主", "硬链接", "依赖其他目录"):
            self.assertIn(text, row["title"] + row["detail"])


class CodeRefs(Fixture):
    KEY = "sk-live-DONOTLEAK"

    def setUp(self):
        super().setUp()
        self.code = self.home / "code"
        self.put(self.code / "app/main.py", data=f"import x\nkey='{self.KEY}'; load('Voice-1.7B-4bit')\n".encode())

    def refs(self, words=("voice-1.7b-4bit",), **kwargs):
        return targeted.check_code_refs(list(words), [str(self.code)], **kwargs)

    def test_only_place_and_keyword_are_returned(self):
        for folder in ("node_modules", ".venv", ".git", "build", "__pycache__"):
            self.put(self.code / folder / "x.py", data=b"Voice-1.7B-4bit")
        self.put(self.code / ".env", data=b"Voice-1.7B-4bit")
        self.put(self.code / "notes.bin", data=b"Voice-1.7B-4bit")
        (self.code / "loop").symlink_to(self.code)
        found = self.refs()
        self.assertEqual(found.hits, [("code/app/main.py", 2, "voice-1.7b-4bit")])
        self.assertTrue(found.complete)
        self.assertNotIn("DONOTLEAK", repr(found))
        self.assertEqual(self.refs(["ab", ""]).hits, [])
        self.assertFalse(self.refs(timeout_sec=-1).complete)

    def test_spellings_that_differ_in_case_are_all_reported(self):
        self.put(self.code / "b.py", data=b"VOICE-1.7b-4BIT")
        found = self.refs(("Voice-1.7B-4bit", "voice-1.7b-4bit"))
        self.assertEqual({h[2] for h in found.hits}, {"Voice-1.7B-4bit", "voice-1.7b-4bit"})
        self.assertEqual(len(found.hits), 4)

    def test_a_common_word_cannot_starve_the_others(self):
        for i in range(30):
            self.put(self.code / f"a{i:02d}.py", data=b"common-model")
        self.put(self.code / "z/z/rare.py", data=b"rare-model")
        found = self.refs(("common-model", "rare-model", "absent-model"), limit=5)
        self.assertEqual(sum(h[2] == "common-model" for h in found.hits), 5)
        self.assertEqual([h[0] for h in found.hits if h[2] == "rare-model"], ["code/z/z/rare.py"])
        self.assertTrue(found.complete)  # So absent-model really is mentioned nowhere.

    def test_build_output_and_dependencies_are_skipped(self):
        for folder in ("target", "Pods", "DerivedData", ".next", ".cargo", "Target"):
            self.put(self.code / folder / "x.json", data=b"Voice-1.7B-4bit")
        self.assertEqual([h[0] for h in self.refs().hits], ["code/app/main.py"])

    def test_exact_words(self):
        for i, (text, hit) in enumerate((("'phi3'", True), ("run phi3\n", True), ("ollama/phi3", True), ("phi3: x", True),
                                         ("use phi3.", True), ("phi3:mini", False), ("phi3.5", False), ("phi3-mini", False),
                                         ("my_phi3", False), ("phi3/x", False), ("phi3:mini or phi3", True))):
            self.put(self.code / f"w{i}/t.py", data=text.encode())
            found = self.refs(["phi3"], exact={"phi3"})
            self.assertEqual(any(h[0] == f"code/w{i}/t.py" for h in found.hits), hit, text)

    def test_files_still_in_icloud_are_never_opened(self):
        self.assertEqual(targeted.SF_DATALESS, 0x40000000)  # <sys/stat.h>
        self.assertEqual(targeted._ICLOUD_FLAGS, 0x41000000)
        # Only root can set the real flag, so a user flag on real files takes its place.
        away = self.put(self.code / "app/away.py", data=b"Voice-1.7B-4bit")
        folder = self.put(self.code / "cloud/in.py", data=b"Voice-1.7B-4bit").parent
        for path in (away, folder):
            os.chflags(path, stat.UF_HIDDEN)
        opened, real = [], os.open
        with patch.object(targeted, "_ICLOUD_FLAGS", stat.UF_HIDDEN), \
                patch.object(targeted.os, "open", side_effect=lambda p, *a, **k: opened.append(str(p)) or real(p, *a, **k)), \
                patch.object(targeted.os, "scandir", wraps=os.scandir) as listed:
            found = self.refs()
        self.assertEqual([h[0] for h in found.hits], ["code/app/main.py"])
        self.assertFalse(found.complete)
        self.assertEqual(opened, [str(self.code / "app/main.py")])
        self.assertNotIn(str(folder), [c.args[0] for c in listed.call_args_list])

    def test_model_view_shows_the_count(self):
        hub = self.home / ".cache/huggingface/hub"
        for name in ("models--org--Voice-1.7B-bf16", "models--org--Voice-1.7B-4bit", "models--org--Quiet-8bit", "models--org--Quiet-fp16"):
            self.put(hub / name / "blobs/aa", size=9000)
        self.index()
        with patch.object(targeted, "code_roots", lambda: [str(self.code)]):
            rows = self.view(targeted.MODELS)["rows"]
        by = {"Voice" if "voice" in r["title"].casefold() else "Quiet": r for r in rows}
        self.assertIn("代码活跃引用", by["Voice"]["title"])
        self.assertIn("main.py:2", by["Voice"]["detail"])
        self.assertIn("代码命中 0 处", by["Quiet"]["detail"])
        for row in rows:
            self.assertEqual((row["tier"], row["eligible"], row["can_trash"]), ("review", False, False))
        self.assertNotIn("DONOTLEAK", json.dumps(rows))


class StaleProjects(Guarded):
    def fill(self, base, names, age=22 * DAY):
        for name in names:
            self.put(base / name, age=age)
        for folder, dirs, _ in os.walk(base, topdown=False):
            self.age(folder, age)
        return base

    def test_jianying_previews_after_21_idle_days(self):
        draft = self.fill(self.home / DRAFTS / "旧草稿", (
            "draft_info.json", "Resources/combination/a.mp4", "Resources/proxy/b.mp4", "Resources/audioAlg/c.wav", "materials/d.mp4"))
        live = self.fill(self.home / DRAFTS / "新草稿", ("draft_info.json", "Resources/combination/a.mp4"))
        self.age(live / "draft_info.json", 20 * DAY)
        self.index()
        rows = self.listed(targeted.DEEP)
        good = {str(draft / "Resources/combination"), str(draft / "Resources/proxy")}
        self.assertEqual({p for p, r in rows.items() if r["eligible"]}, good)
        self.refused(targeted.DEEP, live / "Resources/combination", "21 天")
        for path in (draft, draft / "draft_info.json", draft / "Resources", draft / "Resources/audioAlg", draft / "materials"):
            self.refused(targeted.DEEP, path, "白名单")
        timeline = self.put(draft / "Resources/proxy/sub/any.json", age=30 * DAY)
        self.refused(targeted.DEEP, draft / "Resources/proxy", "时间线")
        timeline.unlink()
        self.age(draft / "Resources/proxy", 22 * DAY)
        self.rows.append((7, "/Applications/VideoFusion-macOS.app/Contents/MacOS/VideoFusion-macOS", "x"))
        self.refused(targeted.DEEP, draft / "Resources/combination", "请先退出")

    def test_final_cut_render_and_proxy(self):
        library = self.fill(self.home / "Movies/旧.fcpbundle", (
            "CurrentVersion.flexolibrary", "E/CurrentVersion.fcpevent", "E/P/Render Files/r.mov", "E/Render Files/s.mov",
            "E/Transcoded Media/Proxy Media/p.mov", "E/Transcoded Media/High Quality Media/h.mov", "E/Original Media/o.mov"))
        self.index()
        rows = self.listed(targeted.DEEP)
        self.assertEqual({p for p, r in rows.items() if r["eligible"]}, {
            str(library / n) for n in ("E/P/Render Files", "E/Render Files", "E/Transcoded Media/Proxy Media")})
        for name in ("", "E", "E/Original Media", "E/Transcoded Media", "E/Transcoded Media/High Quality Media"):
            self.refused(targeted.DEEP, library / name if name else library, "白名单")
        self.rows.append((7, "/Applications/Final Cut Pro.app/Contents/MacOS/Final Cut Pro", "x"))
        self.refused(targeted.DEEP, library / "E/Render Files", "请先退出")
        self.rows.pop()
        self.age(library / "E/CurrentVersion.fcpevent", DAY)
        self.refused(targeted.DEEP, library / "E/Render Files", "21 天")

    def test_open_handles_block(self):
        draft = self.fill(self.home / DRAFTS / "d", ("draft_info.json", "Resources/proxy/b.mp4"))
        path = draft / "Resources/proxy"
        self.assertTrue(targeted.inspect(targeted.DEEP, str(path)))
        self.idle.side_effect = ValueError("仍被占用")
        result = executor.cmd_trash_targeted(targeted.DEEP, str(path), identity(path))
        self.assertFalse(result["ok"])
        self.assertIn("占用", result["error"])
        self.assertTrue(path.is_dir())

    def test_generic_temp_folder_with_real_work_is_read_only(self):
        for name in ("scratch", "tmp", "temp"):
            with self.subTest(name):
                top = self.home / "Movies" / f"job-{name}" / name
                self.policy["render_temp_dirs"] = (str(top),)  # Being configured proves nothing about the content.
                clip = self.put(top / "a/overlay_x_rgba.mov")
                self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
                for other, kwargs in (("b/cut.prproj", dict(age=13 * DAY)), ("b/take.mov", dict(age=13 * DAY))):
                    work = self.put(top / other, **kwargs)
                    self.refused(targeted.RENDER, clip, "工作目录")
                    self.age(work, 15 * DAY)
                    self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
                with patch.object(targeted, "_WORK_BYTES", 4095):
                    self.refused(targeted.RENDER, clip, "工作目录")
                self.put(top / "b/log.txt", age=HOUR)  # Anything else does not count.
                self.assertTrue(targeted.inspect(targeted.RENDER, str(clip)))
        self.put(self.home / "Movies/job-tmp/tmp/b/cut.prproj", age=DAY)
        self.index()
        rows = self.listed(targeted.RENDER)
        row = rows[str(self.home / "Movies/job-tmp/tmp/a/overlay_x_rgba.mov")]
        self.assertEqual((row["eligible"], row["can_trash"]), (False, False))

    def test_recent_master_is_locked(self):
        self.policy["render_artifact_globs"] = (*self.policy["render_artifact_globs"], "*full_rgba*.mov")
        folder = self.home / "Movies/job/render_tmp"
        master = self.put(folder / "overlay_FULL_rgba_v2.mov", age=30 * DAY)
        # The old mtime was set just now, so ctime is fresh.
        self.refused(targeted.RENDER, master, "母层")
        with patch.object(scan_safety, "MEDIA_DIRS", (folder,)), self.assertRaisesRegex(ValueError, "母层"):
            scan_safety.check_file(str(master), identity(master), "move_external", SAFE)
        with patch.object(scan_safety, "DATA_ROOTS", (self.home,)), self.assertRaisesRegex(ValueError, "母层"):
            scan_safety.check_dir_offload(str(folder.parent), identity(folder.parent), SAFE,
                                          reviewed=True, partial=False)
        chunks = self.home / "Movies/job/overlay_chunks"
        self.put(chunks / "1.mov")
        self.assertTrue(targeted.inspect(targeted.RENDER, str(chunks)))
        late = time.time() + 73 * HOUR
        self.assertTrue(targeted.inspect(targeted.RENDER, str(master), now=late))
        st = SimpleNamespace(st_mtime=0, st_ctime=1000)
        self.assertEqual([scan_safety.recent_master(n, st, 1000 + h * HOUR) for n, h in (
            ("a_full_rgba.mov", 72), ("a_full_rgba.mov", 73), ("a_rgba.mov", 1), ("a_full_rgba.mp4", 1))], [True, False, False, False])


class Sqlite(Fixture):
    def test_two_remedies(self):
        advice = agent_tools._sqlite_advice
        vacuum = advice(100_000, 60_000, 4096, 0)
        self.assertEqual((vacuum["kind"], vacuum["requires_idle"]), ("vacuum", True))
        wal = advice(100_000, 0, 4096, 100_000_000)
        self.assertEqual((wal["kind"], wal["command"]), ("wal_checkpoint", "PRAGMA wal_checkpoint(TRUNCATE);"))
        for card in (vacuum, wal):
            self.assertIn("pgrep", card["detail"])
        self.assertIsNone(advice(100_000, 10, 4096, 99_999_999))

    def test_live_wal_is_never_opened(self):
        db = self.home / "live.sqlite"
        with closing(sqlite3.connect(db)) as con:
            con.execute("PRAGMA journal_mode=WAL")
            con.execute("CREATE TABLE t(x)")
            con.execute("INSERT INTO t VALUES(zeroblob(200000))")
            con.commit()
            before = {p.name: p.stat().st_mtime_ns for p in self.home.glob("live.sqlite*")}
            with patch.object(agent_tools, "WAL_LARGE_BYTES", 100_000), \
                    patch.object(agent_tools.sqlite3, "connect", side_effect=AssertionError("opened")):
                result = agent_tools.tool_probe_artifact(str(db))
            self.assertEqual((result["kind"], result["maintenance"]["kind"]), ("sqlite_active_wal", "wal_checkpoint"))
            self.assertEqual({p.name: p.stat().st_mtime_ns for p in self.home.glob("live.sqlite*")}, before)
            facts, text = scan._project_probe("probe_artifact", result)
            self.assertIn("PRAGMA" if "PRAGMA" in text else "检查点", text)
            self.assertIn("pgrep", text)

    def test_free_pages_open_read_only(self):
        db = self.home / "idle.db"
        with closing(sqlite3.connect(db)) as con, con:
            con.execute("CREATE TABLE t(x)")
            con.execute("INSERT INTO t VALUES(zeroblob(900000))")
            con.execute("DELETE FROM t")
        uris, real = [], sqlite3.connect
        with patch.object(agent_tools, "VACUUM_MIN_BYTES", 100_000), \
                patch.object(agent_tools.sqlite3, "connect", side_effect=lambda u, **k: uris.append(u) or real(u, **k)):
            result = agent_tools.tool_probe_artifact(str(db))
        self.assertEqual(result["maintenance"]["kind"], "vacuum")
        self.assertTrue(uris and all("?mode=ro" in u for u in uris))
        self.assertIn("VACUUM", scan._project_probe("probe_artifact", result)[1])


class ChromeRows(Fixture):
    def test_nickname_reaches_the_view(self):
        self.patch(cockpit, "chrome_local_state", lambda: {"background": None, "profiles": {"Profile 1": "素材号"}})
        base = self.home / "Library/Application Support/Google/Chrome/Profile 1"
        self.put(base / "Service Worker/CacheStorage/x")
        self.put(self.home / "Library/Caches/Google/Chrome/Profile 1/Cache/x")
        self.index()
        view = self.view(targeted.DEEP)
        self.assertIn("素材号", json.dumps(view["rows"], ensure_ascii=False))
        self.assertIn("飞书", view["notice"])


HELPERS = Path(os.environ.get("MP_TEST_HELPERS") or ROOT / "build/v2/MacPulse.app/Contents/Helpers")


class Blockers(Fixture):
    """Real handles, held by child processes that end with this test."""

    def setUp(self):
        super().setUp()
        self.patch(executor, "targeted_cleanup", targeted)
        self.children = []
        self.addCleanup(lambda: [self.end(c) for c in list(self.children)])

    def end(self, child):
        self.children.remove(child)
        child.stdin.close()
        child.wait(timeout=10)
        child.stdout.close()

    def hold(self, path, app=None):
        """python3 sits inside a bundle of its own in most installations, so use a copied plain tool."""
        exe = Path(app or self.home / "tools") / ("Contents/MacOS/holder" if app else "holder")
        if not exe.exists():
            exe.parent.mkdir(parents=True)
            subprocess.run(["clang", "-x", "c", "-", "-o", str(exe)], check=True, input=(
                b"#include <fcntl.h>\n#include <unistd.h>\nint main(int n,char**v){char c;int d=open(v[1],O_RDONLY);"
                b"if(n<2||d<0)return 1;write(1,\"r\",1);while(read(0,&c,1)>0){}return 0;}"))
        child = subprocess.Popen([str(exe), str(path)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.children.append(child)
        self.assertEqual(child.stdout.read(1), b"r")
        return child

    def ask(self, path, kind=""):
        with patch.object(scan_safety, "helper_path", return_value=str(HELPERS / "mp_locks")):
            return executor.cmd_blockers(str(path), kind)

    def test_outer_app(self):
        for exe, app in (("/Applications/A.app/Contents/MacOS/A", "/Applications/A.app"),
                         ("/Applications/A.app/Contents/Frameworks/A Helper.app/Contents/MacOS/H", "/Applications/A.app"),
                         ("/Applications/Suite/B.APP/Contents/MacOS/B", "/Applications/Suite/B.APP"),
                         ("/usr/bin/tail", None), ("/Applications/A.app", None), ("A.app/Contents/MacOS/A", None),
                         ("/tmp/.app/x", None), ("", None), ("ffmpeg", None)):
            self.assertEqual(scan_safety.outer_app(exe), app, exe)

    def test_real_holders_are_attributed_to_their_application(self):
        film = self.put(self.home / "Movies/夹/film.mov")
        free = self.ask(film)
        self.assertEqual({k: free[k] for k in ("ok", "complete", "apps", "others")}, dict(ok=True, complete=True, apps=[], others=[]))
        app = self.home / "Applications/Editor.app"
        child = self.hold(film, app)
        for target in (film, film.parent):
            report = self.ask(target)
            self.assertEqual((report["complete"], report["apps"], report["others"]), (True, [str(app)], []))
        link = self.apps / "Linked Editor.app"
        link.symlink_to(app)
        self.rows.append((99, f"{link}/Contents/MacOS/holder", f"holder {film}"))
        self.assertEqual(self.ask(film)["apps"], [str(app)])
        self.rows.pop()
        tool = self.hold(film)
        self.assertEqual(self.ask(film)["others"], ["holder"])
        self.end(tool)
        self.end(child)
        self.assertEqual((self.ask(film)["apps"], self.ask(film)["others"]), ([], []))

    def test_hosts_and_updaters_count_without_an_open_file(self):
        chrome = "/Applications/Fixture/Google Chrome.app"
        helper = f"{chrome}/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        cache = self.home / "Library/Caches/Google/Chrome/Default/Cache"
        self.put(cache / "f")
        self.rows += [(70, f"{chrome}/Contents/MacOS/Google Chrome", "Google Chrome"), (71, helper, "helper")]
        self.assertEqual(self.ask(cache)["apps"], [])
        self.assertEqual(self.ask(cache, targeted.DEEP)["apps"], [chrome])
        self.rows.append((72, "/usr/bin/tail", f"tail -f {cache}/f"))
        self.assertEqual(self.ask(cache, targeted.DEEP)["others"], ["tail"])
        # An update package is locked while its application runs, open or not.
        root = self.home / "Library/Caches/com.lemon.lvpro"
        package = self.put(root / "update.zip")
        self.patch(executor, "INSTALLER_OWNERS", {root: ("JianyingPro",)})
        self.assertEqual(self.ask(package)["apps"], [])
        self.rows.append((73, "/Applications/Fixture Cut.app/Contents/MacOS/JianyingPro", "JianyingPro"))
        self.assertEqual(self.ask(package)["apps"], ["/Applications/Fixture Cut.app"])

    def test_command_lines_are_matched_like_the_volume_does(self):
        film = self.put(self.home / "Movies/Caf\u00e9/Film.mov")
        for spelled in (film, str(film).replace("\u00e9", "e\u0301"), str(film).upper(), str(film).replace("Movies", "movies")):
            self.rows.append((99, "/usr/bin/tail", f"tail -f {spelled}"))
            self.assertEqual(self.ask(film)["others"], ["tail"], spelled)
            self.rows.pop()
        root = self.home / "Library/Caches/com.lemon.lvpro"
        package = self.put(root / "update.zip")
        self.patch(executor, "INSTALLER_OWNERS", {Path(str(root).replace("lemon", "Lemon")): ("JianyingPro",)})
        self.rows.append((73, "/Applications/Fixture Cut.app/Contents/MacOS/jianyingpro", "jianyingpro"))
        self.assertEqual(self.ask(package)["apps"], ["/Applications/Fixture Cut.app"])
        self.assertEqual(self.ask(film)["apps"], [])

    def test_doubtful_evidence_is_never_complete(self):
        film = self.put(self.home / "Movies/film.mov")
        base = dict(ok=True, cross_uid_unknown=False, pids_listed=9, matched_pids=1, matched_fds=1, exact_pids=1, cwd_hits=0,
                    executable_hits=0, holders=[dict(pid=5, name="A", path="/Applications/A.app/Contents/MacOS/A")])

        def ask(code=0, **change):
            out = SimpleNamespace(stdout=json.dumps({**base, **change}).encode(), stderr=b"", returncode=code)
            with patch.object(scan_safety, "helper_path", return_value="/x"), patch.object(scan_safety.subprocess, "run", return_value=out):
                return executor.cmd_blockers(str(film))
        self.assertIs(ask()["complete"], True)
        for code, change in ((1, {}), (0, {"ok": False}), (0, {"cross_uid_unknown": True}), (0, {"matched_pids": 2}),
                             (0, {"exact_pids": 2})):
            self.assertIs(ask(code, **change)["complete"], False, change)
        for bad in (None, [7], [dict(pid="5", path="")], [dict(pid=0, path="")], [dict(pid=5)]):
            self.assertFalse(ask(holders=bad)["ok"])
        for path in ("relative", f"{film}/../film.mov", str(film) + ".gone"):
            self.assertFalse(executor.cmd_blockers(path)["ok"])
        with patch.object(scan_safety, "helper_path", return_value=None):
            self.assertFalse(executor.cmd_blockers(str(film))["ok"])
        with patch.object(targeted, "processes", side_effect=subprocess.TimeoutExpired("ps", 5)):
            self.assertFalse(ask()["ok"])

    def test_listing_names_the_applications_to_quit(self):
        cache = self.home / "Library/Caches/Google/Chrome/Default/Cache"
        self.put(cache / "f")
        chrome = "/Applications/Google Chrome.app"
        row, = targeted.review(targeted.DEEP, [(str(cache), 4096)])
        self.assertEqual((row["eligible"], row["blocked_apps"]), (True, []))
        self.rows.append((70, f"{chrome}/Contents/MacOS/Google Chrome", "Google Chrome"))
        row, = targeted.review(targeted.DEEP, [(str(cache), 4096)])
        self.assertEqual((row["eligible"], row["identity"], row["blocked_apps"]), (False, None, [chrome]))
        shown = cockpit._review_row(row)
        self.assertEqual((shown["blocked_apps"], shown["can_trash"]), ([chrome], False))
        self.assertIn("正常退出", shown["detail"])
        # One process outside any bundle, and quitting applications would not be enough.
        self.rows.append((71, "Google Chrome", "Google Chrome --headless"))
        row, = targeted.review(targeted.DEEP, [(str(cache), 4096)])
        self.assertEqual((row["blocked_apps"], row["eligible"]), ([], False))
        self.assertNotIn("正常退出", cockpit._review_row(row)["detail"])

    def test_no_source_can_force_an_application_to_quit(self):
        # Everything that ships. service/macpulse-service.sh manages only MacPulse itself.
        files = [*(ROOT / "v2").rglob("*.[cmh]"), *(ROOT / "scanner").glob("*.py")]
        self.assertGreater(len(files), 50)
        for path in files:
            text = path.read_text()
            self.assertIsNone(re.search(r"forceTerminate|killall\s+(Finder|Dock)|kill\s+-(9|KILL)\b", text), path.name)
        quitter = (ROOT / "v2/ui/MPGracefulQuit.m").read_text()
        self.assertEqual(re.findall(r"\[app (terminate\w*)\]", quitter), ["terminate"])
        self.assertNotRegex(quitter, r"\b(sleep|usleep|nanosleep|dispatch_semaphore_wait|waitUntilExit)\b|SIGKILL|SIGTERM")
        self.assertEqual(re.findall(r"\bkill\([^)]*\)", quitter), ["kill(pid.intValue, 0)"])


class AppUsage(Fixture):
    NOW = 1_800_000_000.0

    def setUp(self):
        super().setUp()
        self.library = self.home / "SystemLibrary"
        self.dates, self.spotlight, self.mdls = {}, "enabled", []
        for name, value in (("HOME", self.home), ("SYSTEM_LIBRARY", self.library), ("APPLICATIONS", self.apps)):
            self.patch(agent_tools, name, value)
        self.patch(agent_tools, "spotlight_status", lambda: self.spotlight)
        self.patch(agent_tools, "_last_used", self.ask)

    def ask(self, paths):
        self.mdls += paths
        return {p: self.dates[Path(p).stem] for p in paths if Path(p).stem in self.dates}

    def app(self, name, bid=None):
        path = self.apps / f"{name}.app"
        (path / "Contents").mkdir(parents=True, exist_ok=True)
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bid or f"org.example.{name}"}))
        return path

    def ago(self, days):
        return self.NOW - days * DAY

    def touch(self, relative, days, folder=False):
        path = self.home / "Library" / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.mkdir() if folder else path.write_bytes(b"")
        os.utime(path, (self.ago(days),) * 2)

    def run_it(self):
        self.mdls.clear()
        report = agent_tools.inspect_app_usage(now=self.NOW)
        self.assertEqual(sum(report["counts"].values()), len(report["apps"]))
        return {r["name"]: r for r in report["apps"]}

    def test_dates_decide_between_idle_and_recent(self):
        for name, days in (("Idle", 200), ("Edge", 90), ("Recent", 89), ("Today", 0.5)):
            self.app(name)
            self.dates[name] = self.ago(days)
        rows = self.run_it()
        self.assertEqual({n: (r["status"], r["days"]) for n, r in rows.items()},
                         {"Idle": ("DORMANT", 200), "Edge": ("DORMANT", 90), "Recent": ("RECENT", 89), "Today": ("RECENT", 0)})
        self.assertEqual([agent_tools.usage_label(rows[n]) for n in ("Idle", "Recent", "Today")], ["休眠 200 天", "89 天内用过", "24 小时内用过"])

    def test_unreliable_spotlight_never_means_idle(self):
        self.app("Old")
        self.dates["Old"] = self.ago(400)
        for state in ("abnormal", "unknown"):
            self.spotlight = state
            row = self.run_it()["Old"]
            self.assertEqual((row["status"], row["days"], self.mdls), ("USAGE_UNKNOWN", None, []))
            self.assertIn("Spotlight", row["reason"])
        self.spotlight = "enabled"
        self.assertEqual(self.run_it()["Old"]["status"], "DORMANT")
        for date in (0.0, 1.0, self.NOW + 3 * DAY):
            self.dates["Old"] = date
            self.assertEqual(self.run_it()["Old"]["status"], "USAGE_UNKNOWN", date)
        self.dates.clear()
        self.assertEqual(self.run_it()["Old"]["status"], "USAGE_UNKNOWN")

    def test_state_and_preferences_only_prove_recent_use(self):
        for name in ("State", "Prefs", "Stale", "Linked"):
            self.app(name)
            self.dates[name] = self.ago(300)
        self.touch("Saved Application State/org.example.State.savedState", 3, folder=True)
        self.touch("Preferences/org.example.Prefs.plist", 5)
        self.touch("Preferences/org.example.Stale.plist", 250)
        (self.home / "Library/Preferences/org.example.Linked.plist").symlink_to("org.example.Prefs.plist")
        rows = self.run_it()
        self.assertEqual({n: (r["status"], r["days"]) for n, r in rows.items()},
                         {"State": ("RECENT", 3), "Prefs": ("RECENT", 5), "Stale": ("DORMANT", 250), "Linked": ("DORMANT", 300)})
        self.assertIn("状态或偏好", rows["Prefs"]["reason"])
        # Without Spotlight the floor still proves recent use. An old one proves nothing.
        self.spotlight = "abnormal"
        self.assertEqual({n: r["status"] for n, r in self.run_it().items()},
                         {"State": "RECENT", "Prefs": "RECENT", "Stale": "USAGE_UNKNOWN", "Linked": "USAGE_UNKNOWN"})

    def test_exempt_and_running_applications(self):
        self.policy_patch = self.patch(agent_tools.scan_safety, "get_safety_policy",
                                       lambda: dict(protected_daemons=("tailscale", "raft", "edit-bay")))
        for name, bid in (("Google Chrome", "com.google.Chrome"), ("WeChat", "com.tencent.xinWeChat"), ("飞书", "com.x.y"),
                          ("Utility", "com.apple.ActivityMonitor"), ("Tailscale", "io.tailscale.ipn.macsys"),
                          ("Raft Desktop", "ai.slock.raft"), ("Edit-Bay", "x.y"), ("Busy", None), ("Kept", None),
                          ("Aircraft", None), ("iMovie", "com.apple.iMovieApp"), ("MacPulse", "x.macpulse")):
            self.app(name, bid)
            self.dates[name] = self.ago(365)
        outside = self.home / "Disk/Linked.app/Contents"
        outside.mkdir(parents=True)
        (self.apps / "Linked.app").symlink_to(outside.parent)
        (self.apps / "Gone.app").symlink_to(self.home / "missing.app")
        self.dates["Linked"] = self.ago(365)
        (self.apps / "Kept.app" / MARK).touch()
        self.rows += [(50, str(self.apps / "Busy.app/Contents/Frameworks/H.app/Contents/MacOS/H"), "h")]
        rows = self.run_it()
        judged = {n for n, r in rows.items() if r["status"] != "EXCLUDED"}
        self.assertEqual(judged, {"Aircraft", "iMovie", "Linked"})
        self.assertEqual({rows[n]["status"] for n in judged}, {"DORMANT"})
        self.assertEqual({Path(p).stem for p in self.mdls}, judged)
        self.assertIn(os.path.realpath(outside.parent), self.mdls)
        self.assertEqual([rows[n]["reason"] for n in ("Busy", "Kept", "飞书", "Google Chrome", "Raft Desktop")],
                         ["正在运行", "受保护", "通讯软件", "浏览器", "远程、网络或工作室服务"])
        self.patch(targeted, "processes", side_effect=subprocess.TimeoutExpired("ps", 5))
        rows = self.run_it()
        self.assertEqual({rows[n]["status"] for n in ("Busy", "Aircraft")}, {"USAGE_UNKNOWN"})

    def test_mdls_output(self):
        self.stack.close()
        answers = []
        with patch.object(agent_tools.subprocess, "run", side_effect=lambda *a, **k: SimpleNamespace(**answers.pop(0))) as run:
            answers.append(dict(returncode=0, stdout="2026-06-01 08:00:00 +0000\0(null)\0junk"))
            self.assertEqual(agent_tools._last_used(["/a", "/b", "/c"]), {"/a": 1780300800.0})
            self.assertEqual(run.call_args[0][0], ["/usr/bin/mdls", "-raw", "-name", "kMDItemLastUsedDate", "/a", "/b", "/c"])
            for bad in (dict(returncode=1, stdout="2026-06-01 08:00:00 +0000"), dict(returncode=0, stdout="(null)\0(null)"),
                        dict(returncode=0, stdout="")):
                answers.append(bad)
                self.assertEqual(agent_tools._last_used(["/a"]), {})
            answers += [dict(returncode=0, stdout="\0".join(["(null)"] * n)) for n in (40, 5)]
            self.assertEqual(agent_tools._last_used([f"/{i}" for i in range(45)]), {})
            self.assertFalse(answers)
        with patch.object(agent_tools.subprocess, "run", side_effect=subprocess.TimeoutExpired("mdls", 15)):
            self.assertEqual(agent_tools._last_used(["/a"]), {})

    def test_damaged_bundle(self):
        path = self.app("Odd")
        for data in (b"junk", plistlib.dumps(["x"]), plistlib.dumps({"CFBundleIdentifier": "../../etc"}), plistlib.dumps({})):
            (path / "Contents/Info.plist").write_bytes(data)
            self.assertEqual(self.run_it()["Odd"]["bundle_id"], "")
            self.assertEqual(self.run_it()["Odd"]["status"], "USAGE_UNKNOWN")
        shutil.rmtree(path / "Contents")
        self.assertEqual(agent_tools._usage_floor(""), 0.0)
        self.assertEqual(self.run_it()["Odd"]["status"], "USAGE_UNKNOWN")

    def test_managed_means_owned_by_somebody_else(self):
        """The same rule as the uninstaller's, which refuses to move a bundle of another account."""
        app = self.app("Any")
        me = os.getuid()
        for user, managed in ((me, False), (me + 1, True), (0, True)):
            with patch.object(agent_tools.os, "getuid", return_value=user):
                self.assertIs(agent_tools._managed_app(app), managed)
        link = self.apps / "Linked.app"
        link.symlink_to("/System/Applications/Calculator.app")
        self.assertIs(agent_tools._managed_app(link), False)  # The link is what would be moved.
        self.assertIs(agent_tools._managed_app(self.apps / "Missing.app"), False)

    def test_running_matches_whole_paths_only(self):
        self.app("Idle")
        self.dates["Idle"] = self.ago(365)
        exe = self.apps / "Idle.app/Contents/MacOS/Idle"
        self.rows = [(1, "/sbin/launchd", "launchd"), (9, f"/Volumes/Backup{exe}", "copy")]
        self.assertEqual(self.run_it()["Idle"]["status"], "DORMANT")
        for rows in ([(9, str(exe), "x")], [(1, "/sbin/launchd", "launchd"), (9, str(exe), "x")]):
            self.rows = rows
            self.assertEqual(self.run_it()["Idle"]["reason"], "正在运行")

    def test_view_splits_the_sound_library_from_the_application(self):
        band = self.app("GarageBand", "com.apple.garageband10")
        movie = self.app("iMovie", "com.apple.iMovieApp")
        idle = self.app("Idle")
        self.dates["Idle"] = self.ago(200)
        self.put(self.library / "Application Support/GarageBand/a.caf", size=8192)
        loops = self.put(self.library / "Audio/Apple Loops/b.caf", size=4096).parent
        (self.library / "Application Support/Logic").symlink_to(loops)
        self.patch(agent_tools, "_managed_app", lambda app: app.name in ("GarageBand.app", "iMovie.app"))
        self.patch(agent_tools.time, "time", return_value=self.NOW)
        listed = [dict(title=p.stem, detail=str(p), path=str(p), system=p != idle) for p in (band, idle, movie)]
        listed.append(dict(title="Elsewhere", detail="d", path="/opt/E.app", system=False))
        self.patch(cockpit, "application_list", return_value=listed)
        doc = cockpit.view(SimpleNamespace(mode="apps"))
        rows = {r["title"]: r for r in doc["rows"]}
        self.assertEqual((rows["Idle"]["usage"], rows["Idle"]["usage_label"], rows["Idle"]["managed"]), ("DORMANT", "休眠 200 天", False))
        self.assertIn("仅供参考", rows["Idle"]["detail"])
        self.assertNotIn("usage", rows["Elsewhere"])
        for name in ("GarageBand", "iMovie"):
            self.assertEqual((rows[name]["usage"], rows[name]["managed"], rows[name]["system"]), ("USAGE_UNKNOWN", True, True))
            self.assertIn("前往 系统设置 → 通用 → 储存空间 → 应用程序 卸载", rows[name]["usage_note"])
            self.assertIn("请勿据此卸载", rows[name]["usage_note"])
        libraries = [r for r in doc["rows"] if r.get("library")]
        self.assertEqual([r["path"] for r in libraries], [str(self.library / p) for p in ("Application Support/GarageBand", "Audio/Apple Loops")])
        self.assertEqual([r["bytes"] for r in libraries], [8192, 4096])
        for row in libraries:
            self.assertTrue(row["writable"] and row["system"])
            self.assertFalse({"eligible", "can_trash", "kind", "identity"} & set(row))
            for text in ("库乐队", "当前用户可写", "不提供删除"):
                self.assertIn(text, row["detail"])
        self.assertIn("休眠指 90 天以上未打开：1 个", doc["notice"])

        loops.chmod(0o500)
        (self.library / "Application Support/GarageBand" / MARK).touch()
        self.spotlight = "abnormal"
        doc = cockpit.view(SimpleNamespace(mode="refresh"))
        first, second = [r for r in doc["rows"] if r.get("library")]
        loops.chmod(0o700)
        self.assertIn(MARK, first["detail"])
        self.assertIn("当前用户不可写", second["detail"])
        self.assertFalse(first["writable"] or second["writable"])
        self.assertTrue(doc["notice"].startswith("Spotlight 索引已关闭"))
        self.assertEqual(rows["Idle"]["title"], "Idle")
        self.assertNotIn("DORMANT", [r.get("usage") for r in doc["rows"]])

        with patch.object(cockpit, "inspect_app_usage", side_effect=OSError("x")):
            doc = cockpit.view(SimpleNamespace(mode="apps"))
        self.assertEqual(len(doc["rows"]), 4)
        self.assertIn("读取失败", doc["notice"])

    def test_uninstaller_refuses_what_the_user_does_not_own(self):
        app = self.app("Theirs")
        doc = dict(app=dict(path=str(app), bundle_id="b", dev=1, ino=2, team_id="T", is_system=False), complete=True, limited=False,
                   team_refcount=0, active_pids=0, cross_uid_unknown=False,
                   **{k: [] for k in ("symlinks", "launchd", "login_items", "support", "root_components", "receipts")})
        bundle = dict(bundle_id="b", identity=dict(device=1, inode=2))
        real = os.lstat
        with patch.object(app_uninstaller, "HOME", self.home), patch.object(app_uninstaller, "TRASH", self.home / ".Trash"):
            self.assertEqual(app_uninstaller._gate(doc, app, bundle), [])
            with patch.object(app_uninstaller.os, "lstat", side_effect=lambda p: SimpleNamespace(
                    st_uid=0, st_dev=real(app).st_dev) if p == app else real(p)):
                self.assertEqual(app_uninstaller._gate(doc, app, bundle), ["owned_by_root_use_system_settings_storage"])


class Cancelling(Fixture):
    """Real processes and a real SIGTERM. Every one of them belongs to this test."""

    STUBBORN = """#!/bin/sh
trap '' TERM
/bin/sleep 60 &
echo $$ $! > "$PIDS.part"
mv "$PIDS.part" "$PIDS"
while :; do wait; done
"""

    def setUp(self):
        super().setUp()
        self.pids = self.home / "pids"
        self.addCleanup(self.sweep)

    def sweep(self):
        for pid in map(int, self.pids.read_text().split() if self.pids.exists() else ()):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass

    def alive(self):
        found = []
        for pid in map(int, self.pids.read_text().split()):
            try:
                os.kill(pid, 0)
                found.append(pid)
            except ProcessLookupError:
                pass
        return found

    def start(self, code, *args, ready=None):
        ready = ready or self.pids
        child = subprocess.Popen([sys.executable, "-B", "-c", code, *map(str, args)], stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True,
                                 env=dict(os.environ, HOME=str(self.home), PIDS=str(self.pids), PYTHONDONTWRITEBYTECODE="1"))
        self.addCleanup(lambda: child.poll() is None and (child.kill(), child.communicate()))
        deadline = time.monotonic() + 20
        while not ready.exists():
            if child.poll() is not None or time.monotonic() > deadline:
                self.fail(f"fixture did not start: {child.returncode} {child.communicate() if child.poll() is not None else ''}")
            time.sleep(0.01)
        return child

    def cancel(self, child):
        """What the window does: SIGTERM to the group it started. Returns how long the end took."""
        started = time.monotonic()
        os.killpg(child.pid, signal.SIGTERM)
        out, err = child.communicate(timeout=10)
        return time.monotonic() - started, out, err

    def bundle(self):
        """The entry points look for helpers in their own bundle only, so give them one."""
        contents = self.home / "Test/Contents"
        shutil.copytree(ROOT / "scanner", contents / "Resources/scanner", ignore=shutil.ignore_patterns("__pycache__"))
        (contents / "Helpers").mkdir()
        for name in ("mp_transfer", "mp_app_graph"):
            helper = contents / "Helpers" / name
            helper.write_text(self.STUBBORN)
            helper.chmod(0o700)
        return contents / "Resources/scanner"

    RUN = ("import runpy, sys; sys.path.insert(0, sys.argv[1]); import scan_safety as s; "
           "s.collect_safety_context = dict; s.evaluate_safety = lambda *_: {'hard_reason': '数据库或配置文件'}; "
           "s.in_data_folder = lambda _: True; "
           "name = sys.argv[2]; del sys.argv[1:3]; runpy.run_path(f'{sys.path[0]}/{name}', run_name='__main__')")

    def test_no_helper_outlives_a_cancelled_command(self):
        scanner = self.bundle()
        db = self.put(self.home / "Movies/a.sqlite")
        app = self.apps / "Widget.app"
        self.put(app / "Contents/MacOS/x").chmod(0o700)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": "org.macpulse.qa", "CFBundleExecutable": "x", "CFBundlePackageType": "APPL"}))
        for args in (("safe_executor.py", "sqlite-vacuum", "--source", db), ("app_uninstaller.py", "plan", app)):
            with self.subTest(args[0]):
                self.sweep()
                self.pids.unlink(missing_ok=True)
                child = self.start(self.RUN, scanner, *args)
                self.assertEqual(len(self.alive()), 2)
                took, out, err = self.cancel(child)
                self.assertEqual((child.returncode, out, err), (143, "", ""))
                self.assertEqual(self.alive(), [])  # Neither the helper, which ignores SIGTERM, nor its child.
                self.assertLess(took, 2.2)  # The window resorts to SIGKILL after 2.5 seconds.

    COMMIT = """
import os, sys, time
sys.path.insert(0, sys.argv[1])
import scan_io
scan_io._install_cli_signal_handlers()
moved, ledger, after = sys.argv[2:]
with scan_io.uninterrupted():
    open(moved, "w").close()
    time.sleep(0.6)
    open(ledger, "w").close()
open(after, "w").close()
"""

    def test_a_started_commit_is_finished_and_nothing_after_it(self):
        moved, ledger, after = (self.home / n for n in ("moved", "ledger", "after"))
        child = self.start(self.COMMIT, ROOT / "scanner", moved, ledger, after, ready=moved)
        self.assertFalse(ledger.exists())
        took, _, err = self.cancel(child)
        self.assertEqual((child.returncode, err), (143, ""))
        self.assertEqual((ledger.exists(), after.exists()), (True, False))
        self.assertLess(took, 2)

    def test_timeout_takes_the_whole_group(self):
        helper = self.home / "helper"
        helper.write_text(self.STUBBORN)
        helper.chmod(0o700)
        with self.assertRaises(subprocess.TimeoutExpired):
            scan_io._run_tracked([str(helper)], timeout=0.5, env=dict(os.environ, PIDS=str(self.pids)))
        self.assertEqual((self.alive(), scan_io._groups), ([], {}))
        done = scan_io._run_tracked(["/bin/sh", "-c", "echo 好; echo e >&2; exit 3"], timeout=5, text=True)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (3, "好\n", "e\n"))

    def test_cancelled_before_the_move_is_recorded_as_kept(self):
        clip = self.put(self.home / "Movies/job/render_tmp/overlay_a_rgba.mov")
        real, calls = targeted.authorize, []

        def authorize(*args):
            calls.append(args)
            if len(calls) == 2:  # After the ledger entry, right before the rename.
                raise SystemExit(143)
            return real(*args)

        with patch.object(targeted, "authorize", authorize), self.assertRaises(SystemExit):
            executor.cmd_trash_targeted(targeted.RENDER, str(clip), identity(clip))
        row, = json.loads(executor.OFFLOAD_LEDGER.read_bytes())
        self.assertEqual((row["original_action"], row["trash_path"], clip.exists()), ("retained", None, True))

    def test_exit_status_is_read_before_the_reply(self):
        self.patch(executor, "helper_path", return_value="/x/mp_transfer")
        for code, out, message in ((-9, b"", "exit_-9"), (1, b'{"ok":true', "exit_1"), (3, b'{"ok": true}', "exit_3"),
                                   (1, b'{"ok": false, "error": "source_busy"}', "source_busy"),
                                   (0, b"", "invalid_response"), (0, b"[1]", "invalid_response")):
            with patch.object(executor, "_run_tracked", return_value=subprocess.CompletedProcess([], code, out, b"")), \
                 self.assertRaisesRegex(ValueError, message):
                executor._transfer("vacuum", "/x")
        with patch.object(app_uninstaller, "helper_path", return_value="/x/mp_app_graph"):
            for code, out, message in ((-11, b"", "graph_check_failed:exit_-11"), (0, b"junk", "graph_check_failed"),
                                       (1, b'{"ok": false, "error": "btm_denied"}', "graph_check_failed:btm_denied")):
                with patch.object(app_uninstaller, "_run_tracked",
                                  return_value=subprocess.CompletedProcess([], code, out, b"")), \
                     self.assertRaisesRegex(ValueError, message):
                    app_uninstaller._graph(Path("/Applications/A.app"), None)


class AfterEffects(Fixture):
    OLD = "/Users/x/Caches/[AE] Disk Cache"
    PREFS = ('\xffheader\r\n["Disk Cache Controls"]\r\n\t"Enabled" = "1"\r\n\t"Label" = "[work]"\r\n\t"Folder 7" = "%s"\r\n'
             '["Other"]\r\n\t"Folder 7" = "%s"\r\n')

    def patched(self, text, current=OLD, target="/Volumes/Disk/AE_Disk_Cache"):
        return executor._patch_ae_folder(text.encode("latin-1"), current, target).decode("latin-1")

    def test_a_bracket_in_a_value_ends_no_section(self):
        text = self.PREFS % (self.OLD, self.OLD)
        self.assertEqual(self.patched(text), text.replace(self.OLD, "/Volumes/Disk/AE_Disk_Cache", 1))

    def test_only_the_right_section_is_touched(self):
        for text in (self.PREFS % ("/somewhere/else", self.OLD),
                     '["Disk Cache Controls"]\n"Enabled" = "1"\n["Other"]\n"Folder 7" = "%s"\n' % self.OLD,
                     '["Other"]\n"Note" = "["Disk Cache Controls"]"\n"Folder 7" = "%s"\n' % self.OLD,
                     '["Other"]\n"Folder 7" = "%s"\n' % self.OLD, ""):
            self.assertEqual(self.patched(text), text)

    def test_running_means_the_application_itself(self):
        prefs = self.put(self.home / "prefs.txt", data=(self.PREFS % (self.OLD, "/o")).encode("latin-1"))
        self.patch(executor, "inspect_ae_disk_cache_config", return_value={"versions": [dict(
            version="26.0", prefs_file=str(prefs), on_system_drive=True, enabled=True, disk_cache_folder=self.OLD)]})
        disk = self.home / "Disk"
        disk.mkdir()
        self.patch(executor, "_external", side_effect=lambda t, **_: (t, "apfs"))
        self.patch(executor, "get_mounted_external_volumes", return_value=[dict(path=str(disk), is_writable=True, writable=True)])
        before = prefs.read_bytes()
        self.rows.append((9, "/Applications/Adobe After Effects 2026/Adobe After Effects 2026.app/Contents/MacOS/After Effects", "AE"))
        self.assertIn("正在运行", executor.cmd_apply_fix("ae_disk_cache", str(disk))["error"])
        self.assertEqual(prefs.read_bytes(), before)
        self.rows[-1] = (9, "/usr/bin/vim", "vim After Effects 使用笔记.md")
        result = executor.cmd_apply_fix("ae_disk_cache", str(disk))
        self.assertTrue(result["ok"], result)
        self.assertEqual(prefs.read_bytes(), before.replace(self.OLD.encode(), str(disk / "AE_Disk_Cache").encode(), 1))


class Evidence(Fixture):
    def test_system_drive_is_decided_by_device(self):
        system = "/Volumes/Macintosh HD"
        links = [p for p in Path("/Volumes").iterdir() if p.is_symlink() and os.path.realpath(p) == "/"]
        for folder in (str(Path.home()), "/Users/nobody-here/Library/Caches", "/", *(f"{p}/Users/x/cache" for p in links or ())):
            self.assertIs(agent_tools._on_system_drive(folder), True, folder)
        for folder in ("/Volumes/Not Connected/AE", "/Volumes/Not Connected"):
            self.assertIs(agent_tools._on_system_drive(folder), False, folder)
        if system not in map(str, links):
            print("SKIP no link to the startup disk below /Volumes")
        real = os.stat
        with patch.object(agent_tools.os, "stat", side_effect=lambda p, **k: SimpleNamespace(
                st_dev=77 if str(p).startswith(str(self.home)) else real(p, **k).st_dev)):
            self.assertIs(agent_tools._on_system_drive(str(self.home / "cache/not yet")), False)

    def test_lock_reasons_of_the_native_probe_are_kept(self):
        source = (ROOT / "v2/native/mp_locks.c").read_text()
        reasons = set(re.findall(r'reason = (?:[^;"]*\?\s*)?"([a-z_]+)"', source)) | set(re.findall(r': "([a-z_]+_failed)";', source))
        self.assertIn("tree_scan_timeout", reasons)
        for reason in sorted(reasons):
            doc = dict(ok=False, reason=reason, open_file_processes=[], cross_uid_unknown=True, is_actively_held=None)
            done = subprocess.CompletedProcess([], 1, json.dumps(doc).encode(), b"")
            with patch.object(agent_tools, "helper_path", return_value="/x"), \
                    patch.object(agent_tools.subprocess, "run", return_value=done):
                result = agent_tools.tool_check_active_locks(str(self.home))
            self.assertEqual((result["reason"], result["ok"], result["is_actively_held"]), (reason, False, True))

    def test_network_store_setting_needs_backup_and_live_value(self):
        backup = self.cache / "tweaks_backup.json"
        self.patch(agent_tools, "TWEAKS_BACKUP", backup)
        live = self.patch(agent_tools.subprocess, "run")
        on, off = SimpleNamespace(returncode=0, stdout="1\n"), SimpleNamespace(returncode=0, stdout="0\n")
        missing = SimpleNamespace(returncode=1, stdout="")
        ours = json.dumps({agent_tools.DS_TWEAK_ID: {"present": False, "value": None}})
        for saved, value, state in ((None, on, "on"), (None, off, "off"), ("{}", on, "on"), (ours, on, "revertible"),
                                    (ours, off, "off"), (ours, missing, "off"), ("junk", on, "unknown"), ("[]", on, "unknown")):
            with self.subTest(saved=saved, state=state):
                backup.unlink(missing_ok=True)
                if saved is not None:
                    backup.write_text(saved)
                live.return_value = value
                self.assertEqual(agent_tools.network_store_tweak(), state)
        live.side_effect = subprocess.TimeoutExpired("defaults", 3)
        backup.write_text(ours)
        self.assertEqual(agent_tools.network_store_tweak(), "unknown")


class Fleet(unittest.TestCase):
    """A local server plays MacPulse. Nothing here reaches the tailnet."""
    HEALTH = (200, {"service": "macpulse", "host": "peer"})

    def serve(self, **routes):
        seen = []

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_GET(handler):
                seen.append((handler.path, handler.headers.get("Authorization"), handler.headers.get("Host")))
                reply = routes[handler.path.rsplit("/", 1)[-1]]
                status, body = reply(len(seen)) if callable(reply) else reply
                if status is None:  # Never answers, or drops the connection.
                    time.sleep(body)
                    handler.close_connection = True
                    return
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                handler.send_response(status)
                handler.send_header("Content-Length", str(len(data)))
                handler.end_headers()
                handler.wfile.write(data)

            def log_message(handler, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server.server_port, seen

    def client(self, port, **kwargs):
        client = fleet.FleetClient(**{**dict(port=port, timeout=0.4, circuit_path="", use_circuit=True), **kwargs})
        self.addCleanup(client.close)
        return client

    def run_cli(self, port, *args):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err), patch.dict(os.environ):
            os.environ.pop("MACPULSE_API_TOKEN", None)
            code = fleet.main(["--port", str(port), "--no-circuit", "--timeout", "1", *args])
        return code, out.getvalue(), err.getvalue()

    def test_unavailable_pools_claim_nothing(self):
        pool = dict(primary_remaining_pct=100.0, plan_label="Max")
        text = fleet.format_human({"local": {"host": "m", "telemetry": {}, "ai_quota": {
            "claude": dict(pool, available=False), "codex": dict(pool, available=True, primary_remaining_pct=None),
            "agy_gemini": pool, "agy_claude_gpt": dict(pool, available=True, primary_remaining_pct=0)}}})
        self.assertIn("AI: Claude n/a | Codex n/a | AGY Gemini n/a | AGY Claude/GPT 剩 0% (Max)", text)
        self.assertNotIn("None", text)
        self.assertNotIn("100.0%", text)

    def test_vps_diagnosis_in_a_503_is_shown(self):
        node = dict(id="la", ok=False, stale=False, error="ssh timeout", quota=dict(remaining_gb=0, pct_remaining=0), realtime={})
        port, _ = self.serve(vps=(503, {"ok": False, "generated_ts": 0, "summary": {}, "nodes": [node]}))
        code, out, err = self.run_cli(port, "--vps")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("1/1 个节点不可用", out)
        self.assertIn("la: 不可用，ssh timeout", out)
        self.assertNotIn("剩 0", out)  # Zero is what an empty struct holds, not a quota.
        self.assertEqual(json.loads(self.run_cli(port, "--vps", "--json")[1])["vps"]["nodes"][0]["error"], "ssh timeout")
        for body in (b"busy", b"[]"):
            port, _ = self.serve(vps=(503, body))
            code, out, err = self.run_cli(port, "--vps")
            self.assertEqual((code, out), (1, ""))
            self.assertIn("HTTP 503", err)
        port, _ = self.serve(all=(503, {"ok": False}))  # Only the VPS route explains itself this way.
        self.assertEqual(self.run_cli(port, "--local")[0], 1)

    def test_a_slow_macpulse_is_still_macpulse(self):
        peer = {"ip": "127.0.0.1", "host_name": "name", "online": True}
        port, seen = self.serve(health=self.HEALTH, all=(None, 1.0))
        client = self.client(port)
        for _ in range(2):  # It is asked again, not skipped.
            row = fleet._probe_peer(client, peer)
            self.assertEqual((row["macpulse"], row["skipped"], row["host_name"]), (True, "timeout", "peer"))
            self.assertFalse(client.is_circuit_open("127.0.0.1"))
        self.assertEqual([path for path, *_ in seen], ["/health", "/api/v1/all"] * 2)
        self.assertIn("! peer (127.0.0.1) [MacPulse 接口超时]", fleet.format_human({"fleet": [row], "tailscale_summary": {}}))
        for reply, detail in (((500, {}), "HTTP 500"), ((200, b"junk"), "JSON 无效")):
            port, _ = self.serve(health=self.HEALTH, all=reply)
            client = self.client(port)
            row = fleet._probe_peer(client, peer)
            self.assertEqual((row["macpulse"], row["skipped"], row["detail"]), (True, "api_error", detail))
            self.assertFalse(client.is_circuit_open("127.0.0.1"))
        for health in ((200, {"service": "other"}), (404, b""), (200, b"junk"), (None, 0.6)):
            port, seen = self.serve(health=health)
            client = self.client(port, token="t")
            self.assertEqual(fleet._probe_peer(client, peer)["skipped"], "no_macpulse")
            self.assertTrue(client.is_circuit_open("127.0.0.1"))
            self.assertEqual([auth for _, auth, _ in seen], [None])

    def test_a_dropped_connection_is_opened_once_more(self):
        replies = {2: (None, 0)}
        port, seen = self.serve(health=self.HEALTH, all=lambda n: replies.get(n, (200, {"host": "m", "telemetry": {}})))
        row = fleet._probe_peer(self.client(port), {"ip": "127.0.0.1", "online": True})
        self.assertEqual((row["macpulse"], row.get("skipped"), row["root_avail_gb"]), (True, None, None))
        self.assertEqual(len(seen), 3)
        self.assertIn("磁盘剩 n/a", fleet.format_human({"fleet": [row], "tailscale_summary": {}}))

    def test_token_stays_on_this_mac_and_the_tailnet(self):
        for ip, ok in (("100.64.0.0", True), ("100.127.255.255", True), ("127.0.0.1", True), ("100.63.255.255", False),
                       ("100.128.0.0", False), ("192.168.1.5", False), ("198.18.0.7", False), ("8.8.8.8", False),
                       ("fd7a:115c:a1e0::1", False), ("::ffff:100.64.0.1", False), ("100.64.1", False), ("", False)):
            self.assertIs(fleet.trusted_ip(ip), ok, ip)

        real, asked = socket.getaddrinfo, []

        def resolves(*ips):
            def lookup(host, *args, **kwargs):
                if not host.endswith((".example", ".tailnet")):
                    return real(host, *args, **kwargs)
                asked.append(host)
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip, 0)) for ip in ips]
            return patch.object(socket, "getaddrinfo", side_effect=lookup)

        with patch.object(fleet.http.client, "HTTPConnection", side_effect=AssertionError("connected")):
            for host, ips in (("192.168.1.5", ()), ("evil.example", ("8.8.8.8",)), ("mac.example", ("198.18.0.7",)),
                              ("mixed.example", ("100.64.0.1", "8.8.8.8")), ("empty.example", ())):
                with resolves(*ips), self.assertRaisesRegex(fleet.UntrustedHost, "未发送令牌"):
                    self.client(1, token="t").get_raw(host, "/api/v1/all")
        port, seen = self.serve(all=(200, {"host": "m"}))
        asked.clear()
        with resolves("127.0.0.1"):  # The address that was checked is the one connected to.
            client = self.client(port, token="t")
            client.get_json("mac.tailnet", "/api/v1/all")
            client.get_json("mac.tailnet", "/api/v1/all")
        self.assertEqual(asked, ["mac.tailnet"])
        self.assertEqual(seen, [("/api/v1/all", "Bearer t", f"mac.tailnet:{port}")] * 2)

    def test_token_is_not_sent_to_an_untrusted_peer(self):
        port, seen = self.serve(health=self.HEALTH, all=(200, {"host": "m", "telemetry": {}}))
        peer = {"ip": "127.0.0.1", "online": True}
        with patch.object(fleet, "trusted_ip", return_value=False):
            row = fleet._probe_peer(self.client(port, token="t"), peer)
            self.assertEqual((row["macpulse"], row["skipped"]), (True, "untrusted_ip"))
            self.assertEqual(seen, [("/health", None, f"127.0.0.1:{port}")])
            self.assertIsNone(fleet._probe_peer(self.client(port), peer).get("skipped"))  # Nothing to leak without one.
        self.assertIsNone(fleet._probe_peer(self.client(port, token="t"), peer).get("skipped"))
        self.assertEqual(seen[-1][:2], ("/api/v1/all", "Bearer t"))

    def test_metrics_can_be_watched(self):
        rounds = []

        def metrics(_n):
            rounds.append(1)
            return (500, b"busy") if len(rounds) == 2 else (200, f"mp_round {len(rounds)}\n".encode())

        port, _ = self.serve(metrics=metrics)
        with patch.object(fleet.time, "sleep", side_effect=[None, None, KeyboardInterrupt]) as pause:
            code, out, err = self.run_cli(port, "--metrics", "--watch", "5")
        self.assertEqual((code, out), (0, "mp_round 1\nmp_round 3\n"))
        self.assertIn("HTTP 500", err)  # One bad round does not end the watch.
        self.assertEqual([c.args for c in pause.call_args_list], [(5.0,)] * 3)
        port, _ = self.serve(metrics=(200, b"a 1\n"))
        self.assertEqual(self.run_cli(port, "--metrics"), (0, "a 1\n", ""))

    def test_errors_and_age_are_shown(self):
        now = 1_800_000_000
        quota, live = dict(remaining_gb=10, pct_remaining=50), dict(today_used_gb=1, recent_5m_mbps=None)
        vps = dict(generated_ts=now - 1300, summary=dict(nodes_ok=2, total_remaining_gb=20, total_quota_gb=40, total_pct_remaining=50),
                   nodes=[dict(id="la", ok=True, stale=False, error="", quota=quota, realtime=live),
                          dict(id="hk", ok=True, stale=True, error="refused\n\x1b[31m", quota=quota, realtime=live),
                          dict(id="jp", ok=False, stale=False, error="", quota={}, realtime={})])
        ts = dict(ok=False, error="tailscale 未运行", updated_at=now - 900, online_peers=1, total_peers=2, direct_peers=None)
        local = dict(host="m", generated_ts=now, telemetry={}, vps=vps, tailscale=ts)
        text = fleet.format_human({"local": local})
        for part in ("1/3 个节点不可用，已过期，21 分钟前更新", "la: 剩 10 GB (50%) | 今日 1 GB | 5m n/a Mbps\n",
                     "hk: 剩 10 GB (50%)", "旧数据，refused [31m", "jp: 不可用，原因未知", "Tailscale: 错误：tailscale 未运行，已过期，15 分钟前更新"):
            self.assertIn(part, text)
        self.assertNotIn("\x1b", text)
        self.assertIn("1/2 在线 (direct n/a) [错误：tailscale 未运行，已过期", fleet.format_human({"fleet": [], "tailscale_summary": ts}, now))
        fresh = dict(local, vps=dict(vps, generated_ts=now - 100, from_cache=True, nodes=vps["nodes"][:1]), tailscale=dict(ok=True, updated_at=now))
        text = fleet.format_human({"local": fresh})
        self.assertIn("(50%) [来自缓存]", text)
        for word in ("过期", "Tailscale", "不可用"):
            self.assertNotIn(word, text)


if __name__ == "__main__":
    unittest.main()
