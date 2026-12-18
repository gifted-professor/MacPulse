"""Marks made by the user: what they cover, when they stop counting and who may write them."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import datetime as dt
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

SCANNER = Path(__file__).resolve().parents[1] / "scanner"
sys.path.insert(0, str(SCANNER))
import user_memory as memory

BEIJING = dt.timezone(dt.timedelta(hours=8))
KEEP, ARCHIVE, OBSOLETE = "keep_long_term", "plan_archive", "confirmed_obsolete"


class Store(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name).resolve()
        self.file = self.tmp / "config/macpulse/user_context_memory.json"
        self.work = self.tmp / "work"
        self.work.mkdir()

    def folder(self, name, *files):
        path = self.work / name
        path.mkdir(parents=True)
        for f in files:
            target = path / f
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(b"x")
        return path

    def mark(self, path, intent, **options):
        options = {"source": "user_click", "confirmed_by_user": True, "memory_path": self.file, **options}
        return memory.set_memory(path, intent, **options)

    def find(self, path, **options):
        return memory.resolve_memory_for_path(path, memory_path=self.file, **options)

    def rows(self):
        return memory.load_memories(self.file)

    def rewrite(self, **fields):
        """Change stored fields the way time or another machine would."""
        doc = json.loads(self.file.read_text())
        doc["memories"][0].update(fields)
        self.file.write_text(json.dumps(doc))


class Persistence(Store):
    def test_private_file_with_the_full_identity(self):
        path = self.folder("项目")
        row = self.mark(path, KEEP, note="  客户还会返工 ")
        self.assertEqual(stat.S_IMODE(self.file.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.file.parent.stat().st_mode), 0o700)
        self.assertEqual([p.name for p in self.file.parent.iterdir()], [self.file.name])  # No staging file is left.
        st = path.stat()
        self.assertEqual((row["dev"], row["ino"], row["uid"]), (st.st_dev, st.st_ino, os.getuid()))
        self.assertEqual((row["canonical_path"], row["note"], row["status"]), (str(path), "客户还会返工", "active"))
        self.assertRegex(row["volume_uuid"], r"^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$")
        self.assertRegex(row["device_id"], r"^mac_[0-9a-f]{16}$")
        self.assertTrue(set(memory.IDENTITY_FIELDS) < set(row))
        self.assertTrue(row["created_at"].endswith("+08:00"))
        self.assertEqual(self.rows(), [row])

    def test_volume_uuid_matches_diskutil(self):
        info = subprocess.run(["/usr/sbin/diskutil", "info", "-plist", "/System/Volumes/Data"],
                              capture_output=True, timeout=30)
        if info.returncode:
            self.skipTest("diskutil is not available")
        self.assertEqual(memory.volume_uuid(Path.home()), plistlib.loads(info.stdout)["VolumeUUID"])

    def test_every_writer_needs_an_explicit_confirmation(self):
        path = self.folder("a")
        for answer in (False, None, 1, "true", "yes"):
            with self.subTest(answer=answer):
                with self.assertRaises(memory.ConfirmationRequired):
                    self.mark(path, OBSOLETE, confirmed_by_user=answer)
                with self.assertRaises(memory.ConfirmationRequired):
                    memory.revoke_memory(path, confirmed_by_user=answer, memory_path=self.file)
                with self.assertRaises(memory.ConfirmationRequired):
                    memory.purge_memories(confirmed_by_user=answer, memory_path=self.file)
        with self.assertRaises(memory.ConfirmationRequired):
            memory.set_memory(path, KEEP, source="user_click", memory_path=self.file)
        self.assertFalse(self.file.parent.exists())  # Not even the folder was created.

    def test_rejects_wrong_values(self):
        path = self.folder("a")
        for options in ({"source": "model"}, {"note": "长" * 501}, {"note": "a\0b"}, {"note": None},
                        {"expires_at": "2020-01-01T00:00:00+08:00"}, {"expires_at": "2099-01-01T00:00:00"}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.mark(path, KEEP, **options)
        with self.assertRaises(ValueError):
            self.mark(path, "delete_now")
        with self.assertRaises(ValueError):
            self.mark("relative/path", KEEP)
        with self.assertRaises(FileNotFoundError):
            self.mark(self.work / "missing", KEEP)
        for broad in ("/", "/Users", str(Path.home())):
            with self.subTest(broad=broad), self.assertRaises(ValueError):
                self.mark(broad, KEEP)
        self.assertEqual(self.rows(), [])

    def test_confirmation_is_tied_to_the_scanned_object(self):
        path = self.folder("a")
        st = path.stat()
        self.mark(path, OBSOLETE, expected_identity={"device": st.st_dev, "inode": st.st_ino})
        path.rename(self.work / "old")
        path.mkdir()
        with self.assertRaises(ValueError):
            self.mark(path, OBSOLETE, expected_identity={"device": st.st_dev, "inode": st.st_ino})

    def test_untrusted_files_are_refused_and_never_overwritten(self):
        path = self.folder("a")
        self.mark(path, KEEP)
        good = self.file.read_bytes()

        def refused():
            before = self.file.read_bytes()
            with self.assertRaises(memory.MemoryStoreError):
                self.rows()
            with self.assertRaises(memory.MemoryStoreError):
                self.mark(path, ARCHIVE)
            self.assertEqual(self.file.read_bytes(), before)

        for mode in (0o644, 0o640, 0o700):
            with self.subTest(mode=oct(mode)):
                self.file.chmod(mode)
                refused()
        self.file.chmod(0o600)
        doc = json.loads(good)
        row = doc["memories"][0]
        for bad in (b"{", b"[]", b"\xff", json.dumps({**doc, "schema_version": 2}).encode(),
                    json.dumps({**doc, "memories": [{**row, "intent": "x"}]}).encode(),
                    json.dumps({**doc, "memories": [{**row, "extra": 1}]}).encode(),
                    json.dumps({**doc, "memories": [{**row, "canonical_path": "/"}]}).encode(),
                    json.dumps({**doc, "memories": [{**row, "created_at": "2026-01-01T00:00:00"}]}).encode(),
                    json.dumps({**doc, "memories": [row, row]}).encode()):
            with self.subTest(bad=bad[:60]):
                self.file.write_bytes(bad)
                refused()
        self.file.write_bytes(good)
        os.link(self.file, self.tmp / "second-name")
        refused()
        (self.tmp / "second-name").unlink()
        with patch.object(memory.os, "getuid", return_value=os.getuid() + 1):
            with self.assertRaises(memory.MemoryStoreError):
                self.rows()
        self.assertEqual(len(self.rows()), 1)

    def test_links_and_open_folders_are_refused(self):
        path = self.folder("a")
        self.mark(path, KEEP)
        real = self.tmp / "elsewhere.json"
        self.file.rename(real)
        self.file.symlink_to(real)
        with self.assertRaises(memory.MemoryStoreError):
            self.rows()
        with self.assertRaises(memory.MemoryStoreError):
            self.mark(path, KEEP)
        self.file.unlink()
        real.rename(self.file)
        self.file.parent.chmod(0o770)
        with self.assertRaises(memory.MemoryStoreError):
            self.rows()
        self.file.parent.chmod(0o700)
        linked = self.tmp / "linked"
        linked.symlink_to(self.file.parent)
        with self.assertRaises(memory.MemoryStoreError):
            memory.load_memories(linked / self.file.name)

    def test_concurrent_writers_lose_nothing(self):
        paths = [self.folder(f"p{i}") for i in range(24)]
        errors = []

        def work(part):
            try:
                for p in part:
                    self.mark(p, KEEP)
            except Exception as exc:
                errors.append(exc)

        threads = [threading.Thread(target=work, args=(paths[i::4],)) for i in range(4)]
        [t.start() for t in threads]
        [t.join(30) for t in threads]
        self.assertEqual(errors, [])
        self.assertEqual({r["canonical_path"] for r in self.rows()}, set(map(str, paths)))

    def test_revoke_and_purge(self):
        a, b, c = (self.folder(n) for n in "abc")
        first = self.mark(a, KEEP)
        self.mark(b, OBSOLETE, source="user_confirmed_qa")
        self.mark(c, ARCHIVE)
        done = memory.revoke_memory(first["id"], confirmed_by_user=True, memory_path=self.file)
        self.assertEqual([r["status"] for r in done], ["revoked"])
        self.assertIsNone(self.find(a))
        self.assertEqual(len(memory.revoke_memory(b, confirmed_by_user=True, memory_path=self.file)), 1)
        self.assertIsNone(self.find(b))
        self.assertEqual(memory.revoke_memory(b, confirmed_by_user=True, memory_path=self.file), [])
        self.assertEqual(len(self.rows()), 3)  # Withdrawn marks stay visible until they are erased.

        def purge(**options):
            return memory.purge_memories(confirmed_by_user=True, memory_path=self.file, **options)
        self.assertEqual(purge(source="user_confirmed_qa"), 1)
        self.assertEqual(purge(status="revoked"), 1)
        self.assertEqual(purge(ids="mem_0000000000000000"), 0)
        self.assertEqual([r["canonical_path"] for r in self.rows()], [str(c)])
        self.assertEqual(purge(), 1)
        self.assertFalse(self.file.exists())
        self.assertEqual(purge(), 0)

    def test_purge_all_clears_a_damaged_file_or_link(self):
        self.mark(self.folder("a"), KEEP)
        self.file.write_bytes(b"broken")
        self.assertEqual(memory.purge_memories(confirmed_by_user=True, memory_path=self.file), 0)
        self.assertFalse(self.file.exists())
        other = self.tmp / "other.json"
        other.write_text("untouched")
        self.file.symlink_to(other)
        memory.purge_memories(confirmed_by_user=True, memory_path=self.file)
        self.assertFalse(os.path.lexists(self.file))
        self.assertEqual(other.read_text(), "untouched")


class KeepLongTerm(Store):
    def test_protects_everything_below(self):
        project = self.folder("项目", "素材/a.mov")
        self.mark(project, KEEP)
        own = self.find(project)
        self.assertEqual((own["relation"], own["inherited"], own["effective"]), ("self", False, True))
        (project / "later").mkdir()
        for child in (project / "素材/a.mov", project / "later", project / "not-there-yet"):
            with self.subTest(child=child.name):
                found = self.find(child)
                self.assertEqual((found["intent"], found["relation"], found["effective"]), (KEEP, "ancestor", True))
        self.assertIsNone(self.find(self.folder("项目2")))  # A common prefix is no ancestor.
        self.assertEqual(self.find(self.work)["relation"], "contains")  # Protection does not spread upwards.

    def test_parent_learns_about_a_kept_child(self):
        project = self.folder("a", "inner/x")
        self.mark(project / "inner", KEEP)
        found = self.find(project)
        self.assertEqual((found["relation"], len(found["kept_below"])), ("contains", 1))
        self.mark(project, OBSOLETE)
        found = self.find(project)
        self.assertEqual((found["intent"], found["effective"], found["status"]), (OBSOLETE, False, "active"))
        self.assertIn("inner", found["reason"])

    def test_follows_the_object_and_still_covers_a_reused_path(self):
        path = self.folder("a", "x")
        self.mark(path, KEEP)
        moved = path.rename(self.work / "moved")
        found = self.find(moved / "x")
        self.assertEqual((found["effective"], found["needs_reconfirm"]), (True, False))
        path.mkdir()
        found = self.find(path)
        self.assertEqual((found["effective"], found["needs_reconfirm"]), (True, True))
        self.mark(path, OBSOLETE)  # A newer decision about the new object settles it.
        self.assertEqual(self.find(path)["intent"], OBSOLETE)
        self.assertEqual(self.find(moved)["intent"], KEEP)

    def test_wins_over_an_obsolete_mark_below(self):
        project = self.folder("a", "old/x")
        obsolete = self.mark(project / "old", OBSOLETE)
        self.mark(project, KEEP)
        found = self.find(project / "old")
        self.assertEqual((found["intent"], found["conflict_ids"]), (KEEP, [obsolete["id"]]))

    def test_later_writes_change_nothing_but_expiry_does(self):
        path = self.folder("a")
        soon = dt.datetime.now(BEIJING) + dt.timedelta(days=1)
        self.mark(path, KEEP, expires_at=soon)
        (path / "new").write_text("x")
        self.assertTrue(self.find(path)["effective"])
        self.assertIsNone(self.find(path, now=soon + dt.timedelta(seconds=1)))

    def test_editing_keeps_the_first_date(self):
        path = self.folder("a")
        first = self.mark(path, KEEP)
        second = self.mark(path, KEEP, note="改备注")
        self.assertEqual((second["id"], second["created_at"]), (first["id"], first["created_at"]))
        self.assertGreater(second["updated_at"], first["updated_at"])
        self.assertEqual(len(self.rows()), 1)

    def test_reaches_through_links(self):
        path = self.folder("a", "x")
        link = self.work / "link"
        link.symlink_to(path)
        self.assertEqual(self.mark(link, KEEP)["canonical_path"], str(path))
        self.assertTrue(self.find(path / "x")["effective"] and self.find(link / "x")["effective"])

    def test_sentinel_source_needs_the_marker_file(self):
        path = self.folder("a", "x")
        with self.assertRaises(ValueError):
            self.mark(path, KEEP, source="sentinel")
        (path / ".macpulse-protect").touch()
        with self.assertRaises(ValueError):
            self.mark(path, OBSOLETE, source="sentinel")
        self.assertEqual(self.mark(path, KEEP, source="sentinel")["source"], "sentinel")


class ConfirmedObsolete(Store):
    def marked(self, *files):
        path = self.folder("旧实验", *(files or ("run/a.bin",)))
        self.row = self.mark(path, OBSOLETE)
        found = self.find(path)
        self.assertEqual((found["intent"], found["relation"], found["effective"]), (OBSOLETE, "self", True))
        return path

    def assert_void(self, path, words, *, stored=True, **options):
        found = self.find(path, **options)
        self.assertEqual((found["intent"], found["effective"], found["needs_reconfirm"]), (OBSOLETE, False, True))
        self.assertIn(words, found["reason"])
        row = next(r for r in self.rows() if r["id"] == self.row["id"])
        self.assertEqual(row["status"], "invalidated" if stored else "active")
        self.assertEqual(bool(row["invalidated_reason"]), stored)

    def test_never_reaches_children(self):
        path = self.marked("run/a.bin")
        self.assertIsNone(self.find(path / "run"))
        self.assertIsNone(self.find(path / "run/a.bin"))
        (path / "new.bin").write_bytes(b"x")
        self.assertIsNone(self.find(path / "new.bin"))
        self.assertIsNone(self.find(self.work))

    def test_new_file_voids_it_for_good(self):
        path = self.marked()
        (path / "run/new.bin").write_bytes(b"x")
        self.assert_void(path, "新的写入")
        (path / "run/new.bin").unlink()
        self.assertFalse(self.find(path)["effective"])

    def test_write_inside_an_existing_file(self):
        path = self.marked("deep/er/a.bin")
        with open(path / "deep/er/a.bin", "ab") as f:
            f.write(b"more")
        self.assert_void(path, "新的写入")

    def test_moving_in_an_old_file_counts_as_a_write(self):
        path = self.marked()
        old = self.work / "old.bin"
        old.write_bytes(b"x")
        os.utime(old, (1, 1))
        old.rename(path / "run/old.bin")
        self.assert_void(path, "新的写入")

    def test_finder_view_files_do_not_count(self):
        path = self.marked("run/.DS_Store")
        (path / "run/.DS_Store").write_bytes(b"Bud1 opened in Finder")
        self.assertTrue(self.find(path)["effective"])

    def test_known_write_time_is_an_additional_reason_only(self):
        path = self.marked()
        self.assertTrue(self.find(path, newest_mtime=1.0)["effective"])
        (path / "x").write_bytes(b"x")
        self.assert_void(path, "新的写入", newest_mtime=1.0)  # An old value from a snapshot proves nothing.

    def test_snapshot_time_after_the_mark(self):
        path = self.marked()
        self.assert_void(path, "新的写入", newest_mtime=time.time() + 5)

    def test_reused_path(self):
        path = self.marked()
        original = path.rename(self.work / "aside")
        path.mkdir()
        os.utime(path, (1, 1))
        self.assert_void(path, "另一个对象")
        path.rmdir()
        original.rename(path)
        self.assertFalse(self.find(path)["effective"])  # Putting the old one back does not revive the mark.

    def test_replaced_file_has_another_inode(self):
        path = self.folder("f", "a.mov") / "a.mov"
        self.row = self.mark(path, OBSOLETE)
        twin = path.with_name("b.mov")
        twin.write_bytes(b"x")
        os.utime(twin, (1, 1))
        os.replace(twin, path)
        self.assertNotEqual(path.stat().st_ino, self.row["ino"])
        self.assert_void(path, "另一个对象")

    def test_moved_object(self):
        path = self.marked()
        self.assert_void(path.rename(self.work / "elsewhere"), "移动")

    def test_replaced_volume(self):
        path = self.marked()
        with patch.object(memory, "volume_uuid", return_value="00000000-0000-0000-0000-000000000001"):
            self.assert_void(path, "卷已更换")

    def test_changed_device_number(self):
        path = self.marked()
        self.rewrite(dev=self.row["dev"] + 1)
        self.assert_void(path, "设备号")

    def test_mark_from_another_mac_or_user(self):
        for field, value in (("device_id", "mac_0000000000000000"), ("uid", os.getuid() + 1)):
            with self.subTest(field=field):
                path = self.folder(field)
                self.row = self.mark(path, OBSOLETE)
                doc = json.loads(self.file.read_text())
                doc["memories"][-1][field] = value
                self.file.write_text(json.dumps(doc))
                self.assert_void(path, "另一台电脑")

    def test_expired(self):
        path = self.folder("a")
        soon = dt.datetime.now(BEIJING) + dt.timedelta(days=1)
        self.row = self.mark(path, OBSOLETE, expires_at=soon.isoformat())
        self.assert_void(path, "有效期", now=soon + dt.timedelta(seconds=1))

    def test_what_cannot_be_checked_is_not_effective_and_not_final(self):
        path = self.marked()
        self.assert_void(path, "未能确认", stored=False, deadline=0)
        with patch.object(memory, "volume_uuid", return_value=""):
            self.assert_void(path, "无法核实", stored=False)
        aside = path.rename(self.work / "aside")
        self.assert_void(path, "不可访问", stored=False)  # For instance an unplugged disk.
        aside.rename(path)
        self.assertTrue(self.find(path)["effective"])

    def test_unreadable_folder_is_not_cleared(self):
        path = self.marked("run/a", "closed/b")
        (path / "closed").chmod(0)
        self.addCleanup((path / "closed").chmod, 0o700)
        self.assert_void(path, "未能确认", stored=False)

    def test_confirming_again_restarts_the_clock(self):
        path = self.marked()
        (path / "x").write_bytes(b"x")
        self.assert_void(path, "新的写入")
        again = self.mark(path, OBSOLETE)
        self.assertEqual((again["id"], again["status"]), (self.row["id"], "active"))
        self.assertGreater(again["created_at"], self.row["created_at"])
        self.assertTrue(self.find(path)["effective"])

    def test_confirming_again_before_anyone_noticed_the_write(self):
        path = self.marked()
        (path / "x").write_bytes(b"x")
        self.mark(path, OBSOLETE)  # The user has seen the folder as it is now.
        self.assertTrue(self.find(path)["effective"])

    def test_link_is_not_its_target(self):
        path = self.marked()
        link = self.work / "link"
        link.symlink_to(path)
        with self.assertRaises(ValueError):
            self.mark(link, OBSOLETE)
        self.assertIsNone(self.find(link))

    def test_lookup_can_be_strictly_read_only(self):
        path = self.marked()
        (path / "x").write_bytes(b"x")
        before = self.file.read_bytes(), self.file.stat().st_mtime_ns
        self.assertFalse(self.find(path, persist_invalidation=False)["effective"])
        rows = memory.MemoryIndex(self.rows())
        self.assertFalse(memory.resolve_memory_for_path(path, memories=rows)["effective"])
        self.assertEqual((self.file.read_bytes(), self.file.stat().st_mtime_ns), before)

    def test_unwritable_store_does_not_change_the_answer(self):
        path = self.marked()
        (path / "x").write_bytes(b"x")
        with patch.object(memory, "atomic_write", side_effect=OSError("read-only")):
            self.assertFalse(self.find(path)["effective"])

    def test_race_with_a_new_confirmation(self):
        path = self.marked()
        stale = self.rows()[0]
        self.mark(path, OBSOLETE)
        memory._invalidate({stale["id"]: (stale["updated_at"], "过期的判断")}, self.file, dt.datetime.now(BEIJING))
        self.assertEqual(self.rows()[0]["status"], "active")


class PlanArchive(Store):
    def test_bound_to_the_object_but_not_to_later_writes(self):
        path = self.folder("a", "x")
        self.mark(path, ARCHIVE)
        (path / "y").write_bytes(b"x")
        self.assertTrue(self.find(path)["effective"])
        self.assertIsNone(self.find(path / "x"))
        path.rename(self.work / "b")
        path.mkdir()
        found = self.find(path)
        self.assertEqual((found["effective"], found["status"]), (False, "invalidated"))


class Scale(Store):
    def test_many_marks_stay_fast(self):
        first = self.mark(self.folder("a"), KEEP)
        rows = [{**first, "id": f"mem_{i:016x}", "ino": first["ino"] + i, "canonical_path": f"/Volumes/X/p/{i}"}
                for i in range(1, memory.ROW_LIMIT)] + [first]
        index = memory.MemoryIndex(rows)
        start = time.perf_counter()
        for _ in range(50):
            self.assertTrue(memory.resolve_memory_for_path(self.work / "a/sub", memories=index)["effective"])
        self.assertLess(time.perf_counter() - start, 1.0)


if __name__ == "__main__":
    unittest.main()
