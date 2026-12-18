#!/usr/bin/env python3
"""MacPulse read-only disk probes and deterministic root-cause checks."""

from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import json
from contextlib import closing
import ctypes
import datetime as dt
import os
import plistlib
import re
import sqlite3
import stat
import subprocess
import time
from collections import defaultdict
from pathlib import Path
from typing import Any
from xml.parsers.expat import ExpatError

from scan_tree import measure, PROBE_LIMIT
from apfs_ledger import fmt_bytes, list_local_snapshots, get_mounted_external_volumes
from native_helpers import helper_path
from index_query import (DEFAULT_DB, SF_DATALESS, IndexQuery, coverage, indexed_subtree, inspect_growth_diff,
                         page_coverage, tree_coverage)
from path_privacy import blocked_name, is_blocked_sensitive_path, redact_wxid
import scan_safety
from scan_safety import path_is_same_or_inside, tilde_path

HOME = Path.home()
HOME_STR = str(HOME)


def _expand_user_safe(path: str) -> str:
    return os.path.abspath(os.path.expanduser(path))


def tool_inspect_workspace_vitality(path: str, safety_ctx: dict) -> dict:
    """Use the same bounded Git and creative-project survey as the offline scan."""
    import local_context
    if (is_blocked_sensitive_path(path) or os.path.realpath(path) != path
            or not os.path.exists(path)):
        return {"ok": False, "coverage": {"complete": False, "reason": "path_unavailable"}}
    row = {"path": path, "is_dir": os.path.isdir(path), "safety": scan_safety.evaluate_safety(path, safety_ctx)}
    survey = local_context.enrich_scan_items([row], budget_sec=0.35)
    item = survey["items"][0]
    profile = survey["offline_profile"]
    return {"ok": True, "coverage": item["offline_coverage"],
            "git_projects": profile["git_project_count"], "active_projects": profile["active_project_count"],
            "creative_projects": profile["creative_project_count"],
            "usage_state": item["dimensions"]["usage_state"], "project_stage": item["dimensions"]["project_stage"]}


def subtree_result(snapshot: dict[str, Any], top_k: int) -> dict[str, Any]:
    """Translate a scan-local rollup into the same format as a standalone probe."""
    children = []
    target = snapshot["path"]
    partial = bool(snapshot.get("partial") or snapshot.get("truncated")
                   or snapshot.get("errors") or snapshot.get("skipped_mounts"))
    for ch in snapshot["_children"][:top_k]:
        # Detect common Electron/Browser/App sub-cache patterns automatically
        low_name = ch["name"].lower()
        sub_hint = "unknown"
        if low_name in ("cache", "caches", "cache.noindex", "code cache", "gpucache", "dawngraphitecache", "dawncache", "grshadercache", "shadercache", "crx_cache", "crashpad", "logs"):
            sub_hint = "app_sub_cache"
        elif low_name in ("vm_bundles", "partitions", "chrome-headless", "googleupdater", "updates", "org.sparkle-project.sparkle"):
            sub_hint = "heavy_runtime_or_updater"
        elif any(k in low_name for k in ("session", "cookie", "local storage", "indexeddb", "keychain", "preferences", "default", "profile")):
            sub_hint = "user_state_or_profile"

        ch_partial = bool(partial or ch.get("partial") or ch.get("truncated")
                          or ch.get("errors") or ch.get("skipped_mounts"))
        children.append({**ch, "display_path": tilde_path(ch["path"]), "sub_hint": sub_hint,
                         "partial": ch_partial, "shared_links": ch.get("shared_links", 0)})
    return {"ok": True, "path": target, "display_path": tilde_path(target),
            "total_children_found": snapshot["_hits"], "children": children, "partial": partial,
            "coverage": tree_coverage(snapshot, snapshot["_hits"], snapshot.get("scan_gen", 0))}


def tool_inspect_subtree(path: str, top_k: int = 8, min_mb: float = 20.0, *,
                         db_path: Path | str | None = None) -> dict[str, Any]:
    target = _expand_user_safe(path)
    try:
        limit = min(PROBE_LIMIT, max(1, int(top_k)))
        minimum = int(min_mb * 1_000_000)
        db = Path(db_path) if db_path is not None else DEFAULT_DB
        if db.is_file() and not db.is_symlink() and not db.parent.is_symlink():
            try:
                snapshot = indexed_subtree(target, limit, minimum, db)
                return {**subtree_result(snapshot, limit), "source": "disk_index"}
            except (OSError, sqlite3.Error, KeyError, TypeError, ValueError):
                pass
        snapshot = measure(target, set(), time.monotonic() + 3.5, minimum, limit)
        if not snapshot["is_dir"]:
            return {"ok": False, "path": tilde_path(target), "error": "not a directory",
                    "coverage": coverage("unavailable")}
        return subtree_result(snapshot, limit)
    except OSError as exc:
        return {"ok": False, "path": tilde_path(target), "error": str(exc), "coverage": coverage("unavailable")}


# ---------------------------------------------------------------------------
# Tool 2: probe_artifact(path)
# ---------------------------------------------------------------------------
def _wal_active(target: str) -> bool:
    try:
        st = os.lstat(target + "-wal")
    except FileNotFoundError:
        return False
    # Never follow or trust a non-regular sidecar.
    return not stat.S_ISREG(st.st_mode) or st.st_size > 0


def _journal_active(target: str) -> bool:
    """A rollback journal with content: a write is in progress, or one was cut off.

    journal_mode=PERSIST leaves a file behind whose header is zeroed. That one is idle.
    """
    path = target + "-journal"
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(st.st_mode) or (getattr(st, "st_flags", 0) & SF_DATALESS):
        return True
    if st.st_size == 0:
        return False
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        return any(source.read(28))


WAL_LARGE_BYTES = 100_000_000
VACUUM_MIN_BYTES, VACUUM_MIN_SHARE = 200_000_000, 0.15
_DB_IDLE_FIRST = "请先完全退出使用该数据库的应用，并用 pgrep 确认其进程数为 0，再备份后操作。MacPulse 只读取，不会代为执行。"


_SQLITE_MAGIC = b"SQLite format 3\0"


def _parse_sqlite_header(head: bytes, file_bytes: int) -> tuple[int, int, int] | None:
    """(page size, pages, free pages) from the first 100 bytes, or None if this is no SQLite 3 database.

    The stored page count is valid only if it is not zero and its version stamp
    equals the change counter. Older writers leave it stale, so use the file size.
    """
    if len(head) < 100 or not head.startswith(_SQLITE_MAGIC):
        return None
    size = int.from_bytes(head[16:18], "big")
    size = 65536 if size == 1 else size
    if not 512 <= size <= 65536 or size & (size - 1):
        return None
    pages = int.from_bytes(head[28:32], "big")
    if pages == 0 or head[24:28] != head[92:96]:
        pages = file_bytes // size
    return size, pages, min(int.from_bytes(head[36:40], "big"), pages)


