#!/usr/bin/env python3
"""
MacPulse v3.0 — Controlled Read-Only Agent Investigation Toolkit & Root-Cause Doctor.

Provides the 5 strictly read-only probe tools invoked autonomously by the Gemini
Investigation Agent loop:
  1. inspect_subtree(path, top_k=8)
  2. probe_artifact(path)
  3. check_active_locks(path)
  4. read_app_config(target)
  5. get_mounted_volumes()

Plus a deterministic Root-Cause Doctor that inspects AE Disk Cache prefs,
macOS screencapture location, APFS local snapshots, and Chrome CoW clones.
"""

from __future__ import annotations

from contextlib import closing
import os
import re
import sqlite3
import stat
import subprocess
import time
from collections import defaultdict
from pathlib import Path
from typing import Any

from scan_tree import measure, PROBE_LIMIT
from apfs_ledger import fmt_bytes, list_local_snapshots

HOME = Path.home()
HOME_STR = str(HOME)


def tilde_path(p: str) -> str:
    if p == HOME_STR:
        return "~"
    if p.startswith(HOME_STR + "/"):
        return "~" + p[len(HOME_STR) :]
    return p


def _expand_user_safe(path: str) -> str:
    return os.path.abspath(os.path.expanduser(path))


def subtree_result(snapshot: dict[str, Any], top_k: int) -> dict[str, Any]:
    """Translate a scan-local rollup into the same format as a standalone probe."""
    children = []
    target = snapshot["path"]
    partial = bool(snapshot.get("truncated") or snapshot.get("errors") or snapshot.get("skipped_mounts"))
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

        children.append({**ch, "display_path": tilde_path(ch["path"]), "sub_hint": sub_hint,
                         "partial": partial, "shared_links": snapshot.get("shared_links", 0)})
    return {"ok": True, "path": target, "display_path": tilde_path(target),
            "total_children_found": snapshot["_hits"], "children": children, "partial": partial}


def tool_inspect_subtree(path: str, top_k: int = 8, min_mb: float = 20.0) -> dict[str, Any]:
    target = _expand_user_safe(path)
    try:
        limit = min(PROBE_LIMIT, max(1, int(top_k)))
        snapshot = measure(target, set(), time.monotonic() + 3.5, int(min_mb * 1_000_000), limit)
        if not snapshot["is_dir"]:
            return {"ok": False, "path": tilde_path(target), "error": "not a directory"}
        return subtree_result(snapshot, limit)
    except OSError as exc:
        return {"ok": False, "path": tilde_path(target), "error": str(exc)}


# ---------------------------------------------------------------------------
# Tool 2: probe_artifact(path)
# ---------------------------------------------------------------------------
def tool_probe_artifact(path: str) -> dict[str, Any]:
    target = _expand_user_safe(path)
    if not os.path.exists(target):
        return {"ok": False, "path": tilde_path(target), "error": "not found"}

    # SQLite freelist & WAL probe (strictly read-only)
    if os.path.isfile(target) and target.lower().endswith((".sqlite", ".sqlite3", ".db")):
        try:
            with closing(sqlite3.connect(Path(target).as_uri() + "?mode=ro", uri=True, timeout=1.5)) as con:
                pc = con.execute("PRAGMA page_count").fetchone()[0]
                fc = con.execute("PRAGMA freelist_count").fetchone()[0]
                ps = con.execute("PRAGMA page_size").fetchone()[0]
                jm = con.execute("PRAGMA journal_mode").fetchone()[0]
            total_b = pc * ps
            free_b = fc * ps
            wal_path = target + "-wal"
            wal_b = os.path.getsize(wal_path) if os.path.exists(wal_path) else 0
            return {
                "ok": True,
                "kind": "sqlite",
                "display_path": tilde_path(target),
                "total_human": fmt_bytes(total_b),
                "reclaimable_freelist_bytes": free_b,
                "reclaimable_freelist_human": fmt_bytes(free_b),
                "reclaimable_pct": round(fc * 100.0 / max(1, pc), 1),
                "wal_human": fmt_bytes(wal_b),
                "journal_mode": jm,
                "vacuum_worthwhile": free_b >= 200_000_000 and (fc / max(1, pc)) >= 0.15,
            }
        except Exception as e:
            return {"ok": True, "kind": "sqlite_locked_or_encrypted", "error": str(e)}

    # Directory artifact signature probe (Sparkle DMGs, .aecache, .incomplete, video builds, Electron caches)
    if os.path.isdir(target):
        sigs: dict[str, int] = defaultdict(int)
        samples: list[str] = []
        deadline = time.monotonic() + 2.0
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
            "notable_samples": samples,
        }

    st = os.lstat(target)
    return {
        "ok": True,
        "kind": "file",
        "display_path": tilde_path(target),
        "size_human": fmt_bytes(st.st_blocks * 512),
        "ext": os.path.splitext(target)[1].lower(),
    }


