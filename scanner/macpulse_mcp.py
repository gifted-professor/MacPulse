#!/usr/bin/env python3
"""Local JSON-RPC MCP server. Numeric telemetry, metadata and review-only plans."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import closing, contextmanager
import ctypes as ct
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import time
import uuid

import advice_reviewer
from agent_tools import run_root_cause_doctor
from apfs_ledger import (_parse_mount_fs_types, build_closed_ledger, fmt_bytes,
                         get_mounted_external_volumes, get_volume_overview)
from index_query import (SF_DATALESS, IndexQuery, StaleIndex, canonical_path, coverage, inspect_growth_diff, page_coverage,
                         tree_coverage, volume_index_path, volume_root)
import local_context
from native_helpers import helper_path
from path_privacy import blocked_name, is_blocked_sensitive_path, redact_tree, redact_wxid
from scan_safety import (check_dir_offload, check_file, collect_safety_context, dir_action,
                         evaluate_safety, file_action, is_package_path, path_is_same_or_inside, require_native_idle)
from scan_tree import file_identity
import session_context
import targeted_cleanup as targeted
import user_memory

CACHE = Path.home() / ".cache/macpulse"
INDEX = CACHE / "disk_index.sqlite"
GRAPH = CACHE / "app_graph.sqlite"
NOFOLLOW = getattr(os, "O_NOFOLLOW_ANY", 0x20000000)
MAX_PLANS, TTL = 32, 600
MAX_PLAN_ENTRIES = MAX_PLANS * 4
MAX_FRAME = 128 * 1024
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
_SUPPORTED_PROTOCOL_VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")
_DEFAULT_PROTOCOL_VERSION = "2025-06-18"
_NO_STRUCTURED_CONTENT_VERSIONS = frozenset({"2024-11-05", "2025-03-26"})
VERDICT_TAGS = {"obsolete": "obsolete_candidate", "archive": "archive_candidate",
                "cache": "regenerable_cache", "review": "needs_review"}
_LOCAL_ERRORS = (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RuntimeError,
                 sqlite3.Error, subprocess.SubprocessError)


def server_version():
    folder = Path(__file__).resolve().parent
    for path in (folder / "VERSION", folder.parent / "VERSION"):
        try:
            st = path.lstat()
            if stat.S_ISREG(st.st_mode) and 0 < st.st_size <= 64:
                value = path.read_text(encoding="ascii").strip()
                if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value):
                    return value
        except (OSError, ValueError):
            continue
    return "5.0.1"


class Denied(ValueError):
    pass


def require(ok):
    if not ok:
        raise Denied


def safe_path(value):
    require(isinstance(value, str) and not is_blocked_sensitive_path(value))
    path = os.path.normpath(os.path.expanduser(value))
    resolved = os.path.realpath(path)
    require(redact_wxid(path) == path and redact_wxid(resolved) == resolved)
    # Recheck the normalized spelling used in SQL, not only its input alias.
    if path != value and not value.startswith("~"):
        require(not is_blocked_sensitive_path(path))
    require(not is_blocked_sensitive_path(resolved))
    return path


def indexed_path(value):
    """The spelling the index uses. APFS ignores case, so /applications has to become /Applications.

    The name on disk is screened again, as it may differ from the one that was asked for.
    """
    path = canonical_path(safe_path(value))
    require(not is_blocked_sensitive_path(path) and redact_wxid(path) == path)
    return path


def private_cache():
    st = CACHE.lstat()
    require(stat.S_ISDIR(st.st_mode) and CACHE.resolve(strict=True) == CACHE and
            st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == 0o700)


def database(path):
    private_cache()
    for suffix in ("", "-wal", "-shm", "-journal"):
        try:
            st = os.lstat(str(path) + suffix)
        except FileNotFoundError:
            if not suffix:
                raise
            continue
        require(stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and st.st_nlink == 1)
    return path


def index_for(path):
    """The private index that covers a canonical path, on the system volume or a mounted external disk."""
    mount = volume_root(path)
    if mount == "/":
        return database(INDEX)
    own = volume_index_path(mount, CACHE)
    for candidate in (own, INDEX):
        try:
            with IndexQuery(database(candidate)) as db:
                root = db.metadata().get("root_path")
        except FileNotFoundError:
            continue
        except sqlite3.OperationalError:
            root = None
        # The main index knows this mount point only as an empty folder, unless it was built for this disk.
        if root == mount or candidate is INDEX and (root is None or path_is_same_or_inside(root, mount)):
            return candidate
    raise StaleIndex("no index for this volume")


# The v4 slot preserves the original 320-byte prefix. A zero-initialized
# Slot also works with older native libraries that copy only that prefix.
# Native C verifies the extension belongs to the current writer epoch.
class Quota(ct.Structure):
    _fields_ = [("available", ct.c_uint32), ("stale", ct.c_uint32),
                ("used_pct", ct.c_float), ("secondary_used_pct", ct.c_float),
                ("reset_time", ct.c_int64), ("secondary_reset_time", ct.c_int64),
                ("has_secondary", ct.c_uint32), ("window_mins", ct.c_uint32)]


POOLS = ("claude", "codex", "agy_gemini", "agy_3p")


class Slot(ct.Structure):
    _fields_ = [
        ("seq_written", ct.c_uint64), ("updated_uptime_ns", ct.c_uint64), ("wall_epoch_ms", ct.c_uint64),
        ("cpu_total_pct", ct.c_float), ("cpu_super_pct", ct.c_float), ("cpu_eff_pct", ct.c_float),
        ("gpu_util_pct", ct.c_float), ("mem_used_bytes", ct.c_uint64), ("mem_total_bytes", ct.c_uint64),
        ("swap_used_bytes", ct.c_uint64), ("net_rx_bps", ct.c_double), ("net_tx_bps", ct.c_double),
        ("nvme_read_bps", ct.c_uint64), ("nvme_write_bps", ct.c_uint64),
        ("health_level", ct.c_uint32), ("volume_count", ct.c_uint32),
        ("gpu_alloc_bytes", ct.c_uint64), ("top_proc_phys_footprint", ct.c_uint64),
        ("disk_total_bytes", ct.c_uint64), ("disk_available_bytes", ct.c_uint64),
        ("swap_total_bytes", ct.c_uint64), ("memory_pressure", ct.c_uint32),
        ("gpu_available", ct.c_uint32), ("nvme_available", ct.c_uint32),
        ("footprint_available", ct.c_uint32), ("quotas", Quota * 4),
        ("cpu_wall_ms", ct.c_uint64), ("gpu_wall_ms", ct.c_uint64),
        ("pressure_wall_ms", ct.c_uint64), ("sample_epoch", ct.c_uint64),
        ("health_warn_mask", ct.c_uint32), ("health_crit_mask", ct.c_uint32),
        ("health_epoch", ct.c_uint64), ("reserved", ct.c_uint8 * (8192-368)),
    ]


def library():
    if (ct.sizeof(Slot) != 8192 or Slot.quotas.offset != 160 or Slot.cpu_wall_ms.offset != 320 or
            Slot.gpu_wall_ms.offset != 328 or Slot.pressure_wall_ms.offset != 336 or
            Slot.sample_epoch.offset != 344 or Slot.health_warn_mask.offset != 352 or
            Slot.health_crit_mask.offset != 356 or Slot.health_epoch.offset != 360 or
            Slot.reserved.offset != 368):
        raise ValueError
    scanner = Path(__file__).resolve().parent
    contents = scanner.parent.parent
    require(contents.name == "Contents" and scanner.parent.name == "Resources")
    path = contents / "Frameworks/libmp_shm.dylib"
    require(path.is_file() and path.resolve(strict=True) == path)
    lib = ct.CDLL(str(path))
    lib.mp_shm_open_ro.argtypes = [ct.c_char_p]
    lib.mp_shm_open_ro.restype = ct.c_void_p
    lib.mp_shm_close_ro.argtypes = [ct.c_void_p]
    lib.mp_shm_close_ro.restype = None
    lib.mp_shm_read_slot.argtypes = [ct.c_void_p, ct.POINTER(Slot), ct.POINTER(ct.c_int)]
    lib.mp_shm_read_slot.restype = ct.c_int
    return lib


class Telemetry:
    """One read-only mapping per stdio session; reopen on inode changes."""
    def __init__(self):
        self.lib = self.view = self.identity = None

    def close(self):
        if self.view:
            self.lib.mp_shm_close_ro(self.view)
            self.view = self.identity = None

    def read(self):
        unavailable = {"ok": False, "stale": True, "status": "unavailable"}
        path = CACHE / "telemetry.shm"
        try:
            st = path.lstat()
        except FileNotFoundError:
            self.close()
            return unavailable
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                and stat.S_IMODE(st.st_mode) == 0o600)
        if st.st_size == 0:
            self.close()
            return unavailable
        require(st.st_size == 36864)
        if self.identity != (st.st_dev, st.st_ino):
            self.close()
            private_cache()
            if not self.lib:
                self.lib = library()
            self.view = self.lib.mp_shm_open_ro(os.fsencode(path))
            if not self.view:
                return unavailable
            self.identity = (st.st_dev, st.st_ino)
        slot, stale = Slot(), ct.c_int(1)
        rc = self.lib.mp_shm_read_slot(self.view, ct.byref(slot), ct.byref(stale))
        if rc:
            return unavailable
        fields = {key: getattr(slot, key) for key, _ in Slot._fields_
                  if key not in ("quotas", "sample_epoch", "health_epoch", "reserved")}
        fields["ai_quota"] = {
            pool: {k: getattr(q, k) for k, _ in Quota._fields_} for pool, q in zip(POOLS, slot.quotas)
        }
        fields.update(ok=True, stale=bool(stale.value), cpu_pct=slot.cpu_total_pct, version=4)
        return fields


# Numeric allowlists prevent leaks from arbitrary index columns, including
# legacy serialized largest_files, probe messages, names and untrusted ext.
DIR_FIELDS = ("dir_id", "subtree_bytes", "subtree_files", "subtree_dirs", "subtree_logical_bytes",
              "newest_mtime", "oldest_mtime", "errors", "skipped_mounts")
FILE_FIELDS = ("physical_bytes", "logical_bytes", "mtime")
GROWTH_FIELDS = ("subtree_bytes", "previous_bytes", "delta")


def project(rows, fields, limit, root=None):
    result = []
    for row in rows:
        data = dict(row)
        path = data.get("path")
        if (not isinstance(path, str) or not path.startswith("/") or is_blocked_sensitive_path(path)
                or (root and not path.startswith(root.rstrip("/") + "/"))):
            continue
        # Multi-linked inodes may also have a credential path outside this subtree.
        if fields is FILE_FIELDS and data.get("nlink", 1) != 1:
            continue
        item = {k: data[k] for k in fields if type(data.get(k)) is int}
        item["path"] = redact_wxid(path)
        item["is_package"] = bool(data.get("is_package") or is_package_path(path))
        result.append(item)
        if len(result) == limit:
            break
    return result


def disk_tree(path, limit=20):
    root = indexed_path(path)
    page = min(limit * 3, 300)
    with IndexQuery(index_for(root)) as db, db.snapshot():
        scan_gen = db.scan_gen()
        node = db.directory(root)
        folders, files = db.children(node["dir_id"], page)
    # No filesystem checks under a WAL cursor. Rebuild file details from
    # independently screened rows, never propagate an embedded child list.
    visible = project([node], DIR_FIELDS, 1)
    require(visible)
    children = project(folders, DIR_FIELDS, limit, root)
    largest = project(files, FILE_FIELDS, limit, root)
    facts = tree_coverage(node, len(folders) + len(files), scan_gen)
    full = all(len(rows) < page or len(shown) == limit for rows, shown in ((folders, children), (files, largest)))
    return {**visible[0], "children": children, "largest_files": largest, "coverage": page_coverage(facts, full)}


def find_files(path="/", pattern="*", min_bytes=0, limit=20):
    root = indexed_path(path)
    require(not blocked_name(pattern))
    page = min(limit * 3, 300)
    with IndexQuery(index_for(root)) as db:
        # SQLite GLOB '*' also spans '/'. Only match a basename, and keep
        # masked names out of the predicate so guesses cannot act as an oracle.
        def visible_name(p):
            name = os.path.basename(p)
            return name if redact_wxid(name) == name else None
        db.db.create_function("visible_name", 1, visible_name, deterministic=True)
        found = db.largest_files_meta("path,physical_bytes,logical_bytes,mtime,nlink", root, min_bytes,
                                      "(?='*' OR visible_name(path) GLOB ?)", (pattern, pattern), page)
    files = project(found["items"], FILE_FIELDS, limit, root)
    return {"files": files, "coverage": page_coverage(found, len(found["items"]) < page or len(files) == limit)}


def growth_diff(from_day=None, to_day=None, limit=20):
    rows = inspect_growth_diff(database(INDEX), from_day, to_day, partial=True)
    growth = project(rows, GROWTH_FIELDS, limit)
    return {"growth": growth, "coverage": page_coverage(rows.coverage, len(rows) < 20 or len(growth) == min(limit, 20))}


def app_remnants(limit=20):
    with IndexQuery(database(GRAPH)) as db:
        rows = db.rows("""
            SELECT s.path FROM app_support s WHERE s.kind='Application Support' AND NOT EXISTS(
                SELECT 1 FROM app_support_tokens t JOIN app_aliases a ON a.alias=t.token WHERE t.path=s.path
            ) ORDER BY s.name LIMIT ?
        """, (min(limit * 6, 300),))
    sizes = {}
    try:
        with IndexQuery(database(INDEX)) as idx:
            for r in rows:
                p = r["path"]
                if not is_blocked_sensitive_path(p):
                    hit = idx.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (p,))
                    if hit:
                        sizes[p] = hit[0][0]
    except _LOCAL_ERRORS:
        pass
    enriched = [dict(r, subtree_bytes=sizes[r["path"]]) if r["path"] in sizes else dict(r) for r in rows]
    enriched.sort(key=lambda r: (-sizes.get(r["path"], 0), r["path"].casefold()))
    return {"remnants": project(enriched, ("subtree_bytes",), limit), "review_only": True}


def _uint(value):
    return value if type(value) is int and 0 <= value < 1 << 63 else 0


def _visible(path):
    return (isinstance(path, str) and path.startswith("/") and not is_blocked_sensitive_path(path)
            and not session_context.is_credential_path(path))


def _display(path):
    return redact_tree(path, str(Path.home()))


def _keep_index():
    """Only protection matters here. Obsolescence is never a grant to propose an action."""
    try:
        return user_memory.MemoryIndex(r for r in user_memory.load_memories() if r["intent"] == user_memory.KEEP)
    except _LOCAL_ERRORS:
        return None


def _kept(path, index, deadline):
    if index is None:
        return True
    if not index.keeps:
        return False
    if time.monotonic() >= deadline:
        return True
    try:
        mark = user_memory.resolve_memory_for_path(path, memories=index, deadline=deadline, persist_invalidation=False)
        return bool(mark and (mark.get("intent") == user_memory.KEEP or mark.get("kept_below")))
    except _LOCAL_ERRORS:
        return True


def _read_scan_file(name):
    fd = os.open(CACHE / name, os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW)
    with os.fdopen(fd, "rb") as src:
        st = os.fstat(fd)
        limit = 16 * 1024**2
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                and stat.S_IMODE(st.st_mode) == 0o600 and 0 < st.st_size <= limit)
        raw = src.read(limit + 1)
        require(len(raw) == st.st_size)
    scan = json.loads(raw)
    require(scan.get("schema_version") in (4, 5) and scan["volume"]["path"] == "/" and not scan.get("drill_path")
            and isinstance(scan["items"], list) and isinstance(scan["coverage"], dict)
            and type(scan["coverage"]["measured_bytes"]) is int and scan["coverage"]["measured_bytes"] >= 0)
    return scan


def _startup_scan():
    """Use the private full-scan inventory only. Never return cached prose or run a new scan."""
    private_cache()
    root_slug = f"last_scan_{hashlib.sha1(b'/').hexdigest()[:10]}.json"
    last_err = None
    for name in ("last_scan_latest.json", root_slug):
        try:
            return _read_scan_file(name)
        except _LOCAL_ERRORS as exc:
            last_err = exc
    raise last_err or FileNotFoundError("last_scan_latest.json")


# Some doctor details embed recent file names, preference paths or command examples.
# Project only known conditions and fixed guidance, never executable fixes.
_GUIDANCE = {
    "fix_macos_pending_update": "核对软件更新与可用空间，空间不足时先腾出空间，暂缓重启。",
    "fix_ae_disk_cache": "核对当前渲染任务和外接盘容量，再考虑更改 AE 缓存位置。",
    "fix_screencapture_loc": "检查系统录屏的默认保存位置，避免桌面积压。",
    "fix_empty_trash": "检查废纸篓中是否还有要还原的文件，移入废纸篓并未释放空间。",
    "fix_tm_snapshots": "时间机器快照可能保留旧数据，请保留恢复点。",
    "info_chrome_clones": "Chrome 签名克隆可能共享数据块，请勿按文件大小推算可释放量。",
    "info_chrome_versions": "Chrome 有多个版本，完全退出后重开，由应用自行合并。",
    "info_chrome_background": "核对 Chrome 关闭窗口后继续运行后台应用的设置。",
    "info_render_encoder": "检查并发编码任务，预览可考虑硬件编码，保留母带质量。",
    "info_spotlight": "核对 Spotlight 索引状态与渲染专用临时目录的搜索设置。",
    "info_window_effects": "可在辅助功能中核对透明度与动态效果。",
    "fix_network_stores": "可检查访达在网络共享上写入 .DS_Store 的设置。",
    "revert_network_stores": "访达已停止在网络共享上写入 .DS_Store。",
}


def disk_overview():
    volume = get_volume_overview("/", include_smb=False)
    reason = ""
    try:
        scan = _startup_scan()
    except _LOCAL_ERRORS:
        scan, reason = {}, "scan_unavailable"
    facts = scan.get("coverage", {})
    errors = _uint(facts.get("errors")) + _uint(facts.get("discovery_errors"))
    if scan and (facts.get("partial") is not False or errors or scan.get("dependency_issues")):
        reason = "partial_scan"
    items = []
    for row in scan.get("items", []):
        if (not isinstance(row, dict) or not _visible(row.get("path"))
                or row.get("tier") not in ("safe", "review", "protected")):
            reason = reason or "filtered"
            continue
        size = _uint(row.get("physical_bytes"))
        items.append({"tier": row["tier"], "path": row["path"], "physical_bytes": size,
                      "size_human": fmt_bytes(size), "is_dir": row.get("is_dir") is True,
                      "partial": row.get("partial") is not False or bool((row.get("safety") or {}).get("active_procs"))})
    volume["trash_bytes"] = _uint(scan.get("volume", {}).get("trash_bytes"))
    ledger = build_closed_ledger(volume, items, _uint(facts.get("measured_bytes")),
                                 _uint(scan.get("long_tail_count")), errors)
    numeric = ("total_bytes", "used_bytes", "free_bytes", "file_bytes", "unattributed_bytes",
               "overlap_bytes", "closure_error_bytes", "purgeable_bytes", "preboot_bytes")
    safe_ledger = {key: ledger.get(key) if type(ledger.get(key)) is int else None for key in numeric}
    safe_ledger["segments"] = [{"key": s["key"], "bytes": s["bytes"]} for s in ledger["segments"]]
    if not volume.get("apfs_container"):
        reason = reason or "apfs_unavailable"
    if ledger["closure_error_bytes"] or volume.get("fda_granted") is False or volume.get("snapshots_complete") is False:
        reason = reason or "partial_volume"
    external = []
    for v in volume.get("other_volumes") or []:
        if not _visible(v.get("path")) or os.path.dirname(v["path"]) != "/Volumes":
            reason = reason or "filtered"
            continue
        fs = v.get("fs_type")
        external.append({"path": _display(v["path"]), "fs_type": fs if fs in ("apfs", "hfs", "exfat", "msdos") else None,
                         "total_bytes": _uint(v.get("total_bytes")), "avail_bytes": _uint(v.get("avail_bytes"))})
    prescriptions = []
    try:
        if not scan.get("dependency_issues"):
            for p in run_root_cause_doctor(volume, [r for r in items if not r["partial"]]):
                if p.get("id") in _GUIDANCE and p.get("severity") in ("high", "medium", "low", "info"):
                    prescriptions.append({"id": p["id"], "severity": p["severity"], "title": _GUIDANCE[p["id"]]})
    except _LOCAL_ERRORS:
        reason = reason or "doctor_unavailable"
    gen_at = scan.get("generated_at") if isinstance(scan.get("generated_at"), str) else None
    return {"ledger": safe_ledger, "external_volumes": external, "prescriptions": prescriptions,
            "trash_bytes": volume["trash_bytes"],
            **({"generated_at": gen_at} if gen_at else {}),
            "review_only": True, "coverage": coverage(reason, len(items), _uint(facts.get("scan_gen")))}


def _installer_candidates():
    # Downloads/Desktop can be links to different physical disks, each with its own index.
    candidates, reason = {}, ""
    for folder in targeted.installer_folders():
        if not _visible(folder.real):
            reason = reason or "filtered"
            continue
        try:
            with IndexQuery(index_for(folder.real)) as db:
                rows = targeted.installer_candidates(db, [folder])
            reason = reason or rows.coverage["reason"]
            if len(rows) >= targeted.LIST_LIMIT:
                reason = reason or "result_limit"
            candidates.update(rows)
        except _LOCAL_ERRORS:
            reason = reason or "index_unavailable"
    return list(candidates.items()), reason


def _targeted_rows(kind, evidence):
    """Reuse the local rules. Do not forward UI rows containing reasons, profiles or code references."""
    reason, scan_gen, extra = "", 0, []
    if kind == targeted.INSTALLERS:
        found, reason = _installer_candidates()
    else:
        with IndexQuery(database(INDEX)) as db:
            require(db.metadata().get("root_path") == "/")
            scan_gen = db.scan_gen()
            root = db.directory("/")
            if root.get("errors"):
                reason = "unreadable"
            if kind == targeted.RENDER:
                found = targeted.render_candidates(db, "/")
            elif kind == targeted.DEEP:
                found, storage = targeted.deep_candidates(db)
                extra = [{"path": path, "bytes": size, "eligible": False} for path, size in storage]
            else:
                groups = targeted.model_duplicates(db)
                for group in groups:
                    members = group["members"]
                    if not members or not all(_visible(m.get("path")) for m in members):
                        reason = reason or "filtered"
                        continue
                    if any(not m.get("code_complete") or (m.get("sharing") or {}).get("complete") is False
                           for m in members):
                        reason = reason or "partial_model_check"
                    extra.append({"path": members[0]["path"], "bytes": group["bytes"], "eligible": False,
                                  "member_count": len(members)})
                found = []
            if db.scan_gen() != scan_gen:
                raise StaleIndex
    visible = [(p, size) for p, size in found if _visible(p) and type(size) is int and size >= 0]
    if len(visible) != len(found):
        reason = reason or "filtered"
    if len(visible) > targeted.LIST_LIMIT:
        reason = reason or "result_limit"
    reviewed = targeted.review(kind, visible, evidence) if visible else []
    if len(reviewed) < min(len(visible), targeted.LIST_LIMIT):
        reason = reason or "index_changed"
    return reviewed + extra, reason, scan_gen


def targeted_candidates(limit=5):
    groups = {}
    evidence = targeted.Evidence()
    keeps = _keep_index()
    budget = user_memory.CHECK_SECONDS
    for kind in targeted.KINDS:
        entries = []
        try:
            rows, reason, scan_gen = _targeted_rows(kind, evidence)
            started = time.monotonic()
            deadline = started + budget
            if keeps is None:
                reason = reason or "memory_unreadable"
            for r in rows:
                if not _visible(r.get("path")) or type(r.get("bytes")) is not int or r["bytes"] < 0:
                    reason = reason or "filtered"
                    continue
                entry = {"path": _display(r["path"]), "bytes": r["bytes"],
                         "eligible": kind != targeted.MODELS and r.get("eligible") is True
                         and not _kept(r["path"], keeps, deadline)}
                if kind == targeted.MODELS:
                    entry["member_count"] = _uint(r.get("member_count"))
                else:
                    if isinstance(r.get("label"), str) and r["label"]:
                        entry["label"] = r["label"][:80]
                    if not entry["eligible"] and isinstance(r.get("blocked_apps"), list) and r["blocked_apps"]:
                        entry["blocked_apps"] = [
                            os.path.basename(a) for a in r["blocked_apps"][:3]
                            if isinstance(a, str) and not is_blocked_sensitive_path(a)
                        ]
                entries.append(entry)
            budget = max(0, deadline - time.monotonic())
            if not budget and keeps and keeps.keeps:
                reason = reason or "memory_budget"
        except _LOCAL_ERRORS:
            reason, scan_gen = "candidates_unavailable", 0
        ready = [r for r in entries if r["eligible"]]
        groups[kind] = {"count": len(entries), "eligible_count": len(ready),
                        "eligible_bytes": sum(r["bytes"] for r in ready),
                        "top": sorted(entries, key=lambda r: (not r["eligible"], -r["bytes"]))[:limit],
                        "coverage": coverage(reason, len(entries), scan_gen)}
    total = sum(g["count"] for g in groups.values())
    return {"groups": groups, "review_only": True,
            "eligible_count": sum(g["eligible_count"] for g in groups.values()),
            "eligible_bytes": sum(g["eligible_bytes"] for g in groups.values()),
            "coverage": coverage("partial_groups" if any(not g["coverage"]["complete"]
                                                          for g in groups.values()) else "", total)}


_OFFLINE_GAPS = ("invalid_item", "private_folder", "dataless", "symlink", "system_or_package",
                 "network_volume", "budget", "entry_limit", "read_error", "missing")
_EVIDENCE_KINDS = frozenset({
    "launchd", "symlink", "process", "recovery", "service_tree", "workspace", "app_bundle", "system_root",
    "app_state", "alias", "owner_running", "user_guard", "guard", "user_memory", "memory_void", "memory_unreadable",
    "git_activity", "git_parent", "creative_project", "creative_parent", "master", "source_material", "regenerable",
    "cache_folder", "inner_layers", "inner_caches", "recent_write", "silent", "coverage_gap",
})


def _session_index_stamp(db):
    parent = db.parent.lstat()
    require(db.parent.resolve(strict=True) == db.parent and stat.S_ISDIR(parent.st_mode)
            and parent.st_uid == os.getuid() and stat.S_IMODE(parent.st_mode) == 0o700)
    st = database(db).lstat()
    require(stat.S_IMODE(st.st_mode) == 0o600)
    for suffix in ("-wal", "-journal", "-shm"):
        try:
            side = os.lstat(str(db) + suffix)
            require(stat.S_IMODE(side.st_mode) == 0o600)
            if suffix != "-shm" and side.st_size:
                raise StaleIndex
        except FileNotFoundError:
            pass
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _session_counts(path, cfg, excluded):
    """Even mode=ro can create WAL/SHM files. Read an unchanged, checkpointed index only."""
    sources = [s for s in session_context.ALL_SOURCES if cfg["sources"].get(s) is True]
    if not sources:
        return {"session_coverage": coverage("no_sources_enabled")}
    db = session_context.INDEX_DB_PATH
    stamp = _session_index_stamp(db)
    uri = db.as_uri() + "?mode=ro&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=session_context.SQLITE_RO_TIMEOUT_SEC)) as conn:
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only=ON")
        conn.execute("PRAGMA trusted_schema=OFF")
        version = conn.execute("SELECT value FROM meta WHERE key='schema_version'").fetchone()
        require(version and version[0] == str(session_context.INDEX_SCHEMA_VERSION))
        deadline = time.monotonic() + session_context.SQLITE_RO_TIMEOUT_SEC
        conn.set_progress_handler(lambda: time.monotonic() >= deadline, 1000)
        result = session_context._query_sessions_on_conn(
            conn, "", os.path.realpath(path), limit=50, cfg={**cfg, "allow_session_read": False},
            excluded=excluded, enabled_sources=sources, cutoff_ts=time.time() - cfg["retention_days"] * 86400)
        if time.monotonic() >= deadline or stamp != _session_index_stamp(db):
            raise StaleIndex
    require(result.get("denied") is False)
    items, facts = result["items"], result["coverage"]
    examined = _uint(facts.get("examined"))
    reason = "head_tail_sampled" if facts.get("reason") == "head_tail_sampled" else ""
    if len(items) >= 50 or examined >= 64:
        reason = reason or "result_limit"
    if facts.get("complete") is not True:
        reason = reason or "partial_index"
    # The database's examined counter includes duplicates and out-of-policy rows.
    # Expose only the count after the source, retention and conflict checks.
    count = sum(not row.get("same_name_conflict") for row in items)
    return {"session_coverage": coverage(reason, count), "session_mention_count": count}


def _session_mentions(path):
    """Count indexed matches only. Neither sync nor open any source file."""
    denied = {"session_context_authorized": False}
    try:
        cfg = session_context.load_consent()
        if not session_context.check_mcp_context_allowed(cfg) or cfg.get("allow_project_discovery") is not True:
            return denied
        excluded = session_context._excluded_keys(cfg)
        if session_context._is_excluded(path, excluded):
            return denied
        try:
            counts = _session_counts(path, cfg, excluded)
        except FileNotFoundError:
            counts = {"session_coverage": coverage("index_not_initialized")}
        except StaleIndex:
            counts = {"session_coverage": coverage("index_busy")}
        except _LOCAL_ERRORS:
            counts = {"session_coverage": coverage("index_unavailable")}
        if session_context.load_consent() != cfg:
            return denied
        return {"session_context_authorized": True, **counts}
    except _LOCAL_ERRORS:
        return denied


def context_summary(path):
    require(path.startswith(("/", "~/")) or path == "~")
    mounts = local_context._mounts()
    require(not local_context._is_network(os.path.expanduser(path), mounts))
    require(not session_context.is_credential_path(path))
    target = safe_path(path)
    require(not local_context._is_network(os.path.realpath(target), mounts))
    st = os.lstat(target)
    is_dir = stat.S_ISDIR(st.st_mode)
    require(is_dir or stat.S_ISREG(st.st_mode) and st.st_nlink == 1)
    ctx = collect_safety_context()
    item = {"path": target, "is_dir": is_dir, "safety": evaluate_safety(target, ctx)}
    if not is_dir:
        item.update(logical_bytes=st.st_size, physical_bytes=st.st_blocks * 512,
                    newest_age_days=max(0, int((time.time() - st.st_mtime) / 86400)))
    else:
        newest_ts = st.st_mtime
        try:
            with IndexQuery(index_for(target)) as db:
                node = db.directory(target)
                if type(node.get("newest_mtime")) is int and node["newest_mtime"] > 0:
                    newest_ts = node["newest_mtime"]
        except _LOCAL_ERRORS:
            pass
        item["newest_age_days"] = max(0, int((time.time() - newest_ts) / 86400))
    if not item["safety"]["hard_protected"]:
        act = file_action(target) if not is_dir else "keep"
        if act == "trash":
            item.update(can_trash=True, recommended_action="trash")
        elif act == "move_external":
            item.update(can_offload=True, recommended_action="move_external")
    row = local_context.enrich_scan_items([item])["items"][0]
    # No free text from local evidence: it can contain unrelated filenames, git branches,
    # app names, marks or paths. Only return labels from the local taxonomy and counts.
    dims = {k: v for k, v in row["dimensions"].items()
            if k in local_context.DIMENSIONS and v in local_context.DIMENSIONS[k]}
    badge = row.get("offline_badge")
    labels = [local_context.DIMENSIONS[k][v] for k, v in dims.items() if v not in ("unknown", "unmarked")]
    counts = {}
    for ev in row.get("evidence", []):
        kind = ev.get("kind")
        if kind in _EVIDENCE_KINDS:
            counts[kind] = counts.get(kind, 0) + 1
    facts = row["offline_coverage"]
    reason = facts.get("reason")
    if reason not in _OFFLINE_GAPS:
        reason = "" if not reason and facts.get("complete") is True else "partial_context"
    if ctx.get("issues") or "memory_unreadable" in counts:
        reason = reason or "partial_context"
    if facts.get("depth_limited"):
        reason = reason or "depth_limit"
    return {"path": _display(target), "dimensions": dims, "evidence_counts": counts,
            "offline_badge": badge if badge in local_context.BADGES.values() else local_context.BADGES["unknown"],
            "offline_insight": " · ".join(labels) or local_context.NO_EVIDENCE,
            "coverage": coverage(reason, 0 if reason == "missing" else 1), **_session_mentions(target)}


@contextmanager
def plan_directory(*, writing, cache_only=False):
    # No separate lock file in plans/. Writers first serialize the process
    # snapshot and handle check on the cache inode. Otherwise another client's
    # concurrent lsof for the same item can appear as an active dependency.
    flags = os.O_RDONLY | os.O_DIRECTORY | NOFOLLOW
    fd = os.open(Path.home(), flags)
    try:
        require(os.fstat(fd).st_uid == os.getuid())
        parts = (".cache", "macpulse") if cache_only else (".cache", "macpulse", "plans")
        for part in parts:
            if writing:
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
            st = os.fstat(fd)
            require(st.st_uid == os.getuid() and (part == ".cache" or stat.S_IMODE(st.st_mode) == 0o700))
        fcntl.flock(fd, fcntl.LOCK_EX if writing else fcntl.LOCK_SH)
        yield fd
    finally:
        os.close(fd)


def read_plan(fd, name):
    ident = name[:-5]
    require(name.endswith(".json") and UUID.fullmatch(ident))
    with os.fdopen(os.open(name, os.O_RDONLY | NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as f:
        st = os.fstat(f.fileno())
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                and stat.S_IMODE(st.st_mode) == 0o600 and 0 < st.st_size <= MAX_FRAME)
        data = json.loads(f.read(MAX_FRAME + 1))
    require(isinstance(data, dict) and set(data) == {"id", "created_at", "expires_at", "items"}
            and data["id"] == ident and type(data["created_at"]) is int
            and type(data["expires_at"]) is int and data["expires_at"] == data["created_at"] + TTL
            and isinstance(data["items"], list) and 1 <= len(data["items"]) <= 16)
    return data, st


def check_space(sizes, device):
    """Refuse what would release nothing, and what no connected disk could take.

    sizes are (logical, physical) bytes. A sparse or compressed file may need its full logical
    size at the destination. device is the source volume, or None when nothing leaves it.
    """
    logical, physical = sizes
    require(physical > 0)
    if device is None:
        return
    need = (max(logical, physical) * 11 + 9) // 10 + 500_000_000  # The margin of the executor.
    for volume in get_mounted_external_volumes():
        try:
            if volume["avail_bytes"] >= need and os.stat(volume["path"]).st_dev != device:
                return
        except OSError:
            continue
    # A sleeping NAS must not block this server, so its free space is left to the executor.
    require(any(fs == "smbfs" and os.path.dirname(mount) == "/Volumes"
                for mount, fs in _parse_mount_fs_types().items()))


def review_item(raw, context, *, writing):
    require(isinstance(raw, dict))
    require(("file_identity" in raw) is (not writing))
    extra_stored = {"file_identity", "targeted_kind", "bytes"} if not writing else set()
    validate({k: v for k, v in raw.items() if k not in extra_stored}, PROPOSAL)
    path, action = safe_path(raw["path"]), raw["action"]
    require(action in ("trash", "move_external") and redact_wxid(path) == path
            and os.path.realpath(path) == path and not is_package_path(path))
    st = os.lstat(path)
    require(st.st_uid == os.getuid())
    ident = file_identity(st)
    if not writing:
        require(ident == raw.get("file_identity"))
    keeps = context["_mcp_keeps"] if "_mcp_keeps" in context else _keep_index()
    require(not _kept(path, keeps, time.monotonic() + user_memory.CHECK_SECONDS))

    tkind = targeted.find_rule_kind(path) if action == "trash" else None
    if tkind in targeted.KINDS[:3] and (writing or raw.get("targeted_kind") == tkind):
        # Verified targeted-cleanup candidate (app cache, updater cache, render temp, stale installer).
        if writing:
            facts = targeted.authorize(tkind, path, ident)
            require(facts["bytes"] > 0)
        else:
            facts = targeted.inspect(tkind, path)
        t_safety = {"hard_protected": False, "hard_reason": "", "active_procs": [], "launchd_refs": [], "symlink_refs": []}
        metadata = advice_reviewer.review_mcp_proposal_metadata(
            path, action, t_safety, raw.get("reason"), VERDICT_TAGS.get(raw.get("verdict_tag")))
        require(metadata.get("allowed") is True and metadata.get("effective_action") == action)
        require(file_identity(os.lstat(path)) == ident)
        item = {"path": path, "action": action, "file_identity": ident,
                "targeted_kind": tkind, "bytes": _uint(facts.get("bytes"))}
        if "reason" in raw:
            reason = " ".join(metadata["sanitized_reason"].split())
            if reason:
                item["reason"] = reason[:200]
        if "verdict_tag" in raw:
            tag = raw["verdict_tag"]
            item["verdict_tag"] = tag if VERDICT_TAGS[tag] == metadata["sanitized_verdict_tag"] else "review"
        return item

    safety = evaluate_safety(path, context)
    require(not safety["hard_protected"] and not safety["active_procs"])
    # Re-review even private records before display. A reviewer can veto a proposal
    # or narrow its label, never authorize a different action or skip the checks below.
    metadata = advice_reviewer.review_mcp_proposal_metadata(
        path, action, safety, raw.get("reason"), VERDICT_TAGS.get(raw.get("verdict_tag")))
    require(metadata.get("allowed") is True and metadata.get("effective_action") == action)
    if stat.S_ISREG(st.st_mode):
        require(file_action(path) == action and st.st_nlink == 1)
        if writing:
            # A placeholder of a cloud file takes no space here, moving it would first download it.
            require(not getattr(st, "st_flags", 0) & SF_DATALESS)
            check_space((st.st_size, st.st_blocks * 512), st.st_dev if action == "move_external" else None)
            check_file(path, ident, action, safety)
            if helper_path("mp_locks"):
                require_native_idle(path)
    else:
        require(action == "move_external" and
                dir_action(path, ident, safety, reviewed=True, partial=False) == action)
        if writing:
            check_dir_offload(path, ident, safety, reviewed=True, partial=False)
            def stop(exc):
                raise exc
            logical = physical = 0
            for parent, dirs, files in os.walk(path, followlinks=False, onerror=stop):
                require(not any(is_blocked_sensitive_path(os.path.join(parent, n)) for n in dirs + files))
                for name in files:
                    child = os.lstat(os.path.join(parent, name))
                    require(not getattr(child, "st_flags", 0) & SF_DATALESS)
                    logical, physical = logical + child.st_size, physical + child.st_blocks * 512
            check_space((logical, physical), st.st_dev)
    require(file_identity(os.lstat(path)) == ident)
    item = {"path": path, "action": action, "file_identity": ident}
    if "reason" in raw:
        reason = " ".join(metadata["sanitized_reason"].split())
        if reason:
            item["reason"] = reason[:200]
    if "verdict_tag" in raw:
        tag = raw["verdict_tag"]
        item["verdict_tag"] = tag if VERDICT_TAGS[tag] == metadata["sanitized_verdict_tag"] else "review"
    return item


def _is_plan_filename(name):
    return name.endswith(".json") and bool(UUID.fullmatch(name[:-5]))


def list_review_plans():
    """UI worker only. Always re-derive display fields, never execute plans."""
    now = int(time.time())
    plans = []
    try:
        with plan_directory(writing=False) as fd:
            entries = os.listdir(fd)
            if not entries or len(entries) > MAX_PLAN_ENTRIES:
                return []
            names = [n for n in entries if _is_plan_filename(n)]
            if not names or len(names) > MAX_PLANS:
                return []
            ctx = {**collect_safety_context(), "_mcp_keeps": _keep_index()}
            for name in names:
                try:
                    plan, _ = read_plan(fd, name)
                    require(plan["created_at"] <= now < plan["expires_at"])
                    valid_items = []
                    for r in plan["items"]:
                        try:
                            valid_items.append(review_item(r, ctx, writing=False))
                        except (OSError, ValueError, TypeError, RecursionError):
                            continue
                    if valid_items:
                        plan["items"] = valid_items
                        plans.append(plan)
                except (OSError, ValueError, TypeError, RecursionError):
                    continue
    except (OSError, ValueError, subprocess.SubprocessError):
        return []
    return sorted(plans, key=lambda p: p["created_at"], reverse=True)


def propose_plan(items):
    require(isinstance(items, list) and 1 <= len(items) <= 16)
    with plan_directory(writing=True, cache_only=True):
        ctx = {**collect_safety_context(), "_mcp_keeps": _keep_index()}
        checked = [review_item(r, ctx, writing=True) for r in items]
        require(len({r["path"] for r in checked}) == len(checked))
        return publish_plan(checked)


def publish_plan(checked):
    with plan_directory(writing=True) as fd:
        now = int(time.time())
        entries = os.listdir(fd)
        require(len(entries) <= MAX_PLAN_ENTRIES)
        plan_names = [n for n in entries if _is_plan_filename(n)]
        active = []
        for name in plan_names:
            try:
                old, st = read_plan(fd, name)
                if old["expires_at"] <= now and file_identity(st) == file_identity(
                        os.stat(name, dir_fd=fd, follow_symlinks=False)):
                    os.unlink(name, dir_fd=fd)  # Only expired private proposal records.
                else:
                    active.append(name)
            except (OSError, ValueError, TypeError, RecursionError):
                active.append(name)
        require(len(active) < MAX_PLANS)
        for r in checked:
            require(file_identity(os.lstat(r["path"])) == r["file_identity"])
        plan = {"id": str(uuid.uuid4()), "created_at": now, "expires_at": now + TTL, "items": checked}
        body = json.dumps(plan, allow_nan=False, ensure_ascii=False).encode()
        require(len(body) <= MAX_FRAME)
        target = plan["id"] + ".json"
        tmp = f".plan-{plan['id']}.tmp"
        out = os.open(tmp, os.O_WRONLY | os.O_EXCL | os.O_CREAT | NOFOLLOW, 0o600, dir_fd=fd)
        try:
            with os.fdopen(out, "wb") as f:
                out = -1
                os.fchmod(f.fileno(), 0o600)
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, target, src_dir_fd=fd, dst_dir_fd=fd)
        except Exception:
            if out >= 0:
                os.close(out)
            try:
                os.unlink(tmp, dir_fd=fd)
            except OSError:
                pass
            raise
        os.fsync(fd)
    return {"id": plan["id"], "expires_at": plan["expires_at"], "item_count": len(checked),
            "review_only": True, "executed": False}


PATH = {"type": "string", "minLength": 1, "maxLength": 4096}
LIMIT = {"type": "integer", "minimum": 1, "maximum": 100}
DAY = {"type": "integer", "minimum": 0, "maximum": 1 << 31}
PROPOSAL = {"type": "object", "additionalProperties": False, "required": ["path", "action"],
            "properties": {"path": PATH, "action": {"type": "string", "enum": ["trash", "move_external"]},
                           "reason": {"type": "string", "maxLength": 200},
                           "verdict_tag": {"type": "string", "enum": list(VERDICT_TAGS)}}}


def tool(name, description, fields, required=()):
    return {"name": "macpulse_" + name, "description": description,
            "inputSchema": {"type": "object", "properties": fields, "required": list(required),
                            "additionalProperties": False},
            "annotations": {"readOnlyHint": name != "propose_plan", "destructiveHint": False,
                            "openWorldHint": False}}


TOOLS = [
    tool("telemetry", "Read the latest local numeric telemetry. Check stale before use.", {}),
    tool("disk_tree", "List indexed directories and large files. Sensitive items are omitted. For an external "
         "disk pass its mount path. Sizes are partial unless coverage.complete is true.",
         {"path": PATH, "limit": LIMIT}, ("path",)),
    tool("find_files", "Search indexed file names with a glob pattern and minimum logical size, biggest first. "
         "Covers one volume, so pass the mount path of an external disk. An empty result proves absence only "
         "if coverage.complete is true.",
         {"path": PATH, "limit": LIMIT, "pattern": {"type": "string", "minLength": 1, "maxLength": 256},
          "min_bytes": {"type": "integer", "minimum": 0, "maximum": (1 << 63)-1}}),
    tool("growth_diff", "Show growth of at least 10 MiB. Optional day buckets use UTC+8.",
         {"from_day": DAY, "to_day": DAY, "limit": LIMIT}),
    tool("app_remnants", "List unmatched application support folders for review only.", {"limit": LIMIT}),
    tool("disk_overview", "Read startup APFS capacity, the last scan's file attribution, mounted local "
         "external volumes and read-only guidance. Check coverage before interpreting the ledger.", {}),
    tool("targeted_candidates", "Review four local candidate groups. Limit applies to examples per group. "
         "Eligible bytes are occupied bytes, not immediate savings. Models are always review-only.",
         {"limit": {"type": "integer", "minimum": 1, "maximum": 20, "default": 5}}),
    tool("context_summary", "Read offline project and dependency labels for a local path. Only with both "
         "discovery and MCP consent, include a bounded count of matching indexed sessions. Never returns text "
         "from conversations. Coverage of the session index is reported separately.", {"path": PATH}, ("path",)),
    tool("propose_plan", "Write an expiring review proposal. Never moves or deletes any proposed item.",
         {"items": {"type": "array", "minItems": 1, "maxItems": 16, "items": PROPOSAL}}, ("items",)),
]
SCHEMAS = {t["name"]: t["inputSchema"] for t in TOOLS}
FUNCTIONS = {"macpulse_disk_tree": disk_tree, "macpulse_find_files": find_files,
             "macpulse_growth_diff": growth_diff, "macpulse_app_remnants": app_remnants,
             "macpulse_disk_overview": disk_overview, "macpulse_targeted_candidates": targeted_candidates,
             "macpulse_context_summary": context_summary,
             "macpulse_propose_plan": propose_plan}


def validate(value, schema):
    kind = schema["type"]
    if kind == "object":
        props = schema["properties"]
        if (not isinstance(value, dict) or value.keys() - props.keys()
                or any(key not in value for key in schema["required"])):
            raise ValueError
        for key, val in value.items():
            validate(val, props[key])
    elif kind == "array":
        if not isinstance(value, list) or not schema["minItems"] <= len(value) <= schema["maxItems"]:
            raise ValueError
        for val in value:
            validate(val, schema["items"])
    elif kind == "integer":
        if type(value) is not int or not schema["minimum"] <= value <= schema["maximum"]:
            raise ValueError
    elif kind == "string":
        if not isinstance(value, str) or not schema.get("minLength", 0) <= len(value) <= schema.get("maxLength", 256):
            raise ValueError
        if "enum" in schema and value not in schema["enum"]:
            raise ValueError
    else:
        raise ValueError


def error(ident, code, message):
    return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}


def dispatch(request, telemetry, session=None):
    if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
        return error(None, -32600, "Invalid request")
    if "id" not in request:
        # Do not let a notification create a proposal.
        return None
    ident = request["id"]
    if type(ident) not in (int, str, type(None)):
        return error(None, -32600, "Invalid id")
    method = request["method"]
    raw_params = request.get("params")
    params = {} if raw_params is None else raw_params
    if not isinstance(params, dict):
        return error(ident, -32602, "Invalid parameters")
    try:
        if method == "initialize":
            version = params.get("protocolVersion")
            if version not in _SUPPORTED_PROTOCOL_VERSIONS:
                version = _DEFAULT_PROTOCOL_VERSION
            if session is not None:
                session["protocolVersion"] = version
            elif telemetry is not None:
                telemetry.protocol_version = version
            result = {"protocolVersion": version, "capabilities": {"tools": {"listChanged": False}},
                      "serverInfo": {"name": "macpulse", "version": server_version()}}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call" or method in SCHEMAS:
            direct = method != "tools/call"
            name = method if direct else params.get("name")
            if direct:
                args = params
            else:
                raw_args = params.get("arguments")
                args = {} if raw_args is None else raw_args
                if not isinstance(args, dict):
                    return error(ident, -32602, "Invalid parameters")
            if not isinstance(name, str) or name not in SCHEMAS:
                return error(ident, -32602, "Unknown tool")
            validate(args, SCHEMAS[name])
            data = telemetry.read() if name == "macpulse_telemetry" else FUNCTIONS[name](**args)
            body = json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
            if direct:
                result = data
            else:
                version = (session.get("protocolVersion", _DEFAULT_PROTOCOL_VERSION)
                           if session is not None
                           else getattr(telemetry, "protocol_version", _DEFAULT_PROTOCOL_VERSION))
                result = {"content": [{"type": "text", "text": body}], "isError": False}
                if version not in _NO_STRUCTURED_CONTENT_VERSIONS:
                    result["structuredContent"] = data
        else:
            return error(ident, -32601, "Method not found")
        return {"jsonrpc": "2.0", "id": ident, "result": result}
    except Denied:
        return error(ident, -32003, "Blocked by local privacy, capacity or safety policy")
    except StaleIndex:
        return error(ident, -32002, "Local data unavailable or changed")
    except (KeyError, ValueError, TypeError, OverflowError, RecursionError):
        return error(ident, -32602, "Invalid or unsafe arguments")
    except (OSError, sqlite3.Error, subprocess.SubprocessError, RuntimeError, AttributeError):
        # Never reflect exception strings containing machine paths.
        return error(ident, -32002, "Local data unavailable or changed")


def main():
    telemetry = Telemetry()
    session = {"protocolVersion": _DEFAULT_PROTOCOL_VERSION}
    try:
        while True:
            data = sys.stdin.buffer.readline(MAX_FRAME + 1)
            if not data:
                return 0
            if len(data) > MAX_FRAME:
                while data and not data.endswith(b"\n"):
                    data = sys.stdin.buffer.readline(MAX_FRAME + 1)
                reply = error(None, -32600, "Request too large")
            else:
                try:
                    request = json.loads(data.decode("utf-8"))
                except (ValueError, RecursionError):
                    reply = error(None, -32700, "Parse error")
                else:
                    reply = dispatch(request, telemetry, session)
            if reply is not None:
                print(json.dumps(reply, ensure_ascii=True, allow_nan=False, separators=(",", ":")), flush=True)
    except BrokenPipeError:
        return 0
    finally:
        telemetry.close()


if __name__ == "__main__":
    raise SystemExit(main())
