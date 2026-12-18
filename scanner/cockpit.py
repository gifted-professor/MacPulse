"""Bounded local view models for the AppKit scanner. Never executes a proposal."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import argparse
from contextlib import closing
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import subprocess
import time

from agent_tools import (MANAGED_GUIDE, USAGE_DORMANT, USAGE_UNKNOWN, chrome_local_state, diagnose_reclaim_gap,
                         inspect_app_usage, usage_label)
from apfs_ledger import fmt_bytes, get_volume_overview
from index_query import DUPLICATE_NOTICE, IndexQuery, canonical_path, inspect_growth_diff, find_duplicate_files
from native_helpers import helper_path
from path_privacy import is_blocked_sensitive_path, redact_tree
from scan_io import _install_cli_signal_handlers, _run_tracked
import targeted_cleanup as targeted
from scan_safety import is_package_path, path_is_same_or_inside

CACHE = Path.home() / ".cache/macpulse"


def graph(*args):
    helper = helper_path("mp_app_graph")
    if not helper:
        raise ValueError("应用图谱助手不可用")
    proc = _run_tracked([helper, *args], timeout=150)
    try:
        data = json.loads(proc.stdout)
    except (ValueError, TypeError):
        data = None
    if proc.returncode:  # A helper that crashed printed nothing, or half a reply.
        err = data.get("error") if isinstance(data, dict) else None
        raise ValueError(err or f"应用图谱读取失败（退出码 {proc.returncode}）")
    if not isinstance(data, dict):
        raise ValueError("应用图谱输出格式异常")
    if data.get("ok") is not True:
        raise ValueError(data.get("error") or "应用图谱读取失败")
    return data


def volume_db(root):
    root = canonical_path(root)
    paths = [CACHE / "disk_index.sqlite"]
    if root != "/":
        slug = hashlib.sha256(os.fsencode(root)).hexdigest()[:16]
        paths.append(CACHE / f"disk_index_{slug}.sqlite")
    for path in paths:
        if path.is_symlink() or not path.is_file() or CACHE.is_symlink():
            continue
        try:
            with IndexQuery(path) as q:
                if q.metadata().get("root_path") == root:
                    return path
        except (OSError, sqlite3.Error, ValueError):
            continue
    raise ValueError("此卷没有可用索引，请先扫盘")


def index_for(path, root):
    """The index that covers path: the selected volume's, or the system volume's."""
    root = canonical_path(root)
    return volume_db(root if path_is_same_or_inside(os.fspath(path), root) else "/")


def _children(q, node, limit, offset):
    dirs, files = q.children(node["dir_id"], limit + 1, offset, owned=True)
    rows = []
    for folder, batch in ((True, dirs), (False, files)):
        for r in batch[:limit]:
            p = r["path"]
            if not os.path.isabs(p) or os.path.dirname(p) != node["path"] or os.path.normpath(p) != p:
                raise ValueError("索引路径层级异常")
            rows.append({"dir_id": r["dir_id"] if folder else None, "path": p, "is_dir": folder,
                         "physical_bytes": r["subtree_bytes"] if folder else r["physical_bytes"],
                         "file_count": r.get("subtree_files", 1),
                         "is_package": bool(node["is_package"] or r["is_package"] or is_package_path(p)),
                         "partial": bool(r.get("errors") or r.get("skipped_mounts"))})
    rows.sort(key=lambda r: -r["physical_bytes"])
    return {"rows": rows, "next": offset + limit if max(len(dirs), len(files)) > limit else 0}


def outline(root, path, offset=0, generation=None):
    # Each SELECT is bounded. No cursor survives the fetch, nor is a read
    # transaction held between the two levels or while delivering JSON.
    root = canonical_path(root)
    path = canonical_path(path)
    if offset < 0 or not path_is_same_or_inside(path, root):
        raise ValueError("超出当前卷")
    with IndexQuery(volume_db(root)) as q:
        version = q.rows("PRAGMA data_version")[0][0]
        meta = q.metadata()
        gen = int(meta["scan_gen"])
        if generation and generation != gen or meta.get("root_path") != root:
            raise ValueError("目录已变化，请刷新大纲")
        parent = q.directory(path)
        page = _children(q, parent, 256, offset)
        for item in [r for r in page["rows"] if r["is_dir"]][:48]:
            item["page"] = _children(q, item, 24, 0)
        if q.rows("PRAGMA data_version")[0][0] != version:
            raise ValueError("目录已变化，请刷新大纲")
        return dict(page, generation=gen, parent_id=parent["dir_id"])


def application_list(refresh):
    db = CACHE / "app_graph.sqlite"
    if refresh or not db.exists():
        graph("scan")
    if db.is_symlink() or CACHE.is_symlink():
        raise ValueError("拒绝图谱软链")
    with closing(sqlite3.connect(db.as_uri()+"?mode=ro", uri=True, timeout=3)) as con, closing(con.cursor()) as c:
        c.execute("PRAGMA trusted_schema=OFF")
        apps = c.execute("""SELECT path,bid,team_id,is_system FROM apps WHERE lower(path) LIKE '%.app'
                           ORDER BY is_system,path COLLATE NOCASE""").fetchall()
    return [dict(title=Path(p).stem, detail=f"{p}\n{bid}\nTeamID  {team or '未知'}", path=p,
                 system=bool(system)) for p, bid, team, system in apps]


def usage_note(row):
    """What the review pane says about one application. Idle is an observation, never a reason to delete."""
    lines = [f"最近使用  {usage_label(row)}" + (f"（{row['reason']}）" if row["status"] != "EXCLUDED" else "，不评估休眠")]
    if row["status"] == USAGE_DORMANT:
        lines.append("仅供参考。请先确认不再需要它的工程、插件与授权，再决定是否卸载")
    elif row["status"] == USAGE_UNKNOWN:
        lines.append("无法证明长期未用，请勿据此卸载")
    if row["managed"]:
        lines.append(f"🔒 应用由系统安装（root:wheel），不能直接移入废纸篓。请{MANAGED_GUIDE}")
    return "\n".join(lines)


def library_row(r):
    users = "、".join(r["used_by"])
    access = (f"🔒 {r['guarded']}" if r["guarded"] else
              "当前用户可写。请先在应用的「声音资源库」中核对，再到访达处理" if r["writable"] else "🔒 当前用户不可写，修改需要管理员授权")
    return dict(title=f"{fmt_bytes(r['bytes'])}   {r['title']}", path=r["path"], system=True, library=True, writable=r["writable"],
                usage_label="素材库", usage="LIBRARY", bytes=r["bytes"],
                detail="\n".join(filter(None, (
                    r["path"], "与应用本体分开统计的共享音频素材" + ("，统计不完整" if r["partial"] else ""),
                    f"供 {users} 使用，移除后相关工程会缺少音色或循环乐段，需要重新下载" if users else "未找到使用它的已安装应用",
                    access, "仅供审阅，MacPulse 不提供删除"))))


def application_view(refresh):
    """Installed applications with their last use, and the sound libraries that outlive them."""
    rows = application_list(refresh)
    try:
        report = inspect_app_usage(apps=[r["path"] for r in rows])
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        return {"rows": rows, "notice": f"使用情况读取失败，{exc}"}
    known = {}
    for r in report["apps"]:
        known[r["path"]] = r
        known.setdefault(r["real"], r)
    displayed_counts = {USAGE_DORMANT: 0, USAGE_UNKNOWN: 0}
    for row in rows:
        seen = known.get(row["path"])
        if seen is None:
            try:
                seen = known.get(os.path.realpath(row["path"]))
            except OSError:
                seen = None
        if seen:
            note = usage_note(seen)
            row.update(usage=seen["status"], usage_label=usage_label(seen), usage_note=note, managed=seen["managed"],
                       detail=row["detail"] + "\n\n" + note)
            if seen["status"] in displayed_counts:
                displayed_counts[seen["status"]] += 1
    rows = rows + [library_row(r) for r in report["libraries"]]
    notice = (f"休眠指 {report['dormant_days']} 天以上未打开：{displayed_counts[USAGE_DORMANT]} 个。"
              f"使用情况未知 {displayed_counts[USAGE_UNKNOWN]} 个，不代表可以删除。")
    if report["spotlight"] != "enabled":
        notice = "Spotlight 索引已关闭、只读或状态不明，不判断休眠。" + notice
    return {"rows": rows, "notice": notice}


def footprint(doc):
    a = doc["app"]
    lines = [a["path"], a["bundle_id"], "TeamID  " + (a["team_id"] or "未知"),
             f"同厂其他应用  {doc['team_refcount']}    开发者软链  {len(doc['symlinks'])}"]
    if doc["team_refcount"] or not a["team_id"]:
        lines.append("🔒 共享或签名不明的厂商资料保留")
    if not doc.get("btm_available"):
        lines.append("登录项读取不可用，请在系统设置中检查「完全磁盘访问权限」或另行核对登录项")
    if doc["symlinks"]:
        lines.append("🔒 有开发者软链指向包内，禁止卸载")
    for title, key in (("支持目录与缓存", "support"), ("启动服务", "launchd"), ("登录项", "login_items"),
                       ("命令行软链", "symlinks"), ("系统组件（仅供审阅）", "root_components"),
                       ("安装收据", "receipts"), ("关联名称", "aliases")):
        lines.extend(("", f"{title}  ·  {len(doc[key])}"))
        for row in doc[key]:
            if isinstance(row, str):
                lines.append(row)
            else:
                lines.append(("🔒 " if row.get("protected") else "") + row["path"] +
                             ("  →  " + row["target"] if "target" in row else ""))
    return "\n".join(lines)


def private_read(name):
    fd = os.open(CACHE / name, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW_ANY", 0x20000000))
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(fd)
        if (not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_mode & 0o077
                or st.st_uid != os.getuid() or st.st_size > 16 * 1024**2):
            raise ValueError("审阅记录身份或权限不安全")
        return f.read().decode()


def _review_row(r, profiles=None):
    lines = [r["path"], r["label"]]
    title = Path(r["path"]).name
    if r.get("group") == "chrome_cache" or r["label"] == "Chrome 网页缓存":
        folder = Path(r["path"]).parent.name
        title = f"{title} · {(profiles or {}).get(folder) or folder}"
        lines[1] += f"，Chrome 用户 {(profiles or {}).get(folder) or '昵称未知'}（{folder}）"
    if r["eligible"]:
        lines.append(f"{r['files']} 个文件，最近写入在 {r['age_days']} 天前")
        if r.get("app"):
            lines.append(f"已安装 {r['app']}")
        lines.append("执行时会重新核对进程、句柄与修改时间，移入同卷废纸篓")
    else:
        lines.append("🔒 " + r["reason"])
        if r["blocked_apps"]:
            lines.append("其余条件均已满足。可请求 " + "、".join(Path(a).stem for a in r["blocked_apps"]) +
                         " 正常退出，退出后重新核对再确认")
    if r["warning"]:
        lines.append("⚠️ " + r["warning"])
    # Nothing is ever preselected. The window asks once more for each item.
    return dict(title=f"{fmt_bytes(r['bytes'])}   {title}", detail="\n".join(lines),
                **{k: r[k] for k in ("path", "kind", "eligible", "warning", "identity", "bytes", "blocked_apps")},
                can_trash=r["eligible"], selected=False)


def installer_rows(root):
    """Candidates and remarks. Each folder is looked up in the index of the disk that really holds it."""
    found, notes = {}, []
    folders = targeted.installer_folders()
    for folder in folders:
        if os.path.islink(folder.entry) and not os.path.isdir(folder.entry):
            notes.append(f"{folder.title} 指向的磁盘未连接，未列出。")
            continue
        try:
            db = volume_db(folder.volume) if folder.volume else index_for(targeted.HOME, root)
        except ValueError:
            if not any(f.volume for f in folders):
                raise
            disk = f"外接盘「{Path(folder.volume).name}」" if folder.volume else "系统盘"
            notes.append(f"{folder.title} 位于{disk}，该盘还没有索引，请先扫描该盘。")
            continue
        with IndexQuery(db) as q:
            found.update(targeted.installer_candidates(q, [folder]))
    return list(found.items()), notes


def targeted_view(mode, root):
    """Review-only listings. The executor derives every rule and fact again."""
    extra, profiles = [], {}
    if mode == targeted.RENDER:
        root = canonical_path(root)
        with IndexQuery(volume_db(root)) as q:
            found = targeted.render_candidates(q, root)
        notice = "只含显式临时目录内的渲染产物，且 72 小时内无写入、未被工程引用。"
    elif mode == targeted.INSTALLERS:
        found, notes = installer_rows(root)
        notice = "仅列「下载」与「桌面」中 20 MB 以上的 .dmg / .pkg，且对应应用已安装。" + "".join(notes)
    else:
        home_index = index_for(targeted.HOME, root)
        with IndexQuery(home_index) as q:
            found, storage = targeted.deep_candidates(q)
        profiles = chrome_local_state()["profiles"]
        extra = []
        for path, size in storage:
            if "/Google/Chrome/" in path:
                prof = Path(path).parents[1].name
                title = f"{fmt_bytes(size)}   Chrome 网站存储 · {profiles.get(prof) or prof}"
                guide = targeted.CHROME_STORAGE_GUIDE
            else:
                parts = Path(path).parts
                app_name = parts[parts.index("Application Support") + 1] if "Application Support" in parts else "应用"
                part_name = Path(path).parents[1].name
                title = f"{fmt_bytes(size)}   {app_name} 网站存储 · {part_name}"
                guide = targeted.PARTITION_STORAGE_GUIDE
            extra.append(dict(title=title, detail=f"{path}\n🔒 {guide}", path=path, kind=mode, bytes=size,
                              eligible=False, can_trash=False, selected=False, warning="", identity=None))
        real = canonical_path(root)
        if real != "/" and not path_is_same_or_inside(os.fspath(targeted.HOME), real):
            # Final Cut libraries usually live on the selected external disk.
            try:
                with IndexQuery(volume_db(real)) as q:
                    found = found + targeted.fcp_candidates(q, real)
            except ValueError:
                pass  # That disk has not been scanned yet.
        notice = "默认不勾选，逐项确认。不会触碰飞书的 IndexedDB、Local Storage 或任何应用分区根目录。"
    rows = targeted.review(mode, found)
    return {"rows": [_review_row(r, profiles) for r in rows] + extra, "notice": f"{targeted.summary(rows)}。{notice}"}


def model_view(root):
    with IndexQuery(index_for(targeted.HOME, root)) as q:
        groups = targeted.model_duplicates(q)
    rows = []
    for g in groups:
        lines = [f"{g['store']} · 仅供查看，请自行决定保留哪一份"]
        for m in g["members"]:
            lines.append(f"{fmt_bytes(m['bytes'])}   {m['precision']}   {m['name']}")
            if len(m["snapshots"]) > 1:
                lines.append(f"    {len(m['snapshots'])} 个快照  " + "、".join(s[:12] for s in m["snapshots"][:6]))
            if len(m["variants"]) > 1:
                lines.append("    " + "、".join(f"{k} {fmt_bytes(v)}" for k, v in sorted(m["variants"].items())))
            lines.append("    " + m["path"])
            sharing = m.get("sharing")
            if sharing:
                if sharing["is_shared_blob_host"]:
                    lines.append(f"    🔒 共享数据宿主，{sharing['links_in']} 条其他目录的软链指向这里，禁止整目录清理。"
                                 + "如 " + sharing["linked_from"][0])
                if sharing["links_out"]:
                    lines.append(f"    依赖其他目录中的 {sharing['links_out']} 个文件")
                if sharing["hardlinked_files"]:
                    lines.append(f"    含 {sharing['hardlinked_files']} 个硬链接文件，约 "
                                 f"{fmt_bytes(sharing['hardlinked_bytes'])} 删除后未必释放")
                if not sharing["complete"]:
                    lines.append("    软链未能全部核对")
            refs = m.get("code_refs") or []
            if refs:
                places = "、".join(f"{path}:{line}" for path, line, _ in refs[:3])
                lines.append(f"    代码活跃引用，命中 {len(refs)} 处  {places}")
            else:
                lines.append("    代码命中 0 处" + ("" if m.get("code_complete") else "，限时内未搜完") + "，仍需人工核对")
        active = sum(len(m.get("code_refs") or []) for m in g["members"])
        host = any((m.get("sharing") or {}).get("is_shared_blob_host") for m in g["members"])
        rows.append(dict(title=f"{fmt_bytes(g['bytes'])}   {g['family']}" + (" · 代码活跃引用" if active else "")
                         + (" · 共享数据宿主" if host else ""), detail="\n".join(lines),
                         path=g["members"][0]["path"] if g["members"] else "",
                         eligible=False, can_trash=False, tier="review", code_refs=active, is_shared_blob_host=host))
    return {"rows": rows, "notice": f"{len(rows)} 个模型族存在多精度或多快照，纯只读。"}


def notice_name(path):
    """The last component, for a notification that also shows on a locked screen."""
    if is_blocked_sensitive_path(path):
        return "某个私有目录"
    return redact_tree(Path(path).name, os.fspath(targeted.HOME))


def weekly_digest():
    """One short read-only summary. A missing source is left out, never guessed."""
    lines, problems = [], []
    db = None
    try:
        db = volume_db("/")
    except (OSError, ValueError, sqlite3.Error):
        problems.append("尚无系统盘索引，扫盘后可看到增长与临时文件")

    def collect(load):
        try:
            text = load()
        except (OSError, ValueError, KeyError, TypeError, RuntimeError, sqlite3.Error,
                subprocess.SubprocessError) as exc:
            # str() of an OSError or a timeout quotes the path or the whole command.
            problems.append(redact_tree(exc.strerror or type(exc).__name__ if isinstance(exc, OSError) else
                                        "本机命令超时或失败" if isinstance(exc, subprocess.SubprocessError) else str(exc),
                                        os.fspath(targeted.HOME)))
        else:
            lines.extend([text] if text else [])

    def growth():
        with IndexQuery(db) as q:
            low, high = q.rows("SELECT MIN(day_bucket),MAX(day_bucket) FROM dir_history")[0]
            if low is None or low == high:
                return None
            week = q.rows("SELECT MAX(day_bucket) FROM dir_history WHERE day_bucket<=?", (high - 7,))[0][0]
        low = low if week is None else week
        rows = inspect_growth_diff(db, low, high)
        return rows and (f"近 {high - low} 天增长最多 {notice_name(rows[0]['path'])} +{fmt_bytes(rows[0]['delta'])}"
                         + (f"，另有 {len(rows) - 1} 处" if len(rows) > 1 else ""))

    def update():
        volume = get_volume_overview("/", include_smb=False)
        if not volume.get("msu_prepare_update_snapshots"):
            return None
        preboot = volume.get("preboot_bytes")
        usage = f"Preboot 占用 {fmt_bytes(preboot)}" if type(preboot) is int and preboot >= 0 else "Preboot 占用未知"
        return f"macOS 更新待安装，{usage}"

    def cleanable(kind, find, label):
        def load():
            with IndexQuery(db) as q:
                found = find(q)
            ready = [r for r in targeted.review(kind, found) if r["eligible"]]
            return ready and f"{label} {len(ready)} 项，约 {fmt_bytes(sum(r['bytes'] for r in ready))}"
        return load

    if db:
        collect(growth)
    collect(update)
    if db:
        collect(cleanable(targeted.RENDER, lambda q: targeted.render_candidates(q, "/"), "渲染中间层"))
        collect(cleanable(targeted.DEEP, targeted.temp_chrome_candidates, "过期无头 Chrome 目录"))
    body = "；".join(lines) or ("；".join(problems[:1]) if problems else "未发现明显增长或可清理的临时文件")
    return {"digest": {"title": "每周磁盘体检", "body": body + "。仅供查看，未改动任何文件。",
                       "findings": len(lines), "problems": problems}}


def _trash_outcome(r):
    """What happened to the space of one trashed item."""
    trash = r.get("trash_path") or ""
    expected, baseline = r.get("bytes"), r.get("avail_after")
    if not trash:
        return None
    measured = type(expected) is int and type(baseline) is int
    shared = r.get("shared_bytes") if type(r.get("shared_bytes")) is int else 0
    folder = os.path.dirname(trash)
    try:
        os.lstat(trash)
    except FileNotFoundError:
        pass
    except OSError:
        return None
    else:
        message = "已移入废纸篓，可手动拖回原处。"
        if measured:
            message += diagnose_reclaim_gap(expected, baseline, baseline, folder, trashed=True, shared_bytes=shared)["message"]
        return message
    try:
        source = r["source"]
        if os.path.lexists(source):
            # Finder's Put Back preserves the inode. Apps can also recreate a cache at this path.
            identity = r.get("identity")
            if isinstance(identity, dict) and "device" in identity and "inode" in identity:
                current = os.lstat(source)
                if (current.st_dev, current.st_ino) != (identity["device"], identity["inode"]):
                    return "原路径已有其他项目，无法确认原文件是否已还原。"
            return "文件已还原回原路径。"
        if not measured:
            return None
        age = time.time() - dt.datetime.fromisoformat(r["timestamp"]).timestamp()
        if not 0 <= age <= 86400:  # Later on, unrelated writes dominate the difference.
            return None
        parent = os.path.dirname(source)
        try:
            free = shutil.disk_usage(parent).free
            device = os.stat(parent).st_dev
        except FileNotFoundError:
            # The original folder may be gone. Targeted cleanup always uses same-volume Trash.
            free = shutil.disk_usage(folder).free
            device = os.stat(folder).st_dev
        home = os.stat(targeted.HOME).st_dev == device
    except (OSError, ValueError, KeyError, TypeError):
        return None
    gap = diagnose_reclaim_gap(expected, baseline, free, "/" if home else folder, shared_bytes=shared)
    return "废纸篓中已无此项。" + gap["message"]


def history(apps):
    try:
        records = json.loads(private_read("uninstall_ledger.json" if apps else "offload_ledger.json"))
    except FileNotFoundError:
        return []
    rows = []
    for r in reversed(records):
        txn = r["id"]
        if not apps and re.fullmatch(r"trash_[0-9a-f]{32}", txn):
            state = r["original_action"]
            if state == "trashed":
                moved = _trash_outcome(r) or "曾移入废纸篓，当前状态待核对"
            else:
                moved = "未移动，原件保留" if state == "retained" else "状态待核对"
            rows.append(dict(title=Path(r["source"]).name, eligible=False, detail="\n".join(
                filter(None, [r["source"], r.get("trash_path") or "", txn, moved]))))
            continue
        if not re.fullmatch(r"[0-9a-f]{32}" if apps else r"offload_[0-9a-f]{32}", txn):
            continue
        state = r["state" if apps else "original_action"]
        detail = [r["source"], r["trash" if apps else "destination"], txn, state]
        if apps and r.get("root_review_script"):
            try:
                detail.extend(("", "系统组件审阅脚本 · 未执行", private_read(f"review-root-{txn}.sh")))
            except FileNotFoundError:
                detail.append("审阅脚本不可用")
        eligible = state in (("trashed", "moving", "restoring") if apps else ("trashed", "pending_trash"))
        rows.append(dict(title=Path(r["source"]).name, detail="\n".join(detail), txn=txn, eligible=eligible))
    return rows


def _plan_item(item):
    """Display only reviewed proposal text, separately from the action and path."""
    from macpulse_mcp import VERDICT_TAGS
    path = item["path"]
    lines = [item["action"] + "   " + (path if path.isprintable() else repr(path))]
    tag, reason = item.get("verdict_tag"), item.get("reason")
    if isinstance(tag, str) and tag in VERDICT_TAGS:
        lines.append("    提案方标签  " + tag)
    if isinstance(reason, str) and len(reason) <= 200 and reason.isprintable() and reason.strip():
        lines.append("    提案方理由  " + redact_tree(reason, os.fspath(targeted.HOME)))
    return "\n".join(lines)


def _orphan_rows(root):
    db = CACHE / "app_graph.sqlite"
    if not db.exists():
        graph("scan")
    orphans = graph("orphans")["orphans"]
    sizes = {}
    try:
        with IndexQuery(index_for(targeted.HOME, root)) as q:
            for r in orphans:
                hit = q.rows("SELECT subtree_bytes FROM dirs WHERE path=?", (r["path"],))
                if hit:
                    sizes[r["path"]] = hit[0][0]
    except (OSError, ValueError, sqlite3.Error):
        pass
    rows = []
    for r in orphans:
        sz = sizes.get(r["path"])
        size_line = f"已索引占用  {fmt_bytes(sz)}\n" if isinstance(sz, int) and sz > 0 else ""
        rows.append(dict(title=r["name"], path=r["path"], bytes=sz or 0,
                         detail=f"未匹配到应用的候选目录，仅供核对\n{size_line}{r['path']}"))
    rows.sort(key=lambda x: (-x["bytes"], x["title"].casefold()))
    return rows


def _plan_rows():
    from macpulse_mcp import list_review_plans
    now = int(time.time())
    rows = []
    for p in list_review_plans():
        items = p.get("items") or []
        exp = p.get("expires_at")
        rem = f"剩余 {max(1, (exp - now) // 60)} 分钟" if isinstance(exp, int) and exp > now else ""
        targeted_items = [it for it in items if isinstance(it, dict) and it.get("targeted_kind") in targeted.KINDS[:3]]
        if targeted_items and len(targeted_items) == len(items):
            added = False
            for it in targeted_items:
                kind = it["targeted_kind"]
                reviewed = targeted.review(kind, [(it["path"], it.get("bytes") or 0)])
                if not reviewed:
                    continue
                row = _review_row(reviewed[0])
                meta = _plan_item(it)
                head = f"外部提案（{p['id'][:8]}）" + (f" · {rem}" if rem else "")
                row["detail"] = f"{head}\n{meta}\n\n{row['detail']}"
                row["plan_id"] = p["id"]
                rows.append(row)
                added = True
            if added:
                continue
        detail = ("外部提案，仅供审阅。请重新扫描后核实操作权限。" + (f"（{rem}）" if rem else "") + "\n"
                  + "\n".join(_plan_item(i) for i in items))
        rows.append(dict(title=p["id"], detail=detail))
    return rows


def view(args):
    mode = args.mode
    if mode == "tree":
        return outline(args.root, args.path, args.offset, args.generation)
    if mode in ("apps", "refresh"):
        return application_view(mode == "refresh")
    elif mode == "footprint":
        return {"detail": footprint(graph("footprint", args.path))}
    elif mode == "orphans":
        rows = _orphan_rows(args.root)
    elif mode in ("uninstalled", "offloads"):
        rows = history(mode == "uninstalled")
    elif mode == "plans":
        rows = _plan_rows()
    elif mode == "growth":
        rows = [dict(title=f"+{fmt_bytes(r['delta'])}   {Path(r['path']).name}", path=r["path"],
                     detail=f"{r['path']}\n{fmt_bytes(r['previous_bytes'])}  →  {fmt_bytes(r['subtree_bytes'])}")
                for r in inspect_growth_diff(volume_db(args.root))]
    elif mode == "duplicates":
        groups = find_duplicate_files(volume_db(args.root))
        truncated = getattr(find_duplicate_files, "last_truncated", False)
        rows = [dict(title=f"{len(r['files'])} 份 · {fmt_bytes(r['logical_bytes'])}",
                     path=r["files"][0]["path"] if r["files"] else "",
                     detail="\n".join([r["clone_warning"], "已合并硬链接 · SHA-256", r["sha256"],
                                       *(f["path"] for f in r["files"])]))
                for r in groups]
        spare = sum(r["logical_bytes"] * (len(r["files"]) - 1) for r in groups)
        suffix = "（本次达到限时或上限，仅展示部分结果）" if truncated else ""
        return {"rows": rows, "notice": f"{len(rows)} 组重复，逻辑重复量 {fmt_bytes(spare)}，并非预计释放量。{DUPLICATE_NOTICE}{suffix}"}
    elif mode in targeted.KINDS[:3]:
        return targeted_view(mode, args.root)
    elif mode == targeted.MODELS:
        return model_view(args.root)
    elif mode == "weekly":
        return weekly_digest()
    else:
        raise ValueError("未知视图")
    return {"rows": rows}


if __name__ == "__main__":
    _install_cli_signal_handlers()
    p = argparse.ArgumentParser()
    p.add_argument("mode")
    p.add_argument("--root", default="/")
    p.add_argument("--path", default="/")
    p.add_argument("--offset", type=int, default=0)
    p.add_argument("--generation", type=int)
    try:
        print(json.dumps(dict(view(p.parse_args()), ok=True), ensure_ascii=False))
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, sqlite3.Error, subprocess.SubprocessError) as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        raise SystemExit(1)
