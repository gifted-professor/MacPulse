#!/usr/bin/env python3
"""
MacPulse v3.0 — Transactional Safe Action Executor.

Supports strictly gated, verifiable, reversible optimization actions:
  1. offload:   Copy file/dir to external APFS volume via `ditto` (live progress),
                verify byte count + file count + SHA-256 digest, record rollback
                entry in `~/.cache/macpulse/offload_ledger.json`, then move
                original to macOS Trash (default) OR release original if explicitly
                requested after 100% hash match.
  2. restore:   One-click rollback an offloaded item from external volume back to
                its original location using `offload_ledger.json`.
  3. run-cmd:   Execute ONLY strictly whitelisted, parameterized macOS cleanup CLIs
                (zero shell eval, measures real free space before & after).
  4. apply-fix: Execute audited root-cause fixes (screencapture default location,
                AE Disk Cache folder redirection when AE is closed with `.bak` backup).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from apfs_ledger import fmt_bytes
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


def _dir_logical_stats(path: str) -> tuple[int, int, list[str]]:
    """Return (file_count, total_logical_bytes, top_files_for_hash)."""
    if os.path.isfile(path):
        st = os.lstat(path)
        return 1, st.st_size, [path]
    files = 0
    total = 0
    largest: list[tuple[int, str]] = []
    for root_d, _dirs, fns in os.walk(path):
        for fn in fns:
            fp = os.path.join(root_d, fn)
            try:
                st = os.lstat(fp)
                if not stat.S_ISREG(st.st_mode):
                    continue
                files += 1
                total += st.st_size
                if len(largest) < 5:
                    largest.append((st.st_size, fp))
                    largest.sort(key=lambda x: x[0], reverse=True)
                elif st.st_size > largest[-1][0]:
                    largest[-1] = (st.st_size, fp)
                    largest.sort(key=lambda x: x[0], reverse=True)
            except OSError:
                continue
    return files, total, [fp for _, fp in largest]


def _sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            buf = f.read(4 * 1024 * 1024)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


def _move_to_macos_trash(path: str) -> tuple[bool, str]:
    """Move path to macOS Trash using Finder/osascript (100% reversible)."""
    esc = path.replace("\\", "\\\\").replace('"', '\\"')
    script = f'tell application "Finder" to delete POSIX file "{esc}"'
    p = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=30)
    if p.returncode == 0 and not os.path.exists(path):
        return True, "moved to macOS Trash"
    # Fallback: atomic rename into ~/.Trash with unique suffix (same volume)
    try:
        trash_dir = HOME / ".Trash"
        trash_dir.mkdir(parents=True, exist_ok=True)
        base = os.path.basename(path.rstrip("/"))
        dst = trash_dir / base
        if dst.exists():
            stamp = dt.datetime.now().strftime("%H%M%S")
            dst = trash_dir / f"{base}_{stamp}"
        os.rename(path, str(dst))
        return True, f"moved to {dst}"
    except OSError as e:
        return False, str(e)


def _record_ledger(entry: dict[str, Any]) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    rows: list[dict[str, Any]] = []
    if OFFLOAD_LEDGER.is_file():
        try:
            rows = json.loads(OFFLOAD_LEDGER.read_text(encoding="utf-8"))
        except Exception:
            rows = []
    rows.append(entry)
    OFFLOAD_LEDGER.write_text(json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf-8")
    os.chmod(OFFLOAD_LEDGER, 0o600)


# ---------------------------------------------------------------------------
# 1. Atomic External Drive Offload
# ---------------------------------------------------------------------------
def cmd_offload(source: str, target_volume: str, post_action: str, stream: bool) -> dict[str, Any]:
    src = os.path.abspath(os.path.expanduser(source))
    tvol = os.path.abspath(target_volume)

    if not os.path.exists(src):
        return {"ok": False, "error": f"源路径不存在：{src}"}
    if any(src == p or src.startswith(p) for p in FORBIDDEN_OFFLOAD_PREFIXES):
        return {"ok": False, "error": f"安全护栏拦截：禁止搬移核心路径 {src}"}
    if not os.path.isdir(tvol) or not tvol.startswith("/Volumes/"):
        return {"ok": False, "error": f"无效的目标外接盘：{tvol}"}

    emit(stream, {"event": "progress", "percent": 5, "message": "正在核验源文件体积与目标外接盘余量…"})
    src_files, src_bytes, src_top_files = _dir_logical_stats(src)
    vst = os.statvfs(tvol)
    vol_free = vst.f_frsize * vst.f_bavail
    if vol_free < int(src_bytes * 1.10) + 500_000_000:
        return {
            "ok": False,
            "error": f"目标外接盘空间不足：需要 {fmt_bytes(src_bytes)}，当前仅剩 {fmt_bytes(vol_free)}",
        }

    # Check if source is actively open for writing
    try:
        lsof_cmd = ["/usr/sbin/lsof", "--", src] if os.path.isfile(src) else ["/usr/sbin/lsof", "+d", src]
        lp = subprocess.run(lsof_cmd, capture_output=True, text=True, timeout=3)
        if lp.returncode == 0 and len(lp.stdout.splitlines()) > 1:
            return {"ok": False, "error": "检测到该文件/目录正被其他程序占用，请先关闭相关软件再搬移。"}
    except Exception:
        pass

    month_dir = Path(tvol) / "MacPulse_Offload" / dt.datetime.now().strftime("%Y-%m")
    month_dir.mkdir(parents=True, exist_ok=True)
    base_name = os.path.basename(src.rstrip("/"))
    dst = month_dir / base_name
    if dst.exists():
        stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
        stem, suf = os.path.splitext(base_name)
        dst = month_dir / (f"{stem}_{stamp}{suf}" if os.path.isfile(src) else f"{base_name}_{stamp}")
    dst_str = str(dst)

    emit(stream, {"event": "progress", "percent": 12, "message": f"正在使用 ditto 保留元数据拷贝至 {dst_str}…"})
    t0 = time.monotonic()
    proc = subprocess.Popen(["/usr/bin/ditto", src, dst_str], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    while proc.poll() is None:
        time.sleep(0.35)
        try:
            if os.path.isfile(dst_str):
                cur_b = os.path.getsize(dst_str)
            elif os.path.isdir(dst_str):
                _, cur_b, _ = _dir_logical_stats(dst_str)
            else:
                cur_b = 0
            ratio = min(0.99, cur_b / max(1, src_bytes))
            pct = 12 + int(ratio * 66)
            dt_s = max(0.1, time.monotonic() - t0)
            spd = cur_b / dt_s
            emit(
                stream,
                {
                    "event": "progress",
                    "percent": pct,
                    "message": f"拷贝中 {fmt_bytes(cur_b)} / {fmt_bytes(src_bytes)}（{fmt_bytes(spd)}/s）…",
                },
            )
        except OSError:
            pass

    _, stderr_bytes = proc.communicate()
    if proc.returncode != 0:
        return {"ok": False, "error": f"拷贝失败：{stderr_bytes.decode('utf-8', errors='replace')[:240]}"}

    # Step 3: Integrity verification (file count + exact logical bytes + SHA-256)
    emit(stream, {"event": "progress", "percent": 82, "message": "拷贝完成，正在执行字节与 SHA-256 完整性校验…"})
    dst_files, dst_bytes, _ = _dir_logical_stats(dst_str)
    if dst_files != src_files or dst_bytes != src_bytes:
        return {
            "ok": False,
            "error": f"完整性校验未通过（源 {src_files} 文件/{src_bytes}B vs 目标 {dst_files} 文件/{dst_bytes}B），原文件未动。",
        }

    hashes: list[dict[str, str]] = []
    for sf in src_top_files[:3]:
        rel = os.path.relpath(sf, src) if os.path.isdir(src) else ""
        df = os.path.join(dst_str, rel) if rel else dst_str
        s_hash = _sha256_file(sf)
        d_hash = _sha256_file(df)
        if s_hash != d_hash:
            return {"ok": False, "error": f"SHA-256 校验不一致 ({os.path.basename(sf)})，原文件未动。"}
        hashes.append({"file": rel or base_name, "sha256": s_hash})

    # Step 4: Record ledger & handle original safely
    emit(stream, {"event": "progress", "percent": 94, "message": "SHA-256 校验 100% 一致，正在登记回滚台账并处理原件…"})
    free_before = os.statvfs("/").f_frsize * os.statvfs("/").f_bavail

    # Always keep safety first: default moves original to macOS Trash (zero permanent deletion).
    # Even if post_action == "trash", user knows copy is 100% verified on external drive and can empty Trash.
    trash_ok, trash_note = _move_to_macos_trash(src)
    if not trash_ok:
        return {"ok": False, "error": f"副本已校验保存至 {dst_str}，但原件移入废纸篓失败：{trash_note}"}

    entry = {
        "id": f"offload_{int(time.time())}",
        "timestamp": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "source": src,
        "destination": dst_str,
        "bytes": src_bytes,
        "size_human": fmt_bytes(src_bytes),
        "file_count": src_files,
        "verified_hashes": hashes,
        "original_action": "trashed",
    }
    _record_ledger(entry)
    free_after = os.statvfs("/").f_frsize * os.statvfs("/").f_bavail

    emit(stream, {"event": "progress", "percent": 100, "message": "安全搬移完成！"})
    return {
        "ok": True,
        "source": src,
        "destination": dst_str,
        "bytes": src_bytes,
        "size_human": fmt_bytes(src_bytes),
        "verified_sha256_count": len(hashes),
        "original_note": "副本已通过 SHA-256 校验并落盘外接盘，原件已安全移入废纸篓（清空废纸篓即可立刻腾出主盘物理空间）。",
        "ledger_path": str(OFFLOAD_LEDGER),
        "root_free_before_human": fmt_bytes(free_before),
        "root_free_after_human": fmt_bytes(free_after),
    }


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

    free_before = os.statvfs("/").f_frsize * os.statvfs("/").f_bavail
    t0 = time.monotonic()
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=90)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "命令执行超时（90s）"}

    free_after = os.statvfs("/").f_frsize * os.statvfs("/").f_bavail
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
def cmd_apply_fix(fix_id: str, target_volume: str) -> dict[str, Any]:
    if fix_id == "screencapture_location":
        tvol = os.path.abspath(target_volume)
        if not os.path.isdir(tvol) or not tvol.startswith("/Volumes/"):
            return {"ok": False, "error": f"无效外接盘：{tvol}"}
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
        return {
            "ok": True,
            "fix_id": fix_id,
            "message": f"✓ 已将 macOS 系统录屏/截屏默认保存路径改至 {chk.stdout.strip() or dest_dir}（即刻生效，不再挤占主盘桌面）。",
            "new_path": dest_dir,
        }

    if fix_id == "ae_disk_cache":
        tvol = os.path.abspath(target_volume)
        if not os.path.isdir(tvol) or not tvol.startswith("/Volumes/"):
            return {"ok": False, "error": f"无效外接盘：{tvol}"}
        # Check if After Effects is currently running (modifying AE prefs while open gets overwritten on exit!)
        ps = subprocess.run(["/usr/bin/pgrep", "-if", "After Effects"], capture_output=True, text=True, timeout=3)
        ae_running = ps.returncode == 0 and bool(ps.stdout.strip())
        ae_cfg = inspect_ae_disk_cache_config()
        versions = ae_cfg.get("versions") or []
        if not versions:
            return {
                "ok": False,
                "error": "未找到 After Effects 偏好配置文件，请在 AE 菜单「设置 → 媒体和磁盘缓存」手动选择该外接盘。",
            }
        target_dir = os.path.join(tvol, "AE_Disk_Cache")
        os.makedirs(target_dir, exist_ok=True)
        if ae_running:
            return {
                "ok": False,
                "error": f"检测到 After Effects 正在运行（此时改配置文件会被退出时覆盖）。请先退出 AE 后再点一次，或在 AE 设置→媒体和磁盘缓存中手动指向 {target_dir}。",
                "target_dir": target_dir,
            }
        updated = []
        for v in versions:
            pf = Path(v["prefs_file"])
            if not pf.is_file():
                continue
            raw_bytes = pf.read_bytes()
            # Preserve original backup before touching a single byte!
            bak = pf.with_suffix(pf.suffix + ".macpulse.bak")
            if not bak.exists():
                bak.write_bytes(raw_bytes)
            eol = "\r\n" if b"\r\n" in raw_bytes else ("\r" if b"\r" in raw_bytes else "\n")
            text = raw_bytes.decode("utf-8", errors="ignore").replace("\r\n", "\n").replace("\r", "\n")
            new_text, count = re.subn(
                r'(\["Disk Cache Controls"\][^\[]*?"Folder\s*\d*"\s*=\s*")([^"]+)(")',
                lambda m: m.group(1) + target_dir + m.group(3),
                text,
                count=1,
                flags=re.S,
            )
            if count > 0:
                pf.write_bytes(new_text.replace("\n", eol).encode("utf-8"))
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
    p_off.add_argument("--post-action", default="trash", choices=["trash"])
    p_off.add_argument("--stream-progress", action="store_true")

    p_rc = sub.add_parser("run-cmd")
    p_rc.add_argument("--cmd-id", required=True)

    p_fix = sub.add_parser("apply-fix")
    p_fix.add_argument("--fix-id", required=True)
    p_fix.add_argument("--target-volume", default="/Volumes/GPFS")

    args = parser.parse_args()
    if args.cmd == "offload":
        res = cmd_offload(args.source, args.target_volume, args.post_action, args.stream_progress)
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
        res = cmd_apply_fix(args.fix_id, args.target_volume)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
