"""Single pass disk inventory. Only per-scan data crosses the worker boundary."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import concurrent.futures as futures
import heapq
import multiprocessing
import os
import stat
import threading
import time
from collections import defaultdict
from typing import Any

from apfs_ledger import fmt_bytes

PROBE_MIN = 20_000_000
PROBE_LIMIT = 8


def file_identity(st: os.stat_result) -> dict[str, int]:
    # Retain integers through JSON. Used to recognise a replaced result in AppKit.
    return {"device": st.st_dev, "inode": st.st_ino, "mtime_ns": st.st_mtime_ns,
            "ctime_ns": st.st_ctime_ns, "mode": st.st_mode}


def is_clone(name: str) -> bool:
    return name.endswith(".code_sign_clone") or name.startswith("code_sign_clone.")


def _age(now: float, modified: float) -> int:
    if modified <= 0:
        return 0
    return max(0, int((now - modified) / 86400))


def measure(path: str, devices: set[int], deadline: float,
            probe_min: int = PROBE_MIN, probe_limit: int = PROBE_LIMIT) -> dict[str, Any]:
    """Account for one candidate and retain its largest immediate children.

    Each child completes before the next is visited. No list of directory
    entries or full subtree is kept. Only multiply linked files need a key.
    """
    st0 = os.lstat(path)
    is_dir = stat.S_ISDIR(st0.st_mode)
    result = {"path": path, "is_dir": is_dir, "physical_bytes": 0, "file_count": 0,
              "dir_count": 0, "identity": file_identity(st0), "errors": 0, "truncated": False,
              "skipped_mounts": 0, "skipped_clones": 0}
    if devices and st0.st_dev not in devices:
        result["skipped_mounts"] = 1
        return result
    if not is_dir and not stat.S_ISREG(st0.st_mode):
        result["skipped_special"] = True
        return result
    now = time.time()
    if not is_dir:
        result.update(physical_bytes=st0.st_blocks * 512, file_count=1,
                      newest_age_days=_age(now, st0.st_mtime), oldest_age_days=_age(now, st0.st_mtime))
        if st0.st_nlink > 1:
            result["_links"] = {(st0.st_dev, st0.st_ino): (result["physical_bytes"], None)}
        return result

    ext_bytes: dict[str, int] = defaultdict(int)
    largest = []
    links = {}
    children = []
    total = files = dirs = hits = steps = 0
    earliest = latest = 0
    base = len(path.rstrip("/")) + 1
    is_dir_fn = stat.S_ISDIR
    is_reg_fn = stat.S_ISREG
    monotonic_fn = time.monotonic
    scandir_fn = os.scandir
    splitext_fn = os.path.splitext
    st0_dev = st0.st_dev
    single_dev = next(iter(devices)) if len(devices) == 1 else (st0_dev if not devices else None)

    def entries(folder):
        nonlocal steps
        if monotonic_fn() >= deadline:
            raise _Deadline
        try:
            with scandir_fn(folder) as it:
                for entry in it:
                    steps += 1
                    if (steps & 255) == 0 and monotonic_fn() >= deadline:
                        raise _Deadline
                    name = entry.name
                    if is_clone(name) and entry.is_dir(follow_symlinks=False):
                        result["skipped_clones"] += 1
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        result["errors"] += 1
                        continue
                    if (st.st_dev != single_dev) if single_dev is not None else (st.st_dev not in devices):
                        result["skipped_mounts"] += 1
                        continue
                    mode = st.st_mode
                    if is_dir_fn(mode):
                        yield entry, st, True
                    elif is_reg_fn(mode):
                        yield entry, st, False
        except OSError:
            result["errors"] += 1

    def descendants(root):
        stack = [root]
        while stack:
            for e, st, is_sub_dir in entries(stack.pop()):
                if is_sub_dir:
                    stack.append(e.path)
                yield e, st, is_sub_dir

    try:
        for child, first, child_dir in entries(path):
            if child_dir:
                dirs += 1
            before_bytes, before_files = total, files
            newest = 0
            top = []
            rows = descendants(child.path) if child_dir else ((child, first, False),)
            for entry, st, row_is_dir in rows:
                if row_is_dir:
                    dirs += 1
                    continue
                size = st.st_blocks * 512
                if st.st_nlink > 1:
                    key = st.st_dev, st.st_ino
                    if key in links:
                        continue
                    links[key] = size, child.path
                files += 1
                total += size
                mt = st.st_mtime
                if mt > newest:
                    newest = mt
                if mt > latest:
                    latest = mt
                if mt > 0 and (not earliest or mt < earliest):
                    earliest = mt
                if size >= 1024:
                    ext = splitext_fn(entry.name)[1].lower()
                    ext_bytes[ext if ext and len(ext) <= 12 else "(无后缀)"] += size
                if size >= 5_000_000:
                    item = (size, entry.path[base:], mt)
                    if len(largest) < 3:
                        heapq.heappush(largest, item)
                    elif item > largest[0]:
                        heapq.heapreplace(largest, item)
                    sub_file = (size, os.path.relpath(entry.path, child.path) if child_dir else entry.name)
                    if len(top) < 2:
                        heapq.heappush(top, sub_file)
                    elif sub_file > top[0]:
                        heapq.heapreplace(top, sub_file)

            subtotal = total - before_bytes
            if subtotal < probe_min or child.name in (".DS_Store", ".localized"):
                continue
            hits += 1
            if not probe_limit or (len(children) >= probe_limit and (subtotal, child.name) <= children[0][:2]):
                continue
            rec = {"name": child.name, "path": child.path, "identity": file_identity(first),
                   "physical_bytes": subtotal, "size_human": fmt_bytes(subtotal),
                   "file_count": files - before_files, "is_dir": child_dir,
                   "newest_age_days": _age(now, first.st_mtime if files == before_files else newest),
                   "top_files": [f"{n} ({fmt_bytes(b)})" for b, n in sorted(top, reverse=True)]}
            item = (subtotal, child.name, rec)
            if len(children) < probe_limit:
                heapq.heappush(children, item)
            else:
                heapq.heapreplace(children, item)
    except _Deadline:
        result["truncated"] = True

    result.update(physical_bytes=total, file_count=files, dir_count=dirs,
                  newest_age_days=_age(now, st0.st_mtime if not files else latest),
                  oldest_age_days=_age(now, st0.st_mtime if not files else earliest),
                  top_extensions=[f"{k} ({fmt_bytes(v)})" for k, v in heapq.nlargest(
                      4, ext_bytes.items(), key=lambda kv: (kv[1], kv[0]))],
                  largest_files=[{"name": n, "bytes": b, "human": fmt_bytes(b), "age_days": _age(now, mt)}
                                 for b, n, mt in sorted(largest, reverse=True)],
                  _children=[r for _, _, r in sorted(children, reverse=True)], _hits=hits)
    if links:
        result["_links"] = links
    return result


class _Deadline(Exception):
    pass


def _measure_chunk(paths, devices, deadline):
    rows = []
    for p in paths:
        if time.monotonic() >= deadline:
            break
        try:
            rows.append(measure(p, devices, deadline))
        except OSError:
            rows.append({"path": p, "errors": 1, "physical_bytes": 0})
    return rows


def _chunks(paths, devices, deadline, workers, coverage):
    """Bound outstanding work. Retry only failed batches, never completed rows."""
    if workers == 1:
        for i in range(0, len(paths), 64):
            if time.monotonic() >= deadline:
                break
            yield _measure_chunk(paths[i:i + 64], devices, deadline)
        return
    size = min(16, max(1, len(paths) // (workers * 4)))
    pending = {}
    pool = None
    offset = 0
    interrupted = False
    try:
        # Use threads for a threaded embedding, avoiding fork and mismatched
        # monotonic time origins on older Python/macOS spawn workers.
        if threading.active_count() == 1:
            pool = futures.ProcessPoolExecutor(max_workers=workers, mp_context=multiprocessing.get_context("fork"))
        else:
            pool = futures.ThreadPoolExecutor(max_workers=workers)
        while pending or offset < len(paths):
            while len(pending) < 2 * workers and offset < len(paths) and time.monotonic() < deadline:
                chunk = paths[offset:offset + size]
                pending[pool.submit(_measure_chunk, chunk, devices, deadline)] = chunk
                offset += len(chunk)
            if not pending:
                break
            completed, _ = futures.wait(pending, return_when=futures.FIRST_COMPLETED)
            for future in completed:
                chunk = pending.pop(future)
                try:
                    rows = future.result()
                except Exception:
                    coverage["retried_batches"] += 1
                    rows = _measure_chunk(chunk, devices, deadline)
                yield rows
    except (OSError, RuntimeError):
        coverage["retried_batches"] += 1
        for task, chunk in pending.items():
            task.cancel()
            yield _measure_chunk(chunk, devices, deadline)
        yield from _chunks(paths[offset:], devices, deadline, 1, coverage)
    except BaseException:
        interrupted = True
        raise
    finally:
        if pool:
            if interrupted:
                for proc in (getattr(pool, "_processes", None) or {}).values():
                    try:
                        proc.terminate()
                    except OSError:
                        pass
                pool.shutdown(wait=False, cancel_futures=True)
            else:
                pool.shutdown(wait=True, cancel_futures=True)


def inventory(paths, devices, deadline, limit, min_bytes, progress, workers=None):
    """Reduce in deterministic path order so a hard link is charged once
    even across processes. Keep only the requested top rows plus fallback."""
    paths = sorted(set(paths))
    if workers is None:
        workers = 1 if len(paths) <= 8 else min(10, len(paths), os.cpu_count() or 4)
    counts = dict(candidates=len(paths), attempted=0, completed=0, truncated=0, errors=0,
                  skipped_mounts=0, skipped_clones=0, skipped_special=0, retried_batches=0,
                  duplicate_link_bytes=0, measured_bytes=0, nonempty=0, trash_bytes=0)
    top = []
    linked = []
    unreadable = []
    trash_path = os.path.expanduser("~/.Trash")

    def retain(row):
        size = row["physical_bytes"]
        if size <= 0:
            return
        counts["nonempty"] += 1
        counts["measured_bytes"] += size
        if row["path"] == trash_path:
            counts["trash_bytes"] = size
        key = (size, row["path"], row)
        if len(top) < limit:
            heapq.heappush(top, key)
        elif key[:2] > top[0][:2]:
            heapq.heapreplace(top, key)

    last_pct = -1
    for rows in _chunks(paths, devices, deadline, workers, counts):
        for row in rows:
            counts["attempted"] += 1
            for key in ("truncated", "errors", "skipped_mounts", "skipped_clones", "skipped_special"):
                counts[key] += int(row.get(key, 0))
            if row.get("errors") and len(unreadable) < 12:
                unreadable.append(row["path"])
            if not (row.get("truncated") or row.get("errors") or row.get("skipped_special") or row.get("skipped_mounts")):
                counts["completed"] += 1
            if row.get("_links"):
                linked.append(row)
            else:
                retain(row)
        pct = int(40 * counts["attempted"] / max(1, len(paths)))
        if pct != last_pct:
            progress(counts["attempted"], len(paths))
            last_pct = pct
    # A large early folder should never stall the other workers. Only the
    # rows containing hard links require deterministic attribution order.
    seen = set()
    for row in sorted(linked, key=lambda r: r["path"]):
        links = row.pop("_links")
        row["shared_links"] = len(links)
        children = {ch["path"]: ch for ch in row.get("_children", ())}
        for key, (size, child_path) in links.items():
            if key in seen:
                row["physical_bytes"] -= size
                row["file_count"] -= 1
                child = children.get(child_path)
                if child:
                    child["physical_bytes"] -= size
                    child["file_count"] -= 1
                    child["size_human"] = fmt_bytes(child["physical_bytes"])
                counts["duplicate_link_bytes"] += size
            else:
                seen.add(key)
        if children:
            row["_children"].sort(key=lambda ch: ch["physical_bytes"], reverse=True)
        retain(row)
    counts["not_started"] = len(paths) - counts["attempted"]
    counts["partial"] = counts["completed"] != counts["candidates"]
    ordered = [r for _, _, r in sorted(top, reverse=True)]
    selected = [r for r in ordered if r["physical_bytes"] >= min_bytes] or ordered[:15]
    for row in selected:
        if not row["is_dir"]:
            b = row["physical_bytes"]
            ext = os.path.splitext(row["path"])[1].lower() or "(无后缀)"
            row["top_extensions"] = [f"{ext} ({fmt_bytes(b)})"]
            row["largest_files"] = [{"name": os.path.basename(row["path"]), "bytes": b,
                                     "human": fmt_bytes(b), "age_days": row["newest_age_days"]}]
    return selected, counts, unreadable
