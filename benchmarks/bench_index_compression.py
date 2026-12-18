#!/usr/bin/env python3
"""MacPulse v4.4.0 — Lossless Disk Index Compression Benchmark (MF-01/MF-02/MF-03).

Read-only A/B benchmark against ~/.cache/macpulse/disk_index.sqlite:
- Copies/reads the live database into an isolated temporary directory without
  ever modifying the live DB or its WAL/SHM sidecars (MF-01).
- Compares Scheme A (baseline full `top_files.path` + full secondary indexes)
  vs Scheme B (lossless structural compression: keep `dirs.path` and 100% of
  file rows, split `files(dir_id, basename, ...)` as a `WITHOUT ROWID` table
  with `PRIMARY KEY(dir_id, basename)` + minimal partial covering indexes,
  preserving 100% file facts, `hardlink_refs`, `dir_history`, and tiny Ollama
  manifests) (MF-02).
- Reports exact DB file bytes, reduction ratio, per-table/index `dbstat`
  breakdown, build time, representative query P50/P95 latency, and asserts
  100% zero-deviation parity across `dirs`, `files`, `hardlink_refs`,
  `dir_history`, and Ollama/tiny manifest lookups (MF-03).
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import statistics
import tempfile
import time
from typing import Any

DEFAULT_LIVE_DB = Path.home() / ".cache/macpulse/disk_index.sqlite"

SCHEME_A_SCHEMA = """
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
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
CREATE TABLE top_files(
    dev INTEGER NOT NULL, ino INTEGER NOT NULL, dir_id INTEGER NOT NULL, path TEXT NOT NULL UNIQUE,
    physical_bytes INTEGER NOT NULL, logical_bytes INTEGER NOT NULL, mtime INTEGER NOT NULL, ext TEXT,
    nlink INTEGER NOT NULL, is_owner INTEGER NOT NULL
);
CREATE TABLE hardlink_refs(
    dev INTEGER, ino INTEGER, dir_id INTEGER, bytes INTEGER,
    PRIMARY KEY(dev, ino, dir_id)
) WITHOUT ROWID;
CREATE TABLE dir_history(
    dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
    PRIMARY KEY(dir_id, day_bucket)
) WITHOUT ROWID;
"""

SCHEME_A_INDEXES = """
CREATE INDEX idx_children ON dirs(parent_id, subtree_bytes DESC);
CREATE INDEX idx_files_parent ON top_files(dir_id, physical_bytes DESC);
CREATE INDEX idx_file_links ON top_files(dev, ino, dir_id);
CREATE INDEX idx_top_files_logical_size ON top_files(logical_bytes, dev, ino);
CREATE INDEX idx_link_parent ON hardlink_refs(dir_id);
CREATE INDEX idx_history_day ON dir_history(day_bucket, dir_id);
"""

SCHEME_B_SCHEMA = """
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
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
CREATE TABLE files(
    dir_id INTEGER NOT NULL, basename TEXT NOT NULL,
    dev INTEGER NOT NULL, ino INTEGER NOT NULL,
    physical_bytes INTEGER NOT NULL, logical_bytes INTEGER NOT NULL,
    mtime INTEGER NOT NULL, ext TEXT, nlink INTEGER NOT NULL, is_owner INTEGER NOT NULL,
    PRIMARY KEY(dir_id, basename)
) WITHOUT ROWID;
CREATE TABLE hardlink_refs(
    dev INTEGER, ino INTEGER, dir_id INTEGER, bytes INTEGER,
    PRIMARY KEY(dev, ino, dir_id)
) WITHOUT ROWID;
CREATE TABLE dir_history(
    dir_id INTEGER, day_bucket INTEGER, subtree_bytes INTEGER,
    PRIMARY KEY(dir_id, day_bucket)
) WITHOUT ROWID;
"""

# Minimal covering indexes for Scheme B:
# - files PK(dir_id, basename) WITHOUT ROWID eliminates the 404 MB unique path
#   autoindex and clusters each directory's entries contiguously.
# - idx_files_large covers largest-files (>=20MB) and duplicates-band (>=1MB).
# - idx_files_hardlinks covers hardlink owner transfer (nlink > 1 only).
# - idx_files_parent_big accelerates top-N children in huge directories (>=64KB).
SCHEME_B_INDEXES = """
CREATE INDEX idx_children ON dirs(parent_id, subtree_bytes DESC);
CREATE INDEX idx_files_large ON files(logical_bytes, dev, ino, physical_bytes)
    WHERE logical_bytes >= 1048576;
CREATE INDEX idx_files_hardlinks ON files(dev, ino, dir_id)
    WHERE nlink > 1;