def _sqlite_head(target: str) -> tuple[bytes, int] | None:
    """(first 100 bytes, file size) without opening the database, or None for a cloud placeholder."""
    fd = os.open(target, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or (getattr(st, "st_flags", 0) & SF_DATALESS):
            return None
        return source.read(100), st.st_size


def _sqlite_advice(pages: int, free: int, page_size: int, wal_bytes: int,
                   approximate: bool = False) -> dict[str, Any] | None:
    """Two different problems with two different remedies. Guidance only.

    approximate marks numbers from the header of a database in use. Pages still
    in -wal are not part of them, so a checkpoint comes before any VACUUM.
    """
    free = min(free, max(0, pages))
    share = free / max(1, pages)
    vacuum = free * page_size >= VACUUM_MIN_BYTES and share >= VACUUM_MIN_SHARE
    about = "约 " if approximate else ""
    if wal_bytes >= WAL_LARGE_BYTES:
        later = (f"主库空闲页{about or ' '}{fmt_bytes(free * page_size)}，检查点后请重新核对，仍然偏高再考虑 VACUUM。"
                 if vacuum else "")
        return {"kind": "wal_checkpoint", "command": "PRAGMA wal_checkpoint(TRUNCATE);", "requires_idle": True,
                "title": f"-wal 日志 {fmt_bytes(wal_bytes)}，" + ("应先做检查点，再核对空闲页" if vacuum
                                                               else "空闲页很少，应做检查点而不是 VACUUM"),
                "detail": "检查点会把日志并回主库并截断 -wal，切勿直接删除 -wal 或 -shm 文件。" + later + _DB_IDLE_FIRST}
    if vacuum:
        note = (f"以上为主库文件头的近似值{f'，另有 {fmt_bytes(wal_bytes)} 的 -wal 尚未并回，请先做检查点再核对' if wal_bytes else ''}。"
                if approximate else "")
        return {"kind": "vacuum", "command": "VACUUM;", "requires_idle": True,
                "title": f"空闲页{about or ' '}{fmt_bytes(free * page_size)}，占{about or ' '}{share:.0%}，适合 VACUUM",
                "detail": note + "VACUUM 会重写整个数据库，需要与其大小相当的临时空间。" + _DB_IDLE_FIRST}
    return None


def _sqlite_unopened(info: dict[str, Any], kind: str, target: str, header: tuple[int, int, int] | None) -> dict[str, Any]:
    """A database in use is never opened. Its header and file sizes are enough for approximate advice."""
    try:
        st = os.lstat(target + "-wal")
        wal = st.st_size if stat.S_ISREG(st.st_mode) else 0
    except OSError:
        wal = 0
    out = {**info, "kind": kind, "wal_bytes": wal, "wal_human": fmt_bytes(wal), "maintenance": None}
    if header:
        page_size, pages, free = header
        out.update(freelist_approximate=True, approx_freelist_bytes=free * page_size,
                   approx_freelist_human=fmt_bytes(free * page_size),
                   maintenance=_sqlite_advice(pages, free, page_size, wal, approximate=True))
    return out


def tool_probe_artifact(path: str) -> dict[str, Any]:
    target = _expand_user_safe(path)
    try:
        st = os.lstat(target)
    except OSError as exc:
        return {"ok": False, "path": tilde_path(target), "error": str(exc)}
    info = {"ok": True, "display_path": tilde_path(target),
            "ext": os.path.splitext(target)[1].lower(), "size_bytes": st.st_blocks * 512,
            "size_human": fmt_bytes(st.st_blocks * 512)}

    if stat.S_ISREG(st.st_mode) and (getattr(st, "st_flags", 0) & SF_DATALESS):
        return {**info, "kind": "dataless_placeholder", "dataless": True}

    # SQLite freelist & WAL probe (strictly read-only)
    if stat.S_ISREG(st.st_mode) and info["ext"] in (".sqlite", ".sqlite3", ".db"):
        try:
            head = _sqlite_head(target)
            if head is None:
                return {**info, "kind": "dataless_placeholder", "dataless": True}
            header = _parse_sqlite_header(*head)
            if _wal_active(target):
                return _sqlite_unopened(info, "sqlite_active_wal", target, header)
            if header is None:
                return {**info, "kind": "sqlite_locked_or_encrypted", "error": "文件头不是有效的 SQLite 3 格式，可能已加密"}
            if _journal_active(target):
                return {**_sqlite_unopened(info, "sqlite_locked_or_held", target, header),
                        "error": "存在未完成的回滚日志"}
            # Even mode=ro may create -shm/-wal for a checkpointed WAL DB.
            # Only use immutable for a quiescent WAL file, never to bypass a lock.
            wal_mode = head[0][18:20] == b"\x02\x02"
            uri = Path(target).as_uri() + "?mode=ro"
            if wal_mode:
                locks = tool_check_active_locks(target)
                if locks["is_actively_held"] or _wal_active(target):
                    # An empty -wal still belongs to an open connection. Without
                    # the file there is no WAL activity to report, only a holder
                    # or a check that did not finish.
                    if os.path.lexists(target + "-wal"):
                        return _sqlite_unopened(info, "sqlite_active_wal", target, header)
                    return {**_sqlite_unopened(info, "sqlite_locked_or_held", target, header),
                            "error": "数据库正被占用" if locks["ok"] else "占用检查未完成"}
                uri += "&immutable=1"
            with closing(sqlite3.connect(uri, uri=True, timeout=1.5)) as con, closing(con.cursor()) as cur:
                cur.execute("PRAGMA trusted_schema=OFF")
                cur.execute("PRAGMA query_only=ON")

                def pragma(sql):
                    rows = cur.execute(sql).fetchall()
                    if not rows or rows[0][0] is None:
                        raise sqlite3.DatabaseError(f"{sql} 没有返回结果")
                    return rows[0][0]
                pc = pragma("PRAGMA page_count")
                fc = min(pragma("PRAGMA freelist_count"), pc)
                ps = pragma("PRAGMA page_size")
                jm = "wal" if wal_mode else pragma("PRAGMA journal_mode")
            if _wal_active(target):
                return _sqlite_unopened(info, "sqlite_active_wal", target, header)
            after = os.lstat(target)
            if (after.st_dev, after.st_ino, after.st_ctime_ns) != (st.st_dev, st.st_ino, st.st_ctime_ns):
                return {**info, "kind": "sqlite_locked_or_encrypted", "error": "数据库已变化"}
            total_b = pc * ps
            free_b = fc * ps
            return {
                **info,
                "kind": "sqlite",
                "total_human": fmt_bytes(total_b),
                "reclaimable_freelist_bytes": free_b,
                "reclaimable_freelist_human": fmt_bytes(free_b),
                "reclaimable_pct": round(fc * 100.0 / max(1, pc), 1),
                "wal_human": fmt_bytes(0),
                "journal_mode": jm,
                "vacuum_worthwhile": free_b >= VACUUM_MIN_BYTES and (fc / max(1, pc)) >= VACUUM_MIN_SHARE,
                "maintenance": _sqlite_advice(pc, fc, ps, 0),
            }
        except (sqlite3.Error, OSError) as e:
            if isinstance(e, sqlite3.OperationalError) and "locked" in str(e):  # A rollback-mode writer.
                return {**_sqlite_unopened(info, "sqlite_locked_or_held", target, header), "error": "数据库正被占用"}
            return {**info, "kind": "sqlite_locked_or_encrypted", "error": str(e)}

    # Directory artifact signature probe (Sparkle DMGs, .aecache, .incomplete, video builds, Electron caches)
    if stat.S_ISDIR(st.st_mode):
        sigs: dict[str, int] = defaultdict(int)
        samples: list[str] = []
        deadline = time.monotonic() + 2.0
        device = st.st_dev
        stack = [target]
        count = 0
        while stack and time.monotonic() < deadline and count < 12000:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for e in it:
                        count += 1
                        if count > 12000:
                            break
                        try:
                            st = e.stat(follow_symlinks=False)
                        except OSError:
                            continue
                        if st.st_dev != device or blocked_name(e.name):
                            continue
                        if stat.S_ISDIR(st.st_mode):
                            if e.name.lower() in ("code cache", "gpucache", "cache_data", "crx_cache", "sparkle"):
                                sigs[f"dir:{e.name}"] += 1
                            stack.append(e.path)
                        elif stat.S_ISREG(st.st_mode):
                            b = st.st_blocks * 512
                            low = e.name.lower()
                            if low.endswith(".dmg") or low.endswith(".pkg"):
                                sigs["installer_dmg_pkg_bytes"] += b
                                if len(samples) < 4 and b > 50_000_000:
                                    samples.append(f"{e.name} ({fmt_bytes(b)})")
                            elif low.endswith(".incomplete") or low.endswith(".part") or low.endswith(".tmp"):
                                sigs["incomplete_download_bytes"] += b
                            elif low.endswith(".aecache"):
                                sigs["ae_disk_cache_bytes"] += b
                            elif low.endswith((".mp4", ".mov", ".mkv", ".prores")):
                                sigs["video_media_bytes"] += b
                                if len(samples) < 4 and b > 100_000_000:
                                    samples.append(f"{e.name} ({fmt_bytes(b)})")
                            elif low.endswith((".img", ".img.zst", ".qcow2", ".vmdk")):
                                sigs["vm_image_bytes"] += b
                                if len(samples) < 4 and b > 200_000_000:
                                    samples.append(f"{e.name} ({fmt_bytes(b)})")
            except OSError:
                continue
        return {
            "ok": True,
            "kind": "directory_artifacts",
            "display_path": tilde_path(target),
            "signals": {k: (fmt_bytes(v) if k.endswith("_bytes") else v) for k, v in sigs.items()},
            "signal_bytes": {k: v for k, v in sigs.items() if k.endswith("_bytes")},
            "notable_samples": samples,
        }

    return {**info, "kind": "file"}


# ---------------------------------------------------------------------------
# Tool 3: check_active_locks(path)
# ---------------------------------------------------------------------------
def tool_check_active_locks(path: str, safety_ctx: dict[str, Any] | None = None) -> dict[str, Any]:
    target = _expand_user_safe(path)
    helper = helper_path("mp_locks")
    open_procs: list[str] = []
    complete = False
    held = False
    reason = "probe_failed"
    try:
        if helper:
            # Never turn a native timeout, permission denial, or malformed
            # report into an "idle" answer by retrying a less capable probe.
            is_dir = os.path.isdir(target)
            args = [helper, "--tree", target] if is_dir else [helper, target]
            p = subprocess.run(args, capture_output=True, timeout=6.0 if is_dir else 2.0)
            doc = json.loads(p.stdout)
            if not isinstance(doc, dict):
                raise ValueError("invalid lock report")
            names = doc.get("open_file_processes")
            if not isinstance(names, list) or not all(isinstance(name, str) for name in names):
                raise ValueError("invalid process list")
            open_procs = names[:6]
            complete = (p.returncode == 0 and not p.stderr and doc.get("ok") is True and
                        doc.get("cross_uid_unknown") is False and type(doc.get("is_actively_held")) is bool)
            held = doc.get("is_actively_held") is not False or bool(doc.get("matched_pids") or doc.get("exact_pids"))
            if doc.get("reason") in ("foreign_owner_denied", "target_unavailable", "target_changed",
                                      "pid_list_failed", "proc_query_failed", "unresolved_vnode",
                                      "inaccessible_process", "exact_query_failed", "tree_scan_timeout",
                                      "tree_unavailable", "tree_query_failed"):
                reason = doc["reason"]
        else:
            args = ["--", target] if os.path.isfile(target) else ["+D", target]
            p = subprocess.run(["/usr/sbin/lsof", "-w", "-nP", "-F", "c", *args],
                               capture_output=True, text=True, errors="replace", timeout=2.0)
            open_procs = list(dict.fromkeys(line[1:] for line in p.stdout.splitlines() if line.startswith("c")))[:6]
            complete = not p.stderr and ((p.returncode == 0 and bool(open_procs)) or
                                         (p.returncode == 1 and not p.stdout))
    except subprocess.TimeoutExpired:
        reason = "timeout"
    except (OSError, subprocess.SubprocessError, ValueError):
        pass

    refs = (safety_ctx or {}).get("launchd_paths", {})
    keys = {scan_safety._key(target), scan_safety._key(os.path.realpath(target))}
    labels = {label for path, values in refs.items() for key in keys
              if path_is_same_or_inside(path, key) or path_is_same_or_inside(key, path)
              for label in values}
    return {
        "ok": complete,
        "display_path": tilde_path(target),
        "open_file_processes": open_procs,
        "launchd_refs": sorted(labels)[:5],
        "is_actively_held": not complete or held or bool(open_procs or labels),
        "cross_uid_unknown": bool(helper and not complete),
        "reason": None if complete else reason,
        "source": "mp_locks" if helper else "lsof",
    }


# ---------------------------------------------------------------------------
# Tool 4: read_app_config(target) & Deterministic Root-Cause Doctor
# ---------------------------------------------------------------------------
def _on_system_drive(folder: str) -> bool:
    """Whether a configured folder, which need not exist yet, is kept on the startup disk.

    The device decides, not the spelling: /Volumes/Macintosh HD is a link to the startup disk.
    Some macOS versions report another device for its data volume, so both roots count.
    """
    path = os.path.realpath(os.path.expanduser(folder))
    here = path
    while True:
        try:
            device = os.stat(here).st_dev
            break
        except OSError:
            here = os.path.dirname(here)
    if here == "/Volumes" and path != here:
        return False  # An external disk that is not connected right now.
    system = set()
    for root in ("/", "/System/Volumes/Data"):
        try:
            system.add(os.stat(root).st_dev)
        except OSError:
            pass
    return device in system


def inspect_ae_disk_cache_config() -> dict[str, Any]:
    ae_root = HOME / "Library/Preferences/Adobe/After Effects"
    info: dict[str, Any] = {"installed": ae_root.is_dir(), "versions": []}
    if not ae_root.is_dir():
        return info

    for ver_dir in sorted(ae_root.iterdir(), reverse=True):
        if not ver_dir.is_dir():
            continue
        pref_files = sorted(
            set(ver_dir.glob("*设置*.txt")) | set(ver_dir.glob("*Prefs*.txt")),
            key=lambda pf: ("-indep-" in pf.name.lower(), "-" in pf.stem, len(pf.name), pf.name),
        )
        for pf in pref_files:
            try:
                raw = pf.read_bytes().decode("utf-8", errors="ignore")
                # AE prefs on macOS often use classic CR (\r) line endings!
                text = raw.replace("\r\n", "\n").replace("\r", "\n")
                m_sec = re.search(r'\["Disk Cache Controls"\](.*?)(?:\n\[|\Z)', text, flags=re.S)
                if not m_sec:
                    continue
                sec = m_sec.group(1)
                m_folder = re.search(r'"Folder\s*\d*"\s*=\s*"([^"]+)"', sec)
                m_enabled = re.search(r'"Enabled\s*\d*"\s*=\s*"([^"]+)"', sec)
                m_max = re.search(r'"Max (?:Disk Cache )?Size\s*\d*"\s*=\s*"([^"]+)"', sec)
                folder = m_folder.group(1) if m_folder else ""
                if folder:
                    info["versions"].append(
                        {
                            "version": ver_dir.name,
                            "prefs_file": str(pf),
                            "enabled": (m_enabled.group(1) == "1") if m_enabled else True,
                            "disk_cache_folder": folder,
                            "on_system_drive": _on_system_drive(folder),
                            "max_gb": m_max.group(1) if m_max else "",
                        }
                    )
                    break
            except Exception:
                continue
    return info


def inspect_screencapture_config() -> dict[str, Any]:
    loc = ""
    try:
        p = subprocess.run(
            ["/usr/bin/defaults", "read", "com.apple.screencapture", "location"],
            capture_output=True,
            text=True,
            timeout=2,
        )
        if p.returncode == 0:
            loc = p.stdout.strip()
    except Exception:
        pass
    is_default = (not loc) or os.path.abspath(os.path.expanduser(loc)) == os.path.abspath(str(HOME / "Desktop"))
    return {
        "location": loc or "~/Desktop (系统默认)",
        "is_desktop_default": is_default,
    }


def count_chrome_code_sign_clones() -> int:
    tmpdir = os.environ.get("TMPDIR")
    if tmpdir:
        try:
            user_clone = Path(tmpdir).resolve().parent / "X" / "com.google.Chrome.code_sign_clone"
            if user_clone.is_dir() and not user_clone.is_symlink():
                return sum(1 for _ in user_clone.iterdir())
        except OSError:
            pass
    base = Path("/private/var/folders")
    try:
        level1 = list(base.iterdir())
    except OSError:
        return 0
    for l1 in level1:
        try:
            if not l1.is_dir() or l1.is_symlink():
                continue
            for l2 in l1.iterdir():
                try:
                    p = l2 / "X" / "com.google.Chrome.code_sign_clone"
                    if p.is_dir() and not p.is_symlink():
                        return sum(1 for _ in p.iterdir())
                except OSError:
                    continue
        except OSError:
            continue
    return 0


CHROME_VERSIONS = Path("/Applications/Google Chrome.app/Contents/Frameworks/"
                       "Google Chrome Framework.framework/Versions")
RENDER_LOAD_BYTES = 20_000_000_000

# The only system preference MacPulse changes. Animations, transparency and
# Finder restarts are out of scope on purpose.
DS_TWEAK_ID = "ds_dont_write_network_stores"
DS_TWEAK = ("com.apple.desktopservices", "DSDontWriteNetworkStores")
TWEAKS_BACKUP = HOME / ".cache/macpulse/tweaks_backup.json"


def chrome_framework_versions(folder=None) -> list[str]:
    """Version folders kept by Chrome. Current is a link to one of them."""
    try:
        with os.scandir(folder or CHROME_VERSIONS) as entries:
            return sorted(e.name for e in entries if e.name != "Current" and e.is_dir(follow_symlinks=False))
    except OSError:
        return []


def spotlight_status(mount: str = "/") -> str:
    """enabled, abnormal or unknown. Reads Spotlight indexing state for a volume."""
    try:
        proc = subprocess.run(["/usr/bin/mdutil", "-s", mount], capture_output=True, text=True, errors="replace", timeout=5)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    text = proc.stdout.casefold()
    if proc.returncode or "indexing" not in text and "error" not in text and "read-only" not in text:
        return "unknown"
    return "enabled" if "indexing enabled" in text and "read-only" not in text else "abnormal"


def _mount_point(path: str) -> str:
    cur = os.path.abspath(path)
    while cur != "/" and not os.path.ismount(cur):
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return cur


def _spotlight_for_mount(mount: str) -> str:
    if mount == "/":
        return spotlight_status()
    try:
        return spotlight_status(mount)
    except TypeError:
        return spotlight_status()


def render_temp_load(items) -> tuple[int, list[str]]:
    """Measured size of dedicated render temporary folders, largest first."""
    from targeted_cleanup import TMP_ROOT, is_render_temp_dir
    policy = scan_safety.get_safety_policy()
    tmp_keys = {scan_safety._key(TMP_ROOT), "/private/tmp", "/tmp"}
    allowed_dirs = [p for p in policy["render_temp_dirs"] if scan_safety._key(p) not in tmp_keys]
    found = {it["path"]: it["physical_bytes"] for it in items
             if it.get("is_dir", True)
             and scan_safety._key(it["path"]) not in tmp_keys
             and (it["path"] in allowed_dirs or is_render_temp_dir(it["path"]))}
    if allowed_dirs and not policy["invalid"]:
        if DEFAULT_DB.is_file() and not DEFAULT_DB.is_symlink() and not DEFAULT_DB.parent.is_symlink():
            try:
                with IndexQuery(DEFAULT_DB) as index:
                    for path in allowed_dirs:
                        for row in index.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (path,)):
                            found.setdefault(path, row[0])
            except (OSError, sqlite3.Error):
                pass
    outer = {p: b for p, b in found.items() if not any(q != p and path_is_same_or_inside(p, q) for q in found)}
    return sum(outer.values()), sorted(outer, key=lambda p: -outer[p])


