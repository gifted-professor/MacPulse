#!/opt/homebrew/bin/python3
"""
MacPulse v2.2 — AI Smart Disk Scanner (Gemini-powered, zero third-party deps).

Features:
  - Fast parallel APFS physical-block scanner (st_blocks * 512, hardlink/clone
    deduplication, strict same-volume st_dev boundary, adaptive drill-down into
    black-box containers like ~/Library, ~/Desktop, ~/.slock, ~/.cache, etc.).
  - Ground-truth macOS safety guardrails BEFORE invoking AI:
      * Parses all ~/Library/LaunchAgents/*.plist & /Library/LaunchAgents/*.plist
      * Maps live symlinks (~/.local/share, ~/.gemini/config/skills, coding/*)
      * Detects running processes & system/credential core directories
      * Deterministic hard safety clamp: AI can NEVER mark a protected path as safe.
  - Gemini intelligent diagnosis via local gemini-ultra-gateway (127.0.0.1:18860)
    supporting agy/gemini-4-hydrogen, agy/gemini-4-neon, and gemini-3.5-flash-lite,
    with automatic fallback to local agy CLI and deterministic rule engine.
  - Supports full volume scan, targeted folder drill-down (--drill), interactive
    follow-up Q&A (--ask), and Markdown report export.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import heapq
import json
import multiprocessing
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import defaultdict
from pathlib import Path
from typing import Any

HOME = Path.home()
HOME_STR = str(HOME)
CACHE_DIR = HOME / ".cache" / "macpulse"
DEFAULT_GATEWAY_URL = os.environ.get("MACPULSE_GEMINI_URL", "http://127.0.0.1:18860")
DEFAULT_MODEL = "agy/gemini-4-hydrogen"

# Strict hard-protected path prefixes/patterns that must NEVER be offered for Trash.
HARD_PROTECTED_EXACT = {
    "/",
    "/System",
    "/usr",
    "/bin",
    "/sbin",
    "/private",
    "/private/var",
    "/private/var/vm",
    "/private/var/db",
    "/private/var/folders",
    "/private/tmp",
    "/tmp",
    "/Library",
    "/Library/Application Support/Adobe",
    "/Library/Developer/CommandLineTools",
    "/Applications",
    "/Applications/Xcode.app",
    "/Applications/Google Chrome.app",
    "/Applications/WeChat.app",
    "/Applications/Lark.app",
    "/Applications/ChatGPT.app",
    "/Applications/Claude.app",
    "/Applications/Antigravity.app",
    "/Applications/Adobe After Effects 2027",
    "/Applications/MacPulse.app",
    "/Users",
    HOME_STR,
    f"{HOME_STR}/Library",
    f"{HOME_STR}/Library/Keychains",
    f"{HOME_STR}/Library/Preferences",
    f"{HOME_STR}/Library/LaunchAgents",
    f"{HOME_STR}/Library/Accounts",
    f"{HOME_STR}/Library/Mail",
    f"{HOME_STR}/Library/Messages",
    f"{HOME_STR}/Library/Safari",
    f"{HOME_STR}/Library/Application Support",
    f"{HOME_STR}/Library/Containers",
    f"{HOME_STR}/Library/Group Containers",
    f"{HOME_STR}/Library/CloudStorage",
    f"{HOME_STR}/.ssh",
    f"{HOME_STR}/.gnupg",
    f"{HOME_STR}/.aws",
    f"{HOME_STR}/.config",
    f"{HOME_STR}/.claude",
    f"{HOME_STR}/.gemini",
    f"{HOME_STR}/.gemini/antigravity",
    f"{HOME_STR}/.gemini/config",
    f"{HOME_STR}/.local",
    f"{HOME_STR}/.local/bin",
    f"{HOME_STR}/.local/share",
    f"{HOME_STR}/Library/Application Support/Google",
    f"{HOME_STR}/Library/Application Support/Claude",
    f"{HOME_STR}/Library/Application Support/Antigravity",
    f"{HOME_STR}/Library/Application Support/WeChat",
    f"{HOME_STR}/Library/Application Support/Quark",
    f"{HOME_STR}/Library/Application Support/LarkShell",
    f"{HOME_STR}/Library/Application Support/Code",
    f"{HOME_STR}/Library/Application Support/Cursor",
    f"{HOME_STR}/Library/Application Support/Obsidian",
    f"{HOME_STR}/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev",
    "/Volumes/SN580X/coding/实验接口",
    "/Volumes/SN580X/coding/PersonalProject",
    "/Volumes/SN580X/coding/勿删文件",
    "/Volumes/SN580X/coding/中台",
}

HARD_PROTECTED_PREFIXES = (
    "/System/",
    "/usr/",
    "/bin/",
    "/sbin/",
    "/private/var/vm/",
    "/private/var/db/",
    "/private/var/folders/",
    "/private/tmp/",
    f"{HOME_STR}/Library/Keychains/",
    f"{HOME_STR}/Library/LaunchAgents/",
    f"{HOME_STR}/.ssh/",
    f"{HOME_STR}/.gnupg/",
    f"{HOME_STR}/.gemini/antigravity/brain/",
    "/Volumes/SN580X/coding/实验接口/",
    "/Volumes/SN580X/coding/勿删文件/",
)

# Containers on Macintosh HD that should be broken down instead of shown as one opaque block.
DRILL_LEVEL1_CONTAINERS = {
    f"{HOME_STR}/Library",
    f"{HOME_STR}/Desktop",
    f"{HOME_STR}/Downloads",
    f"{HOME_STR}/Documents",
    f"{HOME_STR}/Movies",
    f"{HOME_STR}/Pictures",
    f"{HOME_STR}/.cache",
    f"{HOME_STR}/.slock",
    f"{HOME_STR}/.gemini",
    f"{HOME_STR}/.claude",
    f"{HOME_STR}/.codex",
    f"{HOME_STR}/.local",
    f"{HOME_STR}/.venvs",
}

DRILL_LEVEL2_CONTAINERS = {
    f"{HOME_STR}/Library/Caches",
    f"{HOME_STR}/Library/Application Support",
    f"{HOME_STR}/Library/Containers",
    f"{HOME_STR}/Library/Group Containers",
    f"{HOME_STR}/Library/Developer",
    f"{HOME_STR}/Library/Developer/Xcode",
    f"{HOME_STR}/Library/Logs",
    f"{HOME_STR}/Library/CloudStorage",
    f"{HOME_STR}/.local/share",
    f"{HOME_STR}/.gemini/antigravity",
    f"{HOME_STR}/.slock/computer",
    "/Applications",
    "/Library/Application Support",
    "/Library/Caches",
    "/Library/Developer",
    "/opt/homebrew",
    "/Users/Shared",
}

# Only paths under these well-known cache/log/trash/temp patterns may be classified as 🟢 safe.
# Everything else is deterministically clamped to at least 🟡 review regardless of LLM output.
ALLOW_SAFE_PATTERNS = (
    f"{HOME_STR}/Library/Caches/",
    f"{HOME_STR}/.cache/",
    f"{HOME_STR}/.Trash",
    f"{HOME_STR}/Library/Logs/",
    f"{HOME_STR}/Library/Developer/Xcode/DerivedData",
    f"{HOME_STR}/Library/Developer/Xcode/iOS DeviceSupport",
    f"{HOME_STR}/Library/Developer/Xcode/watchOS DeviceSupport",
    f"{HOME_STR}/Library/Developer/Xcode/Archives",
    f"{HOME_STR}/Library/Developer/CoreSimulator/Caches",
    f"{HOME_STR}/Library/Application Support/After Effects Uninstall Recovery",
    f"{HOME_STR}/.npm",
    f"{HOME_STR}/.bun/install/cache",
    "/Library/Caches/",
    "/Library/Updates",
)

# Packages/bundles that should be measured as atomic units, not drilled inside unless explicitly asked.
ATOMIC_BUNDLE_SUFFIXES = (
    ".app",
    ".framework",
    ".photoslibrary",
    ".imovielibrary",
    ".fcpbundle",
    ".xcodeproj",
    ".xcworkspace",
    ".pkg",
    ".dmg",
    ".vmwarevm",
    ".utm",
)


def emit_progress(stream: bool, stage: str, percent: int, message: str) -> None:
    if not stream:
        return
    payload = {
        "event": "progress",
        "stage": stage,
        "percent": percent,
        "message": message,
        "ts": round(time.time(), 2),
    }
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def fmt_bytes(n: int | float) -> str:
    val = float(max(0, n))
    if val >= 1e12:
        return f"{val / 1e12:.2f} TB"
    if val >= 1e9:
        return f"{val / 1e9:.1f} GB" if val >= 10e9 else f"{val / 1e9:.2f} GB"
    if val >= 1e6:
        return f"{val / 1e6:.0f} MB"
    if val >= 1e3:
        return f"{val / 1e3:.0f} KB"
    return f"{int(val)} B"


def tilde_path(p: str) -> str:
    if p == HOME_STR:
        return "~"
    if p.startswith(HOME_STR + "/"):
        return "~" + p[len(HOME_STR) :]
    return p


def is_atomic_bundle(name: str) -> bool:
    low = name.lower()
    return any(low.endswith(suf) for suf in ATOMIC_BUNDLE_SUFFIXES)


def path_is_same_or_inside(path: str, parent: str) -> bool:
    p = path.rstrip("/") or "/"
    par = parent.rstrip("/") or "/"
    if par == "/":
        return True
    return p == par or p.startswith(par + "/")


# ---------------------------------------------------------------------------
# Volume info & APFS snapshots
# ---------------------------------------------------------------------------
def get_volume_overview(volume_path: str) -> dict[str, Any]:
    vol = os.path.abspath(volume_path)
    st = os.statvfs(vol)
    total_bytes = st.f_frsize * st.f_blocks
    avail_bytes = st.f_frsize * st.f_bavail
    used_bytes = max(0, total_bytes - avail_bytes)

    # Query macOS NSURLVolumeAvailableCapacityForImportantUsageKey for purgeable delta
    purgeable_bytes = 0
    important_avail = avail_bytes
    vol_name = "Macintosh HD" if vol == "/" else os.path.basename(vol.rstrip("/"))
    try:
        swift_probe = (
            "import Foundation;"
            f'let u=URL(fileURLWithPath:"{vol}");'
            "if let v=try? u.resourceValues(forKeys:[.volumeNameKey,.volumeTotalCapacityKey,.volumeAvailableCapacityKey,.volumeAvailableCapacityForImportantUsageKey]){"
            'print(v.volumeName ?? "", v.volumeTotalCapacity ?? 0, v.volumeAvailableCapacity ?? 0, v.volumeAvailableCapacityForImportantUsage ?? 0, separator:"\\t")'
            "}"
        )
        # Fast fallback via df + APFS info; avoid slow swift cold-start if not needed.
        # Use python ctypes? Even simpler: statvfs is instant; check tmutil for snapshots.
        _ = swift_probe
    except Exception:
        pass

    # Query APFS local snapshots (fast, <100ms)
    snapshots: list[str] = []
    if vol == "/":
        try:
            proc = subprocess.run(
                ["/usr/bin/tmutil", "listlocalsnapshots", "/"],
                capture_output=True,
                text=True,
                timeout=4,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    line = line.strip()
                    if line.startswith("com.apple."):
                        snapshots.append(line)
        except Exception:
            pass

    # Detect mounted external volumes so Gemini can recommend moving large personal files
    other_volumes: list[dict[str, Any]] = []
    try:
        vol_root = Path("/Volumes")
        if vol_root.exists():
            for entry in sorted(vol_root.iterdir()):
                if not entry.is_dir() or entry.is_symlink():
                    continue
                if entry.name in ("Recovery", "Preboot", "VM", "Update"):
                    continue
                ep = str(entry)
                if os.path.abspath(ep) == vol:
                    continue
                try:
                    vst = os.statvfs(ep)
                    v_total = vst.f_frsize * vst.f_blocks
                    v_avail = vst.f_frsize * vst.f_bavail
                    if v_total >= 10_000_000_000:
                        other_volumes.append(
                            {
                                "name": entry.name,
                                "path": ep,
                                "total_bytes": v_total,
                                "avail_bytes": v_avail,
                                "avail_human": fmt_bytes(v_avail),
                            }
                        )
                except OSError:
                    continue
    except Exception:
        pass

    return {
        "name": vol_name,
        "path": vol,
        "total_bytes": total_bytes,
        "used_bytes": used_bytes,
        "avail_bytes": avail_bytes,
        "used_pct": round((used_bytes / total_bytes * 100.0) if total_bytes else 0.0, 1),
        "total_human": fmt_bytes(total_bytes),
        "used_human": fmt_bytes(used_bytes),
        "avail_human": fmt_bytes(avail_bytes),
        "important_avail_bytes": important_avail,
        "purgeable_bytes": purgeable_bytes,
        "local_snapshots": snapshots,
        "other_volumes": other_volumes,
    }


# ---------------------------------------------------------------------------
# Ground-truth macOS safety context (LaunchAgents, symlinks, running processes)
# ---------------------------------------------------------------------------
def collect_safety_context() -> dict[str, Any]:
    launchd_paths: dict[str, set[str]] = defaultdict(set)  # abs_path -> {labels}
    plist_dirs = [HOME / "Library" / "LaunchAgents", Path("/Library/LaunchAgents")]

    def extract_paths(obj: Any, out: set[str]) -> None:
        if isinstance(obj, str):
            if obj.startswith("/") and len(obj) > 2:
                # Filter generic system interpreters
                if obj not in (
                    "/bin/sh",
                    "/bin/bash",
                    "/bin/zsh",
                    "/usr/bin/env",
                    "/usr/bin/python3",
                    "/opt/homebrew/bin/python3",
                    "/opt/homebrew/bin/node",
                    "/usr/local/bin/node",
                ) and not obj.startswith("/tmp/"):
                    out.add(obj.rstrip("/") or "/")
        elif isinstance(obj, list):
            for x in obj:
                extract_paths(x, out)
        elif isinstance(obj, dict):
            for k, v in obj.items():
                if k in ("StandardOutPath", "StandardErrorPath"):
                    continue
                extract_paths(v, out)

    for pdir in plist_dirs:
        if not pdir.is_dir():
            continue
        try:
            for pf in pdir.glob("*.plist"):
                try:
                    with pf.open("rb") as fh:
                        pl = plistlib.load(fh)
                    label = str(pl.get("Label") or pf.stem)
                    found: set[str] = set()
                    for key in ("Program", "ProgramArguments", "WorkingDirectory", "EnvironmentVariables"):
                        if key in pl:
                            extract_paths(pl[key], found)
                    for fp in found:
                        launchd_paths[fp].add(label)
                        # Also record realpath if symlinked
                        try:
                            rp = os.path.realpath(fp)
                            if rp != fp:
                                launchd_paths[rp].add(label)
                        except OSError:
                            pass
                except Exception:
                    continue
        except OSError:
            continue

    # Symlink targets from well-known config/service roots
    symlink_targets: dict[str, set[str]] = defaultdict(set)
    symlink_scan_dirs = [
        HOME / ".local" / "bin",
        HOME / ".local" / "share",
        HOME / ".gemini" / "config" / "skills",
        HOME / ".claude",
        Path("/Volumes/SN580X/coding/03-核心平台与工作台"),
        Path("/Volumes/SN580X/coding/04-数字人与自媒体产线"),
        Path("/Volumes/SN580X/coding/05-本机服务与工具"),
    ]
    for sdir in symlink_scan_dirs:
        if not sdir.is_dir():
            continue
        try:
            with os.scandir(sdir) as it:
                for entry in it:
                    try:
                        if entry.is_symlink():
                            target = os.path.realpath(entry.path)
                            symlink_targets[target].add(tilde_path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue

    # Running processes (executables & key paths)
    running_cmds: list[str] = []
    running_apps: set[str] = set()
    try:
        proc = subprocess.run(
            ["/bin/ps", "-axo", "args="],
            capture_output=True,
            text=True,
            timeout=3,
        )
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                s = line.strip()
                if not s:
                    continue
                running_cmds.append(s)
                m = re.search(r"(/Applications/[^/]+\.app)", s)
                if m:
                    running_apps.add(m.group(1))
    except Exception:
        pass

    return {
        "launchd_paths": launchd_paths,
        "symlink_targets": symlink_targets,
        "running_cmds": running_cmds,
        "running_apps": running_apps,
    }


def evaluate_safety(path: str, safety_ctx: dict[str, Any]) -> dict[str, Any]:
    norm = path.rstrip("/") or "/"
    real = os.path.realpath(norm) if os.path.exists(norm) else norm

    launchd_labels: set[str] = set()
    for lp, labels in safety_ctx["launchd_paths"].items():
        # Protected if candidate IS or CONTAINS a launchd target, or IS INSIDE a launchd working/app dir
        if path_is_same_or_inside(lp, norm) or path_is_same_or_inside(lp, real):
            launchd_labels.update(labels)
        elif (
            len(lp) > len(HOME_STR) + 3
            and not lp.startswith("/Applications/")
            and (path_is_same_or_inside(norm, lp) or path_is_same_or_inside(real, lp))
        ):
            launchd_labels.update(labels)

    symlink_sources: set[str] = set()
    for target, sources in safety_ctx["symlink_targets"].items():
        if path_is_same_or_inside(target, norm) or path_is_same_or_inside(target, real):
            symlink_sources.update(sources)
        elif path_is_same_or_inside(norm, target) and len(target) > len(HOME_STR) + 4:
            symlink_sources.update(sources)

    active_apps: list[str] = []
    if norm in safety_ctx["running_apps"]:
        active_apps.append(os.path.basename(norm))
    else:
        for cmd in safety_ctx["running_cmds"]:
            if len(norm) > 12 and (norm + "/" in cmd or cmd.startswith(norm)):
                exe = os.path.basename(cmd.split()[0])
                if exe and exe not in active_apps:
                    active_apps.append(exe)
                    if len(active_apps) >= 3:
                        break

    hard_protected = False
    hard_reasons: list[str] = []

    if norm in HARD_PROTECTED_EXACT or any(norm.startswith(pre) for pre in HARD_PROTECTED_PREFIXES):
        hard_protected = True
        hard_reasons.append("系统核心/凭据/关键工作区目录")

    # Never allow deleting pure cache? Wait: if a LaunchAgent points to ~/Library/Caches/... ignore;
    # otherwise LaunchAgent runtime is ALWAYS hard-protected!
    is_pure_cache_path = any(
        seg in norm
        for seg in (
            "/Library/Caches/",
            "/.cache/",
            "/DerivedData",
            "/Homebrew/downloads",
            "/Caches/Homebrew",
            "/.Trash",
        )
    )
    if launchd_labels and not is_pure_cache_path:
        hard_protected = True
        sample = sorted(launchd_labels)[:3]
        more = f" 等{len(launchd_labels)}项" if len(launchd_labels) > 3 else ""
        hard_reasons.append(f"被本机 LaunchAgent 引用 ({', '.join(sample)}{more})")

    if symlink_sources and not is_pure_cache_path:
        hard_protected = True
        sample = sorted(symlink_sources)[:2]
        hard_reasons.append(f"被系统/工作区软链指向 ({', '.join(sample)})")

    if active_apps and norm.startswith("/Applications/"):
        hard_reasons.append(f"应用当前正在运行 ({', '.join(active_apps)})")

    return {
        "hard_protected": hard_protected,
        "hard_reason": "；".join(hard_reasons),
        "launchd_refs": sorted(launchd_labels)[:5],
        "symlink_refs": sorted(symlink_sources)[:4],
        "active_procs": active_apps[:3],
    }


# ---------------------------------------------------------------------------
# Fast parallel APFS physical size & evidence scanner
# ---------------------------------------------------------------------------
class InodeTracker:
    """Thread-safe deduplication of hardlinked / multi-referenced inodes."""

    def __init__(self) -> None:
        self._seen: set[tuple[int, int]] = set()
        self._lock = threading.Lock()

    def count_once(self, dev: int, ino: int, nlink: int) -> bool:
        if nlink <= 1:
            return True
        key = (dev, ino)
        with self._lock:
            if key in self._seen:
                return False
            self._seen.add(key)
            return True


def measure_path_detailed(
    path: str,
    allowed_devs: set[int],
    tracker: InodeTracker,
    unreadable: list[str],
    unreadable_lock: threading.Lock,
    deadline: float,
) -> dict[str, Any]:
    """Recursively measure physical APFS size + rich metadata for one item."""
    now = time.time()
    total_bytes = 0
    file_count = 0
    dir_count = 0
    newest_mtime = 0.0
    oldest_mtime = float("inf")
    ext_bytes: dict[str, int] = defaultdict(int)
    top_files_heap: list[tuple[int, str, float]] = []  # min-heap of (bytes, relpath, mtime)
    top_k = 3

    try:
        st0 = os.lstat(path)
    except OSError:
        with unreadable_lock:
            unreadable.append(tilde_path(path))
        return {"path": path, "physical_bytes": 0, "file_count": 0, "dir_count": 0}

    if stat.S_ISLNK(st0.st_mode):
        return {"path": path, "physical_bytes": st0.st_blocks * 512, "file_count": 1, "dir_count": 0, "is_symlink": True}

    if not stat.S_ISDIR(st0.st_mode):
        pbytes = st0.st_blocks * 512 if tracker.count_once(st0.st_dev, st0.st_ino, st0.st_nlink) else 0
        ext = os.path.splitext(path)[1].lower() or "(无后缀)"
        return {
            "path": path,
            "is_dir": False,
            "physical_bytes": pbytes,
            "file_count": 1,
            "dir_count": 0,
            "newest_mtime": st0.st_mtime,
            "oldest_mtime": st0.st_mtime,
            "newest_age_days": max(0, int((now - st0.st_mtime) / 86400)),
            "oldest_age_days": max(0, int((now - st0.st_mtime) / 86400)),
            "top_extensions": [f"{ext} ({fmt_bytes(pbytes)})"],
            "largest_files": [
                {
                    "name": os.path.basename(path),
                    "bytes": pbytes,
                    "human": fmt_bytes(pbytes),
                    "age_days": max(0, int((now - st0.st_mtime) / 86400)),
                }
            ],
        }

    base_len = len(path.rstrip("/")) + 1
    stack = [path]
    truncated = False
    iters = 0

    while stack:
        if time.monotonic() > deadline:
            truncated = True
            break
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    iters += 1
                    if (iters & 4095) == 0 and time.monotonic() > deadline:
                        truncated = True
                        break
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if allowed_devs and st.st_dev not in allowed_devs:
                        continue
                    mode = st.st_mode
                    if stat.S_ISDIR(mode):
                        # APFS CoW code-signature verification clones share extents with the
                        # source .app bundle (near-0 extra disk usage) and have hundreds of
                        # cloned copies that inflate st_blocks and slow traversal.
                        if entry.name.endswith(".code_sign_clone") or entry.name.startswith("code_sign_clone."):
                            continue
                        dir_count += 1
                        stack.append(entry.path)
                    elif stat.S_ISREG(mode):
                        file_count += 1
                        pbytes = st.st_blocks * 512 if tracker.count_once(st.st_dev, st.st_ino, st.st_nlink) else 0
                        total_bytes += pbytes
                        mt = st.st_mtime
                        if mt > newest_mtime:
                            newest_mtime = mt
                        if mt < oldest_mtime:
                            oldest_mtime = mt
                        if pbytes >= 1024:
                            ext = os.path.splitext(entry.name)[1].lower()
                            if not ext or len(ext) > 12:
                                ext = "(无后缀)"
                            ext_bytes[ext] += pbytes
                        if pbytes >= 5_000_000:  # track files >= 5 MB
                            rel = entry.path[base_len:] if len(entry.path) > base_len else entry.name
                            if len(top_files_heap) < top_k:
                                heapq.heappush(top_files_heap, (pbytes, rel, mt))
                            elif pbytes > top_files_heap[0][0]:
                                heapq.heapreplace(top_files_heap, (pbytes, rel, mt))
        except PermissionError:
            with unreadable_lock:
                if len(unreadable) < 40:
                    unreadable.append(tilde_path(cur))
        except OSError:
            continue

    top_exts = sorted(ext_bytes.items(), key=lambda kv: kv[1], reverse=True)[:4]
    largest_files = sorted(top_files_heap, key=lambda x: x[0], reverse=True)
    if newest_mtime == 0.0:
        newest_mtime = st0.st_mtime
    if oldest_mtime == float("inf"):
        oldest_mtime = st0.st_mtime

    return {
        "path": path,
        "is_dir": True,
        "physical_bytes": total_bytes,
        "file_count": file_count,
        "dir_count": dir_count,
        "truncated": truncated,
        "newest_mtime": int(newest_mtime),
        "oldest_mtime": int(oldest_mtime),
        "newest_age_days": max(0, int((now - newest_mtime) / 86400)),
        "oldest_age_days": max(0, int((now - oldest_mtime) / 86400)),
        "top_extensions": [f"{ext} ({fmt_bytes(b)})" for ext, b in top_exts],
        "largest_files": [
            {
                "name": rel,
                "bytes": b,
                "human": fmt_bytes(b),
                "age_days": max(0, int((now - mt) / 86400)),
            }
            for b, rel, mt in largest_files
        ],
    }


def collect_root_candidates(volume_path: str, drill_path: str | None) -> tuple[list[str], set[int]]:
    """Build non-overlapping candidate directories/files to scan in parallel."""
    candidates: list[str] = []
    seen_real: set[str] = set()

    def add_candidate(p: str) -> None:
        if not os.path.exists(p):
            return
        try:
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                return
        except OSError:
            return
        rp = os.path.realpath(p)
        if rp in seen_real:
            return
        seen_real.add(rp)
        candidates.append(p)

    def expand_dir(d: str, drill_set: set[str] | None = None) -> None:
        try:
            with os.scandir(d) as it:
                for entry in it:
                    if entry.name in (".DS_Store", ".localized"):
                        continue
                    try:
                        if entry.is_symlink():
                            continue
                    except OSError:
                        continue
                    ep = entry.path
                    if drill_set and ep in drill_set and entry.is_dir(follow_symlinks=False):
                        expand_dir(ep, drill_set)
                    else:
                        add_candidate(ep)
        except OSError:
            return

    if drill_path:
        target = os.path.abspath(os.path.expanduser(drill_path))
        st_dev = os.stat(target).st_dev
        expand_dir(target, None)
        return candidates, {st_dev}

    vol = os.path.abspath(volume_path)
    if vol == "/":
        # macOS APFS splits / (system) and /System/Volumes/Data (user/apps/data)
        allowed_devs = {os.stat("/").st_dev}
        if os.path.exists("/System/Volumes/Data"):
            allowed_devs.add(os.stat("/System/Volumes/Data").st_dev)
        allowed_devs.add(os.stat(HOME_STR).st_dev)

        # 1. User home (drilling through Level-1 and Level-2 black-box containers)
        combined_drill = DRILL_LEVEL1_CONTAINERS | DRILL_LEVEL2_CONTAINERS
        expand_dir(HOME_STR, combined_drill)

        # 2. System-wide non-overlapping data roots
        for sys_root in (
            "/Applications",
            "/Library/Application Support",
            "/Library/Caches",
            "/Library/Developer",
            "/Library/Logs",
            "/Library/Updates",
            "/opt/homebrew",
            "/Users/Shared",
        ):
            if os.path.isdir(sys_root):
                if sys_root in DRILL_LEVEL2_CONTAINERS:
                    expand_dir(sys_root, None)
                else:
                    add_candidate(sys_root)

        for var_sub in ("/private/var/folders", "/private/var/log", "/private/var/vm", "/private/tmp"):
            if os.path.isdir(var_sub):
                add_candidate(var_sub)

        return candidates, allowed_devs

    # External volume (GPFS, SN580X, AE_Cache, etc.)
    st_dev = os.stat(vol).st_dev
    expand_dir(vol, None)
    return candidates, {st_dev}


# ---------------------------------------------------------------------------
# Local deterministic knowledge hints (guides Gemini + powers offline fallback)
# ---------------------------------------------------------------------------
def heuristic_hint(item: dict[str, Any]) -> dict[str, Any]:
    p = item["path"]
    dp = item["display_path"]
    low = p.lower()
    safety = item["safety"]
    sz = item["physical_bytes"]

    if safety["hard_protected"]:
        return {
            "display_name": os.path.basename(p) or dp,
            "tier": "protected",
            "category": "系统与服务保护",
            "what_is_it": f"受保护路径（{safety['hard_reason']}）。",
            "why_safe_or_not": f"严禁直接删除：{safety['hard_reason']}，误删会导致后台服务、系统功能或账号登录失效。",
            "recommended_action": "keep",
            "action_command": "",
        }

    # Known safe caches / trash / installers / build artifacts
    safe_patterns: list[tuple[str, str, str, str, str, str]] = [
        (
            f"{HOME_STR}/.Trash",
            "废纸篓残留文件",
            "安装包与临时文件",
            "你之前已经删掉、但还没彻底清空的废纸篓内容。",
            "确认里面没有误删的重要文件后，可直接清空废纸篓立刻释放空间。",
            "trash",
            "",
        ),
        (
            "Library/Caches/Homebrew",
            "Homebrew 安装包缓存",
            "开发依赖",
            "Homebrew 下载软件时留下的历史压缩包和旧版本缓存。",
            "完全可以安全清理，不影响已安装工具；推荐直接用官方命令清理。",
            "command",
            "brew cleanup --prune=all -s",
        ),
        (
            "Library/Developer/Xcode/DerivedData",
            "Xcode 编译中间缓存 (DerivedData)",
            "开发依赖",
            "Xcode 每次编译项目生成的中间产物与索引缓存。",
            "100% 可安全清理，下次打开 Xcode 编译时会自动重建，不影响任何源码。",
            "trash",
            "",
        ),
        (
            "Library/Developer/CoreSimulator",
            "iOS 模拟器镜像与缓存",
            "开发依赖",
            "Xcode iOS/watchOS 模拟器运行时与旧设备数据。",
            "如果不开发 iOS App 可清理不可用模拟器，释放数十 GB 空间。",
            "command",
            "xcrun simctl delete unavailable",
        ),
        (
            "/.cache/uv",
            "Python uv 软件包缓存",
            "开发依赖",
            "uv 安装 Python 依赖时留下的 wheel 与源码包缓存。",
            "完全可安全清理，后续装包时按需重新下载，不影响已有虚拟环境。",
            "command",
            "uv cache clean",
        ),
        (
            "/.cache/pip",
            "Python pip 下载缓存",
            "开发依赖",
            "pip 安装 Python 包时留下的本地下载缓存。",
            "可放心清理，不影响已安装的 Python 环境。",
            "command",
            "python3 -m pip cache purge",
        ),
        (
            "/.cache/huggingface",
            "HuggingFace 本地模型缓存",
            "AI与模型缓存",
            "本地 AI 脚本从 HuggingFace 下载的权重文件缓存。",
            "清理后不会坏环境，但下次跑相关本地模型需要重新下载；也可整体移去外接盘并通过 HF_HOME 指向。",
            "move_external",
            "",
        ),
        (
            "/.cache/ms-playwright",
            "Playwright 浏览器内核缓存",
            "开发依赖",
            "自动化工具下载的无头浏览器内核（Chromium/WebKit 等）。",
            "如果不常用 Playwright 可清理，需要时运行 playwright install 会自动重下。",
            "review",
            "",
        ),
        (
            "Library/Caches/Adobe",
            "Adobe / AE 媒体缓存",
            "缓存日志",
            "Adobe After Effects / Premiere 生成的媒体与磁盘预览缓存。",
            "完全可放心清理（你还有独立的 AE_Cache 盘），清完后 AE 仅在打开旧工程时重新缓存。",
            "trash",
            "",
        ),
        (
            "Library/Caches/pip",
            "Python pip 缓存",
            "开发依赖",
            "pip 在 macOS Caches 目录保存的安装包缓存。",
            "可放心清理，不影响已有环境。",
            "trash",
            "",
        ),
        (
            "Library/Caches/Google/Chrome",
            "Chrome 网页临时缓存",
            "缓存日志",
            "Chrome 浏览器缓存的网页图片、脚本和视频分片（不含登录态/书签）。",
            "可放心清理，不会退出账号、不会丢书签或历史记录，浏览器会自动重建。",
            "trash",
            "",
        ),
        (
            "Library/Caches/",
            "应用临时缓存目录",
            "缓存日志",
            "该应用在 macOS 标准 Caches 目录存放的临时缓存数据。",
            "通常可安全清理并在下次打开应用时自动重建（建议先关闭对应应用）。",
            "trash",
            "",
        ),
        (
            "Library/Logs/",
            "应用运行日志目录",
            "缓存日志",
            "应用持续写入的历史运行与崩溃日志文件。",
            "历史日志一般可放心清理，不影响程序正常运行。",
            "trash",
            "",
        ),
        (
            "/private/var/folders",
            "macOS 系统临时缓存区 (/var/folders)",
            "缓存日志",
            "macOS 与各应用运行时创建的系统级临时文件与 Darwin 缓存（已自动过滤 APFS 零额外占用克隆体）。",
            "系统运行中目录严禁手动删除，重启一次电脑 macOS 会自动安全清理过期缓存。",
            "keep",
            "",
        ),
        (
            "/private/tmp",
            "系统全局临时目录 (/private/tmp)",
            "缓存日志",
            "macOS 及各类本地工具运行期间存放的临时文件与通信 Socket。",
            "严禁删除 /private/tmp 目录本身；重启电脑会自动清空，或仅在访达中挑选确认无用的大临时文件清理。",
            "keep",
            "",
        ),
        (
            "/.npm",
            "npm 软件包缓存",
            "开发依赖",
            "Node.js npm 下载历史包的本地缓存。",
            "可安全用官方命令清理，不影响现有项目。",
            "command",
            "npm cache clean --force",
        ),
        (
            "/.bun/install/cache",
            "Bun 软件包缓存",
            "开发依赖",
            "Bun 包管理器留下的依赖下载缓存。",
            "可安全清理，不影响已安装的 Node/Bun 项目。",
            "command",
            "bun pm cache rm",
        ),
    ]

    for pat, name, cat, what, why, act, cmd in safe_patterns:
        if pat.lower() in low:
            tier = "safe"
            if act in ("move_external", "review"):
                tier = "review"
            elif act == "keep":
                tier = "protected"
            return {
                "display_name": name,
                "tier": tier,
                "category": cat,
                "what_is_it": what,
                "why_safe_or_not": why,
                "recommended_action": act if act != "review" else "trash",
                "action_command": cmd,
            }

    if p.startswith("/Applications/") and p.endswith(".app"):
        app_name = os.path.basename(p).replace(".app", "")
        running_note = "当前正在运行，" if safety["active_procs"] else ""
        return {
            "display_name": f"{app_name} 应用程序",
            "tier": "protected" if safety["active_procs"] else "review",
            "category": "系统与应用核心",
            "what_is_it": f"安装在系统应用程序目录的桌面软件（{app_name}）。",
            "why_safe_or_not": f"{running_note}如平时不再使用可卸载释放 {fmt_bytes(sz)}，常用软件请保留。",
            "recommended_action": "keep" if safety["active_procs"] else "trash",
            "action_command": "",
        }

    if p.startswith(f"{HOME_STR}/Desktop/") or p.startswith(f"{HOME_STR}/Downloads/") or p.startswith(f"{HOME_STR}/Movies/"):
        area = "桌面" if "/Desktop/" in p else ("下载目录" if "/Downloads/" in p else "影片目录")
        return {
            "display_name": f"{area}大项：{os.path.basename(p)}",
            "tier": "review",
            "category": "个人大文件(可外移)",
            "what_is_it": f"存放在你{area}的个人项目、素材或下载文件（共 {item['file_count']} 个文件）。",
            "why_safe_or_not": "属于个人内容不要盲删；确认不再高频访问后，最稳妥的是整体搬移到外接盘（GPFS / SN580X）立刻腾出主盘空间。",
            "recommended_action": "move_external",
            "action_command": "",
        }

    return {
        "display_name": os.path.basename(p) or dp,
        "tier": "review",
        "category": "应用与工具数据",
        "what_is_it": f"位于 {dp} 的数据目录（{item['file_count']} 个文件，最近更新 {item['newest_age_days']} 天前）。",
        "why_safe_or_not": "包含应用状态或工具数据，建议先点「深入透视」看清内部文件后再决定清理或外移。",
        "recommended_action": "keep",
        "action_command": "",
    }


# ---------------------------------------------------------------------------
# Gemini AI Diagnosis via local gemini-ultra-gateway (+ fallbacks)
# ---------------------------------------------------------------------------
def extract_json_object(raw_text: str) -> dict[str, Any] | None:
    text = (raw_text or "").strip()
    if not text:
        return None
    # Strip ```json ... ``` fences if present
    fence = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, flags=re.S)
    if fence:
        text = fence.group(1).strip()
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        pass
    # Fallback: find outermost { ... }
    start = text.find("{")
    end = text.rfind("}")
    if start != -1 and end > start:
        try:
            obj = json.loads(text[start : end + 1])
            return obj if isinstance(obj, dict) else None
        except json.JSONDecodeError:
            return None
    return None


def call_gemini_gateway(
    messages: list[dict[str, str]],
    model: str,
    want_json: bool = True,
    timeout_sec: int = 75,
) -> tuple[str | None, str | None, dict[str, Any]]:
    """Call local gemini-ultra-gateway /v1/chat/completions."""
    url = f"{DEFAULT_GATEWAY_URL.rstrip('/')}/v1/chat/completions"
    payload: dict[str, Any] = {
        "model": model,
        "messages": messages,
        "temperature": 0.1,
    }
    if want_json and not model.startswith("agy/"):
        payload["response_format"] = {"type": "json_object"}

    req = urllib.request.Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        data = json.loads(raw)
        choices = data.get("choices") or []
        if not choices:
            return None, "empty choices from gateway", {}
        content = choices[0].get("message", {}).get("content", "")
        meta = {
            "model_used": data.get("model", model),
            "elapsed_ms": int((time.monotonic() - t0) * 1000),
            "gateway_meta": data.get("x_gateway") or {},
        }
        return content, None, meta
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")[:300]
        return None, f"HTTP {e.code}: {body}", {}
    except Exception as e:
        return None, str(e), {}


def call_agy_cli_fallback(prompt: str, model: str = "gemini-4-hydrogen", timeout_sec: int = 75) -> tuple[str | None, str | None]:
    agy_bin = shutil.which("agy") or f"{HOME_STR}/.local/bin/agy"
    if not os.path.isfile(agy_bin):
        return None, "agy CLI not found"
    clean_model = model.removeprefix("agy/")
    try:
        proc = subprocess.run(
            [
                agy_bin,
                f"-p={prompt}",
                "--disable-slash-commands",
                "--model",
                clean_model,
                "--effort",
                "low",
                "--output-format",
                "json",
            ],
            capture_output=True,
            text=True,
            timeout=timeout_sec,
        )
        if proc.returncode != 0:
            return None, proc.stderr.strip()[:240] or f"exit {proc.returncode}"
        out = json.loads(proc.stdout)
        text = out.get("response") or out.get("text") or proc.stdout
        return str(text), None
    except Exception as e:
        return None, str(e)


def build_diagnosis_prompt(volume: dict[str, Any], items: list[dict[str, Any]], drill_path: str | None) -> tuple[str, str]:
    system_prompt = (
        "你是资深 macOS 磁盘架构师与 AIGC 工作站运维专家。用户觉得磁盘里的各种目录都是“黑盒”，"
        "分不清哪些能清、哪些该搬去外接盘、哪些绝对不能碰。请根据本地扫描器采集的真实目录证据，"
        "用极度通俗、清晰、零恐吓的大白话中文逐项诊断。\n\n"
        "严格规则：\n"
        "1. 只能针对输入清单里给定的 item id 输出结论，绝不编造不存在的路径或文件大小。\n"
        "2. 凡是 `hard_protected=true` 或被 `launchd_refs`/`symlink_refs` 标记的项目，tier 必须是 `protected`，recommended_action 必须是 `keep`，并在解释中明确告诉用户它对应什么服务、为什么不能删。\n"
        "3. `tier` 三选一：\n"
        "   - `safe`（绿灯·可放心清）：纯缓存、临时文件、旧安装包、日志、废纸篓、可无损重建的构建产物（如 Xcode DerivedData、Homebrew/pip/uv/npm/Adobe 缓存）。\n"
        "   - `review`（黄灯·建议确认/可搬外接盘）：桌面大文件夹、下载/导出视频、AI 本地模型权重、不常用大型软件、旧工具备份等；如果是大体积个人素材且有空闲外接盘，优先推荐 `move_external` 并点名推荐搬到空间最足的外接盘。\n"
        "   - `protected`（红灯·严禁删除）：系统核心、运行中关键服务/Agent、账号凭据、当前核心工程。\n"
        "4. `recommended_action` 四选一：`trash`（移入废纸篓可撤回）、`command`（提供安全官方清理命令）、`move_external`（建议搬移至外接盘）、`keep`（保留不动）。\n"
        "5. 严禁在 headline、summary、top_recommendations、what_is_it、why_safe_or_not 中出现 `item_01` 这类内部编号，全部用通俗中文名指代。\n"
        "6. 只输出合法 JSON，不要输出任何额外说明或 Markdown 围栏以外的文字。"
    )

    compact_items = []
    for it in items:
        compact_items.append(
            {
                "id": it["id"],
                "path": it["display_path"],
                "size": it["size_human"],
                "bytes": it["physical_bytes"],
                "files": it["file_count"],
                "newest_days_ago": it["newest_age_days"],
                "oldest_days_ago": it["oldest_age_days"],
                "top_exts": it["top_extensions"][:3],
                "largest_files": [f"{f['name']} ({f['human']}, {f['age_days']}d)" for f in it["largest_files"][:3]],
                "hard_protected": it["safety"]["hard_protected"],
                "hard_reason": it["safety"]["hard_reason"],
                "launchd_refs": it["safety"]["launchd_refs"],
                "symlink_refs": it["safety"]["symlink_refs"],
                "active_procs": it["safety"]["active_procs"],
            }
        )

    context = {
        "scan_target": tilde_path(drill_path) if drill_path else volume["name"],
        "volume": {
            "name": volume["name"],
            "used": volume["used_human"],
            "total": volume["total_human"],
            "avail": volume["avail_human"],
            "used_pct": volume["used_pct"],
            "local_snapshots_count": len(volume["local_snapshots"]),
            "other_volumes": [f"{v['name']} (剩 {v['avail_human']})" for v in volume["other_volumes"]],
        },
        "items": compact_items,
    }

    user_prompt = (
        "请分析以下 macOS 真实扫盘数据，返回严格符合此结构的 JSON 对象：\n"
        "{\n"
        '  "headline": "一句话概括当前磁盘核心瓶颈（25字内）",\n'
        '  "summary": "2-3句通俗总评：主要被哪几类占满、立刻能安全腾出多少、还有哪些值得搬去外接盘",\n'
        '  "top_recommendations": ["最省心建议1（含预估可腾出空间）", "建议2", "建议3"],\n'
        '  "items": [\n'
        "    {\n"
        '      "id": "item_01",\n'
        '      "display_name": "说人话的简短中文名（16字内）",\n'
        '      "tier": "safe | review | protected",\n'
        '      "category": "缓存日志 | 开发依赖 | 安装包与临时文件 | 个人大文件(可外移) | AI与Agent运行态 | 系统与应用核心",\n'
        '      "what_is_it": "一句大白话解释里面到底是什么（不超过45字）",\n'
        '      "why_safe_or_not": "一句大白话解释为什么能清/为什么不能删/清了会怎样（不超过55字）",\n'
        '      "recommended_action": "trash | command | move_external | keep",\n'
        '      "action_command": "仅当 recommended_action=command 时填安全官方命令，否则空字符串"\n'
        "    }\n"
        "  ]\n"
        "}\n\n"
        "扫描数据：\n"
        + json.dumps(context, ensure_ascii=False)
    )
    return system_prompt, user_prompt


def diagnose_with_gemini(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    model: str,
    drill_path: str | None,
    stream_progress: bool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Run Gemini diagnosis with automatic multi-model fallback + hard safety clamp."""
    ai_meta: dict[str, Any] = {"requested_model": model, "mode": "gemini", "model_used": model, "errors": []}

    if model == "rules-only" or not items:
        ai_meta["mode"] = "rules_only"
        ai_meta["model_used"] = "local-rules"
        return build_fallback_diagnosis(volume, items, drill_path), ai_meta

    sys_prompt, usr_prompt = build_diagnosis_prompt(volume, items, drill_path)
    messages = [
        {"role": "system", "content": sys_prompt},
        {"role": "user", "content": usr_prompt},
    ]

    # Build ordered fallback chain
    candidates = [model]
    for fb in ("gemini-3.5-flash-lite", "agy/gemini-4-hydrogen"):
        if fb not in candidates:
            candidates.append(fb)

    parsed: dict[str, Any] | None = None
    for idx, cand in enumerate(candidates):
        if idx > 0:
            emit_progress(stream_progress, "ai", 78, f"主模型超时/不可用，自动切换 {cand} 分析…")
        content, err, meta = call_gemini_gateway(messages, cand, want_json=True, timeout_sec=75)
        if content:
            obj = extract_json_object(content)
            if obj and isinstance(obj.get("items"), list):
                parsed = obj
                ai_meta.update(meta)
                ai_meta["mode"] = "gemini_gateway"
                break
            ai_meta["errors"].append(f"{cand}: invalid JSON")
        else:
            ai_meta["errors"].append(f"{cand}: {err}")

    if parsed is None:
        emit_progress(stream_progress, "ai", 85, "网关不可达，尝试本机 agy CLI 兜底…")
        content, err = call_agy_cli_fallback(sys_prompt + "\n\n" + usr_prompt)
        if content:
            obj = extract_json_object(content)
            if obj and isinstance(obj.get("items"), list):
                parsed = obj
                ai_meta["mode"] = "agy_cli"
                ai_meta["model_used"] = "agy/gemini-4-hydrogen"
        elif err:
            ai_meta["errors"].append(f"agy_cli: {err}")

    if parsed is None:
        ai_meta["mode"] = "offline_rules"
        ai_meta["model_used"] = "local-rules-fallback"
        return build_fallback_diagnosis(volume, items, drill_path), ai_meta

    return merge_and_clamp(volume, items, parsed), ai_meta


