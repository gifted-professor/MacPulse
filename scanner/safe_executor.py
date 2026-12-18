#!/usr/bin/env python3
"""Local MacPulse actions. Verify each regular file before trashing the source.

Native transfers commit a verified copy before moving the original to Trash.
"""

from __future__ import annotations

import argparse
import ctypes
import stat
from contextlib import contextmanager
import datetime as dt
import fcntl
import json
import os
import plistlib
import re
import shutil
import sqlite3
import tempfile
import uuid
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

# Local imports must not modify the signed application bundle.
sys.dont_write_bytecode = True

from native_helpers import helper_path
from apfs_ledger import _parse_mount_fs_types, fmt_bytes, get_mounted_external_volumes
from scan_io import (BEIJING, _install_cli_signal_handlers, _run_tracked, atomic_write, json_bytes,
                     uninterrupted)
from scan_tree import file_identity
from scan_safety import (INSTALLER_OWNERS, check_file, collect_safety_context, evaluate_safety, file_action,
                         check_dir_offload, dir_action, get_safety_policy, in_data_folder, is_package_path,
                         lock_holders, nas_has_room, nas_required_free, outer_app, require_native_idle,
                         user_protection, DATA_ROOTS, SENTINEL)
import scan_safety
from path_privacy import is_blocked_sensitive_path
import user_memory
from offload_checks import manifest, verify
from agent_tools import (DS_TWEAK, DS_TWEAK_ID, RECLAIM_MIN_SHARE, TWEAKS_BACKUP, diagnose_reclaim_gap,
                         inspect_ae_disk_cache_config, private_bytes)
import targeted_cleanup

HOME = Path.home()
HOME_STR = str(HOME)
CACHE_DIR = HOME / ".cache" / "macpulse"
OFFLOAD_LEDGER = CACHE_DIR / "offload_ledger.json"

# Strictly parameterized whitelist of official cleanup commands (NO shell=True ever!)
SAFE_COMMANDS: dict[str, dict[str, Any]] = {
    "xcode_sim_unavailable": {
        "label": "清理不可用的 Xcode iOS 模拟器",
        "argv": ["/usr/bin/xcrun", "simctl", "delete", "unavailable"],
        "display": "xcrun simctl delete unavailable",
    },
    "brew_cleanup": {
        "label": "清理 Homebrew 历史包与缓存",
        "argv": ["brew", "cleanup", "--prune=all", "-s"],
        "display": "brew cleanup --prune=all -s",
    },
    "uv_cache_clean": {
        "label": "清理 Python uv 包缓存",
        "argv": ["uv", "cache", "clean"],
        "display": "uv cache clean",
    },
    "pip_cache_purge": {
        "label": "清理 Python pip 缓存",
        "argv": [sys.executable, "-m", "pip", "cache", "purge"],
        "display": "python3 -m pip cache purge",
    },
    "tm_thin_snapshots": {
        "label": "瘦身 APFS 本地时间机器快照",
        "argv": ["/usr/bin/tmutil", "thinlocalsnapshots", "/", "20000000000", "1"],
        "display": "tmutil thinlocalsnapshots / 20000000000 1",
    },
}

FORBIDDEN_OFFLOAD_PREFIXES = (
    "/Applications",
    "/System",
    "/usr",
    "/bin",
    "/sbin",
    "/Library/",
    "/private/",
    f"{HOME_STR}/Library/Keychains",
    f"{HOME_STR}/Library/LaunchAgents",
    f"{HOME_STR}/.ssh",
    f"{HOME_STR}/.gnupg",
    f"{HOME_STR}/.gemini/antigravity",
    f"{HOME_STR}/.claude",
)


def emit(stream: bool, payload: dict[str, Any]) -> None:
    if stream:
        sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
        sys.stdout.flush()


_NOFOLLOW = getattr(os, "O_NOFOLLOW_ANY", 0x20000000)
_RENAME_EXCL = 0x00000004
_DIGEST = re.compile(r"[0-9a-f]{64}")
_TXN = re.compile(r"offload_[a-f0-9]{32}")


@contextmanager
def _directory(path: Path, *, private=False, owned=False):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | _NOFOLLOW)
    try:
        st = os.fstat(fd)
        if (private or owned) and st.st_uid != os.getuid():
            raise ValueError("需要当前用户的私有目录")
        if private and st.st_mode & 0o077:
            raise ValueError("需要当前用户的私有目录")
        yield fd
    finally:
        os.close(fd)


def _cache():
    CACHE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    with _directory(CACHE_DIR) as fd:
        st = os.fstat(fd)
        if st.st_uid != os.getuid():
            raise ValueError("缓存目录所有权不符")
        if stat.S_IMODE(st.st_mode) != 0o700:
            os.fchmod(fd, 0o700)


_VOLUMES = Path("/Volumes")
_NO_POSIX_MODE_FS = frozenset({"exfat", "msdos"})
_ARCHIVE_FS = frozenset({"apfs", "hfs", "msdos", "exfat", "smbfs"})


def _mount_fs_type(mount: Path | None) -> str:
    if mount is None:
        return ""
    return _parse_mount_fs_types().get(str(mount), "").lower()


def _path_fs_type(path: Path) -> str:
    mount = next((p for p in (path, *path.parents) if p.parent == _VOLUMES), None)
    return _mount_fs_type(mount)


def _trash_location(ref: Path) -> tuple[Path, Path | None]:
    """Trash folder on the volume holding ref, plus its mount point outside Home. Creates nothing."""
    device = ref.lstat().st_dev
    home_trash = HOME / ".Trash"
    try:
        home_device = home_trash.lstat().st_dev
    except FileNotFoundError:
        home_device = HOME.stat().st_dev
    if device == home_device:
        return home_trash, None
    mount = next((p for p in (ref, *ref.parents) if p.parent == _VOLUMES), None)
    if (not mount or mount.is_symlink() or not mount.is_mount() or mount.lstat().st_dev != device):
        raise ValueError("无法确认原件所在的挂载卷，禁止跨卷移入废纸篓")
    return mount / ".Trashes" / str(os.getuid()), mount


def _check_trash(st, device, *, posix_mode=True):
    if (not stat.S_ISDIR(st.st_mode) or st.st_dev != device or st.st_uid != os.getuid()
            or (posix_mode and st.st_mode & 0o077)):
        raise ValueError("同卷废纸篓的卷、所有权或权限不符，已保留原件")


def _resolve_same_volume_trash(src: Path) -> Path:
    """Find or create the private Trash on src's own volume.

    Every failure is a ValueError. There is no copy-and-unlink fallback.
    """
    try:
        device = src.lstat().st_dev
        trash, mount = _trash_location(src)
        if mount is None:
            trash.mkdir(mode=0o700, exist_ok=True)
            _check_trash(trash.lstat(), device)
            return trash
        posix_mode = _mount_fs_type(mount) not in _NO_POSIX_MODE_FS
        leaf = f".Trashes/{os.getuid()}"
        with _directory(mount) as root:
            if os.fstat(root).st_dev != device:
                raise ValueError("原件所在卷已变化，已保留原件")
            try:
                os.mkdir(".Trashes", 0o700, dir_fd=root)
            except FileExistsError:
                pass
            else:
                if posix_mode:
                    # Same sticky, unlistable folder Finder makes, so other accounts keep a working Trash.
                    os.chmod(".Trashes", 0o1333, dir_fd=root, follow_symlinks=False)
            top = os.stat(".Trashes", dir_fd=root, follow_symlinks=False)
            if (not stat.S_ISDIR(top.st_mode) or top.st_dev != device or top.st_uid not in (0, os.getuid())
                    or (posix_mode and (top.st_mode & 0o022 and not top.st_mode & stat.S_ISVTX))):
                raise ValueError("卷内 .Trashes 目录不安全，已保留原件")
            try:
                os.mkdir(leaf, 0o700, dir_fd=root)
            except FileExistsError:
                pass
            except PermissionError as exc:
                if posix_mode and top.st_uid == 0 and not os.path.lexists(trash):
                    raise ValueError(
                        f"卷「{mount.name}」的 .Trashes 目录由系统管理且尚未初始化当前用户的子目录，"
                        f"请先在访达中将该卷上任意一个测试文件移入废纸篓一次以初始化 .Trashes/{os.getuid()}，再重试。"
                    ) from exc
                raise
            fd = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY | _NOFOLLOW, dir_fd=root)
            try:
                _check_trash(os.fstat(fd), device, posix_mode=posix_mode)
            finally:
                os.close(fd)
        return trash
    except (OSError, NotImplementedError) as exc:
        raise ValueError(f"同卷废纸篓不可用，已保留原件，{exc}") from exc


