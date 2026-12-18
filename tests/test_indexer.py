"""Exercise the bundled D1 writer with isolated real files and FSEvents."""
import sys
sys.dont_write_bytecode = True

from contextlib import closing
import json
import os
from pathlib import Path
import select
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import scan_tree


@unittest.skipUnless(os.environ.get("MP_TEST_HELPERS"), "requires bundled MacPulse helpers")
class DiskIndex(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "目录 100%_"
        self.root.mkdir()
        self.db = self.base / "index.sqlite"
        self.exe = str(Path(os.environ["MP_TEST_HELPERS"]) / "mp_indexer")
        self.command = [self.exe, "--root", str(self.root), "--db", str(self.db)]

    def update(self, *dirty, incremental=False):
        cmd = list(self.command)
        if dirty:
            cmd.extend(["--dirty-dirs", *map(str, dirty)])
        elif incremental:
            cmd.append("--incremental")
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["errors"], 0)
        return report

    def rows(self, sql, *values):
        with closing(sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True)) as db:
            db.row_factory = sqlite3.Row
            return [dict(row) for row in db.execute(sql, values)]

    def folder(self, path):
        return self.rows("SELECT * FROM dirs WHERE path=?", str(path))[0]

    def test_zero_delta_and_rescan_ids(self):
        src = self.root / "first"
        nested = src / "sub"
        nested.mkdir(parents=True)
        (src / "empty").touch()
        (src / "a.txt").write_bytes(b"x" * 5099)
        (self.root / "alias").symlink_to(src)
        (self.root / "tmp.code_sign_clone").mkdir()
        (self.root / "tmp.code_sign_clone" / "ignored").write_bytes(b"x")
        (nested / "b").write_bytes(b"b" * 9000)
        os.link(src / "a.txt", nested / "c")
        with (nested / "sparse").open("wb") as f:
            f.seek(50000000)
            f.write(b"z")
        before = self.update()
        expected = scan_tree.measure(str(self.root), {src.stat().st_dev}, time.monotonic()+10)
        for key in ("file_count", "physical_bytes", "dir_count"):
            self.assertEqual(before[key], expected[key], key)
        self.assertEqual(before["logical_bytes"], 50000001 + 5099 + 9000)
        self.assertEqual(self.rows("PRAGMA journal_mode")[0]["journal_mode"], "wal")
        print("PASS D1 Python parity physical_bytes=%d files=%d dirs=%d delta_bytes=0 delta_files=0" %
              (before["physical_bytes"], before["file_count"], before["dir_count"]))
        ids = {r["ino"]: r["dir_id"] for r in self.rows("SELECT * FROM dirs")}
        self.update()
        self.assertEqual({r["ino"]: r["dir_id"] for r in self.rows("SELECT * FROM dirs")}, ids)
        kept = self.root / "new"
        src.rename(kept)
        (kept / "sub").rename(self.base / "retired")
        src.mkdir()
        self.update()
        self.assertGreater(self.folder(src)["dir_id"], max(ids.values()))
        self.assertEqual(self.folder(kept)["dir_id"], ids[kept.stat().st_ino])
        self.assertEqual(self.rows("SELECT * FROM dirs WHERE ino=?", (self.base / "retired").stat().st_ino), [])
        self.assertEqual(self.rows(
            "SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path"
            " FROM files f JOIN dirs d ON d.dir_id=f.dir_id ORDER BY path"),
            [{"path": str(kept / name)} for name in ("a.txt", "empty")])
        self.assertEqual(self.rows("SELECT value FROM meta WHERE key='schema_version'"), [{"value": "2"}])
        self.assertEqual(self.rows("PRAGMA integrity_check")[0]["integrity_check"], "ok")
        print("PASS R3-L02 cold rescan, stable IDs, retired entries and path reuse")

    def test_hardlink_owner_transfer(self):
        folders = [self.root / name for name in "abc"]
        for folder in folders:
            folder.mkdir()
        original = folders[0] / "f"
        original.write_bytes(b"a" * 5000)
        for folder in folders[1:]:
            os.link(original, folder / "f")
        self.update()
        ordered = sorted(folders, key=lambda f: self.folder(f)["dir_id"])
        for i, folder in enumerate(ordered):
            refs = self.rows("SELECT dir_id,bytes FROM hardlink_refs ORDER BY dir_id")
            self.assertEqual(len(refs), 3-i)
            self.assertEqual(self.rows("SELECT nlink FROM files WHERE is_owner=1"), [{"nlink": 3-i}])
            self.assertEqual(self.folder(folder)["dir_id"], refs[0]["dir_id"])
            self.assertEqual(self.folder(folder)["self_bytes"], refs[0]["bytes"])
            self.assertEqual(self.folder(self.root)["subtree_files"], 1)
            self.assertEqual(self.folder(self.root)["subtree_bytes"], refs[0]["bytes"])
            # A real unlink of this test's own temporary link, outside the repository.
            (folder / "f").unlink()
            self.update(folder)
        self.assertEqual(self.folder(self.root)["subtree_bytes"], 0)
        self.assertFalse(self.rows("SELECT * FROM hardlink_refs"))
        print("PASS hardlink_refs MIN(dir_id) owner transfer 3 -> 2 -> 1 -> 0")

    def test_other_link_changes_owner_and_new_alias(self):
        a, b = self.root / "a", self.root / "b"
        a.mkdir()
        b.mkdir()
        f = b / "file"
        f.write_bytes(b"x")
        self.update()
        os.link(f, a / "linked")
        self.update(a)
        self.assertEqual(len(self.rows("SELECT * FROM hardlink_refs")), 2)
        self.assertEqual(self.folder(self.root)["subtree_files"], 1)
        alias = next(Path(r["path"]) for r in self.rows(
            "SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path"
            " FROM files f JOIN dirs d ON d.dir_id=f.dir_id WHERE f.is_owner=0"))
        alias.write_bytes(b"x" * 9000)
        self.update(alias.parent)
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 9000)
        self.assertEqual(self.folder(self.root)["subtree_bytes"], alias.stat().st_blocks * 512)
        self.assertEqual(self.rows("SELECT DISTINCT logical_bytes FROM files"), [{"logical_bytes": 9000}])
        print("PASS linked write visible through owner, new alias folded")

    def test_swapped_and_replaced_directories(self):
        source, target = self.root / "a", self.root / "b"
        for d in (source, target):
            (d / "new").mkdir(parents=True)
            (d / "new" / "child").write_bytes(d.name.encode())
        self.update()
        ids = [self.folder(d)["dir_id"] for d in (source, target)]
        tmp = self.base / "swap"
        source.rename(tmp)
        target.rename(source)
        tmp.rename(target)
        (target / "new" / "child").write_bytes(b"longer")
        self.update(self.root, target / "new")
        self.assertEqual([self.folder(d)["dir_id"] for d in (source, target)], ids[::-1])
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 7)
        target.rename(tmp)
        target.mkdir()
        self.update(self.root)
        self.assertNotIn(self.folder(target)["dir_id"], ids)
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 1)
        self.assertFalse(self.rows("SELECT * FROM dirs WHERE path NOT LIKE '/%'"))
        print("PASS swapped directory names and incremental path reuse")

    def test_depth_and_rename(self):
        path = self.root / "目录" / "child" / "deep"
        path.mkdir(parents=True)
        dest = self.root / "other" / "nested"
        dest.mkdir(parents=True)
        old = self.root / "baseline"
        old.write_bytes(b"text")
        os.utime(old, (1600000000, 1600000000))
        self.update()
        new = path / "new"
        new.write_bytes(b"z" * 16000)
        os.utime(new, (1700000000, 1700000000))
        update = self.update(path)
        self.assertEqual(update["scanned_dirs"], 1)
        self.assertEqual(self.folder(dest)["scan_gen"], 1)
        self.assertEqual(self.folder(self.root)["oldest_mtime"], 1600000000)
        self.assertEqual(self.folder(self.root)["newest_mtime"], 1700000000)
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 16004)
        prev_id = self.folder(path)["dir_id"]
        moved = dest / "新 名.app"
        (self.root / "目录").rename(moved)
        report = self.update(self.root, dest)
        self.assertEqual(report["mode"], "incremental")
        self.assertEqual(report["renamed"], 1)
        changed = self.folder(moved / "child/deep")
        self.assertEqual((changed["dir_id"], changed["depth"], changed["is_package"]), (prev_id, 5, 1))
        self.assertEqual(self.rows(
            "SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path"
            " FROM files f JOIN dirs d ON d.dir_id=f.dir_id WHERE f.dir_id=?", prev_id)[0]["path"],
            str(moved / "child/deep/new"))
        self.assertEqual(self.folder(dest)["subtree_logical_bytes"], 16000)
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 16004)
        self.assertEqual(report["scanned_dirs"], 2)
        moved.rename(self.base / "retired")
        self.update(dest)
        self.assertEqual(self.folder(self.root)["subtree_logical_bytes"], 4)
        self.assertEqual(self.folder(self.root)["newest_mtime"], 1600000000)
        print("PASS depth DESC sums/min/max, inode rename, subtree prefix/depth/package and retirement")

    def assert_matches_cold_scan(self, note):
        """Every fact of the updated index, against a full scan that starts from its IDs."""
        copy = self.base / "cold.sqlite"
        for suffix in ("", "-wal", "-shm"):
            Path(str(copy) + suffix).unlink(missing_ok=True)
        with closing(sqlite3.connect(self.db)) as source, closing(sqlite3.connect(copy)) as target:
            source.backup(target)
        subprocess.run([self.exe, "--root", str(self.root), "--db", str(copy)],
                       check=True, capture_output=True, timeout=20)
        views = []
        for path in (self.db, copy):
            with closing(sqlite3.connect(path)) as db:
                columns = [r[1] for r in db.execute("PRAGMA table_info(dirs)") if r[1] != "scan_gen"]
                views.append((db.execute(f"SELECT {','.join(columns)} FROM dirs ORDER BY path").fetchall(),
                              db.execute("SELECT * FROM files ORDER BY dir_id, basename").fetchall(),
                              db.execute("PRAGMA integrity_check").fetchall()))
        for updated, cold in zip(*views):
            self.assertEqual(updated, cold, note)

    def tree(self, *paths):
        for path in paths:
            (self.root / path).mkdir(parents=True, exist_ok=True)
            (self.root / path / "data").write_bytes(b"old")

    def append(self, path, size):
        with (self.root / path / "data").open("ab") as f:
            f.write(b"n" * size)

    def logical(self, path):
        return self.folder(self.root / path)["self_logical_bytes"]

    def test_deep_write_below_a_renamed_directory(self):
        self.tree("B/sub", "B/sub/deep", "B/quiet", "other")
        self.update()
        ids = {name: self.folder(self.root / "B" / name)["dir_id"] for name in ("sub", "sub/deep")}
        # Written under the old name, renamed before anyone looked. The event
        # still says B/sub, which no longer exists.
        self.append("B/sub", 5000)
        (self.root / "B").rename(self.root / "B_renamed")
        report = self.update(self.root / "B/sub", self.root)
        self.assertEqual((report["renamed"], report["scanned_dirs"]), (1, 2))
        self.assertEqual(self.logical("B_renamed/sub"), 5003)
        self.assertEqual(self.folder(self.root / "B_renamed/sub")["dir_id"], ids["sub"])
        self.assert_matches_cold_scan("write, then rename")
        # Written under the new name, which the index has never seen.
        (self.root / "B_renamed").rename(self.root / "B_again")
        self.append("B_again/sub/deep", 700)
        report = self.update(self.root / "B_again/sub/deep", self.root)
        self.assertEqual(report["scanned_dirs"], 2)
        self.assertEqual(self.folder(self.root / "B_again/sub/deep")["dir_id"], ids["sub/deep"])
        self.assertEqual(self.logical("B_again/sub/deep"), 703)
        self.assert_matches_cold_scan("rename, then write")
        print("PASS write below a directory renamed in the same batch, old and new name, scanned_dirs=2")

    def test_name_histories_that_paths_cannot_tell(self):
        root = self.root

        def chained():          # a -> b -> c: "b" is neither in the index nor on disk
            (root / "a").rename(root / "b")
            self.append("b/sub", 10)
            (root / "b").rename(root / "c")
            return root / "b/sub", root

        def exchanged():        # both names exist before and after, for the other directory
            self.append("a/sub", 20)
            (root / "a").rename(root / "tmp")
            (root / "x").rename(root / "a")
            (root / "tmp").rename(root / "x")
            self.append("a/sub", 30)
            return root / "a/sub", root

        def parent_and_child(): # the child moves inside, the parent moves as well
            (root / "a/sub").rename(root / "a/moved")
            self.append("a/moved", 40)
            (root / "a").rename(root / "x/a")
            (root / "x/a/moved").rename(root / "x/a/final")
            return root / "a", root / "a/moved", root / "x/a", root / "x", root

        def promoted():         # an inner directory replaces its own parent
            (root / "a/sub").rename(root / "tmp")
            shutil.rmtree(root / "a")
            (root / "tmp").rename(root / "a")
            self.append("a", 50)
            return root / "a", root / "a/sub", root

        def reused():           # the old name already belongs to a new directory
            self.append("a/sub", 60)
            (root / "a").rename(root / "c")
            self.tree("a/sub")
            return root / "a/sub", root / "a", root

        def swallowed():        # moved into a directory created and renamed meanwhile
            (root / "box").mkdir()
            (root / "a").rename(root / "box/a")
            self.append("box/a/sub", 70)
            (root / "box").rename(root / "crate")
            return root / "box/a/sub", root / "box", root

        for history in (chained, exchanged, parent_and_child, promoted, reused, swallowed):
            for real_events in (False, True):
                with self.subTest(history=history.__name__, events=real_events):
                    for child in root.iterdir():
                        shutil.rmtree(child)
                    self.tree("a", "a/sub", "a/sub/deep", "x", "x/sub")
                    self.update()
                    dirty = history()
                    if real_events:
                        # One more change marks the end: its event cannot be
                        # delivered before those of the renames.
                        (root / "end").mkdir()
                        limit = time.monotonic() + 12
                        while not self.rows("SELECT 1 FROM dirs WHERE path=?", str(root / "end")):
                            self.assertLess(time.monotonic(), limit)
                            time.sleep(.2)
                            report = self.update(incremental=True)
                            self.assertEqual(report["mode"], "incremental", report)
                    else:
                        self.assertEqual(self.update(*dirty)["mode"], "incremental")
                    self.assert_matches_cold_scan(history.__name__)
        print("PASS chained, exchanged, nested, promoted, reused and swallowed renames equal a cold scan")

    def test_exclude_own_wal_and_shm(self):
        lower = self.root / "tree"
        lower.mkdir()
        (lower / "f").write_bytes(b"x")
        upper = self.root / "TREE"
        spelling = upper if upper.is_dir() else lower
        self.command = [self.exe, "--root", str(spelling), "--db", str(spelling / "index.sqlite")]
        for args in ((), (spelling,)):
            report = self.update(*args)
            self.assertEqual(report["file_count"], 1)
            self.assertEqual(report["logical_bytes"], 1)
        print("PASS exclude SQLite DB/WAL/SHM even with alternate root spelling")

    def test_history_and_private_cache(self):
        large = self.root / "large"
        large.mkdir()
        (large / "f").write_bytes(b"z" * (11 << 20))
        (self.root / "tiny").mkdir()
        self.update()
        today = (int(time.time()) + 28800) // 86400
        self.assertEqual(len(self.rows("SELECT * FROM dir_history WHERE day_bucket=?", today)), 2)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("INSERT INTO dir_history VALUES(1,?,1)", (today-15,))
            db.commit()
        self.update(large)
        self.assertEqual(len(self.rows("SELECT * FROM dir_history")), 2)
        subprocess.run(self.command[:3], env={**os.environ, "HOME": str(self.base)}, check=True,
                       capture_output=True, timeout=20)
        db = self.base / ".cache/macpulse/disk_index.sqlite"
        self.assertEqual(db.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(db.stat().st_mode & 0o777, 0o600)
        bad = subprocess.run([*self.command, "--dirty-dirs", str(self.base)], capture_output=True)
        self.assertNotEqual(bad.returncode, 0)
        self.assertEqual(self.folder(self.root)["scan_gen"], 2)
        print("PASS 14-day sparse history, private cache 0700/0600 and out-of-root rollback")

    def test_real_fsevents_and_fallback(self):
        initial = self.update()
        self.assertTrue(initial["fsevents_uuid"] and initial["last_event_id"] > 0)
        (self.root / "event").write_bytes(b"actual event")
        end = time.monotonic() + 12
        while True:
            time.sleep(.35)
            data = self.update(incremental=True)
            self.assertEqual(data["mode"], "incremental", data)
            if data["file_count"] or time.monotonic() > end:
                break
        self.assertEqual(data["file_count"], 1)
        self.assertGreater(data["last_event_id"], initial["last_event_id"])
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("UPDATE meta SET value='mismatched' WHERE key='fsevents_uuid'")
            db.commit()
        self.assertEqual(self.update(incremental=True)["reason"], "root_or_uuid_changed")
        with subprocess.Popen([*self.command, "--watch"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              bufsize=0) as proc:
            try:
                self.assertTrue(select.select([proc.stdout], [], [], 12)[0])
                ready = json.loads(proc.stdout.readline())
                self.assertEqual(ready["mode"], "incremental")
                (self.root / "watched").write_bytes(b"trigger")
                end = time.monotonic()+15
                while time.monotonic() < end and select.select([proc.stdout], [], [], 12)[0]:
                    watched = json.loads(proc.stdout.readline())
                    self.assertEqual(watched["mode"], "incremental")
                    if watched["file_count"] == 2:
                        break
                self.assertEqual(self.folder(self.root)["subtree_files"], 2)
            finally:
                proc.terminate()
                proc.wait(timeout=5)
        print("PASS FSEvents live replay, UUID mismatch -> cold, --watch update")

    def test_cursor_only_acknowledges_replayed_events(self):
        self.update()
        marker = self.root / "seen"
        marker.write_bytes(b"x")
        limit = time.monotonic() + 12
        while (report := self.update(incremental=True))["file_count"] != 1:
            self.assertLess(time.monotonic(), limit)
            time.sleep(.2)
        # Unrelated activity raises the system-wide event ID. Nothing of it was
        # replayed for this root, so the stored cursor must not move.
        for i in range(3):
            settled = self.update(incremental=True)["last_event_id"]
            (self.base / f"elsewhere{i}").mkdir()
            time.sleep(.3)
        self.assertGreaterEqual(settled, report["last_event_id"])
        self.assertEqual(self.update(incremental=True)["last_event_id"], settled)
        print("PASS cursor stays on the last committed event of this root")

    def test_idle_watch_writes_nothing_and_survives_a_busy_database(self):
        # The database lives inside the watched root: committing is itself an
        # event and must not wake the next round.
        self.db = self.root / "index.sqlite"
        self.command = [self.exe, "--root", str(self.root), "--db", str(self.db)]
        self.update()

        def disk():
            files = {}
            for suffix in ("", "-wal"):
                st = os.stat(str(self.db) + suffix)
                files[suffix] = (st.st_ino, st.st_size, st.st_mtime_ns)
            return files

        def line(timeout=20):
            self.assertTrue(select.select([proc.stdout], [], [], timeout)[0], "no report")
            return json.loads(proc.stdout.readline())

        with subprocess.Popen([*self.command, "--watch"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              bufsize=0) as proc, closing(sqlite3.connect(self.db)) as db:
            try:
                report = line()
                self.assertEqual(report["mode"], "incremental")
                while report["reason"] != "idle":
                    report = line()
                version, before = db.execute("PRAGMA data_version").fetchone(), disk()
                for _ in range(2):   # two full rounds of ten seconds
                    idle = line()
                    self.assertEqual((idle["reason"], idle["scan_gen"], idle["last_event_id"]),
                                     ("idle", report["scan_gen"], report["last_event_id"]))
                self.assertEqual(disk(), before)
                self.assertEqual(db.execute("PRAGMA data_version").fetchone(), version)

                db.execute("BEGIN IMMEDIATE")
                (self.root / "while busy").write_bytes(b"trigger")
                self.assertTrue(select.select([proc.stderr], [], [], 20)[0])
                self.assertIn(b"locked", proc.stderr.readline())
                self.assertIn(b"retrying in 1s", proc.stderr.readline())
                db.rollback()
                self.assertIsNone(proc.poll())
                while (report := line())["file_count"] != 1:
                    pass
                self.assertGreater(report["scan_gen"], idle["scan_gen"])
            finally:
                proc.terminate()
                proc.wait(timeout=5)
        # A permanent error still ends the process instead of looping.
        with closing(sqlite3.connect(self.base / "foreign.sqlite")) as other:
            other.execute("CREATE TABLE original(x)")
        for root, db in ((self.root, self.base / "foreign.sqlite"), (self.base / "absent", self.base / "new.sqlite")):
            failed = subprocess.run([self.exe, "--root", str(root), "--db", str(db), "--watch"],
                                    capture_output=True, timeout=10)
            self.assertEqual(failed.returncode, 1)
        print("PASS idle --watch: 2 rounds, no transaction, DB and WAL untouched. SQLITE_BUSY retried")

    def test_legacy_top_files_migration_is_lossless_and_compacts(self):
        """Legacy Scheme A (`top_files`) migrates atomically to Scheme B (`files`) with 0 data loss."""
        sub = self.root / "models" / "manifests"
        sub.mkdir(parents=True)
        tiny = sub / "latest"
        tiny.write_bytes(b'{"v":1}\n')  # 8-byte Ollama-like manifest
        big = self.root / "clip.mov"
        big.write_bytes(b"m" * (2 << 20))
        hl_dir = self.root / "links"
        hl_dir.mkdir()
        hl_a = hl_dir / "a.bin"
        hl_a.write_bytes(b"h" * 8192)
        os.link(hl_a, sub / "b.bin")

        # Build a genuine Scheme B DB first, then convert it back to a realistic legacy Scheme A DB.
        self.update()
        expected_dirs = self.rows("SELECT * FROM dirs ORDER BY dir_id")
        expected_files = self.rows(
            "SELECT f.dir_id, CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path,"
            " f.dev, f.ino, f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner"
            " FROM files f JOIN dirs d ON d.dir_id=f.dir_id ORDER BY path"
        )
        expected_links = self.rows("SELECT * FROM hardlink_refs ORDER BY dev, ino, dir_id")
        recent_bucket = int((time.time() + 28800) // 86400) - 3
        with closing(sqlite3.connect(self.db)) as db:
            db.execute(
                "INSERT OR REPLACE INTO dir_history(dir_id, day_bucket, subtree_bytes)"
                " SELECT dir_id, ?, subtree_bytes FROM dirs WHERE parent_id IS NULL",
                (recent_bucket,),
            )
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE top_files(
                    dev INTEGER NOT NULL, ino INTEGER NOT NULL, dir_id INTEGER NOT NULL,
                    path TEXT NOT NULL UNIQUE, physical_bytes INTEGER NOT NULL,
                    logical_bytes INTEGER NOT NULL, mtime INTEGER NOT NULL, ext TEXT,
                    nlink INTEGER NOT NULL, is_owner INTEGER NOT NULL
                );
                INSERT INTO top_files
                    SELECT f.dev, f.ino, f.dir_id,
                           CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END,
                           f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner
                      FROM files f JOIN dirs d ON d.dir_id=f.dir_id;
                CREATE INDEX idx_files_parent ON top_files(dir_id, physical_bytes DESC);
                CREATE INDEX idx_file_links ON top_files(dev, ino, dir_id);
                CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes, dev, ino);
                DROP TABLE files;
                DELETE FROM meta WHERE key='schema_version';
                COMMIT;
                PRAGMA wal_checkpoint(TRUNCATE);
            """)
            expected_history = db.execute("SELECT * FROM dir_history ORDER BY dir_id, day_bucket").fetchall()
            # Pad legacy DB with freelist pages so post-migration VACUUM measurably compacts it.
            db.executescript("CREATE TABLE _pad(x BLOB); INSERT INTO _pad VALUES(zeroblob(524288)); DROP TABLE _pad;")
        size_before = self.db.stat().st_size

        # 1. Foreign root must NOT migrate or modify the legacy database.
        other_root = self.base / "other_root"
        other_root.mkdir()
        foreign = subprocess.run([self.exe, "--root", str(other_root), "--db", str(self.db), "--incremental"],
                                 capture_output=True, text=True, timeout=20)
        self.assertEqual(foreign.returncode, 1)
        tables_after_foreign = {r["name"] for r in self.rows("SELECT name FROM sqlite_master WHERE type='table'")}
        self.assertIn("top_files", tables_after_foreign)
        self.assertNotIn("files", tables_after_foreign)

        # 2. Matching root migrates incrementally without losing dir_id, dir_history, hardlinks, or tiny manifests.
        report = self.update(self.root)
        self.assertEqual(report["mode"], "incremental")
        tables = {r["name"] for r in self.rows("SELECT name FROM sqlite_master WHERE type='table'")}
        indexes = {r["name"] for r in self.rows("SELECT name FROM sqlite_master WHERE type='index'")}
        self.assertIn("files", tables)
        self.assertNotIn("top_files", tables)
        self.assertTrue({"idx_files_large", "idx_files_hardlinks", "idx_files_parent_big"} <= indexes)
        self.assertEqual(self.rows("SELECT value FROM meta WHERE key='schema_version'"), [{"value": "2"}])
        self.assertEqual(self.rows("SELECT value FROM meta WHERE key='needs_vacuum'"), [])
        self.assertLess(self.db.stat().st_size, size_before)
        self.assertEqual(self.rows("PRAGMA integrity_check")[0]["integrity_check"], "ok")

        migrated_files = self.rows(
            "SELECT f.dir_id, CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path,"
            " f.dev, f.ino, f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner"
            " FROM files f JOIN dirs d ON d.dir_id=f.dir_id ORDER BY path"
        )
        self.assertEqual(migrated_files, expected_files)
        self.assertEqual(self.rows("SELECT * FROM hardlink_refs ORDER BY dev, ino, dir_id"), expected_links)
        self.assertEqual(
            {r["ino"]: r["dir_id"] for r in self.rows("SELECT ino, dir_id FROM dirs")},
            {r["ino"]: r["dir_id"] for r in expected_dirs},
        )
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT * FROM dir_history ORDER BY dir_id, day_bucket").fetchall(),
                             expected_history)
        self.assert_matches_cold_scan("post-migration parity")
        print("PASS Scheme A -> Scheme B lossless migration, history/dir_id preserved, VACUUM compacted")


if __name__ == "__main__":
    unittest.main()
