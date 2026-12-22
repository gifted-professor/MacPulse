from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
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
sys.dont_write_bytecode = True
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import agent_tools
import index_query
import apfs_ledger as ledger
import offload_checks
import safe_executor as executor
import scan_io
import scan_tree
import scan_safety as safety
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
        self.stack.enter_context(patch.object(scan.user_memory, "MEMORY_PATH", self.temp / "cfg/memory.json"))
        self.stack.enter_context(patch.object(scan.session_context, "CONSENT_PATH", self.temp / "cfg/consent.json"))
        self.stack.enter_context(patch.object(scan.session_context, "INDEX_DB_PATH", self.cache / "context/index.sqlite"))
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


class OfflineBlackboxes(Local):
    GB = 1_000_000_000

    def test_cli_requires_explicit_online_model(self):
        for args in ([], ["scan"], ["scan", "--volume", str(self.data)]):
            with self.subTest(args=args), patch.object(sys, "argv", ["scan.py", *args]), \
                    patch.object(sys, "stdout", io.StringIO()), patch.object(scan, "run_scan", return_value={}) as run:
                self.assertEqual(scan.main(), 0)
                self.assertEqual(run.call_args.kwargs["model"], "rules-only")
        with patch.object(sys, "argv", ["scan.py", "ask", "--question", "test"]), \
                patch.object(sys, "stdout", io.StringIO()) as out:
            self.assertEqual(scan.main(), 1)
            self.assertIn("本地模式", json.loads(out.getvalue())["error"])

    def scan_with(self, sizes, drill=None, partial=()):
        rows = []
        for name, size in sizes.items():
            path = self.data / name
            path.mkdir(parents=True, exist_ok=True)
            kids = []
            for i, share in enumerate((4, 3, 2)):
                kid = path / f"child{i}"
                kid.mkdir(exist_ok=True)
                kids.append(dict(scan_tree.measure(str(kid), set(), time.monotonic() + 5, 0, 8),
                                 name=kid.name, physical_bytes=size * share // 10))
            rows.append(dict(scan_tree.measure(str(path), set(), time.monotonic() + 5, 0, 8),
                             physical_bytes=size, _children=kids, _hits=3, errors=int(name in partial)))
        coverage = dict(errors=0, measured_bytes=sum(sizes.values()), nonempty=len(rows), completed=len(rows),
                        partial=False, trash_bytes=0, source="disk_index")
        with patch.object(scan, "_read_inventory", return_value=(rows, coverage, [])), \
                patch.object(scan, "tool_inspect_subtree", side_effect=AssertionError("live walk")):
            return scan.run_scan(str(self.data), "rules-only", min_mb=0, drill_path=drill)

    def children(self, data):
        return {Path(it["path"]).name: [Path(s["path"]).name for s in it["sub_items"]] for it in data["items"]}

    def test_first_screen_expands_locally(self):
        # Local.setUp turns any gateway or CLI model call into a failure.
        data = self.scan_with({"big": 5 * self.GB, "exact": self.GB, "small": self.GB - 1})
        self.assertEqual(self.children(data), {"big": ["child0", "child1", "child2"],
                                               "exact": ["child0", "child1", "child2"], "small": []})
        big = next(it for it in data["items"] if it["path"].endswith("/big"))
        self.assertEqual([s["physical_bytes"] for s in big["sub_items"]], [2*self.GB, 3*self.GB//2, self.GB])
        for sub in big["sub_items"]:
            self.assertEqual(sub["parent_path"], big["path"])
            self.assertFalse(sub["can_trash"] or sub["can_offload"])
        self.assertEqual((data["ai"]["mode"], data["ai"]["turns"], data["ai"]["tools_called"]), ("rules_only", 0, 2))
        self.assertEqual({t["tool"] for t in data["agent_trace"]}, {"query_tree"})
        self.assertEqual(json.loads(Path(data["cache_path"]).read_text())["items"][0]["sub_items"],
                         data["items"][0]["sub_items"])

    def test_limit_sensitive_partial_and_drill(self):
        sizes = {f"box{i:02d}": (20 - i) * self.GB for i in range(11)}
        sizes.update({".ssh": 90 * self.GB, "locked": 80 * self.GB})
        data = self.scan_with(sizes, partial=("locked",))
        expanded = {name for name, kids in self.children(data).items() if kids}
        self.assertEqual(expanded, {f"box{i:02d}" for i in range(8)})
        drilled = self.scan_with({"big": 5 * self.GB}, drill=str(self.data))
        self.assertEqual(self.children(drilled), {"big": []})
        self.assertEqual(drilled["ai"]["tools_called"], 0)

    def test_probe_failure_keeps_the_flat_result(self):
        with patch.object(scan, "tool_query_tree", side_effect=OSError("index gone")):
            data = self.scan_with({"big": 5 * self.GB})
        self.assertEqual(self.children(data), {"big": []})
        self.assertEqual(data["items"][0]["physical_bytes"], 5 * self.GB)


class Scan(Local):
    def test_workspace_root_and_alias(self):
        project = self.data / "project"
        project.mkdir()
        alias = self.temp / "alias"
        alias.symlink_to(project)
        # macOS puts the entire temporary directory under a protected system prefix.
        with patch.object(safety, "PROJECTS_DIR", str(self.data)), patch.object(safety, "HARD_PROTECTED_PREFIXES", ()):
            for p in (self.data, project, alias, project / "cache", alias / "cache"):
                self.assertTrue(scan.evaluate_safety(str(p), context())["hard_protected"])
            self.assertFalse(scan.evaluate_safety(str(self.temp / "sibling"), context())["hard_protected"])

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
        self.assertEqual(x["file_count"], 1)

    def test_cross_candidate_hardlink_counts_with_unique_siblings(self):
        paths = [self.data / n for n in ("a", "b")]
        for root in paths:
            (root / "child").mkdir(parents=True)
            (root / "child/unique").write_bytes(b"x" * scan_tree.PROBE_MIN)
        linked = paths[0] / "child/shared"
        linked.write_bytes(b"y" * 4096)
        os.link(linked, paths[1] / "child/shared")
        rows, _, _ = self.inventory(paths, workers=2)
        self.assertEqual([r["file_count"] for r in rows], [2, 1])
        for row in rows:
            self.assertEqual(row["_children"][0]["file_count"], row["file_count"])
            self.assertEqual(row["_children"][0]["physical_bytes"], row["physical_bytes"])

    def test_unknown_mtime_does_not_age_directory(self):
        path = self.data / "unknown"
        path.write_bytes(b"x")
        os.utime(path, (0, 0))
        self.assertEqual(scan_tree._age(time.time(), -1), 0)
        self.assertEqual(scan_tree.measure(str(path), set(), time.monotonic() + 1)["oldest_age_days"], 0)
        known = self.data / "known"
        known.write_bytes(b"y")
        recent = time.time() - 3 * 86400
        os.utime(known, (recent, recent))
        row = scan_tree.measure(str(self.data), set(), time.monotonic() + 1)
        self.assertEqual((row["oldest_age_days"], row["newest_age_days"]), (3, 3))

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

    def test_sqlite_wal_and_no_created_sidecars(self):
        path = self.data / "live?#.sqlite"
        db = sqlite3.connect(path)
        try:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("CREATE TABLE sample (i INTEGER)")
            with patch.object(sqlite3, "connect", side_effect=AssertionError("active WAL must not open")):
                row, msg = scan._execute_readonly_tool("probe_artifact", {"path": str(path)}, {})
                self.assertEqual(row["kind"], "sqlite_active_wal")
                self.assertEqual(row["ext"], ".sqlite")
                self.assertIn(row["size_human"], msg)
                self.assertIn("WAL", msg)
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("lsof", 2)):
                self.assertEqual(agent_tools.tool_probe_artifact(str(path))["kind"], "sqlite_active_wal")
        finally:
            db.close()
        # Apple SQLite may keep empty sidecars at close. Test both the local
        # close behavior and a checkpointed database without sidecars.
        checkpoint = self.data / "checkpoint.sqlite"
        shutil.copyfile(path, checkpoint)
        def snapshot():
            return {p.name: (p.stat().st_mtime_ns, p.read_bytes()) for p in self.data.iterdir()}
        before = snapshot()
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "")):
            for file in (path, checkpoint):
                row = agent_tools.tool_probe_artifact(str(file))
                self.assertEqual(row["kind"], "sqlite")
                self.assertEqual(row["journal_mode"], "wal")
        self.assertEqual(snapshot(), before)

    def sqlite_header(self, name, pages=0, free=0, size=4096, stamp=True, file_bytes=0, wal=None, mode=1):
        """A file that only has an SQLite header. Opening it as a database would fail."""
        head = bytearray(100)
        head[:16] = b"SQLite format 3\0"
        head[16:18] = (1 if size == 65536 else size).to_bytes(2, "big")
        head[18:20] = bytes((mode, mode))
        head[24:28] = (7).to_bytes(4, "big")
        head[28:32] = pages.to_bytes(4, "big")
        head[36:40] = free.to_bytes(4, "big")
        head[92:96] = (7 if stamp else 6).to_bytes(4, "big")
        path = self.data / name
        with path.open("wb") as f:
            f.write(head)
            f.truncate(max(100, file_bytes))
        if wal is not None:
            with open(f"{path}-wal", "wb") as f:
                f.truncate(wal)
        return path

    def test_sqlite_header_validation_and_page_count(self):
        parse = agent_tools._parse_sqlite_header
        def head(**kw):
            path = self.sqlite_header("h.db", **kw)
            return path.read_bytes()[:100], path.stat().st_size
        self.assertEqual(parse(*head(pages=50, free=10, file_bytes=409_600)), (4096, 50, 10))
        self.assertEqual(parse(*head(pages=50, free=10, size=65536)), (65536, 50, 10))
        # No stored count, or one that an older writer left behind: the file size decides.
        for kw in (dict(pages=0), dict(pages=3, stamp=False)):
            self.assertEqual(parse(*head(free=40, file_bytes=409_600, **kw)), (4096, 100, 40))
        self.assertEqual(parse(*head(pages=0, free=50_000)), (4096, 0, 0))
        self.assertEqual(parse(*head(pages=8, free=50_000)), (4096, 8, 8))
        for size in (0, 2, 256, 513, 4095, 12288, 65535):
            self.assertIsNone(parse(*head(pages=8, size=size)), size)
        good, length = head(pages=8)
        self.assertIsNone(parse(b"sqlite format 3\0" + good[16:], length))
        self.assertIsNone(parse(good[:99], length))

    def test_sqlite_missing_page_count_never_yields_an_absurd_share(self):
        # 50 000 free pages against a stored count of 0 used to read as 5000000%.
        path = self.sqlite_header("live.db", pages=0, free=50_000, file_bytes=100_000 * 4096, wal=8192, mode=2)
        with patch.object(sqlite3, "connect", side_effect=AssertionError("active WAL must not open")):
            row, text = scan._execute_readonly_tool("probe_artifact", {"path": str(path)}, {})
        self.assertEqual((row["kind"], row["maintenance"]["kind"]), ("sqlite_active_wal", "vacuum"))
        self.assertIn("占约 50%", row["maintenance"]["title"])
        self.assertEqual((row["freelist_approximate"], row["approx_freelist_bytes"]), (True, 50_000 * 4096))
        # The pending log is still mentioned although the free pages are the bigger problem.
        for word in ("近似值", "-wal 尚未并回", "检查点"):
            self.assertIn(word, text)
        share = agent_tools._sqlite_advice(0, 50_000, 4096, 0)
        self.assertIsNone(share)

    def test_sqlite_large_wal_keeps_the_checkpoint_advice(self):
        path = self.sqlite_header("both.db", pages=100_000, free=60_000, file_bytes=100_000 * 4096,
                                  wal=150_000_000, mode=2)
        card = agent_tools.tool_probe_artifact(str(path))["maintenance"]
        self.assertEqual((card["kind"], card["command"]), ("wal_checkpoint", "PRAGMA wal_checkpoint(TRUNCATE);"))
        self.assertIn("VACUUM", card["detail"])
        self.assertIn("空闲页约", card["detail"])
        # An unreadable header, for example an encrypted database, gives no page advice at all.
        path.write_bytes(os.urandom(4096))
        row = agent_tools.tool_probe_artifact(str(path))
        self.assertEqual((row["kind"], row["maintenance"]), ("sqlite_active_wal", None))
        self.assertNotIn("freelist_approximate", row)

    def test_sqlite_holder_without_wal_is_not_reported_as_wal(self):
        path = self.sqlite_header("held.db", pages=100_000, free=60_000, file_bytes=100_000 * 4096, mode=2)
        for report, message in (({"ok": True, "is_actively_held": True}, "数据库正被占用"),
                                ({"ok": False, "is_actively_held": True}, "占用检查未完成")):
            with patch.object(agent_tools, "tool_check_active_locks", return_value=report), \
                    patch.object(sqlite3, "connect", side_effect=AssertionError("held database must not open")):
                row, text = scan._execute_readonly_tool("probe_artifact", {"path": str(path)}, {})
            self.assertEqual((row["kind"], row["error"], row["wal_bytes"]), ("sqlite_locked_or_held", message, 0))
            self.assertEqual(row["maintenance"]["kind"], "vacuum")
            self.assertNotIn("WAL", text)
            self.assertNotIn("-wal", text)

    def test_sqlite_rollback_journal_is_checked_before_opening(self):
        path = self.data / "rollback.db"
        with closing(sqlite3.connect(path)) as db, db:
            db.execute("CREATE TABLE sample (i INTEGER)")
        journal = Path(f"{path}-journal")
        journal.write_bytes(bytes.fromhex("d9d505f920a163d7") + b"\0" * 504)
        with patch.object(sqlite3, "connect", side_effect=AssertionError("hot journal must not open")):
            row = agent_tools.tool_probe_artifact(str(path))
        self.assertEqual((row["kind"], row["error"]), ("sqlite_locked_or_held", "存在未完成的回滚日志"))
        journal.unlink()
        journal.symlink_to(path)
        self.assertEqual(agent_tools.tool_probe_artifact(str(path))["kind"], "sqlite_locked_or_held")
        journal.unlink()
        with closing(sqlite3.connect(path, isolation_level=None)) as writer:
            writer.execute("BEGIN EXCLUSIVE")
            row = agent_tools.tool_probe_artifact(str(path))
            writer.execute("ROLLBACK")
        self.assertEqual((row["kind"], row["error"]), ("sqlite_locked_or_held", "数据库正被占用"))
        journal.touch()
        # TRUNCATE leaves an empty journal, PERSIST one with a zeroed header. Both are idle.
        for idle in (b"", b"\0" * 512):
            journal.unlink()
            journal.write_bytes(idle)
            self.assertEqual(agent_tools.tool_probe_artifact(str(path))["kind"], "sqlite")

    def test_sqlite_foreign_content_and_empty_pragma(self):
        for name, content in (("empty.db", b""), ("short.db", b"SQLite format 3\0"), ("other.db", b"x" * 4096)):
            path = self.data / name
            path.write_bytes(content)
            with patch.object(sqlite3, "connect", side_effect=AssertionError("no SQLite file")):
                row = agent_tools.tool_probe_artifact(str(path))
            self.assertEqual((row["ok"], row["kind"]), (True, "sqlite_locked_or_encrypted"), name)
        path = self.data / "silent.db"
        with closing(sqlite3.connect(path)) as db, db:
            db.execute("CREATE TABLE sample (i INTEGER)")
        with patch.object(sqlite3, "connect") as connect:
            connect.return_value.cursor.return_value.execute.return_value.fetchall.return_value = []
            row = agent_tools.tool_probe_artifact(str(path))
        self.assertEqual(row["kind"], "sqlite_locked_or_encrypted")
        self.assertIn("没有返回结果", row["error"])

    def test_sqlite_invalid_header_still_describes_file(self):
        path = self.data / "unknown.db"
        path.write_bytes(b"not a database at all")
        row, msg = scan._execute_readonly_tool("probe_artifact", {"path": str(path)}, {})
        self.assertEqual(row["kind"], "sqlite_locked_or_encrypted")
        self.assertIn(".db", msg)
        self.assertIn(row["size_human"], msg)

    def test_nested_probe_vetoes_parent(self):
        folder = self.data / "folder"
        folder.mkdir()
        child = folder / "child"
        child.write_bytes(b"content")
        calls = [{"tool": "check_active_locks", "args": {"path": str(child)}}]
        with patch.object(scan, "_plan_probes", return_value=calls), \
             patch.object(scan, "call_gemini_gateway", return_value=('{"items":[]}', None, {})), \
             patch.object(scan, "tool_check_active_locks", return_value={"ok": False}), \
             patch.object(safety, "HARD_PROTECTED_PREFIXES", ()):
            result = scan.run_scan(str(self.data), "fixture", min_mb=0)
        self.assertIn("占用检查未完成", result["items"][0]["safety"]["hard_reason"])

    def test_ref_index(self):
        mapping = {"/here/project": {"p"}, "/here/project/app": {"a"}, "/here/project2": {"other"}}
        self.assertEqual(safety._references("/here/project", mapping, sorted(mapping)), {"p", "a"})
        self.assertEqual(safety._references("/here/project/app/sub", mapping, sorted(mapping)), {"p", "a"})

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
        self.assertEqual(scan.file_action(scan.HOME_STR + "/Library/Developer/Xcode/DerivedData-personal"), "keep")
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

    def prescriptions(self, **fields):
        # Enough room for an update. test_v42.py covers a nearly full disk.
        root = {**volume("/"), "avail_bytes": 100 << 30, **fields}
        # These detectors read this Mac. Their own cases are in test_targeted.py.
        with patch.object(agent_tools, "count_chrome_code_sign_clones", return_value=0), \
                patch.object(agent_tools, "chrome_framework_versions", return_value=[]), \
                patch.object(agent_tools, "spotlight_status", return_value="enabled"), \
                patch.object(agent_tools, "network_store_tweak", return_value="on"), \
                patch.object(agent_tools, "chrome_local_state", return_value={"background": None, "profiles": {}}), \
                patch.object(agent_tools, "software_encoders", return_value=None), \
                patch.object(agent_tools, "accessibility_effects", return_value={"reduce_transparency": None}), \
                patch.object(agent_tools, "recent_trash_files", return_value=([], 0, True)):
            return {row["id"]: row for row in agent_tools.run_root_cause_doctor(root, [])}

    def test_pending_update_is_not_a_time_machine_problem(self):
        sealed = "com.apple.os.update-" + "A" * 64
        prepare = "com.apple.os.update-MSUPrepareUpdate"
        machine = [f"com.apple.TimeMachine.2026-12-{d}-010203.local" for d in (12, 13, 14)]
        rows = self.prescriptions(local_snapshots=[sealed, prepare], msu_prepare_update_snapshots=[prepare],
                                  preboot_bytes=12_000_000_000, used_pct=95)
        self.assertEqual(list(rows), ["fix_macos_pending_update"])
        row = rows["fix_macos_pending_update"]
        self.assertEqual((row["severity"], row["action_type"], row["fix_id"], row["target_label"]),
                         ("high", "open_settings", "macos_software_update", "打开软件更新"))
        for text in (agent_tools.fmt_bytes(12_000_000_000), "重启", "自动下载新可用更新"):
            self.assertIn(text, row["title"] + row["detail"])
        self.assertNotIn("thinlocalsnapshots", json.dumps(rows))
        # Every sealed Mac has an os.update snapshot. It needs a large Preboot to matter.
        for size, expected in ((None, []), (4_999_999_999, []), (5_000_000_000, ["fix_macos_pending_update"])):
            rows = self.prescriptions(local_snapshots=[sealed], preboot_bytes=size, used_pct=95)
            self.assertEqual(list(rows), expected)
        self.assertIn("可能", rows["fix_macos_pending_update"]["title"])
        self.assertEqual(self.prescriptions(local_snapshots=machine[:1], preboot_bytes=9_000_000_000), {})
        # Unknown Preboot size never hides a proven pending update.
        self.assertIn("fix_macos_pending_update", self.prescriptions(msu_prepare_update_snapshots=[prepare]))
        both = self.prescriptions(local_snapshots=[sealed, prepare, *machine], msu_prepare_update_snapshots=[prepare],
                                  preboot_bytes=12_000_000_000, used_pct=80)
        self.assertEqual(list(both), ["fix_macos_pending_update", "fix_tm_snapshots"])
        self.assertIn("3 个", both["fix_tm_snapshots"]["title"])
        self.assertIn("Time Machine", both["fix_tm_snapshots"]["detail"])

    def test_time_machine_threshold(self):
        machine = [f"com.apple.TimeMachine.2026-12-{d}-010203.local" for d in (12, 13)]
        self.assertIn("fix_tm_snapshots", self.prescriptions(local_snapshots=machine, used_pct=75))
        self.assertEqual(self.prescriptions(local_snapshots=machine, used_pct=74), {})
        self.assertEqual(self.prescriptions(local_snapshots=[*machine[:1], "com.apple.os.update-x", "other"],
                                            used_pct=90), {})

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

    def test_mount_regex_volume_with_parentheses_and_preboot_bytes(self):
        mount_out = (
            "/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\n"
            "/dev/disk9s1 on /Volumes/Backup (2026) (apfs, local, nodev, nosuid)\n"
            "//nas/media on /Volumes/Media (Archive) (smbfs, nodev, nosuid)\n"
        )
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, mount_out, "")):
            fs_map = ledger._parse_mount_fs_types()
        self.assertEqual(fs_map["/"], "apfs")
        self.assertEqual(fs_map["/Volumes/Backup (2026)"], "apfs")
        self.assertEqual(fs_map["/Volumes/Media (Archive)"], "smbfs")

        real = {"CapacityCeiling": 1000, "CapacityFree": 200, "Volumes": [
            {"Roles": ["Data"], "MountPoint": "/System/Volumes/Data", "CapacityInUse": 600},
            {"Roles": ["Preboot"], "CapacityInUse": 120},
            {"Roles": ["System"], "CapacityInUse": 80},
        ]}
        with patch.object(subprocess, "run", side_effect=[
            subprocess.CompletedProcess([], 1, ""),
            subprocess.CompletedProcess([], 0, plistlib.dumps({"Containers": [real]}))]):
            apfs = ledger._get_apfs_container_for_root()
        self.assertEqual(apfs["preboot_bytes"], 120)

    def test_ae_27_max_size_and_pref_sorting(self):
        ae_dir = self.temp / "Library/Preferences/Adobe/After Effects/27.0"
        ae_dir.mkdir(parents=True)
        # -indep- file has Disk Cache Controls without Folder or stale values; main prefs has AE 27.0 "Max Size 3"
        (ae_dir / "Adobe After Effects 27.0 设置-indep-general.txt").write_text(
            '["Disk Cache Controls"]\r\t"Folder 1" = "/Volumes/Wrong"\r\t"Max Disk Cache Size" = "10"\r',
            encoding="utf-8",
        )
        (ae_dir / "Adobe After Effects 27.0 设置.txt").write_text(
            '["Disk Cache Controls"]\r\t"Enabled 2" = "1"\r\t"Folder 7" = "/Users/me/Library/Caches"\r\t"Max Size 3" = "46"\r',
            encoding="utf-8",
        )
        with patch.object(agent_tools, "HOME", self.temp):
            cfg = agent_tools.inspect_ae_disk_cache_config()
        self.assertTrue(cfg["installed"])
        self.assertEqual(len(cfg["versions"]), 1)
        v = cfg["versions"][0]
        self.assertEqual(v["max_gb"], "46")
        self.assertEqual(v["disk_cache_folder"], "/Users/me/Library/Caches")
        self.assertTrue(v["on_system_drive"])
        self.assertNotIn("-indep-", v["prefs_file"])

        # External drive folder should report on_system_drive=False
        (ae_dir / "Adobe After Effects 27.0 设置.txt").write_text(
            '["Disk Cache Controls"]\n"Folder 7" = "/Volumes/AE_Cache/AE"\n"Max Size 3" = "200"\n',
            encoding="utf-8",
        )
        with patch.object(agent_tools, "HOME", self.temp):
            cfg2 = agent_tools.inspect_ae_disk_cache_config()
        self.assertFalse(cfg2["versions"][0]["on_system_drive"])
        self.assertEqual(cfg2["versions"][0]["max_gb"], "200")

    def test_mdls_chunk_bisect_fallback_and_single_nul_trim(self):
        # 4-path batch fails because /bad causes non-zero rc; bisect isolates /bad and recovers the other 3
        def fake_mdls(cmd, **kw):
            targets = cmd[4:]
            if "/bad" in targets:
                return subprocess.CompletedProcess(cmd, 1, "", "error")
            out = "\0".join("2026-06-01 08:00:00 +0000" for _ in targets) + "\0"
            return subprocess.CompletedProcess(cmd, 0, out, "")

        with patch.object(agent_tools.subprocess, "run", side_effect=fake_mdls):
            res = agent_tools._last_used(["/a", "/bad", "/b", "/c"])
        self.assertEqual(sorted(res.keys()), ["/a", "/b", "/c"])

        # Single trailing NUL trim preserves empty final field in a 2-path reply
        with patch.object(agent_tools.subprocess, "run",
                          return_value=subprocess.CompletedProcess([], 0, "2026-06-01 08:00:00 +0000\0\0", "")):
            res2 = agent_tools._last_used(["/ok", "/empty"])
        self.assertEqual(list(res2.keys()), ["/ok"])

    def test_per_volume_spotlight_marks_disabled_volume_unknown(self):
        apps_dir = self.temp / "Apps"
        boot_app = apps_dir / "BootIdle.app"
        ext_app = apps_dir / "ExtIdle.app"
        for a, bid in ((boot_app, "org.example.bootidle"), (ext_app, "org.example.extidle")):
            (a / "Contents").mkdir(parents=True)
            (a / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bid}))
        real_stat = os.stat

        class DevStat:
            def __init__(self, inner, dev):
                self._inner = inner
                self.st_dev = dev

            def __getattr__(self, name):
                return getattr(self._inner, name)

        def fake_stat(p, *a, **kw):
            st = real_stat(p, *a, **kw)
            s = os.fspath(p)
            if s in ("/", "/System/Volumes/Data") or "BootIdle.app" in s:
                return DevStat(st, 1001)
            if "ExtIdle.app" in s:
                return DevStat(st, 2002)
            return st

        spot_calls = []

        def fake_spot(mount="/"):
            spot_calls.append(mount)
            return "abnormal" if mount == "/Volumes/SN580X" else "enabled"

        now = 1_800_000_000.0
        old_ts = now - 200 * 86400
        with patch.object(agent_tools, "HOME", self.temp), \
             patch.object(agent_tools, "SYSTEM_LIBRARY", self.temp / "SysLib"), \
             patch.object(agent_tools.os, "stat", side_effect=fake_stat), \
             patch.object(agent_tools, "_mount_point",
                          side_effect=lambda p: "/Volumes/SN580X" if "ExtIdle.app" in p else "/"), \
             patch.object(agent_tools, "spotlight_status", side_effect=fake_spot), \
             patch.object(agent_tools, "_last_used",
                          side_effect=lambda ps: {p: old_ts for p in ps}) as last_used:
            report = agent_tools.inspect_app_usage(apps_dir, now=now)
        by_name = {r["name"]: r for r in report["apps"]}
        self.assertEqual(by_name["BootIdle"]["status"], agent_tools.USAGE_DORMANT)
        self.assertEqual(by_name["ExtIdle"]["status"], agent_tools.USAGE_UNKNOWN)
        self.assertIn("Spotlight", by_name["ExtIdle"]["reason"])
        # External app on Spotlight-disabled volume was never queried via mdls
        self.assertEqual(last_used.call_args.args[0], [os.path.realpath(boot_app)])
        self.assertEqual(spot_calls, ["/", "/Volumes/SN580X"])

    def test_subtree_result_does_not_propagate_parent_shared_links_and_tristate_fda(self):
        snap = {"path": "/d", "shared_links": 5, "_hits": 1,
                "_children": [{"name": "a", "path": "/d/a", "physical_bytes": 100, "shared_links": 0}]}
        res = agent_tools.subtree_result(snap, 4)
        self.assertEqual(res["children"][0]["shared_links"], 0)
        self.assertIsNone(agent_tools.tool_explain_unattributed(
            {"local_snapshots": [], "fda_granted": None}, {"unattributed_bytes": 10})["fda_granted"])
        self.assertIs(agent_tools.tool_explain_unattributed(
            {"local_snapshots": [], "fda_granted": False}, {"unattributed_bytes": 10})["fda_granted"], False)
        self.assertIs(agent_tools.tool_explain_unattributed(
            {"local_snapshots": [], "fda_granted": True}, {"unattributed_bytes": 10})["fda_granted"], True)
        # render_temp_load excludes /private/tmp itself
        self.assertEqual(agent_tools.render_temp_load([{"path": "/private/tmp", "physical_bytes": 999}]), (0, []))

    def test_probe_artifact_skips_sf_dataless(self):
        p = self.data / "cloud.sqlite"
        p.write_bytes(b"SQLite format 3\0" + b"\0" * 100)
        real_lstat = os.lstat

        class FakeStat:
            def __init__(self, inner):
                self._inner = inner
                self.st_flags = agent_tools.SF_DATALESS

            def __getattr__(self, name):
                return getattr(self._inner, name)

        with patch.object(agent_tools.os, "lstat", side_effect=lambda x: FakeStat(real_lstat(x))), \
             patch.object(agent_tools.os, "open", side_effect=AssertionError("must not open dataless file")):
            res = agent_tools.tool_probe_artifact(str(p))
        self.assertEqual(res["kind"], "dataless_placeholder")
        self.assertTrue(res["dataless"])

    def test_multi_device_measure_drill_ledger_and_sigterm_exit_143(self):
        # scan_tree.measure accepts a second allowed device inside devices set
        sub = self.data / "sub"
        sub.mkdir()
        f = sub / "f.bin"
        f.write_bytes(b"a" * 8192)
        real_dev = self.data.stat().st_dev
        other_dev = real_dev + 777
        real_scandir = scan_tree.os.scandir

        class WrapEntry:
            def __init__(self, inner):
                self._inner = inner
                self.name = inner.name
                self.path = inner.path

            def is_dir(self, follow_symlinks=False):
                return self._inner.is_dir(follow_symlinks=follow_symlinks)

            def stat(self, follow_symlinks=False):
                st = self._inner.stat(follow_symlinks=follow_symlinks)
                if self.path == str(f):
                    return type("S", (), {k: getattr(st, k) for k in dir(st) if k.startswith("st_") and k != "st_dev"} | {"st_dev": other_dev})()
                return st

        class WrapScan:
            def __init__(self, it):
                self._it = it

            def __enter__(self):
                return (WrapEntry(e) for e in self._it.__enter__())

            def __exit__(self, *a):
                return self._it.__exit__(*a)

        with patch.object(scan_tree.os, "scandir", side_effect=lambda p: WrapScan(real_scandir(p))):
            kept = scan_tree.measure(str(self.data), {real_dev, other_dev}, time.monotonic() + 5)
            skipped = scan_tree.measure(str(self.data), {real_dev}, time.monotonic() + 5)
        self.assertEqual(kept["skipped_mounts"], 0)
        self.assertEqual(kept["file_count"], 1)
        self.assertEqual(skipped["skipped_mounts"], 1)
        self.assertEqual(skipped["file_count"], 0)

        # build_closed_ledger labels drill remainder clearly
        dl = ledger.build_closed_ledger(volume("/"), [], 100_000_000, 0, 0, drill_path="/Users/me/Movies")
        self.assertEqual(dl["scope"], "drill")
        seg = next(s for s in dl["segments"] if s["key"] == "snapshot_tcc")
        self.assertEqual(seg["label"], "其他目录与未归因")
        self.assertIn("Movies", seg["detail"])

        # get_volume_overview(include_smb=False) skips --smbfs-targets and falls back for fda_granted
        native = {"smbfs_targets": [{"path": "/Volumes/NAS"}], "fda_granted": None, "local_mounts": {}}
        with patch.object(ledger, "helper_path", return_value="/fake/mp_apfs_ledger"), \
             patch.object(ledger, "_native_overview", return_value=native), \
             patch.object(ledger, "_native_probe", return_value={"purgeable_bytes": 0}) as probe, \
             patch.object(ledger.os, "open", side_effect=PermissionError("no fda")):
            ov = ledger.get_volume_overview(str(self.data), include_smb=False)
        self.assertEqual(ov["smbfs_targets"], [])
        self.assertIs(ov["fda_granted"], False)
        self.assertFalse(any("--smbfs-targets" in c.args for c in probe.call_args_list))

        # SIGTERM handler terminates active tracked child process group and exits 143
        import signal
        code = (
            "import sys, time; sys.path.insert(0, sys.argv[1]); "
            "import smart_disk_scan as s; s._install_cli_signal_handlers(); "
            "print('ready', flush=True); "
            "s._run_tracked(['/bin/sleep', '30'], timeout=30)"
        )
        proc = subprocess.Popen(
            [sys.executable, "-B", "-c", code, str(Path(scan.__file__).parent)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            self.assertEqual(proc.stdout.readline().strip(), "ready")
            time.sleep(0.15)
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=5)
            self.assertEqual(proc.returncode, 143)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            proc.stdout.close()
            proc.stderr.close()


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

    @unittest.skipUnless(os.environ.get("MP_TEST_HELPERS"), "native mp_indexer unavailable")
    def test_deep_index_invalidation_and_rollup(self):
        indexer = Path(os.environ["MP_TEST_HELPERS"]) / "mp_indexer"
        db = self.temp / "disk_index.sqlite"
        leaf = self.data / "unchanged" / "deep" / "leaf"
        leaf.mkdir(parents=True)
        media = leaf / "media.mov"
        media.write_bytes(b"a" * 4096)
        command = [str(indexer), "--root", str(self.data), "--db", str(db)]

        def update(*args):
            subprocess.run([*command, *args], check=True, capture_output=True, timeout=30)
            result = index_query.query_tree(self.data, db)
            expected = scan_tree.measure(str(self.data), set(), time.monotonic() + 5)
            self.assertEqual(result["subtree_bytes"], expected["physical_bytes"])
            self.assertEqual(result["subtree_files"], expected["file_count"])
            return result

        root = update()
        self.assertEqual(db.stat().st_mode & 0o777, 0o600)
        old_root = self.data.stat()
        leaf_id = index_query.query_tree(leaf, db)["dir_id"]
        # Change no entry, mtime or inode in the top directory.
        media.write_bytes(b"b" * 65536)
        updated = update("--dirty-dirs", str(leaf))
        self.assertEqual(self.data.stat().st_mtime_ns, old_root.st_mtime_ns)
        self.assertGreater(updated["subtree_bytes"], root["subtree_bytes"])
        self.assertGreater(updated["scan_gen"], root["scan_gen"])
        self.assertEqual(index_query.query_tree(leaf, db)["dir_id"], leaf_id)
        (leaf / "extra").write_bytes(b"x" * 8192)
        self.assertEqual(update("--dirty-dirs", str(leaf))["subtree_files"], root["subtree_files"] + 1)


class ContextCLI(unittest.TestCase):
    """Exercise the app's single-line CLI protocol in a disposable HOME."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.project = self.home / "测试 项目"
        self.project.mkdir()
        self.consent_file = self.home / ".config/macpulse/context_consent.json"
        self.db = self.home / ".cache/macpulse/context/context_index.sqlite"

    def cli(self, *args, stdin="", ok=True):
        p = subprocess.run([sys.executable, "-B", str(Path(scan.__file__).resolve()), *args],
                           env={**os.environ, "HOME": str(self.home)}, cwd=self.home, input=stdin,
                           capture_output=True, text=True, timeout=10)
        self.assertEqual(p.stderr, "")
        self.assertEqual(len(p.stdout.splitlines()), 1, p.stdout)
        reply = json.loads(p.stdout)
        self.assertIs(reply["ok"], ok, reply)
        self.assertEqual(p.returncode == 0, ok)
        if not ok:
            self.assertTrue(reply["error"])
            self.assertNotIn("private-input", str(reply))
        return reply

    def save(self, **patch):
        return self.cli("context-consent", "--json-stdin", stdin=json.dumps(patch))["consent"]

    def seed_index(self):
        ctx = scan.session_context
        with ctx._ContextDB(self.db) as store:
            for src in ("codex", "claude"):
                ctx._upsert_session(store.conn, {
                    "session_ref": src + ":fixture", "source": src, "title": src + " sk-private-input",
                    "workspace_paths": [str(self.project / src)], "updated_ts": time.time(),
                    "preview": src + "BodyOnly", "source_file": src,
                })
                ctx._save_file_fingerprint(store.conn, src, src, str(self.project / src),
                                           dict(dev=1, ino=2, mtime_ns=3, size=4, read_offset=0,
                                                content_sha256_prefix="fixture"), "metadata", "")
            store.conn.commit()

    def test_default_denial_and_redirected_cache(self):
        self.db.parent.parent.mkdir(parents=True)
        self.db.parent.symlink_to(self.project)
        target = self.project / self.db.name
        target.write_bytes(b"not an index")
        state = self.cli("context-status")
        self.assertTrue(all(state["consent"][key] is False for key in scan.session_context.CONSENT_FLAGS))
        self.assertEqual(state["memories"], [])
        self.assertFalse(state["outbound_preview"]["allowed"])
        self.assertFalse(self.consent_file.exists())
        self.cli("context-purge", ok=False)
        self.assertEqual(target.read_bytes(), b"not an index")

    def test_strict_partial_consent_and_no_implicit_sync(self):
        self.save(allow_project_discovery=True, sources={"antigravity": False, "codex": True})
        cfg = self.cli("context-consent", "--set-json", '{"allow_mcp_context":true}')["consent"]
        self.assertTrue(cfg["allow_mcp_context"] and cfg["allow_project_discovery"])
        self.assertFalse(cfg["sources"]["antigravity"] or cfg["allow_session_read"] or cfg["allow_cloud_summary"])
        self.assertEqual(stat.S_IMODE(self.consent_file.stat().st_mode), 0o600)
        for text in ('not JSON', '[]', '{"private-input":true}', '{"allow_cloud_summary":1}',
                     '{"sources":{"codex":false,"codex":true}}', '{"sources":{"unknown":true}}',
                     " " * (256 * 1024) + "{}"):
            self.cli("context-consent", "--json-stdin", stdin=text, ok=False)
        self.assertEqual(self.cli("context-status")["consent"], cfg)
        self.assertFalse(self.db.exists())

    def test_partial_consent_only_previews_counts_and_failed_erase_disables_source(self):
        self.save(allow_project_discovery=True, allow_cloud_summary=True, sources={"codex": True})
        self.seed_index()
        reply = self.cli("context-status")
        self.assertEqual(reply["index_stats"]["source_counts"], {"codex": 1})
        profile = reply["outbound_preview"]["payload"]["work_profile"]
        self.assertEqual(profile["source_counts"], {"codex": 1})
        self.assertEqual(profile["recent_sessions"], [])
        self.assertNotIn("BodyOnly", str(reply))
        self.db.write_bytes(b"damaged private-input index")
        self.cli("context-status", ok=False)
        self.cli("context-purge", "--source", "codex", ok=False)
        self.assertFalse(json.loads(self.consent_file.read_bytes())["sources"]["codex"])
        self.cli("context-purge")
        self.assertFalse(self.db.exists())

    def test_status_preview_and_revoke_one_source_then_purge(self):
        self.save(allow_project_discovery=True, allow_session_read=True, sources={"codex": True, "claude": True})
        self.seed_index()
        status = self.cli("context-status")
        self.assertEqual(status["index_stats"]["source_counts"], {"codex": 1, "claude": 1})
        self.assertEqual(status["outbound_preview"]["payload"]["work_profile"], {})
        self.save(allow_cloud_summary=True)
        preview = self.cli("context-status")["outbound_preview"]
        self.assertTrue(preview["allowed"])
        self.assertEqual(preview["redaction_passes"], 2)
        self.assertEqual(len(preview["payload"]["work_profile"]["recent_sessions"]), 2)
        self.assertNotIn("private-input", str(preview))
        self.assertNotIn("BodyOnly", str(preview))
        self.cli("context-purge", "--source", "private-input", ok=False)
        self.assertEqual(self.cli("context-purge", "--source", "codex")["removed_sessions"], 1)
        with closing(sqlite3.connect(self.db)) as conn:
            for table in ("sessions", "session_paths", "sessions_fts"):
                self.assertEqual(conn.execute(f"SELECT session_ref FROM {table}").fetchall(), [("claude:fixture",)])
            self.assertEqual(conn.execute("SELECT source FROM source_files").fetchall(), [("claude",)])
            self.assertFalse(conn.execute("SELECT 1 FROM sessions_fts WHERE sessions_fts MATCH 'codexBodyOnly'").fetchone())
        status = self.cli("context-status")
        self.assertFalse(status["consent"]["sources"]["codex"])
        self.assertEqual(status["index_stats"]["total_sessions"], 1)
        self.cli("context-purge")
        self.assertFalse(list(self.db.parent.glob(self.db.name + "*")))
        self.assertEqual(self.cli("context-status")["consent"], status["consent"])

    def test_scope_reduction_drops_derived_index_only_after_valid_consent(self):
        self.save(allow_project_discovery=True, allow_session_read=True, sources={"codex": True, "claude": True})
        self.seed_index()
        self.cli("memory", "--action", "set", "--path", str(self.project), "--intent", "keep_long_term", "--confirmed")
        self.cli("context-consent", "--set-json", '{"allow_session_read":false,"retention_days":0}', ok=False)
        self.assertEqual(self.cli("context-status")["index_stats"]["total_sessions"], 2)
        self.save(sources={"claude": False})
        self.assertEqual(self.cli("context-status")["index_stats"]["source_counts"], {"codex": 1})
        self.save(allow_session_read=False)
        self.assertFalse(self.db.exists())
        self.assertEqual(len(self.cli("context-status")["memories"]), 1)

    def test_memory_confirmation_and_target_scope(self):
        put = ("memory", "--action", "set", "--path", str(self.project), "--intent", "plan_archive")
        self.cli(*put, ok=False)
        self.cli(*put, "--confirm", ok=False)
        self.assertEqual(self.cli("memory", "--action", "list")["memories"], [])
        row = self.cli(*put, "--confirmed", "--note", "确认\n归档")["memory"]
        self.assertEqual(row["note"], "确认\n归档")
        revoke = ("memory", "--action", "revoke", "--id", row["id"])
        self.cli(*revoke, ok=False)
        self.cli("memory", "--action", "revoke", "--path", row["id"], "--confirmed", ok=False)
        self.assertEqual(self.cli(*revoke, "--confirmed")["revoked"][0]["status"], "revoked")
        purge = ("memory", "--action", "purge")
        self.cli(*purge, ok=False)
        self.cli("memory", "--action", "list", "--action", "purge", "--confirmed", ok=False)
        self.cli(*purge, "--id", "", "--confirmed", ok=False)
        self.cli(*purge, "--path", str(self.project), "--confirmed", ok=False)
        self.assertEqual(self.cli(*purge, "--confirmed", "--id", row["id"])["removed_count"], 1)
        self.cli(*put, "--confirmed")
        self.assertEqual(self.cli(*purge, "--confirmed")["removed_count"], 1)
        self.assertEqual(self.cli("memory", "--action", "list")["memories"], [])
        self.assertTrue(self.project.is_dir())


if __name__ == "__main__":
    unittest.main()