def _trash_verified(src, expected, trash, *, parent=None, posix_mode=None):
    """Transfer only the reviewed inode to a unique name on the same volume.

    Both folders are pinned by descriptor. A swapped parent path cannot redirect the rename.
    """
    if posix_mode is None:
        posix_mode = _path_fs_type(src) not in _NO_POSIX_MODE_FS
    trash.parent.mkdir(mode=0o700, exist_ok=True)
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    with _directory(src.parent) as base, _directory(trash.parent, private=posix_mode, owned=True) as dest:
        anchor = os.fstat(base)
        if parent is not None and [anchor.st_dev, anchor.st_ino] != parent:
            raise ValueError("源目录已变化")
        st = os.stat(src.name, dir_fd=base, follow_symlinks=False)
        if not stat.S_ISREG(st.st_mode) and not stat.S_ISDIR(st.st_mode):
            raise ValueError("只允许普通文件或已审核目录移入废纸篓")
        if st.st_uid != os.getuid():
            raise ValueError("原件不属于当前用户")
        if file_identity(st) != expected or os.fstat(dest).st_dev != st.st_dev:
            raise ValueError("原件变化或废纸篓不在源卷上")
        if rename(base, os.fsencode(src.name), dest, os.fsencode(trash.name), _RENAME_EXCL):
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err))
        moved = os.stat(trash.name, dir_fd=dest, follow_symlinks=False)
        if (moved.st_dev, moved.st_ino) != (st.st_dev, st.st_ino):
            raise ValueError("废纸篓身份不符，请核对台账")
        os.fsync(dest)
        os.fsync(base)
    return True, "已原子移入废纸篓"


def _move_to_macos_trash(entry) -> tuple[bool, str]:
    src, trash = Path(entry["source"]), Path(entry["trash_path"])
    if trash.parent != _resolve_same_volume_trash(src):
        raise ValueError("台账中的废纸篓不在原件所在卷")
    return _trash_verified(src, entry["identity"], trash, parent=entry["source_parent"])


