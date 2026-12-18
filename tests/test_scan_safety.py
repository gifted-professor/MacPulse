"""Regression fixtures for service-linked paths and hostile model decisions."""
from __future__ import annotations

from contextlib import ExitStack
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import path_privacy
import scan_safety as policy
import smart_disk_scan as scan
import safe_executor as executor
from scan_tree import file_identity


def empty():
    return dict(launchd_paths={}, symlink_targets={}, running_apps=set(), running_cmds=[])


def item(path, ctx=None):
    path = Path(path)
    return dict(id="item_01", path=str(path), display_path=str(path), physical_bytes=600_000_000,
                size_human="600 MB", is_dir=True, partial=False, file_count=2, newest_age_days=90,
                safety=policy.evaluate_safety(path, ctx or empty()))


VOLUME = {"name": "fixture", "other_volumes": [{"path": "/Volumes/Dest", "avail_bytes": 9_000_000_000}]}
BAD = "整包放心删除不会中断服务"
PROPOSAL = {"id": "item_01", "tier": "safe", "recommended_action": "trash", "safe_cmd_id": "brew_cleanup",
            "category": BAD, "display_name": BAD, "why_safe_or_not": BAD, "what_is_it": BAD}
MODEL = {"headline": BAD, "summary": BAD, "top_recommendations": [BAD], "items": [PROPOSAL]}