CREATE INDEX idx_files_parent_big ON files(dir_id, physical_bytes DESC)
    WHERE physical_bytes >= 65536;
CREATE INDEX idx_link_parent ON hardlink_refs(dir_id);
CREATE INDEX idx_history_day ON dir_history(day_bucket, dir_id);
"""


def _stat_bundle(db_path: Path) -> dict[str, tuple[int, int, int] | None]:
    out: dict[str, tuple[int, int, int] | None] = {}
    for suffix in ("", "-wal", "-shm"):
        p = Path(str(db_path) + suffix)
        try:
            st = os.lstat(p)
            out[suffix or "main"] = (st.st_ino, st.st_size, st.st_mtime_ns)
        except FileNotFoundError:
            out[suffix or "main"] = None
    return out


def _open_ro(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True, isolation_level=None)
    conn.execute("PRAGMA query_only=ON")
    conn.execute("PRAGMA trusted_schema=OFF")
    # Match scanner/index_query.py memory envelope.
    conn.execute("PRAGMA cache_size=-2048")
    conn.execute("PRAGMA mmap_size=0")
    return conn


def _snapshot_readonly(live_db: Path, snap_db: Path) -> None:
    """Take a consistent read-only snapshot into tmpdir without modifying live_db."""
    with closing(_open_ro(live_db)) as src, closing(sqlite3.connect(snap_db)) as dst:
        src.backup(dst)


def _dbstat_breakdown(db_path: Path) -> list[dict[str, Any]]:
    with closing(_open_ro(db_path)) as conn:
        rows = conn.execute(
            "SELECT name, SUM(pgsize) AS bytes, COUNT(*) AS pages "
            "FROM dbstat GROUP BY name ORDER BY bytes DESC, name ASC"
        ).fetchall()
    return [{"name": name, "bytes": int(b), "pages": int(p)} for name, b, p in rows]


def _build_scheme(snap_db: Path, dst_db: Path, scheme: str) -> dict[str, Any]:
    t0 = time.perf_counter()
    with closing(sqlite3.connect(dst_db.as_uri(), uri=True, isolation_level=None)) as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA temp_store=MEMORY")
        conn.execute("PRAGMA cache_size=-65536")
        conn.execute("ATTACH DATABASE ? AS src", (snap_db.as_uri() + "?mode=ro",))
        src_tables = {
            r[0] for r in conn.execute("SELECT name FROM src.sqlite_master WHERE type='table'").fetchall()
        }
        src_has_files = "files" in src_tables
        conn.execute("BEGIN IMMEDIATE")
        if scheme == "A":
            for stmt in SCHEME_A_SCHEMA.strip().split(";"):
                s = stmt.strip()
                if s:
                    conn.execute(s)
            conn.execute("INSERT INTO meta SELECT * FROM src.meta")
            conn.execute("INSERT INTO dirs SELECT * FROM src.dirs")
            if src_has_files:
                conn.execute("""
                    INSERT INTO top_files(
                        dev, ino, dir_id, path, physical_bytes, logical_bytes,
                        mtime, ext, nlink, is_owner
                    )
                    SELECT
                        f.dev, f.ino, f.dir_id,
                        CASE WHEN d.path = '/' THEN '/' || f.basename ELSE d.path || '/' || f.basename END,
                        f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner
                    FROM src.files f
                    JOIN src.dirs d ON d.dir_id = f.dir_id
                """)
            else:
                conn.execute("INSERT INTO top_files SELECT * FROM src.top_files")
            conn.execute("INSERT INTO hardlink_refs SELECT * FROM src.hardlink_refs")
            conn.execute("INSERT INTO dir_history SELECT * FROM src.dir_history")
            for stmt in SCHEME_A_INDEXES.strip().split(";"):
                s = stmt.strip()
                if s:
                    conn.execute(s)
        elif scheme == "B":
            for stmt in SCHEME_B_SCHEMA.strip().split(";"):
                s = stmt.strip()
                if s:
                    conn.execute(s)
            conn.execute("INSERT INTO meta SELECT * FROM src.meta")
            conn.execute("INSERT INTO dirs SELECT * FROM src.dirs")
            if src_has_files:
                conn.execute("INSERT INTO files SELECT * FROM src.files")
            else:
                # Split top_files.path into (dir_id, basename) losslessly via dirs.path.
                conn.execute("""
                    INSERT INTO files(
                        dir_id, basename, dev, ino, physical_bytes, logical_bytes,
                        mtime, ext, nlink, is_owner
                    )
                    SELECT
                        f.dir_id,
                        CASE WHEN d.path = '/' THEN substr(f.path, 2)
                             ELSE substr(f.path, length(d.path) + 2) END,
                        f.dev, f.ino, f.physical_bytes, f.logical_bytes,
                        f.mtime, f.ext, f.nlink, f.is_owner
                    FROM src.top_files f
                    JOIN src.dirs d ON d.dir_id = f.dir_id
                """)
            conn.execute("INSERT INTO hardlink_refs SELECT * FROM src.hardlink_refs")
            conn.execute("INSERT INTO dir_history SELECT * FROM src.dir_history")
            for stmt in SCHEME_B_INDEXES.strip().split(";"):
                s = stmt.strip()
                if s:
                    conn.execute(s)
        else:
            raise ValueError(f"Unknown scheme: {scheme}")
        conn.execute("COMMIT")
        conn.execute("DETACH DATABASE src")
        conn.execute("ANALYZE")
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    elapsed = time.perf_counter() - t0
    size_bytes = dst_db.stat().st_size
    wal_path = Path(str(dst_db) + "-wal")
    wal_bytes = wal_path.stat().st_size if wal_path.exists() else 0
    return {
        "scheme": scheme,
        "build_seconds": round(elapsed, 3),
        "file_bytes": size_bytes,
        "wal_bytes": wal_bytes,
        "total_bytes": size_bytes + wal_bytes,
        "dbstat": _dbstat_breakdown(dst_db),
    }


def _assert_zero_deviation_parity(db_a: Path, db_b: Path, tmp_dir: Path) -> dict[str, Any]:
    """Assert 100% exact parity across dirs, files, hardlink_refs, dir_history, and Ollama/manifest lookups."""
    with closing(_open_ro(db_a)) as conn:
        conn.execute("ATTACH DATABASE ? AS b", (db_b.as_uri() + "?mode=ro",))

        # 1. dirs totals & full row parity
        dirs_a = conn.execute(
            "SELECT COUNT(*), COALESCE(SUM(subtree_bytes),0), COALESCE(SUM(subtree_files),0), "
            "COALESCE(SUM(subtree_dirs),0), COALESCE(SUM(subtree_logical_bytes),0) FROM main.dirs"
        ).fetchone()
        dirs_b = conn.execute(
            "SELECT COUNT(*), COALESCE(SUM(subtree_bytes),0), COALESCE(SUM(subtree_files),0), "
            "COALESCE(SUM(subtree_dirs),0), COALESCE(SUM(subtree_logical_bytes),0) FROM b.dirs"
        ).fetchone()
        assert dirs_a == dirs_b, f"dirs aggregate mismatch: A={dirs_a} vs B={dirs_b}"

        root_a = conn.execute(
            "SELECT dir_id, path, subtree_bytes, subtree_files, subtree_dirs, subtree_logical_bytes "
            "FROM main.dirs WHERE parent_id IS NULL"
        ).fetchone()
        root_b = conn.execute(
            "SELECT dir_id, path, subtree_bytes, subtree_files, subtree_dirs, subtree_logical_bytes "
            "FROM b.dirs WHERE parent_id IS NULL"
        ).fetchone()
        assert root_a == root_b, f"root dir mismatch: A={root_a} vs B={root_b}"

        dirs_diff = conn.execute("""
            SELECT COUNT(*) FROM (
                SELECT * FROM main.dirs EXCEPT SELECT * FROM b.dirs
                UNION ALL
                SELECT * FROM b.dirs EXCEPT SELECT * FROM main.dirs
            )
        """).fetchone()[0]
        assert dirs_diff == 0, f"dirs row-level diff count={dirs_diff}"

        # 2. files vs top_files 100% lossless file facts & path reconstruction parity
        files_a = conn.execute(
            "SELECT COUNT(*), COALESCE(SUM(physical_bytes),0), COALESCE(SUM(logical_bytes),0), "
            "COALESCE(SUM(is_owner),0), SUM(CASE WHEN nlink > 1 THEN 1 ELSE 0 END) FROM main.top_files"
        ).fetchone()
        files_b = conn.execute(
            "SELECT COUNT(*), COALESCE(SUM(physical_bytes),0), COALESCE(SUM(logical_bytes),0), "
            "COALESCE(SUM(is_owner),0), SUM(CASE WHEN nlink > 1 THEN 1 ELSE 0 END) FROM b.files"
        ).fetchone()
        assert files_a == files_b, f"files aggregate mismatch: A={files_a} vs B={files_b}"

        # Verify zero slashes inside basename and exact 1-to-1 reconstructed path + facts parity
        bad_basenames = conn.execute(
            "SELECT COUNT(*) FROM b.files WHERE basename = '' OR instr(basename, '/') > 0"
        ).fetchone()[0]
        assert bad_basenames == 0, f"invalid basenames found: {bad_basenames}"

        mismatched_files = conn.execute("""
            SELECT COUNT(*) FROM (
                SELECT dev, ino, dir_id, path, physical_bytes, logical_bytes, mtime, ext, nlink, is_owner
                FROM main.top_files
                EXCEPT
                SELECT f.dev, f.ino, f.dir_id,
                       CASE WHEN d.path = '/' THEN '/' || f.basename ELSE d.path || '/' || f.basename END,
                       f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner
                FROM b.files f
                JOIN b.dirs d ON d.dir_id = f.dir_id
            )
        """).fetchone()[0]
        assert mismatched_files == 0, f"files lossless parity mismatch rows={mismatched_files}"

        # 3. hardlink_refs 100% exact parity
        hl_a = conn.execute("SELECT COUNT(*), COALESCE(SUM(bytes),0) FROM main.hardlink_refs").fetchone()
        hl_b = conn.execute("SELECT COUNT(*), COALESCE(SUM(bytes),0) FROM b.hardlink_refs").fetchone()
        assert hl_a == hl_b, f"hardlink_refs aggregate mismatch: A={hl_a} vs B={hl_b}"
        hl_diff = conn.execute("""
            SELECT COUNT(*) FROM (
                SELECT * FROM main.hardlink_refs EXCEPT SELECT * FROM b.hardlink_refs
                UNION ALL
                SELECT * FROM b.hardlink_refs EXCEPT SELECT * FROM main.hardlink_refs
            )
        """).fetchone()[0]
        assert hl_diff == 0, f"hardlink_refs diff={hl_diff}"

        # 4. dir_history 100% exact parity
        hist_a = conn.execute("SELECT COUNT(*), COALESCE(SUM(subtree_bytes),0) FROM main.dir_history").fetchone()
        hist_b = conn.execute("SELECT COUNT(*), COALESCE(SUM(subtree_bytes),0) FROM b.dir_history").fetchone()
        assert hist_a == hist_b, f"dir_history aggregate mismatch: A={hist_a} vs B={hist_b}"
        hist_diff = conn.execute("""
            SELECT COUNT(*) FROM (
                SELECT * FROM main.dir_history EXCEPT SELECT * FROM b.dir_history
                UNION ALL
                SELECT * FROM b.dir_history EXCEPT SELECT * FROM main.dir_history
            )
        """).fetchone()[0]
        assert hist_diff == 0, f"dir_history diff={hist_diff}"

        # 5. Live tiny Ollama & manifest file lookup parity
        ollama_a = conn.execute("""
            SELECT path, physical_bytes, logical_bytes, mtime, nlink, is_owner
            FROM main.top_files
            WHERE lower(path) LIKE '%ollama%'
               OR (lower(path) LIKE '%manifest%' AND logical_bytes BETWEEN 1 AND 4096)
            ORDER BY logical_bytes ASC, path ASC
            LIMIT 25
        """).fetchall()
        ollama_b = conn.execute("""
            SELECT CASE WHEN d.path = '/' THEN '/' || f.basename ELSE d.path || '/' || f.basename END AS path,
                   f.physical_bytes, f.logical_bytes, f.mtime, f.nlink, f.is_owner
            FROM b.files f
            JOIN b.dirs d ON d.dir_id = f.dir_id
            WHERE lower(d.path || '/' || f.basename) LIKE '%ollama%'
               OR (lower(d.path || '/' || f.basename) LIKE '%manifest%' AND f.logical_bytes BETWEEN 1 AND 4096)
            ORDER BY f.logical_bytes ASC, path ASC
            LIMIT 25
        """).fetchall()
        assert ollama_a == ollama_b, f"Ollama/tiny manifest lookup mismatch: {len(ollama_a)} vs {len(ollama_b)}"
        assert len(ollama_a) > 0, "Expected at least one real Ollama or tiny manifest sample in DB"

    # 6. Explicit tiny Ollama manifest (~/.ollama/models/manifests/...) roundtrip
    # in an isolated scratch DB to prove zero size-threshold pruning even for 512 B manifests.
    ollama_dir = "/Users/sample/.ollama/models/manifests/registry.ollama.ai/library/qwen2.5"
    ollama_base = "latest"
    ollama_full = f"{ollama_dir}/{ollama_base}"
    scratch_db = tmp_dir / "ollama_manifest_check.sqlite"
    with closing(sqlite3.connect(scratch_db)) as sc:
        for stmt in SCHEME_B_SCHEMA.strip().split(";"):
            if stmt.strip():
                sc.execute(stmt.strip())
        for stmt in SCHEME_B_INDEXES.strip().split(";"):
            if stmt.strip():
                sc.execute(stmt.strip())
        sc.execute(
            "INSERT INTO dirs(dir_id,path,dev,ino,parent_id,depth,is_package,scan_gen,"
            "self_bytes,self_files,subtree_bytes,subtree_files) VALUES(1,?,1,100,NULL,7,0,1,4096,1,4096,1)",
            (ollama_dir,),
        )
        sc.execute(
            "INSERT INTO files(dir_id,basename,dev,ino,physical_bytes,logical_bytes,mtime,ext,nlink,is_owner) "
            "VALUES(1,?,1,200,4096,512,1797425000,'',1,1)",
            (ollama_base,),
        )
        sc.commit()
        got = sc.execute(
            "SELECT d.path || '/' || f.basename, f.physical_bytes, f.logical_bytes "
            "FROM files f JOIN dirs d ON d.dir_id = f.dir_id "
            "WHERE d.path = ? AND f.basename = ?",
            (ollama_dir, ollama_base),
        ).fetchone()
        assert got == (ollama_full, 4096, 512), f"Ollama manifest lookup failed: {got}"

    return {
        "dirs_count": dirs_a[0],
        "root_subtree_bytes": root_a[2],
        "root_subtree_files": root_a[3],
        "sum_subtree_bytes": dirs_a[1],
        "sum_subtree_files": dirs_a[2],
        "files_count": files_a[0],
        "files_physical_bytes": files_a[1],
        "files_logical_bytes": files_a[2],
        "hardlink_refs_count": hl_a[0],
        "hardlink_refs_bytes": hl_a[1],
        "dir_history_count": hist_a[0],
        "live_ollama_and_tiny_manifest_samples_matched": len(ollama_a),
        "sample_tiny_manifest_path": ollama_a[0][0],
        "sample_tiny_manifest_bytes": ollama_a[0][2],
        "synthetic_ollama_manifest_verified": ollama_full,
        "zero_deviation": True,
    }


def _stats_ms(samples_ms: list[float]) -> dict[str, float]:
    s = sorted(samples_ms)
    n = len(s)
    p95_idx = min(n - 1, max(0, int(n * 0.95) - (0 if n * 0.95 > int(n * 0.95) else 1)))
    return {
        "iters": n,
        "min_ms": round(s[0], 3),
        "p50_ms": round(statistics.median(s), 3),
        "p95_ms": round(s[p95_idx], 3),
        "max_ms": round(s[-1], 3),
        "avg_ms": round(sum(s) / n, 3),
    }


def _bench_queries(db_a: Path, db_b: Path, iters: int = 50) -> dict[str, Any]:
    with closing(_open_ro(db_a)) as ca, closing(_open_ro(db_b)) as cb:
        # Pick representative real targets from the live index:
        # 1. Medium-populated directory (~200-2000 files) and huge directory (>10k files)
        med_dir = ca.execute(
            "SELECT dir_id, path, self_files FROM dirs "
            "WHERE self_files BETWEEN 200 AND 2000 ORDER BY self_files DESC LIMIT 1"
        ).fetchone()
        if not med_dir:
            med_dir = ca.execute(
                "SELECT dir_id, path, self_files FROM dirs ORDER BY self_files DESC LIMIT 1"
            ).fetchone()
        huge_dir = ca.execute(
            "SELECT dir_id, path, self_files FROM dirs ORDER BY self_files DESC LIMIT 1"
        ).fetchone()

        # Pick a representative populated subtree for find_files glob (~2k-20k files)
        glob_root = ca.execute(
            "SELECT path, subtree_files FROM dirs "
            "WHERE depth <= 4 AND subtree_files BETWEEN 2000 AND 20000 "
            "ORDER BY subtree_files DESC LIMIT 1"
        ).fetchone()
        if not glob_root:
            glob_root = ca.execute(
                "SELECT path, subtree_files FROM dirs WHERE depth = 2 AND subtree_files > 0 "
                "ORDER BY subtree_files DESC LIMIT 1"
            ).fetchone()
        glob_base = glob_root[0].rstrip("/")
        glob_low, glob_high = glob_base + "/", glob_base + "0"

        # Pick a real duplicates band (>= 1 MiB, 2048-row keyset slice like scanner/index_query.py)
        dup_end = ca.execute(
            "SELECT logical_bytes FROM top_files WHERE logical_bytes >= 1048576 "
            "ORDER BY logical_bytes LIMIT 1 OFFSET 2047"
        ).fetchone()
        dup_low = 1048576
        dup_high = dup_end[0] if dup_end else (1 << 62)

        def run_pair(name: str, fn_a, fn_b, verify_eq=True) -> dict[str, Any]:
            # Warmup + parity check before timing
            res_a = fn_a()
            res_b = fn_b()
            if verify_eq:
                assert res_a == res_b, (
                    f"Query parity mismatch for {name}: len(A)={len(res_a)} vs len(B)={len(res_b)}"
                )
            lat_a: list[float] = []
            lat_b: list[float] = []
            for _ in range(iters):
                t0 = time.perf_counter()
                fn_a()
                lat_a.append((time.perf_counter() - t0) * 1000.0)
                t0 = time.perf_counter()
                fn_b()
                lat_b.append((time.perf_counter() - t0) * 1000.0)
            st_a = _stats_ms(lat_a)
            st_b = _stats_ms(lat_b)
            return {
                "rows_returned": len(res_a),
                "parity_verified": True,
                "scheme_a": st_a,
                "scheme_b": st_b,
                "p95_ratio_b_over_a": round(st_b["p95_ms"] / max(st_a["p95_ms"], 0.001), 3),
            }

        results: dict[str, Any] = {
            "targets": {
                "medium_dir": {"dir_id": med_dir[0], "path": med_dir[1], "self_files": med_dir[2]},
                "huge_dir": {"dir_id": huge_dir[0], "path": huge_dir[1], "self_files": huge_dir[2]},
                "glob_root": {"path": glob_root[0], "subtree_files": glob_root[1]},
                "duplicates_band": {"low_bytes": dup_low, "high_bytes": dup_high},
            }
        }

        # Q1a: Directory children (medium dir, minimum=0, top 64 by physical_bytes DESC)
        med_id, med_path = med_dir[0], med_dir[1]
        prefix_med = "/" if med_path == "/" else med_path + "/"
        results["dir_children_medium"] = run_pair(
            "dir_children_medium",
            lambda: ca.execute(
                "SELECT path, physical_bytes, logical_bytes, mtime, is_owner "
                "FROM top_files WHERE dir_id=? ORDER BY physical_bytes DESC, path ASC LIMIT 64",
                (med_id,),
            ).fetchall(),
            lambda: cb.execute(
                "SELECT ? || basename, physical_bytes, logical_bytes, mtime, is_owner "
                "FROM files WHERE dir_id=? ORDER BY physical_bytes DESC, basename ASC LIMIT 64",
                (prefix_med, med_id),
            ).fetchall(),
        )

        # Q1b: Directory children >= 64KB in huge dir (uses idx_files_parent_big in Scheme B)
        huge_id, huge_path = huge_dir[0], huge_dir[1]
        prefix_huge = "/" if huge_path == "/" else huge_path + "/"
        results["dir_children_huge_64kb"] = run_pair(
            "dir_children_huge_64kb",
            lambda: ca.execute(
                "SELECT path, physical_bytes, logical_bytes, mtime, is_owner "
                "FROM top_files WHERE dir_id=? AND physical_bytes>=65536 "
                "ORDER BY physical_bytes DESC, path ASC LIMIT 64",
                (huge_id,),
            ).fetchall(),
            lambda: cb.execute(
                "SELECT ? || basename, physical_bytes, logical_bytes, mtime, is_owner "
                "FROM files WHERE dir_id=? AND physical_bytes>=65536 "
                "ORDER BY physical_bytes DESC, basename ASC LIMIT 64",
                (prefix_huge, huge_id),
            ).fetchall(),
        )

        # Q2: Largest files >= 20 MB (top 50 globally; matches index_query.py keyset order)
        # Note: SQLite partial index matching requires repeating the partial predicate
        # `f.logical_bytes >= 1048576` alongside `f.logical_bytes >= 20971520`.
        results["largest_files_20mb"] = run_pair(
            "largest_files_20mb",
            lambda: ca.execute(
                "SELECT path, logical_bytes, physical_bytes, dev, ino "
                "FROM top_files WHERE logical_bytes >= 20971520 "
                "ORDER BY logical_bytes DESC, dev DESC, ino DESC LIMIT 50"
            ).fetchall(),
            lambda: cb.execute(
                "SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path, "
                "f.logical_bytes, f.physical_bytes, f.dev, f.ino "
                "FROM files f JOIN dirs d ON d.dir_id = f.dir_id "
                "WHERE f.logical_bytes >= 1048576 AND f.logical_bytes >= 20971520 "
                "ORDER BY f.logical_bytes DESC, f.dev DESC, f.ino DESC LIMIT 50"
            ).fetchall(),
        )

        # Q3: find_files glob (`*.mp4` or `*.json` under glob_root)
        # Pick a glob that returns real matches in glob_root.
        sample_ext = ca.execute(
            "SELECT ext, COUNT(*) AS c FROM top_files "
            "WHERE path >= ? AND path < ? AND ext IN ('.mp4', '.mov', '.json', '.png', '.pdf', '.plist') "
            "GROUP BY ext ORDER BY c DESC LIMIT 1",
            (glob_low, glob_high),
        ).fetchone()
        ext_target = sample_ext[0] if sample_ext else ".json"
        glob_pattern = f"*{ext_target}"
        results["targets"]["glob_pattern"] = glob_pattern
        results["find_files_glob"] = run_pair(
            "find_files_glob",
            lambda: ca.execute(
                "SELECT path, logical_bytes, physical_bytes "
                "FROM top_files WHERE path >= ? AND path < ? AND lower(path) GLOB ? "
                "ORDER BY logical_bytes DESC, path ASC LIMIT 100",
                (glob_low, glob_high, glob_pattern),
            ).fetchall(),
            lambda: cb.execute(
                "SELECT CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END AS path, "
                "f.logical_bytes, f.physical_bytes "
                "FROM dirs d JOIN files f ON f.dir_id = d.dir_id "
                "WHERE (d.path = ? OR (d.path >= ? AND d.path < ?)) AND lower(f.basename) GLOB ? "
                "ORDER BY f.logical_bytes DESC, path ASC LIMIT 100",
                (glob_base, glob_low, glob_high, glob_pattern),
            ).fetchall(),
        )

        # Q4: Duplicates band (matches scanner/index_query.py _duplicate_candidates)
        results["duplicates_band"] = run_pair(
            "duplicates_band",
            lambda: ca.execute(
                "SELECT logical_bytes FROM top_files "
                "WHERE logical_bytes BETWEEN ? AND ? AND physical_bytes > 0 "
                "GROUP BY logical_bytes "
                "HAVING COUNT(DISTINCT (dev || ':' || ino)) > 1 "
                "ORDER BY logical_bytes ASC",
                (dup_low, dup_high),
            ).fetchall(),
            lambda: cb.execute(
                "SELECT logical_bytes FROM files "
                "WHERE logical_bytes >= 1048576 AND logical_bytes BETWEEN ? AND ? AND physical_bytes > 0 "
                "GROUP BY logical_bytes "
                "HAVING COUNT(DISTINCT (dev || ':' || ino)) > 1 "
                "ORDER BY logical_bytes ASC",
                (dup_low, dup_high),
            ).fetchall(),
        )

    return results


def _fmt_mb(n: int) -> str:
    return f"{n / (1024 * 1024):.2f} MiB"


def run_benchmark(live_db: Path, iters: int = 50) -> dict[str, Any]:
    live_db = live_db.expanduser().resolve()
    if not live_db.is_file():
        raise FileNotFoundError(f"Live index DB not found: {live_db}")

    before_live = _stat_bundle(live_db)
    live_size = live_db.stat().st_size

    with tempfile.TemporaryDirectory(prefix="mp_bench_comp_") as tmp:
        tmp_dir = Path(tmp)
        snap_db = tmp_dir / "source_snap.sqlite"
        db_a = tmp_dir / "scheme_a.sqlite"
        db_b = tmp_dir / "scheme_b.sqlite"

        t_snap = time.perf_counter()
        _snapshot_readonly(live_db, snap_db)
        snap_sec = round(time.perf_counter() - t_snap, 3)
        live_dbstat = _dbstat_breakdown(snap_db)

        scheme_a = _build_scheme(snap_db, db_a, "A")
        scheme_b = _build_scheme(snap_db, db_b, "B")
        parity = _assert_zero_deviation_parity(db_a, db_b, tmp_dir)
        queries = _bench_queries(db_a, db_b, iters=iters)

    after_live = _stat_bundle(live_db)
    assert before_live["main"] == after_live["main"] and before_live["-wal"] == after_live["-wal"], (
        f"Live DB or WAL changed during read-only benchmark: {before_live} != {after_live}"
    )

    a_bytes = scheme_a["total_bytes"]
    b_bytes = scheme_b["total_bytes"]
    savings_vs_a = a_bytes - b_bytes
    reduction_vs_a_pct = round(savings_vs_a * 100.0 / max(1, a_bytes), 2)
    factor_vs_a = round(a_bytes / max(1, b_bytes), 3)
    reduction_vs_live_pct = round((live_size - b_bytes) * 100.0 / max(1, live_size), 2)

    return {
        "live_db": str(live_db),
        "live_db_untouched": True,
        "snapshot_seconds": snap_sec,
        "live_bytes": live_size,
        "live_dbstat": live_dbstat,
        "scheme_a": scheme_a,
        "scheme_b": scheme_b,
        "comparison": {
            "scheme_a_bytes": a_bytes,
            "scheme_b_bytes": b_bytes,
            "bytes_saved_vs_a": savings_vs_a,
            "reduction_pct_vs_a": reduction_vs_a_pct,
            "compression_ratio_a_over_b": factor_vs_a,
            "reduction_pct_vs_live": reduction_vs_live_pct,
            "build_speedup_a_over_b": round(
                scheme_a["build_seconds"] / max(0.001, scheme_b["build_seconds"]), 3
            ),
        },
        "parity": parity,
        "queries": queries,
    }


def _print_report(report: dict[str, Any]) -> None:
    c = report["comparison"]
    p = report["parity"]
    print("=== MacPulse Lossless Disk Index Compression Benchmark (Scheme A vs Scheme B) ===")
    print(f"Live DB (read-only): {report['live_db']} ({report['live_bytes']:,} B / {_fmt_mb(report['live_bytes'])})")
    print(f"Snapshot time:       {report['snapshot_seconds']:.3f} s  |  Live DB untouched: {report['live_db_untouched']}")
    print()
    print("--- Size & Build Time ---")
    print(f"Scheme A (baseline top_files.path): {c['scheme_a_bytes']:,} B ({_fmt_mb(c['scheme_a_bytes'])}) | build {report['scheme_a']['build_seconds']:.3f} s")
    print(f"Scheme B (lossless files dir_id+basename): {c['scheme_b_bytes']:,} B ({_fmt_mb(c['scheme_b_bytes'])}) | build {report['scheme_b']['build_seconds']:.3f} s")
    print(
        f"Reduction vs Scheme A: -{c['bytes_saved_vs_a']:,} B (-{_fmt_mb(c['bytes_saved_vs_a'])}, "
        f"-{c['reduction_pct_vs_a']:.2f}%, {c['compression_ratio_a_over_b']:.2f}x smaller; "
        f"-{c['reduction_pct_vs_live']:.2f}% vs live DB) | build speedup {c['build_speedup_a_over_b']:.2f}x"
    )
    print()
    print("--- dbstat Breakdown (Scheme A) ---")
    for row in report["scheme_a"]["dbstat"]:
        print(f"  {row['name']:32s} {row['bytes']:12,d} B ({_fmt_mb(row['bytes']):>10s})  pages={row['pages']}")
    print()
    print("--- dbstat Breakdown (Scheme B) ---")
    for row in report["scheme_b"]["dbstat"]:
        print(f"  {row['name']:32s} {row['bytes']:12,d} B ({_fmt_mb(row['bytes']):>10s})  pages={row['pages']}")
    print()
    print("--- 100% Zero-Deviation Parity ---")
    print(
        f"  dirs={p['dirs_count']:,}  root_subtree_bytes={p['root_subtree_bytes']:,}  "
        f"root_subtree_files={p['root_subtree_files']:,}"
    )
    print(
        f"  files={p['files_count']:,}  physical={p['files_physical_bytes']:,}  "
        f"logical={p['files_logical_bytes']:,}"
    )
    print(
        f"  hardlink_refs={p['hardlink_refs_count']:,} ({p['hardlink_refs_bytes']:,} B)  "
        f"dir_history={p['dir_history_count']:,}"
    )
    print(
        f"  tiny Ollama/manifest samples matched={p['live_ollama_and_tiny_manifest_samples_matched']} "
        f"(smallest={p['sample_tiny_manifest_bytes']} B: {p['sample_tiny_manifest_path']})"
    )
    print(f"  synthetic Ollama manifest verified: {p['synthetic_ollama_manifest_verified']} (512 B)")
    print(f"  zero_deviation={p['zero_deviation']}")
    print()
    print("--- Representative Query Latency (ms) ---")
    q = report["queries"]
    for key in (
        "dir_children_medium",
        "dir_children_huge_64kb",
        "largest_files_20mb",
        "find_files_glob",
        "duplicates_band",
    ):
        item = q[key]
        sa, sb = item["scheme_a"], item["scheme_b"]
        print(
            f"  {key:24s} rows={item['rows_returned']:4d} | "
            f"A p50={sa['p50_ms']:7.3f} p95={sa['p95_ms']:7.3f} | "
            f"B p50={sb['p50_ms']:7.3f} p95={sb['p95_ms']:7.3f} | "
            f"B/A p95={item['p95_ratio_b_over_a']:.2f}x"
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark lossless disk_index compression (Scheme A vs B).")
    parser.add_argument("--source", type=Path, default=DEFAULT_LIVE_DB, help="Source disk_index.sqlite (read-only)")
    parser.add_argument("--iters", type=int, default=50, help="Iterations per representative query")
    parser.add_argument("--json", action="store_true", help="Print JSON output instead of human-readable report")
    args = parser.parse_args()
    report = run_benchmark(args.source, iters=args.iters)
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        _print_report(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