@contextmanager
def _ledger():
    _cache()
    fd = os.open(CACHE_DIR / ".offload.lock", os.O_RDWR | os.O_CREAT | _NOFOLLOW, 0o600)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.getuid():
            raise ValueError("台账锁文件不安全")
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            raw = os.open(OFFLOAD_LEDGER, os.O_RDONLY | _NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            rows = []
        else:
            with os.fdopen(raw, "rb") as file:
                st = os.fstat(raw)
                if (not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.getuid()
                        or st.st_mode & 0o077):
                    raise ValueError("台账权限或身份异常")
                rows = json.load(file)
        if (not isinstance(rows, list) or any(not isinstance(r, dict) or
                not isinstance(r.get("id"), str) for r in rows)
                or len({r["id"] for r in rows}) != len(rows)):
            raise ValueError("搬移台账格式异常，已保留现有记录")
        yield rows
    finally:
        os.close(fd)


def _publish_ledger(rows):
    atomic_write(OFFLOAD_LEDGER, json_bytes(rows), sync=True)
    with _directory(CACHE_DIR, private=True) as fd:
        os.fsync(fd)


def _record_ledger(entry: dict[str, Any]) -> None:
    with _ledger() as rows:
        for i, row in enumerate(rows):
            if row["id"] == entry["id"]:
                if row.get("restored_at"):
                    raise ValueError("台账已记录回迁")
                rows[i] = entry
                break
        else:
            rows.append(entry)
        _publish_ledger(rows)


def _check_idle(src: Path, expected_identity, action="move_external", *, reviewed=False) -> None:
    safety = evaluate_safety(str(src), collect_safety_context())
    if src.is_dir():
        if action != "move_external":
            raise ValueError("目录禁止直接移入废纸篓")
        check_dir_offload(src, expected_identity, safety, reviewed=reviewed, partial=False)
        if not helper_path("mp_transfer"):
            raise ValueError("目录外移需要原生校验程序")
    else:
        check_file(str(src), expected_identity, action, safety)
        if action in ("trash", "move_external") and helper_path("mp_locks"):
            require_native_idle(src)


def preflight_trash(source, expected_identity):
    try:
        if not os.path.isabs(source) or os.path.normpath(source) != source:
            raise ValueError("需要原始绝对路径")
        _check_idle(Path(source), expected_identity, "trash")
        return {"ok": True, "source": source, "identity": expected_identity}
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        return {"ok": False, "error": f"未通过文件或服务依赖检查，{exc}"}


def cmd_blockers(source: str, kind: str = "") -> dict[str, Any]:
    """Who keeps this item busy right now. Read only, and it names every process it cannot pin on an application.

    The window may ask an ordinary application to quit only when nothing else holds the item,
    and it asks again afterwards. The original action then repeats all of its own checks.
    """
    try:
        src = Path(source)
        if not src.is_absolute() or os.path.normpath(source) != source or src.resolve(strict=True) != src:
            raise ValueError("需要原始绝对路径")
        held, complete = lock_holders(src, directory=src.is_dir())
        hosts = targeted_cleanup.classify(kind, source)["hosts"] if kind else []
        # The volume ignores case and Unicode form, so a command line may spell the same path differently.
        key = scan_safety._key(src)
        owners = [name for root, names in INSTALLER_OWNERS.items()
                  if key != scan_safety._key(root) and scan_safety.path_is_same_or_inside(key, scan_safety._key(root))
                  for name in names]
        marks = [key, *map(scan_safety._fold, owners)]
        snapshot = targeted_cleanup.processes()
        for pid, exe in targeted_cleanup.host_processes(hosts, snapshot):
            held.setdefault(pid, exe)
        for pid, exe, argv in snapshot:
            command = scan_safety._fold(argv)
            if any(mark in command for mark in marks):
                held.setdefault(pid, exe)
        # ps may show the link in /Applications while the kernel reports the bundle on another disk.
        apps = sorted({os.path.realpath(app) for app in map(outer_app, held.values()) if app})
        others = sorted({os.path.basename(exe) or f"PID {pid}" for pid, exe in held.items() if not outer_app(exe)})
        return {"ok": True, "source": source, "complete": complete, "apps": apps, "others": others[:8],
                "process_count": len(held)}
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        return {"ok": False, "source": source, "error": f"无法核实占用进程，{exc}"}


def _external(target: Path, *, writing=True):
    # A writable archive folder on a mounted disk is also valid when the disk root itself
    # is read-only to this user.
    if not target.is_absolute() or target != target.resolve(strict=True) or is_package_path(target):
        raise ValueError("目标盘路径经过软链或封装包")
    mount = next((p for p in (target, *target.parents) if p.parent == _VOLUMES), None)
    if not mount or not mount.is_mount() or target.stat().st_dev != mount.stat().st_dev:
        raise ValueError("目标目录不在外接卷上")
    fs = _mount_fs_type(mount)
    if fs not in _ARCHIVE_FS:
        raise ValueError("外接盘访问受限或不支持该文件系统")
    # Owner and mode are made up by the driver on exFAT, FAT and SMB. Elsewhere the folder has to be
    # the user's own, 0755 included: what is archived goes into a 0700 folder created inside it.
    with _directory(target, owned=target != mount and fs in ("apfs", "hfs")):
        pass
    if not os.access(target, (os.W_OK if writing else os.R_OK) | os.X_OK):
        raise ValueError("外接盘访问受限或不支持该文件系统")
    return mount, fs


def nas_min_free_pct() -> float:
    return scan_safety.nas_min_free_pct(get_safety_policy()["alerts"])


def _check_capacity(target: Path, fs: str, size: int) -> None:
    usage = shutil.disk_usage(target)
    if fs != "smbfs":
        if usage.free < (size * 11 + 9) // 10 + 500_000_000:
            raise ValueError(f"目标盘空间不足，当前仅剩 {fmt_bytes(usage.free)}")
        return
    pct = nas_min_free_pct()
    if not nas_has_room(usage.total, usage.free, size, pct):
        required = nas_required_free(usage.total, pct)
        raise ValueError(f"NAS 归档后须保留 {fmt_bytes(required)} 剩余空间，"
                         f"当前剩余 {fmt_bytes(usage.free)}，本次需要 {fmt_bytes(size)}，已拒绝归档")


def _destination(src: Path, target: Path, size: int) -> Path:
    mount, fs = _external(target)
    if not helper_path("mp_transfer") and fs not in ("apfs", "hfs"):
        raise ValueError("此文件系统必须使用原生预检和归档策略")
    if mount.stat().st_dev == src.stat().st_dev or src in target.parents:
        raise ValueError("需要选择与源文件不同的卷")
    _check_capacity(target, fs, size)
    folder = target
    for component in ("MacPulse_Offload", dt.datetime.now(BEIJING).strftime("%Y-%m")):
        folder = folder / component
        folder.mkdir(mode=0o700, exist_ok=True)
        with _directory(folder) as fd:
            st = os.fstat(fd)
            if st.st_dev != target.stat().st_dev or st.st_uid != os.getuid():
                raise ValueError("目标目录或所有权与挂载卷不符")
    return Path(tempfile.mkdtemp(dir=folder, prefix="transfer-")) / src.name


def _copy(src: Path, dst: Path, size: int, progress) -> None:
    """Portable compatibility copy. The app always uses the native helper."""
    progress(12, f"正在拷贝 {fmt_bytes(size)}")
    if src.is_dir():
        shutil.copytree(src, dst, symlinks=True)
    else:
        with src.open("rb") as reader, dst.open("xb") as writer:
            shutil.copyfileobj(reader, writer, 1024 * 1024)
            writer.flush()
            os.fsync(writer.fileno())
        shutil.copystat(src, dst, follow_symlinks=False)


_TRANSFER_ERRORS = {"nas_min_free_space": "归档后 NAS 剩余空间会低于保留红线，已拒绝归档"}


def _helper_reply(result) -> dict[str, Any]:
    """The object a native helper printed, or {} when it crashed or printed anything else."""
    try:
        data = json.loads(result.stdout)
    except (ValueError, TypeError):
        return {}
    return data if isinstance(data, dict) else {}


def _transfer(*args, timeout=3600):
    exe = helper_path("mp_transfer")
    if not exe:
        raise ValueError("缺少原生搬移程序")
    result = _run_tracked([exe, *map(os.fspath, args)], timeout=timeout)
    if result.returncode:  # Judge by the exit status first. A crash leaves no reply worth parsing.
        code = str(_helper_reply(result).get("error") or f"exit_{result.returncode}")
        raise ValueError("原生搬移中止 " + _TRANSFER_ERRORS.get(code, code))
    data = _helper_reply(result)
    if data.get("ok") is not True or result.stderr:
        raise ValueError("原生搬移中止 " + str(data.get("error") or "invalid_response"))
    return data


def _digest(data, key):
    value = data.get(key)
    if not isinstance(value, str) or not _DIGEST.fullmatch(value):
        raise ValueError(f"缺少有效的 {key}")
    return value


def _verified(result):
    for name in ("source_identity_sha256", "destination_identity_sha256", "archive_identity_sha256", "manifest_sha256"):
        _digest(result, name)
    count = result.get("file_count")
    if (type(count) is not int or count <= 0 or count != result.get("verified_sha256_count")
            or type(result.get("bytes")) is not int or result["bytes"] < 0
            or type(result.get("archive_only")) is not bool
            or result.get("media_sync") not in ("full", "degraded")
            or result.get("write_nocache") is not True or result.get("read_nocache") is not True):
        raise ValueError("未完整校验每个文件，已保留原件")
    return result


def _parent_key(path):
    with _directory(path.parent) as fd:
        st = os.fstat(fd)
        return [st.st_dev, st.st_ino]


def _note_retained(entry, src: Path, identity) -> None:
    """The original never left. Say so in the ledger instead of leaving its move open."""
    if not entry or entry["original_action"] != "pending_trash" or not os.path.lexists(src):
        return
    try:
        if identity is None or file_identity(src.lstat()) == identity:
            _record_ledger({**entry, "original_action": "retained", "trash_path": None})
    except (OSError, ValueError):
        pass  # The pending entry still names both locations.


def cmd_offload(source: str, target_volume: str, post_action: str, stream: bool,
                expected_identity=None, *, reviewed=False) -> dict[str, Any]:
    src, target = Path(source), Path(target_volume)
    dst = None
    entry = recorded = None
    stage = "检查来源"

    def progress(percent, message):
        emit(stream, {"event": "progress", "percent": percent, "message": message})

    try:
        if (not source or not src.is_absolute() or os.path.normpath(source) != source or
                not target.is_absolute() or post_action not in ("trash", "archive") or src.is_mount()):
            raise ValueError("需要原始绝对路径和有效外移操作")
        src_key = scan_safety._key(src)
        if src.resolve(strict=True) != src or any(
                scan_safety.path_is_same_or_inside(src_key, scan_safety._key(p))
                for p in FORBIDDEN_OFFLOAD_PREFIXES):
            raise ValueError("不允许搬移核心目录或通过软链搬移")
        if expected_identity is not None and file_identity(src.lstat()) != expected_identity:
            raise ValueError("源文件自扫描后已变化，请重新扫描")
        progress(5, "正在检查目录、占用与目标盘容量…")
        _check_idle(src, expected_identity, reviewed=reviewed)
        parent = _parent_key(src)
        native, fs, trash_dir = helper_path("mp_transfer"), None, None
        if not native and Path(__file__).resolve().parent.parent.name == "Resources":
            raise ValueError("应用内缺少原生搬移程序")
        if native:
            _, fs = _external(target)
            red_line = ("--min-free-pct", f"{nas_min_free_pct():g}") if fs == "smbfs" else ()
            pre = _transfer("preflight", src, target, *red_line)
            total = pre["bytes"]
            if pre.get("fs_type") != fs or not pre.get("file_count"):
                raise ValueError("目标盘不匹配或没有可核验的数据文件")
        else:
            # M1 source-only tools have no bundled helpers. _check_idle
            # never allows a directory through this compatibility path.
            before = manifest(src)
            total = sum(e.size for e in before.values())
        if post_action == "trash" and fs != "smbfs":
            stage = "检查同卷废纸篓"
            trash_dir = _resolve_same_volume_trash(src)  # Before copying, so a refusal costs nothing.
        stage = "检查目标盘"
        dst = _destination(src, target, total)
        stage = "拷贝与逐文件核验"
        progress(12, f"正在拷贝并核对 {fmt_bytes(total)} 数据的 SHA-256…")
        if native:
            fingerprint = _digest(pre, "source_identity_sha256")
            verification = _verified(_transfer("copy", src, dst, "--expect-identity", fingerprint, *red_line))
            if (verification["source_identity_sha256"] != fingerprint or verification["bytes"] != total
                    or verification.get("fs_type") != fs or verification["file_count"] != pre["file_count"]):
                raise ValueError("拷贝期间来源或目标发生变化")
            archive = post_action == "archive" or verification["archive_only"] or fs == "smbfs"
        else:
            _copy(src, dst, total, progress)
            copied = manifest(dst)
            verification = verify(src, dst, before, progress, copied=copied)
            archive = post_action == "archive"
        txn = "offload_" + uuid.uuid4().hex
        entry = {
            **verification, "id": txn, "timestamp": dt.datetime.now(BEIJING).isoformat(timespec="seconds"),
            "source": str(src), "destination": str(dst), "bytes": total, "identity": expected_identity,
            "source_parent": parent, "size_human": fmt_bytes(total), "file_count": verification["verified_sha256_count"],
            "archive_only": archive, "original_action": "retained" if archive else "pending_trash",
            "trash_path": str(trash_dir / txn) if not archive else None,
        }
        stage = "写入台账"
        progress(94, "已校验副本，正在登记台账…")
        with uninterrupted():
            _record_ledger(entry)
            recorded = entry
        if archive:
            return {**entry, "ok": True, "warning": "仅已归档，原件保留在原路径", "ledger_path": str(OFFLOAD_LEDGER)}
        stage = "原件复核"
        _check_idle(src, expected_identity, reviewed=reviewed)
        if native:
            for path, key in ((dst, "destination_identity_sha256"), (src, "source_identity_sha256")):
                observed = _transfer("inspect", path)
                if _digest(observed, "source_identity_sha256") != entry[key]:
                    raise ValueError("副本或原件已变化，保留原件")
        else:
            if manifest(dst) != copied:
                raise ValueError("副本已变化，保留原件")
            if manifest(src) != before:
                raise ValueError("源文件已变化，保留原件")
        if _parent_key(src) != parent:
            raise ValueError("源目录已变化")
        stage = "移入废纸篓"
        with uninterrupted():
            ok, note = _move_to_macos_trash(entry)
            if not ok:
                raise ValueError(note)
            entry["original_action"] = "trashed"
            result = {**entry, "ok": True, "original_note": note, "ledger_path": str(OFFLOAD_LEDGER)}
            if verification.get("media_sync") == "degraded":
                result["warning"] = "设备仅支持 fsync，已完成 SHA-256 核验。清空废纸篓前请复核副本。"
            try:
                _record_ledger(entry)
            except (OSError, ValueError) as exc:
                result["warning"] = f"原件已移入废纸篓，台账状态更新失败，{exc}"
        progress(100, "搬移完成")
        return result
    except SystemExit:  # Cancelled by the window.
        _note_retained(recorded, src, expected_identity)
        raise
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, RuntimeError) as exc:
        _note_retained(recorded, src, expected_identity)
        return {"ok": False, "error": f"{stage}失败，{exc}", "source": str(src),
                "destination": str(dst) if dst else "", "source_exists": os.path.lexists(src)}


