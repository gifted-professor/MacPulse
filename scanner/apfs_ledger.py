#!/usr/bin/env python3
"""Read measured capacity and show unmatched or overlapping file estimates."""

from __future__ import annotations

import os
import plistlib
import re
import subprocess
from pathlib import Path
from typing import Any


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


def _parse_mount_fs_types() -> dict[str, str]:
    """Map mount point -> filesystem type (apfs, exfat, msdos, smbfs, etc.)."""
    out: dict[str, str] = {}
    try:
        p = subprocess.run(["/sbin/mount"], capture_output=True, text=True, timeout=3)
        if p.returncode == 0:
            for line in p.stdout.splitlines():
                m = re.match(r"^.+?\s+on\s+(.+?)\s+\(([^,)]+)", line)
                if m:
                    out[m.group(1)] = m.group(2).lower()
    except Exception:
        pass
    return out


def _get_apfs_container_for_root() -> dict[str, Any] | None:
    """Inspect the APFS container hosting /System/Volumes/Data (e.g., disk3)."""
    try:
        # Resolve Data device first via df
        dfp = subprocess.run(["/bin/df", "/System/Volumes/Data"], capture_output=True, text=True, timeout=3)
        dev_slice = ""
        if dfp.returncode == 0:
            lines = dfp.stdout.strip().splitlines()
            if len(lines) >= 2:
                dev_slice = lines[1].split()[0]  # e.g. /dev/disk3s5
        container_ref = ""
        m = re.match(r"^/dev/(disk\d+)s\d+$", dev_slice)
        if m:
            container_ref = m.group(1)

        cmd = ["/usr/sbin/diskutil", "apfs", "list", "-plist"]
        if container_ref:
            cmd.append(container_ref)
        p = subprocess.run(cmd, capture_output=True, timeout=5)
        if p.returncode != 0 or not p.stdout:
            return None
        pl = plistlib.loads(p.stdout)
        containers = pl.get("Containers") or []
        # An external boot clone can also have a Data role. Require the
        # actual mount point or the slice returned for the running system.
        matches = [(c, v) for c in containers for v in (c.get("Volumes") or [])
                   if v.get("MountPoint") == "/System/Volumes/Data" or
                   (dev_slice and v.get("DeviceIdentifier") == os.path.basename(dev_slice))]
        if len(matches) != 1:
            return None
        target_c, target_data = matches[0]
        if target_c.get("CapacityCeiling") is None or target_c.get("CapacityFree") is None:
            return None
        ceiling = int(target_c.get("CapacityCeiling") or 0)
        free = int(target_c.get("CapacityFree") or 0)
        if not 0 <= free <= ceiling or not ceiling:
            return None
        container_used = ceiling - free

        sibling_vols: list[dict[str, Any]] = []
        data_consumed = 0
        system_vm_bytes = 0
        for v in target_c.get("Volumes") or []:
            roles = list(v.get("Roles") or [])
            used = int(v.get("CapacityInUse") or v.get("CapacityConsumed") or 0)
            name = str(v.get("Name") or v.get("DeviceIdentifier") or "Volume")
            is_data = v is target_data
            if is_data:
                data_consumed = used
            else:
                system_vm_bytes += used
            sibling_vols.append(
                {
                    "device": str(v.get("DeviceIdentifier") or ""),
                    "name": name,
                    "roles": roles,
                    "used_bytes": used,
                    "used_human": fmt_bytes(used),
                    "is_data": is_data,
                }
            )

        return {
            "container_ref": str(target_c.get("ContainerReference") or container_ref),
            "ceiling_bytes": ceiling,
            "free_bytes": free,
            "container_used_bytes": container_used,
            "data_consumed_bytes": data_consumed,
            "system_vm_bytes": system_vm_bytes,
            "volumes": sibling_vols,
        }
    except Exception:
        return None


