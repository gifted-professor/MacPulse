"""Read-only MacPulse index queries. No filesystem changes or cleanup actions."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from collections import Counter
from contextlib import closing, contextmanager
import fcntl
import hashlib
import heapq
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import time

from apfs_ledger import fmt_bytes
from scan_safety import _PACKAGE_SUFFIXES, path_is_same_or_inside
from scan_tree import PROBE_LIMIT, PROBE_MIN, _age, file_identity

DEFAULT_DB = Path.home() / ".cache/macpulse/disk_index.sqlite"
MAX_AGE = 60
GROWTH_THRESHOLD = 10 * 1024 * 1024
SAMPLE_BYTES = 16 * 1024
SF_DATALESS = 0x40000000
_F_GETPATH = getattr(fcntl, "F_GETPATH", 50)
_F_NOCACHE = getattr(fcntl, "F_NOCACHE", 48)
VOLUMES = Path("/Volumes")
DUPLICATE_MAX_SECONDS = 20.0
DUPLICATE_MAX_HASH_BYTES = 2 * 1024**3
DUPLICATE_MAX_GROUPS = 200
LARGEST_KEYSET_BATCH = 512
LARGEST_MIN_BATCH = 64
LARGEST_MAX_STALLS = 8
LARGEST_MAX_SCAN_ROWS = 50_000
LARGE_FILE_INDEX_MIN_BYTES = 1 << 20
PARENT_BIG_INDEX_MIN_BYTES = 1 << 16
_FILE_PATH_EXPR = "CASE WHEN d.path='/' THEN '/'||f.basename ELSE d.path||'/'||f.basename END"
_SIMPLE_GLOB_EXT = re.compile(r"\*(\.[A-Za-z0-9]{1,12})")
DUPLICATE_NOTICE = "同卷同 SHA-256 若为 APFS 克隆副本，删除单份可能不释放物理空间。"
CLONE_WARNING = "APFS Clone 可能共享物理块，实际可释放空间可能低于逻辑大小。"


class StaleIndex(ValueError):
    """The caller should refresh or fall back to a live measurement."""


class _DuplicateBudgetExceeded(Exception):
    """Raised when duplicate hashing hits its wall-clock or byte cap. Its text is the coverage reason."""


# Why a result is not the whole answer. An empty reason is the only complete one.
QUERY_TIMEOUT = "query_timeout"    # SQLite was stopped after 45 ms, repeatedly where a retry is possible
ROW_SCAN_LIMIT = "row_scan_limit"  # LARGEST_MAX_SCAN_ROWS rows were read and more remain
INDEX_CHANGED = "index_changed"    # the indexer committed while the query was running
NOT_INDEXED = "not_indexed"        # the index does not know this folder, so "no files" proves nothing
NO_HISTORY = "no_history"          # fewer than two days of growth history, or none on a requested day
RESULT_LIMIT = "result_limit"      # hidden entries used up the page before it was full
UNREADABLE = "unreadable"          # the scan was not allowed to read everything below this folder
OTHER_VOLUMES = "other_volumes"    # disks mounted below this folder are not part of its size
TIME_LIMIT = "time_limit"          # a live measurement or the duplicate search ran out of time
HASH_LIMIT = "hash_limit"          # duplicate search read max_hash_bytes
GROUP_LIMIT = "group_limit"        # duplicate search found max_groups


def coverage(reason="", examined=0, scan_gen=0):
    """The envelope shared by every query: complete, reason, examined, scan_gen.

    complete means the items are exactly what was asked for. A full page of the N largest is
    complete, as N was the question. examined counts index rows read, not matches, so that
    "none of 8000 files matched" differs from "nothing was looked at".
    """
    return {"complete": not reason, "reason": reason, "examined": examined, "scan_gen": scan_gen}


class Covered(list):
    """Result rows that carry the coverage of their own query.

    A plain list to every existing caller. The facts travel with the result, so two threads
    never read each other's answer the way they could from one shared flag.
    """
    def __init__(self, items=(), reason="", examined=0, scan_gen=0):
        super().__init__(items)
        self.coverage = coverage(reason, examined, scan_gen)


def page_coverage(facts, full):
    """Coverage of a screened page. Hidden entries may use up what was fetched before the page is full."""
    reason = facts["reason"] or ("" if full else RESULT_LIMIT)
    return coverage(reason, facts["examined"], facts["scan_gen"])


def tree_coverage(node, examined, scan_gen):
    """Coverage of a measured folder. Sizes leave out what could not be read or was not entered."""
    reason = next((text for key, text in (("errors", UNREADABLE), ("truncated", TIME_LIMIT),
                                          ("skipped_mounts", OTHER_VOLUMES), ("partial", INDEX_CHANGED))
                   if node.get(key)), "")
    return coverage(reason, examined, scan_gen)


def _interrupted(exc):
    return isinstance(exc, sqlite3.OperationalError) and "interrupted" in str(exc)


def volume_root(path) -> str:
    """Mount point under /Volumes that holds this canonical path, or "/" for the system volume.

    Firmlinks make /Users look like a mount point of its own, so only /Volumes is considered.
    """
    path, base = os.fspath(path), os.fspath(VOLUMES) + "/"
    if not path.startswith(base) or path == base:
        return "/"
    mount = base + path[len(base):].split("/", 1)[0]
    if not os.path.ismount(mount):
        raise StaleIndex("外接卷未挂载")
    return mount


def volume_index_path(root, cache=None) -> Path:
    """Where the index of one volume is kept. The caller checks that the file is really about it."""
    cache = DEFAULT_DB.parent if cache is None else Path(cache)
    if root == "/":
        return cache / DEFAULT_DB.name
    return cache / f"disk_index_{hashlib.sha256(os.fsencode(root)).hexdigest()[:16]}.sqlite"


def canonical_path(path) -> str:
    """Resolve symlinks and macOS on-disk casing (F_GETPATH) to match mp_indexer."""
    expanded = os.path.abspath(os.path.expanduser(os.fspath(path)))
    real = os.path.realpath(expanded)
    try:
        fd = os.open(real, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0))
    except OSError:
        return real
    try:
        raw = fcntl.fcntl(fd, _F_GETPATH, b"\0" * 1024)
        out = raw.split(b"\0", 1)[0]
        if out:
            return os.fsdecode(out)
    except OSError:
        pass
    finally:
        os.close(fd)
    return real


def _extract_ext_filter(where: str, params) -> str | None:
    """Lowercase '.ext' prefilter for an explicit *.ext glob.

    A substring query such as ".app" also means paths inside Foo.app/, so it
    must never be narrowed to a suffix.
    """
    if not where or not params:
        return None
    if "GLOB" in where:
        candidate = params[-1]
        if isinstance(candidate, str):
            m = _SIMPLE_GLOB_EXT.fullmatch(candidate)
            if m:
                return m.group(1).lower()
    return None


def path_range(root):
    """Half-open byte range [root/, root0) of everything below a directory.

    '0' is the byte after '/', so a path index can seek straight to the subtree.
    LIKE would fold ASCII case, treat _ and % as wildcards and skip the index.
    """
    base = root.rstrip("/")
    return base + "/", base + "0"


class IndexQuery:
    """A read-only connection with no cursor held across I/O or hashing.

    Each read runs in its own implicit transaction. Detect concurrent commits
    across statements instead of pinning a WAL snapshot for the whole scan.
    """
    def __init__(self, db_path=DEFAULT_DB):
        path = Path(db_path).expanduser().absolute()
        self.db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.deadline = None
        try:
            with closing(self.db.cursor()) as cursor:
                cursor.execute("PRAGMA busy_timeout=3000")
                cursor.execute("PRAGMA query_only=ON")
                cursor.execute("PRAGMA trusted_schema=OFF")
                # A 2 MiB page cache and no mapping keep the scanner's footprint
                # flat however large the index grows.
                cursor.execute("PRAGMA cache_size=-2048")
                cursor.execute("PRAGMA mmap_size=0")
                tables = {
                    row[0] for row in cursor.execute(
                        "SELECT name FROM sqlite_master WHERE type='table'"
                    ).fetchall()
                }
                self._has_files = "files" in tables
                if self._has_files:
                    self._top_files_cols = frozenset(
                        row[1] for row in cursor.execute("PRAGMA table_info(files)").fetchall()
                    ) | {"path"}
                else:
                    self._top_files_cols = frozenset(
                        row[1] for row in cursor.execute("PRAGMA table_info(top_files)").fetchall()
                    )
        except sqlite3.Error:
            self.close()
            raise

    @contextmanager
    def snapshot(self):
        """One consistent page; no Spotlight/stat work until it has closed."""
        self.deadline = time.monotonic() + .045
        try:
            self.rows("BEGIN")
            yield
        finally:
            self.db.rollback()
            self.deadline = None

    def close(self):
        self.db.close()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()

    def rows(self, sql, params=()):
        # A busy wait for the writer before the first row holds no read lock.
        # Cancel expensive query plans rather than blocking WAL checkpoints.
        deadline = self.deadline or time.monotonic() + .045
        self.db.set_progress_handler(lambda: time.monotonic() >= deadline, 1000)
        try:
            with closing(self.db.cursor()) as cursor:
                return cursor.execute(sql, params).fetchall()
        finally:
            self.db.set_progress_handler(None, 0)

    def scan_gen(self):
        """Generation of this index, or 0 when it records none."""
        try:
            rows = self.rows("SELECT value FROM meta WHERE key='scan_gen'")
            return int(rows[0][0]) if rows else 0
        except (sqlite3.DatabaseError, TypeError, ValueError):
            return 0

    def _version(self):
        return self.rows("PRAGMA data_version")[0][0]

    def largest_files(self, columns, root, minimum, where, params, limit, *,
                      ext=None, max_scan_rows=LARGEST_MAX_SCAN_ROWS):
        """The items of largest_files_meta() as a list, which carries the rest as .coverage.

        A query stopped before it read a single row still raises, as it always has.
        """
        found = self.largest_files_meta(columns, root, minimum, where, params, limit,
                                        ext=ext, max_scan_rows=max_scan_rows)
        if found["reason"] == QUERY_TIMEOUT and not found["examined"]:
            raise sqlite3.OperationalError("interrupted")
        return Covered(found["items"], found["reason"], found["examined"], found["scan_gen"])

    def largest_files_meta(self, columns, root, minimum, where, params, limit, *,
                           ext=None, max_scan_rows=LARGEST_MAX_SCAN_ROWS):
        """Biggest files below root, as {items, complete, reason, examined, scan_gen}.

        A seek on the path range is immediate for a narrow subtree. Wide subtrees
        (such as '/' or '~') step through idx_top_files_logical_size in bounded
        keyset batches well under the 45 ms progress handler, with an explicit
        ext=? pushdown for simple extension filters and a row-scan circuit breaker.
        Both routes return the same plain dicts in the same order. When the breaker
        or the 45 ms limit ends the walk early, the largest matches found so far are
        returned with complete=False and the reason. Columns and where are internal constants.
        """
        root = canonical_path(root)
        version, scan_gen = self._version(), self.scan_gen()
        items, reason, examined = self._largest(columns, root, minimum, where, params, limit, ext, max_scan_rows)
        if not reason and version != self._version():
            reason = INDEX_CHANGED
        if not reason and not examined and not self._knows(root):
            reason = NOT_INDEXED
        return {"items": items, **coverage(reason, examined, scan_gen)}

    def _count(self, source, params, fallback=0):
        """Rows behind a finished query. Only reported, so a timeout falls back instead of failing."""
        try:
            return self.rows(f"SELECT COUNT(*) FROM {source}", params)[0][0]
        except sqlite3.OperationalError as exc:
            if not _interrupted(exc):
                raise
            return fallback

    def _knows(self, root):
        """Whether the folder itself is in the index. Only asked when no file was found below it."""
        try:
            return bool(self.rows("SELECT 1 FROM dirs WHERE path=?", (root,)))
        except sqlite3.OperationalError:
            return False

    def entry_bytes(self, path, is_dir):
        """Return measured physical/subtree bytes for a single indexed dir or file path, or None."""
        if is_dir:
            found = self.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (path,))
            return found[0][0] if found else None
        if self._has_files:
            parent = os.path.dirname(path) or "/"
            name = os.path.basename(path)
            found = self.rows(
                "SELECT f.physical_bytes FROM dirs d JOIN files f ON f.dir_id=d.dir_id"
                " WHERE d.path=? AND f.basename=?",
                (parent, name),
            )
            return found[0][0] if found else None
        found = self.rows("SELECT physical_bytes FROM top_files WHERE path=?", (path,))
        return found[0][0] if found else None

    def _largest(self, columns, root, minimum, where, params, limit, ext, max_scan_rows):
        """(items, reason, rows read) for largest_files_meta()."""
        if self._has_files:
            return self._largest_v2(columns, root, minimum, where, params, limit, ext, max_scan_rows)
        low, high = path_range(root)
        explicit_ext = ext.lower() if isinstance(ext, str) and ext else None
        ext_val = explicit_ext or _extract_ext_filter(where, params)
        # Filter on canonical path suffix in SQLite C code rather than trusting
        # top_files.ext (which may be stale/absent or mutated independently).
        fast_ext_sql = "AND substr(lower(path),-?)=?" if explicit_ext else ""
        fast_ext_params = (len(explicit_ext), explicit_ext) if explicit_ext else ()
        ext_sql = "AND substr(lower(path),-?)=?" if ext_val else ""
        ext_params = (len(ext_val), ext_val) if ext_val else ()

        has_dev_ino = "dev" in self._top_files_cols and "ino" in self._top_files_cols
        if low != "/":
            ties = "dev DESC, ino DESC, rowid DESC" if has_dev_ino else "rowid DESC"
            try:
                found = [dict(r) for r in self.rows(f"""
                    SELECT {columns} FROM top_files
                     WHERE +logical_bytes>=? AND path>=? AND path<? {fast_ext_sql} AND ({where})
                     ORDER BY +logical_bytes DESC, {ties} LIMIT ?
                """, (minimum, low, high, *fast_ext_params, *params, limit))]
                # The seek has just read this whole range, the count only reads its index again.
                return found, "", self._count("top_files WHERE path>=? AND path<?", (low, high), len(found))
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise

        col_names = [c.strip().split()[-1] for c in columns.split(",")]
        batch, stalls = LARGEST_KEYSET_BATCH, 0
        cursor = None
        scanned = 0
        found = []
        while len(found) < limit:
            size = min(batch, max_scan_rows - scanned)
            if size <= 0:
                return found, ROW_SCAN_LIMIT, scanned
            if has_dev_ino:
                key_select = "logical_bytes AS _lb, dev AS _dev, ino AS _ino, rowid AS _rid"
                key_order = "logical_bytes DESC, dev DESC, ino DESC, rowid DESC"
                key_cond = "" if cursor is None else "AND (logical_bytes, dev, ino, rowid) < (?, ?, ?, ?)"
            else:
                key_select = "logical_bytes AS _lb, rowid AS _rid"
                key_order = "logical_bytes DESC, rowid DESC"
                key_cond = "" if cursor is None else "AND (logical_bytes, rowid) < (?, ?)"
            sql = f"""
                SELECT {columns}, {key_select},
                       CASE WHEN path>=? AND path<? {ext_sql} AND ({where}) THEN 1 ELSE 0 END AS _hit
                  FROM top_files
                 WHERE logical_bytes>=? {key_cond}
                 ORDER BY {key_order}
                 LIMIT ?
            """
            qparams = (low, high, *ext_params, *params, minimum, *(cursor or ()), size)
            try:
                rows = self.rows(sql, qparams)
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                # The pages just read are cached by now, so the next and smaller step gets further.
                # A large index that nobody has used for a while needs several of them to start.
                stalls += 1
                if stalls >= LARGEST_MAX_STALLS:
                    return found, QUERY_TIMEOUT, scanned
                batch = max(LARGEST_MIN_BATCH, batch // 2)
                continue
            stalls = 0
            scanned += len(rows)
            for r in rows:
                if r["_hit"]:
                    found.append({k: r[k] for k in col_names})
                    if len(found) >= limit:
                        break
            if len(rows) < size:
                break
            last = rows[-1]
            cursor = ((last["_lb"], last["_dev"], last["_ino"], last["_rid"])
                      if has_dev_ino else (last["_lb"], last["_rid"]))
        return found, "", scanned

    def _largest_v2(self, columns, root, minimum, where, params, limit, ext, max_scan_rows):
        """Scheme B (`files(dir_id, basename)` WITHOUT ROWID) implementation of _largest()."""
        low, high = path_range(root)
        explicit_ext = ext.lower() if isinstance(ext, str) and ext else None
        ext_val = explicit_ext or _extract_ext_filter(where, params)
        fast_ext_sql = "AND substr(lower(path),-?)=?" if explicit_ext else ""
        fast_ext_params = (len(explicit_ext), explicit_ext) if explicit_ext else ()
        ext_sql = "AND substr(lower(path),-?)=?" if ext_val else ""
        ext_params = (len(ext_val), ext_val) if ext_val else ()
        col_names = [c.strip().split()[-1] for c in columns.split(",")]

        if low != "/":
            try:
                found = [dict(r) for r in self.rows(f"""
                    WITH sub_dirs AS (
                        SELECT dir_id, path FROM dirs WHERE path=?
                        UNION ALL
                        SELECT dir_id, path FROM dirs WHERE path>=? AND path<?
                    )
                    SELECT {columns}
                      FROM (
                          SELECT f.dir_id, f.basename, f.dev, f.ino,
                                 {_FILE_PATH_EXPR} AS path,
                                 f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner
                            FROM sub_dirs d
                            JOIN files f ON f.dir_id=d.dir_id
                      )
                     WHERE +logical_bytes>=? {fast_ext_sql} AND ({where})
                     ORDER BY +logical_bytes DESC, dev DESC, ino DESC, physical_bytes DESC, dir_id DESC, basename DESC
                     LIMIT ?
                """, (root, low, high, minimum, *fast_ext_params, *params, limit))]
                examined = self._count(
                    "(SELECT dir_id FROM dirs WHERE path=? UNION ALL SELECT dir_id FROM dirs WHERE path>=? AND path<?) sd"
                    " JOIN files f ON f.dir_id=sd.dir_id",
                    (root, low, high),
                    len(found),
                )
                return found, "", examined
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise

        # Phase A: Walk partial covering index idx_files_large (logical_bytes >= 1 MiB) descending.
        batch, stalls = LARGEST_KEYSET_BATCH, 0
        cursor = None
        scanned = 0
        found = []
        while len(found) < limit:
            size = min(batch, max_scan_rows - scanned)
            if size <= 0:
                return found, ROW_SCAN_LIMIT, scanned
            key_cond = ("" if cursor is None
                        else "AND (f.logical_bytes, f.dev, f.ino, f.physical_bytes, f.dir_id, f.basename) < (?, ?, ?, ?, ?, ?)")
            sql = f"""
                WITH batch AS (
                    SELECT f.dir_id, f.basename, f.dev, f.ino, f.physical_bytes, f.logical_bytes,
                           f.mtime, f.ext, f.nlink, f.is_owner,
                           {_FILE_PATH_EXPR} AS path
                      FROM files f
                      JOIN dirs d ON d.dir_id=f.dir_id
                     WHERE f.logical_bytes >= 1048576 AND f.logical_bytes >= ? {key_cond}
                     ORDER BY f.logical_bytes DESC, f.dev DESC, f.ino DESC, f.physical_bytes DESC,
                              f.dir_id DESC, f.basename DESC
                     LIMIT ?
                )
                SELECT {columns},
                       logical_bytes AS _lb, dev AS _dev, ino AS _ino, physical_bytes AS _pb,
                       dir_id AS _did, basename AS _bn,
                       CASE WHEN path>=? AND path<? {ext_sql} AND ({where}) THEN 1 ELSE 0 END AS _hit
                  FROM batch
            """
            qparams = (minimum, *(cursor or ()), size, low, high, *ext_params, *params)
            try:
                rows = self.rows(sql, qparams)
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                stalls += 1
                if stalls >= LARGEST_MAX_STALLS:
                    return found, QUERY_TIMEOUT, scanned
                batch = max(LARGEST_MIN_BATCH, batch // 2)
                continue
            stalls = 0
            scanned += len(rows)
            for r in rows:
                if r["_hit"]:
                    found.append({k: r[k] for k in col_names})
                    if len(found) >= limit:
                        break
            if len(rows) < size:
                break
            last = rows[-1]
            cursor = (last["_lb"], last["_dev"], last["_ino"], last["_pb"], last["_did"], last["_bn"])

        if len(found) >= limit or minimum >= LARGE_FILE_INDEX_MIN_BYTES:
            return found, "", scanned

        # Phase B: Small files (< 1 MiB) when wide query still needs results below the partial-index floor.
        need = limit - len(found)
        small_heap = []
        pk_cursor = None
        batch, stalls = LARGEST_KEYSET_BATCH, 0
        reason = ""
        while True:
            size = min(batch, max_scan_rows - scanned)
            if size <= 0:
                reason = ROW_SCAN_LIMIT
                break
            pk_cond = "" if pk_cursor is None else "WHERE (f.dir_id, f.basename) > (?, ?)"
            sql = f"""
                WITH batch AS (
                    SELECT f.dir_id, f.basename, f.dev, f.ino, f.physical_bytes, f.logical_bytes,
                           f.mtime, f.ext, f.nlink, f.is_owner,
                           {_FILE_PATH_EXPR} AS path
                      FROM files f
                      JOIN dirs d ON d.dir_id=f.dir_id
                     {pk_cond}
                     ORDER BY f.dir_id ASC, f.basename ASC
                     LIMIT ?
                )
                SELECT {columns},
                       logical_bytes AS _lb, dev AS _dev, ino AS _ino, physical_bytes AS _pb,
                       dir_id AS _did, basename AS _bn,
                       CASE WHEN logical_bytes >= ? AND logical_bytes < 1048576
                             AND path>=? AND path<? {ext_sql} AND ({where}) THEN 1 ELSE 0 END AS _hit
                  FROM batch
            """
            qparams = (*(pk_cursor or ()), size, minimum, low, high, *ext_params, *params)
            try:
                rows = self.rows(sql, qparams)
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                stalls += 1
                if stalls >= LARGEST_MAX_STALLS:
                    reason = QUERY_TIMEOUT
                    break
                batch = max(LARGEST_MIN_BATCH, batch // 2)
                continue
            stalls = 0
            scanned += len(rows)
            for r in rows:
                if r["_hit"]:
                    rank = (r["_lb"], r["_dev"], r["_ino"], r["_pb"], r["_did"], r["_bn"])
                    item = {k: r[k] for k in col_names}
                    if len(small_heap) < need:
                        heapq.heappush(small_heap, (rank, item))
                    elif rank > small_heap[0][0]:
                        heapq.heapreplace(small_heap, (rank, item))
            if len(rows) < size:
                break
            last = rows[-1]
            pk_cursor = (last["_did"], last["_bn"])

        small_heap.sort(key=lambda pair: pair[0], reverse=True)
        found.extend(item for _, item in small_heap)
        return found, reason, scanned

    def _walk_files_in_dir(self, dir_id, dpath, visit):
        """Iterate direct files of one directory in Scheme B, paginated under 45 ms."""
        prefix = "/" if dpath == "/" else dpath + "/"
        cursor = None
        size = 4096
        while True:
            try:
                if cursor is None:
                    rows = self.rows(
                        "SELECT basename FROM files WHERE dir_id=? ORDER BY basename LIMIT ?",
                        (dir_id, size),
                    )
                else:
                    rows = self.rows(
                        "SELECT basename FROM files WHERE dir_id=? AND basename>? ORDER BY basename LIMIT ?",
                        (dir_id, cursor, size),
                    )
            except sqlite3.OperationalError as exc:
                if "interrupted" not in str(exc) or size <= 64:
                    raise
                size //= 4
                continue
            for name, in rows:
                visit(prefix + name)
            if len(rows) < size:
                return
            cursor = rows[-1][0]

    def walk(self, table, root, visit):
        """Call visit(path) for everything below root, in byte order, from bounded seeks.

        A true result prunes that path's own subtree. Siblings such as "a-1" sort
        between "a" and "a/", so a pruned range is skipped only once it is reached.
        """
        if table in ("top_files", "files") and self._has_files:
            norm_root = root if root == "/" else root.rstrip("/")
            for row in self.rows("SELECT dir_id, path FROM dirs WHERE path=?", (norm_root,)):
                self._walk_files_in_dir(row["dir_id"], row["path"], visit)
            cursor, high = path_range(root)
            size = 1024
            while cursor < high:
                try:
                    dirs_batch = self.rows(
                        "SELECT dir_id, path FROM dirs WHERE path>=? AND path<? ORDER BY path LIMIT ?",
                        (cursor, high, size),
                    )
                except sqlite3.OperationalError as exc:
                    if "interrupted" not in str(exc) or size <= 64:
                        raise
                    size //= 4
                    continue
                for row in dirs_batch:
                    self._walk_files_in_dir(row["dir_id"], row["path"], visit)
                if len(dirs_batch) < size:
                    return
                cursor = dirs_batch[-1]["path"] + "\0"
            return
        cursor, high = path_range(root)
        size, pruned = 4096, {}
        while cursor < high:
            try:
                rows = self.rows(f"SELECT path FROM {table} WHERE path>=? AND path<? ORDER BY path LIMIT ?",
                                 (cursor, high, size))
            except sqlite3.OperationalError as exc:
                if "interrupted" not in str(exc) or size <= 64:
                    raise
                size //= 4
                continue
            resume = ""
            for path, in rows:
                if path < resume:
                    continue
                for start, end in list(pruned.items()):
                    if path >= end:
                        del pruned[start]
                    elif path >= start:
                        resume = end
                        break
                if path < resume:
                    continue
                if visit(path):
                    start, end = path_range(path)
                    pruned[start] = end
            if len(rows) < size:
                return
            cursor = max(rows[-1][0] + "\0", resume)

    def metadata(self):
        return {r["key"]: r["value"] for r in self.rows("SELECT key,value FROM meta")}

    def directory(self, path):
        path = canonical_path(path)
        rows = self.rows("SELECT * FROM dirs WHERE path=?", (path,))
        if not rows:
            raise StaleIndex(f"目录未收录于索引 {path}")
        return _mark_package(rows[0])

    def children(self, dir_id, limit, offset=0, minimum=0, owned=False):
        folders = self.rows(
            "SELECT * FROM dirs WHERE parent_id=? AND subtree_bytes>=? "
            "ORDER BY subtree_bytes DESC, dir_id LIMIT ? OFFSET ?", (dir_id, minimum, limit, offset))
        owner = "AND f.is_owner=1" if owned and self._has_files else ("AND is_owner=1" if owned else "")
        if self._has_files:
            big_hint = "AND f.physical_bytes>=65536" if minimum >= PARENT_BIG_INDEX_MIN_BYTES else ""
            files = self.rows(
                f"SELECT f.dev, f.ino, f.dir_id, {_FILE_PATH_EXPR} AS path,"
                f" f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner"
                f" FROM files f JOIN dirs d ON d.dir_id=f.dir_id"
                f" WHERE f.dir_id=? {big_hint} AND f.physical_bytes>=? {owner}"
                f" ORDER BY f.physical_bytes DESC, f.basename ASC LIMIT ? OFFSET ?",
                (dir_id, minimum, limit, offset))
        else:
            files = self.rows(
                f"SELECT * FROM top_files WHERE dir_id=? AND physical_bytes>=? {owner} "
                "ORDER BY physical_bytes DESC, path ASC LIMIT ? OFFSET ?", (dir_id, minimum, limit, offset))
        return [_mark_package(r) for r in folders], [_mark_package(r) for r in files]

    def _bands(self, table, column, minimum, where="1", params=()):
        """Keyset batches, never splitting equal keys (e.g. same-size files).

        All table names and expressions are internal constants. No query
        cursor remains open while the caller processes a batch.
        """
        while True:
            end = self.rows(f"""
                SELECT {column} FROM {table}
                 WHERE {where} AND {column}>=? ORDER BY {column} LIMIT 1 OFFSET 2047
            """, (*params, minimum))
            maximum = end[0][0] if end else (1 << 63) - 1
            yield minimum, maximum
            if not end or maximum == (1 << 63) - 1:
                return
            minimum = maximum + 1


def _mark_package(row):
    item = dict(row)
    parts = item["path"].casefold().split("/")
    item["is_package"] = bool(item.get("is_package") or any(p.endswith(_PACKAGE_SUFFIXES) for p in parts))
    return item


def spotlight_last_used(path, timeout=.4):
    try:
        result = subprocess.run(["/usr/bin/mdls", "-raw", "-name", "kMDItemLastUsedDate", os.fspath(path)],
                                capture_output=True, text=True, errors="replace", timeout=timeout)
        date = result.stdout.strip()
        if result.returncode == 0 and date and date != "(null)":
            return date
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def spotlight_large_files(path, limit=20, timeout=1.5):
    """Spotlight is a hint. Never add its results to index totals or actions."""
    root = os.path.realpath(path)
    deadline = time.monotonic() + timeout
    try:
        result = subprocess.run(["/usr/bin/mdfind", "-0", "-onlyin", root, "kMDItemFSSize > 500000000"],
                                capture_output=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return []
    if result.returncode:
        return []
    items = []
    for raw in result.stdout.split(b"\0"):
        if len(items) >= limit or time.monotonic() >= deadline:
            break
        candidate = os.fsdecode(raw)
        if not candidate or not path_is_same_or_inside(candidate, root) or os.path.realpath(candidate) != candidate:
            continue
        try:
            st = os.lstat(candidate)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and st.st_size > 500_000_000:
            remaining = max(.01, min(.4, deadline - time.monotonic()))
            items.append(_mark_package({"path": candidate, "logical_bytes": st.st_size,
                                        "last_used": spotlight_last_used(candidate, remaining)}))
    return items


def query_tree(path, db_path=DEFAULT_DB, *, limit=64, offset=0, spotlight=False):
    """Fetch one page each of immediate subdirectories and files at any depth."""
    if not 1 <= limit <= 500 or offset < 0:
        raise ValueError("分页范围无效")
    with IndexQuery(db_path) as index, index.snapshot():
        data = index.directory(path)
        data["children"], data["top_files"] = index.children(data["dir_id"], limit, offset)
    if spotlight:
        data["last_used"] = spotlight_last_used(data["path"])
        data["spotlight_files"] = spotlight_large_files(data["path"], min(limit, 20))
    return data


def inspect_growth_diff(db_path=DEFAULT_DB, from_day=None, to_day=None, *, partial=False):
    """Largest 20 independent growth events from two sparse Beijing day buckets.

    The list carries .coverage. An index updated meanwhile raises StaleIndex. A step stopped
    by the 45 ms limit raises as well, unless partial asks for the rest with the reason set.
    """
    with IndexQuery(db_path) as index:
        version, scan_gen = index._version(), index.scan_gen()
        if to_day is None:
            to_day = index.rows("SELECT MAX(day_bucket) FROM dir_history")[0][0]
        if to_day is None:
            return Covered((), NO_HISTORY, 0, scan_gen)
        if from_day is None:
            from_day = index.rows("SELECT MIN(day_bucket) FROM dir_history WHERE day_bucket<?", (to_day,))[0][0]
        if from_day is None:
            return Covered((), NO_HISTORY, 0, scan_gen)
        if to_day <= from_day:
            raise ValueError("结束日期须晚于开始日期")
        # Without a single row on one of the days every folder would look new, or none would.
        reason = "" if all(index.rows("SELECT 1 FROM dir_history WHERE day_bucket=? LIMIT 1", (day,))
                           for day in (from_day, to_day)) else NO_HISTORY
        # Match by ID, not the current name. Filter ancestors before LIMIT so
        # a deep path cannot push its own interesting leaf out of the top 20.
        sql = """
            WITH growth AS (
                SELECT d.dir_id, d.path, c.subtree_bytes, COALESCE(p.subtree_bytes,0) AS previous_bytes,
                       c.subtree_bytes - COALESCE(p.subtree_bytes,0) AS delta
                  FROM dir_history c
                  LEFT JOIN dir_history p ON p.dir_id=c.dir_id AND p.day_bucket=:old
                  JOIN dirs d ON d.dir_id=c.dir_id
                 WHERE c.day_bucket=:new
                   AND c.dir_id BETWEEN :low AND :high
                   AND c.subtree_bytes - COALESCE(p.subtree_bytes,0) >= :threshold
            )
            SELECT * FROM growth g
             WHERE COALESCE((
                 SELECT SUM(ch.subtree_bytes - COALESCE(prev.subtree_bytes,0))
                   FROM dirs child
                   CROSS JOIN dir_history ch ON ch.dir_id=child.dir_id AND ch.day_bucket=:new
                   LEFT JOIN dir_history prev ON prev.dir_id=child.dir_id AND prev.day_bucket=:old
                  WHERE child.parent_id=g.dir_id
             ),0) * 10 < g.delta * 9
             ORDER BY delta DESC, dir_id LIMIT 20
        """
        rows, examined = [], 0
        try:
            for low, high in index._bands("dir_history", "dir_id", 0, "day_bucket=?", (to_day,)):
                span = (to_day, low, high)
                try:
                    rows.extend(index.rows(sql, {"old": from_day, "new": to_day, "threshold": GROWTH_THRESHOLD,
                                                 "low": low, "high": high}))
                except sqlite3.OperationalError as exc:
                    if not partial or not _interrupted(exc):
                        raise
                    reason = QUERY_TIMEOUT
                    continue
                examined += index._count("dir_history WHERE day_bucket=? AND dir_id BETWEEN ? AND ?", span)
                rows = sorted(rows, key=lambda r: (-r["delta"], r["dir_id"]))[:20]
        except sqlite3.OperationalError as exc:
            if not partial or not _interrupted(exc):
                raise
            reason = QUERY_TIMEOUT
        if version != index._version():
            raise StaleIndex("查询期间索引已更新")
        return Covered((dict(row) for row in rows), reason, examined, scan_gen)


def _is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS) or st.st_blocks == 0


def _hash_file(item, sample, *, _deadline=None, _budget=None):
    """Exclude dataless placeholders, stale, replaced and changing files from duplicate evidence."""
    st_pre = os.lstat(item["path"])
    if (not stat.S_ISREG(st_pre.st_mode) or _is_dataless(st_pre)
            or st_pre.st_dev != item["dev"] or st_pre.st_ino != item["ino"]
            or st_pre.st_size != item["logical_bytes"] or int(st_pre.st_mtime) != item["mtime"]):
        return None

    def opener(path, flags):
        return os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK)

    def charge(n: int) -> None:
        if _budget is not None:
            _budget[0] += n
            if _budget[0] > _budget[1]:
                raise _DuplicateBudgetExceeded(HASH_LIMIT)
        if _deadline is not None and time.monotonic() >= _deadline:
            raise _DuplicateBudgetExceeded(TIME_LIMIT)

    with open(item["path"], "rb", opener=opener) as source:
        fd = source.fileno()
        try:
            # Gigabytes read once must not push the user's own files out of the page cache.
            fcntl.fcntl(fd, _F_NOCACHE, 1)
        except OSError:
            pass  # Not every file system knows it. The hash is the same either way.
        st = os.fstat(fd)
        if (not stat.S_ISREG(st.st_mode) or _is_dataless(st)
                or st.st_dev != item["dev"] or st.st_ino != item["ino"]
                or st.st_size != item["logical_bytes"] or int(st.st_mtime) != item["mtime"]):
            return None
        digest = hashlib.sha256()
        if sample:
            chunk = source.read(SAMPLE_BYTES)
            charge(len(chunk))
            digest.update(chunk)
            if st.st_size > SAMPLE_BYTES:
                source.seek(-SAMPLE_BYTES, os.SEEK_END)
                tail = source.read(SAMPLE_BYTES)
                charge(len(tail))
                digest.update(tail)
        else:
            for block in iter(lambda: source.read(1 << 20), b""):
                charge(len(block))
                digest.update(block)
        if file_identity(st) != file_identity(os.fstat(fd)) or file_identity(st) != file_identity(os.lstat(item["path"])):
            return None
        return digest.hexdigest()


def _duplicate_candidates(index, min_bytes, deadline):
    """(groups of same-sized files, biggest first, reason, index rows read) from the index alone.

    One slow step is skipped with the reason set. It neither fails the search nor hides the rest.
    """
    sizes, groups, examined, reason = [], [], 0, ""
    version = index._version()
    if index._has_files:
        try:
            # Small-size band (< 1 MiB) only when explicitly requested below partial-index floor.
            if min_bytes < LARGE_FILE_INDEX_MIN_BYTES:
                if time.monotonic() >= deadline:
                    reason = reason or TIME_LIMIT
                else:
                    try:
                        sizes.extend(r[0] for r in index.rows("""
                            SELECT logical_bytes FROM files
                             WHERE logical_bytes >= ? AND logical_bytes < 1048576 AND physical_bytes > 0
                             GROUP BY logical_bytes
                            HAVING COUNT(DISTINCT (dev || ':' || ino)) > 1
                             ORDER BY logical_bytes ASC
                        """, (min_bytes,)))
                        examined += index._count(
                            "files WHERE logical_bytes >= ? AND logical_bytes < 1048576", (min_bytes,)
                        )
                    except sqlite3.OperationalError as exc:
                        if not _interrupted(exc):
                            raise
                        reason = QUERY_TIMEOUT
            large_min = max(min_bytes, LARGE_FILE_INDEX_MIN_BYTES)
            for low, high in index._bands("files", "logical_bytes", large_min, "logical_bytes >= 1048576"):
                if time.monotonic() >= deadline:
                    reason = reason or TIME_LIMIT
                    break
                try:
                    sizes.extend(r[0] for r in index.rows("""
                        SELECT logical_bytes FROM files
                         WHERE logical_bytes >= 1048576 AND logical_bytes BETWEEN ? AND ? AND physical_bytes > 0
                         GROUP BY logical_bytes
                        HAVING COUNT(DISTINCT (dev || ':' || ino)) > 1
                    """, (low, high)))
                except sqlite3.OperationalError as exc:
                    if not _interrupted(exc):
                        raise
                    reason = QUERY_TIMEOUT
                    continue
                examined += index._count(
                    "files WHERE logical_bytes >= 1048576 AND logical_bytes BETWEEN ? AND ?", (low, high)
                )
        except sqlite3.OperationalError as exc:
            if not _interrupted(exc):
                raise
            reason = QUERY_TIMEOUT
        for size in reversed(sizes):
            if time.monotonic() >= deadline:
                reason = reason or TIME_LIMIT
                break
            large_clause = "f.logical_bytes >= 1048576 AND " if size >= LARGE_FILE_INDEX_MIN_BYTES else ""
            try:
                members = index.rows(f"""
                    SELECT f.dev, f.ino, f.logical_bytes, f.mtime,
                           MIN({_FILE_PATH_EXPR}) AS path
                      FROM files f
                      JOIN dirs d ON d.dir_id=f.dir_id
                     WHERE {large_clause}f.logical_bytes=? AND f.physical_bytes > 0
                     GROUP BY f.dev, f.ino
                """, (size,))
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                reason = QUERY_TIMEOUT
                continue
            if len(members) > 1:
                groups.append([dict(r) for r in members])
        if version != index._version():
            reason = reason or INDEX_CHANGED
        return groups, reason, examined
    try:
        for low, high in index._bands("top_files", "logical_bytes", min_bytes):
            if time.monotonic() >= deadline:
                reason = reason or TIME_LIMIT
                break
            try:
                sizes.extend(r[0] for r in index.rows("""
                    SELECT logical_bytes FROM top_files
                     WHERE logical_bytes BETWEEN ? AND ? AND physical_bytes > 0
                     GROUP BY logical_bytes
                    HAVING COUNT(DISTINCT (dev || ':' || ino)) > 1
                """, (low, high)))
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                reason = QUERY_TIMEOUT
                continue
            examined += index._count("top_files WHERE logical_bytes BETWEEN ? AND ?", (low, high))
    except sqlite3.OperationalError as exc:
        if not _interrupted(exc):
            raise
        reason = QUERY_TIMEOUT
    for size in reversed(sizes):
        if time.monotonic() >= deadline:
            reason = reason or TIME_LIMIT
            break
        # Avoid hashing other names of the same inode, including mixed
        # hard-link/duplicate groups.
        try:
            members = index.rows("""
                SELECT dev,ino,logical_bytes,mtime,MIN(path) AS path
                  FROM top_files WHERE logical_bytes=? AND physical_bytes > 0 GROUP BY dev,ino
            """, (size,))
        except sqlite3.OperationalError as exc:
            if not _interrupted(exc):
                raise
            reason = QUERY_TIMEOUT
            continue
        if len(members) > 1:
            groups.append([dict(r) for r in members])
    if version != index._version():
        reason = reason or INDEX_CHANGED
    return groups, reason, examined


def find_duplicate_files(db_path=DEFAULT_DB, min_bytes=1 << 20, *,
                         max_seconds=DUPLICATE_MAX_SECONDS,
                         max_hash_bytes=DUPLICATE_MAX_HASH_BYTES,
                         max_groups=DUPLICATE_MAX_GROUPS):
    """Verified groups, one representative path per physical inode. The list carries .coverage.

    Every reported group is proven by hashing live files, so an index that was slow or changed
    meanwhile makes the list incomplete, never wrong. Files that are gone, changed, unreadable
    or not downloaded are no evidence and are left out. max_seconds covers the index as well.

    last_truncated only repeats the latest call for older readers. Use .coverage instead, it
    belongs to this result whatever other threads do.
    """
    if min_bytes < 1:
        raise ValueError("最小文件大小须大于零")
    deadline = time.monotonic() + max_seconds
    with IndexQuery(db_path) as index:
        scan_gen = index.scan_gen()
        groups, reason, examined = _duplicate_candidates(index, min_bytes, deadline)
    # No read transaction remains while touching potentially large files.
    verified = []
    budget = [0, max_hash_bytes]

    def check_budget():
        if time.monotonic() >= deadline:
            raise _DuplicateBudgetExceeded(TIME_LIMIT)
        if budget[0] >= budget[1]:
            raise _DuplicateBudgetExceeded(HASH_LIMIT)

    try:
        for members in groups:
            if len(verified) >= max_groups:
                raise _DuplicateBudgetExceeded(GROUP_LIMIT)
            samples = {}
            hashes = {}
            for source_groups, target, sample in (([members], samples, True), (samples.values(), hashes, False)):
                for candidates in source_groups:
                    if len(candidates) < 2:
                        continue
                    for item in candidates:
                        check_budget()
                        try:
                            key = _hash_file(item, sample, _deadline=deadline, _budget=budget)
                        except OSError:
                            continue
                        if key:
                            target.setdefault(key, []).append(item)
            for digest, files in hashes.items():
                if len(files) > 1:
                    if len(verified) >= max_groups:
                        raise _DuplicateBudgetExceeded(GROUP_LIMIT)
                    verified.append({"sha256": digest, "logical_bytes": files[0]["logical_bytes"],
                                     "files": files, "clone_warning": CLONE_WARNING})
    except _DuplicateBudgetExceeded as exc:
        reason = reason or str(exc)
    find_duplicate_files.last_truncated = bool(reason)
    return Covered(verified, reason, examined, scan_gen)


find_duplicate_files.last_truncated = False


def _ssv_classifier():
    """Return a predicate is_ssv(path) when '/' is a sealed SSV distinct from /System/Volumes/Data."""
    try:
        ssv_st = os.stat("/")
        data_st = os.stat("/System/Volumes/Data")
    except OSError:
        return None
    if ssv_st.st_dev != data_st.st_dev:
        ssv_dev = ssv_st.st_dev

        def _by_dev(path: str) -> bool:
            try:
                return os.stat(path).st_dev == ssv_dev
            except OSError:
                return False

        return _by_dev
    try:
        ssv_vfs = os.statvfs("/")
        data_vfs = os.statvfs("/System/Volumes/Data")
    except OSError:
        return None
    ssv_ro = bool(ssv_vfs.f_flag & os.ST_RDONLY)
    data_ro = bool(data_vfs.f_flag & os.ST_RDONLY)
    if ssv_vfs.f_fsid != data_vfs.f_fsid or (ssv_ro and not data_ro):
        ssv_fsid = ssv_vfs.f_fsid

        def _by_vfs(path: str) -> bool:
            try:
                vfs = os.statvfs(path)
                return vfs.f_fsid == ssv_fsid and bool(vfs.f_flag & os.ST_RDONLY)
            except OSError:
                return False

        return _by_vfs
    return None


def _data_firmlinks(is_ssv) -> list[str]:
    """Read OS firmlinks and return those currently backed by the Data volume."""
    links: list[str] = []
    try:
        with open("/usr/share/firmlinks", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                target = line.split("\t", 1)[0].strip()
                if target.startswith("/") and target != "/" and not is_ssv(target):
                    links.append(target)
    except OSError:
        return []
    links.sort(key=len)
    outer: list[str] = []
    for p in links:
        if not any(path_is_same_or_inside(p, existing) for existing in outer):
            outer.append(p)
    return outer


def _live_row(row, now, *, tolerate_file_drift=False):
    """An index row is evidence of size, never authority for a file action."""
    path = row["path"]
    directory = "subtree_bytes" in row
    try:
        st = os.lstat(path)
    except OSError:
        if tolerate_file_drift and not directory:
            return None
        raise
    drifted = False
    if directory:
        if (st.st_dev, st.st_ino) != (row["dev"], row["ino"]) or not stat.S_ISDIR(st.st_mode):
            raise StaleIndex("文件标识发生变化")
        size = row["subtree_bytes"]
        newest = row["newest_mtime"]
        oldest = row["oldest_mtime"]
    else:
        if not stat.S_ISREG(st.st_mode):
            if tolerate_file_drift:
                return None
            raise StaleIndex("文件标识发生变化")
        if ((st.st_dev, st.st_ino) != (row["dev"], row["ino"])
                or st.st_size != row["logical_bytes"] or int(st.st_mtime) != row["mtime"]
                or st.st_nlink != row["nlink"]):
            if not tolerate_file_drift:
                raise StaleIndex("文件大小、时间或链接数发生变化")
            drifted = True
            size = st.st_blocks * 512
            newest = oldest = st.st_mtime
        else:
            size = row["physical_bytes"]
            newest = oldest = row["mtime"]
    out = {
        "name": os.path.basename(path), "path": path, "is_dir": directory,
        "identity": file_identity(st), "is_package": row["is_package"],
        "physical_bytes": size, "size_human": fmt_bytes(size),
        "file_count": row.get("subtree_files", 1), "dir_count": row.get("subtree_dirs", 0),
        "errors": row.get("errors", 0), "skipped_mounts": row.get("skipped_mounts", 0),
        "shared_links": int(not directory and st.st_nlink > 1),
        "newest_age_days": _age(now, newest),
        "oldest_age_days": _age(now, oldest),
    }
    if drifted:
        out["partial"] = True
    return out


def _rank(row):
    return row["subtree_bytes"] if "subtree_bytes" in row else row["physical_bytes"], row["path"]


def _top(index, node, limit, minimum, expand=()):
    # Only folders explicitly requested for expansion can displace a result.
    folders, files = index.children(node["dir_id"], limit + len(expand), minimum=minimum, owned=True)
    if any(os.path.dirname(f["path"]) != node["path"] or os.path.normpath(f["path"]) != f["path"]
           or f["path"] == node["path"] for f in folders + files):
        raise StaleIndex("子项不属于索引目录")
    expanded = [f for f in folders if f["path"] in expand]
    ranked = [f for f in folders if f["path"] not in expand] + files
    ranked.sort(key=_rank, reverse=True)
    file_table = "files" if index._has_files else "top_files"
    count = index.rows(f"""
        SELECT (SELECT COUNT(*) FROM dirs WHERE parent_id=? AND subtree_bytes>=?)
             + (SELECT COUNT(*) FROM {file_table} WHERE dir_id=? AND is_owner=1 AND physical_bytes>=?)
    """, (node["dir_id"], minimum, node["dir_id"], minimum))[0][0]
    return ranked[:limit], count - len(expanded), expanded


def indexed_subtree(path, limit, minimum, db_path=DEFAULT_DB, *, max_age=MAX_AGE):
    """Serve a standalone Agent probe without a fresh traversal or a write."""
    now = time.time()
    target = canonical_path(path)
    with IndexQuery(db_path) as index:
        version = index.rows("PRAGMA data_version")[0][0]
        meta = index.metadata()
        if (not path_is_same_or_inside(target, meta["root_path"]) or int(meta["scan_gen"]) < 1
                or not 0 <= now - float(meta["updated_at"]) <= max_age):
            raise StaleIndex("子树索引已过期")
        node = index.directory(target)
        snapshot = _live_row(node, now)
        children, hits, _ = _top(index, node, limit, minimum)
        snapshot["scan_gen"] = int(meta["scan_gen"])
        snapshot["_children"] = [_live_row(row, now) for row in children]
        snapshot["_hits"] = hits
        if version != index.rows("PRAGMA data_version")[0][0]:
            raise StaleIndex("查询期间索引已更新")
        return snapshot


def _examples_v2_single_dir(index, dir_id, dpath, totals, largest):
    """Chunk a single huge directory by basename keyset when a whole-dir scan exceeds 45 ms."""
    prefix = "/" if dpath == "/" else dpath + "/"
    cursor = None
    step = 2048
    while True:
        try:
            if cursor is None:
                rows = index.rows(
                    "SELECT basename, ext, physical_bytes, mtime, is_owner FROM files"
                    " WHERE dir_id=? ORDER BY basename LIMIT ?",
                    (dir_id, step),
                )
            else:
                rows = index.rows(
                    "SELECT basename, ext, physical_bytes, mtime, is_owner FROM files"
                    " WHERE dir_id=? AND basename>? ORDER BY basename LIMIT ?",
                    (dir_id, cursor, step),
                )
        except sqlite3.OperationalError as exc:
            if "interrupted" not in str(exc) or step <= 64:
                raise
            step //= 4
            continue
        for r in rows:
            if r["is_owner"] == 1 and r["physical_bytes"] >= 1024:
                totals[r["ext"]] += r["physical_bytes"]
                if r["physical_bytes"] >= 5000000:
                    largest.append({
                        "path": prefix + r["basename"],
                        "ext": r["ext"],
                        "physical_bytes": r["physical_bytes"],
                        "mtime": r["mtime"],
                    })
        if largest:
            largest[:] = heapq.nlargest(3, largest, key=lambda r: r["physical_bytes"])
        if len(rows) < step:
            return
        cursor = rows[-1]["basename"]


def _examples(index, directory):
    """Aggregate the entire subtree, including deeply nested large files.

    Scan bounded ranges of the unique path index. A path component starts
    with '/' (U+002F), so '< base + 0' excludes siblings even for names
    containing SQL wildcards. No read transaction spans two pages.
    """
    base = directory.rstrip("/")
    lower, end = base + "/", base + "0"
    totals = Counter()
    largest = []
    if index._has_files:
        norm_dir = "/" if not base else base
        # Process the directory itself first, then bounded batches of descendant dirs.
        self_rows = index.rows("SELECT dir_id, path FROM dirs WHERE path=?", (norm_dir,))
        if self_rows:
            d0 = self_rows[0]
            try:
                rows = index.rows(f"""
                    WITH sub_files AS MATERIALIZED (
                        SELECT {_FILE_PATH_EXPR} AS path, f.ext, f.physical_bytes, f.mtime
                          FROM dirs d JOIN files f ON f.dir_id=d.dir_id
                         WHERE d.dir_id=? AND f.is_owner=1 AND f.physical_bytes>=1024
                    )
                    SELECT NULL AS path, ext, SUM(physical_bytes) AS physical_bytes, NULL AS mtime
                      FROM sub_files GROUP BY ext
                    UNION ALL
                    SELECT * FROM (
                        SELECT path, ext, physical_bytes, mtime FROM sub_files WHERE physical_bytes>=5000000
                         ORDER BY physical_bytes DESC LIMIT 3
                    )
                """, (d0["dir_id"],))
                for row in rows:
                    if row["path"] is not None:
                        largest.append(dict(row))
                    else:
                        totals[row["ext"]] += row["physical_bytes"]
                largest = heapq.nlargest(3, largest, key=lambda r: r["physical_bytes"])
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                _examples_v2_single_dir(index, d0["dir_id"], d0["path"], totals, largest)
        step = 256
        while lower < end:
            try:
                boundary = index.rows(
                    "SELECT path FROM dirs WHERE path>=? AND path<? ORDER BY path LIMIT 1 OFFSET ?",
                    (lower, end, step),
                )
                upper = boundary[0][0] if boundary else end
                rows = index.rows(f"""
                    WITH sub_files AS MATERIALIZED (
                        SELECT {_FILE_PATH_EXPR} AS path, f.ext, f.physical_bytes, f.mtime
                          FROM dirs d JOIN files f ON f.dir_id=d.dir_id
                         WHERE d.path>=? AND d.path<? AND f.is_owner=1 AND f.physical_bytes>=1024
                    )
                    SELECT NULL AS path, ext, SUM(physical_bytes) AS physical_bytes, NULL AS mtime
                      FROM sub_files GROUP BY ext
                    UNION ALL
                    SELECT * FROM (
                        SELECT path, ext, physical_bytes, mtime FROM sub_files WHERE physical_bytes>=5000000
                         ORDER BY physical_bytes DESC LIMIT 3
                    )
                """, (lower, upper))
            except sqlite3.OperationalError as exc:
                if not _interrupted(exc):
                    raise
                if step > 1:
                    step = max(1, step // 4)
                    continue
                single = index.rows(
                    "SELECT dir_id, path FROM dirs WHERE path>=? AND path<? ORDER BY path LIMIT 1",
                    (lower, end),
                )
                if not single:
                    break
                _examples_v2_single_dir(index, single[0]["dir_id"], single[0]["path"], totals, largest)
                lower = single[0]["path"] + "\0"
                continue
            for row in rows:
                if row["path"] is not None:
                    largest.append(dict(row))
                else:
                    totals[row["ext"]] += row["physical_bytes"]
            largest = heapq.nlargest(3, largest, key=lambda r: r["physical_bytes"])
            lower = upper
        return largest, [{"ext": ext, "bytes": size} for ext, size in totals.most_common(4)]
    step = 2048
    while lower < end:
        try:
            boundary = index.rows("""
                SELECT path FROM top_files WHERE path>=? AND path<? ORDER BY path LIMIT 1 OFFSET ?
            """, (lower, end, step))
            upper = boundary[0][0] if boundary else end
            rows = index.rows("""
                WITH files AS MATERIALIZED (
                    SELECT path,ext,physical_bytes,mtime FROM top_files
                     WHERE path>=? AND path<? AND is_owner=1 AND physical_bytes>=1024
                )
                SELECT NULL AS path,ext,SUM(physical_bytes) AS physical_bytes,NULL AS mtime
                  FROM files GROUP BY ext
                UNION ALL
                SELECT * FROM (
                    SELECT path,ext,physical_bytes,mtime FROM files WHERE physical_bytes>=5000000
                     ORDER BY physical_bytes DESC LIMIT 3
                )
            """, (lower, upper))
        except sqlite3.OperationalError as exc:
            if "interrupted" not in str(exc) or step <= 64:
                raise
            step //= 4
            continue
        for row in rows:
            if row["path"] is not None:
                largest.append(row)
            else:
                totals[row["ext"]] += row["physical_bytes"]
        largest = heapq.nlargest(3, largest, key=lambda r: r["physical_bytes"])
        lower = upper
    return largest, [{"ext": ext, "bytes": size} for ext, size in totals.most_common(4)]


def _summary(index, row, now, *, tolerate_file_drift=False):
    result = _live_row(row, now, tolerate_file_drift=tolerate_file_drift)
    if result is None:
        return None
    if result["is_dir"]:
        top, hits, _ = _top(index, row, PROBE_LIMIT, PROBE_MIN)
        kids = []
        for ch in top:
            live_ch = _live_row(ch, now, tolerate_file_drift=tolerate_file_drift)
            if live_ch is not None:
                kids.append(live_ch)
        result["_children"] = kids
        result["_hits"] = hits
        largest, extensions = _examples(index, row["path"])
    else:
        largest = [row]
        extensions = [{"ext": row["ext"], "bytes": result["physical_bytes"]}]
    result["top_extensions"] = [f"{r['ext'] or '(无后缀)'} ({fmt_bytes(r['bytes'])})" for r in extensions]
    result["largest_files"] = [
        {"name": os.path.relpath(f["path"], row["path"]) if result["is_dir"] else result["name"],
         "bytes": f["physical_bytes"] if result["is_dir"] else result["physical_bytes"],
         "human": fmt_bytes(f["physical_bytes"] if result["is_dir"] else result["physical_bytes"]),
         "age_days": _age(now, f["mtime"]) if result["is_dir"] else result["newest_age_days"]}
        for f in largest
    ]
    return result


def indexed_inventory(db_path, root, target, limit, min_bytes, expand=(), max_age=MAX_AGE):
    """Project the native rollup into the scanner's existing review format."""
    now = time.time()
    root = canonical_path(root)
    target = canonical_path(target)
    with IndexQuery(db_path) as index:
        version = index.rows("PRAGMA data_version")[0][0]
        meta = index.metadata()
        if (meta.get("root_path") != root or not path_is_same_or_inside(target, root)
                or int(meta["scan_gen"]) < 1 or not 0 <= now - float(meta["updated_at"]) <= max_age):
            raise StaleIndex("索引与目标卷不匹配或已过期")
        parent = index.directory(target)
        _live_row(parent, now)
        measured_bytes = parent["subtree_bytes"]
        todo = []
        top = []
        nonempty = 0
        trash_bytes = 0
        trash = os.path.expanduser("~/.Trash")

        is_ssv = _ssv_classifier() if root == "/" and target == "/" else None
        if is_ssv is not None:
            # Exclude read-only SSV entries so measured_bytes/selected do not
            # double-count SSV alongside APFS system_vm_bytes, while preserving
            # Data-volume firmlinks (such as /Users, /Library, /System/Library/AssetsV2).
            firmlinks = _data_firmlinks(is_ssv)
            root_dirs = [_mark_package(r) for r in index.rows(
                "SELECT * FROM dirs WHERE parent_id=? AND subtree_bytes>=1 ORDER BY subtree_bytes DESC, dir_id",
                (parent["dir_id"],))]
            if index._has_files:
                root_files = [_mark_package(r) for r in index.rows(
                    f"SELECT f.dev, f.ino, f.dir_id, {_FILE_PATH_EXPR} AS path,"
                    " f.physical_bytes, f.logical_bytes, f.mtime, f.ext, f.nlink, f.is_owner"
                    " FROM files f JOIN dirs d ON d.dir_id=f.dir_id"
                    " WHERE f.dir_id=? AND f.is_owner=1 AND f.physical_bytes>=1"
                    " ORDER BY f.physical_bytes DESC, f.basename ASC",
                    (parent["dir_id"],))]
            else:
                root_files = [_mark_package(r) for r in index.rows(
                    "SELECT * FROM top_files WHERE dir_id=? AND is_owner=1 AND physical_bytes>=1 "
                    "ORDER BY physical_bytes DESC, path ASC",
                    (parent["dir_id"],))]
            for f in root_files:
                if is_ssv(f["path"]):
                    measured_bytes = max(0, measured_bytes - f["physical_bytes"])
                else:
                    top.append(f)
                    nonempty += 1
            for d in root_dirs:
                if is_ssv(d["path"]):
                    fl_bytes = 0
                    for fl in firmlinks:
                        if fl != d["path"] and path_is_same_or_inside(fl, d["path"]):
                            fl_rows = index.rows("SELECT * FROM dirs WHERE path=? AND subtree_bytes>=1", (fl,))
                            if fl_rows:
                                fl_row = _mark_package(fl_rows[0])
                                fl_bytes += fl_row["subtree_bytes"]
                                if fl_row["path"] in expand:
                                    todo.append(fl_row)
                                else:
                                    top.append(fl_row)
                                    nonempty += 1
                    ssv_only = max(0, d["subtree_bytes"] - fl_bytes)
                    measured_bytes = max(0, measured_bytes - ssv_only)
                else:
                    if d["path"] in expand:
                        todo.append(d)
                    else:
                        top.append(d)
                        nonempty += 1
        else:
            todo.append(parent)

        while todo:
            node = todo.pop()
            batch, count, expanded = _top(index, node, limit, 1, expand)
            nonempty += count
            todo.extend(expanded)
            if node["path"] == os.path.dirname(trash):
                found = index.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (trash,))
                trash_bytes = found[0][0] if found else 0
            top.extend(batch)
        ordered = heapq.nlargest(limit, top, key=_rank)
        visible = [f for f in ordered if _rank(f)[0] >= min_bytes] or ordered[:15]
        selected = []
        for f in visible:
            item = _summary(index, f, now, tolerate_file_drift=True)
            if item is not None:
                selected.append(item)
        if version != index.rows("PRAGMA data_version")[0][0]:
            raise StaleIndex("查询期间索引已更新")
        errors = parent["errors"]
        skipped = parent["skipped_mounts"]
        if root == "/" and target == "/":
            expected_skipped = parent["self_skipped"] + sum(
                r["skipped_mounts"]
                for r in index.rows("SELECT skipped_mounts FROM dirs WHERE path IN ('/Volumes', '/System/Volumes')")
            )
            unexpected_skipped = max(0, skipped - expected_skipped)
            root_partial = bool(errors or unexpected_skipped)
        else:
            root_partial = bool(errors or skipped)
        unreadable = [r["path"] for r in selected if r["errors"]]
        coverage = dict(source="disk_index", scan_gen=int(meta["scan_gen"]), candidates=nonempty,
                        attempted=nonempty, completed=nonempty - sum(bool(r["errors"] or r["skipped_mounts"])
                                                                   for r in selected),
                        errors=errors, skipped_mounts=skipped, skipped_special=0, skipped_clones=0,
                        truncated=0, not_started=0, retried_batches=0, duplicate_link_bytes=0,
                        measured_bytes=measured_bytes, partial=root_partial,
                        nonempty=nonempty, trash_bytes=trash_bytes)
        return selected, coverage, unreadable