CHROME_LOCAL_STATE = HOME / "Library/Application Support/Google/Chrome/Local State"


def chrome_local_state(path=None) -> dict[str, Any]:
    """Background mode (None when unknown) and profile folder to nickname. Never an account address."""
    out: dict[str, Any] = {"background": None, "profiles": {}}
    try:
        with open(os.open(path or CHROME_LOCAL_STATE, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                return out
            data = json.loads(source.read(16 << 20))
    except (OSError, ValueError, RecursionError):
        return out

    def section(*keys):
        node = data
        for key in keys:
            node = node.get(key) if isinstance(node, dict) else None
        return node

    enabled = section("background_mode", "enabled")
    out["background"] = enabled if type(enabled) is bool else None
    cache = section("profile", "info_cache")
    for folder, row in cache.items() if isinstance(cache, dict) else ():
        name = row.get("name") if isinstance(row, dict) else None
        if isinstance(name, str) and name.strip() and "/" not in folder:
            # A profile can be named after its account. Keep the part before the domain.
            out["profiles"][folder] = re.sub(r"(\S)\S*@\S+", r"\1***", "".join(c for c in name if c.isprintable()))[:40]
    return out


def _sysctl(name: str) -> int:
    try:
        proc = subprocess.run(["/usr/sbin/sysctl", "-n", name], capture_output=True, text=True, timeout=3)
        return int(proc.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0


def software_encoders() -> dict[str, int] | None:
    """ffmpeg load on Apple Silicon as counts. The command lines are dropped here."""
    if _sysctl("hw.optional.arm64") != 1:
        return None
    from targeted_cleanup import processes
    try:
        rows = processes()
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    jobs = [argv for _, exe, argv in rows if os.path.basename(exe).casefold().startswith("ffmpeg")]
    return {"jobs": len(jobs), "software": sum(bool(re.search(r"\blibx26[45]\b", argv)) for argv in jobs),
            "ram_bytes": _sysctl("hw.memsize")}


TRASH_RECENT_HOURS = 72
_TRASH_VALUABLE = (".mp4", ".mov", ".wav", ".py", ".mjs", ".prproj", ".fcpxml")


def recent_trash_files(folder=None, limit: int = 3) -> tuple[list[str], int, bool]:
    """(largest names, count, complete) of media and code changed or trashed in the last 72 hours."""
    top = os.fspath(folder or HOME / ".Trash")
    since, deadline = time.time() - TRASH_RECENT_HOURS * 3600, time.monotonic() + 1.5
    found, issues, seen = [], [], 0
    for base, dirs, names in os.walk(top, onerror=issues.append, followlinks=False):
        dirs[:] = [d for d in dirs if d not in ("node_modules", ".git", ".venv", "__pycache__", "site-packages")]
        for name in names:
            seen += 1
            if seen > 50_000 or time.monotonic() > deadline:
                issues.append(None)
                break
            if not name.casefold().endswith(_TRASH_VALUABLE):
                continue
            try:
                st = os.lstat(os.path.join(base, name))
            except OSError:
                continue
            # The rename into the Trash updates ctime and keeps mtime.
            if stat.S_ISREG(st.st_mode) and max(st.st_mtime, st.st_ctime) >= since:
                found.append((st.st_size, name))
        if issues and issues[-1] is None:
            break
    names = [name for _, name in sorted(found, key=lambda r: (-r[0], r[1]))[:limit]]
    return names, len(found), not issues


# ---------------------------------------------------------------------------
# Why free space did not grow after a cleanup
# ---------------------------------------------------------------------------
RECLAIM_MIN_SHARE = 0.40


class _AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_ushort)] + [
        (n, ctypes.c_uint32) for n in ("common", "vol", "dir", "file", "fork")]


def private_bytes(path: str, limit: int = 20_000) -> tuple[int, bool]:
    """Blocks that no APFS clone or snapshot file shares, i.e. what removing path can release.

    A hard-linked file counts once, and only if all of its names are below path: any other name
    keeps its blocks in use. Incomplete when a folder or a file could not be read in full.
    """
    getattrlist = ctypes.CDLL(None, use_errno=True).getattrlist
    getattrlist.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_ulong]
    # ATTR_CMNEXT_PRIVATESIZE, with FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED.
    wanted = _AttrList(5, 0, 0, 0, 0, 0, 0x8)
    total, count, deadline = 0, 0, time.monotonic() + 2.0
    linked: dict[tuple[int, int], int] = {}

    def fail(exc):
        raise exc

    def files():
        if not os.path.isdir(path) or os.path.islink(path):
            yield path
            return
        for base, _, names in os.walk(path, onerror=fail, followlinks=False):
            for name in names:
                yield os.path.join(base, name)

    try:
        for item in files():
            count += 1
            if count > limit or time.monotonic() > deadline:
                return total, False
            st = os.lstat(item)
            if st.st_nlink > 1:
                key = (st.st_dev, st.st_ino)
                linked[key] = linked.get(key, 0) + 1
                if linked[key] != st.st_nlink:
                    continue
            buf = ctypes.create_string_buffer(12)
            if getattrlist(os.fsencode(item), ctypes.byref(wanted), buf, 12, 0x1 | 0x20) != 0:
                return total, False
            # The kernel states how much it filled in. A file system without this attribute returns less.
            if int.from_bytes(buf.raw[:4], sys.byteorder) != 12:
                return total, False
            total += int.from_bytes(buf.raw[4:12], sys.byteorder)
    except OSError:
        return total, False
    return total, True