def list_local_snapshots(mount_point: str = "/") -> list[str]:
    if mount_point != "/":
        return []
    snaps: list[str] = []
    try:
        p = subprocess.run(["/usr/bin/tmutil", "listlocalsnapshots", "/"], capture_output=True, text=True, timeout=4)
        if p.returncode == 0:
            for line in p.stdout.splitlines():
                s = line.strip()
                if s.startswith("com.apple."):
                    snaps.append(s)
    except Exception:
        pass
    return snaps


def get_mounted_external_volumes(exclude_path: str = "") -> list[dict[str, Any]]:
    fs_map = _parse_mount_fs_types()
    excl = os.path.abspath(exclude_path) if exclude_path else ""
    vols: list[dict[str, Any]] = []
    vol_root = Path("/Volumes")
    if not vol_root.exists():
        return vols
    for ep, fs_type in sorted(fs_map.items()):
        entry = Path(ep)
        if entry.parent != vol_root or fs_type not in ("apfs", "hfs", "exfat", "msdos"):
            continue
        if entry.is_symlink() or not entry.is_dir():
            continue
        if entry.name in ("Recovery", "Preboot", "VM", "Update"):
            continue
        ep = str(entry)
        if os.path.abspath(ep) == excl:
            continue
        try:
            vst = os.statvfs(ep)
            if vst.f_flag & os.ST_RDONLY or not os.access(ep, os.W_OK):
                continue
            total = vst.f_frsize * vst.f_blocks
            avail = vst.f_frsize * vst.f_bavail
            if total < 10_000_000_000:
                continue
            vols.append(
                {
                    "name": entry.name,
                    "path": ep,
                    "fs_type": fs_type,
                    "supports_symlinks": fs_type in ("apfs", "hfs"),
                    "total_bytes": total,
                    "avail_bytes": avail,
                    "used_bytes": max(0, total - avail),
                    "total_human": fmt_bytes(total),
                    "avail_human": fmt_bytes(avail),
                }
            )
        except OSError:
            continue
    vols.sort(key=lambda x: x["avail_bytes"], reverse=True)
    return vols


def get_volume_overview(volume_path: str) -> dict[str, Any]:
    vol = os.path.abspath(volume_path)
    st = os.statvfs(vol)
    total_bytes = st.f_frsize * st.f_blocks
    avail_bytes = st.f_frsize * st.f_bavail
    used_bytes = max(0, total_bytes - avail_bytes)

    apfs = _get_apfs_container_for_root() if vol == "/" else None
    if apfs and apfs["ceiling_bytes"] > 0:
        total_bytes = apfs["ceiling_bytes"]
        avail_bytes = apfs["free_bytes"]
        used_bytes = apfs["container_used_bytes"]

    vol_name = "Macintosh HD" if vol == "/" else os.path.basename(vol.rstrip("/"))
    snapshots = list_local_snapshots(vol)
    other_volumes = get_mounted_external_volumes(exclude_path=vol)

    # The inventory already traverses ~/.Trash. Populate its size from
    # that pass, even if it does not make the visible top N.
    trash_bytes = 0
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
        "trash_bytes": trash_bytes,
        "trash_human": fmt_bytes(trash_bytes),
        "local_snapshots": snapshots,
        "apfs_container": apfs,
        "other_volumes": other_volumes,
    }