def cmd_restore(txn_id: str):
    """Replay a verified archive, without replacing any existing directory entry."""
    try:
        if not _TXN.fullmatch(txn_id):
            raise ValueError("无效的外移编号")
        with _ledger() as rows:
            row = next((r for r in rows if r["id"] == txn_id), None)
            if (not row or row.get("original_action") not in ("trashed", "pending_trash")
                    or row.get("restored_at") or row.get("archive_only") is not False):
                raise ValueError("未找到可回迁的记录")
            src, archive = Path(row["source"]), Path(row["destination"])
            trash = _trash_location(src.parent)[0] / txn_id
            identity = row["identity"]
            if (not in_data_folder(src) or str(src) != row["source"]
                    or row.get("trash_path") != str(trash) or _parent_key(src) != row["source_parent"]
                    or src.parent.resolve(strict=True) != src.parent or os.path.lexists(src)):
                raise ValueError("原路径已占用或父目录身份变化，禁止覆盖")
            if row["original_action"] == "pending_trash":
                posix_mode = _path_fs_type(src) not in _NO_POSIX_MODE_FS
                with _directory(trash.parent, private=posix_mode, owned=True) as fd:
                    moved = os.stat(trash.name, dir_fd=fd, follow_symlinks=False)
                    if (moved.st_dev, moved.st_ino) != (identity["device"], identity["inode"]):
                        raise ValueError("原件移入状态不明")
            safety = evaluate_safety(str(src), collect_safety_context())
            if (safety["hard_protected"] or
                    (stat.S_ISDIR(identity["mode"]) and dir_action(src, identity, safety, reviewed=True,
                                                                 partial=False) != "move_external") or
                    (not stat.S_ISDIR(identity["mode"]) and
                     (not stat.S_ISREG(identity["mode"]) or file_action(src) != "move_external"))):
                raise ValueError(safety["hard_reason"] or "原路径不在审核范围")
            if (str(archive) != row["destination"] or archive.name != src.name
                    or archive.resolve(strict=True) != archive or is_package_path(archive)
                    or not archive.parent.name.startswith("transfer-")
                    or not re.fullmatch(r"\d{4}-\d{2}", archive.parents[1].name)
                    or archive.parents[2].name != "MacPulse_Offload"):
                raise ValueError("归档路径不符合台账约束")
            _external(archive.parents[3], writing=False)
            digest = _digest(row, "manifest_sha256")
            checked = _transfer("hash", archive)
            if (_digest(checked, "manifest_sha256") != digest or checked.get("read_nocache") is not True
                    or checked["bytes"] != row["bytes"] or checked["file_count"] != row["file_count"]):
                raise ValueError("归档 SHA-256 校验失败，已中止回迁")
            if _digest(checked, "archive_identity_sha256") != _digest(row, "archive_identity_sha256"):
                raise ValueError("归档文件身份或元数据发生变化，已中止回迁")
            if shutil.disk_usage(src.parent).free < row["bytes"] + 500_000_000:
                raise ValueError("原卷剩余空间不足")
            if _parent_key(src) != row["source_parent"]:
                raise ValueError("原父目录已变化")
            result = _verified(_transfer("copy", archive, src, "--expect-identity",
                                         _digest(checked, "source_identity_sha256"), "--expect-sha256", digest))
            if result["manifest_sha256"] != digest or result["archive_only"]:
                raise ValueError("回迁核验异常，请复核副本")
            with uninterrupted():
                row.update(original_action="restored",
                           restored_at=dt.datetime.now(BEIJING).isoformat(timespec="seconds"))
                _publish_ledger(rows)
            return {**result, "id": txn_id, "restored": str(src), "archive_retained": True}
    except (OSError, ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError, RuntimeError) as exc:
        return {"ok": False, "error": f"回迁失败，{exc}"}


def _trash_name(src: Path, txn: str) -> str:
    """Recognisable in Finder and unique. The opaque id alone when the name is too long."""
    name = f"{src.stem} ({txn[-8:]}){src.suffix}"
    return name if len(os.fsencode(name)) <= 255 else txn