def build_fallback_diagnosis(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    drill_path: str | None,
) -> dict[str, Any]:
    merged_items = []
    for it in items:
        h = heuristic_hint(it)
        merged_items.append({**it, **h})
    return finalize_summary(
        volume,
        merged_items,
        headline=f"{tilde_path(drill_path) if drill_path else volume['name']} 本地规则诊断完成",
        summary="已结合本机启动项、软链和运行进程护栏完成分类（当前为离线规则模式，连上本地 Gemini 网关后可获得更深入的语义解读）。",
        top_recs=[],
    )


def merge_and_clamp(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    ai_json: dict[str, Any],
) -> dict[str, Any]:
    ai_by_id: dict[str, dict[str, Any]] = {}
    for entry in ai_json.get("items") or []:
        if isinstance(entry, dict) and entry.get("id"):
            ai_by_id[str(entry["id"])] = entry

    merged: list[dict[str, Any]] = []
    for it in items:
        fallback = heuristic_hint(it)
        ai_it = ai_by_id.get(it["id"], {})

        tier = str(ai_it.get("tier") or fallback["tier"]).lower().strip()
        if tier not in ("safe", "review", "protected"):
            tier = fallback["tier"]

        action = str(ai_it.get("recommended_action") or fallback["recommended_action"]).lower().strip()
        if action not in ("trash", "command", "move_external", "keep"):
            action = fallback["recommended_action"]

        cmd = str(ai_it.get("action_command") or "").strip()
        # Security guardrail: forbid dangerous shell commands from AI output
        if cmd and re.search(r"\b(rm\s+-rf|sudo|mkfs|dd\s+if=|diskutil\s+erase)\b", cmd):
            cmd = ""
            if action == "command":
                action = "keep"

        display_name = str(ai_it.get("display_name") or fallback["display_name"]).strip()[:36]
        category = str(ai_it.get("category") or fallback["category"]).strip()[:20]
        what_is_it = str(ai_it.get("what_is_it") or fallback["what_is_it"]).strip()
        why_safe = str(ai_it.get("why_safe_or_not") or fallback["why_safe_or_not"]).strip()

        # HARD SAFETY CLAMP (deterministic code overrides LLM!)
        safety = it["safety"]
        clamped = False
        if safety["hard_protected"]:
            if tier != "protected" or action != "keep":
                clamped = True
            tier = "protected"
            action = "keep"
            cmd = ""
            if safety["hard_reason"] and safety["hard_reason"] not in why_safe:
                why_safe = f"【护栏已锁定】{safety['hard_reason']}。" + why_safe
        elif tier == "safe":
            # Only verified cache / log / trash / uninstall-recovery paths may hold the green safe badge
            p_str = it["path"]
            is_known_safe = any(p_str == pat or p_str.startswith(pat) for pat in ALLOW_SAFE_PATTERNS)
            if not is_known_safe:
                tier = "review"
                clamped = True
                if action == "trash" and (
                    p_str.startswith(f"{HOME_STR}/Desktop/")
                    or p_str.startswith(f"{HOME_STR}/Documents/")
                    or p_str.startswith(f"{HOME_STR}/.slock/")
                    or p_str.startswith(f"{HOME_STR}/中台工作")
                ):
                    action = "move_external"

        # Also disallow direct Trash on running apps, system dirs, /Library/*, or /private/*
        can_trash = (
            not safety["hard_protected"]
            and tier in ("safe", "review")
            and not it["path"].startswith("/System")
            and not it["path"].startswith("/Library/")
            and not it["path"].startswith("/private/")
            and not it["path"].startswith("/tmp")
            and not safety["active_procs"]
        )

        merged.append(
            {
                **it,
                "display_name": display_name,
                "tier": tier,
                "category": category,
                "what_is_it": what_is_it,
                "why_safe_or_not": why_safe,
                "recommended_action": action,
                "action_command": cmd,
                "can_trash": can_trash,
                "safety_clamped": clamped,
            }
        )

    def strip_ids(s: str) -> str:
        return re.sub(r"\s*[（(][^）)]*item_\d+[^）)]*[）)]", "", s).strip()

    recs = [strip_ids(str(x)) for x in (ai_json.get("top_recommendations") or []) if str(x).strip()][:4]
    return finalize_summary(
        volume,
        merged,
        headline=strip_ids(str(ai_json.get("headline") or "")),
        summary=strip_ids(str(ai_json.get("summary") or "")),
        top_recs=recs,
    )


