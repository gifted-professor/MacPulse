"""M1 read-only index, growth and duplicate regression gates."""
from __future__ import annotations

from contextlib import closing
import fcntl
import hashlib
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
sys.dont_write_bytecode = True
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scanner"))
import index_query
import agent_tools
import smart_disk_scan as scan


class Local(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "卷 ?# 甲"
        self.root.mkdir()
        self.cache = self.base / "cache"
        self.cache.mkdir(mode=0o700)
        self.db = self.cache / "disk_index.sqlite"


class ReadOnly(Local):
    def test_missing_database_is_never_created(self):
        with self.assertRaises(sqlite3.OperationalError):
            index_query.query_tree(self.root, self.db)
        self.assertFalse(self.db.exists())

    def test_growth_diff_new_crossing_ancestor_and_exact_threshold(self):
        mib = 1024 ** 2
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT, parent_id INTEGER);
                CREATE INDEX parent ON dirs(parent_id);
                CREATE TABLE dir_history(dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
                                          PRIMARY KEY(day_bucket, dir_id));
            """)
            # Missing old entries represent both new and previously <10 MiB directories.
            cases = [
                (1, "/a", 0, 30, 130), (2, "/a/new", 1, None, 50),
                (3, "/a/crossing", 1, None, 40), (4, "/threshold", 0, 12, 22),
                (5, "/small", 0, 12, 21), (6, "/independent", 0, 10, 110),
                (7, "/independent/work", 6, None, 89), (8, "/old", 0, 200, 20),
            ]
            for ident, path, pid, old, new in cases:
                db.execute("INSERT INTO dirs VALUES(?,?,?)", (ident, path, pid))
                if old is not None:
                    db.execute("INSERT INTO dir_history VALUES(?,10,?)", (ident, old * mib))
                db.execute("INSERT INTO dir_history VALUES(?,20,?)", (ident, new * mib))
            db.commit()
        result = index_query.inspect_growth_diff(self.db, 10, 20)
        self.assertEqual([(r["path"], r["delta"] // mib) for r in result], [
            ("/independent", 100), ("/independent/work", 89), ("/a/new", 50),
            ("/a/crossing", 40), ("/threshold", 10)])
        self.assertEqual(result, index_query.inspect_growth_diff(self.db))
        print("PASS D10a new=50MiB crossing=40MiB threshold=10MiB ancestor_90pct_excluded=true")
        with index_query.IndexQuery(self.db) as reader:
            self.assertEqual(reader.rows("PRAGMA busy_timeout")[0][0], 3000)
            self.assertFalse(reader.db.in_transaction)
            with self.assertRaises(sqlite3.OperationalError):
                reader.rows("UPDATE dirs SET path='changed'")

    def test_growth_diff_filters_before_limiting(self):
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT, parent_id INTEGER);
                CREATE TABLE dir_history(dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
                                          PRIMARY KEY(day_bucket, dir_id));
            """)
            for i in range(1, 121):
                db.execute("INSERT INTO dirs VALUES(?,?,?)", (i, str(i), i - 1))
                db.execute("INSERT INTO dir_history VALUES(?,20,99999999)", (i,))
            for i in range(121, 146):
                db.execute("INSERT INTO dirs VALUES(?,?,0)", (i, str(i)))
                db.execute("INSERT INTO dir_history VALUES(?,20,?)", (i, 50000000 + i))
            db.commit()
        rows = index_query.inspect_growth_diff(self.db, 10, 20)
        self.assertEqual([r["dir_id"] for r in rows], [120, *range(145, 126, -1)])

    def test_growth_coverage(self):
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES('scan_gen','3');
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT, parent_id INTEGER);
                CREATE INDEX parent ON dirs(parent_id);
                CREATE TABLE dir_history(dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
                                          PRIMARY KEY(day_bucket, dir_id));
            """)
            self.assertEqual(index_query.inspect_growth_diff(self.db).coverage["reason"], "no_history")
            db.executemany("INSERT INTO dirs VALUES(?,?,0)", ((i, f"/d{i}") for i in range(1, 5001)))
            db.executemany("INSERT INTO dir_history VALUES(?,20,?)", ((i, 20_000_000 + i) for i in range(1, 5001)))
            db.commit()
            self.assertEqual(index_query.inspect_growth_diff(self.db).coverage["reason"], "no_history")  # One day only.
            self.assertFalse(agent_tools.tool_inspect_growth_diff(db_path=self.db)["ok"])
            db.execute("INSERT INTO dir_history VALUES(1,10,1)")
            db.commit()
        rows = index_query.inspect_growth_diff(self.db)
        self.assertEqual(rows.coverage, {"complete": True, "reason": "", "examined": 5000, "scan_gen": 3})
        self.assertEqual(agent_tools.tool_inspect_growth_diff(db_path=self.db)["coverage"], rows.coverage)
        # Compared with a day nobody recorded, every folder looks new.
        rows = index_query.inspect_growth_diff(self.db, 9, 20)
        self.assertEqual((len(rows), rows.coverage["reason"]), (20, "no_history"))
        real, calls = index_query.IndexQuery.rows, []

        def rows_once_stopped(reader, sql, params=()):
            if "WITH growth" in sql:
                calls.append(params["low"])
                if len(calls) == 1:
                    raise sqlite3.OperationalError("interrupted")
            return real(reader, sql, params)
        with patch.object(index_query.IndexQuery, "rows", rows_once_stopped):
            result = agent_tools.tool_inspect_growth_diff(db_path=self.db)
            self.assertEqual((result["ok"], result["coverage"]["reason"]), (True, "query_timeout"))
            self.assertEqual(result["growth"][0]["path"], "/d5000")  # Only the slow step is missing.
            calls.clear()
            with self.assertRaises(sqlite3.OperationalError):  # Views that cannot show the reason get the error.
                index_query.inspect_growth_diff(self.db)

    def test_spotlight_supplement_is_optional_and_scoped(self):
        big = self.root / "archive.mov"
        with big.open("wb") as f:
            f.truncate(500_000_001)
        alias = self.root / "alias"
        alias.symlink_to(big)
        candidates = b"\0".join(os.fsencode(p) for p in (self.base / "outside", alias, big)) + b"\0"
        stamp = "2026-12-14 01:02:03 +0000"
        outputs = [subprocess.CompletedProcess([], 0, candidates), subprocess.CompletedProcess([], 0, stamp)]
        with patch.object(subprocess, "run", side_effect=outputs) as run:
            rows = index_query.spotlight_large_files(self.root)
        self.assertEqual([r["path"] for r in rows], [str(big)])
        self.assertEqual(rows[0]["last_used"], stamp)
        self.assertIn("kMDItemFSSize > 500000000", run.call_args_list[0].args[0])
        self.assertIn("kMDItemLastUsedDate", run.call_args_list[1].args[0])
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("mdfind", 1)):
            self.assertEqual(index_query.spotlight_large_files(self.root), [])
            self.assertIsNone(index_query.spotlight_last_used(big))


class PathRange(Local):
    """Prefix queries: half-open byte range over the unique path index."""
    def seed(self, rows):
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE top_files(dev INTEGER,ino INTEGER,dir_id INTEGER,path TEXT NOT NULL UNIQUE,
                    physical_bytes INTEGER,logical_bytes INTEGER,mtime INTEGER,ext TEXT,nlink INTEGER,is_owner INTEGER);
                CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes,dev,ino);
            """)
            db.executemany("INSERT INTO top_files VALUES(1,?,1,?,?,?,1,'bin',1,1)",
                           ((i, path, size, size) for i, (path, size) in enumerate(rows, 1)))
            db.commit()

    def found(self, path, **kw):
        return [r["path"] for r in agent_tools.tool_find_files(path, db_path=self.db, **kw)["files"]]

    @staticmethod
    def stopped(calls, after=0):
        """Every top_files query after the given number runs into the 45 ms limit. Collects the LIMIT of each."""
        real = index_query.IndexQuery.rows

        def rows(reader, sql, params=()):
            if "top_files" in sql:
                calls.append(params[-1] if params else None)
                if len(calls) > after:
                    raise sqlite3.OperationalError("interrupted")
            return real(reader, sql, params)
        return rows

    def test_connection_memory_is_bounded(self):
        self.seed([])
        with index_query.IndexQuery(self.db) as reader:
            self.assertEqual(reader.rows("PRAGMA cache_size")[0][0], -2048)
            self.assertEqual([tuple(r) for r in reader.rows("PRAGMA mmap_size")], [(0,)])
            self.assertEqual(reader.rows("PRAGMA query_only")[0][0], 1)

    def test_range_boundaries_and_wildcards(self):
        self.assertEqual(index_query.path_range("/"), ("/", "0"))
        self.assertEqual(index_query.path_range("/a/b/"), ("/a/b/", "/a/b0"))
        inside = ["/t/a_b/one.bin", "/t/a_b/深 层/%.bin", "/t/a_b/\U0010ffff.bin", "/t/a_b/ .bin"]
        outside = ["/t/a_b", "/t/a_b.bin", "/t/a_b-2/x.bin", "/t/a_b0/x.bin", "/t/aXb/x.bin", "/t/A_B/x.bin", "/z.bin"]
        self.seed([(p, 100 + i) for i, p in enumerate(inside + outside)])
        for root in ("/t/a_b", "/t/a_b/"):
            self.assertEqual(sorted(self.found(root, top_k=8)), sorted(inside))
        self.assertEqual(len(self.found("/", top_k=64)), len(inside + outside))
        self.assertEqual(self.found("/t/a_b", query="ONE"), inside[:1])
        self.assertEqual(self.found("/t/a_b", min_bytes=103), inside[3:])

    def test_prefix_seeks_the_path_index(self):
        self.seed([("/a/%d/f.bin" % i, i) for i in range(50)])
        seen = []
        real = index_query.IndexQuery.rows
        def rows(reader, sql, params=()):
            if "top_files" in sql:
                seen.append((sql, [r["detail"] for r in real(reader, "EXPLAIN QUERY PLAN " + sql, params)]))
            return real(reader, sql, params)
        with patch.object(index_query.IndexQuery, "rows", rows):
            self.assertEqual(self.found("/a/7"), ["/a/7/f.bin"])
            self.assertEqual(self.found("/", top_k=2), ["/a/49/f.bin", "/a/48/f.bin"])
        (_, narrow), (_, count), (_, whole) = seen
        self.assertIn("path>? AND path<?", narrow[0])
        self.assertIn("COVERING INDEX", count[0])  # Counting what was examined reads the path index alone.
        self.assertIn("idx_top_files_logical_size", whole[0])
        for sql, plan in seen:
            self.assertNotIn("substr(", sql)
            self.assertNotIn("LIKE", sql)
            self.assertFalse([step for step in plan if step.startswith("SCAN")], plan)

    def test_wide_range_retries_by_size_within_the_deadline(self):
        self.seed([("/a/f%d.bin" % i, i) for i in range(50)])
        real, calls = index_query.IndexQuery.rows, []
        def rows(reader, sql, params=()):
            if "top_files" in sql:
                calls.append(sql)
                if len(calls) == 1:
                    raise sqlite3.OperationalError("interrupted")
            return real(reader, sql, params)
        with patch.object(index_query.IndexQuery, "rows", rows):
            self.assertEqual(self.found("/a", top_k=2), ["/a/f49.bin", "/a/f48.bin"])
        self.assertEqual(len(calls), 2)
        # A search that never got started is reported as such. It neither fails nor looks like an empty folder.
        calls.clear()
        with patch.object(index_query.IndexQuery, "rows", self.stopped(calls)):
            result = agent_tools.tool_find_files("/a", db_path=self.db)
        self.assertEqual((result["ok"], result["files"]), (False, []))
        self.assertEqual(result["coverage"], {"complete": False, "reason": "query_timeout", "examined": 0, "scan_gen": 0})
        self.assertEqual(calls[:5], [6*4, 512, 256, 128, 64])
        self.assertEqual(len(calls), 1 + index_query.LARGEST_MAX_STALLS)
        with patch.object(index_query.IndexQuery, "rows", self.stopped([])), index_query.IndexQuery(self.db) as reader, \
                self.assertRaisesRegex(sqlite3.OperationalError, "interrupted"):
            reader.largest_files("path", "/a", 0, "1", (), 5)  # The plain list cannot say so, hence it still raises.
        with patch.object(index_query.IndexQuery, "rows", side_effect=sqlite3.OperationalError("no such table")) as once, \
                self.assertRaises(sqlite3.OperationalError):
            self.found("/a")
        self.assertEqual(once.call_count, 1)

    def test_keyset_largest_files_ext_pushdown_and_circuit_breaker(self):
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE top_files(dev INTEGER,ino INTEGER,dir_id INTEGER,path TEXT NOT NULL UNIQUE,
                    physical_bytes INTEGER,logical_bytes INTEGER,mtime INTEGER,ext TEXT,nlink INTEGER,is_owner INTEGER);
                CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes,dev,ino);
            """)
            rows = []
            # 1200 non-.mov large files + 3 smaller .mov files to force multi-batch keyset walk
            for i in range(1200):
                rows.append((1, i + 1, 1, f"/u/bulk/f_{i:04d}.bin", 10_000 + i, 10_000 + i, 1, ".bin", 1, 1))
            for j, sz in enumerate((5000, 3000, 1000), 1):
                rows.append((1, 2000 + j, 1, f"/u/clips/v_{j}.mov", sz, sz, 1, ".mov", 1, 1))
            db.executemany("INSERT INTO top_files VALUES(?,?,?,?,?,?,?,?,?,?)", rows)
            db.commit()

        seen_sql = []
        real = index_query.IndexQuery.rows

        def spy(reader, sql, params=()):
            if "top_files" in sql:
                seen_sql.append((sql, params))
            return real(reader, sql, params)

        # Wide root "/" forces keyset scan; an explicit *.mov glob is pushed down across batches
        glob = "(?='*' OR path GLOB ?)"
        movies = ["/u/clips/v_1.mov", "/u/clips/v_2.mov", "/u/clips/v_3.mov"]
        with patch.object(index_query.IndexQuery, "rows", spy), index_query.IndexQuery(self.db) as reader:
            res = reader.largest_files("path,logical_bytes", "/", 0, glob, ("*.mov", "*.mov"), 5)
        self.assertEqual([r["path"] for r in res], movies)
        self.assertEqual(len(seen_sql), 3)  # 1203 rows / 512 batch = 3 batches
        self.assertTrue(all("substr(lower(path),-?)=?" in sql and ".mov" in params for sql, params in seen_sql))

        # The substring query finds them as well, without a suffix filter
        seen_sql.clear()
        with patch.object(index_query.IndexQuery, "rows", spy):
            self.assertEqual(self.found("/", query=".mov", top_k=5), movies)
        self.assertEqual(len(seen_sql), 3)
        self.assertFalse([sql for sql, _ in seen_sql if "substr(" in sql])

        # Circuit breaker stops scanning cleanly at max_scan_rows without raising interrupted
        with index_query.IndexQuery(self.db) as reader:
            limited = reader.largest_files(
                "path,logical_bytes", "/", 0, "(?='*' OR path GLOB ?)", ("*.mov", "*.mov"), 5,
                max_scan_rows=512,
            )
        self.assertEqual(limited, [])

    def test_substring_query_is_never_narrowed_to_a_suffix(self):
        inside = ["/Applications/Foo.app/Contents/big.bin", "/Applications/Foo.APP/x"]
        self.seed([(p, 100 - i) for i, p in enumerate([*inside, "/Applications/bar.app", "/Applications/apple.bin"])])
        for root in ("/", "/Applications"):
            self.assertEqual(self.found(root, query=".app", top_k=8), [*inside, "/Applications/bar.app"])
        extract = index_query._extract_ext_filter
        self.assertIsNone(extract("instr(lower(path),lower(?))>0", (".app",)))
        glob = "(?='*' OR path GLOB ?)"
        self.assertEqual(extract(glob, ("*.MOV", "*.MOV")), ".mov")
        for pattern in ("*", "*.m?v", "a*.mov", "*.tar.gz", "*.[mM]ov", ".mov"):
            self.assertIsNone(extract(glob, (pattern, pattern)), pattern)

    def test_seek_and_size_fallback_return_the_same_dicts(self):
        """The fallback after the 45 ms limit must be invisible to the caller, row type and order included."""
        # Ties on size, in an insertion order that differs from the path order.
        self.seed([(f"/a/{n}.{e}", size) for n, e, size in (
            ("z", "mov", 7), ("m", "bin", 7), ("b", "mov", 7), ("k", "mov", 9), ("c", "mov", 3))] + [("/b/out.mov", 99)])
        real = index_query.IndexQuery.rows

        def interrupted(reader, sql, params=()):
            if "FROM top_files" in sql and "_hit" not in sql:
                raise sqlite3.OperationalError("interrupted")
            return real(reader, sql, params)

        glob = "(?='*' OR path GLOB ?)"
        queries = [("instr(lower(path),lower(?))>0", ("",)), ("instr(lower(path),lower(?))>0", (".mov",)),
                   (glob, ("*", "*")), (glob, ("*.mov", "*.mov")), ("ext IN (?,?)", ("bin", "x")),
                   # Without its own brackets this OR would escape the path range.
                   ("ext='none' OR logical_bytes>0", ())]
        with index_query.IndexQuery(self.db) as reader:
            for where, params in queries:
                for limit in (2, 10):
                    args = ("path,logical_bytes,physical_bytes", "/a", 4, where, params, limit)
                    seek = reader.largest_files(*args)
                    with patch.object(index_query.IndexQuery, "rows", interrupted):
                        fallback = reader.largest_files(*args)
                    self.assertEqual(seek, fallback, (where, params, limit))
                    self.assertEqual({type(r) for r in seek + fallback}, {dict} if seek else set())
                    self.assertFalse([r for r in seek if not r["path"].startswith("/a/")])
            self.assertEqual([r["path"] for r in reader.largest_files(
                "path", "/a", 4, glob, ("*.mov", "*.mov"), 10)], ["/a/k.mov", "/a/b.mov", "/a/z.mov"])

    def test_children_path_asc_tiebreaker_and_canonical_path(self):
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT UNIQUE, parent_id INTEGER,
                    dev INTEGER, ino INTEGER, is_package INTEGER, subtree_bytes INTEGER);
                CREATE TABLE top_files(dev INTEGER, ino INTEGER, dir_id INTEGER, path TEXT UNIQUE,
                    physical_bytes INTEGER, logical_bytes INTEGER, mtime INTEGER, ext TEXT, nlink INTEGER, is_owner INTEGER);
            """)
            db.execute("INSERT INTO dirs VALUES(1, '/d', NULL, 1, 1, 0, 12000)")
            for i, name in enumerate(("c.bin", "a.bin", "b.bin"), 1):
                db.execute("INSERT INTO top_files VALUES(1,?,1,?,4000,4000,1,'.bin',1,1)", (i, f"/d/{name}"))
            db.commit()
        with index_query.IndexQuery(self.db) as reader:
            _, files = reader.children(1, 10)
        self.assertEqual([f["path"] for f in files], ["/d/a.bin", "/d/b.bin", "/d/c.bin"])
        # canonical_path resolves symlinks and on-disk casing
        cased = self.root / "CaseDir"
        cased.mkdir()
        alt = self.root / "casedir"
        if alt.exists():
            self.assertEqual(index_query.canonical_path(alt), str(cased))
        self.assertEqual(index_query.canonical_path("/tmp"), "/private/tmp")

    def test_duplicate_finder_skips_sf_dataless_and_zero_blocks(self):
        f1 = self.root / "cloud1.mov"
        f2 = self.root / "cloud2.mov"
        payload = b"d" * (1 << 20)
        f1.write_bytes(payload)
        f2.write_bytes(payload)
        st1, st2 = f1.stat(), f2.stat()
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE top_files(dev INTEGER,ino INTEGER,dir_id INTEGER,path TEXT NOT NULL UNIQUE,
                    physical_bytes INTEGER,logical_bytes INTEGER,mtime INTEGER,ext TEXT,nlink INTEGER,is_owner INTEGER);
                CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes,dev,ino);
            """)
            for p, st, phys in ((f1, st1, st1.st_blocks * 512), (f2, st2, st2.st_blocks * 512)):
                db.execute("INSERT INTO top_files VALUES(?,?,1,?,?,?,?,'.mov',1,1)",
                           (st.st_dev, st.st_ino, str(p), phys, st.st_size, int(st.st_mtime)))
            # Zero physical_bytes rows must be filtered out at SQL level before hashing
            db.execute("INSERT INTO top_files VALUES(9,1,1,'/z/a',0,2097152,1,'.mov',1,1)")
            db.execute("INSERT INTO top_files VALUES(9,2,1,'/z/b',0,2097152,1,'.mov',1,1)")
            db.commit()

        real_lstat = os.lstat

        class FakeStat:
            def __init__(self, inner, flags):
                self._inner = inner
                self.st_flags = flags

            def __getattr__(self, name):
                return getattr(self._inner, name)

        def dataless_lstat(p):
            st = real_lstat(p)
            return FakeStat(st, index_query.SF_DATALESS) if str(p) == str(f1) else st

        # When f1 has SF_DATALESS, _hash_file must reject it BEFORE open()
        with patch.object(index_query.os, "lstat", side_effect=dataless_lstat), \
             patch("builtins.open", side_effect=AssertionError("SF_DATALESS file must not be opened")) as opener:
            item = {"path": str(f1), "dev": st1.st_dev, "ino": st1.st_ino,
                    "logical_bytes": st1.st_size, "mtime": int(st1.st_mtime)}
            self.assertIsNone(index_query._hash_file(item, True))
            opener.assert_not_called()

        with patch.object(index_query.os, "lstat", side_effect=dataless_lstat):
            self.assertEqual(index_query.find_duplicate_files(self.db), [])

        # Truncation via max_groups=1 exposes last_truncated cleanly
        f3 = self.root / "real1.mov"
        f4 = self.root / "real2.mov"
        f3.write_bytes(b"e" * ((1 << 20) + 4096))
        f4.write_bytes(b"e" * ((1 << 20) + 4096))
        with closing(sqlite3.connect(self.db)) as db:
            for p in (f3, f4):
                st = p.stat()
                db.execute("INSERT INTO top_files VALUES(?,?,1,?,?,?,?,'.mov',1,1)",
                           (st.st_dev, st.st_ino, str(p), st.st_blocks * 512, st.st_size, int(st.st_mtime)))
            db.commit()
        groups = index_query.find_duplicate_files(self.db, max_groups=1)
        self.assertEqual(len(groups), 1)
        self.assertTrue(index_query.find_duplicate_files.last_truncated)

    def twins(self, pairs, size=1 << 20):
        """pairs of identical files, each pair one block bigger than the one before."""
        rows = []
        for i in range(pairs):
            for side in "ab":
                path = self.root / f"p{i}{side}.bin"
                path.write_bytes(bytes([i + 1]) * (size + 4096 * i))
                rows.append(path)
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE top_files(dev INTEGER,ino INTEGER,dir_id INTEGER,path TEXT NOT NULL UNIQUE,
                    physical_bytes INTEGER,logical_bytes INTEGER,mtime INTEGER,ext TEXT,nlink INTEGER,is_owner INTEGER);
                CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes,dev,ino);
            """)
            for path in rows:
                st = path.stat()
                db.execute("INSERT INTO top_files VALUES(?,?,1,?,?,?,?,'.bin',1,1)",
                           (st.st_dev, st.st_ino, str(path), st.st_blocks * 512, st.st_size, int(st.st_mtime)))
            db.commit()

    def test_duplicate_search_keeps_the_page_cache_clean(self):
        self.twins(1)
        asked = []
        real = fcntl.fcntl

        def spy(fd, cmd, arg=0):
            asked.append((cmd, arg))
            return real(fd, cmd, arg)
        with patch.object(index_query.fcntl, "fcntl", side_effect=spy):
            self.assertEqual(len(index_query.find_duplicate_files(self.db)), 1)
        self.assertEqual(asked, [(48, 1)] * 4)  # F_NOCACHE for the sample and the full read of both files.
        with patch.object(index_query.fcntl, "fcntl", side_effect=OSError("unsupported")):
            self.assertEqual(len(index_query.find_duplicate_files(self.db)), 1)

    def test_duplicate_search_survives_a_slow_or_changing_index(self):
        self.twins(3)
        groups = index_query.find_duplicate_files(self.db)
        self.assertEqual((len(groups), groups.coverage), (3, {"complete": True, "reason": "", "examined": 6, "scan_gen": 0}))
        self.assertIs(index_query.find_duplicate_files.last_truncated, False)
        real = index_query.IndexQuery.rows

        def failing(word, times=1):
            left = [times]

            def rows(reader, sql, params=()):
                if word in sql and left[0]:
                    left[0] -= 1
                    raise sqlite3.OperationalError("interrupted")
                return real(reader, sql, params)
            return rows
        for word, found in (("MIN(path)", 2), ("HAVING", 0), ("OFFSET 2047", 0)):
            with self.subTest(word), patch.object(index_query.IndexQuery, "rows", failing(word)):
                groups = index_query.find_duplicate_files(self.db)
                self.assertEqual((len(groups), groups.coverage["complete"], groups.coverage["reason"]),
                                 (found, False, "query_timeout"))
                self.assertIs(index_query.find_duplicate_files.last_truncated, True)
        with patch.object(index_query.IndexQuery, "rows", side_effect=sqlite3.OperationalError("no such table")), \
                self.assertRaises(sqlite3.OperationalError):
            index_query.find_duplicate_files(self.db)

        def updated(reader, sql, params=()):
            if "HAVING" in sql:
                with closing(sqlite3.connect(self.db)) as db, db:
                    db.execute("UPDATE top_files SET nlink=nlink+1")
            return real(reader, sql, params)
        with patch.object(index_query.IndexQuery, "rows", updated):
            groups = index_query.find_duplicate_files(self.db)
        self.assertEqual((len(groups), groups.coverage["reason"]), (3, "index_changed"))  # Each is proven by its hash.
        for limit, reason in ((dict(max_groups=2), "group_limit"), (dict(max_hash_bytes=100), "hash_limit"),
                              (dict(max_seconds=0), "time_limit"), (dict(max_groups=3), "")):
            groups = index_query.find_duplicate_files(self.db, **limit)
            self.assertEqual(groups.coverage["reason"], reason)

    def test_parallel_duplicate_searches_keep_their_own_coverage(self):
        self.twins(2)
        first_done, second_done, seen = threading.Event(), threading.Event(), {}

        def short():
            seen["short"] = index_query.find_duplicate_files(self.db, max_groups=1)
            first_done.set()
            second_done.wait(10)
            seen["short coverage"] = seen["short"].coverage

        def full():
            first_done.wait(10)
            seen["full"] = index_query.find_duplicate_files(self.db)
            second_done.set()
        workers = [threading.Thread(target=f) for f in (short, full)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join(20)
        self.assertEqual((len(seen["short"]), seen["short coverage"]["reason"]), (1, "group_limit"))
        self.assertEqual((len(seen["full"]), seen["full"].coverage["complete"]), (2, True))

    def test_indexed_inventory_tolerates_leaf_file_drift_and_marks_item_partial(self):
        f_keep = self.root / "stable.bin"
        f_drift = self.root / "growing.log"
        f_keep.write_bytes(b"a" * 8192)
        f_drift.write_bytes(b"b" * 8192)
        rst, sk, sd = self.root.stat(), f_keep.stat(), f_drift.stat()
        now = int(__import__("time").time())
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT UNIQUE, dev INTEGER, ino INTEGER,
                    parent_id INTEGER, depth INTEGER, is_package INTEGER, scan_gen INTEGER,
                    self_bytes INTEGER, self_files INTEGER, self_dirs INTEGER, self_logical_bytes INTEGER,
                    self_newest INTEGER, self_oldest INTEGER, self_errors INTEGER, self_skipped INTEGER,
                    subtree_bytes INTEGER, subtree_files INTEGER, subtree_dirs INTEGER, subtree_logical_bytes INTEGER,
                    newest_mtime INTEGER, oldest_mtime INTEGER, errors INTEGER, skipped_mounts INTEGER);
                CREATE TABLE top_files(dev INTEGER, ino INTEGER, dir_id INTEGER, path TEXT UNIQUE,
                    physical_bytes INTEGER, logical_bytes INTEGER, mtime INTEGER, ext TEXT, nlink INTEGER, is_owner INTEGER);
            """)
            db.executemany("INSERT INTO meta VALUES(?,?)",
                           [("root_path", str(self.root)), ("scan_gen", "1"), ("updated_at", str(now))])
            total = (sk.st_blocks + sd.st_blocks) * 512
            db.execute("INSERT INTO dirs VALUES(1,?,?,?,NULL,0,0,1,?,2,0,?,?,?,0,0,?,2,0,?,?,?,0,0)",
                       (str(self.root), rst.st_dev, rst.st_ino, total, 16384, now, now, total, 16384, now, now))
            for p, st, ext in ((f_keep, sk, ".bin"), (f_drift, sd, ".log")):
                db.execute("INSERT INTO top_files VALUES(?,?,1,?,?,?,?,?,?,1)",
                           (st.st_dev, st.st_ino, str(p), st.st_blocks * 512, st.st_size, int(st.st_mtime), ext, st.st_nlink))
            db.commit()
        # Mutate the background leaf file after indexing: inventory must NOT abort!
        f_drift.write_bytes(b"b" * 32768)
        selected, coverage, _ = index_query.indexed_inventory(self.db, str(self.root), str(self.root), 10, 0)
        by_name = {r["name"]: r for r in selected}
        self.assertEqual(coverage["source"], "disk_index")
        self.assertFalse(by_name["stable.bin"].get("partial", False))
        self.assertTrue(by_name["growing.log"].get("partial", False))
        self.assertEqual(by_name["growing.log"]["physical_bytes"], f_drift.stat().st_blocks * 512)

    def test_coverage_tells_an_exact_answer_from_a_truncated_one(self):
        self.seed([("/a/f%05d.bin" % i, 10 + i) for i in range(index_query.LARGEST_MAX_SCAN_ROWS + 5)])
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES('scan_gen','7');")
        with index_query.IndexQuery(self.db) as reader:
            found = reader.largest_files_meta("path,logical_bytes", "/", 0, "1", (), 3)
            self.assertEqual(set(found), {"items", "complete", "reason", "examined", "scan_gen"})
            # A full page is the exact answer to "the three largest".
            self.assertEqual((len(found["items"]), found["complete"], found["reason"], found["scan_gen"]), (3, True, "", 7))
            # f00000 is the smallest of 50005 files. Giving up on row 50000 must not read as "there is none".
            missed = reader.largest_files_meta("path", "/", 0, "path GLOB ?", ("*/f00000.bin",), 3)
            self.assertEqual(missed, {"items": [], "complete": False, "reason": "row_scan_limit",
                                      "examined": index_query.LARGEST_MAX_SCAN_ROWS, "scan_gen": 7})
            old = reader.largest_files("path", "/", 0, "path GLOB ?", ("*/f00000.bin",), 3)
            self.assertEqual((old, old.coverage["reason"]), ([], "row_scan_limit"))
            # Exactly as many rows as allowed is not a truncation.
            few = reader.largest_files_meta("path", "/", 50_010, "1", (), 99, max_scan_rows=5)
            self.assertEqual((len(few["items"]), few["examined"]), (5, 5))
            few = reader.largest_files_meta("path", "/", 50_011, "1", (), 99, max_scan_rows=5)
            self.assertEqual((len(few["items"]), few["examined"], few["complete"]), (4, 4, True))
        result = agent_tools.tool_find_files("/", query="f00000", db_path=self.db)
        self.assertEqual((result["ok"], result["files"], result["coverage"]["reason"]), (False, [], "row_scan_limit"))

    def test_coverage_of_timeouts_missing_folders_and_updates(self):
        self.seed([("/a/f%04d.bin" % i, 10 + i) for i in range(1500)])
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT); INSERT INTO dirs VALUES(1,'/empty');")
        with index_query.IndexQuery(self.db) as reader:
            # Two batches of 512 succeed, then the index goes cold for good.
            with patch.object(index_query.IndexQuery, "rows", self.stopped([], after=2)):
                found = reader.largest_files_meta("path", "/", 0, "path GLOB ?", ("*9.bin",), 999)
            self.assertEqual((found["complete"], found["reason"], found["examined"]), (False, "query_timeout", 1024))
            self.assertEqual(found["items"][0]["path"], "/a/f1499.bin")
            # A cold start recovers, as each attempt leaves more pages cached.
            calls, real = [], index_query.IndexQuery.rows

            def warming(query, sql, params=()):
                if "top_files" in sql:
                    calls.append(params[-1])
                    if len(calls) < 7:
                        raise sqlite3.OperationalError("interrupted")
                return real(query, sql, params)
            with patch.object(index_query.IndexQuery, "rows", warming):
                found = reader.largest_files_meta("path", "/", 0, "1", (), 2)
            self.assertEqual((found["complete"], len(found["items"])), (True, 2))
            for root, reason in (("/empty", ""), ("/nowhere", "not_indexed")):
                found = reader.largest_files_meta("path", root, 0, "1", (), 2)
                self.assertEqual((found["items"], found["reason"], found["complete"]), ([], reason, not reason))

            def updated(query, sql, params=()):
                if "FROM top_files" in sql:
                    with closing(sqlite3.connect(self.db)) as db, db:
                        db.execute("UPDATE top_files SET mtime=mtime+1 WHERE rowid=1")
                return real(query, sql, params)
            with patch.object(index_query.IndexQuery, "rows", updated):
                found = reader.largest_files_meta("path", "/a", 0, "1", (), 2)
            self.assertEqual((len(found["items"]), found["complete"], found["reason"]), (2, False, "index_changed"))
        self.assertFalse(agent_tools.tool_find_files("/nowhere", db_path=self.db)["ok"])
        self.assertEqual(agent_tools.tool_find_files("/empty", db_path=self.db),
                         {"ok": True, "files": [], "coverage": {"complete": True, "reason": "", "examined": 0, "scan_gen": 0}})

    def test_hidden_files_that_fill_the_page_are_reported(self):
        self.seed([("/Users/x/.ssh/id_%02d" % i, 1000 - i) for i in range(30)] + [("/Users/x/Movies/a.mov", 5)])
        result = agent_tools.tool_find_files("/Users", top_k=2, db_path=self.db)
        self.assertEqual((result["ok"], result["files"], result["coverage"]["reason"]), (False, [], "result_limit"))
        result = agent_tools.tool_find_files("/Users", top_k=8, db_path=self.db)
        self.assertEqual(([r["path"] for r in result["files"]], result["coverage"]["complete"]), (["/Users/x/Movies/a.mov"], True))

    def test_tree_coverage(self):
        snap = dict(path="/t", _children=[], _hits=3, errors=0, truncated=False, skipped_mounts=0)
        for change, reason in (({}, ""), ({"errors": 2}, "unreadable"), ({"truncated": True}, "time_limit"),
                               ({"skipped_mounts": 1}, "other_volumes"), ({"partial": True}, "index_changed")):
            result = agent_tools.subtree_result({**snap, **change, "scan_gen": 4}, 2)
            self.assertEqual(result["coverage"], {"complete": not reason, "reason": reason, "examined": 3, "scan_gen": 4})
            self.assertIs(result["partial"], bool(reason))
        result = agent_tools.tool_query_tree(str(self.root / "gone"), db_path=self.db)
        self.assertEqual((result["ok"], result["coverage"]["reason"]), (False, "unavailable"))
        (self.root / "sub").mkdir()
        result = agent_tools.tool_query_tree(str(self.root), db_path=self.db)  # No index, hence measured live.
        self.assertEqual((result["ok"], result["coverage"]["complete"], result["coverage"]["scan_gen"]), (True, True, 0))

    def test_volume_index_lookup(self):
        self.assertEqual((index_query.volume_root("/Users/x"), index_query.volume_root("/Volumes")), ("/", "/"))
        self.assertEqual(index_query.volume_index_path("/", self.cache), self.cache / "disk_index.sqlite")
        with patch.object(index_query, "VOLUMES", self.base), \
                patch.object(index_query.os.path, "ismount", side_effect=lambda p: p == str(self.root)):
            self.assertEqual(index_query.volume_root(self.root / "a/b"), str(self.root))
            self.assertEqual(index_query.volume_root(self.root), str(self.root))
            with self.assertRaises(index_query.StaleIndex):
                index_query.volume_root(self.base / "unplugged/a")
        name = hashlib.sha256(os.fsencode(str(self.root))).hexdigest()[:16]
        self.assertEqual(index_query.volume_index_path(str(self.root), self.cache).name, f"disk_index_{name}.sqlite")

    def test_no_path_prefix_like_in_sources(self):
        sources = [*Path(index_query.__file__).parent.glob("*.py"),
                   *Path(index_query.__file__).resolve().parents[1].glob("v2/**/*.[cm]")]
        for source in sources:
            text = source.read_text(encoding="utf-8")
            self.assertNotRegex(text, r"(?i)path\s+LIKE\s+(\?|'[^%'])", source.name)
            self.assertNotIn("substr(path,1,length(?))=", text.replace(" ", ""), source.name)


@unittest.skipUnless(os.environ.get("MP_TEST_HELPERS"), "native mp_indexer unavailable")
class Native(Local):
    def setUp(self):
        super().setUp()
        self.indexer = str(Path(os.environ["MP_TEST_HELPERS"]) / "mp_indexer")

    def build(self):
        subprocess.run([self.indexer, "--root", str(self.root), "--db", str(self.db)],
                       check=True, capture_output=True, timeout=30)

    def test_arbitrary_depth_package_and_pagination(self):
        parent = self.root.joinpath(*(f"level_{n}" for n in range(13)))
        package = parent / "作品.photoslibrary"
        originals = package / "originals"
        originals.mkdir(parents=True)
        for i in range(15):
            (originals / f"video_{i}.mov").write_bytes(b"x" * (4096 * (i + 1)))
        self.build()
        row = index_query.query_tree(parent, self.db)
        self.assertEqual(row["children"][0]["path"], str(package))
        self.assertTrue(row["children"][0]["is_package"])
        row = index_query.query_tree(originals, self.db, limit=10)
        self.assertTrue(row["is_package"])
        files = row["top_files"] + index_query.query_tree(originals, self.db, limit=10, offset=10)["top_files"]
        self.assertEqual(len({r["path"] for r in files}), 15)
        self.assertTrue(all(r["is_package"] for r in files))
        with patch.object(agent_tools, "DEFAULT_DB", self.db), \
             patch.object(agent_tools, "measure", side_effect=AssertionError("unexpected traversal")):
            probe = agent_tools.tool_inspect_subtree(str(originals), top_k=4, min_mb=0)
        self.assertEqual((probe["source"], probe["total_children_found"]), ("disk_index", 15))
        self.assertEqual(len(probe["children"]), 4)
        print("PASS D2 depth=15 package=true files_across_pages=%d" % len(files))

    def test_hardlinks_samples_and_exactly_one_duplicate_pair(self):
        only_links = self.root / "one"
        only_links.write_bytes(b"o" * (2 << 20))
        for i in range(10):
            os.link(only_links, self.root / f"hardlink-{i}")
        pair = b"a" * (1 << 20)
        for name in ("a", "b"):
            (self.root / name).write_bytes(pair)
        # Same size, distinct tail; same sample, different middle.
        (self.root / "tail").write_bytes(pair[:-1] + b"t")
        (self.root / "middle").write_bytes(pair[:500000] + b"m" + pair[500001:])
        self.build()
        with patch.object(index_query, "_hash_file", wraps=index_query._hash_file) as hashed:
            groups = index_query.find_duplicate_files(self.db)
        self.assertEqual(len(groups), 1)
        self.assertEqual(groups[0]["sha256"], hashlib.sha256(pair).hexdigest())
        self.assertEqual({Path(f["path"]).name for f in groups[0]["files"]}, {"a", "b"})
        self.assertIn("APFS Clone", groups[0]["clone_warning"])
        self.assertEqual(sorted(Path(c.args[0]["path"]).name for c in hashed.call_args_list if not c.args[1]),
                         ["a", "b", "middle"])
        self.assertFalse(any(c.args[0]["ino"] == only_links.stat().st_ino for c in hashed.call_args_list))
        print("PASS D10b hardlinks=10 false_positives=0 true_pairs=%d full_hashes=3" % len(groups))
        os.link(self.root / "a", self.root / "a2")
        self.build()
        self.assertEqual(len(index_query.find_duplicate_files(self.db)[0]["files"]), 2)
        (self.root / "b").write_bytes(b"changed")
        self.assertFalse(index_query.find_duplicate_files(self.db))

    def test_preferred_index_refresh_and_fallback(self):
        file = self.root / "folder" / "file.bin"
        file.parent.mkdir()
        file.write_bytes(b"x" * 4096)
        self.build()
        # Exercise the production reader without using any real cache or volume.
        with patch.object(scan, "CACHE_DIR", self.cache):
            def inventory():
                return scan._read_inventory(str(self.root), None, 28, 0, lambda *_: None, False)

            with patch.object(scan, "helper_path", return_value=None), \
                 patch.object(scan, "inventory", side_effect=AssertionError("unexpected fallback")):
                selected, coverage, _ = inventory()
            self.assertEqual(coverage["source"], "disk_index")
            self.assertEqual(selected[0]["physical_bytes"], file.stat().st_blocks * 512)
            with closing(sqlite3.connect(self.db)) as db:
                db.execute("UPDATE meta SET value='0' WHERE key='updated_at'")
                db.commit()
            with patch.object(scan, "helper_path", return_value=None):
                self.assertEqual(inventory()[1]["source"], "python")
            with patch.object(scan, "helper_path", return_value=self.indexer):
                self.assertEqual(inventory()[1]["source"], "disk_index")


class SchemeBQueries(unittest.TestCase):
    """Verify Scheme B (`files(dir_id, basename)` WITHOUT ROWID) query parity, indexes, and edge cases."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.db = self.base / "scheme_b.sqlite"
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                INSERT INTO meta VALUES('schema_version', '2'), ('scan_gen', '11');
                CREATE TABLE dirs(
                    dir_id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, dev INTEGER NOT NULL, ino INTEGER NOT NULL,
                    parent_id INTEGER, depth INTEGER NOT NULL, is_package INTEGER NOT NULL, scan_gen INTEGER NOT NULL,
                    self_bytes INTEGER DEFAULT 0, self_files INTEGER DEFAULT 0, self_dirs INTEGER DEFAULT 0,
                    self_logical_bytes INTEGER DEFAULT 0, self_newest INTEGER DEFAULT 0, self_oldest INTEGER DEFAULT 0,
                    self_errors INTEGER DEFAULT 0, self_skipped INTEGER DEFAULT 0,
                    subtree_bytes INTEGER DEFAULT 0, subtree_files INTEGER DEFAULT 0, subtree_dirs INTEGER DEFAULT 0,
                    subtree_logical_bytes INTEGER DEFAULT 0, newest_mtime INTEGER DEFAULT 0, oldest_mtime INTEGER DEFAULT 0,
                    errors INTEGER DEFAULT 0, skipped_mounts INTEGER DEFAULT 0, UNIQUE(dev, ino)
                );
                CREATE INDEX idx_children ON dirs(parent_id, subtree_bytes DESC);
                CREATE TABLE files(
                    dir_id INTEGER NOT NULL, basename TEXT NOT NULL,
                    dev INTEGER NOT NULL, ino INTEGER NOT NULL,
                    physical_bytes INTEGER NOT NULL, logical_bytes INTEGER NOT NULL,
                    mtime INTEGER NOT NULL, ext TEXT, nlink INTEGER NOT NULL, is_owner INTEGER NOT NULL,
                    PRIMARY KEY(dir_id, basename)
                ) WITHOUT ROWID;
                CREATE INDEX idx_files_large ON files(logical_bytes, dev, ino, physical_bytes)
                    WHERE logical_bytes >= 1048576;
                CREATE INDEX idx_files_hardlinks ON files(dev, ino, dir_id) WHERE nlink > 1;
                CREATE INDEX idx_files_parent_big ON files(dir_id, physical_bytes DESC)
                    WHERE physical_bytes >= 65536;
                INSERT INTO dirs(dir_id, path, dev, ino, parent_id, depth, is_package, scan_gen, subtree_bytes) VALUES
                    (1, '/', 1, 1, NULL, 0, 0, 11, 10000000),
                    (2, '/work', 1, 2, 1, 1, 0, 11, 8000000),
                    (3, '/work/sub', 1, 3, 2, 2, 0, 11, 2000000),
                    (4, '/work-2', 1, 4, 1, 1, 0, 11, 2000000);
                INSERT INTO files VALUES
                    (1, 'root.dmg', 1, 100, 3000000, 3000000, 10, '.dmg', 1, 1),
                    (2, 'big.mov', 1, 101, 5000000, 5000000, 20, '.mov', 1, 1),
                    (2, 'tiny_manifest', 1, 102, 4096, 128, 30, '', 1, 1),
                    (3, 'nested.mov', 1, 103, 2000000, 2000000, 40, '.mov', 1, 1),
                    (3, 'small.txt', 1, 104, 4096, 512, 50, '.txt', 1, 1),
                    (4, 'sibling.mov', 1, 105, 2000000, 2000000, 60, '.mov', 1, 1);
            """)

    def test_scheme_b_largest_walk_children_and_entry_bytes(self):
        with index_query.IndexQuery(self.db) as q:
            self.assertTrue(q._has_files)
            # Wide '/' query traverses idx_files_large (>= 1 MiB) then small files (< 1 MiB) in exact order.
            all_wide = q.largest_files_meta("path,logical_bytes", "/", 0, "1", (), 10)
            self.assertEqual([r["path"] for r in all_wide["items"]],
                             ["/work/big.mov", "/root.dmg", "/work-2/sibling.mov",
                              "/work/sub/nested.mov", "/work/sub/small.txt", "/work/tiny_manifest"])
            self.assertTrue(all_wide["complete"])

            # Narrow subtree excludes sibling '/work-2' and finds both >= 1 MiB and tiny 128B manifests.
            narrow = q.largest_files_meta("path,logical_bytes", "/work", 0, "1", (), 10)
            self.assertEqual([r["path"] for r in narrow["items"]],
                             ["/work/big.mov", "/work/sub/nested.mov", "/work/sub/small.txt", "/work/tiny_manifest"])
            self.assertTrue(narrow["complete"])
            self.assertEqual(narrow["examined"], 4)

            # Extension filter on wide '/' works across both large and small bands.
            tiny = q.largest_files_meta("path,logical_bytes", "/", 0, "path GLOB ?", ("*.txt",), 5)
            self.assertEqual([r["path"] for r in tiny["items"]], ["/work/sub/small.txt"])

            # Walk over logical "top_files" maps seamlessly to Scheme B `files` without sibling bleed.
            seen = []
            q.walk("top_files", "/work", lambda p: seen.append(p) and False)
            self.assertEqual(seen, ["/work/big.mov", "/work/tiny_manifest",
                                    "/work/sub/nested.mov", "/work/sub/small.txt"])

            # Direct path byte lookup & children listing reconstruct full paths.
            self.assertEqual(q.entry_bytes("/root.dmg", False), 3000000)
            self.assertEqual(q.entry_bytes("/work/tiny_manifest", False), 4096)
            self.assertEqual(q.entry_bytes("/work", True), 8000000)
            self.assertIsNone(q.entry_bytes("/work/missing", False))
            folders, files = q.children(2, 10)
            self.assertEqual([f["path"] for f in folders], ["/work/sub"])
            self.assertEqual([f["path"] for f in files], ["/work/big.mov", "/work/tiny_manifest"])

            # Wide query plan uses partial covering index idx_files_large for >= 1 MiB.
            plan = [r[3] for r in q.rows(
                "EXPLAIN QUERY PLAN SELECT logical_bytes FROM files"
                " WHERE logical_bytes >= 1048576 AND logical_bytes >= ?"
                " ORDER BY logical_bytes DESC, dev DESC, ino DESC, physical_bytes DESC, dir_id DESC, basename DESC LIMIT 10",
                (1048576,),
            )]
            self.assertTrue(any("idx_files_large" in line for line in plan), plan)

            # _examples aggregates direct + nested files and falls back to single-dir chunking on interrupt.
            largest, exts = index_query._examples(q, "/work")
            self.assertEqual([r["path"] for r in largest], ["/work/big.mov"])
            self.assertEqual({e["ext"]: e["bytes"] for e in exts}, {".mov": 7000000, "": 4096, ".txt": 4096})

    def test_scheme_b_duplicates_below_and_above_1mib(self):
        a_dir = self.base / "d1"
        b_dir = self.base / "d2"
        a_dir.mkdir()
        b_dir.mkdir()
        small_data = b"S" * 4096
        big_data = b"B" * (1 << 20)
        f1, f2 = a_dir / "s1.bin", b_dir / "s2.bin"
        g1, g2 = a_dir / "b1.bin", b_dir / "b2.bin"
        for p, data in ((f1, small_data), (f2, small_data), (g1, big_data), (g2, big_data)):
            p.write_bytes(data)
        dup_db = self.base / "dup_b.sqlite"
        with closing(sqlite3.connect(dup_db)) as db:
            db.executescript("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                INSERT INTO meta VALUES('schema_version', '2'), ('scan_gen', '3');
                CREATE TABLE dirs(dir_id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE);
                CREATE TABLE files(
                    dir_id INTEGER NOT NULL, basename TEXT NOT NULL,
                    dev INTEGER NOT NULL, ino INTEGER NOT NULL,
                    physical_bytes INTEGER NOT NULL, logical_bytes INTEGER NOT NULL,
                    mtime INTEGER NOT NULL, ext TEXT, nlink INTEGER NOT NULL, is_owner INTEGER NOT NULL,
                    PRIMARY KEY(dir_id, basename)
                ) WITHOUT ROWID;
                CREATE INDEX idx_files_large ON files(logical_bytes, dev, ino, physical_bytes)
                    WHERE logical_bytes >= 1048576;
            """)
            db.execute("INSERT INTO dirs VALUES(1, ?), (2, ?)", (str(a_dir), str(b_dir)))
            for did, p in ((1, f1), (2, f2), (1, g1), (2, g2)):
                st = p.lstat()
                db.execute("INSERT INTO files VALUES(?,?,?,?,?,?,?,'.bin',1,1)",
                           (did, p.name, st.st_dev, st.st_ino, st.st_blocks * 512, st.st_size, int(st.st_mtime)))
            db.commit()
        big_only = index_query.find_duplicate_files(dup_db, min_bytes=1 << 20)
        self.assertEqual(len(big_only), 1)
        self.assertEqual(big_only[0]["logical_bytes"], 1 << 20)
        both = index_query.find_duplicate_files(dup_db, min_bytes=1024)
        self.assertEqual([g["logical_bytes"] for g in both], [1 << 20, 4096])


if __name__ == "__main__":
    unittest.main()
