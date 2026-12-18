"""Exercise the AppKit view models through the bundled Python entry point."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import closing
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scanner"))
import cockpit as cockpit_mod
HELPERS = os.environ.get("MP_TEST_HELPERS")


@unittest.skipUnless(HELPERS, "requires bundled cockpit and native helpers")
class Cockpit(unittest.TestCase):
    def setUp(self):
        self.helpers = Path(HELPERS).resolve()
        self.script = self.helpers.parent / "Resources/scanner/cockpit.py"
        self.assertTrue(self.script.is_file())
        (ROOT / "build").mkdir(exist_ok=True)
        tmp = tempfile.TemporaryDirectory(prefix="cockpit.", dir=ROOT / "build")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.cache = self.home / ".cache/macpulse"
        self.cache.mkdir(parents=True, mode=0o700)
        self.root = self.home / "Movies"
        self.root.mkdir()
        self.db = self.cache / "disk_index.sqlite"
        self.env = {**os.environ, "HOME": str(self.home), "PATH": "/usr/bin:/bin",
                    "NVM_DIR": str(self.home / ".nvm"), "PYTHONDONTWRITEBYTECODE": "1"}

    def invoke(self, *args, success=True):
        proc = subprocess.run(args, capture_output=True, timeout=30, env=self.env)
        self.assertEqual(proc.returncode, 0 if success else 1, (proc.stdout[:500], proc.stderr))
        return json.loads(proc.stdout)

    def view(self, mode, *args, success=True):
        result = self.invoke(sys.executable, "-B", self.script, mode, "--root", self.root,
                             *args, success=success)
        self.assertIs(result["ok"], success)
        return result

    def index(self):
        doc = self.invoke(self.helpers / "mp_indexer", "--root", self.root, "--db", self.db)
        self.assertEqual(doc["root_path"], str(self.root))

    def test_outline_prefetch_page_package_and_generation(self):
        media = self.root / "Media"
        media.mkdir()
        paths = [media / f"{i:03}.mov" for i in range(270)]
        for path in paths:
            path.touch()
        bundle = self.root / "Locked.App"
        contents = bundle / "Contents"
        contents.mkdir(parents=True)
        (contents / "data").touch()
        # Exercise the per-volume index lookup used for external media.
        slug = hashlib.sha256(os.fsencode(self.root)).hexdigest()[:16]
        self.db = self.cache / f"disk_index_{slug}.sqlite"
        self.index()
        tree = self.view("tree", "--path", self.root)
        generation = str(tree["generation"])
        rows = {row["path"]: row for row in tree["rows"]}
        folder = rows[str(media)]
        self.assertTrue(folder["is_dir"])
        self.assertFalse(folder["is_package"])
        self.assertFalse(folder["partial"])
        self.assertEqual(folder["file_count"], 270)
        page = folder["page"]
        self.assertEqual((len(page["rows"]), page["next"]), (24, 24))
        self.assertTrue(all(not item["is_dir"] for item in page["rows"]))
        locked = rows[str(bundle)]
        self.assertTrue(locked["is_package"])
        child, = locked["page"]["rows"]
        self.assertEqual(child["path"], str(contents))
        self.assertTrue(child["is_package"])
        self.assertNotIn("page", child)
        inside = self.view("tree", "--path", contents, "--generation", generation)
        self.assertTrue(inside["rows"][0]["is_package"])
        args = ("--path", media, "--generation", generation)
        first = self.view("tree", *args)
        self.assertEqual(first["parent_id"], folder["dir_id"])
        self.assertEqual((len(first["rows"]), first["next"]), (256, 256))
        self.assertEqual(first["rows"][:24], page["rows"])
        second = self.view("tree", *args, "--offset", str(first["next"]))
        self.assertEqual((len(second["rows"]), second["next"]), (14, 0))
        all_rows = first["rows"] + second["rows"]
        self.assertCountEqual([r["path"] for r in all_rows], list(map(str, paths)))
        resume = self.view("tree", *args, "--offset", str(page["next"]))
        self.assertEqual(page["rows"] + resume["rows"], all_rows)
        self.assertEqual(resume["next"], 0)
        self.view("tree", "--path", self.home, success=False)
        self.view("tree", *args, "--offset", "-1", success=False)
        (media / "new.mov").touch()
        self.index()
        stale = self.view("tree", *args, "--offset", "256", success=False)
        self.assertIn("目录已变化", stale["error"])
        fresh = self.view("tree", "--path", media, "--offset", "256")
        self.assertGreater(fresh["generation"], tree["generation"])
        self.assertEqual(len(fresh["rows"]), 15)

    def test_local_graph_footprint_and_orphans(self):
        app = self.home / "Applications/WidgetFixture.app"
        exe = app / "Contents/MacOS/FixtureExec"
        exe.parent.mkdir(parents=True)
        exe.write_text("#!/bin/sh\nexit 0\n")
        exe.chmod(0o700)
        bid = "org.example.widgetfixture"
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bid, "CFBundleName": app.stem,
            "CFBundlePackageType": "APPL", "CFBundleExecutable": exe.name}))
        link = self.home / ".local/bin/fixture"
        link.parent.mkdir(parents=True)
        link.symlink_to(exe)
        support = self.home / "Library/Application Support"
        (support / app.stem).mkdir(parents=True)
        (support / "UnmatchedLeftover").mkdir()
        db = self.cache / "app_graph.sqlite"
        graph = self.invoke(self.helpers / "mp_app_graph", "scan", "--local-only", "--db", db)
        self.assertTrue(graph["ok"] and graph["limited"])
        self.assertTrue(db.is_file())
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as con, closing(con.cursor()) as c:
            before = c.execute("PRAGMA data_version").fetchall()
            # The sound libraries under /Library belong to this Mac, not to the fixture.
            row, = [r for r in self.view("apps")["rows"] if not r.get("library")]
            self.assertEqual((row["title"], row["path"], row["system"]), (app.stem, str(app), False))
            self.assertIn(bid, row["detail"])
            detail = self.view("footprint", "--path", app)["detail"]
            for token in (bid, str(link), str(support / app.stem), "禁止卸载", "厂商资料保留",
                          "启动服务", "登录项", "系统组件", "安装收据", "关联名称"):
                self.assertIn(token, detail)
            orphan, = self.view("orphans")["rows"]
            self.assertEqual(orphan["title"], "UnmatchedLeftover")
            self.assertIn(str(support / orphan["title"]), orphan["detail"])
            self.assertEqual(c.execute("PRAGMA data_version").fetchall(), before)

    def test_review_only_history_and_empty_plans(self):
        for mode in ("uninstalled", "offloads", "plans"):
            self.assertEqual(self.view(mode)["rows"], [])
        txn = "a" * 32
        review = self.cache / f"review-root-{txn}.sh"
        source = self.home / "Applications/WidgetFixture.app"
        payload = '#!/bin/sh\nprintf unexpected > "$HOME/should-not-run"\n'
        review.write_text(payload)
        review.chmod(0o600)
        ledger = self.cache / "uninstall_ledger.json"
        entries = [{"id": txn, "source": str(source), "trash": str(self.home / ".Trash" / source.name),
                    "state": "trashed", "root_review_script": "ignore-untrusted-path.sh"},
                   {"id": "../invalid"}]
        ledger.write_text(json.dumps(entries))
        ledger.chmod(0o600)
        row, = self.view("uninstalled")["rows"]
        self.assertEqual((row["title"], row["txn"], row["eligible"]), (source.name, txn, True))
        self.assertIn("系统组件审阅脚本 · 未执行", row["detail"])
        self.assertIn(payload, row["detail"])
        self.assertFalse((self.home / "should-not-run").exists())
        self.assertEqual(review.read_text(), payload)
        self.assertEqual(json.loads(ledger.read_text()), entries)
        review.chmod(0o644)
        self.assertIn("权限不安全", self.view("uninstalled", success=False)["error"])
        offloads = self.cache / "offload_ledger.json"
        offloads.write_text(json.dumps([{"id": "offload_" + key * 32, "source": str(self.root / key),
                                         "destination": str(self.home / "Archive" / key), "original_action": action}
                                        for key, action in (("b", "trashed"), ("c", "restored"))]))
        offloads.chmod(0o600)
        self.assertEqual([(r["title"], r["eligible"]) for r in self.view("offloads")["rows"]],
                         [("c", False), ("b", True)])

    def test_growth_and_hardlink_safe_duplicates(self):
        leaf = self.root / "Footage"
        leaf.mkdir()
        data = b"clip" * (1 << 18)
        original, copy, alias = (leaf / name for name in ("a.mov", "b.mov", "z.mov"))
        original.write_bytes(data)
        copy.write_bytes(data)
        os.link(original, alias)
        self.index()
        # Two sparse history dates with identical parent and child growth.
        with closing(sqlite3.connect(self.db)) as con, closing(con.cursor()) as c:
            c.executemany("INSERT INTO dir_history SELECT dir_id,?,? FROM dirs",
                          [(1, 1 << 20), (2, 16 << 20)])
            con.commit()
        growth, = self.view("growth")["rows"]
        self.assertIn(leaf.name, growth["title"])
        self.assertIn(str(leaf), growth["detail"])
        group, = self.view("duplicates")["rows"]
        self.assertIn("2 份", group["title"])
        for token in ("SHA-256", "APFS Clone", hashlib.sha256(data).hexdigest(), str(original), str(copy)):
            self.assertIn(token, group["detail"])
        self.assertNotIn(str(alias), group["detail"])


class CockpitUnit(unittest.TestCase):
    def test_finder_put_back_replaces_trash_instructions_and_never_reports_a_gap(self):
        with tempfile.TemporaryDirectory() as td:
            source, trash = Path(td) / "clip.mov", Path(td) / "trashed.mov"
            trash.touch()
            st = trash.stat()
            rec = dict(id="trash_" + "a" * 32, original_action="trashed", source=str(source),
                       trash_path=str(trash), identity={"device": st.st_dev, "inode": st.st_ino},
                       bytes=2_000_000, avail_after=100, timestamp=dt.datetime.now(dt.timezone.utc).isoformat())
            with patch.object(cockpit_mod, "private_read", return_value=json.dumps([rec])):
                self.assertIn("可手动拖回原处", cockpit_mod.history(False)[0]["detail"])
                trash.rename(source)
                with patch.object(cockpit_mod.shutil, "disk_usage") as usage, \
                     patch.object(cockpit_mod, "diagnose_reclaim_gap") as diagnose:
                    row, = cockpit_mod.history(False)
                    self.assertIn("文件已还原回原路径", row["detail"])
                    self.assertNotIn("可手动拖回原处", row["detail"])
                    self.assertFalse(row["eligible"])
                    source.rename(Path(td) / "other.mov")
                    source.touch()  # An app recreating a cache should not count as Put Back.
                    self.assertIn("原路径已有其他项目", cockpit_mod.history(False)[0]["detail"])
                    usage.assert_not_called()
                    diagnose.assert_not_called()

    def test_trash_outcome_checks_legacy_source_even_without_a_space_measurement(self):
        with tempfile.TemporaryDirectory() as td:
            source = Path(td) / "link"
            source.symlink_to(Path(td) / "missing")
            rec = {"source": str(source), "trash_path": str(Path(td) / "trashed")}
            self.assertIn("文件已还原回原路径", cockpit_mod._trash_outcome(rec))

    def test_trash_outcome_missing_source_parent_uses_trash_on_the_same_volume(self):
        folder, parent = "/Volumes/Ext/.Trashes/501", "/Volumes/Ext/Clips"
        rec = dict(source=parent + "/big.mov", trash_path=folder + "/big.mov", bytes=2_000_000,
                   avail_after=100, timestamp=dt.datetime.now(dt.timezone.utc).isoformat())
        devices = {folder: SimpleNamespace(st_dev=20), cockpit_mod.targeted.HOME: SimpleNamespace(st_dev=10)}
        with patch.object(cockpit_mod.os, "lstat", side_effect=FileNotFoundError()), \
             patch.object(cockpit_mod.os, "stat", side_effect=devices.__getitem__), \
             patch.object(cockpit_mod.shutil, "disk_usage",
                          side_effect=[FileNotFoundError(), SimpleNamespace(free=100)]) as usage:
            message = cockpit_mod._trash_outcome(rec)
        self.assertEqual(usage.call_args_list, [call(parent), call(folder)])
        self.assertIn("外接卷未核对本地快照", message)

    def test_trash_outcome_permission_error_returns_none_and_external_volume_snapshot_wording(self):
        rec = {
            "source": "/Users/me/Downloads/big.mov",
            "trash_path": "/Users/me/.Trash/big.mov",
            "bytes": 2_000_000_000,
            "avail_after": 100_000_000_000,
            "timestamp": "2026-12-16T00:00:00+00:00",
        }
        with patch.object(cockpit_mod.os, "lstat", side_effect=PermissionError("no FDA")):
            self.assertIsNone(cockpit_mod._trash_outcome(rec))

        # External volume emptied trash with 0 reclaimed must NOT claim "未发现时间机器快照"
        now_iso = dt.datetime.now(dt.timezone.utc).isoformat()
        ext_rec = {
            "source": "/Volumes/Ext/Clips/big.mov",
            "trash_path": "/Volumes/Ext/.Trashes/501/big.mov",
            "bytes": 2_000_000_000,
            "avail_after": 100_000_000_000,
            "timestamp": now_iso,
        }
        fake_stat_home = type("S", (), {"st_dev": 100})()
        fake_stat_ext = type("S", (), {"st_dev": 200})()
        with patch.object(cockpit_mod.os, "lstat", side_effect=FileNotFoundError()), \
             patch.object(cockpit_mod.shutil, "disk_usage",
                          return_value=type("U", (), {"free": 100_000_000_000})()), \
             patch.object(cockpit_mod.os, "stat",
                          side_effect=lambda p: fake_stat_ext if "/Volumes/Ext" in str(p) else fake_stat_home):
            msg = cockpit_mod._trash_outcome(ext_rec)
        self.assertIsNotNone(msg)
        self.assertNotIn("未发现时间机器快照", msg)
        self.assertIn("外接卷未核对本地快照", msg)

    def test_plans_show_per_item_reviewed_metadata_and_keep_legacy_rows_read_only(self):
        items = [{"action": "trash", "path": "/old", "file_identity": {}},
                 {"action": "move_external", "path": "/video.mov", "verdict_tag": "archive",
                  "reason": "项目已交付，请核对归档副本。", "raw_reason": "unreviewed"}]
        with patch("macpulse_mcp.list_review_plans", return_value=[{"id": "plan", "items": items}]):
            row, = cockpit_mod.view(SimpleNamespace(mode="plans"))["rows"]
        self.assertEqual(set(row), {"title", "detail"})
        self.assertIn("仅供审阅", row["detail"])
        self.assertIn("trash   /old\nmove_external   /video.mov\n", row["detail"])
        self.assertIn("提案方标签  archive", row["detail"])
        self.assertIn("提案方理由  项目已交付，请核对归档副本。", row["detail"])
        self.assertNotIn("unreviewed", row["detail"])

    def test_plan_metadata_is_single_line_bounded_and_redacted(self):
        item = {"action": "trash", "path": "/cache"}
        for invalid in ("伪造\n指令", "foo\u202ebar", "x" * 201, ["archive"]):
            with self.subTest(invalid=invalid):
                self.assertEqual(cockpit_mod._plan_item(dict(item, reason=invalid, verdict_tag=invalid)),
                                 "trash   /cache")
        line = cockpit_mod._plan_item(dict(item, reason="用户 wxid_example 请复核"))
        self.assertIn("[redacted]", line)
        self.assertNotIn("wxid_example", line)

    def test_weekly_digest_skips_smb_and_handles_none_preboot(self):
        calls = []

        def fake_overview(path, **kw):
            calls.append((path, kw))
            return {"msu_prepare_update_snapshots": ["com.apple.os.update-MSUPrepareUpdate"], "preboot_bytes": None}

        with patch.object(cockpit_mod, "volume_db", side_effect=ValueError("none")), \
             patch.object(cockpit_mod, "get_volume_overview", side_effect=fake_overview):
            out = cockpit_mod.weekly_digest()
        self.assertEqual(calls, [("/", {"include_smb": False})])
        self.assertIn("Preboot 占用未知", out["digest"]["body"])
        self.assertNotIn("0 B", out["digest"]["body"])

    def test_volume_db_skips_corrupt_sqlite_and_graph_handles_bad_json(self):
        with tempfile.TemporaryDirectory() as td:
            cache = Path(td).resolve()
            (cache / "disk_index.sqlite").write_bytes(b"corrupted-not-sqlite")
            with patch.object(cockpit_mod, "CACHE", cache), self.assertRaises(ValueError):
                cockpit_mod.volume_db("/")
        with patch.object(cockpit_mod, "helper_path", return_value="/fake/mp_app_graph"), \
             patch.object(cockpit_mod, "_run_tracked",
                          return_value=subprocess.CompletedProcess([], 0, b"not-json", b"")), \
             self.assertRaisesRegex(ValueError, "格式异常"):
            cockpit_mod.graph("orphans")

    def test_graph_judges_the_exit_status_first(self):
        for code, out, message in ((-9, b"", "退出码 -9"), (1, b'{"ok": false, "error": "app_not_found"}', "app_not_found"),
                                   (2, b'{"ok": true, "rows": []}', "退出码 2"), (0, b"[]", "格式异常"),
                                   (0, b'{"ok": false}', "读取失败")):
            with patch.object(cockpit_mod, "helper_path", return_value="/fake/mp_app_graph"), \
                 patch.object(cockpit_mod, "_run_tracked", return_value=subprocess.CompletedProcess([], code, out, b"")), \
                 self.assertRaisesRegex(ValueError, message):
                cockpit_mod.graph("orphans")


if __name__ == "__main__":
    unittest.main()