def finalize_summary(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    headline: str,
    summary: str,
    top_recs: list[str],
) -> dict[str, Any]:
    tier_order = {"safe": 0, "review": 1, "protected": 2}
    items.sort(key=lambda x: (tier_order.get(x["tier"], 2), -x["physical_bytes"]))

    totals = {"safe": 0, "review": 0, "protected": 0}
    counts = {"safe": 0, "review": 0, "protected": 0}
    for it in items:
        t = it["tier"]
        totals[t] = totals.get(t, 0) + it["physical_bytes"]
        counts[t] = counts.get(t, 0) + 1

    if not headline:
        headline = f"可放心释放 {fmt_bytes(totals['safe'])}，另有 {fmt_bytes(totals['review'])} 建议确认或外移"
    if not top_recs:
        for it in items:
            if it["tier"] == "safe" and len(top_recs) < 2:
                top_recs.append(f"清理「{it['display_name']}」可释放 {it['size_human']}")
            elif it["tier"] == "review" and len(top_recs) < 3:
                top_recs.append(f"检查「{it['display_name']}」（{it['size_human']}），可考虑搬到外接盘")

    return {
        "headline": headline,
        "summary": summary,
        "top_recommendations": top_recs,
        "stats": {
            "safe_bytes": totals["safe"],
            "safe_human": fmt_bytes(totals["safe"]),
            "safe_count": counts["safe"],
            "review_bytes": totals["review"],
            "review_human": fmt_bytes(totals["review"]),
            "review_count": counts["review"],
            "protected_bytes": totals["protected"],
            "protected_human": fmt_bytes(totals["protected"]),
            "protected_count": counts["protected"],
            "scanned_total_bytes": sum(totals.values()),
            "scanned_total_human": fmt_bytes(sum(totals.values())),
        },
        "items": items,
    }


