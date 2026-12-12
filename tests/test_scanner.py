from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import agent_tools
import apfs_ledger as ledger
import offload_checks
import safe_executor as executor
import scan_io
import scan_tree
import smart_disk_scan as scan


def context():
    return dict(launchd_paths={}, symlink_targets={}, running_apps=set(), running_cmds=[])


def volume(path):
    return dict(name="Test", path=str(path), total_bytes=1000000000, avail_bytes=600000000,
                used_bytes=400000000, total_human="1 GB", used_human="400 MB", used_pct=40,
                avail_human="600 MB", trash_human="0 B", other_volumes=[], local_snapshots=[])


class Local(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.temp = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.data = self.temp / "录屏 与项目"
        self.data.mkdir()
        self.cache = self.temp / "cache"
        for mod, name, val in [(scan, "CACHE_DIR", self.cache), (executor, "CACHE_DIR", self.cache),
                               (executor, "OFFLOAD_LEDGER", self.cache / "offload_ledger.json")]:
            self.stack.enter_context(patch.object(mod, name, val))
        self.stack.enter_context(patch.object(scan, "get_volume_overview", side_effect=volume))
        self.stack.enter_context(patch.object(scan, "collect_safety_context", side_effect=context))
        for name in ("call_gemini_gateway", "call_agy_cli_fallback"):
            self.stack.enter_context(patch.object(scan, name, side_effect=AssertionError("unexpected online call")))

    def inventory(self, paths, deadline=None, workers=1):
        return scan_tree.inventory(list(map(str, paths)), {self.data.stat().st_dev},
                                   deadline or time.monotonic() + 10, 28, 0, lambda *a: None, workers)

    def run_local(self, **kw):
        return scan.run_scan(str(self.data), "rules-only", min_mb=0, **kw)


class Scan(Local):
    def test_workspace_root_and_alias(self):
        project = self.data / "project"
        project.mkdir()
        alias = self.temp / "alias"
        alias.symlink_to(project)
        # macOS puts the entire temporary directory under a protected system prefix.
        with patch.object(scan, "PROJECTS_DIR", str(self.data)), patch.object(scan, "HARD_PROTECTED_PREFIXES", ()):
            for p in (self.data, project, alias):
                self.assertTrue(scan.evaluate_safety(str(p), context())["hard_protected"])
            for p in (project / "cache", self.temp / "sibling"):
                self.assertFalse(scan.evaluate_safety(str(p), context())["hard_protected"])

    def test_cross_worker_hardlinks(self):
        paths = [self.data / str(i) for i in range(12)]
        paths[0].write_bytes(b"abc" * 4000)
        for p in paths[1:]:
            os.link(paths[0], p)
        size = paths[0].stat().st_blocks * 512
        for workers in [1, 3]:
            rows, counts, _ = self.inventory(reversed(paths), workers=workers)
            self.assertEqual(counts["measured_bytes"], size)
            self.assertEqual(counts["duplicate_link_bytes"], size * 11)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["path"], str(paths[0]))

    def test_sparse_file_and_symlink(self):
        p = self.data / "large"
        with p.open("wb") as f:
            f.seek(1024**3)
            f.write(b"x")
        (self.data / "loop").symlink_to(self.data)
        result = self.run_local()
        self.assertEqual(result["coverage"]["measured_bytes"], p.stat().st_blocks * 512)
        self.assertEqual(result["coverage"]["candidates"], 1)
        self.assertLess(result["items"][0]["physical_bytes"], 1024**3)

    def test_nested_hardlinks_and_clone(self):
        path = self.data / "sub"
        path.mkdir()
        (path / "f").write_bytes(b"x" * 8000)
        os.link(path / "f", self.data / "f")
        clone = path / "A.code_sign_clone"
        clone.mkdir()
        (clone / "blob").write_bytes(b"x" * 12000)
        x = self.inventory([self.data])[0][0]
        self.assertEqual(x["physical_bytes"], (path / "f").stat().st_blocks * 512)
        self.assertEqual(x["skipped_clones"], 1)
        self.assertEqual(x["file_count"], 2)

    def test_cross_mount(self):
        rec = scan_tree.measure(str(self.data), {-1}, time.monotonic() + 10)
        self.assertEqual(rec["skipped_mounts"], 1)
        self.assertEqual(rec["physical_bytes"], 0)

    def test_expired_deadline_and_missing_entry(self):
        self.assertEqual(self.inventory([self.data], -1)[1]["not_started"], 1)
        self.assertTrue(scan_tree.measure(str(self.data), set(), -1)["truncated"])
        _, counts, errors = self.inventory([self.temp / "missing"])
        self.assertEqual(counts["completed"], 0)
        self.assertTrue(counts["partial"])
        self.assertEqual(len(errors), 1)

    def test_retains_top_and_tail(self):
        for n in range(1, 14):
            (self.data / str(n)).write_bytes(b"x" * (4096 * n))
        diag = self.run_local(limit=3)
        self.assertEqual([i["physical_bytes"] for i in diag["items"]], [4096 * i for i in (13, 12, 11)])
        self.assertEqual(diag["long_tail_count"], 10)
        self.assertEqual(diag["ledger"]["file_bytes"], 4096 * sum(range(1, 14)))

    def test_unreadable_dir_and_atomic_cache(self):
        (self.data / "some").write_bytes(b"ok")
        with patch.object(scan_tree.os, "scandir", side_effect=PermissionError()):
            result = self.run_local()
        self.assertTrue(result["coverage"]["partial"])
        self.assertEqual(result["coverage"]["discovery_errors"], 1)
        cached = Path(result["cache_path"])
        self.assertEqual(stat.S_IMODE(cached.stat().st_mode), 0o600)
        self.assertEqual(cached.read_bytes(), (self.cache / "last_scan_latest.json").read_bytes())
        self.assertTrue(result["generated_at"].endswith("+08:00"))
        self.assertIn("部分完成", scan.render_markdown(result))

    def test_snapshot_isolation(self):
        with patch("sys.stdin", io.StringIO('{"volume":{"name":"A"},"items":[]}')):
            self.assertEqual(scan.read_snapshot("-")["volume"]["name"], "A")
        with patch("sys.stdin", io.StringIO('{"items": []}')), self.assertRaises(ValueError):
            scan.read_snapshot("-")
        self.assertFalse(scan.run_ask("question", None, "rules-only")["ok"])

    def test_atomic_failure_preserves_previous_file(self):
        path = self.data / "result"
        path.write_bytes(b"old")
        with patch.object(scan_io.os, "replace", side_effect=OSError("full")), self.assertRaises(OSError):
            scan_io.atomic_write(path, b"new")
        self.assertEqual(path.read_bytes(), b"old")
        self.assertEqual(list(self.data.iterdir()), [path])

    def test_limits(self):
        for limit in (0, -2, 501):
            with self.assertRaises(ValueError):
                self.run_local(limit=limit)
        for size in (-1, float("inf"), float("nan")):
            with self.assertRaises(ValueError):
                scan.run_scan(str(self.data), "rules-only", min_mb=size)

    def test_probe_cached_and_bounded(self):
        for i in range(20):
            (self.data / str(i)).write_bytes(b"x" * 8000)
        snapshot = scan_tree.measure(str(self.data), set(), time.monotonic() + 10, 0, 8)
        with patch.object(scan, "tool_inspect_subtree", side_effect=AssertionError("rescan")):
            r, _ = scan._execute_readonly_tool("inspect_subtree", {"path": str(self.data), "top_k": 30},
                                              {"subtrees": {str(self.data): snapshot}})
        self.assertEqual(len(r["children"]), 8)
        self.assertEqual(r["total_children_found"], 20)
        self.assertTrue(all(row["identity"] for row in r["children"]))

    def test_probe_plan(self):
        item = {"id": "item_01", "path": "/data", "display_path": "~/data"}
        calls = [{"tool": "inspect_subtree", "args": {"path": key, "top_k": "bad"}}
                 for key in ("~/data", "item_01", "/other")]
        self.assertEqual(scan._plan_probes([{"args": "bad"}, *calls], [item]),
                         [{"tool": "inspect_subtree", "args": {"path": "/data", "top_k": 6}}])

    def test_sqlite_escaped_path(self):
        path = self.data / "a?#b.sqlite"
        db = sqlite3.connect(path)
        db.execute("CREATE TABLE sample (i INTEGER)")
        db.close()
        self.assertEqual(agent_tools.tool_probe_artifact(str(path))["kind"], "sqlite")

    def test_ref_index(self):
        mapping = {"/here/project": {"p"}, "/here/project/app": {"a"}, "/here/project2": {"other"}}
        self.assertEqual(scan._references("/here/project", mapping, sorted(mapping), 0), {"p", "a"})
        self.assertEqual(scan._references("/here/project/app/sub", mapping, sorted(mapping), 0), {"p", "a"})

    def test_ledger_preserves_overestimate_and_missing(self):
        vol = {"total_bytes": 100, "avail_bytes": 20, "apfs_container":
               {"data_consumed_bytes": 60, "system_vm_bytes": 15}}
        for size, expected in [(70, (10, 5)), (40, (0, 25))]:
            result = ledger.build_closed_ledger(vol, [], size, 1, 0)
            self.assertEqual((result["overlap_bytes"], result["unattributed_bytes"]), expected)
            self.assertEqual(result["file_bytes"], size)

    def test_select_root_data_volume(self):
        decoy = {"CapacityCeiling": 888, "CapacityFree": 7, "Volumes": [{"Roles": ["Data"]}]}
        real = {"CapacityCeiling": 999, "CapacityFree": 100, "Volumes": [
            {"Roles": ["Data"], "MountPoint": "/System/Volumes/Data", "CapacityInUse": 720},
            {"Roles": ["Data"], "CapacityInUse": 90}]}
        for cs in ([decoy], [decoy, real]):
            with patch.object(subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 1, ""),
                subprocess.CompletedProcess([], 0, plistlib.dumps({"Containers": cs}))]):
                res = ledger._get_apfs_container_for_root()
            if len(cs) == 1:
                self.assertIsNone(res)
            else:
                self.assertEqual(res["data_consumed_bytes"], 720)
                self.assertEqual(res["system_vm_bytes"], 90)

    def test_classification_consistent(self):
        self.assertFalse(scan._known_cache(scan.HOME_STR + "/Library/Developer/Xcode/DerivedData-personal"))
        item = {"id": "item_01", "path": scan.HOME_STR + "/Library/Caches/app",
                "display_path": "~/Library/Caches/app", "physical_bytes": 600000000, "file_count": 2,
                "newest_age_days": 1, "size_human": "600 MB"}
        vol = volume("/")
        vol["other_volumes"] = [{"path": "/Volumes/Fixture"}]
        for partial, active in [(True, []), (False, ["busy"])]:
            item.update(partial=partial, safety={"hard_protected": False, "active_procs": active})
            proposed = {"items": [{"id": "item_01", "tier": "safe", "recommended_action": "command",
                                   "safe_cmd_id": "brew_cleanup"}], "top_recommendations": 45}
            for result in [scan.build_fallback_diagnosis(vol, [item], None, {}, []),
                           scan.merge_and_clamp_v3(vol, [item], proposed, {}, context(), [])]:
                row = result["items"][0]
                self.assertFalse(row["can_trash"] or row["can_offload"] or row["safe_cmd_id"])
                self.assertEqual(row["recommended_action"], "keep")
                self.assertEqual(result["stats"]["safe_bytes"], 0)


    def test_pool_start_failure_retries_without_duplicates(self):
        source = self.data / "source"
        source.write_bytes(b"x" * 4096)
        with patch.object(scan_tree.futures, "ProcessPoolExecutor", side_effect=OSError("unavailable")):
            rows, counts, _ = self.inventory([source], workers=2)
        self.assertEqual(counts["retried_batches"], 1)
        self.assertEqual(counts["attempted"], 1)
        self.assertEqual(len(rows), 1)

    def test_no_unrelated_doctor_on_external_volume(self):
        with patch.object(agent_tools, "inspect_ae_disk_cache_config", side_effect=AssertionError("irrelevant")):
            self.assertEqual(agent_tools.run_root_cause_doctor(volume(self.data), []), [])

    def test_ae_patch_preserves_non_target_bytes(self):
        content = b'\xffheader\r["Disk Cache Controls"]\r"Folder 1" = "/old"\r\n["Other"]\n"Folder" = "/old"'
        self.assertEqual(executor._patch_ae_folder(content, "/old", "/new"), content.replace(b"/old", b"/new", 1))
        self.assertEqual(executor._patch_ae_folder(content, "/unexpected", "/new"), content)

    def test_different_folder_and_empty_scan(self):
        with self.assertRaises(ValueError):
            self.run_local(drill_path=str(self.temp))
        empty = self.run_local()
        self.assertEqual(empty["items"], [])
        self.assertEqual(empty["coverage"]["completed"], 0)

    def test_agent_reuses_actual_probe_and_ignores_unmeasured_children(self):
        folder = self.data / "App"
        folder.mkdir()
        (folder / "Cache").write_bytes(b"z" * 20_000_000)
        args = {"path": str(folder)}
        call = {"tool": "inspect_subtree", "args": args}
        plan = {"tool_calls": [call, call, {"tool": "probe_artifact", "args": {"path": "/unrelated"}}]}
        answer = {"items": [{"id": "item_01", "sub_items": [
                  {"path": str(folder / "Cache"), "tier": "safe"},
                  {"path": str(folder / "Invented"), "tier": "safe"}]}]}
        responses = [(json.dumps(d), None, {}) for d in (plan, answer)]
        with patch.object(scan, "call_gemini_gateway", side_effect=responses), patch.object(
                scan, "tool_inspect_subtree", side_effect=AssertionError("unexpected rescan")):
            data = scan.run_scan(str(self.data), "fixture-model", min_mb=0)
        self.assertEqual(data["ai"]["tools_called"], 1)
        self.assertEqual([s["name"] for s in data["items"][0]["sub_items"]], ["Cache"])
        self.assertFalse(data["items"][0]["can_trash"])

    def test_agent_fallback_and_bad_payload(self):
        (self.data / "f").write_bytes(b"x" * 4000)
        with patch.object(scan, "call_gemini_gateway", return_value=("{}", None, {})), patch.object(
                scan, "call_agy_cli_fallback", return_value=(None, "offline")):
            data = scan.run_scan(str(self.data), "fixture-model", min_mb=0)
        self.assertEqual(data["ai"]["mode"], "offline_rules")
        self.assertEqual(data["items"][0]["path"], str(self.data / "f"))

    def test_stdin_report_uses_selected_snapshot(self):
        (self.data / "item").write_bytes(b"data")
        data = self.run_local()
        data["headline"] = "独立快照"
        report = self.temp / "report.md"
        cmd = [sys.executable, "-B", scan.__file__, "report", "--scan-file", "-", "--md-out", str(report)]
        res = subprocess.run(cmd, input=json.dumps(data), text=True, capture_output=True, timeout=10)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("独立快照", report.read_text())
        self.assertNotIn("100%", report.read_text())


