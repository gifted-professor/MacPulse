#!/usr/bin/env python3
"""MacPulse disk inventory, local recommendations and optional Gemini analysis.

File block estimates, volume capacity and unmeasured space are distinct.
The scanner never performs the suggested actions.
"""

from __future__ import annotations

import argparse
from bisect import bisect_left
import concurrent.futures
import datetime as dt
import hashlib
import math
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from collections import defaultdict
from pathlib import Path
from typing import Any

# Ensure sibling modules in scanner/ are importable regardless of cwd
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from apfs_ledger import build_closed_ledger, fmt_bytes, get_volume_overview
from agent_tools import (
    run_root_cause_doctor,
    tilde_path,
    tool_check_active_locks,
    tool_inspect_subtree,
    tool_probe_artifact,
    tool_read_app_config,
)
from safe_executor import SAFE_COMMANDS
from scan_tree import inventory, is_clone
from scan_io import BEIJING, atomic_write, json_bytes
from agent_tools import subtree_result

HOME = Path.home()
HOME_STR = str(HOME)
CACHE_DIR = HOME / ".cache" / "macpulse"
DEFAULT_GATEWAY_URL = os.environ.get("MACPULSE_GEMINI_URL", "http://127.0.0.1:18860")
DEFAULT_MODEL = "agy/gemini-4-hydrogen"

PROJECTS_DIR = "/Volumes/SN580X/coding"

# Strict hard-protected path roots that must NEVER be offered for whole-folder Trash.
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
}