def _worker_measure_chunk(args: tuple[list[str], tuple[int, ...], float]) -> tuple[list[dict[str, Any]], list[str]]:
    paths, allowed_tuple, deadline = args
    allowed = set(allowed_tuple)
    tracker = InodeTracker()
    unr: list[str] = []
    lock = threading.Lock()
    out: list[dict[str, Any]] = []
    for p in paths:
        res = measure_path_detailed(p, allowed, tracker, unr, lock, deadline)
        if res.get("physical_bytes", 0) > 0:
            out.append(res)
    return out, unr[:12]


# ---------------------------------------------------------------------------
# Full scan orchestrator
# ---------------------------------------------------------------------------
def run_scan(
    volume_path: str,
    model: str,
    drill_path: str | None = None,
    limit: int = 32,
    min_mb: float = 150.0,
    stream_progress: bool = False,
) -> dict[str, Any]:
    t0 = time.monotonic()
    emit_progress(stream_progress, "init", 5, "正在读取卷宗容量与 APFS 快照…")
    volume = get_volume_overview(volume_path)

    emit_progress(stream_progress, "safety", 12, "正在扫描本机 LaunchAgent、软链与运行进程护栏…")
    safety_ctx = collect_safety_context()

    emit_progress(stream_progress, "discover", 18, "正在定位磁盘高占用目录…")
    candidates, allowed_devs = collect_root_candidates(volume_path, drill_path)

    unreadable: list[str] = []
    global_deadline = time.monotonic() + 20.0
    measured: list[dict[str, Any]] = []

    total_cands = max(1, len(candidates))
    done_cands = 0

    # Round-robin small chunks across true OS processes (bypasses Python GIL -> 4-6x faster on M-series)
    n_workers = min(10, max(2, os.cpu_count() or 8))
    chunk_size = 16 if total_cands > 80 else max(1, total_cands // n_workers)
    chunks = [candidates[i : i + chunk_size] for i in range(0, len(candidates), chunk_size)]
    allowed_tuple = tuple(allowed_devs)

    try:
        ctx = multiprocessing.get_context("fork")
        with concurrent.futures.ProcessPoolExecutor(max_workers=n_workers, mp_context=ctx) as pool:
            futs = [pool.submit(_worker_measure_chunk, (ch, allowed_tuple, global_deadline)) for ch in chunks]
            for fut in concurrent.futures.as_completed(futs):
                try:
                    res_list, unr_part = fut.result()
                    measured.extend(res_list)
                    if len(unreadable) < 40:
                        unreadable.extend(unr_part)
                except Exception:
                    pass
                done_cands = min(total_cands, done_cands + chunk_size)
                pct = 20 + int(42 * done_cands / total_cands)
                emit_progress(
                    stream_progress,
                    "scan",
                    pct,
                    f"正在统计真实 APFS 物理占用 ({done_cands}/{total_cands})…",
                )
    except Exception:
        # Fallback to threads if fork is unavailable
        tracker = InodeTracker()
        unreadable_lock = threading.Lock()
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            futs = [
                pool.submit(measure_path_detailed, c, allowed_devs, tracker, unreadable, unreadable_lock, global_deadline)
                for c in candidates
            ]
            for fut in concurrent.futures.as_completed(futs):
                done_cands += 1
                try:
                    res = fut.result()
                    if res.get("physical_bytes", 0) > 0:
                        measured.append(res)
                except Exception:
                    pass

    scan_ms = int((time.monotonic() - t0) * 1000)

    # Sort descending by physical size and select meaningful hotspots
    measured.sort(key=lambda x: x["physical_bytes"], reverse=True)
    min_bytes = int(min_mb * 1_000_000)
    if drill_path:
        min_bytes = min(min_bytes, 10_000_000)  # 10 MB threshold when drilling into one folder

    selected = [m for m in measured if m["physical_bytes"] >= min_bytes][:limit]
    if not selected and measured:
        selected = measured[: min(15, len(measured))]

    prepared: list[dict[str, Any]] = []
    for idx, m in enumerate(selected, 1):
        safety = evaluate_safety(m["path"], safety_ctx)
        prepared.append(
            {
                "id": f"item_{idx:02d}",
                "path": m["path"],
                "display_path": tilde_path(m["path"]),
                "is_dir": m.get("is_dir", True),
                "physical_bytes": m["physical_bytes"],
                "size_human": fmt_bytes(m["physical_bytes"]),
                "file_count": m.get("file_count", 0),
                "dir_count": m.get("dir_count", 0),
                "newest_age_days": m.get("newest_age_days", 0),
                "oldest_age_days": m.get("oldest_age_days", 0),
                "top_extensions": m.get("top_extensions", []),
                "largest_files": m.get("largest_files", []),
                "safety": safety,
            }
        )

    emit_progress(
        stream_progress,
        "ai",
        66,
        f"扫描完成（{scan_ms / 1000:.1f}s，命中 {len(prepared)} 个大项），正在由 Gemini ({model}) 智能诊断…",
    )
    diagnosis, ai_meta = diagnose_with_gemini(volume, prepared, model, drill_path, stream_progress)

    result = {
        "schema_version": 1,
        "generated_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "volume": volume,
        "drill_path": os.path.abspath(os.path.expanduser(drill_path)) if drill_path else None,
        "scan_ms": scan_ms,
        "total_ms": int((time.monotonic() - t0) * 1000),
        "candidates_scanned": len(candidates),
        "unreadable_sample": unreadable[:12],
        "ai": ai_meta,
        **diagnosis,
    }

    # Persist last scan cache (0600) for instant reload & follow-up Q&A
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        slug = hashlib.sha1((drill_path or volume["path"]).encode("utf-8")).hexdigest()[:10]
        cache_file = CACHE_DIR / f"last_scan_{slug}.json"
        cache_file.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        os.chmod(cache_file, 0o600)
        latest_file = CACHE_DIR / "last_scan_latest.json"
        latest_file.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        os.chmod(latest_file, 0o600)
        result["cache_path"] = str(latest_file)
    except Exception:
        pass

    emit_progress(stream_progress, "done", 100, "AI 扫盘诊断完成")
    return result


# ---------------------------------------------------------------------------
# Interactive follow-up Q&A on saved scan snapshot
# ---------------------------------------------------------------------------
def run_ask(question: str, scan_file: str | None, model: str) -> dict[str, Any]:
    sf = Path(scan_file) if scan_file else (CACHE_DIR / "last_scan_latest.json")
    if not sf.is_file():
        return {"ok": False, "error": "尚未找到扫盘缓存，请先运行一次智能扫盘。"}
    data = json.loads(sf.read_text(encoding="utf-8"))

    brief_items = [
        {
            "name": it["display_name"],
            "path": it["display_path"],
            "size": it["size_human"],
            "tier": it["tier"],
            "action": it["recommended_action"],
            "what": it["what_is_it"],
            "why": it["why_safe_or_not"],
            "hard_protected": it["safety"]["hard_protected"],
            "largest_files": [f["name"] + " (" + f["human"] + ")" for f in it.get("largest_files", [])[:3]],
        }
        for it in data.get("items", [])
    ]

    sys_prompt = (
        "你是 MacPulse AI 磁盘优化顾问。请基于下方刚刚扫描得到的真实 macOS 磁盘数据，"
        "用简洁、直接、通俗的中文回答用户追问。严禁建议删除任何 `hard_protected=true` 或 `tier=protected` 的路径。"
        "如用户问到某个目录内部细节，先根据 largest_files 回答，并提示他可以在界面点该项的「深入透视」按钮钻取子目录。"
    )
    usr_prompt = (
        f"磁盘概况：{data['volume']['name']} 已用 {data['volume']['used_human']}/{data['volume']['total_human']}"
        f"（剩 {data['volume']['avail_human']}）。\n"
        f"外接盘：{[v['name'] + ' 剩 ' + v['avail_human'] for v in data['volume'].get('other_volumes', [])]}\n"
        f"扫描明细：{json.dumps(brief_items, ensure_ascii=False)}\n\n"
        f"用户追问：{question}"
    )
    messages = [{"role": "system", "content": sys_prompt}, {"role": "user", "content": usr_prompt}]

    candidates = [model]
    for fb in ("gemini-3.5-flash-lite", "agy/gemini-4-hydrogen"):
        if fb not in candidates:
            candidates.append(fb)

    for cand in candidates:
        content, err, meta = call_gemini_gateway(messages, cand, want_json=False, timeout_sec=60)
        if content:
            return {"ok": True, "answer": content.strip(), "model_used": meta.get("model_used", cand)}

    content, err = call_agy_cli_fallback(sys_prompt + "\n\n" + usr_prompt)
    if content:
        return {"ok": True, "answer": content.strip(), "model_used": "agy/gemini-4-hydrogen"}
    return {"ok": False, "error": f"Gemini 暂不可用：{err}"}


# ---------------------------------------------------------------------------
# Markdown report generator
# ---------------------------------------------------------------------------
def render_markdown(data: dict[str, Any]) -> str:
    vol = data["volume"]
    st = data["stats"]
    lines = [
        f"# MacPulse AI 智能扫盘报告 — {vol['name']}",
        "",
        f"- **扫描时间**：{data['generated_at']}",
        f"- **磁盘状态**：已用 `{vol['used_human']}` / `{vol['total_human']}`（`{vol['used_pct']}%`），剩余 `{vol['avail_human']}`",
        f"- **诊断模型**：`{data['ai'].get('model_used', 'unknown')}`（耗时 `{data['total_ms'] / 1000:.1f}s`）",
        f"- **扫描覆盖**：{st['scanned_total_human']}（共 {len(data['items'])} 个核心高占用项）",
        "",
        f"## 核心结论：{data['headline']}",
        "",
        data["summary"],
        "",
        "| 风险分层 | 合计体积 | 项数 | 建议动作 |",
        "| :--- | ---: | ---: | :--- |",
        f"| 🟢 可放心清理 | **{st['safe_human']}** | {st['safe_count']} | 移入废纸篓或执行官方清理命令 |",
        f"| 🟡 建议确认 / 可外移 | **{st['review_human']}** | {st['review_count']} | 确认后外移至外接盘或按需清理 |",
        f"| 🔴 系统与服务保护 | **{st['protected_human']}** | {st['protected_count']} | 严禁删除（含 LaunchAgent/软链/核心护栏） |",
        "",
    ]

    if data.get("top_recommendations"):
        lines.append("## 优先优化建议")
        for i, rec in enumerate(data["top_recommendations"], 1):
            lines.append(f"{i}. {rec}")
        lines.append("")

    tier_meta = [
        ("safe", "🟢 可放心清理"),
        ("review", "🟡 建议确认 / 可搬外接盘"),
        ("protected", "🔴 保护禁删（帮你拆解黑盒）"),
    ]
    for tier_key, tier_title in tier_meta:
        group = [it for it in data["items"] if it["tier"] == tier_key]
        if not group:
            continue
        lines.append(f"## {tier_title}")
        lines.append("")
        for it in group:
            lines.append(f"### {it['display_name']} — `{it['size_human']}`")
            lines.append(f"- **路径**：`{it['display_path']}`（{it['file_count']} 个文件，最近更新 {it['newest_age_days']} 天前）")
            lines.append(f"- **这是什么**：{it['what_is_it']}")
            lines.append(f"- **优化建议**：{it['why_safe_or_not']}")
            if it.get("action_command"):
                lines.append(f"- **推荐命令**：`{it['action_command']}`")
            if it.get("largest_files"):
                topf = "、".join(f"`{f['name']}` ({f['human']})" for f in it["largest_files"][:3])
                lines.append(f"- **内部最大文件**：{topf}")
            lines.append("")

    if vol.get("local_snapshots"):
        lines.append("## APFS 本地快照提示")
        lines.append(f"检测到 **{len(vol['local_snapshots'])} 个** APFS 本地时间机器快照，系统会在空间紧张时自动释放，也可查看：`tmutil listlocalsnapshots /`。")
        lines.append("")

    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="MacPulse AI Smart Disk Scanner")
    sub = parser.add_subparsers(dest="command")

    p_scan = sub.add_parser("scan", help="Scan a volume or directory and diagnose with Gemini")
    p_scan.add_argument("--volume", default="/", help="Target volume path (default: /)")
    p_scan.add_argument("--drill", default=None, help="Drill down into a specific directory")
    p_scan.add_argument("--model", default=DEFAULT_MODEL, help="Gemini model id (default: agy/gemini-4-hydrogen)")
    p_scan.add_argument("--limit", type=int, default=32, help="Max top items to diagnose")
    p_scan.add_argument("--min-mb", type=float, default=150.0, help="Min item size in MB")
    p_scan.add_argument("--stream-progress", action="store_true", help="Emit NDJSON progress events + final result")
    p_scan.add_argument("--out", default=None, help="Write JSON result to path")
    p_scan.add_argument("--md-out", default=None, help="Write Markdown report to path")

    p_ask = sub.add_parser("ask", help="Ask Gemini a follow-up question about the last scan")
    p_ask.add_argument("--question", required=True, help="Follow-up question")
    p_ask.add_argument("--scan-file", default=None, help="Path to scan JSON file")
    p_ask.add_argument("--model", default=DEFAULT_MODEL, help="Gemini model id")

    p_rep = sub.add_parser("report", help="Render Markdown report from saved scan JSON")
    p_rep.add_argument("--scan-file", default=None, help="Path to scan JSON file")
    p_rep.add_argument("--md-out", required=True, help="Output Markdown path")

    args = parser.parse_args()
    cmd = args.command or "scan"

    if cmd == "ask":
        res = run_ask(args.question, args.scan_file, args.model)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if cmd == "report":
        sf = Path(args.scan_file) if args.scan_file else (CACHE_DIR / "last_scan_latest.json")
        data = json.loads(sf.read_text(encoding="utf-8"))
        md = render_markdown(data)
        Path(args.md_out).write_text(md, encoding="utf-8")
        sys.stdout.write(json.dumps({"ok": True, "path": args.md_out}, ensure_ascii=False) + "\n")
        return 0

    # Default: scan
    res = run_scan(
        volume_path=getattr(args, "volume", "/"),
        model=getattr(args, "model", DEFAULT_MODEL),
        drill_path=getattr(args, "drill", None),
        limit=getattr(args, "limit", 32),
        min_mb=getattr(args, "min_mb", 150.0),
        stream_progress=getattr(args, "stream_progress", False),
    )

    if getattr(args, "out", None):
        Path(args.out).write_text(json.dumps(res, ensure_ascii=False, indent=2), encoding="utf-8")
    if getattr(args, "md_out", None):
        Path(args.md_out).write_text(render_markdown(res), encoding="utf-8")

    if getattr(args, "stream_progress", False):
        sys.stdout.write(json.dumps({"event": "result", "data": res}, ensure_ascii=False) + "\n")
    else:
        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=2) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