class Policy(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.tmp = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.stack.enter_context(patch.object(policy, "HARD_PROTECTED_PREFIXES", ()))
        self.stack.enter_context(patch.object(policy, "PLIST_DIRS", (self.tmp / "LaunchDaemons",)))
        self.stack.enter_context(patch.object(policy, "LINK_DIRS", (self.tmp / "links",)))
        self.stack.enter_context(patch.object(executor, "_move_to_macos_trash",
                                             side_effect=AssertionError("real Trash forbidden")))
        self.stack.enter_context(patch.object(scan, "call_agy_cli_fallback",
                                             side_effect=AssertionError("no network")))
        self.stack.enter_context(patch.object(scan, "call_gemini_gateway",
                                             side_effect=AssertionError("no network")))

    def assert_read_only(self, row):
        self.assertFalse(row["can_trash"] or row["can_offload"] or row.get("safe_cmd_id"))
        self.assertEqual(row["recommended_action"], "keep")
        self.assertNotEqual(row["tier"], "safe")
        self.assertNotIn(BAD, json.dumps(row, ensure_ascii=False))

    def test_recovery_and_runtime_replay(self):
        paths = ["/Volumes/SN580X/MacMini-恢复-20261101/" + d for d in
                 ("应用资料", "系统资源", "工具", "工具缓存", "工具/homebrew/Cellar", "应用资料/Codex/附件")]
        paths += [policy.HOME / p for p in (".slock/agents/bot", ".codex/sessions", ".cache/codex-runtimes",
                  "Library/Caches/flow-web-api", "Library/Caches/jimeng-web-api", "中台工作", ".local/share/yuyuan-runtime")]
        for path in paths:
            with self.subTest(path=path):
                for model in ({}, MODEL):
                    result = scan.merge_and_clamp_v3(VOLUME, [item(path)], model, {}, empty(), [])
                    self.assert_read_only(result["items"][0])
                    self.assertEqual(result["items"][0]["tier"], "protected")
                    self.assertNotIn(BAD, json.dumps(result, ensure_ascii=False))
                    self.assertEqual(result["stats"]["safe_bytes"], 0)
                    self.assertEqual(result["stats"]["surgical_sub_safe_bytes"], 0)

    def test_protected_parent_and_drilled_children(self):
        parent = item(self.tmp / "state")
        parent["safety"].update(hard_protected=True, hard_reason="服务目录")
        child = dict(item(self.tmp / "state/Cache"), parent_path=parent["path"], name="Cache",
                     sub_hint="app_sub_cache")
        sub = dict(path=child["path"], tier="safe", action="trash", display_name=BAD, what=BAD)
        proposal = {"items": [dict(PROPOSAL, sub_items=[sub])]}
        res = scan.merge_and_clamp_v3(VOLUME, [parent], proposal, {child["path"]: child}, empty(), [])
        self.assert_read_only(res["items"][0])
        self.assert_read_only(res["items"][0]["sub_items"][0])
        self.assertEqual(res["items"][0]["sub_items"][0]["tier"], "protected")
        self.assertEqual(res["stats"]["surgical_sub_safe_bytes"], 0)
        for p in ("Cache", "GPUCache", "logs", "updates", "Partitions", "2020.zip"):
            row = item(self.tmp / p)
            res = scan.merge_and_clamp_v3(VOLUME, [row], MODEL, {}, empty(), [])
            self.assert_read_only(res["items"][0])

    def test_missing_target_intermediate_links_and_short_launchd_refs(self):
        folder = self.tmp / "links"
        folder.mkdir()
        target = self.tmp / "recovery/homebrew"
        target.parent.mkdir()
        target.symlink_to(self.tmp / "elsewhere")
        (folder / "brew").symlink_to(target)
        (folder / "attachments").symlink_to("../old/附件")
        agents = self.tmp / "LaunchDaemons"
        agents.mkdir()
        (agents / "run.plist").write_bytes(plistlib.dumps({
            "Label": "job", "ProgramArguments": ["/usr/bin/env", "--file=/x/run", 'cd "/a b/thing"'],
            "EnvironmentVariables": {"PATH": "/opt/task:/opt/bin"}, "StandardErrorPath": "/z/log"}))
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "1 launchd")):
            ctx = policy.collect_safety_context()
        self.assertFalse(ctx["issues"])
        for p in (target, target.parent, self.tmp / "old", self.tmp / "elsewhere/bin"):
            self.assertTrue(policy.evaluate_safety(p, ctx)["symlink_refs"])
        for p in ("/x", "/x/run/c", "/a b", "/opt/task/file", "/z/log"):
            self.assertEqual(policy.evaluate_safety(p, ctx)["launchd_refs"], ["job"])
        self.assertFalse(policy.evaluate_safety("/x/runner", ctx)["launchd_refs"])

    def test_unreadable_checks_fail_closed(self):
        folder = self.tmp / "LaunchDaemons"
        folder.mkdir()
        (folder / "broken.plist").write_text("<?xml version='1.0'?><plist>")
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("probe", 3)):
            ctx = policy.collect_safety_context()
            self.assertIn("启动项读取失败", ctx["issues"])
            self.assertIn("进程检查失败", ctx["issues"])
            row = item(self.tmp / "app", ctx)
            self.assertTrue(row["safety"]["hard_protected"])
            self.assertFalse(scan.tool_check_active_locks(row["path"], ctx)["ok"])
        res = scan.merge_and_clamp_v3(VOLUME, [row], MODEL, {}, ctx, [])
        self.assert_read_only(res["items"][0])
        self.assertIn("仅供查看", res["summary"])

    def installer(self):
        f = self.tmp / "update.dmg"
        f.write_bytes(b"test data")
        self.stack.enter_context(patch.object(policy, "INSTALLER_OWNERS", {self.tmp: ("Test.app",)}))
        self.stack.enter_context(patch.object(executor, "collect_safety_context", return_value=empty()))
        self.stack.enter_context(patch.object(policy.time, "time", return_value=time.time() + 8*86400))
        self.stack.enter_context(patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1, b"", b"")))
        return f, dict(item(f), is_dir=False, identity=file_identity(f.lstat()))

    def test_positive_file_and_vetoes(self):
        f, row = self.installer()
        res = scan.merge_and_clamp_v3(VOLUME, [row], {}, {}, empty(), [])
        self.assertTrue(res["items"][0]["can_trash"])
        self.assertFalse(res["items"][0]["can_offload"])
        self.assertTrue(executor.preflight_trash(str(f), row["identity"])["ok"])
        for veto in [{"tier": "review"}, {"risk": "project"}, {"recommended_action": "keep"},
                     {"recommended_action": "command"}, {"tier": "protected"}]:
            result = scan.merge_and_clamp_v3(VOLUME, [row], {"items": [dict(veto, id=row["id"])]}, {}, empty(), [])
            self.assert_read_only(result["items"][0])
        for flag in ("shared_links", "partial"):
            res = scan.merge_and_clamp_v3(VOLUME, [dict(row, **{flag: True})], MODEL, {}, empty(), [])
            self.assert_read_only(res["items"][0])
        with patch.object(policy, "MIN_CACHE_AGE", 10*86400):
            self.assertFalse(executor.preflight_trash(str(f), row["identity"])["ok"])
        self.assertFalse(executor.preflight_trash(str(f), None)["ok"])

    def test_preflight_rechecks_service_process_link_and_file(self):
        f, row = self.installer()
        for key, data in (("launchd_paths", {policy._key(f): {"new.service"}}),
                          ("symlink_targets", {policy._key(f): {"new.link"}}),
                          ("running_cmds", [f"python {f}"]), ("running_cmds", ["/Applications/Test.app/worker"]),
                          ("issues", ["无法核对依赖"])):
            with patch.object(executor, "collect_safety_context", return_value={**empty(), key: data}):
                self.assertFalse(executor.preflight_trash(str(f), row["identity"])["ok"])
        for ret in ((0, b"p12", b""), (1, b"", b"warning"), (2, b"", b"")):
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], *ret)):
                self.assertFalse(executor.preflight_trash(str(f), row["identity"])["ok"])
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 3)):
            self.assertFalse(executor.preflight_trash(str(f), row["identity"])["ok"])
        f.write_bytes(b"changed")
        self.assertFalse(executor.preflight_trash(str(f), row["identity"])["ok"])
        os.link(f, self.tmp / "other")
        self.assertFalse(executor.preflight_trash(str(f), file_identity(f.lstat()))["ok"])

    def test_media_can_only_move_and_new_dependency_blocks_offload(self):
        f = self.tmp / "video.mov"
        f.write_bytes(b"personal")
        row = dict(item(f), is_dir=False, identity=file_identity(f.lstat()))
        dst = self.tmp / "copy"
        self.stack.enter_context(patch.object(policy, "MEDIA_DIRS", {self.tmp}))
        self.stack.enter_context(patch.object(executor, "FORBIDDEN_OFFLOAD_PREFIXES", ()))
        self.stack.enter_context(patch.object(executor, "CACHE_DIR", self.tmp))
        self.stack.enter_context(patch.object(executor, "OFFLOAD_LEDGER", self.tmp / "ledger.json"))
        self.stack.enter_context(patch.object(executor, "_destination", return_value=dst))
        self.stack.enter_context(patch.object(executor, "_copy", side_effect=lambda *a: dst.write_bytes(f.read_bytes())))
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1, b"", b"")):
            res = scan.merge_and_clamp_v3(VOLUME, [row], {}, {}, empty(), [])
            self.assertTrue(res["items"][0]["can_offload"])
            self.assertFalse(res["items"][0]["can_trash"])
            self.assert_read_only(scan.merge_and_clamp_v3(VOLUME, [row], MODEL, {}, empty(), [])["items"][0])
            late = {**empty(), "launchd_paths": {policy._key(f): {"new.service"}}}
            with patch.object(executor, "collect_safety_context", side_effect=[empty(), late]):
                result = executor.cmd_offload(str(f), "/Volumes/Dest", "trash", False, row["identity"])
            self.assertFalse(result["ok"])
            self.assertIn("new.service", result["error"])
            self.assertEqual(f.read_bytes(), dst.read_bytes())
            executor._move_to_macos_trash.assert_not_called()

    def test_legacy_and_qa_do_not_repeat_untrusted_advice(self):
        row = item(policy.HOME / ".codex/sessions")
        result = scan.merge_and_clamp_v3(VOLUME, [row], MODEL, {}, empty(), [])
        data = {**result, "volume": VOLUME, "schema_version": 4}
        for raw in (BAD, json.dumps(dict(topic="items", indices=[0, -1, "bad"], advice=BAD))):
            with patch("sys.stdin", io.StringIO(json.dumps(data))), patch.object(
                    scan, "call_gemini_gateway", return_value=(raw, None, {})):
                answer = scan.run_ask("可以删吗", "-", "test")["answer"]
            self.assertNotIn(BAD, answer)
            self.assertIn("保留", answer)
        data.update(schema_version=3, headline=BAD, summary=BAD)
        with patch("sys.stdin", io.StringIO(json.dumps(data))):
            self.assertFalse(scan.run_ask("能删吗", "-", "test")["ok"])
        self.assertNotIn(BAD, scan.render_markdown(data))

    def test_safety_context_cache_invalidation_on_plist_change(self):
        plist_dir = self.tmp / "LaunchAgents"
        link_dir = self.tmp / "links"
        target_dir = self.tmp / "svc_target"
        plist_dir.mkdir()
        link_dir.mkdir()
        target_dir.mkdir()
        pl = plist_dir / "com.test.svc.plist"
        pl.write_text('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                      f'<key>Label</key><string>com.test.svc</string>'
                      f'<key>ProgramArguments</key><array><string>{target_dir}/bin</string></array>'
                      '</dict></plist>', encoding="utf-8")
        ps_out = subprocess.CompletedProcess([], 0, "100 /usr/bin/python3 worker.py\n", "")
        with patch.object(policy, "PLIST_DIRS", (plist_dir,)), \
             patch.object(policy, "LINK_DIRS", (link_dir,)), \
             patch.object(subprocess, "run", return_value=ps_out):
            ctx1 = policy.collect_safety_context()
            ev1 = policy.evaluate_safety(str(target_dir / "bin"), ctx1)
            self.assertIn("com.test.svc", ev1["launchd_refs"])
            # Second call hits static cache
            ctx2 = policy.collect_safety_context()
            self.assertEqual(ctx2["launchd_index"], ctx1["launchd_index"])
            # Update plist to point at a new path -> cache must invalidate immediately
            new_target = self.tmp / "svc_target_2"
            new_target.mkdir()
            pl.write_text('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                          f'<key>Label</key><string>com.test.svc2</string>'
                          f'<key>ProgramArguments</key><array><string>{new_target}/bin2</string></array>'
                          '</dict></plist>', encoding="utf-8")
            ctx3 = policy.collect_safety_context()
            ev3 = policy.evaluate_safety(str(new_target / "bin2"), ctx3)
            self.assertIn("com.test.svc2", ev3["launchd_refs"])

    def load(self, **config):
        path = self.tmp / "safety_policy.json"
        path.write_text(json.dumps(config))
        return policy._load_studio_policy(path)

    def test_agent_homes_protected_and_never_offloaded(self):
        for name in (".cursor", ".agents"):
            self.assertIn(str(policy.HOME / name), policy.SERVICE_TREES)
            self.assertTrue(path_privacy.blocked_name(name))
            self.assertTrue(path_privacy.is_blocked_sensitive_path(f"~/{name}/skills/x"))
        for name in (".cursor", ".agents", ".claude", ".codex", ".slock", ".gemini", "Library/Containers",
                     "Library/Group Containers"):
            for path in (policy.HOME / name, policy.HOME / name / "child"):
                with self.subTest(path=path):
                    self.assertTrue(policy.evaluate_safety(path, empty())["hard_protected"])
                    # Even a forged clean verdict cannot authorize the move.
                    clean = dict(hard_protected=False, hard_reason="", active_procs=[], symlink_refs=[], launchd_refs=[])
                    with self.assertRaisesRegex(ValueError, "禁止整目录外移"):
                        policy.check_dir_offload(path, {}, clean, reviewed=True, partial=False)

    def test_no_machine_paths_in_sources(self):
        root = Path(__file__).resolve().parents[1]
        for source in (*root.glob("scanner/*.py"), *root.glob("v2/ui/*.[hm]")):
            text = source.read_text(encoding="utf-8")
            for private in ("SN580X", "GPFS", "a1234", "工作室 IP 维护"):
                self.assertNotIn(private, text, source.name)
        defaults, invalid = policy._load_studio_policy(self.tmp / "missing.json")
        self.assertFalse(invalid)
        for key in ("project_roots", "service_trees", "link_dirs", "recovery_prefixes"):
            self.assertFalse([p for p in defaults[key] if p.startswith("/Volumes/")])

    def test_recovery_matches_any_volume_by_component(self):
        for path in ("/Volumes/Other Disk/MacMini-恢复-20270101", "/Volumes/X/macmini-恢复-a/b/c",
                     "/System/Volumes/Data/Volumes/X/MacMini-恢复-1/工具"):
            self.assertIn("恢复目录", policy.evaluate_safety(path, empty())["hard_reason"], path)
        for path in ("/Volumes/X/sub/MacMini-恢复-1", "/Volumes/X/旧MacMini-恢复-1", "/Volumes/X/MacMini-备份",
                     "/Volumes/MacMini-恢复-1/file"):
            self.assertFalse(policy.evaluate_safety(path, empty())["hard_protected"], path)

    def test_discovery_follows_mounted_volumes(self):
        disk = self.tmp / "Disk [1]"
        for name in ("coding/03-平台/repo", "coding/plain", "服务器", "Users/someone/Desktop/Coding"):
            (disk / name).mkdir(parents=True)
        (disk / "coding/04-link").symlink_to(disk / "服务器")
        bare = self.tmp / "Bare"
        bare.mkdir()
        volumes = self.stack.enter_context(patch.object(policy, "_local_volumes", return_value=[str(bare)]))
        self.assertEqual(policy._discover_studio(), dict(project_roots=[], service_trees=[], link_dirs=[]))
        ps = subprocess.CompletedProcess([], 0, "1 launchd")
        paths = [disk / "coding/repo", disk / "服务器/a", disk / "Users/someone/Desktop/Coding/x"]
        with patch.object(subprocess, "run", return_value=ps):
            ctx = policy.collect_safety_context()
            self.assertFalse(any(policy.evaluate_safety(p, ctx)["hard_protected"] for p in paths))
            # A disk mounted later is protected without restarting the process.
            volumes.return_value = [str(bare), str(disk)]
            ctx = policy.collect_safety_context()
        self.assertEqual(policy._discover_studio()["link_dirs"], [str(disk / "coding/03-平台")])
        for path in paths:
            self.assertTrue(policy.evaluate_safety(path, ctx)["hard_protected"], path)
        self.assertFalse(policy.evaluate_safety(disk / "other", ctx)["hard_protected"])

    def test_local_volume_table_matches_mounts(self):
        mounts = subprocess.run(["/sbin/mount"], capture_output=True, text=True, check=True).stdout
        for path in policy._local_volumes():
            self.assertTrue(os.path.ismount(path), path)
            self.assertIn(f" on {path} (", mounts)
        with patch.object(policy.ctypes, "CDLL", side_effect=OSError("unavailable")):
            self.assertLessEqual(set(policy._local_volumes()), {str(p) for p in Path("/Volumes").iterdir()})

    def test_policy_extended_keys(self):
        parsed, invalid = self.load(
            project_roots=["/Volumes/Any/work"], service_trees=["~/svc"], link_dirs=["/opt/links"],
            recovery_prefixes=["/Volumes/Any/Old-"], protected_globs=["交付*"], render_temp_dirs=["~/Renders/tmp/"],
            render_artifact_globs=["pass_*.exr"], vps_script="~/bin/quota.sh",
            alerts=dict(disk_warn_gb=80, disk_crit_gb=20.5, nas_warn_pct=85, nas_crit_pct=95,
                        nas_min_free_pct=10, uptime_warn_days=14))
        self.assertFalse(invalid)
        self.assertEqual(parsed["project_roots"], ("/Volumes/Any/work",))
        self.assertIn(str(policy.HOME / "svc"), parsed["service_trees"])
        self.assertIn(str(policy.HOME / "中台工作"), parsed["service_trees"])
        self.assertEqual(parsed["recovery_prefixes"], ("/Volumes/Any/Old-",))
        # Protection rules are additive. Cleanup patterns are replaced so a user can narrow them.
        self.assertEqual(parsed["protected_globs"], policy._PROTECTED_GLOBS + ("交付*",))
        self.assertEqual(parsed["render_artifact_globs"], ("pass_*.exr",))
        self.assertEqual(parsed["render_temp_dirs"], (str(policy.HOME / "Renders/tmp"),))
        self.assertEqual(parsed["vps_script"], str(policy.HOME / "bin/quota.sh"))
        self.assertEqual(parsed["alerts"]["disk_crit_gb"], 20.5)

    def test_policy_rejects_unsafe_values(self):
        defaults = policy._load_studio_policy(self.tmp / "missing.json")[0]
        self.assertEqual(defaults["render_temp_dirs"], ())
        self.assertEqual(defaults["render_artifact_globs"], ("overlay*rgba*.mov", "overlay_chunks", "*_rgba_tmp*.mov"))
        self.assertEqual(defaults["alerts"], {})
        bad = [dict(unknown=1), dict(project_roots="/a"), dict(service_trees=["relative"])]
        bad += [dict(protected_globs=v) for v in ("*.x", [1], [""], ["a/b"], ["a\0b"], [".."], [" x"], ["x" * 256])]
        bad += [dict(render_artifact_globs=v) for v in (["*"], ["?*"], ["[a-z]*"], ["../*.mov"], {})]
        bad += [dict(render_temp_dirs=v) for v in (["/"], ["~/"], ["/Volumes/Any"], ["~/a/../.."], ["tmp"], [None])]
        bad += [dict(alerts=v) for v in ([], dict(other=1), dict(disk_warn_gb=True), dict(disk_warn_gb="5"),
                                         dict(nas_warn_pct=101), dict(nas_min_free_pct=-1), dict(disk_crit_gb=float("nan")),
                                         dict(disk_warn_gb=10 ** 400), dict(uptime_warn_days=0))]
        bad += [dict(vps_script=v) for v in ("quota.sh", 3, None, "/a\0b")]
        for config in bad:
            with self.subTest(config=str(config)[:80]):
                self.assertEqual(self.load(**config), (defaults, True))

    def test_policy_view_is_read_only(self):
        view = policy.get_safety_policy()
        self.assertEqual(view["protected_globs"], policy.protected_globs())
        self.assertIs(type(view["invalid"]), bool)
        for target in (view, view["alerts"]):
            with self.assertRaises(TypeError):
                target["protected_globs"] = ()

    def test_protected_content_blocks_directory_offload(self):
        movies = self.tmp / "Movies"
        self.stack.enter_context(patch.object(policy, "DATA_ROOTS", (movies,)))
        idle = self.stack.enter_context(patch.object(policy, "require_native_idle"))

        def check(folder):
            return policy.check_dir_offload(folder, file_identity(folder.lstat()),
                                            policy.evaluate_safety(folder, empty()), reviewed=True, partial=False)

        plain = movies / "素材 01"
        (plain / "sub").mkdir(parents=True)
        (plain / "sub/a.mov").write_bytes(b"x")
        check(plain)
        idle.assert_called_once()
        files = ("成片v2.mov", "原材料.txt", "Edit.PRPROJ", "cut.fcpxml", "grade.drp", "shot.aep", "scene.blend",
                 "model.C4D", "draft_content.json", "tool.py", "tool.mjs", "app.ts", "run.sh", "index.db")
        for i, name in enumerate((*files, ".git/", "成片合集/", "原材料/", "Event.fcpbundle/")):
            with self.subTest(name=name):
                folder = movies / f"case{i}"
                target = folder / "nested" / name
                target.parent.mkdir(parents=True)
                target.mkdir() if name.endswith("/") else target.write_bytes(b"x")
                if not name.endswith("/"):
                    self.assertFalse(target.stat().st_mode & 0o111)
                with self.assertRaisesRegex(ValueError, "命中规则 .*禁止整目录外移"):
                    check(folder)
        # The folder itself and a parent inside the same data root count too.
        (movies / "成片 2027/镜头").mkdir(parents=True)
        for folder in (movies / "成片 2027", movies / "成片 2027/镜头"):
            with self.assertRaisesRegex(ValueError, "成片"):
                check(folder)
        self.assertEqual(policy.protected_glob_match("成片"), "成片*")
        self.assertIsNone(policy.protected_glob_match("非成片.mov"))

    def test_apfs_case_insensitive_and_nfc_hard_protected(self):
        # Undo setUp's empty HARD_PROTECTED_PREFIXES patch to exercise the real prefixes.
        real_prefixes = ("/System/", "/usr/", "/bin/", "/sbin/", "/private/", "/tmp/", "/Library/", "/Applications/")
        with patch.object(policy, "HARD_PROTECTED_PREFIXES", real_prefixes):
            for path in ("/Volumes", "/VOLUMES", "/System/Volumes/Data/Volumes",
                         "/system/Library/CoreServices", "/LIBRARY/Preferences",
                         "/System/Volumes/Data/LIBRARY/Caches", "/applications/Safari.app",
                         "/APPLICATIONS/tool", "/PRIVATE/var/foo", str(policy.HOME / "DESKTOP")):
                with self.subTest(path=path):
                    ev = policy.evaluate_safety(path, empty())
                    self.assertTrue(ev["hard_protected"], path)
                    self.assertIn("根目录", ev["hard_reason"], path)
            # Component boundary: /system2 must NOT match /System/
            self.assertFalse(policy.evaluate_safety("/system2/file", empty())["hard_protected"])

        # Case-insensitive & NFC matching for running_cmds, running_apps, and INSTALLER_OWNERS.
        target = self.tmp / "Cafe\u0301.mov"
        target.write_bytes(b"x")
        installer_root = self.tmp / "CacheRoot"
        installer_root.mkdir()
        pkg = installer_root / "update.dmg"
        pkg.write_bytes(b"y")
        comm_out = subprocess.CompletedProcess([], 0, "100 /Applications/MyApp.app/Contents/MacOS/MyApp\n200 /usr/bin/tool\n", "")
        args_out = subprocess.CompletedProcess(
            [], 0,
            f"100 /Applications/MyApp.app/Contents/MacOS/MyApp {str(self.tmp).upper()}/CAF\u00c9.MOV\n"
            f"200 /Applications/JianyingPro.app/Contents/MacOS/JianyingPro\n",
            "",
        )
        with patch.object(policy, "INSTALLER_OWNERS", {installer_root: ("Jianying",)}), \
             patch.object(subprocess, "run", side_effect=[comm_out, args_out]):
            ctx = policy.collect_safety_context()
        self.assertIn("MyApp", policy.evaluate_safety(str(target), ctx)["active_procs"])
        self.assertIn("相关软件或更新程序仍在运行",
                      policy.evaluate_safety(str(installer_root).upper() + "/UPDATE.DMG", ctx)["hard_reason"])
        with patch.object(policy, "HARD_PROTECTED_PREFIXES", ()):
            ev_app = policy.evaluate_safety("/applications/MYAPP.APP", ctx)
            self.assertTrue(ev_app["active_procs"])

    def test_file_action_and_check_file_protected_globs_ancestors_and_dotfiles(self):
        desktop = self.tmp / "Desktop"
        final_dir = desktop / "成片_终版"
        final_dir.mkdir(parents=True)
        clip_leaf = desktop / "成片_客户终版.mov"
        clip_nested = final_dir / "1.mov"
        hidden_mov = desktop / ".hidden.mov"
        plain_mov = desktop / "raw_clip.mov"
        for f in (clip_leaf, clip_nested, hidden_mov, plain_mov):
            f.write_bytes(b"data")

        self.assertEqual(policy.protected_glob_match("~/Desktop/成片_终版/1.mov"), "成片*")
        self.assertEqual(policy.protected_glob_match("~/Desktop/成片_客户终版.mov"), "成片*")
        self.assertEqual(policy.protected_glob_match(Path(clip_nested)), "成片*")
        # Dual-side NFC + casefold matching on custom globs
        with patch.object(policy, "_PROTECTED_GLOB_KEYS", (("caf\u00e9*", "CAF\u00c9*"),)):
            self.assertEqual(policy.protected_glob_match(str(desktop / "CAFE\u0301_dir/1.mov")), "CAF\u00c9*")

        with patch.object(policy, "MEDIA_DIRS", {desktop, final_dir}):
            self.assertEqual(policy.file_action(str(clip_leaf)), "keep")
            self.assertEqual(policy.file_action(str(clip_nested)), "keep")
            self.assertEqual(policy.file_action(str(hidden_mov)), "keep")
            self.assertEqual(policy.file_action(str(plain_mov)), "move_external")

            clean_safety = dict(hard_protected=False, hard_reason="", active_procs=[], symlink_refs=[], launchd_refs=[])
            for protected_file in (clip_leaf, clip_nested):
                with self.subTest(path=protected_file.name):
                    with self.assertRaises(ValueError):
                        policy.check_file(str(protected_file), file_identity(protected_file.lstat()),
                                          "move_external", clean_safety)
                    # Even if file_action were bypassed, check_file enforces _reject_protected_content.
                    with patch.object(policy, "file_action", return_value="move_external"):
                        with self.assertRaisesRegex(ValueError, "命中规则 成片\\*"):
                            policy.check_file(str(protected_file), file_identity(protected_file.lstat()),
                                              "move_external", clean_safety)

            # Verify lsof fallback passes -b on allowed plain file
            with patch.object(subprocess, "run",
                              return_value=subprocess.CompletedProcess([], 1, b"", b"")) as run_lsof:
                policy.check_file(str(plain_mov), file_identity(plain_mov.lstat()), "move_external", clean_safety)
            self.assertEqual(run_lsof.call_args[0][0][:4], ["/usr/sbin/lsof", "-w", "-nP", "-F"])

        # Sensitive dotfiles are protected everywhere; .DS_Store / ._* are not blanket-blocked.
        for dot in (".git", ".ssh", ".env", ".env.local", ".aws", ".gnupg"):
            with self.subTest(dot=dot):
                self.assertTrue(policy.evaluate_safety(str(desktop / "proj" / dot), empty())["hard_protected"])
                self.assertIsNotNone(policy.protected_glob_match(str(desktop / "proj" / dot / "x")))
        self.assertFalse(policy.evaluate_safety(str(desktop / ".DS_Store"), empty())["hard_protected"])
        self.assertFalse(policy.evaluate_safety(str(desktop / "._clip"), empty())["hard_protected"])
        self.assertIsNone(policy.protected_glob_match(".DS_Store"))

    def test_parse_pins_allows_top_level_applications_app_only(self):
        parsed = policy.parse_pins({"version": 1, "keep_paths": ["/Applications/Foo.app"], "protected_dirs": []})
        self.assertEqual(parsed["keep_paths"], ("/Applications/Foo.app",))
        parsed_upper = policy.parse_pins({"keep_paths": ["/Applications/Bar.APP"]})
        self.assertEqual(parsed_upper["keep_paths"], ("/Applications/Bar.APP",))
        for bad in ("/Applications/Foo", "/Applications/.app", "/Applications", "/Users/me",
                    "/Users/me.app", "/Volumes/Disk", "/Volumes/Disk.app"):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    policy.parse_pins({"keep_paths": [bad]})

    def test_recovery_prefixes_enforce_component_boundary(self):
        with patch.object(policy, "_RECOVERY_PREFIXES", ("/volumes/disk/old-recovery",)):
            self.assertTrue(policy.evaluate_safety("/Volumes/Disk/Old-Recovery", empty())["hard_protected"])
            self.assertTrue(policy.evaluate_safety("/Volumes/Disk/Old-Recovery/sub", empty())["hard_protected"])
            self.assertFalse(policy.evaluate_safety("/Volumes/Disk/Old-Recovery2/sub", empty())["hard_protected"])
            self.assertFalse(policy.evaluate_safety("/Volumes/Disk/Old-Recovery-extra", empty())["hard_protected"])

    def test_dynamic_safety_policy_reload(self):
        pol_file = self.tmp / "safety_policy.json"
        pol_file.write_text(json.dumps({"protected_globs": ["初始保护*"]}), encoding="utf-8")
        pol_file.chmod(0o600)
        with patch.object(policy, "POLICY_PATH", pol_file):
            self.assertIn("初始保护*", policy.get_safety_policy()["protected_globs"])
            self.assertEqual(policy.protected_glob_match("~/Desktop/初始保护_01/a.mov"), "初始保护*")
            self.assertIsNone(policy.protected_glob_match("~/Desktop/新增绝密_01/a.mov"))
            # Modify file on disk -> picked up without restart.
            pol_file.write_text(json.dumps({
                "protected_globs": ["新增绝密*"],
                "recovery_prefixes": ["/Volumes/Ext/BackupRoot"],
            }), encoding="utf-8")
            pol_file.chmod(0o600)
            self.assertIn("新增绝密*", policy.get_safety_policy()["protected_globs"])
            self.assertEqual(policy.protected_glob_match("~/Desktop/新增绝密_01/a.mov"), "新增绝密*")
            self.assertTrue(policy.evaluate_safety("/Volumes/Ext/BackupRoot/x", empty())["hard_protected"])
            self.assertFalse(policy.evaluate_safety("/Volumes/Ext/BackupRoot2/x", empty())["hard_protected"])

    def test_path_privacy_quoted_cli_secrets_and_trailing_slash_home(self):
        samples = (
            ('--token "super secret" --next', ("super secret",), '--token "[redacted]" --next'),
            ("--password 'my pw' next", ("my pw",), "--password '[redacted]' next"),
            ('--token "sec\\"ret val" end', ("sec", "ret"), '--token "[redacted]" end'),
            ('{"client_secret": "a\\"b\\\\c"}', ("a\\", "b\\"), '{"client_secret": "[redacted]"}'),
            ("run --api-key ZZZ999 --fast", ("ZZZ999",), "run --api-key [redacted] --fast"),
        )
        for raw, gone, expected in samples:
            with self.subTest(raw=raw):
                clean = path_privacy.redact_secrets(raw)
                self.assertEqual(clean, expected)
                for secret in gone:
                    self.assertNotIn(secret, clean)
                self.assertEqual(path_privacy.redact_secrets(clean), clean)

        doc = {
            "home_lower": "/users/alice/Movies/a.mov",
            "home_exact": "/Users/Alice/Desktop/b.mov",
            "label": "com.alice.worker",
            "other": "/Users/alice2/x",
            "cmd": '--token "t o k" --password \'p w\'',
        }
        clean_tree = path_privacy.redact_tree(doc, "/Users/Alice/")
        self.assertEqual(clean_tree["home_lower"], "~/Movies/a.mov")
        self.assertEqual(clean_tree["home_exact"], "~/Desktop/b.mov")
        self.assertEqual(clean_tree["label"], "com.[user].worker")
        self.assertEqual(clean_tree["other"], "/Users/alice2/x")
        self.assertNotIn("t o k", clean_tree["cmd"])
        self.assertNotIn("p w", clean_tree["cmd"])
        # Root home "/" must not replace path slashes.
        self.assertEqual(path_privacy.redact_tree({"p": "/Users/Alice/x"}, "/"), {"p": "/Users/Alice/x"})


