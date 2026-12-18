"""Unmocked C-01 regression. The source, Trash and archive are all disposable fixtures."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import ExitStack, closing
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import stat
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import safe_executor as executor
import offload_checks

HELPERS = os.environ.get("MP_TEST_HELPERS")
OUT = Path(os.environ.get("MP_TEST_OUT", Path(__file__).resolve().parents[1] / "build"))


def identity(p):
    st = p.lstat()
    return {"device": st.st_dev, "inode": st.st_ino, "mtime_ns": st.st_mtime_ns,
            "ctime_ns": st.st_ctime_ns, "mode": st.st_mode}


@unittest.skipUnless(HELPERS, "requires a built app")
class RealOffload(unittest.TestCase):
    def setUp(self):
        self.scanner = Path(HELPERS).resolve().parent / "Resources/scanner"
        # Requires a real second mounted volume. Never use the user's Trash.
        # Spotlight opens new media. An open handle rightly blocks a plan.
        scratch = tempfile.TemporaryDirectory(prefix="mp-m2-", suffix=".noindex", dir="/Users/Shared")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        target_tmp = tempfile.TemporaryDirectory(prefix="mp-archive-", dir=OUT)
        self.addCleanup(target_tmp.cleanup)
        self.target = Path(target_tmp.name).resolve()
        self.assertNotEqual(self.home.stat().st_dev, self.target.stat().st_dev,
                            "set MP_TEST_OUT to a writable external volume directory")
        self.cache = self.home / ".cache/macpulse"
        self.movies = self.home / "Movies"
        for p in (self.movies, self.cache, self.home / ".Trash"):
            p.mkdir(mode=0o700, parents=True)
        self.env = dict(os.environ, HOME=str(self.home), PYTHONDONTWRITEBYTECODE="1")
        self.ledger = self.cache / "offload_ledger.json"

    def call(self, *args, success=True, entry="safe_executor"):
        proc = subprocess.run([sys.executable, self.scanner / (entry + ".py"), *args],
                              capture_output=True, timeout=100, env=self.env)
        self.assertEqual(proc.returncode, 0 if success else 1,
                         (proc.stderr.decode(errors="replace"), proc.stdout[:1500].decode(errors="replace")))
        data = json.loads(proc.stdout)
        if entry == "safe_executor":
            self.assertIs(data["ok"], success)
        return data

    def move(self, p, *args, success=True):
        return self.call("offload", "--source", p, "--target-volume", self.target,
                         "--identity", json.dumps(identity(p)), *args, success=success)

    def test_directory_round_trip(self):
        src = self.movies / "原片 01"
        (src / "sub/empty").mkdir(parents=True)
        clip = src / "sub/a.mov"
        payload = bytes(range(256)) * 1024
        clip.write_bytes(payload)
        (src / "帧.txt").write_text("样本")
        # Quiet >7d directory is eligible for scan-recommended offload; fresh today writes stay view_only (v5).
        quiet_ts = time.time() - 14 * 86400
        for p in (clip, src / "帧.txt", src / "sub/empty", src / "sub", src):
            os.utime(p, (quiet_ts, quiet_ts))
        fresh = self.movies / "今天素材"
        fresh.mkdir()
        (fresh / "live.mov").write_bytes(payload)
        report = self.call("scan", "--volume", self.movies, "--model", "rules-only",
                           "--min-mb", "0", entry="smart_disk_scan")
        fresh_item = next(r for r in report["items"] if r["path"] == str(fresh))
        self.assertFalse(fresh_item["can_offload"], fresh_item)
        self.assertEqual(fresh_item["recommended_action"], "keep")
        self.assertEqual(fresh_item["dimensions"]["action_permission"], "view_only")
        item = next(r for r in report["items"] if r["path"] == str(src))
        self.assertEqual(item["identity"], identity(src))
        self.assertTrue(item["is_dir"] and item["can_offload"], item)
        self.assertFalse(item["is_package"] or item["can_trash"] or item["partial"])
        self.assertEqual(item["recommended_action"], "move_external")
        self.call("preflight-trash", "--source", src, "--identity", json.dumps(item["identity"]), success=False)
        self.move(src, success=False)
        with clip.open("rb"):
            self.assertIn("检测到进程占用", self.move(src, "--review-directory", success=False)["error"])
        self.assertFalse(self.ledger.exists())
        result = self.move(src, "--review-directory")
        self.assertEqual(result["original_action"], "trashed")
        self.assertEqual(Path(result["trash_path"]).stat().st_ino, item["identity"]["inode"])
        self.assertFalse(src.exists())
        self.assertEqual(result["verified_sha256_count"], 2)
        self.assertTrue(result["write_nocache"] and result["read_nocache"])
        self.assertEqual(self.ledger.stat().st_mode & 0o777, 0o600)
        txn = json.loads(self.ledger.read_bytes())[0]["id"]
        self.assertEqual(txn, result["id"])
        archived = Path(result["destination"]) / "sub/a.mov"
        self.assertEqual(archived.read_bytes(), payload)
        src.write_text("occupied")
        self.call("restore", "--id", txn, success=False)
        self.assertEqual(src.read_text(), "occupied")
        src.rename(self.movies / "occupied")
        restored = self.call("restore", "--id", txn)
        self.assertEqual(restored["manifest_sha256"], result["manifest_sha256"])
        self.assertEqual(clip.read_bytes(), payload)
        self.assertTrue((src / "sub/empty").is_dir())
        self.assertEqual(archived.read_bytes(), payload)
        self.call("restore", "--id", txn, success=False)
        self.assertEqual(json.loads(self.ledger.read_bytes())[0]["original_action"], "restored")
        print("PASS C-01 scan -> reviewed directory -> Trash -> restore (real volumes)"
              f" dev={src.stat().st_dev}->{archived.stat().st_dev}, files=2, bytes={result['bytes']},"
              f" media_sync={result['media_sync']}, cold SHA-256={restored['manifest_sha256']},"
              " open FD/conflict/replay blocked", flush=True)

    def test_tampered_archive(self):
        src = self.movies / "Original"
        src.mkdir()
        (src / "a.mov").write_bytes(b"data")
        transfer = self.move(src, "--review-directory")
        archived = Path(transfer["destination"]) / "a.mov"
        archived.chmod(0o755)
        error = self.call("restore", "--id", transfer["id"], success=False)
        self.assertIn("元数据", error["error"])
        archived.write_bytes(b"dAta")
        error = self.call("restore", "--id", transfer["id"], success=False)
        self.assertIn("SHA-256", error["error"])
        self.assertFalse(src.exists())
        self.assertEqual((Path(transfer["trash_path"]) / "a.mov").read_bytes(), b"data")
        print("PASS restore refused changed permissions and same-size corruption")

    def test_package_links_services_and_file(self):
        folder = self.movies / "set"
        package = folder / "Sample.ApP"
        child = package / "Contents"
        child.mkdir(parents=True)
        (child / "x.mov").write_bytes(b"media")
        for p in (package, child, folder):
            self.move(p, "--review-directory", success=False)
        project = self.movies / "other"
        project.mkdir()
        data = project / "clip.wav"
        data.write_bytes(b"clip")
        link = self.home / ".local/bin/tool"
        link.parent.mkdir(parents=True)
        link.symlink_to(data)
        self.assertIn("软链", self.move(project, "--review-directory", success=False)["error"])
        link.rename(self.home / "retired-link")
        launch = self.home / "Library/LaunchAgents/fixture.plist"
        launch.parent.mkdir(parents=True)
        launch.write_bytes(plistlib.dumps({"Label": "test.fixture", "ProgramArguments": ["/bin/cat", str(data)]}))
        self.assertIn("启动项", self.move(project, "--review-directory", success=False)["error"])
        self.assertFalse(self.ledger.exists())
        single = self.movies / "solo.mov"
        single.write_bytes(b"original")
        kept = self.move(single, "--post-action", "archive")
        self.assertTrue(kept["archive_only"] and single.exists())
        self.call("restore", "--id", kept["id"], success=False)
        moved = self.move(single)
        self.assertFalse(single.exists())
        self.call("restore", "--txn-id", moved["id"])
        self.assertEqual(single.read_bytes(), b"original")
        print("PASS C-01 package root/interior/ancestor, symlink & launchd veto, real file archive/move/restore")

    def test_vacuum_wrapper(self):
        db = self.movies / "tmp_Bob's_bloat.sqlite"
        with closing(sqlite3.connect(db)) as conn:
            conn.executescript("CREATE TABLE t(x);INSERT INTO t VALUES (zeroblob(262144));"
                               "DELETE FROM t;INSERT INTO t VALUES ('saved');")
            self.call("sqlite-vacuum", "--source", db, success=False)
        result = self.call("sqlite-vacuum", "--db", db)
        self.assertLess(result["bytes_after"], result["bytes_before"])
        with closing(sqlite3.connect(db)) as conn:
            self.assertEqual(conn.execute("SELECT x FROM t").fetchone(), ("saved",))


class SameVolumeTrash(unittest.TestCase):
    """Runs on a disposable APFS image. Never touches the Trash of a real volume."""

    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(prefix="mp-trash-")
        cls.addClassCleanup(scratch.cleanup)
        cls.scratch = Path(scratch.name).resolve()
        name = "mp-trash-" + uuid.uuid4().hex[:8]
        image = cls.scratch / "fixture.dmg"
        made = subprocess.run(["/usr/bin/hdiutil", "create", "-size", "40m", "-fs", "APFS", "-volname", name, image],
                              capture_output=True, timeout=60)
        if made.returncode:
            raise unittest.SkipTest("hdiutil cannot create a fixture volume")
        cls.mount = Path("/Volumes") / name
        mounted = subprocess.run(["/usr/bin/hdiutil", "attach", "-nobrowse", "-owners", "on", image],
                                 capture_output=True, timeout=60)
        if mounted.returncode or not cls.mount.is_mount():
            raise unittest.SkipTest("hdiutil cannot mount a fixture volume")
        cls.addClassCleanup(subprocess.run, ["/usr/bin/hdiutil", "detach", "-force", str(cls.mount)],
                            capture_output=True, timeout=60, check=True)

    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.home = Path(self.stack.enter_context(tempfile.TemporaryDirectory(dir=self.scratch)))
        self.work = Path(self.stack.enter_context(tempfile.TemporaryDirectory(dir=self.mount)))
        for name, value in (("HOME", self.home), ("CACHE_DIR", self.home / "cache"),
                            ("OFFLOAD_LEDGER", self.home / "cache/offload_ledger.json")):
            self.stack.enter_context(patch.object(executor, name, value))
        self.trashes = self.mount / ".Trashes"
        self.leaf = self.trashes / str(os.getuid())
        self.addCleanup(self.reset)
        self.reset()

    def reset(self):
        # .Trashes is not listable by design. Rename it aside instead of deleting anything.
        if os.path.lexists(self.trashes):
            self.trashes.rename(self.mount / ("old-" + uuid.uuid4().hex))

    def file(self, name="clip.mov", folder=None):
        path = (folder or self.work) / name
        path.write_bytes(b"original")
        return path

    def entry(self, src, trash):
        parent = src.parent.stat()
        return dict(source=str(src), identity=identity(src), trash_path=str(trash / "offload_fixture"),
                    source_parent=[parent.st_dev, parent.st_ino])

    def test_home_volume_uses_home_trash(self):
        src = self.file(folder=self.home)
        self.assertEqual(executor._resolve_same_volume_trash(src), self.home / ".Trash")
        self.assertEqual((self.home / ".Trash").stat().st_mode & 0o777, 0o700)
        (self.home / ".Trash").chmod(0o755)
        with self.assertRaises(ValueError):
            executor._resolve_same_volume_trash(src)

    def test_external_file_and_directory_stay_on_volume(self):
        folder = self.work / "镜头 01"
        folder.mkdir()
        self.file(folder=folder)
        for src in (self.file(), folder):
            inode = src.stat().st_ino
            trash = executor._resolve_same_volume_trash(src)
            self.assertEqual(trash, self.leaf)
            st = trash.stat()
            self.assertEqual((st.st_mode & 0o777, st.st_uid, st.st_dev), (0o700, os.getuid(), src.stat().st_dev))
            self.assertEqual(self.trashes.stat().st_mode & 0o7777, 0o1333)
            row = self.entry(src, trash)
            row["trash_path"] += src.name
            self.assertTrue(executor._move_to_macos_trash(row)[0])
            self.assertFalse(src.exists())
            self.assertEqual(Path(row["trash_path"]).stat().st_ino, inode)
        self.assertFalse((self.home / ".Trash").exists())
        print(f"PASS same-volume Trash {self.leaf}, inode preserved for file and directory")

    def test_unsafe_trash_fails_closed(self):
        src = self.file()

        def refuse(message):
            with self.assertRaisesRegex(ValueError, message):
                executor._resolve_same_volume_trash(src)
            self.assertEqual(src.read_bytes(), b"original")

        self.trashes.symlink_to(self.work)
        refuse("不安全")
        self.reset()
        self.trashes.write_text("file")
        refuse("不安全")
        self.reset()
        self.trashes.mkdir()
        self.trashes.chmod(0o777)  # No sticky bit, another user could swap the folder.
        refuse("不安全")
        self.trashes.chmod(0o1333)
        self.leaf.symlink_to(self.work)
        refuse("不可用")
        self.leaf.unlink()
        self.leaf.mkdir(mode=0o700)
        for mode in (0o770, 0o707, 0o755):
            self.leaf.chmod(mode)
            refuse("权限不符")
        self.leaf.chmod(0o700)
        self.assertEqual(executor._resolve_same_volume_trash(src), self.leaf)
        with patch.object(executor.os, "getuid", return_value=os.getuid() + 1), self.assertRaises(ValueError):
            executor._resolve_same_volume_trash(src)
        self.reset()
        with patch.object(executor.os, "mkdir", side_effect=PermissionError("read-only volume")):
            refuse("不可用")

    def test_cross_volume_is_refused_without_copy(self):
        src = self.file()
        (self.home / ".Trash").mkdir(mode=0o700)
        with patch.object(shutil, "copyfile", side_effect=AssertionError("copy fallback")), \
             patch.object(shutil, "move", side_effect=AssertionError("copy fallback")):
            with self.assertRaisesRegex(ValueError, "不在原件所在卷"):
                executor._move_to_macos_trash(self.entry(src, self.home / ".Trash"))
            with self.assertRaisesRegex(ValueError, "不在源卷上"):
                executor._trash_verified(src, identity(src), self.home / ".Trash/x")
            with patch.object(executor, "_VOLUMES", Path("/Other")), self.assertRaisesRegex(ValueError, "禁止跨卷"):
                executor._resolve_same_volume_trash(src)
        self.assertEqual(src.read_bytes(), b"original")
        self.assertEqual(list((self.home / ".Trash").iterdir()), [])

    def test_parent_and_inode_are_anchored(self):
        folder = self.work / "parent"
        folder.mkdir()
        src = self.file(folder=folder)
        trash = executor._resolve_same_volume_trash(src)
        row = self.entry(src, trash)
        folder.rename(self.work / "reviewed")
        folder.mkdir()
        self.file(folder=folder)
        with self.assertRaisesRegex(ValueError, "源目录已变化"):
            executor._move_to_macos_trash(row)
        folder.rename(self.work / "decoy")
        folder.symlink_to(self.work / "reviewed")
        with self.assertRaises((OSError, ValueError)):
            executor._trash_verified(src, row["identity"], Path(row["trash_path"]))
        folder.rename(self.work / "alias")
        (self.work / "reviewed").rename(folder)
        with patch.object(executor.os, "getuid", return_value=os.getuid() + 1), self.assertRaises(ValueError):
            executor._trash_verified(src, row["identity"], Path(row["trash_path"]))
        src.rename(folder / "reviewed.mov")
        self.file(folder=folder)  # Same name and bytes, different inode.
        with self.assertRaisesRegex(ValueError, "原件变化"):
            executor._move_to_macos_trash(row)
        src.rename(folder / "other.mov")
        src.symlink_to(folder / "reviewed.mov")
        with self.assertRaisesRegex(ValueError, "只允许"):
            executor._trash_verified(src, identity(src), Path(row["trash_path"]))
        src.rename(folder / "link")
        (folder / "reviewed.mov").rename(src)
        Path(row["trash_path"]).write_text("occupied")
        row["identity"] = identity(src)
        with self.assertRaises(FileExistsError):
            executor._move_to_macos_trash(row)
        self.assertEqual(Path(row["trash_path"]).read_text(), "occupied")
        self.assertEqual(src.read_bytes(), b"original")

    def test_offload_records_real_trash_and_restore_checks_it(self):
        src = self.file()
        inode = src.stat().st_ino
        archive = self.home / "archive/clip.mov"
        archive.parent.mkdir()
        # Content policy only admits Home folders today. Stub that layer, keep the real move and ledger.
        for name, value in (("_check_idle", None), ("_destination", archive)):
            self.stack.enter_context(patch.object(executor, name, return_value=value))
        result = executor.cmd_offload(str(src), str(self.home), "trash", False, identity(src))
        self.assertTrue(result["ok"], result)
        trash = self.leaf / result["id"]
        row = json.loads(executor.OFFLOAD_LEDGER.read_bytes())[0]
        self.assertEqual((row["trash_path"], row["original_action"]), (str(trash), "trashed"))
        self.assertEqual(trash.stat().st_ino, inode)
        self.assertEqual(archive.read_bytes(), b"original")
        with patch.object(executor, "in_data_folder", return_value=True), \
             patch.object(executor, "file_action", return_value="move_external"), \
             patch.object(executor, "collect_safety_context", return_value={}), \
             patch.object(executor, "evaluate_safety", return_value=dict(hard_protected=False, hard_reason="")):
            for state in ("trashed", "pending_trash"):
                row["original_action"] = state
                executor._publish_ledger([row])
                # Passing the Trash checks exposes the next one. The fixture archive is not in the standard layout.
                self.assertIn("归档路径", executor.cmd_restore(row["id"])["error"])
            trash.rename(self.leaf / "reviewed")
            trash.write_bytes(b"original")
            self.assertIn("移入状态不明", executor.cmd_restore(row["id"])["error"])
            row["trash_path"] = str(self.home / ".Trash" / row["id"])
            executor._publish_ledger([row])
            self.assertIn("原路径已占用或父目录身份变化", executor.cmd_restore(row["id"])["error"])
        self.assertFalse(src.exists())

    def test_unusable_trash_stops_before_copy(self):
        src = self.file()
        self.trashes.symlink_to(self.work)
        with patch.object(executor, "_check_idle"), \
             patch.object(executor, "_destination", side_effect=AssertionError("copied before Trash check")):
            result = executor.cmd_offload(str(src), str(self.home), "trash", False, identity(src))
        self.assertIn("检查同卷废纸篓失败", result["error"])
        self.assertTrue(src.exists())
        self.assertFalse(executor.OFFLOAD_LEDGER.exists())

    def test_exfat_same_volume_trash_and_apfs_root_trashes_hint(self):
        src = self.file()
        inode = src.stat().st_ino
        self.trashes.mkdir(mode=0o777)
        self.trashes.chmod(0o777)  # No sticky bit (as on ExFAT/MSDOS).
        self.leaf.mkdir(mode=0o777)
        self.leaf.chmod(0o777)
        with patch.object(executor, "_parse_mount_fs_types", return_value={str(self.mount): "exfat"}):
            trash = executor._resolve_same_volume_trash(src)
            self.assertEqual(trash, self.leaf)
            row = self.entry(src, trash)
            self.assertTrue(executor._move_to_macos_trash(row)[0])
            self.assertEqual(Path(row["trash_path"]).stat().st_ino, inode)
            # Symlink .Trashes is still refused on ExFAT.
            self.reset()
            self.trashes.symlink_to(self.work)
            src2 = self.file("clip2.mov")
            with self.assertRaisesRegex(ValueError, "不安全"):
                executor._resolve_same_volume_trash(src2)
        # APFS root-owned 01311 .Trashes where .Trashes/<uid> is missing gives clear Finder hint.
        self.reset()
        self.trashes.mkdir(mode=0o700)
        src3 = self.file("clip3.mov")
        real_stat = os.stat
        real_mkdir = os.mkdir

        def fake_stat(path, *args, **kwargs):
            st = real_stat(path, *args, **kwargs)
            if path == ".Trashes":
                return type("S", (), {"st_mode": stat.S_IFDIR | 0o1311, "st_dev": st.st_dev, "st_uid": 0})()
            return st

        def fake_mkdir(path, *args, **kwargs):
            if str(path).startswith(".Trashes/"):
                raise PermissionError(13, "Permission denied")
            return real_mkdir(path, *args, **kwargs)

        with patch.object(executor.os, "stat", side_effect=fake_stat), \
             patch.object(executor.os, "mkdir", side_effect=fake_mkdir):
            with self.assertRaisesRegex(ValueError, "访达"):
                executor._resolve_same_volume_trash(src3)

    def test_archive_folder_needs_an_owner_not_a_private_mode(self):
        folder = self.work / "归档"
        folder.mkdir()
        for mode in (0o700, 0o755, 0o750):
            folder.chmod(mode)
            self.assertEqual(executor._external(folder), (self.mount, "apfs"))
        self.assertEqual(executor._external(self.mount), (self.mount, "apfs"))
        somebody = patch.object(executor.os, "getuid", return_value=os.getuid() + 1)

        def mounted_as(fs):
            return patch.object(executor, "_parse_mount_fs_types", return_value={str(self.mount): fs} if fs else {})

        for fs in ("apfs", "hfs"):
            with mounted_as(fs), somebody, self.assertRaisesRegex(ValueError, "当前用户"):
                executor._external(folder)
        # Owner and mode mean nothing on these: the driver shows the same made-up values for everything.
        folder.chmod(0o777)
        for fs in ("exfat", "msdos", "smbfs"):
            with mounted_as(fs), somebody:
                self.assertEqual(executor._external(folder), (self.mount, fs))
        for fs in ("nfs", "lifs", ""):
            with mounted_as(fs), self.assertRaisesRegex(ValueError, "不支持该文件系统"):
                executor._external(folder)
        link = self.work / "link"
        link.symlink_to(folder)
        with mounted_as("exfat"), self.assertRaisesRegex(ValueError, "软链"):
            executor._external(link)
        folder.chmod(0o500)
        with self.assertRaisesRegex(ValueError, "访问受限"):
            executor._external(folder)
        self.assertEqual(executor._external(folder, writing=False), (self.mount, "apfs"))

    def test_installer_behind_linked_downloads_goes_to_the_trash_of_its_disk(self):
        """Real link, real mount table, real rename."""
        downloads = self.work / "download"
        downloads.mkdir()
        (self.home / "Downloads").symlink_to(downloads)
        image = downloads / "Widget-1.2.dmg"
        with image.open("wb") as f:
            f.truncate(21_000_000)
        old = time.time() - 10 * 86400
        os.utime(image, (old, old))
        info = self.home / "Applications/Widget.app/Contents/Info.plist"
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({"CFBundleName": "Widget"}))
        graph = self.home / "app_graph.sqlite"
        with closing(sqlite3.connect(graph)) as con, con:
            con.execute("CREATE TABLE apps(path TEXT, name TEXT)")
            con.execute("INSERT INTO apps VALUES(?,?)", (str(self.home / "Applications/Widget.app"), "Widget"))
        ctx = dict(launchd_paths={}, launchd_index=(), symlink_index=(), running_cmds=[], running_names=[],
                   running_cmd_blob="", running_apps=set(), active_installer_roots=frozenset(), issues=[],
                   symlink_targets={executor.scan_safety._key(downloads): frozenset({"~/Downloads"})})
        targeted = executor.targeted_cleanup
        for owner, name, value in (
                (targeted, "HOME", self.home), (targeted, "APPS_DIR", self.home / "Applications"),
                (targeted, "APP_GRAPH", graph), (targeted, "mounted_images", set),
                (targeted, "collect_safety_context", lambda: ctx), (targeted, "processes", lambda: []),
                (targeted, "require_native_idle", lambda *_a, **_k: None),
                (executor.scan_safety, "HOME_STR", str(self.home)),
                (executor.scan_safety, "PINS_PATH", self.home / "pins.json")):
            self.stack.enter_context(patch.object(owner, name, value))
        inode = image.stat().st_ino
        result = executor.cmd_trash_targeted(targeted.INSTALLERS, str(image), identity(image))
        self.assertTrue(result["ok"], result)
        moved = Path(result["trash_path"])
        self.assertEqual((moved.parent, moved.stat().st_ino), (self.leaf, inode))
        self.assertFalse(image.exists())
        self.assertFalse((self.home / ".Trash").exists())
        self.assertEqual(json.loads(executor.OFFLOAD_LEDGER.read_bytes())[0]["original_action"], "trashed")

    def test_cmd_offload_rolls_back_pending_trash_on_post_ledger_failure(self):
        src = self.file("rollback.mov")
        ident = identity(src)
        archive = self.home / "archive/rollback.mov"
        archive.parent.mkdir()
        for name, value in (("_check_idle", None), ("_destination", archive)):
            self.stack.enter_context(patch.object(executor, name, return_value=value))
        with patch.object(executor, "_move_to_macos_trash", side_effect=OSError("trash_failed")):
            result = executor.cmd_offload(str(src), str(self.home), "trash", False, ident)
        self.assertFalse(result["ok"])
        self.assertTrue(src.exists())
        rows = json.loads(executor.OFFLOAD_LEDGER.read_bytes())
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["original_action"], "retained")
        self.assertIsNone(rows[0]["trash_path"])


class RealExFAT(unittest.TestCase):
    """The mode bits and names a real exFAT driver reports, on a disposable image."""

    def test_archive_folder_and_names(self):
        name = "MP" + uuid.uuid4().hex[:8].upper()
        with tempfile.TemporaryDirectory(prefix="mp-exfat-") as scratch:
            image, mount = Path(scratch) / "fixture.dmg", Path("/Volumes") / name
            for args in (["create", "-size", "20m", "-fs", "ExFAT", "-volname", name, image],
                         ["attach", "-nobrowse", image]):
                if subprocess.run(["/usr/bin/hdiutil", *args], capture_output=True, timeout=60).returncode:
                    self.skipTest("hdiutil cannot provide an exFAT volume")
            try:
                folder = mount / "归档"
                folder.mkdir(mode=0o755)
                self.assertEqual(executor._external(folder), (mount, "exfat"))
                self.assertEqual(executor._external(mount), (mount, "exfat"))
                (folder / "e\u0301.txt").write_bytes(b"same")
                entry = offload_checks.manifest(folder)["\u00e9.txt"]
                self.assertIn(entry.raw_rel, os.listdir(folder))
                self.assertEqual(len(offload_checks.sha256(str(folder / entry.raw_rel), bytearray(99), expected=entry)), 64)
            finally:
                subprocess.run(["/usr/bin/hdiutil", "detach", "-force", str(mount)], capture_output=True,
                               timeout=60, check=True)


class OffloadChecksHardening(unittest.TestCase):
    def test_verify_opens_names_as_stored(self):
        """A Linux file server looks names up byte by byte. Opening the NFC spelling would fail there."""
        real = os.open

        def exact(path, flags, *args, **kwargs):
            if os.path.basename(path) not in os.listdir(os.path.dirname(path)):
                raise FileNotFoundError(2, "no such name", path)
            return real(path, flags, *args, **kwargs)

        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            names = {"source": "e\u0301", "copy": "\u00e9"}
            for side, name in names.items():
                (root / side / name).mkdir(parents=True)
                (root / side / name / f"{name}.txt").write_bytes(b"same")
            source, copy = root / "source", root / "copy"
            before = offload_checks.manifest(source)
            self.assertEqual(set(before), {"", "\u00e9", "\u00e9/\u00e9.txt"})  # Compared in one form,
            self.assertEqual(before["\u00e9/\u00e9.txt"].raw_rel, "e\u0301/e\u0301.txt")  # opened in the stored one.
            with patch.object(offload_checks.os, "open", side_effect=exact):
                offload_checks.verify(source, copy, before, lambda *_: None)
                (copy / "\u00e9/\u00e9.txt").write_bytes(b"diff")
                with self.assertRaisesRegex(ValueError, "SHA-256"):
                    offload_checks.verify(source, copy, before, lambda *_: None)

    def test_sha256_nofollow_identity_and_nfc_collision(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            f = root / "sample.bin"
            f.write_bytes(b"hello macpulse")
            entry = offload_checks.manifest(f)[""]
            buf = bytearray(4096)
            digest = offload_checks.sha256(str(f), buf, expected=entry)
            self.assertEqual(len(digest), 64)
            # Symlink rejected via O_NOFOLLOW_ANY.
            link = root / "alias.bin"
            link.symlink_to(f)
            with self.assertRaises(OSError):
                offload_checks.sha256(str(link), buf)
            # Identity mismatch rejected.
            bad = entry._replace(size=entry.size + 1)
            with self.assertRaisesRegex(ValueError, "身份发生变化"):
                offload_checks.sha256(str(f), buf, expected=bad)
            # NFC normalization and collision rejection in manifest().
            sub = root / "dir"
            sub.mkdir()
            (sub / "e\u0301.txt").write_bytes(b"a")
            m = offload_checks.manifest(sub)
            self.assertIn("\u00e9.txt", m)
            st = (sub / "e\u0301.txt").lstat()

            class FakeEntry:
                def __init__(self, name):
                    self.name = name
                    self.path = str(sub / name)

                def stat(self, *, follow_symlinks=True):
                    return st

            class FakeScan:
                def __enter__(self):
                    return iter([FakeEntry("e\u0301.txt"), FakeEntry("\u00e9.txt")])

                def __exit__(self, *args):
                    return False

            with patch.object(offload_checks.os, "scandir", return_value=FakeScan()):
                with self.assertRaisesRegex(ValueError, "归一化冲突"):
                    offload_checks.manifest(sub)


if __name__ == "__main__":
    unittest.main()
