"""D9 native transfer gates. Only isolated, disposable fixture data."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import tempfile
import unittest

HELPERS = os.environ.get("MP_TEST_HELPERS")


@unittest.skipUnless(HELPERS, "requires built MacPulse helpers")
class TransferNative(unittest.TestCase):
    def setUp(self):
        # The process HOME and all test databases are private to this fixture.
        scratch = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[1] / "build")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.source = self.home / "Documents"
        self.target = self.home / "Archive"
        self.cache = self.home / ".cache/macpulse"
        for folder in (self.source, self.target, self.cache):
            folder.mkdir(mode=0o700, parents=True)
        self.exe = Path(HELPERS).resolve() / "mp_transfer"
        self.env = {**os.environ, "HOME": str(self.home), "PYTHONDONTWRITEBYTECODE": "1"}

    def run_transfer(self, *args, success=True):
        proc = subprocess.run([self.exe, *args], timeout=45, env=self.env, capture_output=True)
        self.assertEqual(proc.returncode, 0 if success else 1,
                         (proc.stdout, proc.stderr, args))
        self.assertFalse(proc.stderr)
        doc = json.loads(proc.stdout)
        self.assertIs(doc["ok"], success)
        return doc

    def denied(self, *args, why):
        doc = self.run_transfer(*args, success=False)
        self.assertEqual(doc["error"], why)

    def test_clonefile_cow_exclusive(self):
        src = self.source / "original"
        dst = self.source / "backup"
        payload = bytes(range(256)) * (4 * 1024)
        with src.open("wb") as stream:
            for _ in range(8):
                stream.write(payload)
        clone = self.run_transfer("clone", src, dst)
        self.assertTrue(clone["clonefile"])
        self.assertNotEqual(src.stat().st_ino, dst.stat().st_ino)
        src.write_bytes(b"updated")
        self.assertEqual(dst.read_bytes(), payload * 8)
        self.denied("clone", src, dst, why="already_exists")
        print("PASS clonefile CoW bytes=%d clone_us=%.3f independent_copy=true" %
              (clone["bytes"], clone["clone_us"]))

    def test_distinct_device_when_available(self):
        with tempfile.TemporaryDirectory() as td:
            destination = Path(td).resolve() / "cross"
            if self.source.stat().st_dev == destination.parent.stat().st_dev:
                # Filesystem policy simulation is exercised separately.
                print("Single mounted test device. Cross-device clone unavailable.")
                return
            src = self.source / "file"
            src.write_bytes(b"cross-device copy")
            self.denied("clone", src, destination, why="cross_volume_clone_unsupported")
            self.assertFalse(destination.exists())
            out = self.run_transfer("copy", self.source, destination)
            self.assertEqual((destination / "file").read_bytes(), src.read_bytes())
            self.assertEqual(self.run_transfer("hash", destination)["manifest_sha256"], out["manifest_sha256"])
            self.assertEqual(self.run_transfer("inspect", destination)["source_identity_sha256"],
                             out["destination_identity_sha256"])
            print("PASS cross-volume clone unsupported and cold-verified directory copy")

    def test_true_copy_and_cold_verification(self):
        work = self.source / "源 目录"
        leaf = work / "最深层" / "file.data"
        leaf.parent.mkdir(parents=True)
        (work / "empty").mkdir()
        (work / "zero").touch()
        (work / "more").write_bytes(b"sample")
        payload = bytes(range(256)) * 9000 + b"tail"
        leaf.write_bytes(payload)
        subprocess.run(["/usr/bin/xattr", "-w", "com.macpulse.fixture", "metadata", leaf], check=True)
        os.chmod(leaf, 0o640)
        os.utime(leaf, ns=(1700000000000111222, 1700000000000111222))
        dst = self.target / "renamed"
        check = self.run_transfer("preflight", work, self.target)
        result = self.run_transfer("copy", work, dst, "--expect-identity", check["source_identity_sha256"])
        self.assertEqual(check["source_identity_sha256"], result["source_identity_sha256"])
        self.assertEqual(result["destination_identity_sha256"],
                         self.run_transfer("inspect", dst)["source_identity_sha256"])
        self.assertEqual(result["file_count"], 3)
        self.assertEqual(result["dir_count"], 3)
        self.assertEqual(result["verified_sha256_count"], 3)
        self.assertTrue(result["read_nocache"] and result["write_nocache"])
        self.assertFalse(result["archive_only"])
        self.assertIn(result["media_sync"], ("full", "degraded"))
        hashed = self.run_transfer("hash", dst)
        self.assertEqual(result["manifest_sha256"], hashed["manifest_sha256"])
        self.assertEqual(result["archive_identity_sha256"], hashed["archive_identity_sha256"])
        self.assertNotEqual(result["archive_identity_sha256"], result["destination_identity_sha256"])
        self.assertEqual(check["archive_identity_sha256"], self.run_transfer("inspect", work)["archive_identity_sha256"])
        hashes = {item["file"]: item["sha256"] for item in result["verified_hashes"]}
        self.assertEqual(hashes["最深层/file.data"], hashlib.sha256(payload).hexdigest())
        self.assertEqual(hashes["zero"], hashlib.sha256(b"").hexdigest())
        restored = dst / leaf.relative_to(work)
        self.assertEqual(restored.read_bytes(), payload)
        self.assertEqual(restored.stat().st_mtime_ns, leaf.stat().st_mtime_ns)
        self.assertEqual(stat.S_IMODE(restored.stat().st_mode), 0o640)
        self.assertEqual(subprocess.check_output(["/usr/bin/xattr", "-p", "com.macpulse.fixture", restored]).strip(), b"metadata")
        self.assertTrue((dst / "empty").is_dir())
        self.denied("copy", work, dst, why="already_exists")
        self.denied("copy", work, work / "sub", why="destination_inside_source")
        print("PASS mp_transfer", json.dumps({key: result[key] for key in (
            "bytes", "verified_sha256_count", "write_nocache", "read_nocache", "media_sync", "manifest_sha256")}))

    def test_expected_identity_sha_and_exclusive_publication(self):
        src = self.source / "data"
        src.write_bytes(b"a" * 4096)
        copy = self.run_transfer("copy", src, self.target / "one")
        src.write_bytes(b"b" * 4096)
        dst = self.target / "two"
        self.denied("copy", src, dst, "--expect-identity", copy["source_identity_sha256"],
                    why="identity_mismatch")
        self.denied("copy", src, dst, "--expect-sha256", copy["manifest_sha256"], why="manifest_mismatch")
        self.assertFalse(dst.exists())
        self.assertEqual(src.read_bytes(), b"b" * 4096)
        restored = self.run_transfer("copy", self.target / "one", dst,
                                     "--expect-sha256", copy["manifest_sha256"])
        self.assertEqual(restored["manifest_sha256"], copy["manifest_sha256"])
        self.assertEqual(dst.read_bytes(), b"a" * 4096)

    def test_portable_name_rules(self):
        for char in ':*?"<>|\\':
            self.denied("check-names", "exfat", f"n{char}m", why="invalid_portable_name")
        for a, b in (("Café", "Cafe\u0301"), ("Project", "pRoJect")):
            self.denied("check-names", "exfat", a, b, why="name_collision")
        folder = self.source / "test"
        folder.mkdir()
        (folder / "why?").touch()
        self.denied("preflight", folder, self.target, "--fs", "exfat", why="invalid_portable_name")
        sidecar = self.source / "._secret"
        sidecar.write_bytes(b"resource")
        self.denied("copy", sidecar, self.target / "other", why="appledouble")
        self.denied("preflight", self.source, self.target, "--fs", "exfat", why="appledouble")
        print("PASS ExFAT names, case folding, Unicode NFC and AppleDouble rejection")

    def test_portable_limits_and_links(self):
        f = self.source / "movie"
        with f.open("wb") as out:
            out.truncate((1 << 32) + 1)
        self.denied("preflight", f, self.target, "--fs", "fat32", why="fat32_file_too_large")
        self.assertTrue(self.run_transfer("preflight", f, self.target, "--fs", "smbfs")["archive_only"])
        with f.open("wb") as out:
            out.truncate((1 << 32)-1)
        self.assertTrue(self.run_transfer("preflight", f, self.target, "--fs", "msdos")["ok"])
        linked = self.source / "contains_link"
        linked.mkdir()
        (linked / "link").symlink_to(f)
        self.denied("preflight", linked, self.target, "--fs", "exfat", why="symlink")
        self.denied("copy", linked, self.target / "linked", why="symlink")
        self.assertFalse((self.target / "linked").exists())
        os.link(f, self.source / "alias")
        self.denied("copy", f, self.target / "hardlink", why="hardlink")
        print("PASS FAT32 maximum=4294967295, symlink/hardlink blocked, SMBFS archive_only=true")

    def test_no_package_mutation(self):
        package = self.source / "Example.ApP"
        package.mkdir()
        file = package / "content"
        file.write_bytes(b"intact")
        for src in (self.source, package, file):
            self.denied("copy", src, self.target / "target", why="package_locked")
        self.denied("vacuum", package / "bad.sqlite", why="package_locked")
        self.assertEqual(file.read_bytes(), b"intact")
        self.assertFalse((self.target / "target").exists())

    def sample(self, journal):
        db = self.cache / "tmp_Bob's_bloat.sqlite"
        with closing(sqlite3.connect(db)) as conn:
            conn.execute("PRAGMA journal_mode="+journal)
            conn.execute("CREATE TABLE payload(id INTEGER PRIMARY KEY, data BLOB)")
            conn.executemany("INSERT INTO payload VALUES(?,zeroblob(4000))", [(i,) for i in range(1536)])
            conn.commit()
            conn.execute("DELETE FROM payload WHERE id%2=0")
            conn.commit()
        return db

    def test_parameterized_vacuum_and_external_pids(self):
        db = self.sample("wal")
        before = db.stat()
        with closing(sqlite3.connect(db)) as other:
            other.execute("SELECT count(*) FROM payload").fetchone()
            held = self.run_transfer("vacuum", db, success=False)
            self.assertEqual(held["error"], "external_pids")
            self.assertGreater(held["external_pids"], 0)
            self.assertEqual(db.stat().st_ino, before.st_ino)
        result = self.run_transfer("vacuum", db)
        self.assertTrue(result["sidecars_clean"] and result["quick_check"] and result["integrity_check"])
        self.assertEqual(result["external_pids"], 0)
        self.assertEqual(result["bytes_before"], before.st_size)
        self.assertEqual(result["bytes_after"], db.stat().st_size)
        self.assertLess(db.stat().st_size, before.st_size)
        self.assertNotEqual(db.stat().st_ino, before.st_ino)
        self.assertEqual(stat.S_IMODE(self.cache.stat().st_mode), 0o700)
        self.assertFalse(any(Path(str(db)+suffix).exists() for suffix in ("-wal", "-shm")))
        with closing(sqlite3.connect(db)) as c:
            self.assertEqual(c.execute("PRAGMA journal_mode").fetchone(), ("wal",))
            self.assertEqual(c.execute("PRAGMA integrity_check").fetchone(), ("ok",))
            self.assertEqual(c.execute("SELECT count(*),min(id),max(id) FROM payload").fetchone(), (768,1,1535))
        print("PASS VACUUM INTO ?1 tmp_Bob's_bloat.sqlite held_pids=%d" % held["external_pids"], json.dumps(result))

    def test_durable_wal_without_open_connection(self):
        db = self.sample("wal")
        # os._exit leaves the committed frame on disk without a close checkpoint.
        code = """import sys