# ---------------------------------------------------------------------------
# Tool 3: check_active_locks(path)
# ---------------------------------------------------------------------------
def tool_check_active_locks(path: str, safety_ctx: dict[str, Any] | None = None) -> dict[str, Any]:
    target = _expand_user_safe(path)
    open_procs: list[str] = []
    # Quick non-blocking lsof only for files or small targeted paths (timeout 2s)
    try:
        cmd = ["/usr/sbin/lsof", "-F", "cn", "--", target] if os.path.isfile(target) else ["/usr/sbin/lsof", "+d", target, "-F", "c"]
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=2.0)
        if p.returncode == 0:
            for line in p.stdout.splitlines():
                if line.startswith("c"):
                    name = line[1:].strip()
                    if name and name not in open_procs:
                        open_procs.append(name)
                        if len(open_procs) >= 6:
                            break
    except Exception:
        pass

    launchd_refs: list[str] = []
    if safety_ctx:
        for lp, labels in safety_ctx.get("launchd_paths", {}).items():
            if len(lp) <= len(HOME_STR) + 2 or lp in (HOME_STR, "/Users", "/Library", "/Applications"):
                continue
            if lp == target or lp.startswith(target + "/") or target.startswith(lp + "/"):
                for lb in labels:
                    if lb not in launchd_refs:
                        launchd_refs.append(lb)

    return {
        "ok": True,
        "display_path": tilde_path(target),
        "open_file_processes": open_procs,
        "launchd_refs": launchd_refs[:5],
        "is_actively_held": len(open_procs) > 0 or len(launchd_refs) > 0,
    }


# ---------------------------------------------------------------------------
# Tool 4: read_app_config(target) & Deterministic Root-Cause Doctor
# ---------------------------------------------------------------------------
def inspect_ae_disk_cache_config() -> dict[str, Any]:
    ae_root = HOME / "Library/Preferences/Adobe/After Effects"
    info: dict[str, Any] = {"installed": ae_root.is_dir(), "versions": []}
    if not ae_root.is_dir():
        return info

    for ver_dir in sorted(ae_root.iterdir(), reverse=True):
        if not ver_dir.is_dir():
            continue
        pref_files = list(ver_dir.glob("*设置*.txt")) + list(ver_dir.glob("*Prefs*.txt"))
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
                m_max = re.search(r'"Max Disk Cache Size"\s*=\s*"([^"]+)"', sec)
                folder = m_folder.group(1) if m_folder else ""
                if folder:
                    info["versions"].append(
                        {
                            "version": ver_dir.name,
                            "prefs_file": str(pf),
                            "enabled": (m_enabled.group(1) == "1") if m_enabled else True,
                            "disk_cache_folder": folder,
                            "on_system_drive": folder.startswith("/Users/") or folder.startswith("~/"),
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
    try:
        base = Path("/private/var/folders")
        for p in base.glob("*/*/X/com.google.Chrome.code_sign_clone"):
            if p.is_dir():
                return sum(1 for _ in p.iterdir())
    except Exception:
        pass
    return 0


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
                "detail": f"检测到配置路径为 {tilde_path(cur_folder)}，而外接盘 {ae_cache_vol['name']} 还剩 {ae_cache_vol['avail_human']}。只删缓存明天渲染还会写满，建议直接改指外接盘。",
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
        prescriptions.append(
            {
                "id": "fix_empty_trash",
                "severity": "medium",
                "title": f"注意：废纸篓中仍占着 {fmt_bytes(trash_b)} 物理空间未释放",
                "detail": "移入废纸篓只是改名移动，不会增加可用空间。清空前请检查是否仍需还原。快照或共享块可能影响实际释放量。",
                "action_type": "open_trash",
                "fix_id": "open_trash",
                "target_volume": "/",
                "target_label": "打开废纸篓检查",
                "estimated_save_bytes": trash_b,
                "estimated_save_human": fmt_bytes(trash_b),
            }
        )

    # 4. APFS local snapshots
    snaps = volume.get("local_snapshots") or []
    if len(snaps) >= 2 and volume.get("used_pct", 0) >= 75:
        prescriptions.append(
            {
                "id": "fix_tm_snapshots",
                "severity": "low",
                "title": f"APFS 本地快照瘦身（当前存在 {len(snaps)} 个快照）",
                "detail": "清理完大文件后如果可用空间没有立刻上涨，通常是本地时间机器快照锁住了旧块，可执行官方 tmutil 安全瘦身。",
                "action_type": "run_cmd",
                "fix_id": "tm_thin_snapshots",
                "target_volume": "/",
                "target_label": "安全瘦身快照",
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

    return prescriptions