def cmd_trash_targeted(kind: str, source: str, expected_identity) -> dict[str, Any]:
    """Trash one reviewed file or allowlisted cache folder. Never a general folder delete.

    The rule is derived again from the path. Every condition is checked twice on
    live data, the second time after the ledger entry and right before the rename.
    """
    src, entry = Path(source), None
    try:
        if not isinstance(expected_identity, dict):
            raise ValueError("文件标识缺失，请刷新列表")
        facts = targeted_cleanup.authorize(kind, source, expected_identity)
        parent = _parent_key(src)
        trash = _resolve_same_volume_trash(src)
        free_before = shutil.disk_usage(src.parent).free
        private, measured = private_bytes(source)
        shared = max(0, facts["bytes"] - private) if measured else 0
        txn = "trash_" + uuid.uuid4().hex
        entry = {
            "id": txn, "timestamp": dt.datetime.now(BEIJING).isoformat(timespec="seconds"), "kind": kind,
            "group": facts["group"], "source": source, "destination": "", "bytes": facts["bytes"],
            "size_human": fmt_bytes(facts["bytes"]), "file_count": facts["files"], "identity": expected_identity,
            "source_parent": parent, "archive_only": False, "original_action": "pending_trash",
            "trash_path": str(trash / _trash_name(src, txn)), "shared_bytes": shared,
        }
        _record_ledger(entry)
        targeted_cleanup.authorize(kind, source, expected_identity)
        warning = {}
        with uninterrupted():
            _, note = _move_to_macos_trash(entry)
            entry["original_action"] = "trashed"
            # The baseline for checking, once the Trash is emptied, whether the space came back.
            entry["avail_after"] = free_after = shutil.disk_usage(src.parent).free
            try:
                _record_ledger(entry)
            except (OSError, ValueError) as exc:
                warning["warning"] = f"已移入废纸篓，台账状态更新失败，{exc}"
        gap = diagnose_reclaim_gap(facts["bytes"], free_before, free_after, str(trash), trashed=True, shared_bytes=shared)
        return {**entry, "ok": True, "original_note": note, "ledger_path": str(OFFLOAD_LEDGER), "reclaim": gap,
                "message": f"已移入废纸篓，约 {entry['size_human']}。{gap['message']}", **warning}
    except SystemExit:  # Cancelled by the window.
        _note_retained(entry, src, None)
        raise
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as exc:
        _note_retained(entry, src, None)
        return {"ok": False, "error": f"未移入废纸篓，{exc}", "source": source, "source_exists": os.path.lexists(src)}


_REVIEWED_FORBIDDEN_EXACT = frozenset({
    "/", str(HOME), *(str(p) for p in DATA_ROOTS),
    str(HOME / "Library"), str(HOME / "Library/Caches"), str(HOME / ".cache"),
    "/Applications", "/System", "/Library", "/Users", "/Volumes",
})


def _authorize_reviewed_trash(source: str, expected_identity: dict[str, Any]) -> dict[str, Any]:
    """Verify an unprotected item explicitly marked confirmed_obsolete by the user.

    Hard-protected paths, recovery trees, service dirs, packages, symlinks, active
    locks, and items written after confirmation are unconditionally refused.
    """
    if (not isinstance(source, str) or not os.path.isabs(source) or os.path.normpath(source) != source
            or source.startswith("//") or "\0" in source):
        raise ValueError("需要原始绝对路径")
    if source in _REVIEWED_FORBIDDEN_EXACT or os.path.dirname(source) == "/Volumes":
        raise ValueError("系统、卷根或用户主目录禁止直接移入废纸篓")
    if is_blocked_sensitive_path(source) or is_package_path(source):
        raise ValueError("受保护的敏感路径或封装包禁止直接移入废纸篓")
    guarded = user_protection(source)
    if guarded:
        raise ValueError(guarded)
    src = Path(source)
    st = src.lstat()
    if stat.S_ISLNK(st.st_mode) or os.path.realpath(source) != source:
        raise ValueError("路径经过软链，已保留原件")
    if st.st_uid != os.getuid():
        raise ValueError("不属于当前用户，已保留原件")
    is_dir = stat.S_ISDIR(st.st_mode)
    if not is_dir and not stat.S_ISREG(st.st_mode):
        raise ValueError("只允许普通文件或目录移入废纸篓")
    if is_dir and os.path.ismount(source) or not is_dir and st.st_nlink != 1:
        raise ValueError("挂载点或共享硬链接已锁定")
    if file_identity(st) != expected_identity:
        raise ValueError("文件标识缺失或已变化，请重新扫描")
    safety = evaluate_safety(source, collect_safety_context())
    if safety["hard_protected"] or safety["active_procs"] or safety["launchd_refs"] or safety["symlink_refs"]:
        raise ValueError(safety["hard_reason"] or "该路径受硬保护或存在活跃依赖")
    mark = user_memory.resolve_memory_for_path(source, persist_invalidation=True)
    if mark and mark.get("kept_below"):
        raise ValueError("目录内含「长期有用」保护标记，已中止")
    if not mark or mark.get("intent") != user_memory.OBSOLETE or not mark.get("effective"):
        raise ValueError("需先由用户明确标记为「确认已废弃」且标记后无新写入")
    if is_dir:
        keeps = user_memory.MemoryIndex(r for r in user_memory.load_memories() if r["intent"] == user_memory.KEEP)
        keep_keys = tuple(keeps.keep_paths)
        size = files = entries = 0
        linked: set[int] = set()
        def _fail(exc):
            raise exc
        for root_dir, dirs, names, fd in os.fwalk(source, onerror=_fail, follow_symlinks=False):
            for name in dirs + names:
                entries += 1
                if entries > targeted_cleanup.WALK_LIMIT:
                    raise ValueError("目录内条目过多，无法完整核对")
                if scan_safety._fold(name) == SENTINEL:
                    raise ValueError(f"目录内含 {SENTINEL} 保护标记，已中止")
                child_path = os.path.join(root_dir, name)
                if is_blocked_sensitive_path(child_path):
                    raise ValueError("目录内含受保护敏感文件，已中止")
                if keep_keys:
                    ck = scan_safety._key(child_path)
                    if any(scan_safety.path_is_same_or_inside(ck, k) or scan_safety.path_is_same_or_inside(k, ck) for k in keep_keys):
                        raise ValueError("目录内含「长期有用」保护标记，已中止")
                cst = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if cst.st_uid != st.st_uid or cst.st_dev != st.st_dev:
                    raise ValueError("目录内含其他用户文件或挂载点，已中止")
                if not stat.S_ISDIR(cst.st_mode):
                    files += 1
                    if cst.st_nlink == 1 or cst.st_ino not in linked:
                        size += cst.st_blocks * 512
                    if cst.st_nlink > 1:
                        linked.add(cst.st_ino)
    else:
        size, files = st.st_blocks * 512, 1
    if helper_path("mp_locks"):
        require_native_idle(source, directory=is_dir)
    if file_identity(src.lstat()) != expected_identity:
        raise ValueError("核对期间文件发生变化")
    return {"bytes": size, "files": files, "is_dir": is_dir, "identity": expected_identity}


def cmd_trash_reviewed(source: str, expected_identity) -> dict[str, Any]:
    """Move an unprotected, user-confirmed-obsolete item atomically to same-volume Trash."""
    src, entry = Path(source), None
    try:
        if not isinstance(expected_identity, dict):
            raise ValueError("文件标识缺失，请重新扫描")
        facts = _authorize_reviewed_trash(source, expected_identity)
        parent = _parent_key(src)
        trash = _resolve_same_volume_trash(src)
        free_before = shutil.disk_usage(src.parent).free
        private, measured = private_bytes(source)
        shared = max(0, facts["bytes"] - private) if measured else 0
        txn = "trash_" + uuid.uuid4().hex
        entry = {
            "id": txn, "timestamp": dt.datetime.now(BEIJING).isoformat(timespec="seconds"),
            "kind": "user_reviewed", "group": "confirmed_obsolete", "source": source, "destination": "",
            "bytes": facts["bytes"], "size_human": fmt_bytes(facts["bytes"]), "file_count": facts["files"],
            "identity": expected_identity, "source_parent": parent, "archive_only": False,
            "original_action": "pending_trash", "trash_path": str(trash / _trash_name(src, txn)),
            "shared_bytes": shared,
        }
        _record_ledger(entry)
        _authorize_reviewed_trash(source, expected_identity)
        warning: dict[str, str] = {}
        with uninterrupted():
            _, note = _move_to_macos_trash(entry)
            entry["original_action"] = "trashed"
            entry["avail_after"] = free_after = shutil.disk_usage(src.parent).free
            try:
                _record_ledger(entry)
            except (OSError, ValueError) as exc:
                warning["warning"] = f"已移入废纸篓，台账状态更新失败，{exc}"
        gap = diagnose_reclaim_gap(facts["bytes"], free_before, free_after, str(trash), trashed=True, shared_bytes=shared)
        return {**entry, "ok": True, "original_note": note, "ledger_path": str(OFFLOAD_LEDGER), "reclaim": gap,
                "message": f"已移入废纸篓，约 {entry['size_human']}。{gap['message']}", **warning}
    except SystemExit:
        _note_retained(entry, src, None)
        raise
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as exc:
        _note_retained(entry, src, None)
        return {"ok": False, "error": f"未移入废纸篓，{exc}", "source": source, "source_exists": os.path.lexists(src)}