# Container directories whose ROOT must not be trashed as a whole (must act on specific surgical sub-items!)
NO_WHOLE_TRASH_ROOTS = {
    f"{HOME_STR}/.Trash",
    f"{HOME_STR}/.slock/agents",
    f"{HOME_STR}/.codex",
    f"{HOME_STR}/Desktop",
    f"{HOME_STR}/Documents",
    f"{HOME_STR}/Downloads",
    f"{HOME_STR}/Movies",
    f"{HOME_STR}/Pictures",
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

ALLOW_SAFE_PATTERNS = (
    f"{HOME_STR}/Library/Caches/",
    f"{HOME_STR}/.cache/",
    f"{HOME_STR}/Library/Logs/",
    f"{HOME_STR}/Library/Developer/Xcode/DerivedData",
    f"{HOME_STR}/Library/Developer/Xcode/iOS DeviceSupport",
    f"{HOME_STR}/Library/Developer/Xcode/watchOS DeviceSupport",
    f"{HOME_STR}/Library/Developer/CoreSimulator/Caches",
    f"{HOME_STR}/Library/Application Support/After Effects Uninstall Recovery",
    f"{HOME_STR}/.npm",
    f"{HOME_STR}/.bun/install/cache",
    "/Library/Caches/",
    "/Library/Updates",
)

# Verified surgical sub-cache folder names allowed to be marked safe even inside a protected App Support parent!
SAFE_SURGICAL_SUBNAMES = {
    "cache",
    "caches",
    "cache.noindex",
    "code cache",
    "gpucache",
    "dawncache",
    "dawngraphitecache",
    "grshadercache",
    "shadercache",
    "crx_cache",
    "crashpad",
    "googleupdater",
    "updates",
}


def emit_event(stream: bool, payload: dict[str, Any]) -> None:
    if not stream:
        return
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def emit_progress(stream: bool, stage: str, percent: int, message: str) -> None:
    emit_event(
        stream,
        {
            "event": "progress",
            "stage": stage,
            "percent": percent,
            "message": message,
            "ts": round(time.time(), 2),
        },
    )


def path_is_same_or_inside(path: str, parent: str) -> bool:
    p = path.rstrip("/") or "/"
    par = parent.rstrip("/") or "/"
    if par == "/":
        return p.startswith("/")
    return p == par or p.startswith(par + "/")


# ---------------------------------------------------------------------------
# Ground-truth macOS safety context (LaunchAgents, symlinks, running processes)
# ---------------------------------------------------------------------------
def collect_safety_context() -> dict[str, Any]:
    launchd_paths: dict[str, set[str]] = defaultdict(set)
    plist_dirs = [HOME / "Library" / "LaunchAgents", Path("/Library/LaunchAgents")]

    def extract_paths(obj: Any, out: set[str]) -> None:
        if isinstance(obj, str):
            if obj.startswith("/") and len(obj) > 2:
                if obj not in (
                    "/",
                    "/Users",
                    HOME_STR,
                    "/Library",
                    "/Applications",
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

    running_cmds: list[str] = []
    running_apps: set[str] = set()
    try:
        proc = subprocess.run(["/bin/ps", "-axo", "args="], capture_output=True, text=True, timeout=3)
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
        "launchd_index": sorted(launchd_paths),
        "symlink_index": sorted(symlink_targets),
        "symlink_targets": symlink_targets,
        "running_cmds": running_cmds,
        "running_apps": running_apps,
    }


def _references(path, mapping, keys, min_length, ignore_apps=False):
    """Look up exact, ancestor and descendant references without scanning all keys."""
    refs = set(mapping.get(path, ()))
    parent = os.path.dirname(path)
    while parent != os.path.dirname(parent) and len(parent) > min_length:
        if not ignore_apps or not parent.startswith("/Applications/"):
            refs.update(mapping.get(parent, ()))
        parent = os.path.dirname(parent)
    prefix = path.rstrip("/") + "/"
    i = bisect_left(keys, prefix)
    while i < len(keys) and keys[i].startswith(prefix):
        refs.update(mapping[keys[i]])
        i += 1
    return refs


def _known_cache(path: str) -> bool:
    for root in ALLOW_SAFE_PATTERNS:
        if root.endswith("/") and path.startswith(root):
            return True
        if not root.endswith("/") and path_is_same_or_inside(path, root):
            return True
    return False


def evaluate_safety(path: str, safety_ctx: dict[str, Any]) -> dict[str, Any]:
    norm = path.rstrip("/") or "/"
    real = os.path.realpath(norm) if os.path.exists(norm) else norm

    launchd_labels: set[str] = set()
    symlink_sources: set[str] = set()
    for candidate in {norm, real}:
        for key, index, target, extra in (("launchd_paths", "launchd_index", launchd_labels, 3),
                                          ("symlink_targets", "symlink_index", symlink_sources, 4)):
            mapping = safety_ctx[key]
            keys = safety_ctx.get(index)
            if keys is None:
                keys = sorted(mapping)
            target.update(_references(candidate, mapping, keys, len(HOME_STR) + extra, extra == 3))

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

    if any(c in HARD_PROTECTED_EXACT or c.startswith(HARD_PROTECTED_PREFIXES) for c in (norm, real)):
        hard_protected = True
        hard_reasons.append("系统核心/凭据/关键应用配置目录")

    # Protect project roots without enumerating private project names.
    if any(c == PROJECTS_DIR or os.path.dirname(c) == PROJECTS_DIR for c in (norm, real)):
        hard_protected = True
        hard_reasons.append("工作区或一级项目，请单独检查子项")

    if launchd_labels:
        hard_protected = True
        sample = sorted(launchd_labels)[:3]
        more = f" 等{len(launchd_labels)}项" if len(launchd_labels) > 3 else ""
        hard_reasons.append(f"被本机 LaunchAgent 引用 ({', '.join(sample)}{more})")

    if symlink_sources:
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
# Fast GIL-free Multi-Process APFS Physical Scanner
# ---------------------------------------------------------------------------
def collect_root_candidates(volume_path: str, drill_path: str | None,
                            issues: list[str] | None = None) -> tuple[list[str], set[int]]:
    candidates: list[str] = []
    issues = issues if issues is not None else []
    seen_roots: set[str] = set()

    def add_candidate(p: str) -> None:
        if not os.path.islink(p):
            candidates.append(p)

    def expand_dir(d: str, drill_set: set[str] | None = None) -> None:
        # One canonicalisation per container. lstat, mount checks and identity
        # for each entry are obtained together by the measurement worker.
        root = os.path.realpath(d)
        if root in seen_roots:
            return
        seen_roots.add(root)
        try:
            with os.scandir(d) as it:
                for entry in it:
                    if entry.name in (".DS_Store", ".localized"):
                        continue
                    try:
                        if entry.is_symlink():
                            continue
                        ep = entry.path
                        if is_clone(entry.name) and entry.is_dir(follow_symlinks=False):
                            continue
                        if drill_set and ep in drill_set and entry.is_dir(follow_symlinks=False):
                            expand_dir(ep, drill_set)
                        else:
                            candidates.append(ep)
                    except OSError:
                        issues.append(tilde_path(entry.path))
        except OSError:
            issues.append(tilde_path(d))

    if drill_path:
        target = os.path.abspath(os.path.expanduser(drill_path))
        if not os.path.isdir(target) or os.path.islink(target):
            raise ValueError("深入扫描需要一个存在的非软链目录")
        st_dev = os.stat(target).st_dev
        expand_dir(target, None)
        return candidates, {st_dev}

    vol = os.path.abspath(volume_path)
    if vol == "/":
        allowed_devs = {os.stat("/").st_dev}
        if os.path.exists("/System/Volumes/Data"):
            allowed_devs.add(os.stat("/System/Volumes/Data").st_dev)
        if os.stat(HOME_STR).st_dev in allowed_devs:
            expand_dir(HOME_STR, DRILL_LEVEL1_CONTAINERS | DRILL_LEVEL2_CONTAINERS)
        else:
            issues.append(tilde_path(HOME_STR))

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

    st_dev = os.stat(vol).st_dev
    expand_dir(vol, None)
    return candidates, {st_dev}


# ---------------------------------------------------------------------------
# Local deterministic heuristics (preliminary frame + offline fallback)
# ---------------------------------------------------------------------------
def heuristic_hint(item: dict[str, Any], ext_vols: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    p = item["path"]
    dp = item["display_path"]
    low = p.lower()
    safety = item["safety"]
    sz = item["physical_bytes"]
    best_ext = ext_vols[0]["path"] if ext_vols else ""

    if safety["hard_protected"]:
        return {
            "display_name": os.path.basename(p) or dp,
            "tier": "protected",
            "category": "系统与服务保护",
            "what_is_it": f"受保护路径（{safety['hard_reason']}）。",
            "why_safe_or_not": f"严禁整目录删除：{safety['hard_reason']}。如内部存在可清子缓存，可展开下方外科子项单独处理。",
            "recommended_action": "keep",
            "safe_cmd_id": "",
            "action_command": "",
            "recommended_volume": "",
        }

    rules: list[tuple[str, str, str, str, str, str, str, str]] = [
        (f"{HOME_STR}/.Trash", "废纸篓残留文件", "安装包与临时文件", "已删除但尚未彻底清空的废纸篓文件。", "清空前请核对内容。快照可能延迟空间释放。", "trash", "", ""),
        ("Library/Caches/Homebrew", "Homebrew 安装包缓存", "开发依赖", "Homebrew 下载的历史包与压缩档缓存。", "可安全用官方命令清理，不影响已装工具。", "command", "brew_cleanup", "brew cleanup --prune=all -s"),
        ("Library/Developer/Xcode/iOS DeviceSupport", "Xcode 真机调试符号库", "开发依赖", "连接 iPhone 真机调试时下载的系统符号缓存。", "可放心清理，下次连真机时自动重新拉取。", "trash", "", ""),
        ("Library/Developer/Xcode/DerivedData", "Xcode 编译中间产物", "开发依赖", "Xcode 编译生成的索引与中间产物。", "关闭构建任务后可清理，下次编译会重新生成。", "trash", "", ""),
        ("Library/Developer/CoreSimulator", "Xcode iOS 模拟器数据", "开发依赖", "iOS 模拟器镜像与运行资产。", "建议使用官方命令清理不可用旧版模拟器。", "command", "xcode_sim_unavailable", "xcrun simctl delete unavailable"),
        ("/.cache/uv", "Python uv 软件包缓存", "开发依赖", "uv 安装依赖时保留的 wheel 缓存。", "可安全执行官方清理命令。", "command", "uv_cache_clean", "uv cache clean"),
        ("/.cache/pip", "Python pip 下载缓存", "开发依赖", "pip 下载包缓存。", "可安全清理，不影响已有环境。", "command", "pip_cache_purge", "python3 -m pip cache purge"),
        ("/.cache/huggingface", "HuggingFace 本地模型缓存", "AI与模型缓存", "开源模型权重缓存与未下载完的残片。", "可安全清理（需要时重新拉取）或整体搬移到外接盘。", "trash", "", ""),
        ("Library/Caches/Adobe", "Adobe AE 磁盘缓存", "缓存日志", "After Effects 渲染预览生成的 .aecache 磁盘缓存。", "可放心移入废纸篓，同时建议把 AE 缓存路径改指 AE_Cache 外接盘治本。", "trash", "", ""),
        ("After Effects Uninstall Recovery", "AE 旧版卸载恢复备份", "安装包与临时文件", "After Effects 升级留下的旧版本卸载恢复备份。", "当前新版 AE 正常且无需回退时，可放心清理。", "trash", "", ""),
        ("Library/Caches/com.lemon.lvpro", "剪映更新安装包与缓存", "缓存日志", "剪映专业版 Sparkle 自动更新留下的多个 2.5GB .dmg 与缓存。", "纯升级残留与缓存，不影响草稿和软件本体。", "trash", "", ""),
        ("Library/Caches/com.openai.codex", "Codex / ChatGPT 更新缓存", "缓存日志", "Sparkle 更新器留下的客户端旧版解压缓存。", "纯更新缓存，不影响聊天记录与登录态。", "trash", "", ""),
        ("Library/Caches/", "应用临时缓存目录", "缓存日志", "macOS 标准 Caches 目录下的应用缓存。", "纯临时缓存，关闭对应软件后可放心清理。", "trash", "", ""),
        ("Library/Logs/", "应用历史日志", "缓存日志", "应用长期累积的运行与崩溃日志。", "历史日志可安全清理。", "trash", "", ""),
    ]

    for pat, name, cat, what, why, act, cid, cmd in rules:
        if pat.lower() in low:
            tier = "safe" if act in ("trash", "command") and _known_cache(p) else "review"
            return {
                "display_name": name,
                "tier": tier,
                "category": cat,
                "what_is_it": what,
                "why_safe_or_not": why,
                "recommended_action": act,
                "safe_cmd_id": cid,
                "action_command": cmd,
                "recommended_volume": "",
            }

    if p.startswith(f"{HOME_STR}/Desktop/") or p.startswith(f"{HOME_STR}/Downloads/") or p.startswith(f"{HOME_STR}/中台工作"):
        return {
            "display_name": os.path.basename(p),
            "tier": "review",
            "category": "个人大文件(可外移)",
            "what_is_it": f"个人素材/项目文件（{fmt_bytes(sz)}，{item['file_count']} 个文件）。",
            "why_safe_or_not": "个人资料请勿盲删，强烈建议用「搬到外接盘」无损拷贝校验后移至外接盘立刻减负。",
            "recommended_action": "move_external",
            "safe_cmd_id": "",
            "action_command": "",
            "recommended_volume": best_ext,
        }

    return {
        "display_name": os.path.basename(p) or dp,
        "tier": "review",
        "category": "应用与工具数据",
        "what_is_it": f"位于 {dp} 的数据目录（{item['file_count']} 个文件，最近更新 {item['newest_age_days']} 天前）。",
        "why_safe_or_not": "建议查看内部拆解子项后再决定外移或局部清理。",
        "recommended_action": "keep",
        "safe_cmd_id": "",
        "action_command": "",
        "recommended_volume": best_ext if sz >= 2_000_000_000 else "",
    }


# ---------------------------------------------------------------------------
# Gemini Gateway Client + Fallback
# ---------------------------------------------------------------------------
def extract_json_object(raw_text: str) -> dict[str, Any] | None:
    text = (raw_text or "").strip()
    if not text:
        return None
    fence = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, flags=re.S)
    if fence:
        text = fence.group(1).strip()
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        pass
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
            payload_bytes = resp.read(4 * 1024 * 1024 + 1)
            if len(payload_bytes) > 4 * 1024 * 1024:
                return None, "response too large", {}
            raw = payload_bytes.decode("utf-8", errors="replace")
        data = json.loads(raw)
        choices = data.get("choices") or []
        if not choices:
            return None, "empty choices", {}
        content = choices[0].get("message", {}).get("content", "")
        if not isinstance(content, str) or not content.strip():
            return None, "invalid message", {}
        meta = {
            "model_used": data.get("model", model),
            "elapsed_ms": int((time.monotonic() - t0) * 1000),
            "gateway_meta": data.get("x_gateway") or {},
        }
        return content, None, meta
    except urllib.error.HTTPError as e:
        body = e.read(1200).decode("utf-8", errors="replace")[:300]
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
        return str(out.get("response") or out.get("text") or proc.stdout), None
    except Exception as e:
        return None, str(e)


# ---------------------------------------------------------------------------
# True Multi-Turn Read-Only Investigation Agent Loop (v3.0)
# ---------------------------------------------------------------------------
def _select_default_blackboxes(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Deterministic fallback probe list if Turn 1 planning fails or is skipped."""
    calls: list[dict[str, Any]] = []
    for it in items:
        p = it["path"]
        sz = it["physical_bytes"]
        if len(calls) >= 5:
            break
        if p.endswith(".sqlite") and sz >= 500_000_000:
            calls.append({"tool": "probe_artifact", "args": {"path": p}})
        elif it["is_dir"] and sz >= 2_000_000_000 and (
            "/Application Support/" in p or p.endswith("/.slock/agents") or "/Library/Developer/CoreSimulator" in p
        ):
            calls.append({"tool": "inspect_subtree", "args": {"path": p, "top_k": 6}})
    return calls


def _plan_probes(raw_calls, items):
    """Resolve AI references to the exact items from this scan, once per tool."""
    paths = {alias: it["path"] for it in items for alias in (it["path"], it["display_path"], it["id"])}
    allowed = {"inspect_subtree", "check_active_locks", "probe_artifact"}
    calls, seen = [], set()
    for call in raw_calls:
        if not isinstance(call, dict) or not isinstance(call.get("args"), dict):
            continue
        args = call["args"]
        name = str(call.get("tool"))
        path = paths.get(str(args.get("path", "")))
        if not path or name not in allowed or (name, path) in seen:
            continue
        seen.add((name, path))
        try:
            k = min(8, max(3, int(args.get("top_k", 6))))
        except (ValueError, TypeError, OverflowError):
            k = 6
        calls.append({"tool": name, "args": {"path": path, "top_k": k}})
        if len(calls) == 5:
            break
    return calls


def _execute_readonly_tool(
    tool_name: str,
    args: dict[str, Any],
    safety_ctx: dict[str, Any],
) -> tuple[dict[str, Any], str]:
    """Execute one whitelisted read-only probe tool and return (result_dict, human_summary)."""
    path = str(args.get("path") or "")
    if tool_name == "inspect_subtree":
        top_k = min(8, max(3, int(args.get("top_k") or 6)))
        snapshot = safety_ctx.get("subtrees", {}).get(path)
        res = (subtree_result(snapshot, top_k) if snapshot is not None
               else tool_inspect_subtree(path, top_k=top_k, min_mb=20.0))
        if res.get("ok"):
            top_desc = "、".join(f"{c['name']}({c['size_human']})" for c in res.get("children", [])[:4])
            summary = f"拆解出 {len(res.get('children', []))} 个关键子项：{top_desc or '无大子项'}"
        else:
            summary = f"无法拆解：{res.get('error', '')}"
        return res, summary

    if tool_name == "probe_artifact":
        res = tool_probe_artifact(path)
        if res.get("kind") == "sqlite":
            summary = f"SQLite 体积 {res['total_human']}，可 VACUUM 空闲页 {res['reclaimable_freelist_human']} ({res['reclaimable_pct']}%)"
        elif res.get("kind") == "directory_artifacts":
            sigs = res.get("signals") or {}
            summary = "特征：" + ("、".join(f"{k}={v}" for k, v in list(sigs.items())[:4]) or "普通文件")
        else:
            summary = f"文件类型 {res.get('ext', '')} ({res.get('size_human', '')})"
        return res, summary

    if tool_name == "check_active_locks":
        res = tool_check_active_locks(path, safety_ctx)
        procs = res.get("open_file_processes") or []
        lrefs = res.get("launchd_refs") or []
        summary = f"活跃进程：{', '.join(procs) or '无'}；LaunchAgent：{', '.join(lrefs) or '无'}"
        return res, summary

    if tool_name == "read_app_config":
        res = tool_read_app_config(str(args.get("target") or "all"))
        summary = "已读取本机 AE/录屏/APFS 配置文件"
        return res, summary

    return {"ok": False, "error": f"unknown tool {tool_name}"}, "未知工具"


def run_agentic_diagnosis(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    ledger: dict[str, Any],
    prescriptions: list[dict[str, Any]],
    safety_ctx: dict[str, Any],
    model: str,
    drill_path: str | None,
    stream_progress: bool,
) -> tuple[dict[str, Any], dict[str, Any], list[dict[str, Any]]]:
    agent_trace: list[dict[str, Any]] = []
    ai_meta: dict[str, Any] = {
        "requested_model": model,
        "mode": "gemini_agent_v3",
        "model_used": model,
        "turns": 0,
        "tools_called": 0,
        "errors": [],
    }

    if model == "rules-only" or not items:
        ai_meta["mode"] = "rules_only"
        ai_meta["model_used"] = "local-rules"
        fallback = build_fallback_diagnosis(volume, items, drill_path, {}, prescriptions)
        return fallback, ai_meta, agent_trace

    compact_items = [
        {
            "id": it["id"],
            "path": it["display_path"],
            "abs_path": it["path"],
            "is_dir": it["is_dir"],
            "size": it["size_human"],
            "bytes": it["physical_bytes"],
            "files": it["file_count"],
            "age_d": it["newest_age_days"],
            "top_exts": it["top_extensions"][:3],
            "largest": [f"{f['name']} ({f['human']})" for f in it["largest_files"][:2]],
            "hard_protected": it["safety"]["hard_protected"],
            "hard_reason": it["safety"]["hard_reason"],
            "launchd": it["safety"]["launchd_refs"],
            "active_procs": it["safety"]["active_procs"],
        }
        for it in items
    ]

    # ------------------------------------------------------------------
    # TURN 1: Autonomous Read-Only Investigation Planning (fast ~3-5s)
    # ------------------------------------------------------------------
    tool_results: list[dict[str, Any]] = []
    verified_subpaths: dict[str, dict[str, Any]] = {}  # abs_path -> verified child stats

    if not drill_path:
        emit_progress(stream_progress, "agent", 68, "Agent Turn 1/2：Gemini 正在审视全盘账本并挑选需要拆解的黑盒目录…")
        plan_model = "gemini-3.5-flash-lite"  # fast 3-4s tool-planning turn!
        plan_sys = (
            "你是 macOS 自主只读侦察 Agent。查看全盘高占用项后，请挑选 3~5 个最值得深入解剖的「黑盒项」"
            "（例如 Application Support 下 >2GB 的受保护应用目录如 Claude/Google/Quark、大型 Agent 工作区 ~/.slock/agents、"
            "或大型 .sqlite 数据库），调用受控只读探针工具查清里面到底哪块能清、哪块不能碰。\n"
            "可用工具：\n"
            "- inspect_subtree(path, top_k=6): 查看目录下最大子目录及特征\n"
            "- probe_artifact(path): 探测 SQLite 空闲页 VACUUM 比例，或目录内安装包/缓存/视频特征\n"
            "- check_active_locks(path): 检查 lsof 打开句柄与 LaunchAgent 引用\n"
            "只输出合法 JSON：{\"thought\":\"一句中文侦察思路\",\"tool_calls\":[{\"tool\":\"...\",\"args\":{\"path\":\"绝对路径或~路径\"}}]}"
        )
        plan_usr = json.dumps(
            {
                "volume": {"name": volume["name"], "used": volume["used_human"], "avail": volume["avail_human"]},
                "items": [
                    {
                        "id": x["id"],
                        "path": x["path"],
                        "size": x["size"],
                        "is_dir": x["is_dir"],
                        "hard_protected": x["hard_protected"],
                        "largest": x["largest"],
                    }
                    for x in compact_items[:20]
                ],
            },
            ensure_ascii=False,
        )
        content1, err1, _ = call_gemini_gateway(
            [{"role": "system", "content": plan_sys}, {"role": "user", "content": plan_usr}],
            plan_model,
            want_json=True,
            timeout_sec=35,
        )
        planned_calls: list[dict[str, Any]] = []
        thought1 = ""
        if content1:
            p_obj = extract_json_object(content1)
            if p_obj:
                thought1 = str(p_obj.get("thought") or "").strip()
                raw_calls = p_obj.get("tool_calls") or []
                if isinstance(raw_calls, list):
                    planned_calls = _plan_probes(raw_calls, items)
        elif err1:
            ai_meta["errors"].append(f"turn1({plan_model}): {err1}")

        if not planned_calls:
            thought1 = "自动对高占用黑盒容器与大型数据库执行外科只读探测。"
            planned_calls = _select_default_blackboxes(items)
        else:
            # Ensure top opaque >5GB black-boxes (e.g., Claude, Google, .slock/agents) are always covered
            already = {os.path.abspath(os.path.expanduser(str((c.get("args") or {}).get("path") or ""))) for c in planned_calls}
            for auto_c in _select_default_blackboxes(items):
                if len(planned_calls) >= 6:
                    break
                ap = os.path.abspath(os.path.expanduser(str((auto_c.get("args") or {}).get("path") or "")))
                if ap not in already:
                    planned_calls.append(auto_c)
                    already.add(ap)

        ai_meta["turns"] = 1
        trace_thought = {"turn": 1, "kind": "thought", "message": thought1 or "正在规划黑盒侦察路径…"}
        agent_trace.append(trace_thought)
        emit_event(stream_progress, {"event": "agent_trace", **trace_thought})

        # Execute read-only probe tools concurrently (~0.8-1.5s)
        emit_progress(stream_progress, "agent", 74, f"Agent 正在并发执行 {len(planned_calls)} 项只读探针拆解黑盒…")
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as tpool:
            fut_list = [
                (call, tpool.submit(_execute_readonly_tool, str(call.get("tool")), call.get("args") or {}, safety_ctx))
                for call in planned_calls
            ]
            for call, fut in fut_list:
                tname = str(call.get("tool"))
                tpath = str((call.get("args") or {}).get("path") or "")
                try:
                    res_dict, summary = fut.result(timeout=6.0)
                except Exception as exc:
                    res_dict, summary = {"ok": False, "error": str(exc)}, f"探测超时：{exc}"

                ai_meta["tools_called"] += 1
                # Keep tool_results payload super compact for fast Turn 2 synthesis
                compact_res = res_dict
                if tname == "inspect_subtree" and res_dict.get("ok"):
                    compact_res = {
                        "path": res_dict["display_path"],
                        "children": [
                            {
                                "path": c["display_path"],
                                "size": c["size_human"],
                                "hint": c["sub_hint"],
                                "age_d": c["newest_age_days"],
                            }
                            for c in (res_dict.get("children") or [])[:5]
                        ],
                    }
                tool_results.append({"tool": tname, "path": tilde_path(tpath), "result": compact_res})

                # Record authoritative subpaths from inspect_subtree for zero-hallucination verification
                if tname == "inspect_subtree" and res_dict.get("ok"):
                    parent_abs = res_dict["path"]
                    for ch in res_dict.get("children") or []:
                        verified_subpaths[ch["path"]] = {**ch, "parent_path": parent_abs}

                tr_entry = {
                    "turn": 1,
                    "kind": "tool",
                    "tool": tname,
                    "target": tilde_path(tpath),
                    "finding": summary,
                }
                agent_trace.append(tr_entry)
                emit_event(stream_progress, {"event": "agent_trace", **tr_entry})

    # ------------------------------------------------------------------
    # TURN 2: Surgical Final Diagnosis & Playbook Synthesis
    # ------------------------------------------------------------------
    emit_progress(stream_progress, "ai", 82, f"Agent Turn 2/2：正在由 {model} 综合探针证据生成外科级优化方案…")

    final_sys = (
        "你是 MacPulse v3.0 首席 macOS 磁盘优化 Agent。你已拿到磁盘占用估算（含未归因空间）、"
        "本机根因诊断（AE/录屏/快照/外接盘）以及针对黑盒目录的实时只读探针拆解结果。\n"
        "请用极其通俗、精准、直接的大白话中文输出严格 JSON 诊断：\n"
        "1. 绝不编造路径或体积；所有父项按 `item_01`.. 索引；凡在 `probe_results` 中被 `inspect_subtree` 拆解过的父项，"
        "   请在它的 `sub_items` 数组里列出最关键的 2~5 个真实子项（`path` 必须原样使用探针返回的 `display_path`），区分清楚内部哪块可安全清/可搬外接盘、哪块必须保护！\n"
        "2. 严禁在任何中文说明里出现 `item_01` 这类内部编号。\n"
        "3. `tier`: `safe`（仅限纯缓存/日志/旧更新包/卸载残留）、`review`（个人大素材/可外移/需确认）、`protected`（核心配置/运行态/系统）。\n"
        "4. `recommended_action`: `trash` | `move_external` | `command` | `keep`。\n"
        "   - 若为 `command`，必须从以下白名单选择 `safe_cmd_id`：`xcode_sim_unavailable` / `brew_cleanup` / `uv_cache_clean` / `pip_cache_purge` / `tm_thin_snapshots`。\n"
        "   - 若为 `move_external`，请在 `recommended_volume` 填最合适的空闲外接盘路径（如 `/Volumes/GPFS` 或 `/Volumes/SN580X`）。\n"
        "5. 只输出合法 JSON。"
    )

    final_usr_obj = {
        "volume": {
            "name": volume["name"],
            "total": volume["total_human"],
            "used": volume["used_human"],
            "avail": volume["avail_human"],
            "trash": volume["trash_human"],
            "other_volumes": [f"{v['path']} ({v['name']}, {v['fs_type']}, 剩 {v['avail_human']})" for v in volume["other_volumes"]],
        },
        "ledger_segments": [{k: s[k] for k in ("label", "human", "detail")} for s in ledger["segments"]],
        "root_cause_prescriptions": [{"title": p["title"], "detail": p["detail"]} for p in prescriptions],
        "items": compact_items,
        "probe_results": tool_results,
    }

    final_usr = (
        "请输出严格符合以下结构的 JSON：\n"
        "{\n"
        '  "headline": "25字内直击核心瓶颈的一句话结论",\n'
        '  "summary": "2-3句大白话总评：按实测列出容量构成、可处理候选和注意事项，不保证释放量",\n'
        '  "top_recommendations": ["优先行动1", "优先行动2", "优先行动3"],\n'
        '  "items": [\n'
        "    {\n"
        '      "id": "item_01",\n'
        '      "display_name": "通俗中文名(16字内)",\n'
        '      "tier": "safe|review|protected",\n'
        '      "category": "缓存日志|开发依赖|安装包与临时文件|个人大文件(可外移)|AI与Agent运行态|系统与应用核心",\n'
        '      "what_is_it": "一句大白话解释是什么",\n'
        '      "why_safe_or_not": "一句大白话解释为何可清/应外移/不能删",\n'
        '      "recommended_action": "trash|move_external|command|keep",\n'
        '      "safe_cmd_id": "",\n'
        '      "recommended_volume": "",\n'
        '      "sub_items": [\n'
        '        {"path": "探针返回的display_path", "display_name": "子项中文名", "tier": "safe|review|protected", "what": "说明", "action": "trash|move_external|keep"}\n'
        "      ]\n"
        "    }\n"
        "  ]\n"
        "}\n\n数据：\n"
        + json.dumps(final_usr_obj, ensure_ascii=False)
    )

    messages2 = [{"role": "system", "content": final_sys}, {"role": "user", "content": final_usr}]
    candidates = [model]
    for fb in ("gemini-3.5-flash-lite", "agy/gemini-4-hydrogen"):
        if fb not in candidates:
            candidates.append(fb)

    parsed: dict[str, Any] | None = None
    for idx, cand in enumerate(candidates):
        if idx > 0:
            emit_progress(stream_progress, "ai", 88, f"主模型响应超时，自动切换 {cand} 完成外科诊断…")
        content2, err2, meta2 = call_gemini_gateway(messages2, cand, want_json=True, timeout_sec=75)
        if content2:
            obj = extract_json_object(content2)
            if obj and isinstance(obj.get("items"), list):
                parsed = obj
                ai_meta.update(meta2)
                ai_meta["turns"] += 1
                ai_meta["mode"] = "gemini_agent_v3"
                break
            ai_meta["errors"].append(f"turn2({cand}): invalid JSON")
        else:
            ai_meta["errors"].append(f"turn2({cand}): {err2}")

    if parsed is None:
        emit_progress(stream_progress, "ai", 92, "尝试本机 agy CLI 兜底…")
        c_fb, e_fb = call_agy_cli_fallback(final_sys + "\n\n" + final_usr)
        if c_fb:
            obj = extract_json_object(c_fb)
            if obj and isinstance(obj.get("items"), list):
                parsed = obj
                ai_meta["turns"] += 1
                ai_meta["mode"] = "agy_cli_v3"
                ai_meta["model_used"] = "agy/gemini-4-hydrogen"
        elif e_fb:
            ai_meta["errors"].append(f"agy_cli: {e_fb}")

    if parsed is None:
        ai_meta["mode"] = "offline_rules"
        ai_meta["model_used"] = "local-rules-fallback"
        return build_fallback_diagnosis(volume, items, drill_path, verified_subpaths, prescriptions, safety_ctx), ai_meta, agent_trace

    merged = merge_and_clamp_v3(volume, items, parsed, verified_subpaths, safety_ctx, prescriptions)
    return merged, ai_meta, agent_trace


def _actions(row, safety, tier, target, *, child=False, has_children=False):
    p = row["path"]
    if (tier == "protected" or safety["hard_protected"] or safety["active_procs"]
            or row.get("partial") or has_children or p in NO_WHOLE_TRASH_ROOTS
            or p.startswith(("/System/", "/Library/", "/private/", "/tmp/", "/Applications/"))
            or path_is_same_or_inside(p, f"{HOME_STR}/.Trash")):
        return False, False
    can_offload = (bool(target) and tier == "review" and not row.get("shared_links")
                   and row["physical_bytes"] >= (300_000_000 if child else 500_000_000)
                   and not p.lower().endswith((".db", ".sqlite", ".sqlite3")))
    return True, can_offload


def _clamp_sub_items(
    parent_item: dict[str, Any],
    ai_subs: list[dict[str, Any]],
    verified_subpaths: dict[str, dict[str, Any]],
    safety_ctx: dict[str, Any],
    best_ext_vol: str,
) -> list[dict[str, Any]]:
    """Verify every AI-proposed surgical sub_item against real probed paths & apply safety clamp."""
    parent_abs = parent_item["path"]
    # Build lookup by both abs path and display_path for children belonging to this parent
    valid_children: dict[str, dict[str, Any]] = {}
    for abs_p, ch in verified_subpaths.items():
        if ch.get("parent_path") == parent_abs:
            valid_children[abs_p] = ch
            valid_children[ch["display_path"]] = ch

    if not valid_children or parent_item.get("partial"):
        return []

    out: list[dict[str, Any]] = []
    seen_abs: set[str] = set()

    def build_sub_record(ch: dict[str, Any], ai_s: dict[str, Any] | None) -> dict[str, Any]:
        abs_p = ch["path"]
        sub_safety = evaluate_safety(abs_p, safety_ctx)
        low_name = ch["name"].lower()
        sub_hint = ch.get("sub_hint", "unknown")

        raw_tier = str((ai_s or {}).get("tier") or "").lower().strip()
        if raw_tier not in ("safe", "review", "protected"):
            if sub_hint == "app_sub_cache":
                raw_tier = "safe"
            elif sub_hint == "user_state_or_profile":
                raw_tier = "protected"
            else:
                raw_tier = "review"

        raw_act = str((ai_s or {}).get("action") or "").lower().strip()
        if raw_act not in ("trash", "move_external", "keep"):
            raw_act = "trash" if raw_tier == "safe" else ("move_external" if ch["physical_bytes"] >= 1_000_000_000 and raw_tier == "review" else "keep")

        # Surgical Safety Clamp for child nodes
        if sub_safety["hard_protected"] or sub_hint == "user_state_or_profile" or ch.get("partial"):
            raw_tier = "protected"
            raw_act = "keep"
        elif raw_tier == "safe":
            # Only verified sub-cache folder names or safe prefixes may stay green
            if low_name not in SAFE_SURGICAL_SUBNAMES and not _known_cache(abs_p):
                raw_tier = "review"

        if (ch.get("shared_links") or sub_safety["active_procs"]) and raw_tier == "safe":
            raw_tier = "review"
        can_trash, can_offload = _actions(ch, sub_safety, raw_tier, best_ext_vol, child=True)
        if (raw_act == "trash" and not can_trash) or (raw_act == "move_external" and not can_offload):
            raw_act = "keep"

        return {
            "path": abs_p,
            "identity": ch.get("identity"),
            "partial": ch.get("partial", False),
            "display_path": ch["display_path"],
            "name": ch["name"],
            "display_name": str((ai_s or {}).get("display_name") or ch["name"]).strip()[:28],
            "is_dir": ch.get("is_dir", True),
            "physical_bytes": ch["physical_bytes"],
            "size_human": ch["size_human"],
            "file_count": ch.get("file_count", 0),
            "newest_age_days": ch.get("newest_age_days", 0),
            "tier": raw_tier,
            "what": str((ai_s or {}).get("what") or f"{ch['name']} ({ch['size_human']})").strip(),
            "action": raw_act,
            "can_trash": can_trash,
            "can_offload": can_offload,
            "recommended_volume": best_ext_vol if can_offload else "",
            "safety": sub_safety,
        }

    for ai_s in ai_subs or []:
        if not isinstance(ai_s, dict):
            continue
        req_p = str(ai_s.get("path") or "").strip()
        ch = valid_children.get(req_p) or valid_children.get(os.path.abspath(os.path.expanduser(req_p)))
        if not ch or ch["path"] in seen_abs:
            continue
        seen_abs.add(ch["path"])
        out.append(build_sub_record(ch, ai_s))

    # Also ensure any verified safe sub-cache child (e.g. Cache.noindex, GoogleUpdater) is surfaced!
    for ch in sorted(
        {c["path"]: c for c in valid_children.values()}.values(),
        key=lambda x: x["physical_bytes"],
        reverse=True,
    ):
        if len(out) >= 5:
            break
        if ch["path"] in seen_abs:
            continue
        if ch.get("sub_hint") == "app_sub_cache" or len(out) < 3:
            seen_abs.add(ch["path"])
            out.append(build_sub_record(ch, None))

    out.sort(key=lambda x: ({"safe": 0, "review": 1, "protected": 2}.get(x["tier"], 2), -x["physical_bytes"]))
    return out[:5]


def merge_and_clamp_v3(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    ai_json: dict[str, Any],
    verified_subpaths: dict[str, dict[str, Any]],
    safety_ctx: dict[str, Any],
    prescriptions: list[dict[str, Any]],
) -> dict[str, Any]:
    ext_vols = volume.get("other_volumes") or []
    valid_ext_paths = {v["path"] for v in ext_vols}
    best_ext = ext_vols[0]["path"] if ext_vols else ""

    ai_by_id: dict[str, dict[str, Any]] = {}
    for entry in ai_json.get("items") or []:
        if isinstance(entry, dict) and entry.get("id"):
            ai_by_id[str(entry["id"])] = entry

    def strip_ids(s: str) -> str:
        return re.sub(r"\s*[（(][^）)]*item_\d+[^）)]*[）)]", "", s).strip()

    merged: list[dict[str, Any]] = []
    for it in items:
        fallback = heuristic_hint(it, ext_vols)
        ai_it = ai_by_id.get(it["id"], {})

        tier = str(ai_it.get("tier") or fallback["tier"]).lower().strip()
        if tier not in ("safe", "review", "protected"):
            tier = fallback["tier"]

        action = str(ai_it.get("recommended_action") or fallback["recommended_action"]).lower().strip()
        if action not in ("trash", "command", "move_external", "keep"):
            action = fallback["recommended_action"]

        safe_cmd_id = str(ai_it.get("safe_cmd_id") or fallback.get("safe_cmd_id") or "").strip()
        if safe_cmd_id != fallback.get("safe_cmd_id") or safe_cmd_id not in SAFE_COMMANDS:
            safe_cmd_id = ""
        cmd_display = SAFE_COMMANDS[safe_cmd_id]["display"] if safe_cmd_id else ""

        rec_vol = str(ai_it.get("recommended_volume") or fallback.get("recommended_volume") or "").strip()
        if rec_vol not in valid_ext_paths:
            rec_vol = best_ext if action == "move_external" else ""

        display_name = strip_ids(str(ai_it.get("display_name") or fallback["display_name"]))[:36]
        category = str(ai_it.get("category") or fallback["category"]).strip()[:20]
        what_is_it = strip_ids(str(ai_it.get("what_is_it") or fallback["what_is_it"]))
        why_safe = strip_ids(str(ai_it.get("why_safe_or_not") or fallback["why_safe_or_not"]))

        safety = it["safety"]
        clamped = False
        p_str = it["path"]

        if safety["hard_protected"]:
            if tier != "protected" or action != "keep":
                clamped = True
            tier = "protected"
            action = "keep"
            safe_cmd_id = ""
            cmd_display = ""
            rec_vol = ""
            if safety["hard_reason"] and safety["hard_reason"] not in why_safe:
                why_safe = f"【护栏已锁定】{safety['hard_reason']}。" + why_safe
        elif tier == "safe":
            is_known_safe = _known_cache(p_str)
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
                    rec_vol = best_ext

        sub_items = _clamp_sub_items(
            it,
            ai_it.get("sub_items") if isinstance(ai_it.get("sub_items"), list) else [],
            verified_subpaths,
            safety_ctx,
            best_ext,
        )

        if it.get("partial"):
            tier, action, clamped = "protected", "keep", True
            why_safe = "未完整读取该项目，仅显示已测部分。请重新扫描后再处理。"
        elif tier == "safe" and (safety["active_procs"] or it.get("shared_links") or
                                 p_str in NO_WHOLE_TRASH_ROOTS):
            tier, action, clamped = "review", "keep", True
            why_safe = "该项正在使用、包含共享硬链接或需要逐项确认，不计入可清缓存。"
        can_trash, can_offload = _actions(it, safety, tier, best_ext, has_children=bool(sub_items))
        if action != "command" or tier == "protected" or safety["active_procs"] or it.get("shared_links") or sub_items:
            safe_cmd_id = cmd_display = ""
        if ((action == "command" and not safe_cmd_id) or (action == "trash" and not can_trash)
                or (action == "move_external" and not can_offload)):
            action, clamped = "keep", True
        if action == "command":
            can_trash = can_offload = False
        rec_vol = (rec_vol or best_ext) if can_offload else ""

        merged.append(
            {
                **it,
                "display_name": display_name,
                "tier": tier,
                "category": category,
                "what_is_it": what_is_it,
                "why_safe_or_not": why_safe,
                "recommended_action": action,
                "safe_cmd_id": safe_cmd_id,
                "action_command": cmd_display,
                "recommended_volume": rec_vol,
                "can_trash": can_trash,
                "can_offload": can_offload,
                "safety_clamped": clamped,
                "sub_items": sub_items,
            }
        )

    proposed = ai_json.get("top_recommendations")
    recs = [strip_ids(x) for x in proposed if isinstance(x, str) and x.strip()][:4] if isinstance(proposed, list) else []
    return finalize_summary(
        volume,
        merged,
        headline=strip_ids(str(ai_json.get("headline") or "")),
        summary=strip_ids(str(ai_json.get("summary") or "")),
        top_recs=recs,
        prescriptions=prescriptions,
    )


def build_fallback_diagnosis(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    drill_path: str | None,
    verified_subpaths: dict[str, dict[str, Any]],
    prescriptions: list[dict[str, Any]],
    safety_ctx: dict[str, Any] | None = None,
) -> dict[str, Any]:
    local = {
        "headline": f"{tilde_path(drill_path) if drill_path else volume['name']} 本地占用概览",
        "summary": "文件占用按已分配的磁盘块估算。快照、硬链接和 APFS 共享块会影响实际释放量。",
    }
    return merge_and_clamp_v3(volume, items, local, verified_subpaths if safety_ctx else {}, safety_ctx or {}, prescriptions)


def finalize_summary(
    volume: dict[str, Any],
    items: list[dict[str, Any]],
    headline: str,
    summary: str,
    top_recs: list[str],
    prescriptions: list[dict[str, Any]],
) -> dict[str, Any]:
    tier_order = {"safe": 0, "review": 1, "protected": 2}
    items.sort(key=lambda x: (tier_order.get(x["tier"], 2), -x["physical_bytes"]))

    totals = {"safe": 0, "review": 0, "protected": 0}
    counts = {"safe": 0, "review": 0, "protected": 0}
    sub_safe_extra = 0
    for it in items:
        t = it["tier"]
        totals[t] = totals.get(t, 0) + it["physical_bytes"]
        counts[t] = counts.get(t, 0) + 1
        if t != "safe":
            for sub in it.get("sub_items") or []:
                if sub.get("tier") == "safe":
                    sub_safe_extra += sub.get("physical_bytes", 0)

    if not headline:
        headline = f"缓存候选 {fmt_bytes(totals['safe'])}，另有 {fmt_bytes(totals['review'])} 可外移或确认"
    if not top_recs:
        for it in items:
            if it["tier"] == "safe" and it["can_trash"] and len(top_recs) < 2:
                top_recs.append(f"核对缓存「{it['display_name']}」，占用 {it['size_human']}")
            elif it["can_offload"] and len(top_recs) < 3:
                top_recs.append(f"将「{it['display_name']}」（{it['size_human']}）搬移至外接盘")

    return {
        "headline": headline,
        "summary": summary,
        "top_recommendations": top_recs,
        "prescriptions": prescriptions,
        "stats": {
            "safe_bytes": totals["safe"],
            "safe_human": fmt_bytes(totals["safe"]),
            "safe_count": counts["safe"],
            "surgical_sub_safe_bytes": sub_safe_extra,
            "surgical_sub_safe_human": fmt_bytes(sub_safe_extra),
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


# ---------------------------------------------------------------------------
# Main Orchestrator
# ---------------------------------------------------------------------------
def run_scan(
    volume_path: str,
    model: str,
    drill_path: str | None = None,
    limit: int = 28,
    min_mb: float = 150.0,
    stream_progress: bool = False,
) -> dict[str, Any]:
    t0 = time.monotonic()
    if not 1 <= limit <= 500 or not math.isfinite(min_mb) or min_mb < 0 or min_mb > 1e12:
        raise ValueError("limit 须为 1–500，min-mb 须为有限非负数（上限 10¹²）")
    volume_path = os.path.abspath(os.path.expanduser(volume_path))
    if not os.path.isdir(volume_path):
        raise ValueError("扫描卷路径必须是目录")
    if drill_path:
        drill_path = os.path.abspath(os.path.expanduser(drill_path))
        allowed = {os.stat(volume_path).st_dev}
        if volume_path == "/" and os.path.isdir("/System/Volumes/Data"):
            allowed.add(os.stat("/System/Volumes/Data").st_dev)
        if (not path_is_same_or_inside(os.path.realpath(drill_path), os.path.realpath(volume_path))
                or os.stat(drill_path).st_dev not in allowed):
            raise ValueError("深入扫描路径不在所选卷内")
    emit_progress(stream_progress, "init", 5, "正在读取磁盘容量、快照与挂载信息…")
    volume = get_volume_overview(volume_path)
    emit_progress(stream_progress, "discover", 12, "正在定位磁盘目录树…")
    discovery_errors: list[str] = []
    candidates, allowed_devs = collect_root_candidates(volume_path, drill_path, discovery_errors)

    def progress(done, count):
        emit_progress(stream_progress, "scan", 18 + int(40 * done / max(1, count)),
                      f"正在统计文件占用 ({done}/{count})…")

    threshold = min(min_mb, 10) if drill_path else min_mb
    selected, coverage, unreadable = inventory(
        candidates, allowed_devs, time.monotonic() + 18, limit, int(threshold * 1_000_000), progress)
    coverage["discovery_errors"] = len(discovery_errors)
    coverage["partial"] |= bool(discovery_errors)
    unreadable = (discovery_errors + [tilde_path(p) for p in unreadable])[:12]
    all_measured_bytes = coverage["measured_bytes"]
    long_tail_count = coverage["nonempty"] - len(selected)
    if volume_path == "/" and not drill_path:
        volume["trash_bytes"] = coverage["trash_bytes"]
        volume["trash_human"] = fmt_bytes(volume["trash_bytes"])
    emit_progress(stream_progress, "safety", 60, "正在核对启动项、软链与运行进程…")
    safety_ctx = collect_safety_context()
    safety_ctx["subtrees"] = {r["path"]: r for r in selected if r.get("is_dir")}

    prepared: list[dict[str, Any]] = []
    for idx, m in enumerate(selected, 1):
        safety = evaluate_safety(m["path"], safety_ctx)
        prepared.append(
            {
                "id": f"item_{idx:02d}",
                "path": m["path"],
                "display_path": tilde_path(m["path"]),
                "is_dir": m.get("is_dir", True),
                "identity": m["identity"],
                "partial": bool(m.get("errors") or m.get("truncated") or m.get("skipped_mounts")),
                "shared_links": m.get("shared_links", 0),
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

    # Run deterministic Root-Cause Doctor (AE cache, screencapture, Trash, snapshots, Chrome clones)
    prescriptions = run_root_cause_doctor(volume, prepared) if not drill_path else []

    scan_ms = int((time.monotonic() - t0) * 1000)
    # Publish the local inventory before any optional network requests.
    prelim_diag = build_fallback_diagnosis(volume, prepared, drill_path, {}, prescriptions)
    prelim_ledger = build_closed_ledger(volume, prelim_diag["items"], all_measured_bytes, long_tail_count, coverage["errors"] + len(discovery_errors))
    emit_event(
        stream_progress,
        {
            "event": "preliminary",
            "data": {
                "schema_version": 3,
                "volume": volume,
                "ledger": prelim_ledger,
                "scan_ms": scan_ms,
                "coverage": coverage,
                **prelim_diag,
            },
        },
    )

    if model == "rules-only" or not prepared:
        diagnosis, final_ledger, agent_trace = prelim_diag, prelim_ledger, []
        ai_meta = {"requested_model": model, "mode": "rules_only", "model_used": "local-rules",
                   "turns": 0, "tools_called": 0, "errors": []}
    else:
        diagnosis, ai_meta, agent_trace = run_agentic_diagnosis(
            volume, prepared, prelim_ledger, prescriptions, safety_ctx, model, drill_path, stream_progress)
        final_ledger = build_closed_ledger(volume, diagnosis["items"], all_measured_bytes,
                                           long_tail_count, coverage["errors"] + len(discovery_errors))

    result = {
        "schema_version": 3,
        "generated_at": dt.datetime.now(BEIJING).isoformat(timespec="seconds"),
        "volume": volume,
        "ledger": final_ledger,
        "drill_path": os.path.abspath(os.path.expanduser(drill_path)) if drill_path else None,
        "scan_ms": scan_ms,
        "total_ms": int((time.monotonic() - t0) * 1000),
        "candidates_scanned": coverage["completed"],
        "coverage": coverage,
        "long_tail_count": long_tail_count,
        "unreadable_sample": unreadable[:12],
        "ai": ai_meta,
        "agent_trace": agent_trace,
        **diagnosis,
    }

    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        slug = hashlib.sha1((drill_path or volume["path"]).encode("utf-8")).hexdigest()[:10]
        cache_file = CACHE_DIR / f"last_scan_{slug}.json"
        encoded = json_bytes(result)
        atomic_write(cache_file, encoded)
        latest_file = CACHE_DIR / "last_scan_latest.json"
        atomic_write(latest_file, encoded)
        result["cache_path"] = str(cache_file)
    except (OSError, ValueError, TypeError) as exc:
        result["cache_error"] = str(exc)

    emit_progress(stream_progress, "done", 100, "部分目录未完成，请查看覆盖情况" if coverage["partial"] else "扫描完成")
    return result


# ---------------------------------------------------------------------------
# Follow-up Q&A & Markdown Export
# ---------------------------------------------------------------------------
def read_snapshot(scan_file):
    if scan_file == "-":
        result = json.load(sys.stdin)
    else:
        path = Path(scan_file) if scan_file else CACHE_DIR / "last_scan_latest.json"
        result = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(result, dict) or not isinstance(result.get("items"), list) or not isinstance(result.get("volume"), dict):
        raise ValueError("扫描记录无效，请重新扫描")
    return result


def run_ask(question: str, scan_file: str | None, model: str) -> dict[str, Any]:
    if model == "rules-only":
        return {"ok": False, "error": "本地模式不联网，使用在线问答前请先选择模型。"}
    data = read_snapshot(scan_file)

    brief_items = [
        {
            "name": it["display_name"],
            "path": it["display_path"],
            "size": it["size_human"],
            "tier": it["tier"],
            "what": it["what_is_it"],
            "why": it["why_safe_or_not"],
            "sub_items": [
                {"name": s["display_name"], "path": s["display_path"], "size": s["size_human"], "tier": s["tier"]}
                for s in it.get("sub_items") or []
            ],
        }
        for it in data.get("items", [])
    ]

    sys_prompt = (
        "你是 MacPulse v3.0 AI 磁盘优化顾问。请结合 磁盘账本和未归因空间、Agent 黑盒拆解子项与根因处方，"
        "用极简通俗的中文直接回答用户追问。严禁建议删除任何 protected 路径。"
    )
    usr_prompt = (
        f"磁盘账本：{json.dumps((data.get('ledger') or {}).get('segments', []), ensure_ascii=False)}\n"
        f"根因处方：{json.dumps(data.get('prescriptions', []), ensure_ascii=False)}\n"
        f"外接盘：{[v['name'] + ' 剩 ' + v['avail_human'] for v in data['volume'].get('other_volumes', [])]}\n"
        f"明细：{json.dumps(brief_items, ensure_ascii=False)}\n\n"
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


def render_markdown(data: dict[str, Any]) -> str:
    vol = data["volume"]
    st = data["stats"]
    ledger = data.get("ledger") or {}
    coverage = data.get("coverage") or {}
    status = "部分完成" if coverage.get("partial") else "已完成候选统计"
    coverage_note = (f"{status}，完成 {coverage.get('completed', 0)}/{coverage.get('candidates', 0)} 个候选，"
                     f"超时截断 {coverage.get('truncated', 0)} 个，未开始 {coverage.get('not_started', 0)} 个，"
                     f"读取异常 {coverage.get('errors', 0) + coverage.get('discovery_errors', 0)} 次") if coverage else "旧报告未记录覆盖情况"
    lines = [
        f"# MacPulse 磁盘报告 — {vol['name']}",
        "",
        f"- 扫描于 {data['generated_at']}",
        f"- 磁盘总容量 `{vol['total_human']}`，已用 `{vol['used_human']}`（`{vol['used_pct']}%`），剩余 `{vol['avail_human']}`",
        f"- 分析模式 `{data['ai'].get('model_used', 'unknown')}`（{data['ai'].get('turns', 0)} 轮推理 · 调用 {data['ai'].get('tools_called', 0)} 次只读探针 · 总耗时 `{data['total_ms'] / 1000:.1f}s`）",
        "",
        f"## {data['headline']}",
        "",
        data["summary"],
        "",
        "## 磁盘占用估算",
        "",
        f"- {coverage_note}",
        f"- 未归因 {ledger.get('unattributed_human', '未知')}，超出容量的文件估算 {ledger.get('overlap_human', '未知')}。文件占用不代表可回收空间。",
        "",
        "| 构成项 | 体积 | 占比 | 说明 |",
        "| :--- | ---: | ---: | :--- |",
    ]
    for seg in ledger.get("segments") or []:
        lines.append(f"| {seg['label']} | **{seg['human']}** | {seg['pct']}% | {seg['detail']} |")
    lines.append("")

    if data.get("prescriptions"):
        lines.append("## 治本处方（防止反复爆盘）")
        for pr in data["prescriptions"]:
            lines.append(f"- **{pr['title']}**：{pr['detail']}")
        lines.append("")

    if data.get("agent_trace"):
        lines.append("## Agent 自主侦察轨迹")
        for tr in data["agent_trace"]:
            if tr.get("kind") == "thought":
                lines.append(f"- 🧠 思考：{tr['message']}")
            else:
                lines.append(f"- 🔍 `{tr.get('tool')}({tr.get('target')})` → {tr.get('finding')}")
        lines.append("")

    for tier_key, tier_title in [
        ("safe", "🟢 缓存候选"),
        ("review", "🟡 建议确认 / 可搬外接盘"),
        ("protected", "🔴 保护禁删（含外科子项解剖）"),
    ]:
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
                lines.append(f"- **官方命令**：`{it['action_command']}`")
            if it.get("sub_items"):
                lines.append("- **Agent 外科拆解子项**：")
                for s in it["sub_items"]:
                    lines.append(f"  - `[{s['tier']}]` **{s['display_name']}** (`{s['size_human']}`) — `{s['display_path']}`：{s['what']}")
            lines.append("")

    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="MacPulse v3.0 Agentic Disk Optimizer")
    sub = parser.add_subparsers(dest="command")

    p_scan = sub.add_parser("scan")
    p_scan.add_argument("--volume", default="/")
    p_scan.add_argument("--drill", default=None)
    p_scan.add_argument("--model", default=DEFAULT_MODEL)
    p_scan.add_argument("--limit", type=int, default=28)
    p_scan.add_argument("--min-mb", type=float, default=150.0)
    p_scan.add_argument("--stream-progress", action="store_true")
    p_scan.add_argument("--out", default=None)
    p_scan.add_argument("--md-out", default=None)

    p_ask = sub.add_parser("ask")
    p_ask.add_argument("--question", required=True)
    p_ask.add_argument("--scan-file", default=None)
    p_ask.add_argument("--model", default=DEFAULT_MODEL)

    p_rep = sub.add_parser("report")
    p_rep.add_argument("--scan-file", default=None)
    p_rep.add_argument("--md-out", required=True)

    args = parser.parse_args()
    cmd = args.command or "scan"

    if cmd == "ask":
        res = run_ask(args.question, args.scan_file, args.model)
        sys.stdout.write(json.dumps(res, ensure_ascii=False) + "\n")
        return 0 if res.get("ok") else 1

    if cmd == "report":
        data = read_snapshot(args.scan_file)
        atomic_write(Path(args.md_out), render_markdown(data).encode("utf-8"))
        sys.stdout.write(json.dumps({"ok": True, "path": args.md_out}, ensure_ascii=False) + "\n")
        return 0

    res = run_scan(
        volume_path=getattr(args, "volume", "/"),
        model=getattr(args, "model", DEFAULT_MODEL),
        drill_path=getattr(args, "drill", None),
        limit=getattr(args, "limit", 28),
        min_mb=getattr(args, "min_mb", 150.0),
        stream_progress=getattr(args, "stream_progress", False),
    )

    if getattr(args, "out", None):
        atomic_write(Path(args.out), json_bytes(res))
    if getattr(args, "md_out", None):
        atomic_write(Path(args.md_out), render_markdown(res).encode("utf-8"))

    if getattr(args, "stream_progress", False):
        emit_event(True, {"event": "result", "data": res})
    else:
        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=2) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print(f"MacPulse: {exc}", file=sys.stderr)
        raise SystemExit(1)