def build_closed_ledger(
    volume: dict[str, Any],
    diagnosed_items: list[dict[str, Any]],
    all_measured_bytes: int,
    long_tail_count: int,
    unreadable_count: int,
) -> dict[str, Any]:
    """Keep measured bytes intact. Never present the remainder as measured snapshots."""
    total = max(0, int(volume["total_bytes"]))
    free = min(total, max(0, int(volume["avail_bytes"])))
    used = total - free
    apfs = volume.get("apfs_container")
    safe_b = sum(it["physical_bytes"] for it in diagnosed_items if it["tier"] == "safe")
    review_b = sum(it["physical_bytes"] for it in diagnosed_items if it["tier"] == "review")
    prot_b = sum(it["physical_bytes"] for it in diagnosed_items if it["tier"] == "protected")
    top_sum = safe_b + review_b + prot_b
    long_tail_b = max(0, all_measured_bytes - top_sum)
    system_vm_b = max(0, int((apfs or {}).get("system_vm_bytes", 0)))
    file_bytes = top_sum + long_tail_b
    data_used = (apfs or {}).get("data_consumed_bytes")
    data_budget = max(0, used - system_vm_b)
    if data_used:
        data_budget = min(data_budget, int(data_used))
    overlap = max(0, file_bytes - data_budget)
    # Includes any unmeasured container metadata. Do not fold this into VM.
    snapshot_tcc_b = max(0, used - system_vm_b - min(file_bytes, data_budget))

    segments = [
        {
            "key": "system_vm",
            "label": "系统与VM",
            "bytes": system_vm_b,
            "human": fmt_bytes(system_vm_b),
            "pct": round(system_vm_b * 100.0 / max(1, total), 1),
            "detail": _system_vm_detail(apfs),
        },
        {
            "key": "safe",
            "label": "缓存候选",
            "bytes": safe_b,
            "human": fmt_bytes(safe_b),
            "pct": round(safe_b * 100.0 / max(1, total), 1),
            "detail": "纯缓存、旧更新包、可无损重建产物",
        },
        {
            "key": "review",
            "label": "待确认/外移",
            "bytes": review_b,
            "human": fmt_bytes(review_b),
            "pct": round(review_b * 100.0 / max(1, total), 1),
            "detail": "桌面大录屏、历史工程与可外移素材",
        },
        {
            "key": "protected",
            "label": "核心保护",
            "bytes": prot_b,
            "human": fmt_bytes(prot_b),
            "pct": round(prot_b * 100.0 / max(1, total), 1),
            "detail": "受 LaunchAgent/软链/配置护栏保护的核心应用与数据",
        },
        {
            "key": "long_tail",
            "label": "长尾小项",
            "bytes": long_tail_b,
            "human": fmt_bytes(long_tail_b),
            "pct": round(long_tail_b * 100.0 / max(1, total), 1),
            "detail": f"其余 {long_tail_count} 个中小型目录与文件汇总",
        },
        {
            "key": "snapshot_tcc",
            "label": "未归因",
            "bytes": snapshot_tcc_b,
            "human": fmt_bytes(snapshot_tcc_b),
            "pct": round(snapshot_tcc_b * 100.0 / max(1, total), 1),
            "detail": f"容量差额，含未扫描范围、共享块、元数据等。发现快照 {len(volume.get('local_snapshots') or [])} 个，读取异常 {unreadable_count} 次",
        },
        {
            "key": "free",
            "label": "当前可用",
            "bytes": free,
            "human": fmt_bytes(free),
            "pct": round(free * 100.0 / max(1, total), 1),
            "detail": "系统返回的可用容量",
        },
    ]

    sum_all = sum(s["bytes"] for s in segments)
    closure_error = abs(total - sum_all)

    return {
        "total_bytes": total,
        "total_human": fmt_bytes(total),
        "used_bytes": max(0, total - free),
        "used_human": fmt_bytes(max(0, total - free)),
        "free_bytes": free,
        "free_human": fmt_bytes(free),
        "file_bytes": file_bytes,
        "unattributed_bytes": snapshot_tcc_b,
        "unattributed_human": fmt_bytes(snapshot_tcc_b),
        "overlap_bytes": overlap,
        "overlap_human": fmt_bytes(overlap),
        "closure_error_bytes": closure_error,
        "closure_error_human": fmt_bytes(closure_error),
        "segments": segments,
    }


def _system_vm_detail(apfs: dict[str, Any] | None) -> str:
    if not apfs:
        return "未取得启动卷容器明细"
    parts = []
    for v in apfs.get("volumes") or []:
        if not v.get("is_data") and v.get("used_bytes", 0) >= 100_000_000:
            role = (v.get("roles") or [v.get("name")])[0]
            parts.append(f"{role} {v['used_human']}")
    return "、".join(parts) if parts else "macOS 系统卷与虚拟内存"