def cmd_sqlite_vacuum(source: str):
    try:
        path = Path(source)
        if (not in_data_folder(path) or path.resolve(strict=True) != path or str(path) != source
                or path.suffix.casefold() not in (".db", ".sqlite", ".sqlite3")):
            raise ValueError("仅允许用户资料目录中的独立 SQLite 数据库")
        safety = evaluate_safety(source, collect_safety_context())
        # Permit the database classification alone, never a service or active DB.
        if safety["hard_reason"] != "数据库或配置文件":
            raise ValueError(safety["hard_reason"] or "未通过安全检查")
        return _transfer("vacuum", path)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        return {"ok": False, "error": f"数据库整理失败，{exc}"}


# ---------------------------------------------------------------------------
# 2. Strictly Whitelisted Official Cleanup Commands
# ---------------------------------------------------------------------------
# brew prints "freed approximately 1.2GB", uv "Removed 12 files (3.4GiB)", pip "Files removed: 9 (5.6 MB)".
_FREED = re.compile(r"(?:freed|removed)[^\n]{0,60}?(\d+(?:\.\d+)?)\s*([KMGT])(i?)B\b", re.I)


def _claimed_bytes(output: str) -> int:
    """What the tool itself says it released, or 0."""
    found = _FREED.findall(output)
    if not found:
        return 0
    number, unit, binary = found[-1]
    return int(float(number) * (1024 if binary else 1000) ** ("KMGT".index(unit.upper()) + 1))


def _settled_free(before: int, expected: int) -> int:
    """APFS returns blocks a moment after the unlink. Wait at most two seconds for them."""
    for _ in range(4):
        free = shutil.disk_usage("/").free
        if free - before >= expected * RECLAIM_MIN_SHARE:
            return free
        time.sleep(0.5)
    return shutil.disk_usage("/").free


_TCC_DB = "/Library/Application Support/com.apple.TCC/TCC.db"


def _resolve_trusted_executable(program: str) -> str | None:
    """Resolve whitelisted executables only from fixed trusted paths, never arbitrary PATH."""
    if os.path.isabs(program):
        return program if os.path.isfile(program) and os.access(program, os.X_OK) else None
    candidates_map = {
        "brew": ("/opt/homebrew/bin/brew", "/usr/local/bin/brew"),
        "uv": (
            str(HOME / ".local/bin/uv"),
            "/opt/homebrew/bin/uv",
            "/usr/local/bin/uv",
            str(HOME / ".cargo/bin/uv"),
        ),
    }
    for candidate in candidates_map.get(program, ()):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _check_xcode_simctl() -> str | None:
    """Verify Xcode developer tools and simctl exist without triggering CLT install popups."""
    try:
        sel = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return "未能检测 Xcode 开发者目录，已跳过模拟器清理"
    dev_dir = (sel.stdout or "").strip()
    if sel.returncode != 0 or not dev_dir or not os.path.isabs(dev_dir):
        return "本机未安装 Xcode 开发者工具（xcode-select -p 未就绪），无法清理模拟器"
    simctl = os.path.join(dev_dir, "usr", "bin", "simctl")
    if not os.path.isfile(simctl):
        return f"当前开发者目录不含 simctl（{dev_dir}），仅安装完整 Xcode 时才可清理 iOS 模拟器"
    return None


def _check_fda_for_tmutil() -> str | None:
    """Fail fast with a clear FDA hint when TCC.db cannot be opened."""
    try:
        fd = os.open(_TCC_DB, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except PermissionError:
        return "瘦身本地时间机器快照需要「完全磁盘访问权限」（Full Disk Access），请在系统设置 → 隐私与安全性 → 完全磁盘访问权限 中授权后重试"
    except OSError:
        return None
    else:
        os.close(fd)
        return None


def cmd_run_whitelisted(cmd_id: str, expected_bytes: int = 0) -> dict[str, Any]:
    spec = SAFE_COMMANDS.get(cmd_id)
    if not spec:
        return {"ok": False, "error": f"不在安全白名单内的命令 ID: {cmd_id}"}
    argv = list(spec["argv"])
    exe = _resolve_trusted_executable(argv[0])
    if not exe:
        return {"ok": False, "error": f"本机受信任路径中未找到可执行程序：{argv[0]}"}
    argv[0] = exe
    if cmd_id == "xcode_sim_unavailable" and argv[:2] == ["/usr/bin/xcrun", "simctl"]:
        err = _check_xcode_simctl()
        if err:
            return {"ok": False, "cmd_id": cmd_id, "display": spec["display"], "error": err}
    if cmd_id == "tm_thin_snapshots" and argv[0] == "/usr/bin/tmutil":
        err = _check_fda_for_tmutil()
        if err:
            return {"ok": False, "cmd_id": cmd_id, "display": spec["display"], "error": err}

    free_before = shutil.disk_usage("/").free
    t0 = time.monotonic()
    try:
        p = _run_tracked(argv, timeout=90, text=True)  # brew and uv start children of their own.
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "命令执行超时（90s）"}

    combined = ((p.stdout or "") + "\n" + (p.stderr or "")).strip()
    expected = max(0, expected_bytes, _claimed_bytes(combined)) if p.returncode == 0 else 0
    free_after = _settled_free(free_before, expected) if expected else shutil.disk_usage("/").free
    reclaimed = max(0, free_after - free_before)
    gap = diagnose_reclaim_gap(expected, free_before, free_after) if p.returncode == 0 else None
    return {
        "ok": p.returncode == 0,
        "cmd_id": cmd_id,
        "display": spec["display"],
        "returncode": p.returncode,
        "elapsed_ms": int((time.monotonic() - t0) * 1000),
        "reclaimed_bytes": reclaimed,
        "reclaimed_human": fmt_bytes(reclaimed),
        "free_after_human": fmt_bytes(free_after),
        "output": combined[-800:],
        "reclaim": gap,
        **({"message": gap["message"]} if gap and gap["status"] == "gap" else {}),
    }