def diagnose_reclaim_gap(expected_bytes: int, before_avail: int, after_avail: int, volume_path: str = "/",
                         trashed: bool = False, shared_bytes: int = 0) -> dict[str, Any]:
    """Compare what a cleanup should have released with what the volume gained. Read-only.

    status is trashed, ok, gap or unknown. shared_bytes is the part of the removed item that
    was shared with other files, when that was measured beforehand. It was never going to be
    released, so only the rest (reclaimable_bytes) can be missing.
    """
    expected, shared = max(0, int(expected_bytes)), max(0, int(shared_bytes))
    reclaimable = max(0, expected - shared)
    gained = int(after_avail) - int(before_avail)
    out: dict[str, Any] = {"expected_bytes": expected, "reclaimable_bytes": reclaimable,
                           "reclaimed_bytes": max(0, gained), "snapshots": 0,
                           "shared_bytes": shared, "causes": [], "next_step": ""}
    note = f"其中 {fmt_bytes(shared)} 与其他文件共享，清空后也不会释放。" if shared >= 1_000_000 else ""
    if trashed:
        out.update(status="trashed", message="清空废纸篓后才释放物理空间。" + note)
        return out
    if not expected:
        out.update(status="unknown", message=f"未能估算应释放的空间，可用空间增加 {fmt_bytes(max(0, gained))}。")
        return out
    if not reclaimable or gained >= reclaimable * RECLAIM_MIN_SHARE:
        out.update(status="ok", message=f"可用空间增加 {fmt_bytes(max(0, gained))}。" + note)
        return out
    causes = []
    try:
        snaps = [s for s in list_local_snapshots(volume_path) if isinstance(s, str)]
    except (OSError, ValueError, subprocess.SubprocessError):
        snaps = []
    machine = [s for s in snaps if s.startswith("com.apple.TimeMachine.")]
    update = [s for s in snaps if "MSUPrepareUpdate" in s]
    if machine:
        causes.append(f"{len(machine)} 个时间机器本地快照仍引用旧数据，系统会随备份或空间压力逐步释放")
    if update:
        causes.append("待安装的 macOS 更新快照仍占用空间，完成更新后才会释放")
    if gained < 0:
        causes.append(f"清理期间另有程序写入，可用空间反而减少 {fmt_bytes(-gained)}")
    if not causes:
        if volume_path == "/":
            causes.append("未发现时间机器快照，可能是 APFS 克隆共享块、硬链接或仍被进程打开的文件")
        else:
            causes.append("外接卷未核对本地快照，可能是 APFS 克隆共享块、硬链接、卷内快照或仍被进程打开的文件")
    out.update(status="gap", snapshots=len(machine) + len(update), causes=causes, next_step="diag-bundle",
               message=f"预计释放 {fmt_bytes(reclaimable)}"
                       + (f"（已扣除 {fmt_bytes(shared)} APFS 共享块）" if shared >= 1_000_000 else "")
                       + f"，实际只增加 {fmt_bytes(max(0, gained))}。"
                       + "；".join(causes) + "。可在扫盘窗口「导出脱敏诊断包…」进一步核对。")
    return out


def network_store_tweak() -> str:
    """on, off, revertible (MacPulse turned it on and kept the original) or unknown.

    The backup alone proves nothing. Once someone has switched the setting off by hand there is
    nothing left to revert, and restoring would overwrite their choice.
    """
    try:
        saved = {} if TWEAKS_BACKUP.is_symlink() else json.loads(TWEAKS_BACKUP.read_text())
        ours = isinstance(saved.get(DS_TWEAK_ID, {}), dict) and DS_TWEAK_ID in saved
    except FileNotFoundError:
        ours = False
    except (OSError, ValueError, TypeError, AttributeError):
        return "unknown"
    try:
        proc = subprocess.run(["/usr/bin/defaults", "read", *DS_TWEAK], capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if proc.returncode != 0 or proc.stdout.strip().casefold() not in ("1", "true", "yes"):
        return "off"
    return "revertible" if ours else "on"


def _defaults_domain(domain: str) -> dict[str, Any]:
    """One preferences domain, or an empty mapping. MacPulse never writes accessibility settings."""
    try:
        proc = subprocess.run(["/usr/bin/defaults", "export", domain, "-"], capture_output=True, timeout=3)
        data = plistlib.loads(proc.stdout) if proc.returncode == 0 else {}
    except (OSError, ValueError, ExpatError, subprocess.SubprocessError):
        return {}
    return data if isinstance(data, dict) else {}


def accessibility_effects() -> dict[str, bool | None]:
    """Reduce Transparency and Reduce Motion as True, False or None when the system does not say."""
    own, mirror = _defaults_domain("com.apple.universalaccess"), _defaults_domain("com.apple.Accessibility")

    def read(key, mirrored):
        for data, name in ((own, key), (mirror, mirrored)):
            if data.get(name) in (0, 1):
                return bool(data[name])
        return None
    return {"reduce_transparency": read("reduceTransparency", "EnhancedBackgroundContrastEnabled"),
            "reduce_motion": read("reduceMotion", "ReduceMotionEnabled")}


# ---------------------------------------------------------------------------
# When was an application last used. Wrongly calling one idle costs more than
# saying nothing, so a missing or doubtful date is always USAGE_UNKNOWN.
# ---------------------------------------------------------------------------
USAGE_UNKNOWN, USAGE_RECENT, USAGE_DORMANT, USAGE_EXCLUDED = "USAGE_UNKNOWN", "RECENT", "DORMANT", "EXCLUDED"
DORMANT_DAYS, _APP_DAY = 90, 86400
APPLICATIONS, SYSTEM_LIBRARY = Path("/Applications"), Path("/Library")
MANAGED_GUIDE = "前往 系统设置 → 通用 → 储存空间 → 应用程序 卸载"
# Apple applications that people install or may remove. All others belong to the system.
_CREATIVE_IDS = {"com.apple.garageband10": "库乐队", "com.apple.imovieapp": "iMovie", "com.apple.logic10": "Logic Pro",
                 "com.apple.mainstage3": "MainStage", "com.apple.finalcut": "Final Cut Pro"}
_SOUND_IDS = ("com.apple.garageband10", "com.apple.logic10", "com.apple.mainstage3")
_OPTIONAL_IDS = (*_CREATIVE_IDS, "com.apple.motionapp", "com.apple.compressor", "com.apple.iwork.", "com.apple.dt.xcode",
                 "com.apple.keynote", "com.apple.numbers", "com.apple.pages")
_BROWSER_IDS = ("com.google.chrome", "com.apple.safari", "org.mozilla.", "com.microsoft.edgemac", "com.brave.browser",
                "company.thebrowser.", "com.operasoftware.", "com.vivaldi.", "ru.yandex.desktop.", "org.chromium.")
_CHAT_IDS = ("com.tencent.", "com.electron.lark", "com.bytedance.macos.feishu", "com.larksuite.", "com.bytedance.ee.",
             "com.alibaba.dingtalk", "com.slack.", "com.tinyspeck.", "com.hnc.discord", "ru.keepcoder.telegram",
             "org.telegram.", "net.whatsapp.", "com.microsoft.teams", "us.zoom.", "com.skype.", "org.whispersystems.")
_CHAT_NAMES = ("wechat", "微信", "飞书", "feishu", "lark", "企业微信", "qq", "钉钉", "dingtalk")
_BUNDLE_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,254}")


