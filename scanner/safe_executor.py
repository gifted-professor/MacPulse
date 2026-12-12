#!/usr/bin/env python3
"""Local MacPulse actions. Verify each regular file before trashing the source.

The transfer ledger records a verified copy before requesting Finder Trash.
A digest covers the entire manifest. Only three example hashes are retained.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import json
import os
import re
import shutil
import tempfile
import uuid
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from apfs_ledger import fmt_bytes, get_mounted_external_volumes
from scan_io import BEIJING, atomic_write, json_bytes
from scan_tree import file_identity
from offload_checks import manifest, verify
from agent_tools import inspect_ae_disk_cache_config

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
        "argv": ["/usr/bin/tmutil", "thinlocalsnapshots", "/", "20000000000", "4"],
        "display": "tmutil thinlocalsnapshots / 20000000000 4",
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


def _move_to_macos_trash(path: str) -> tuple[bool, str]:
    # Pass the path as data, and never retry an ambiguous Finder outcome by
    # renaming into an existing Trash entry.
    script = """on run argv
    set targetFile to POSIX file (item 1 of argv)
    tell application "Finder" to delete targetFile
end run"""
    p = subprocess.run(["/usr/bin/osascript", "-e", script, path], capture_output=True, text=True, timeout=30)
    if p.returncode == 0 and not os.path.lexists(path):
        return True, "已移入废纸篓"
    return False, p.stderr.strip() or "无法确认废纸篓状态，请在访达检查"


def _record_ledger(entry: dict[str, Any]) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    # Lock a stable sibling: replacing the JSON must not release the lock.
    with (CACHE_DIR / ".offload.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        rows = json.loads(OFFLOAD_LEDGER.read_text(encoding="utf-8")) if OFFLOAD_LEDGER.exists() else []
        if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
            raise ValueError("搬移台账格式异常，已保留现有记录")
        for i, row in enumerate(rows):
            if row.get("id") == entry["id"]:
                rows[i] = entry
                break
        else:
            rows.append(entry)
        atomic_write(OFFLOAD_LEDGER, json_bytes(rows), sync=True)


def _check_idle(src: Path) -> None:
    args = ["+D", str(src)] if src.is_dir() else ["--", str(src)]
    check = subprocess.run(["/usr/sbin/lsof", "-nP", "-F", "p", *args],
                           capture_output=True, timeout=15)
    if check.returncode == 0 or check.stdout:
        raise ValueError("检测到正在使用的文件，请先关闭相关软件")
    if check.returncode != 1 or check.stderr:
        raise ValueError("无法确认文件占用状态，已停止搬移")


def _destination(src: Path, target: Path, size: int) -> Path:
    candidates = get_mounted_external_volumes()
    volume = next((v for v in candidates if v["path"] == str(target)), None)
    if not volume or target.stat().st_dev == src.stat().st_dev or src in target.parents:
        raise ValueError("需要选择已挂载、可写且与源文件不同的本地卷")
    if volume["avail_bytes"] < (size * 11 + 9) // 10 + 500_000_000:
        raise ValueError(f"目标盘空间不足，当前仅剩 {volume['avail_human']}")
    month = target / "MacPulse_Offload" / dt.datetime.now(BEIJING).strftime("%Y-%m")
    month.mkdir(parents=True, exist_ok=True)
    if month.resolve() != month or month.stat().st_dev != target.stat().st_dev:
        raise ValueError("目标目录与挂载卷不匹配")
    # A unique, atomically reserved directory prevents ditto from merging
    # with an existing archive (including a partial copy from a prior run).
    return Path(tempfile.mkdtemp(dir=month, prefix="transfer-")) / src.name


def _copy(src: Path, dst: Path, size: int, progress) -> None:
    # Do not walk the destination repeatedly for progress. File size is O(1)
    # for a single file. For directory transfers show elapsed time instead.
    single_file = src.is_file()
    start = time.monotonic()
    with tempfile.TemporaryFile() as err:
        with subprocess.Popen(["/usr/bin/ditto", str(src), str(dst)],
                              stdout=subprocess.DEVNULL, stderr=err) as proc:
            while True:
                try:
                    status = proc.wait(timeout=1.0)
                    break
                except subprocess.TimeoutExpired:
                    elapsed = int(time.monotonic() - start)
                    if single_file and dst.is_file():
                        n = min(dst.stat().st_size, size)
                        progress(12 + 65 * n // max(1, size), f"拷贝中 {fmt_bytes(n)} / {fmt_bytes(size)}")
                    else:
                        progress(12, f"正在拷贝目录，共 {fmt_bytes(size)}，已用 {elapsed} 秒")
            if status:
                err.seek(0)
                raise ValueError("拷贝失败：" + err.read(800).decode("utf-8", "replace"))


def cmd_offload(source: str, target_volume: str, post_action: str, stream: bool,
                expected_identity=None) -> dict[str, Any]:
    src = Path(os.path.abspath(os.path.expanduser(source)))
    target = Path(os.path.abspath(target_volume))
    dst = None
    stage = "检查来源"
    def progress(percent, message):
        emit(stream, {"event": "progress", "percent": percent, "message": message})

    try:
        roots = {Path("/"), HOME, HOME / "Library", HOME / "Desktop", HOME / "Downloads",
                 HOME / "Documents", HOME / "Pictures", HOME / "Movies", HOME / ".slock/agents",
                 HOME / ".codex", Path("/Users"), Path("/Volumes")}
        if not source or post_action != "trash" or src in roots or src.is_symlink() or src.is_mount():
            raise ValueError("该路径或操作不支持整项搬移")
        if src.resolve(strict=True) != src or any(src == Path(p) or Path(p) in src.parents
                                                   for p in FORBIDDEN_OFFLOAD_PREFIXES):
            raise ValueError("不允许搬移核心目录或通过软链搬移")
        if expected_identity is not None and file_identity(src.lstat()) != expected_identity:
            raise ValueError("源文件自扫描后已变化，请重新扫描")
        progress(5, "正在检查完整目录清单、文件占用和目标盘容量…")
        _check_idle(src)
        before = manifest(src)
        total = sum(e.size for e in before.values())
        dst = _destination(src, target, total)
        stage = "拷贝"
        progress(12, f"正在拷贝到 {dst}")
        _copy(src, dst, total, progress)
        stage = "校验"
        progress(80, "正在核对完整目录清单和每个文件的 SHA-256…")
        copied = manifest(dst)
        verification = verify(src, dst, before, progress, copied=copied)
        entry = {
            "id": "offload_" + uuid.uuid4().hex,
            "timestamp": dt.datetime.now(BEIJING).isoformat(timespec="seconds"),
            "source": str(src), "destination": str(dst), "bytes": total,
            "size_human": fmt_bytes(total), "file_count": verification["verified_sha256_count"],
            **verification, "original_action": "pending_trash",
        }
        stage = "写入台账"
        progress(94, "副本数据已校验，正在登记台账…")
        _record_ledger(entry)
        stage = "原件复核"
        _check_idle(src)
        if manifest(dst) != copied:
            raise ValueError("副本已变化，保留原件")
        if manifest(src) != before:
            raise ValueError("源文件已变化，保留原件")
        stage = "移入废纸篓"
        ok, note = _move_to_macos_trash(str(src))
        if not ok:
            raise ValueError(note)
        entry["original_action"] = "trashed"
        result = {"ok": True, **entry, "original_note": note, "ledger_path": str(OFFLOAD_LEDGER)}
        try:
            _record_ledger(entry)
        except (OSError, ValueError) as exc:
            result["warning"] = f"原件已移入废纸篓，台账状态更新失败：{exc}"
        progress(100, "搬移完成")
        return result
    except (OSError, ValueError, subprocess.SubprocessError, RuntimeError) as exc:
        return {"ok": False, "error": f"{stage}失败，{exc}", "source": str(src),
                "destination": str(dst) if dst else "", "source_exists": os.path.lexists(src)}


# ---------------------------------------------------------------------------
# 2. Strictly Whitelisted Official Cleanup Commands
# ---------------------------------------------------------------------------
def cmd_run_whitelisted(cmd_id: str) -> dict[str, Any]:
    spec = SAFE_COMMANDS.get(cmd_id)
    if not spec:
        return {"ok": False, "error": f"不在安全白名单内的命令 ID: {cmd_id}"}
    argv = list(spec["argv"])
    exe = shutil.which(argv[0]) if not os.path.isabs(argv[0]) else argv[0]
    if not exe or not os.path.isfile(exe):
        return {"ok": False, "error": f"本机未找到可执行程序：{argv[0]}"}
    argv[0] = exe

    free_before = shutil.disk_usage("/").free
    t0 = time.monotonic()
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=90)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "命令执行超时（90s）"}

    free_after = shutil.disk_usage("/").free
    reclaimed = max(0, free_after - free_before)
    combined = ((p.stdout or "") + "\n" + (p.stderr or "")).strip()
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
    }


# ---------------------------------------------------------------------------
# 3. Root-Cause Prescriptions (治本修复)
# ---------------------------------------------------------------------------
def _patch_ae_folder(raw: bytes, current: str, target: str) -> bytes:
    """Replace only the exact value. Preserve CR, mixed line endings and non-UTF8 bytes."""
    if any(c in target for c in ('"', '\r', '\n')):
        raise ValueError("AE 目录名中含不支持的字符")
    match = re.search(rb'\["Disk Cache Controls"\][^\[]*?"Folder\s*\d*"\s*=\s*"([^"]+)"', raw)
    if not match or match[1] != os.fsencode(current):
        return raw
    return raw[:match.start(1)] + os.fsencode(target) + raw[match.end(1):]


def cmd_apply_fix(fix_id: str, target_volume: str) -> dict[str, Any]:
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
        # Check if After Effects is currently running (modifying AE prefs while open gets overwritten on exit!)
        ps = subprocess.run(["/usr/bin/pgrep", "-if", "After Effects"], capture_output=True, text=True, timeout=3)
        ae_running = ps.returncode != 1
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
                atomic_write(bak, raw_bytes, sync=True)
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
    parser = argparse.ArgumentParser(description="MacPulse v3.0 Safe Executor")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_off = sub.add_parser("offload")
    p_off.add_argument("--source", required=True)
    p_off.add_argument("--target-volume", required=True)
    p_off.add_argument("--identity", type=json.loads)
    p_off.add_argument("--post-action", default="trash", choices=["trash"])
    p_off.add_argument("--stream-progress", action="store_true")

    p_rc = sub.add_parser("run-cmd")
    p_rc.add_argument("--cmd-id", required=True)

    p_fix = sub.add_parser("apply-fix")
    p_fix.add_argument("--fix-id", required=True)
    p_fix.add_argument("--target-volume", default="/Volumes/GPFS")

    args = parser.parse_args()
    if args.cmd == "offload":
        res = cmd_offload(args.source, args.target_volume, args.post_action, args.stream_progress, args.identity)
        if args.stream_progress:
            emit(True, {"event": "result", "data": res})
        else:
            sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if args.cmd == "run-cmd":
        res = cmd_run_whitelisted(args.cmd_id)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if args.cmd == "apply-fix":
        try:
            res = cmd_apply_fix(args.fix_id, args.target_volume)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            res = {"ok": False, "error": str(exc)}
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