# ---------------------------------------------------------------------------
# Protection decided by the user. Only ever adds protection.
# ---------------------------------------------------------------------------
def cmd_protect_dir(path: str, mode: str = "sentinel") -> dict[str, Any]:
    """Mark a folder with an empty marker file, or pin its path in the private settings."""
    try:
        target = Path(path)
        if not target.is_absolute() or os.path.normpath(path) != path or target.resolve(strict=True) != target:
            raise ValueError("需要不经过软链的原始绝对路径")
        st = target.lstat()
        if st.st_uid != os.getuid():
            raise ValueError("只能保护当前用户的项目")
        is_dir = stat.S_ISDIR(st.st_mode)
        is_top_app = (len(target.parts) == 3 and target.parent == Path("/Applications")
                      and target.suffix.casefold() == ".app" and len(target.name) > 4)
        if (len(target.parts) <= 3 and not is_top_app) or target == HOME or target.is_mount():
            raise ValueError("范围过大，请选择更具体的目录")
        if mode == "sentinel":
            if not is_dir:
                raise ValueError("保护标记只能放在目录内，单个文件请使用 pin")
            # A file inside a bundle breaks its signature.
            if is_package_path(target):
                raise ValueError("封装包内不能写入标记，请使用 pin")
            with _directory(target) as folder:
                if (os.fstat(folder).st_dev, os.fstat(folder).st_ino) != (st.st_dev, st.st_ino):
                    raise ValueError("目录已变化")
                try:
                    os.close(os.open(scan_safety.SENTINEL, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600,
                                     dir_fd=folder))
                except FileExistsError:
                    pass
        else:
            _pin("protected_dirs" if is_dir else "keep_paths", path)
        if not scan_safety.user_protection(path):
            raise ValueError("写入后未能确认保护已生效")
        return {"ok": True, "path": path, "mode": mode,
                "message": f"已保护「{target.name}」，其中内容不再允许清理或外移。"
                           + (f"删除其中的 {scan_safety.SENTINEL} 可解除。" if mode == "sentinel" else
                              "编辑 pinned_decisions.json 可解除。")}
    except (OSError, ValueError, RuntimeError) as exc:
        return {"ok": False, "path": path, "error": f"未能设置保护，{exc}"}


def _pin(key: str, path: str) -> None:
    pins = scan_safety.PINS_PATH
    pins.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with _directory(pins.parent) as folder:
        st = os.fstat(folder)
        if st.st_uid != os.getuid() or st.st_mode & 0o022:
            raise ValueError("设置目录可被其他用户写入")
        # Two windows may protect at once. The folder itself serves as the lock.
        fcntl.flock(folder, fcntl.LOCK_EX)
        data = {"version": 1, **{k: list(v) for k, v in scan_safety.load_pins(pins).items()}}
        if path not in data[key]:
            data[key].append(path)
            scan_safety.parse_pins(data)
            atomic_write(pins, json_bytes(data), sync=True)


# ---------------------------------------------------------------------------
# 3. Root-Cause Prescriptions (治本修复)
# ---------------------------------------------------------------------------
def _patch_ae_folder(raw: bytes, current: str, target: str) -> bytes:
    """Replace only the exact value. Preserve CR, mixed line endings and non-UTF8 bytes."""
    if any(c in target for c in ('"', '\r', '\n')):
        raise ValueError("AE 目录名中含不支持的字符")
    # A section ends where a line starts with the next header. A bracket inside a value ends nothing.
    head = re.search(rb'(?:\A|[\r\n])\["Disk Cache Controls"\]', raw)
    if not head:
        return raw
    following = re.compile(rb"[\r\n]\[").search(raw, head.end())
    match = re.compile(rb'"Folder\s*\d*"\s*=\s*"([^"]+)"').search(
        raw, head.end(), following.start() if following else len(raw))
    if not match or match[1] != os.fsencode(current):
        return raw
    return raw[:match.start(1)] + os.fsencode(target) + raw[match.end(1):]


def _read_ds_tweak():
    """(present, value). Exporting the domain keeps the type that `defaults read` drops."""
    domain, key = DS_TWEAK
    proc = subprocess.run(["/usr/bin/defaults", "export", domain, "-"], capture_output=True, timeout=5)
    if proc.returncode:
        raise ValueError("无法读取 .DS_Store 网络写入设置")
    values = plistlib.loads(proc.stdout) if proc.stdout.strip() else {}
    if not isinstance(values, dict):
        raise ValueError("无法读取 .DS_Store 网络写入设置")
    return key in values, values.get(key)


def _write_ds_tweak(present, value):
    domain, key = DS_TWEAK
    if not present:
        args = ["delete", domain, key]
    elif type(value) is bool:
        args = ["write", domain, key, "-bool", "true" if value else "false"]
    elif type(value) is int:
        args = ["write", domain, key, "-int", str(value)]
    elif type(value) is str:
        args = ["write", domain, key, "-string", value]
    else:
        raise ValueError("原设置的类型不受支持，未作修改")
    if not present and not _read_ds_tweak()[0]:
        return
    proc = subprocess.run(["/usr/bin/defaults", *args], capture_output=True, text=True, timeout=5)
    if proc.returncode:
        raise ValueError(proc.stderr.strip() or "defaults 写入失败")
    now_present, now = _read_ds_tweak()
    if now_present != present or present and (type(now) is not type(value) or now != value):
        raise ValueError("写入后未能确认设置，请稍后重试")