class Transfer(Local):
    def setUp(self):
        super().setUp()
        self.dest = self.temp / "copy"
        for i in range(8):
            (self.data / f"f{i}").write_bytes(b"x" * (1000 + i))
        (self.data / "empty").mkdir()
        (self.data / "link").symlink_to("f3")
        self.trash = self.stack.enter_context(patch.object(executor, "_move_to_macos_trash", return_value=(True, "mock")))
        self.stack.enter_context(patch.object(executor, "_check_idle"))
        self.stack.enter_context(patch.object(executor, "FORBIDDEN_OFFLOAD_PREFIXES", ()))
        self.stack.enter_context(patch.object(executor, "_destination", return_value=self.dest))

    def run_transfer(self, mutate=None):
        def copy(src, dst, size, progress):
            shutil.copytree(src, dst, symlinks=True)
            if mutate:
                mutate()
        with patch.object(executor, "_copy", copy):
            return executor.cmd_offload(str(self.data), str(self.temp), "trash", False)

    def test_all_hashes_and_ledger_first(self):
        def verify_order(src):
            row = json.loads(executor.OFFLOAD_LEDGER.read_bytes())[0]
            self.assertEqual(row["original_action"], "pending_trash")
            return True, "mock"
        self.trash.side_effect = verify_order
        result = self.run_transfer()
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["verified_sha256_count"], 8)
        self.assertEqual(json.loads(executor.OFFLOAD_LEDGER.read_bytes())[0]["original_action"], "trashed")
        self.trash.assert_called_once()

    def test_same_size_corruption_outside_largest_three(self):
        r = self.run_transfer(lambda: (self.dest / "f0").write_bytes(b"y" * 1000))
        self.assertIn("SHA-256", r["error"])
        self.trash.assert_not_called()

    def test_empty_directory_mismatch(self):
        r = self.run_transfer(lambda: (self.dest / "empty").rename(self.dest / "other"))
        self.assertFalse(r["ok"])
        self.trash.assert_not_called()

    def test_symlink_mismatch(self):
        def change():
            (self.dest / "link").unlink()
            (self.dest / "link").symlink_to("f4")
        r = self.run_transfer(change)
        self.assertIn("软链", r["error"])
        self.trash.assert_not_called()

    def test_source_changed(self):
        result = self.run_transfer(lambda: (self.data / "added").touch())
        self.assertIn("变化", result["error"])
        self.trash.assert_not_called()

    def test_ledger_corrupt(self):
        self.cache.mkdir()
        executor.OFFLOAD_LEDGER.write_text("broken")
        result = self.run_transfer()
        self.assertIn("台账", result["error"])
        self.assertEqual(executor.OFFLOAD_LEDGER.read_text(), "broken")
        self.trash.assert_not_called()

    def test_concurrent_ledger(self):
        with ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(executor._record_ledger, [{"id": str(i)} for i in range(30)]))
        self.assertEqual(len(json.loads(executor.OFFLOAD_LEDGER.read_bytes())), 30)
        self.assertEqual(executor.OFFLOAD_LEDGER.stat().st_mode & 0o777, 0o600)

    def test_destination_changes_after_ledger(self):
        def change_after_ledger(entry):
            (self.dest / "f1").write_bytes(b"changed")
        with patch.object(executor, "_record_ledger", side_effect=change_after_ledger):
            r = self.run_transfer()
        self.assertIn("副本已变化", r["error"])
        self.trash.assert_not_called()

    def test_file_busy_or_replaced(self):
        r = executor.cmd_offload(str(self.data), str(self.temp), "trash", False, {"inode": -1})
        self.assertFalse(r["ok"])
        self.trash.assert_not_called()
        with patch.object(executor, "_check_idle", side_effect=subprocess.TimeoutExpired("lsof", 1)):
            r = self.run_transfer()
        self.assertFalse(r["ok"])
        self.trash.assert_not_called()

    def test_transfer_rejects_shared_links(self):
        os.link(self.data / "f0", self.data / "extra")
        r = self.run_transfer()
        self.assertIn("硬链接", r["error"])
        self.trash.assert_not_called()

    def test_real_directory_ditto(self):
        before = offload_checks.manifest(self.data)
        executor._copy(self.data, self.dest, 8028, lambda *a: None)
        result = offload_checks.verify(self.data, self.dest, before, lambda *a: None)
        self.assertEqual(result["verified_sha256_count"], 8)
        self.trash.assert_not_called()

    def test_single_file_real_ditto(self):
        p = self.data / "f0"
        before = offload_checks.manifest(p)
        executor._copy(p, self.dest, p.stat().st_size, lambda *a: None)
        res = offload_checks.verify(p, self.dest, before, lambda *a: None)
        self.assertEqual(res["verified_sha256_count"], 1)
        self.trash.assert_not_called()


if __name__ == "__main__":
    unittest.main()