sys.dont_write_bytecode = True
import sqlite3, os
db=sqlite3.connect(sys.argv[1])
db.execute('INSERT INTO payload VALUES (5000,?)', (b'last WAL commit',))
db.commit()
os._exit(0)
"""
        subprocess.run([sys.executable, "-B", "-c", code, db], check=True, env=self.env, timeout=15)
        wal = Path(str(db)+"-wal")
        self.assertGreater(wal.stat().st_size, 0)
        with wal.open("rb"):
            self.denied("vacuum", db, why="external_pids")
        self.assertTrue(self.run_transfer("vacuum", db)["sidecars_clean"])
        self.assertFalse(wal.exists())
        with closing(sqlite3.connect(db)) as c:
            self.assertEqual(c.execute("SELECT data FROM payload WHERE id=5000").fetchone(), (b"last WAL commit",))
        print("PASS WAL-only external holder blocked and committed WAL frame retained")

    def test_unrelated_sidecar_is_not_a_journal(self):
        db = self.sample("wal")
        before = db.stat()
        wal = Path(str(db) + "-wal")
        shm = Path(str(db) + "-shm")
        fake = b"\x37\x7f\x06\x82\x00\x2d\xe2\x18\x00\x00\x10\x00" + bytes(20)
        for data in (b"not a journal", bytes(32), fake, fake+b"fragment"):
            wal.write_bytes(data)
            self.denied("vacuum", db, why="unexpected_sidecar")
            self.assertEqual(wal.read_bytes(), data)
        wal.rename(self.cache / "retained-unrelated-wal")
        for data in (b"only shm", bytes(32768)):
            shm.write_bytes(data)
            self.denied("vacuum", db, why="unexpected_sidecar")
            self.assertEqual(shm.read_bytes(), data)
        wal.touch()
        self.denied("vacuum", db, why="unexpected_sidecar")
        self.assertEqual(shm.read_bytes(), bytes(32768))
        self.assertEqual(db.stat().st_ino, before.st_ino)
        self.assertEqual(db.stat().st_mtime_ns, before.st_mtime_ns)
        print("PASS rejected unrelated/torn WAL, orphan or invalid SHM and retained original files")

    def test_database_guards_and_delete_journal(self):
        db = self.sample("delete")
        symlink = self.cache / "alias.db"
        symlink.symlink_to(db)
        self.denied("vacuum", symlink, why="unsafe_database")
        marker = self.source / "unrelated"
        marker.write_bytes(b"preserved")
        Path(str(db)+"-shm").symlink_to(marker)
        self.denied("vacuum", db, why="unsafe_sidecar")
        self.assertEqual(marker.read_bytes(), b"preserved")
        guarded = self.home / "Library" / "service.sqlite"
        self.denied("vacuum", guarded, why="unreviewed_db")
        self.denied("vacuum", self.cache / "disk_index.sqlite", why="unreviewed_db")
        moved = self.source / "regular.db"
        db.rename(moved)
        self.assertTrue(self.run_transfer("vacuum", moved)["ok"])
        with closing(sqlite3.connect(moved)) as c:
            self.assertEqual(c.execute("PRAGMA journal_mode").fetchone(), ("delete",))
            self.assertEqual(c.execute("SELECT count(*) FROM payload").fetchone(), (768,))

    def test_tmp_alias_immutable_and_portable_tamper(self):
        # /tmp and /TMP alias paths must work through O_NOFOLLOW_ANY & CLONE_NOFOLLOW_ANY.
        td = tempfile.TemporaryDirectory(prefix="mp_xfer_alias.", dir="/tmp")
        self.addCleanup(td.cleanup)
        name = Path(td.name).name
        src_real = Path(td.name) / "src.bin"
        src_real.write_bytes(b"alias-payload")
        res = self.run_transfer("copy", f"/tmp/{name}/src.bin", f"/TMP/{name}/copied.bin")
        self.assertEqual((Path(td.name) / "copied.bin").read_bytes(), b"alias-payload")
        cloned = self.run_transfer("clone", f"/TMP/{name}/src.bin", f"/tmp/{name}/cloned.bin")
        self.assertTrue(cloned["clonefile"])

        # Portable archive_identity_sha256 must still detect chmod & mtime tampering.
        copied = Path(td.name) / "copied.bin"
        before_arch = res["archive_identity_sha256"]
        os.chmod(copied, 0o640)
        self.assertNotEqual(self.run_transfer("inspect", f"/tmp/{name}/copied.bin")["archive_identity_sha256"], before_arch)
        os.chmod(copied, 0o600)
        before_mtime = self.run_transfer("inspect", f"/tmp/{name}/copied.bin")["archive_identity_sha256"]
        st = copied.stat()
        os.utime(copied, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))
        self.assertNotEqual(self.run_transfer("inspect", f"/tmp/{name}/copied.bin")["archive_identity_sha256"], before_mtime)

        # Immutable source file must be rejected upfront with immutable_source.
        imm = self.source / "immutable.bin"
        imm.write_bytes(b"locked")
        os.chflags(imm, stat.UF_IMMUTABLE)
        self.addCleanup(lambda: os.chflags(imm, 0) if imm.exists() else None)
        self.denied("copy", imm, self.target / "immutable_out.bin", why="immutable_source")
        self.assertFalse((self.target / "immutable_out.bin").exists())


if __name__ == "__main__":
    unittest.main()