def _bundle_id(app: Path) -> str:
    try:
        fd = os.open(app / "Contents/Info.plist", os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 4 << 20:
                return ""
            bid = plistlib.loads(f.read()).get("CFBundleIdentifier")
    except (OSError, ValueError, AttributeError, ExpatError):
        return ""
    return bid if isinstance(bid, str) and _BUNDLE_ID.fullmatch(bid) else ""


def _last_used_chunk(chunk: list[str], found: dict[str, float]) -> None:
    if not chunk:
        return
    try:
        proc = subprocess.run(["/usr/bin/mdls", "-raw", "-name", "kMDItemLastUsedDate", *chunk],
                              capture_output=True, text=True, errors="replace", timeout=15)
    except (OSError, subprocess.SubprocessError):
        return
    raw = proc.stdout
    if raw.endswith("\0"):
        raw = raw[:-1]
    values = raw.split("\0") if raw else []
    if proc.returncode == 0 and len(values) == len(chunk):
        for path, value in zip(chunk, values):
            try:
                found[path] = dt.datetime.strptime(value.strip(), "%Y-%m-%d %H:%M:%S %z").timestamp()
            except (ValueError, OverflowError):
                pass
        return
    if len(chunk) <= 1:
        return
    mid = len(chunk) // 2
    _last_used_chunk(chunk[:mid], found)
    _last_used_chunk(chunk[mid:], found)


def _last_used(paths: list[str]) -> dict[str, float]:
    """kMDItemLastUsedDate per application. (null) and anything unreadable are left out."""
    found: dict[str, float] = {}
    for i in range(0, len(paths), 40):
        _last_used_chunk(paths[i:i + 40], found)
    return found


def _usage_floor(bundle_id: str) -> float:
    """Newest sign of life. It proves recent use and never the opposite."""
    newest = 0.0
    for path in (HOME / "Library/Saved Application State" / (bundle_id + ".savedState"),
                 HOME / "Library/Preferences" / (bundle_id + ".plist")) if bundle_id else ():
        try:
            st = path.lstat()
        except OSError:
            continue
        if not stat.S_ISLNK(st.st_mode):
            newest = max(newest, st.st_mtime)
    return newest


def _usage_exempt(app: Path, bundle_id: str) -> str:
    """Why an application is not judged at all, or an empty string."""
    low, name = bundle_id.casefold(), app.stem.casefold()
    if name == "macpulse":
        return "本应用"
    if low.startswith("com.apple.") and not low.startswith(_OPTIONAL_IDS):
        return "系统应用"
    if low.startswith(_BROWSER_IDS):
        return "浏览器"
    if low.startswith(_CHAT_IDS) or name in _CHAT_NAMES:
        return "通讯软件"
    daemons = scan_safety.get_safety_policy()["protected_daemons"]
    if any(re.search(r"(?<![a-z0-9])" + re.escape(d.casefold()) + r"(?![a-z0-9])", text)
           for d in daemons for text in (low, name)):
        return "远程、网络或工作室服务"
    return "受保护" if scan_safety.user_protection(app) else ""


def _managed_app(app: Path) -> bool:
    """Installed by the system, the App Store or another user.

    The same test as the uninstaller's: a rename of someone else's bundle fails half way through.
    """
    try:
        return app.lstat().st_uid != os.getuid()
    except OSError:
        return False


def inspect_app_usage(applications: Path | None = None, now: float | None = None, *,
                      apps: list[str | Path] | None = None) -> dict[str, Any]:
    """Usage of installed .app bundles. Reports only, it never suggests deleting an application."""
    from targeted_cleanup import processes
    root, now = Path(applications or APPLICATIONS), time.time() if now is None else now
    root_spotlight = spotlight_status()
    out: dict[str, Any] = {"spotlight": root_spotlight, "dormant_days": DORMANT_DAYS, "apps": []}
    try:
        # One executable per line. A line has to begin with the bundle, /Volumes/X/Applications/A.app is another copy.
        running = "\n" + "\n".join(exe for _, exe, _ in processes())
    except (OSError, ValueError, subprocess.SubprocessError):
        running = None
    if apps is not None:
        seen_paths: set[str] = set()
        app_paths: list[Path] = []
        for entry in apps:
            p = Path(entry)
            sp = str(p)
            if sp not in seen_paths and p.is_dir():
                seen_paths.add(sp)
                app_paths.append(p)
    else:
        app_paths = sorted(p for p in root.glob("*.app") if p.is_dir())

    vol_spotlight_cache: dict[int, str] = {}
    for sys_root in ("/", "/System/Volumes/Data"):
        try:
            vol_spotlight_cache[os.stat(sys_root).st_dev] = root_spotlight
        except OSError:
            pass

    def _app_spotlight(real_path: str) -> str:
        try:
            dev = os.stat(real_path).st_dev
        except OSError:
            return "unknown"
        if dev not in vol_spotlight_cache:
            vol_spotlight_cache[dev] = _spotlight_for_mount(_mount_point(real_path))
        return vol_spotlight_cache[dev]

    rows = []
    query_paths: list[str] = []
    row_spotlights: list[str] = []
    for app in app_paths:
        bid = _bundle_id(app)
        reason = _usage_exempt(app, bid)
        real = os.path.realpath(app)  # A bundle kept on another disk is linked from here.
        if not reason and running is not None and any(f"\n{p}/" in running for p in (app, real)):
            reason = "正在运行"
        vol_spot = _app_spotlight(real) if not reason else root_spotlight
        if not reason and vol_spot == "enabled":
            query_paths.append(real)
        row_spotlights.append(vol_spot)
        rows.append(dict(path=str(app), real=real, name=app.stem, bundle_id=bid, status=USAGE_UNKNOWN, days=None, reason=reason,
                         managed=_managed_app(app)))
    # A disabled index keeps old answers around, so it is not asked at all.
    dates = _last_used(query_paths) if query_paths else {}
    for row, vol_spot in zip(rows, row_spotlights):
        if row["reason"]:
            row["status"] = USAGE_EXCLUDED
            continue
        used = dates.get(row["real"], 0.0) if vol_spot == "enabled" else 0.0
        floor = _usage_floor(row["bundle_id"])
        if not 978307200 <= used <= now + _APP_DAY:  # Before 2001 or in the future: not a date of use.
            used = 0.0
        if floor > now + _APP_DAY:
            floor = 0.0
        days = int(max(0.0, now - max(used, floor)) // _APP_DAY) if used or floor else None
        if days is not None and days < DORMANT_DAYS:
            row.update(status=USAGE_RECENT, days=days, reason="最近使用记录" if used >= floor else "状态或偏好文件近期有变化")
        elif used and running is not None and vol_spot == "enabled":
            row.update(status=USAGE_DORMANT, days=days, reason="Spotlight 使用记录")
        else:
            row["reason"] = ("进程检查失败" if used else "没有可用的使用记录" if vol_spot == "enabled" else
                             "Spotlight 索引已关闭、只读或状态不明")
    out["apps"] = rows
    out["counts"] = {s: sum(r["status"] == s for r in rows) for s in (USAGE_RECENT, USAGE_DORMANT, USAGE_UNKNOWN, USAGE_EXCLUDED)}
    out["libraries"] = creative_libraries(rows)
    return out


def usage_label(row: dict[str, Any]) -> str:
    return {USAGE_DORMANT: f"休眠 {row['days']} 天", USAGE_RECENT: "24 小时内用过" if row["days"] == 0 else f"{row['days']} 天内用过",
            USAGE_EXCLUDED: row["reason"]}.get(row["status"], "使用情况未知")


def _indexed_dir_snapshot(path: str, st: os.stat_result, max_age: float = 300.0) -> dict[str, Any] | None:
    if not DEFAULT_DB.is_file() or DEFAULT_DB.is_symlink() or DEFAULT_DB.parent.is_symlink():
        return None
    try:
        now = time.time()
        with IndexQuery(DEFAULT_DB) as index:
            meta = index.metadata()
            if int(meta.get("scan_gen", 0)) < 1 or not 0 <= now - float(meta.get("updated_at", 0)) <= max_age:
                return None
            rows = index.rows("SELECT dev,ino,subtree_bytes,errors,skipped_mounts FROM dirs WHERE path=?", (path,))
            if not rows:
                return None
            row = rows[0]
            if (row["dev"], row["ino"]) != (st.st_dev, st.st_ino):
                return None
            return {"physical_bytes": row["subtree_bytes"], "errors": row["errors"],
                    "skipped_mounts": row["skipped_mounts"], "truncated": False}
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error):
        return None


def creative_libraries(apps: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Shared sound libraries of the Apple music applications, listed apart from the applications themselves."""
    owners = [_CREATIVE_IDS[r["bundle_id"].casefold()] for r in apps if r["bundle_id"].casefold() in _SOUND_IDS]
    found = []
    for relative, title in (("Application Support/GarageBand", "库乐队 乐器与课程"),
                            ("Application Support/Logic", "Logic 与库乐队共用音色"),
                            ("Audio/Apple Loops", "Apple Loops 循环乐段")):
        path = SYSTEM_LIBRARY / relative
        try:
            st = path.lstat()
            if not stat.S_ISDIR(st.st_mode) or path.resolve(strict=True) != path or path.is_mount():
                continue
            snapshot = _indexed_dir_snapshot(str(path), st) or measure(str(path), {st.st_dev}, time.monotonic() + 5)
        except (OSError, ValueError):
            continue
        guarded = scan_safety.user_protection(path)
        found.append(dict(path=str(path), title=title, bytes=snapshot["physical_bytes"], used_by=owners,
                          partial=bool(snapshot.get("truncated") or snapshot.get("errors") or snapshot.get("skipped_mounts")),
                          writable=not guarded and os.access(path, os.W_OK | os.X_OK) and os.access(path.parent, os.X_OK),
                          guarded=guarded or ""))
    return found


def tool_read_app_config(target: str) -> dict[str, Any]:
    t = (target or "all").lower()
    out: dict[str, Any] = {"ok": True}
    if t in ("all", "ae", "after_effects", "adobe"):
        out["after_effects"] = inspect_ae_disk_cache_config()
    if t in ("all", "screencapture", "desktop"):
        out["screencapture"] = inspect_screencapture_config()
    if t in ("all", "chrome", "clones"):
        out["chrome_code_sign_clones"] = count_chrome_code_sign_clones()
    if t in ("all", "snapshots", "apfs"):
        out["local_snapshots"] = list_local_snapshots("/")
    return out


GIB = 1 << 30
UPDATE_MIN_FREE, UPDATE_TARGET_FREE = 45 * GIB, 50 * GIB


def run_root_cause_doctor(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """
    Deterministic Root-Cause Doctor: detects structural storage leaks on this Mac
    and produces concrete one-click or guided prescriptions (治本处方).
    """
    prescriptions: list[dict[str, Any]] = []
    if volume.get("path", "/") != "/":
        return []
    ext_vols = volume.get("other_volumes") or []
    best_ext = ext_vols[0] if ext_vols else None
    snaps = [s for s in volume.get("local_snapshots") or [] if isinstance(s, str)]
    os_update_snaps = [s for s in snaps if s.startswith("com.apple.os.update-") or "MSUPrepareUpdate" in s]
    tm_snaps = [s for s in snaps if s.startswith("com.apple.TimeMachine.")]

    # 0. A downloaded macOS update parks several GB in Preboot. Thinning Time Machine
    # snapshots cannot release it. Every sealed system has one com.apple.os.update-*
    # snapshot, so that name alone proves nothing without an oversized Preboot.
    preboot = volume.get("preboot_bytes") or 0
    prepared = bool(volume.get("msu_prepare_update_snapshots"))
    if prepared or (os_update_snaps and preboot >= 5_000_000_000):
        usage = f"Preboot 卷当前占用 {fmt_bytes(preboot)}" if preboot else "Preboot 卷占用暂未读取到"
        # Only an MSUPrepareUpdate snapshot proves a pending install. Size alone is a hint.
        title, evidence = (("macOS 更新已准备好待安装", "已检测到 MSUPrepareUpdate 快照，其中含已准备的系统更新")
                           if prepared else ("可能有待安装的 macOS 更新", "占用偏高，可能含已下载的系统更新，请先在软件更新中核对"))
        row = {
            "id": "fix_macos_pending_update",
            "severity": "high",
            "title": f"{title}（{usage}）",
            "detail": f"{usage}，{evidence}。如有待装更新，重启完成安装后可释放空间。"
                      "若暂不升级，请在软件更新的自动更新选项中关闭「自动下载新可用更新」，避免再次占用。"
                      "清理时间机器快照对这部分空间无效。",
            "action_type": "open_settings",
            "fix_id": "macos_software_update",
            "target_volume": "/",
            "target_label": "打开软件更新",
            "estimated_save_bytes": 0,
            "estimated_save_human": "安装完成后释放",
        }
        # An update needs room to unpack. Without it the restart can fail half way, so
        # the restart is not offered until the space is there.
        avail = volume.get("avail_bytes")
        if type(avail) is int and 0 <= avail < UPDATE_MIN_FREE:
            steps = [f"先清出 ≥50 GiB 可用空间（当前 {avail / GIB:.1f} GiB，还差 {UPDATE_TARGET_FREE / GIB - avail / GIB:.1f} GiB）",
                     "再重启完成系统更新", "重启后复检 mdutil -s /，确认 Spotlight 索引已恢复"]
            row.update(title=f"空间不足，暂不要重启更新（{usage}）", action_type="info", fix_id="", target_label="",
                       steps=steps, detail=" → ".join(f"{mark} {step}" for mark, step in zip("①②③", steps)) + "。"
                       + f"系统卷可用空间低于 45 GiB 时安装更新可能失败。{evidence}。清理时间机器快照对 Preboot 占用无效。")
        prescriptions.append(row)

    ae_cache_vol = next((v for v in ext_vols if "ae" in v["name"].lower() or "cache" in v["name"].lower()), best_ext)

    # 1. After Effects Disk Cache still writing to Macintosh HD while AE_Cache exists!
    ae_cache_item = next((it for it in items if it["path"].endswith("/Library/Caches/Adobe")), None)
    ae_cfg = inspect_ae_disk_cache_config() if ae_cache_item and ae_cache_vol else {}
    ae_on_sys = next((v for v in ae_cfg.get("versions", []) if v.get("on_system_drive") and v.get("enabled", True)), None)
    if ae_cache_item and ae_cache_item["physical_bytes"] >= 2_000_000_000 and ae_cache_vol and ae_on_sys:
        cur_folder = ae_on_sys["disk_cache_folder"]
        ver = ae_on_sys["version"]
        prescriptions.append(
            {
                "id": "fix_ae_disk_cache",
                "severity": "high",
                "title": f"治本：AE {ver} 磁盘缓存仍指向主盘（当前占 {ae_cache_item['size_human']}）",
                "detail": f"检测到配置路径为 {tilde_path(cur_folder)}，而外接盘 {ae_cache_vol['name']} 还剩 {ae_cache_vol['avail_human']}。请保留原文件，核对渲染任务、挂载稳定性和目标容量后再决定是否修改后续写入位置。",
                "action_type": "apply_fix",
                "fix_id": "ae_disk_cache",
                "target_volume": ae_cache_vol["path"],
                "target_label": f"改指 {ae_cache_vol['name']} 盘",
                "estimated_save_bytes": ae_cache_item["physical_bytes"],
                "estimated_save_human": ae_cache_item["size_human"],
            }
        )

    # 2. macOS screencapture saving huge .mov files directly to ~/Desktop
    desktop_videos = [
        it for it in items
        if it["path"].startswith(f"{HOME_STR}/Desktop/") and it["path"].lower().endswith((".mov", ".mp4"))
    ]
    desktop_vid_bytes = sum(it["physical_bytes"] for it in desktop_videos)
    sc_cfg = inspect_screencapture_config() if desktop_vid_bytes >= 3_000_000_000 and best_ext else {}
    if desktop_vid_bytes >= 3_000_000_000 and best_ext and sc_cfg.get("is_desktop_default"):
        prescriptions.append(
            {
                "id": "fix_screencapture_loc",
                "severity": "high",
                "title": f"治本：系统录屏默认落盘桌面（已堆积 {fmt_bytes(desktop_vid_bytes)}）",
                "detail": f"macOS 截屏/录屏当前保存在主盘桌面。一键改存至 {best_ext['name']}/ScreenRecordings（该盘剩 {best_ext['avail_human']}），以后录屏不再挤爆主盘。",
                "action_type": "apply_fix",
                "fix_id": "screencapture_location",
                "target_volume": best_ext["path"],
                "target_label": f"录屏改存 {best_ext['name']}",
                "estimated_save_bytes": desktop_vid_bytes,
                "estimated_save_human": fmt_bytes(desktop_vid_bytes),
            }
        )

    # 3. Huge ~/.Trash holding APFS blocks hostage!
    trash_b = int(volume.get("trash_bytes") or 0)
    if trash_b >= 2_000_000_000:
        names, recent, complete = recent_trash_files()
        warning = (f"注意，其中有 {recent} 个媒体或代码文件在近 72 小时内改动或移入，如 "
                   + "、".join(redact_wxid(n) for n in names) + "，请先确认不再需要。" if recent else
                   "" if complete else "未能读取全部废纸篓内容，请自行核对近期文件。")
        prescriptions.append(
            {
                "id": "fix_empty_trash",
                "severity": "medium",
                "title": f"注意：废纸篓中仍占着 {fmt_bytes(trash_b)} 物理空间未释放",
                "detail": warning + "移入废纸篓只是改名移动，不会增加可用空间。清空前请检查是否仍需还原。"
                          "快照或共享块可能影响实际释放量。",
                "action_type": "open_trash",
                "fix_id": "open_trash",
                "target_volume": "/",
                "target_label": "打开废纸篓检查",
                "estimated_save_bytes": trash_b,
                "estimated_save_human": fmt_bytes(trash_b),
            }
        )

    # 4. Time Machine local snapshots only. Update snapshots are handled above.
    if len(tm_snaps) >= 2 and volume.get("used_pct", 0) >= 75:
        prescriptions.append(
            {
                "id": "fix_tm_snapshots",
                "severity": "low",
                "title": f"时间机器本地快照（当前存在 {len(tm_snaps)} 个）",
                "detail": "仅统计 Time Machine 快照，不含系统更新快照。快照可能保留旧数据，用于误删后的恢复。无法按快照数量推断可释放空间，请保留恢复点。",
                "action_type": "info",
                "fix_id": "",
                "target_volume": "/",
                "target_label": "",
                "estimated_save_bytes": 0,
                "estimated_save_human": "按需释放",
            }
        )

    # 5. Chrome APFS code_sign_clone informational note (so user understands why du lied)
    clones = count_chrome_code_sign_clones()
    if clones >= 50:
        prescriptions.append(
            {
                "id": "info_chrome_clones",
                "severity": "info",
                "title": f"检测到 Chrome 签名克隆目录下有 {clones} 项",
                "detail": "扫描已跳过匹配的签名克隆目录。共享数据块的独占空间无法按文件大小直接推断。",
                "action_type": "info",
                "fix_id": "",
                "target_volume": "/",
                "target_label": "",
                "estimated_save_bytes": 0,
                "estimated_save_human": "",
            }
        )

    def advise(row_id, severity, title, detail, action="info", fix_id="", label=""):
        prescriptions.append({"id": row_id, "severity": severity, "title": title, "detail": detail,
                              "action_type": action, "fix_id": fix_id, "target_volume": "/", "target_label": label,
                              "estimated_save_bytes": 0, "estimated_save_human": ""})

    # 6. Chrome keeps the old framework until every process of it has quit.
    versions = chrome_framework_versions()
    if len(versions) > 1:
        advise("info_chrome_versions", "low", f"Chrome 内并存 {len(versions)} 个版本（{'、'.join(versions[:3])}）",
               "更新已下载，旧版本仍在运行。请按 Cmd+Q 完全退出 Chrome 后重新打开，由 Chrome 自行合并。请勿手动删除版本目录。")

    if chrome_local_state()["background"] is True:
        advise("info_chrome_background", "low", "Chrome 关闭窗口后仍在后台运行",
               "可在 chrome://settings/system 关闭「关闭 Google Chrome 后继续运行后台应用」，减少常驻内存与缓存写入。"
               "MacPulse 不改动 Chrome 设置，也不会触碰飞书的 IndexedDB 与 Local Storage。")

    # 6b. Software encoding on a Mac with a media engine.
    encoders = software_encoders()
    if encoders and (encoders["software"] or encoders["jobs"] >= 3 and 0 < encoders["ram_bytes"] <= 16 * GIB):
        count = (f"{encoders['software']} 个 ffmpeg 正在用 libx264 / libx265 软件编码" if encoders["software"] else
                 f"16 GB 内存的机器上同时运行 {encoders['jobs']} 个 ffmpeg")
        advise("info_render_encoder", "medium", f"渲染医生：{count}",
               "预览建议改用硬件编码 -c:v h264_videotoolbox -q:v 78 -vf setparams=color_primaries=bt709:color_trc=bt709:"
               "colorspace=bt709:range=tv。母带保留 libx264 -crf 16，并写入 BT.709 四件套 -color_primaries bt709 "
               "-color_trc bt709 -colorspace bt709 -color_range tv，同一时间只跑一个进程，各用独立的 mkdtemp 目录。"
               "正在进行的任务可在进程抽屉选择「后台降级」退居能效核，不会中断，请勿强行结束。")

    # 7. Spotlight. Guidance only, MacPulse never changes indexing.
    load, folders = render_temp_load(items)
    abnormal = spotlight_status() == "abnormal"
    if abnormal or load >= RENDER_LOAD_BYTES:
        title = ("Spotlight 索引已关闭或状态异常" if abnormal else
                 f"渲染临时目录占用 {fmt_bytes(load)}，可移出 Spotlight 索引")
        detail = "搜索结果可能不完整，请在 Spotlight 设置中核对。" if abnormal else ""
        if folders:
            detail += f"可在 Spotlight 的「搜索隐私」中加入 {tilde_path(folders[0])}，减少渲染期间的反复索引。"
        advise("info_spotlight", "medium" if abnormal else "low", title, detail +
               "如要使用 .metadata_never_index，只可放在渲染专用的空临时目录，切勿放入工程根目录。",
               "open_settings", "spotlight_privacy", "打开 Spotlight 设置")

    # 7b. Window effects. The state is read, the switch stays with the user.
    effects = accessibility_effects()
    if None not in effects.values():
        clear, motion = effects["reduce_transparency"], effects["reduce_motion"]
        state = f"减少透明度{'已开启' if clear else '未开启'}，减弱动态效果{'已开启' if motion else '未开启'}"
        if clear and motion:
            advise("info_window_effects", "info", f"界面特效已精简：{state}",
                   "窗口合成的图形开销已降低，无需处理。MacPulse 面板已随之改用实色高对比背景。")
        else:
            advise("info_window_effects", "low", f"可精简界面特效：{state}",
                   "长期渲染或远程控制的 Mac mini 可在 系统设置 → 辅助功能 的「显示」与「动态效果」中开启，减少 WindowServer "
                   "的模糊与动画合成。只影响外观，随时可关，不影响渲染结果。MacPulse 只读取状态，不代为修改。",
                   "open_settings", "accessibility_effects", "打开辅助功能")

    # 8. Finder metadata on shared volumes. Reversible, offered only with a NAS mounted.
    tweak = network_store_tweak()
    if tweak == "off" and volume.get("smbfs_targets"):
        advise("fix_network_stores", "low", "访达会在 NAS 上写入 .DS_Store",
               "可停止在网络盘生成 .DS_Store，减少共享目录里的零碎文件。原设置会先备份，可随时恢复。重新登录后生效。",
               "apply_fix", DS_TWEAK_ID, "停止写入")
    elif tweak == "revertible":
        advise("revert_network_stores", "info", "已停止在 NAS 上写入 .DS_Store",
               "由 MacPulse 设置，原值已备份。恢复后需重新登录才会生效。", "revert_fix", DS_TWEAK_ID, "恢复原设置")

    # 9. Official whitelisted cleanup commands (only when scan items exist; each requires user confirmation).
    if items:
        def _dir_size_fast(target: Path, limit_entries: int = 4000) -> int:
            if not target.is_dir() or target.is_symlink():
                return 0
            total, count = 0, 0
            try:
                for root_dir, _dirs, files in os.walk(target, followlinks=False):
                    for name in files:
                        count += 1
                        if count > limit_entries:
                            return total
                        try:
                            total += os.lstat(os.path.join(root_dir, name)).st_blocks * 512
                        except OSError:
                            pass
            except OSError:
                return 0
            return total

        home_now = Path.home()
        # 9a. Unavailable Xcode iOS Simulators
        sim_dir = home_now / "Library/Developer/CoreSimulator/Devices"
        if sim_dir.is_dir() and os.path.isfile("/usr/bin/xcrun"):
            try:
                sel = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, timeout=3)
                dev_dir = (sel.stdout or "").strip()
                if sel.returncode == 0 and dev_dir and os.path.isfile(os.path.join(dev_dir, "usr/bin/simctl")):
                    sim_p = subprocess.run(["/usr/bin/xcrun", "simctl", "list", "devices", "unavailable"],
                                           capture_output=True, text=True, timeout=4)
                    unavail_lines = [ln for ln in (sim_p.stdout or "").splitlines()
                                     if "(" in ln and ")" in ln and not ln.strip().startswith("--")]
                    if sim_p.returncode == 0 and unavail_lines:
                        prescriptions.append({
                            "id": "cmd_xcode_sim_unavailable", "severity": "medium",
                            "title": f"发现 {len(unavail_lines)} 个不可用的 Xcode 模拟器设备",
                            "detail": "旧版 Xcode 留下的不可用模拟器不会再被启动，可由官方 xcrun simctl 安全移除。",
                            "action_type": "run_cmd", "fix_id": "xcode_sim_unavailable",
                            "target_volume": "/", "target_label": "清理不可用模拟器",
                            "estimated_save_bytes": 0, "estimated_save_human": "按实际释放",
                        })
            except (OSError, subprocess.SubprocessError):
                pass

        # 9b. uv / pip / Homebrew official cache cleanup
        uv_bytes = _dir_size_fast(home_now / ".cache/uv")
        if uv_bytes >= 100_000_000 and any(os.path.isfile(p) and os.access(p, os.X_OK) for p in (
                str(home_now / ".local/bin/uv"), "/opt/homebrew/bin/uv", "/usr/local/bin/uv", str(home_now / ".cargo/bin/uv"))):
            prescriptions.append({
                "id": "cmd_uv_cache_clean", "severity": "low",
                "title": f"Python uv 包缓存占用约 {fmt_bytes(uv_bytes)}",
                "detail": "uv 下载的离线包缓存可安全清理，不影响已建好的虚拟环境，下次安装依赖时会按需重新下载。",
                "action_type": "run_cmd", "fix_id": "uv_cache_clean",
                "target_volume": "/", "target_label": "清理 uv 缓存",
                "estimated_save_bytes": uv_bytes, "estimated_save_human": fmt_bytes(uv_bytes),
            })

        pip_bytes = max(_dir_size_fast(home_now / "Library/Caches/pip"), _dir_size_fast(home_now / ".cache/pip"))
        if pip_bytes >= 100_000_000:
            prescriptions.append({
                "id": "cmd_pip_cache_purge", "severity": "low",
                "title": f"Python pip 缓存占用约 {fmt_bytes(pip_bytes)}",
                "detail": "pip 历史 wheel/下载缓存可安全清理，不影响已安装的 Python 包。",
                "action_type": "run_cmd", "fix_id": "pip_cache_purge",
                "target_volume": "/", "target_label": "清理 pip 缓存",
                "estimated_save_bytes": pip_bytes, "estimated_save_human": fmt_bytes(pip_bytes),
            })

        brew_bytes = _dir_size_fast(home_now / "Library/Caches/Homebrew")
        if brew_bytes >= 100_000_000 and any(os.path.isfile(p) and os.access(p, os.X_OK)
                                             for p in ("/opt/homebrew/bin/brew", "/usr/local/bin/brew")):
            prescriptions.append({
                "id": "cmd_brew_cleanup", "severity": "low",
                "title": f"Homebrew 下载缓存占用约 {fmt_bytes(brew_bytes)}",
                "detail": "可运行 brew cleanup --prune=all -s 清理旧版安装缓存，不影响当前正在运行的软件与服务。",
                "action_type": "run_cmd", "fix_id": "brew_cleanup",
                "target_volume": "/", "target_label": "清理 Homebrew 缓存",
                "estimated_save_bytes": brew_bytes, "estimated_save_human": fmt_bytes(brew_bytes),
            })

    # 10. Large APFS purgeable space note
    purgeable_b = volume.get("purgeable_bytes")
    if isinstance(purgeable_b, int) and purgeable_b >= 5_000_000_000:
        advise("info_purgeable_space", "info", f"系统盘含 {fmt_bytes(purgeable_b)} APFS 可清除空间",
               "这部分空间由 macOS 按需自动回收（如本地缓存/系统副本），访达与终端 df 口径差异通常源于此。")

    return prescriptions


# D6 reads existing M1/M2 databases. It never starts an index refresh, app
# discovery, application removal, database maintenance or a transfer.
CONFIG_TARGETS = frozenset(("all", "ae", "after_effects", "adobe", "screencapture",
                            "desktop", "chrome", "clones", "snapshots", "apfs"))
GRAPH_DB = DEFAULT_DB.with_name("app_graph.sqlite")


def _database(path):
    db = Path(path)
    if db.is_symlink() or db.parent.is_symlink() or not db.is_file():
        raise ValueError("index_unavailable")
    return db


def tool_query_tree(path, top_k=6, *, db_path=DEFAULT_DB, snapshot=None):
    """Keep the legacy scan-local projection as the bounded fallback."""
    target = _expand_user_safe(path)
    try:
        measured = indexed_subtree(target, top_k, 0, _database(db_path), max_age=300)
        return {**subtree_result(measured, top_k), "source": "disk_index"}
    except (ValueError, KeyError, OSError, sqlite3.Error):
        if snapshot is not None:
            return {**subtree_result(snapshot, top_k), "source": "snapshot"}
        return tool_inspect_subtree(target, top_k, min_mb=0, db_path=db_path)


def _evidence(key, rows, facts):
    """Rows with their coverage. Finding nothing in an incomplete search is no evidence at all."""
    return {"ok": bool(rows) or facts["complete"], key: rows, "coverage": facts}


def tool_find_files(path, query="", min_bytes=0, top_k=6, *, db_path=DEFAULT_DB):
    """Literal substring filtering with bound parameters. No SQL or shell patterns."""
    if query and blocked_name(query):
        raise ValueError("invalid_filter")
    page = min(64, 4*top_k)
    with IndexQuery(_database(db_path)) as index:
        found = index.largest_files_meta("path,logical_bytes,physical_bytes,mtime", _expand_user_safe(path), min_bytes,
                                         "instr(lower(path),lower(?))>0", (query,), page)
    files = [r for r in found["items"] if not is_blocked_sensitive_path(r["path"])][:top_k]
    return _evidence("files", files, page_coverage(found, len(found["items"]) < page or len(files) >= top_k))


def tool_inspect_growth_diff(*, db_path=DEFAULT_DB):
    rows = inspect_growth_diff(_database(db_path), partial=True)
    return _evidence("growth", [row for row in rows if not is_blocked_sensitive_path(row["path"])], rows.coverage)


def tool_inspect_app_footprint(path, *, db_path=GRAPH_DB):
    """Return counts for the specified application, not its identifiers or receipts."""
    with IndexQuery(_database(db_path)) as graph, graph.snapshot():
        rows = graph.rows("""
            SELECT app_id,is_system,team_id <> '' AS signed_team,
                (SELECT count(*) FROM apps AS peer WHERE peer.team_id <> ''
                    AND peer.team_id=a.team_id AND peer.app_id<>a.app_id) AS team_refcount,
                (SELECT count(*) FROM app_aliases WHERE app_id=a.app_id) AS aliases,
                (SELECT count(*) FROM app_symlinks WHERE app_id=a.app_id) AS symlinks,
                (SELECT count(*) FROM launchd WHERE app_id=a.app_id) AS launchd,
                (SELECT count(*) FROM login_items WHERE app_id=a.app_id) AS login_items,
                (SELECT count(DISTINCT y.path) FROM app_aliases x
                    JOIN app_support_tokens y ON x.alias=y.token WHERE x.app_id=a.app_id) AS support
            FROM apps AS a WHERE a.path=?
        """, (path,))
        if not rows:
            return {"ok": False, "error": "app_not_indexed"}
        meta = dict(graph.rows("SELECT key,value FROM graph_meta"))
        detail = dict(rows[0])
        detail.pop("app_id")
        return {"ok": True, **detail, "btm_available": meta.get("btm_available") == 1,
                "complete": meta.get("complete") == 1}


def tool_find_orphan_remnants(top_k=6, *, db_path=GRAPH_DB, index_db_path=DEFAULT_DB):
    # Same anti-join as mp_app_graph orphans. A cache miss is never a deletion verdict.
    with IndexQuery(_database(db_path)) as graph:
        rows = graph.rows("""
            SELECT s.path FROM app_support s WHERE s.kind='Application Support' AND NOT EXISTS(
                SELECT 1 FROM app_support_tokens t JOIN app_aliases a ON a.alias=t.token WHERE t.path=s.path)
            ORDER BY s.name LIMIT 200
        """)
    visible = [r["path"] for r in rows if not is_blocked_sensitive_path(r["path"])]
    sizes: dict[str, int] = {}
    try:
        with IndexQuery(_database(index_db_path)) as idx:
            for p in visible:
                hit = idx.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (p,))
                if hit:
                    sizes[p] = hit[0][0]
    except (OSError, ValueError, sqlite3.Error):
        pass
    visible.sort(key=lambda p: (-sizes.get(p, 0), p.casefold()))
    picked = visible[:top_k]
    return {"ok": True,
            "orphans": [redact_wxid(tilde_path(p)) for p in picked],
            "orphan_sizes": {redact_wxid(tilde_path(p)): sizes[p] for p in picked if sizes.get(p, 0) > 0}}


def tool_explain_unattributed(volume, ledger):
    if not isinstance(volume, dict) or not isinstance(ledger, dict):
        return {"ok": False, "error": "ledger_unavailable"}
    gap = ledger.get("unattributed_bytes")
    snaps = volume.get("local_snapshots") or []
    if type(gap) is not int or not 0 <= gap < 2**64 or not isinstance(snaps, list):
        return {"ok": False, "error": "ledger_unavailable"}
    purgeable = volume.get("purgeable_bytes")
    fda = volume.get("fda_granted")
    return {"ok": True, "unattributed_bytes": gap,
            "snapshots": len(snaps),
            "snapshots_complete": volume.get("snapshots_complete") is True,
            "fda_granted": fda if type(fda) is bool else None,
            "purgeable_bytes": purgeable if type(purgeable) is int and 0 <= purgeable < 2**64 else None}


def tool_get_mounted_volumes(volume):
    # Reuse the selected scan's APFS/SMB observation. Resolve fresh if this
    # caller has no volume snapshot. Never treat SMB as a local move target.
    mounts = volume.get("other_volumes")
    if not isinstance(mounts, list):
        mounts = get_mounted_external_volumes()
    available = [m["avail_bytes"] for m in mounts if isinstance(m, dict)
                 and type(m.get("avail_bytes")) is int and m["avail_bytes"] >= 0]
    return {"ok": True, "local": len(available), "max_avail_bytes": max(available, default=0),
            "smb_archive": len(volume.get("smbfs_targets") or [])}