def _load_tweaks():
    try:
        fd = os.open(TWEAKS_BACKUP, os.O_RDONLY | _NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return {}
    with os.fdopen(fd, "rb") as file:
        st = os.fstat(fd)
        if (not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_uid != os.getuid() or st.st_mode & 0o077
                or st.st_size > 65536):
            raise ValueError("设置备份的权限或身份异常")
        data = json.load(file)
    if not isinstance(data, dict) or any(not isinstance(v, dict) or type(v.get("present")) is not bool
                                         for v in data.values()):
        raise ValueError("设置备份格式异常，未作修改")
    return data


def _save_tweaks(data):
    _cache()
    atomic_write(TWEAKS_BACKUP, json_bytes(data), sync=True)  # A private 0600 staging file is renamed into place.


_DS_RELOGIN = "需要重新登录或重启电脑后，访达才会采用新设置。"


def _apply_ds_tweak():
    saved = _load_tweaks()
    present, value = _read_ds_tweak()
    if present and value in (True, 1):
        return {"ok": True, "fix_id": DS_TWEAK_ID, "message": "已停止在网络盘写入 .DS_Store，无需重复设置。",
                "can_revert": DS_TWEAK_ID in saved}
    # An existing backup holds the true original. Never replace it with a later value, nor drop it
    # because this attempt failed.
    added = DS_TWEAK_ID not in saved
    if added:
        if present and type(value) not in (bool, int, str):
            raise ValueError("原设置的类型不受支持，未作修改")
        saved[DS_TWEAK_ID] = {"domain": DS_TWEAK[0], "key": DS_TWEAK[1], "present": present, "value": value,
                              "saved_at": dt.datetime.now(BEIJING).isoformat(timespec="seconds")}
        _save_tweaks(saved)
    try:
        _write_ds_tweak(True, True)
    except (OSError, ValueError, subprocess.SubprocessError):
        if added and _read_ds_tweak() == (present, value):  # Nothing changed, so there is nothing to restore.
            del saved[DS_TWEAK_ID]
            _save_tweaks(saved)
        raise
    return {"ok": True, "fix_id": DS_TWEAK_ID, "can_revert": True,
            "message": "已停止在网络盘写入 .DS_Store，原值已备份，可随时恢复。" + _DS_RELOGIN}


def cmd_revert_fix(fix_id: str) -> dict[str, Any]:
    if fix_id != DS_TWEAK_ID:
        return {"ok": False, "error": f"此项不支持恢复 {fix_id}"}
    saved = _load_tweaks()
    original = saved.get(DS_TWEAK_ID)
    if not original:
        return {"ok": False, "error": "没有可恢复的备份，当前设置未改动"}
    _write_ds_tweak(original["present"], original.get("value"))
    del saved[DS_TWEAK_ID]
    _save_tweaks(saved)
    return {"ok": True, "fix_id": fix_id, "message": "已恢复 .DS_Store 写入设置的原值。" + _DS_RELOGIN}


def cmd_apply_fix(fix_id: str, target_volume: str) -> dict[str, Any]:
    if fix_id == DS_TWEAK_ID:
        return _apply_ds_tweak()
    tvol = os.path.abspath(target_volume)
    if fix_id in ("screencapture_location", "ae_disk_cache"):
        if tvol not in {v["path"] for v in get_mounted_external_volumes()}:
            return {"ok": False, "error": f"目标盘未挂载或不可写：{tvol}"}
    if fix_id == "screencapture_location":
        dest_dir = os.path.join(tvol, "ScreenRecordings")
        os.makedirs(dest_dir, exist_ok=True)
        p = subprocess.run(
            ["/usr/bin/defaults", "write", "com.apple.screencapture", "location", dest_dir],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if p.returncode != 0:
            return {"ok": False, "error": p.stderr.strip() or "defaults write 失败"}
        subprocess.run(["/usr/bin/killall", "SystemUIServer"], capture_output=True, timeout=5)
        chk = subprocess.run(
            ["/usr/bin/defaults", "read", "com.apple.screencapture", "location"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if chk.returncode or chk.stdout.strip() != dest_dir:
            return {"ok": False, "error": "写入后未能确认录屏保存位置，请检查系统设置"}
        return {
            "ok": True,
            "fix_id": fix_id,
            "message": f"已确认系统录屏和截屏默认保存路径为 {dest_dir}",
            "new_path": dest_dir,
        }

    if fix_id == "ae_disk_cache":
        # AE writes its preferences on exit and would undo the change. Judge by the executable: a document
        # or a terminal command that mentions After Effects is not AE.
        ae_running = any("after effects" in exe.casefold() for _, exe, _ in targeted_cleanup.processes())
        ae_cfg = inspect_ae_disk_cache_config()
        versions = ae_cfg.get("versions") or []
        if not versions:
            return {
                "ok": False,
                "error": "未找到 After Effects 偏好配置文件，请在 AE 菜单「设置 → 媒体和磁盘缓存」手动选择该外接盘。",
            }
        target_dir = os.path.join(tvol, "AE_Disk_Cache")
        if ae_running:
            return {
                "ok": False,
                "error": f"检测到 After Effects 正在运行（此时改配置文件会被退出时覆盖）。请先退出 AE 后再点一次，或在 AE 设置→媒体和磁盘缓存中手动指向 {target_dir}。",
                "target_dir": target_dir,
            }
        updated = []
        for v in versions:
            if not v.get("on_system_drive") or not v.get("enabled", True):
                continue
            pf = Path(v["prefs_file"])
            if not pf.is_file() or pf.is_symlink():
                continue
            raw_bytes = pf.read_bytes()
            revised = _patch_ae_folder(raw_bytes, v["disk_cache_folder"], target_dir)
            if revised == raw_bytes:
                continue
            os.makedirs(target_dir, exist_ok=True)
            bak = pf.with_suffix(pf.suffix + ".macpulse.bak")
            if bak.exists() and bak.read_bytes() != raw_bytes:
                bak = pf.with_suffix(pf.suffix + "." + uuid.uuid4().hex + ".macpulse.bak")
            if not bak.exists():
                if helper_path("mp_transfer"):
                    _transfer("clone", pf, bak)
                else:
                    atomic_write(bak, raw_bytes, sync=True)
            if bak.is_symlink() or bak.read_bytes() != raw_bytes:
                raise ValueError("备份未通过校验")
            if pf.read_bytes() != raw_bytes:
                return {"ok": False, "error": f"偏好文件已变化，已停止写入 {pf.name}"}
            atomic_write(pf, revised, sync=True)
            updated.append(f"AE {v['version']} -> {target_dir}")
        if not updated:
            return {"ok": False, "error": "未匹配到 Disk Cache Folder 键，请在 AE 设置中手动指定。"}
        return {
            "ok": True,
            "fix_id": fix_id,
            "message": f"✓ 已自动备份原配置（.macpulse.bak）并将磁盘缓存路径改指外接盘：{', '.join(updated)}。下次打开 AE 即自动写入外接盘！",
            "new_path": target_dir,
        }

    return {"ok": False, "error": f"未知治本处方 ID: {fix_id}"}


def main() -> int:
    parser = argparse.ArgumentParser(description="MacPulse v4.0 Safe Executor")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("preflight-trash")
    p_check.add_argument("--source", required=True)
    p_check.add_argument("--identity", type=json.loads, required=True)

    p_busy = sub.add_parser("blockers")
    p_busy.add_argument("--source", required=True)
    p_busy.add_argument("--kind", default="", choices=("", *targeted_cleanup.KINDS[:3]))

    p_off = sub.add_parser("offload")
    p_off.add_argument("--source", required=True)
    p_off.add_argument("--target-volume", required=True)
    p_off.add_argument("--identity", type=json.loads, required=True)
    p_off.add_argument("--post-action", default="trash", choices=["trash", "archive"])
    p_off.add_argument("--review-directory", action="store_true")
    sub.add_parser("restore").add_argument("--id", "--txn-id", required=True)
    sub.add_parser("sqlite-vacuum").add_argument("--source", "--db", required=True)
    p_off.add_argument("--stream-progress", action="store_true")

    p_rc = sub.add_parser("run-cmd")
    p_rc.add_argument("--cmd-id", required=True)
    p_rc.add_argument("--expected-bytes", type=int, default=0)

    p_guard = sub.add_parser("protect-dir")
    p_guard.add_argument("--path", required=True)
    p_guard.add_argument("--mode", default="sentinel", choices=["sentinel", "pin"])

    p_fix = sub.add_parser("apply-fix")
    p_fix.add_argument("--fix-id", required=True)
    p_fix.add_argument("--target-volume", default="/")
    sub.add_parser("revert-fix").add_argument("--fix-id", required=True)

    p_trash = sub.add_parser("trash-targeted")
    p_trash.add_argument("--kind", required=True, choices=targeted_cleanup.KINDS[:3])
    p_trash.add_argument("--source", required=True)
    p_trash.add_argument("--identity", type=json.loads, required=True)

    p_rtrash = sub.add_parser("trash-reviewed")
    p_rtrash.add_argument("--source", required=True)
    p_rtrash.add_argument("--identity", type=json.loads, required=True)

    args = parser.parse_args()
    if args.cmd == "preflight-trash":
        res = preflight_trash(args.source, args.identity)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res["ok"] else 1

    if args.cmd == "blockers":
        res = cmd_blockers(args.source, args.kind)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res["ok"] else 1

    if args.cmd in ("restore", "sqlite-vacuum"):
        res = cmd_restore(args.id) if args.cmd == "restore" else cmd_sqlite_vacuum(args.source)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1

    if args.cmd == "offload":
        res = cmd_offload(args.source, args.target_volume, args.post_action, args.stream_progress, args.identity,
                          reviewed=args.review_directory)
        if args.stream_progress:
            emit(True, {"event": "result", "data": res})
        else:
            sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if args.cmd == "run-cmd":
        res = cmd_run_whitelisted(args.cmd_id, args.expected_bytes)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if args.cmd == "protect-dir":
        res = cmd_protect_dir(args.path, args.mode)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res["ok"] else 1

    if args.cmd == "trash-targeted":
        res = cmd_trash_targeted(args.kind, args.source, args.identity)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res["ok"] else 1

    if args.cmd == "trash-reviewed":
        res = cmd_trash_reviewed(args.source, args.identity)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res["ok"] else 1

    if args.cmd in ("apply-fix", "revert-fix"):
        try:
            res = (cmd_apply_fix(args.fix_id, args.target_volume) if args.cmd == "apply-fix"
                   else cmd_revert_fix(args.fix_id))
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            res = {"ok": False, "error": str(exc)}
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    return 2


if __name__ == "__main__":
    _install_cli_signal_handlers()
    raise SystemExit(main())