class LinkEvidence(unittest.TestCase):
    """issues locks every action, so it must name real gaps only and still name all of them."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.tmp = Path(scratch.name).resolve()

    def links(self, *folders):
        data = policy._collect_static_safety((), folders)
        return {k: set(v) for k, v in data["symlink_targets"].items()}, data["issues"]

    def targets(self, *folders):
        found, issues = self.links(*folders)
        self.assertEqual(issues, ())
        return set(found)

    def test_relative_link_starts_at_the_real_folder(self):
        store = self.tmp / "disk/store/skills"
        (self.tmp / "disk/store/shared").mkdir(parents=True)
        store.mkdir()
        (store / "a").symlink_to("../shared")
        alias = self.tmp / "home/.claude/skills"
        alias.parent.mkdir(parents=True)
        alias.symlink_to(store)
        found, issues = self.links(alias)
        real, lexical = (policy._key(p) for p in (self.tmp / "disk/store/shared", self.tmp / "home/.claude/shared"))
        self.assertEqual(issues, ())
        self.assertIn(real, found)
        self.assertNotIn(lexical, found)
        self.assertEqual(found[real], {policy.tilde_path(str(alias / "a"))})  # Named by the path the user knows.
        verdict = policy.evaluate_safety(self.tmp / "disk/store/shared", dict(empty(), symlink_targets=found))
        self.assertTrue(verdict["hard_protected"])

    def test_what_is_no_folder_is_skipped(self):
        plain, loop, dangling = self.tmp / "plain", self.tmp / "loop", self.tmp / "dangling"
        plain.write_text("x")
        loop.symlink_to(loop)
        dangling.symlink_to(self.tmp / "gone")
        with patch.object(policy.os, "scandir", side_effect=AssertionError("scandir")):
            self.assertEqual(self.targets(plain, loop, dangling, self.tmp / "absent", plain / "below"), set())

    def test_one_vanished_entry_does_not_lock_the_disk(self):
        folder = self.tmp / "links"
        folder.mkdir()
        for name in ("kept", "moved"):
            (folder / name).symlink_to(self.tmp / f"target-{name}")
        real, reads = os.readlink, []

        def racing(path, *args, **kwargs):
            if os.path.basename(path) == "moved":
                reads.append(path)
                os.rename(path, folder / "renamed")
                raise FileNotFoundError(2, "gone", path)
            return real(path, *args, **kwargs)

        with patch.object(policy.os, "readlink", side_effect=racing):
            found = self.targets(folder)
        self.assertEqual(len(reads), 1)
        # Both are known: the one that stayed, and the one found again under its new name.
        self.assertLessEqual({policy._key(self.tmp / "target-kept"), policy._key(self.tmp / "target-moved")}, found)

    def test_constant_change_is_bounded(self):
        folder = self.tmp / "links"
        folder.mkdir()
        (folder / "kept").symlink_to(self.tmp / "target")
        (folder / "busy").symlink_to(self.tmp / "other")
        real, reads = os.readlink, []

        def racing(path, *args, **kwargs):
            if os.path.basename(path) == "busy":
                reads.append(path)
                raise FileNotFoundError(2, "gone", path)
            return real(path, *args, **kwargs)

        with patch.object(policy.os, "readlink", side_effect=racing):
            self.assertIn(policy._key(self.tmp / "target"), self.targets(folder))
        self.assertEqual(len(reads), policy._LINK_PASSES)

    def test_unreadable_evidence_still_locks(self):
        folder = self.tmp / "links"
        folder.mkdir()
        (folder / "a").symlink_to(self.tmp / "target")
        with patch.object(policy.os, "readlink", side_effect=PermissionError(13, "denied")):
            self.assertEqual(self.links(folder)[1], ("软链目录不可读",))
        # The failure left no trace on disk. It must not stay in the cache either.
        self.assertIn(policy._key(self.tmp / "target"), self.targets(folder))
        folder.chmod(0)
        self.addCleanup(folder.chmod, 0o700)
        self.assertEqual(self.links(folder)[1], ("软链目录不可读",))

    def test_invalid_policy_still_locks_everything(self):
        path = self.tmp / "safety_policy.json"
        path.write_text("{")
        self.addCleanup(policy._refresh_policy)
        with patch.object(policy, "POLICY_PATH", path):
            policy._refresh_policy()
            self.assertTrue(policy.get_safety_policy()["invalid"])
            self.assertTrue(policy.evaluate_safety(self.tmp / "x", empty())["hard_protected"])

    def test_skill_folders_are_searched(self):
        for name in (".claude/skills", ".agents/skills"):
            self.assertIn(policy.HOME / name, policy._BASE_LINK_DIRS)
            self.assertIn(str(policy.HOME / name), list(map(str, policy.LINK_DIRS)))

    def test_mounting_a_disk_renews_the_discovery(self):
        path, disk = self.tmp / "missing.json", self.tmp / "Disk"
        (disk / "coding/03-平台/repo").mkdir(parents=True)
        self.addCleanup(policy._refresh_policy)
        with patch.object(policy, "POLICY_PATH", path), patch.object(policy, "_local_volumes", return_value=[]) as volumes:
            before = policy._policy_stat_sig()
            self.assertFalse([p for p in policy.get_safety_policy()["project_roots"] if p.startswith(str(disk))])
            volumes.return_value = [str(disk)]
            self.assertNotEqual(policy._policy_stat_sig(), before)
            self.assertTrue([p for p in policy.get_safety_policy()["project_roots"] if p.startswith(str(disk))])
            volumes.return_value = []
            self.assertEqual(policy._policy_stat_sig(), before)
            self.assertFalse([p for p in policy.get_safety_policy()["project_roots"] if p.startswith(str(disk))])

    def test_reason_does_not_name_private_folders(self):
        folder = self.tmp / "data"
        folder.mkdir()
        ctx = dict(empty(), symlink_targets={policy._key(folder): {"~/.claude/skills/客户甲-报价", "~/Desktop/素材"}})
        reason = policy.evaluate_safety(folder, ctx)["hard_reason"]
        self.assertNotIn("客户甲", reason)
        self.assertIn("~/.claude/…", reason)
        self.assertIn("~/Desktop/素材", reason)

    def test_lock_helper_exit_status_comes_first(self):
        def run(code, out):
            return patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], code, out, b""))

        with patch.object(policy, "helper_path", return_value="/x/mp_locks"):
            for code in (-9, 2, 139):
                with run(code, b""), self.assertRaisesRegex(ValueError, f"异常退出（{code}）"):
                    policy.lock_holders(self.tmp)
            with run(0, b"half a rep"), self.assertRaisesRegex(ValueError, "^(?!.*Expecting)"):
                policy.lock_holders(self.tmp)


class Privacy(unittest.TestCase):
    def test_account_name_leaves_field_names_alone(self):
        doc = {"data": {"path": "/Users/data/Movies/a", "label": "com.data.agent"}, "user_data": 1,
               "/Users/data/Movies": 2, "com.data.agent": 3}
        self.assertEqual(path_privacy.redact_tree(doc, "/Users/data"), {
            "data": {"path": "~/Movies/a", "label": "com.[user].agent"}, "user_data": 1,
            "~/Movies": 2, "com.[user].agent": 3})

    def test_wxid_stops_at_its_own_characters(self):
        for text, expected in (("~/x/wxid_ab-C_1的聊天记录/a", "的聊天记录/a"), ("wxid_abc，共 3 项", "，共 3 项"),
                               ("WXID_abc123/msg", "/msg")):
            clean = path_privacy.redact_secrets(text)
            self.assertTrue(clean.endswith(expected), clean)
            self.assertNotRegex(clean.casefold(), "wxid_[a-z0-9]")

    def test_key_means_a_credential(self):
        for text in ("hotkey=cmd+shift+4", "primary_key=user_id", "foreign_key: order_id", "keyboard=ABC",
                     '{"hotkey": "cmd+k"}', "monkey=1", "cache_key=abc123", "sortKey=name"):
            self.assertEqual(path_privacy.redact_secrets(text), text)
        for text in ("API_KEY=hunter22", "OPENAI_KEY=hunter22", "access_key: hunter22", "accessKeyId=hunter22",
                     "--key hunter22", "key=hunter22", '{"private_key": "hunter22"}', "openaiKey=hunter22"):
            self.assertNotIn("hunter22", path_privacy.redact_secrets(text), text)
        self.assertEqual(path_privacy.redact_tree({"hotkey": "cmd+k", "primary_key": "id", "api_key": "x"}),
                         {"hotkey": "cmd+k", "primary_key": "id", "api_key": "[redacted]"})

    def test_model_files_are_not_credentials(self):
        for name in ("tokenizer.json", "tokenizer_config.json", "cl100k_base.tiktoken", "special_tokens_map.json",
                     "added_tokens.json", "Tokenizer.model", "tiktoken"):
            self.assertFalse(path_privacy.blocked_name(name), name)
        for name in ("token", "token.json", "access_token.txt", "tokens.db", "tokenizer_secret.json", "auth.json",
                     "tokenizer.key", ".env", "my_token_tokenizer.json"):
            self.assertTrue(path_privacy.blocked_name(name), name)

    def test_shown_path_stops_at_the_private_folder(self):
        for path, shown in (("~/.claude/skills/客户甲", "~/.claude/…"), ("~/Desktop/素材", "~/Desktop/素材"),
                            ("/Volumes/Disk/成片/a.mov", "/Volumes/Disk/成片/a.mov")):
            self.assertEqual(path_privacy.shown_path(path), shown)

    def test_readers_leave_no_bytecode(self):
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        with tempfile.TemporaryDirectory() as scratch:  # Python stores a module before running its first line.
            for name in ("scan_tree", "offload_checks", "scan_io"):
                out = subprocess.run([sys.executable, "-c", f"import sys, {name}; print(sys.dont_write_bytecode)"],
                                     cwd=Path(__file__).resolve().parents[1] / "scanner", capture_output=True, text=True,
                                     timeout=30, env=dict(env, PYTHONPYCACHEPREFIX=scratch))
                self.assertEqual(out.stdout.strip(), "True", (name, out.stderr))


if __name__ == "__main__":
    unittest.main()
