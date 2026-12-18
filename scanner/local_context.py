"""What this Mac can tell about a scanned item without a network or a model.

Read-only. Folder listings, a few small Git files, the safety evidence the scan already holds
and the marks the user made. No conversation, no document and no source line is ever read.

Every statement is backed by an evidence record. Evidence with is_counter set speaks against
treating the item as clutter. Missing evidence is reported as missing, never as "not in use",
and nothing here can widen what the scan allows to be done with an item.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from collections import Counter, deque
import ctypes
import datetime as dt
import fnmatch
import math
import os
import re
import stat
import time
import unicodedata

from apfs_ledger import fmt_bytes
from path_privacy import blocked_name, is_blocked_sensitive_path, redact_secrets, shown_path
import scan_safety
from scan_io import BEIJING
from scan_safety import MASTER_GLOB, PARTITION_CACHES, SENTINEL, _key, path_is_same_or_inside, tilde_path
import space_metrics
import targeted_cleanup
import user_memory

BUDGET_SEC = 1.2
ROUNDS = 3
MAX_DEPTH = 3
MAX_FOLDERS = 400
MAX_ENTRIES = 20_000
FOLDER_ENTRIES = 5_000
LIST_LIMIT = 24
SF_DATALESS = 0x40000000
DAY = 86400

# ---------------------------------------------------------------------------
# Six independent dimensions. A running project may hold a cache, and a delivered one the only
# master, so none of them is ever derived from another alone.
# ---------------------------------------------------------------------------
DIMENSIONS = {
    "usage_state": {"active": "活跃", "recently_referenced": "近期引用", "dormant": "长期静默", "unknown": "未知"},
    "project_stage": {"in_production": "制作中", "delivering": "交付中", "delivered": "已交付", "archived": "已归档",
                      "unknown": "未知"},
    "content_role": {"source_material": "原始素材", "master": "母版", "derivative": "衍生物", "cache": "缓存",
                     "runtime_dependency": "运行依赖", "unknown": "未知"},
    # Nothing here searches for other copies, so this module only ever answers regenerable or unknown.
    "recoverability": {"sole_copy": "唯一副本", "verified_copy": "已验证副本", "regenerable": "可再生成", "unknown": "未知"},
    "user_intent": {"keep_long_term": "长期保留", "plan_archive": "准备归档", "confirmed_obsolete": "明确废弃",
                    "unmarked": "未标记"},
    "action_permission": {"forbidden": "禁止", "view_only": "仅查看", "verifiable_archive": "可核验归档",
                          "specific_action": "允许特定操作"},
}
BADGES = {
    "kept": "你已标记·长期保留", "dependency": "核心依赖·建议保留", "system": "系统与应用·请保留", "in_use": "正在使用·请保留",
    "guarded": "受保护·请保留", "cloud": "云端占位·本机未下载", "model": "模型有引用·建议保留", "git": "活跃工程",
    "creative": "创作母版/工程", "obsolete": "你已确认不再需要·待核验", "archive": "你计划归档·待核验",
    "regenerable": "可再生缓存候选", "dormant": "长期静默·待核实", "unfinished": "未查完·待核实", "unknown": "待核实",
}
NO_EVIDENCE = "缺少项目或依赖证据，请保留核实。"

# Fragments of scan_safety reasons: (text, evidence kind, what it means for the user).
_REASONS = (
    ("恢复目录", "recovery", "这里是换机恢复目录，Homebrew、Codex 和后台服务仍从这里取用文件"),
    ("服务、运行环境或应用状态目录", "service_tree", "这里存放服务、运行环境或应用状态，挪动后相关程序可能无法启动或丢失数据"),
    ("工程与后台任务工作区", "workspace", "这里是工程与后台任务的工作区"),
    ("封装包", "app_bundle", "这是应用或封装包，内部文件互相依赖"),
    ("系统、应用或用户资料根目录", "system_root", "这是系统、应用或用户资料的根目录"),
    ("敏感配置或凭证目录", "sensitive", "这里存放敏感配置或凭证"),
    ("应用分区目录", "app_state", "这里含应用的登录状态与本地数据"),
    ("数据库或配置文件", "app_state", "这是数据库或配置文件，删改会影响使用它的程序"),
    ("路径经过软链或别名", "alias", "这条路径经过软链或别名，真实内容在别处"),
    ("相关软件或更新程序仍在运行", "owner_running", "相关软件或更新程序仍在运行"),
)
# These three come with structured fields, which say more than the sentence.
_STRUCTURED = ("启动项依赖", "软链指向此处", "进程正在使用或引用该路径")
_DEPENDENCY = frozenset(("recovery", "service_tree", "launchd", "symlink", "sensitive", "app_state", "shared_model"))
_SYSTEM = frozenset(("system_root", "app_bundle"))
_REASON_LABELS = {
    "recovery": "换机恢复目录", "service_tree": "服务与运行环境", "launchd": "启动项依赖", "symlink": "软链依赖",
    "process": "进程占用", "owner_running": "进程占用", "workspace": "工程工作区", "app_bundle": "应用与封装包",
    "system_root": "系统目录", "sensitive": "敏感配置", "app_state": "应用状态", "alias": "软链或别名",
    "user_guard": "你设置的保护", "user_memory": "你设置的保护", "guard": "其他保护规则",
}

_DRAFT_FILES = ("draft_content.json", "draft_info.json")
_PROJECT_FILES = {".fcpxml": "FCP", ".aep": "After Effects", ".aepx": "After Effects", ".prproj": "Premiere",
                  ".blend": "Blender", ".drp": "DaVinci Resolve", ".c4d": "Cinema 4D", ".jypack": "剪映"}
_VIDEO = (".mov", ".mp4", ".mxf", ".m4v", ".mkv", ".avi", ".webm")
_LAYERS = {"overlay_chunks": "叠加层分块", "render files": "渲染文件", "render_tmp": "渲染临时文件",
           ".render_tmp": "渲染临时文件", "proxy media": "代理媒体", "adobe premiere pro video previews": "预览渲染",
           "adobe premiere pro audio previews": "预览渲染"}
# Also the name of many a source folder. Counts only next to a project or with media inside.
_PROXIES = frozenset(("proxy", "proxies", "proxymedia", "代理"))
_CACHES = frozenset((*(c.casefold() for c in PARTITION_CACHES), "cache", "caches", ".cache", "shadercache", "缓存"))
_MASTER_NAME = re.compile(r"成片|终版|母版|母带|定稿|(?:^|[^a-z])(?:final|master)(?:[^a-z]|$)")
_MASTER_FOLDER = re.compile(r"(?:成片|终版|母版|母带|交付)|(?:deliverables?|masters?)$")
_RAW_FOLDER = re.compile(r"(?:原材料|原始素材|素材|实拍)|(?:original media|footage|rushes)$")
_ARCHIVE_NAME = re.compile(r"归档|已完结|(?:^|[^a-z])archived?(?:[^a-z]|$)")
_PRUNED = frozenset((".git", "node_modules", ".venv", "venv", "__pycache__", "site-packages", ".trash", ".trashes",
                     ".spotlight-v100", ".fseventsd", ".documentrevisions-v100", ".temporaryitems"))
# Fixed levels of well-known layouts. They cost no depth, or every draft would be out of reach.
_PASS_THROUGH = frozenset(("jianyingpro", "capcut", "user data", "projects", "com.lveditor.draft"))
_PACKAGE = tuple(s for s in scan_safety._PACKAGE_SUFFIXES if s != ".fcpbundle")

_REFLOG = re.compile(rb"> (\d{1,12}) [+-]\d{4}(?:\t(.*))?$")
_COMMITS = (b"commit", b"merge", b"cherry-pick", b"revert", b"rebase", b"am")
# Characters that could break a line or reorder the text around a file name.
_CONTROL = frozenset(("Cc", "Cs", "Zl", "Zp"))
_REORDER = frozenset(("LRE", "RLE", "LRO", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"))


def _fold(name):
    return unicodedata.normalize("NFC", name).casefold()


def _text(value, limit=160):
    """A name from disk as it may appear in a sentence that is shown, exported or sent on."""
    value = "".join(" " if unicodedata.category(c) in _CONTROL or unicodedata.bidirectional(c) in _REORDER else c
                    for c in redact_secrets(str(value)))
    return value if len(value) <= limit else value[:limit - 1] + "…"


def _place(path):
    return _text(shown_path(tilde_path(path)))


def _ago(days):
    return "今天" if days == 0 else f"{days} 天前"


def _spaced(word):
    """A Latin word inside a Chinese sentence."""
    return (" " if word[:1].isascii() else "") + word + (" " if word[-1:].isascii() else "")


_HOME_FOLDERS = {"Application Support": "「{}」的应用数据", "Caches": "「{}」的缓存目录", "Containers": "「{}」的沙盒数据",
                 "Group Containers": "「{}」的共享数据", "Developer": "「{}」的开发工具数据"}
_SYSTEM_FOLDERS = (("/System/", "macOS 自带的系统文件"), ("/private/var/folders/", "macOS 分给各应用的临时与缓存空间，由系统管理"),
                   ("/private/var/", "macOS 的系统数据"), ("/private/tmp/", "系统临时目录"),
                   ("/Library/", "供本机所有用户共用的软件数据"))


def _location(path):
    """Whose folder this is by the fixed layout of macOS, or ''. Says nothing about its content."""
    parts = path[len(scan_safety.HOME_STR) + 1:].split("/") if path.startswith(scan_safety.HOME_STR + "/") else []
    if parts[:1] == ["Library"] and len(parts) > 2 and parts[1] in _HOME_FOLDERS:
        return _HOME_FOLDERS[parts[1]].format(_text(parts[2], 40))
    if parts[:2] == [".local", "share"] and len(parts) > 2:
        return f"「{_text(parts[2], 40)}」的本机运行数据"
    if parts[:1] == [".cache"] and len(parts) > 1:
        return f"「{_text(parts[1], 40)}」的缓存目录"
    if parts and parts[0].startswith(".") and len(parts[0]) > 2:
        return f"「{_text(parts[0][1:], 40)}」的本机运行数据"
    if path.startswith("/Applications/"):
        name = path.split("/")[2]
        return f"已安装的应用「{_text(name[:-4] if name.endswith('.app') else name, 40)}」的程序文件"
    return next((text for prefix, text in _SYSTEM_FOLDERS if (path + "/").startswith(prefix)), "")


def _age(now, stamp):
    """Whole days, or None for a time that cannot be right."""
    return None if stamp <= 0 or stamp > now + DAY else max(0, int((now - stamp) / DAY))


def _least(*days):
    return min((d for d in days if type(d) is int), default=None)


def _names(rows, limit=3):
    rows = list(dict.fromkeys(rows))
    return "、".join(f"「{r}」" for r in rows[:limit]) + (f"等 {len(rows)} 处" if len(rows) > limit else "")


# ---------------------------------------------------------------------------
# Where reading is allowed
# ---------------------------------------------------------------------------
def _mounts():
    """[(mount point, local)] with the longest first. The kernel's cached table, so a lost server cannot block it."""
    size = 2168  # struct statfs with 64-bit inodes
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        getfsstat = getattr(libc, "getfsstat$INODE64", None) or libc.getfsstat
        getfsstat.argtypes, getfsstat.restype = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int], ctypes.c_int
        buf = ctypes.create_string_buffer(size * (max(getfsstat(None, 0, 2), 0) + 8))
        count = min(getfsstat(buf, len(buf), 2), len(buf) // size)  # MNT_NOWAIT
    except (OSError, AttributeError, ValueError):
        count = 0
    rows = []
    for i in range(count):
        row = buf.raw[i * size:(i + 1) * size]
        mount = os.fsdecode(row[88:1112].split(b"\0", 1)[0])
        rows.append((_key(mount), bool(int.from_bytes(row[64:68], sys.byteorder) & 0x1000)))  # MNT_LOCAL
    if not rows:  # Without a table only what scan_safety knows to be local may be read.
        rows = [(_key(v), True) for v in scan_safety._local_volumes()] + [("/volumes", False), ("/", True)]
    return sorted(rows, key=lambda r: -len(r[0]))


def _is_network(path, mounts):
    key = _key(path)
    return not next((local for mount, local in mounts if path_is_same_or_inside(key, mount)), True)


def _dataless(st):
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)


def _read_small(path, limit, *, tail=False):
    """Up to limit bytes of a regular file, or None. A cloud placeholder is never opened."""
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode) or _dataless(st):
            return None
        with open(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC), "rb") as source:
            if tail and st.st_size > limit:
                source.seek(-limit, os.SEEK_END)
            return source.read(limit)
    except (OSError, ValueError):
        return None


def _mtime(path):
    try:
        return os.lstat(path).st_mtime
    except (OSError, ValueError):
        return 0


# ---------------------------------------------------------------------------
# Git
# ---------------------------------------------------------------------------
def _git_dir(root, mounts):
    """The folder with HEAD. A worktree or submodule only keeps a file that names it."""
    marker = os.path.join(root, ".git")
    try:
        st = os.lstat(marker)
    except OSError:
        return None
    if stat.S_ISDIR(st.st_mode):
        return None if _dataless(st) else marker
    line = _read_small(marker, 4096) or b""
    if not line.startswith(b"gitdir:"):
        return None
    target = os.path.normpath(os.path.join(root, os.fsdecode(line[7:].split(b"\n", 1)[0].strip())))
    return None if "\0" in target or _is_network(target, mounts) else target


def read_git_activity(root, *, now=None, mounts=None):
    """Branch and last activity of the repository at root, or None. Starts no process.

    Reads HEAD, packed-refs and the end of logs/HEAD, and takes the time of index. Neither
    commit messages nor author names leave this function.
    """
    now = time.time() if now is None else now
    git = _git_dir(root, _mounts() if mounts is None else mounts)
    head = (_read_small(os.path.join(git, "HEAD"), 4096) or b"").strip() if git else b""
    if head.startswith(b"ref: "):
        ref = head[5:].decode("utf-8", "replace")
    elif re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", head):
        ref = ""
    else:
        return None
    shared = (_read_small(os.path.join(git, "commondir"), 4096) or b"").strip()
    common = os.path.normpath(os.path.join(git, os.fsdecode(shared))) if shared else git
    known = ref.startswith("refs/heads/") and ref != "refs/heads/.invalid"  # The latter stands in for reftable.
    commit = moved = None
    for line in reversed((_read_small(os.path.join(git, "logs/HEAD"), 16384, tail=True) or b"").splitlines()):
        match = _REFLOG.search(line)
        days = _age(now, int(match[1])) if match else None
        if days is None:
            continue
        moved = days if moved is None else moved
        if (match[2] or b"").startswith(_COMMITS):
            commit = days
            break
    # Without a reflog the time of the branch file is the closest thing to a commit time.
    written = _age(now, _mtime(os.path.join(common, ref))) if known and ".." not in ref else None
    packed = False
    if known and written is None:
        refs = _read_small(os.path.join(common, "packed-refs"), 1 << 20) or b""
        packed = any(line.endswith(b" " + ref.encode("utf-8", "replace")) for line in refs.splitlines())
    index = _age(now, _mtime(os.path.join(git, "index")))
    latest = _least(commit, moved, written, index)
    return {
        "root": root, "name": _text(os.path.basename(root), 60), "branch": _text(ref[11:], 60) if known else "",
        "detached": not ref, "has_commits": commit is not None or written is not None or packed or not ref,
        "last_commit_days": written if commit is None else commit,
        "commit_time_source": "reflog" if commit is not None else "ref_mtime" if written is not None else "",
        "index_days": index, "last_activity_days": latest,
        "activity": ("unknown" if latest is None else "active_7d" if latest <= 7 else "recent_30d" if latest <= 30
                     else "quiet_90d" if latest <= 90 else "dormant_90d"),
    }


class _Run:
    """What every item of one scan shares. Neighbours often sit in the same repository."""

    def __init__(self, now, mounts):
        self.now, self.mounts, self._repos, self._around = now, mounts, {}, {}

    def repo(self, root):
        if root not in self._repos:
            self._repos[root] = read_git_activity(root, now=self.now, mounts=self.mounts)
        return self._repos[root]

    def around(self, path):
        """(repository, draft folder) that hold path."""
        folder = os.path.dirname(path)
        if folder not in self._around:
            self._around[folder] = _enclosing(folder, self)
        return self._around[folder]


def _git_text(repo):
    at = f"在 {repo['branch']} 分支" if repo["branch"] else "处于游离提交" if repo["detached"] else "分支未知"
    days, index = repo["last_commit_days"], repo["index_days"]
    if days is not None:
        when = f"{'最近提交' if repo['commit_time_source'] == 'reflog' else '分支更新'}是{_ago(days)}"
        if index is not None and index < days:
            when += f"，暂存区{_ago(index)}有过变动"
    else:
        when = f"暂存区{_ago(index)}有过变动" if index is not None else "提交时间未知"
    return f"Git 工程「{repo['name']}」{at}，{when}"


# ---------------------------------------------------------------------------
# Creative projects. One bounded walk finds these, the repositories and inner caches.
# ---------------------------------------------------------------------------
class _Survey:
    def __init__(self):
        self.repos, self.projects, self.masters, self.raw, self.layers, self.caches = [], [], [], [], [], []
        self.repo_count = self.project_count = self.folders = 0
        self.reason, self.depth_limited = "", False

    def stop(self, reason):
        self.reason = self.reason or reason

    def project(self, tool, path, days, name=None):
        self.project_count += 1
        name = _text(name or os.path.basename(path), 60)
        self.projects.append({"tool": tool, "name": name, "path": path, "days": days})
        self.projects.sort(key=lambda p: 10**6 if p["days"] is None else p["days"])
        del self.projects[LIST_LIMIT:]


def _draft_days(folder, now):
    """Age of a Jianying or CapCut draft, or None if there is none. Its content stays unread."""
    newest = 0
    for name in _DRAFT_FILES:
        try:
            st = os.lstat(os.path.join(folder, name))
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and st.st_size:
            newest = max(newest, st.st_mtime)
    return _age(now, newest) if newest else None


def _is_master(low):
    """A finished film, or the complete layer it was assembled from, by the name of the file."""
    return low.endswith(_VIDEO) and bool(_MASTER_NAME.search(low) or fnmatch.fnmatchcase(low, MASTER_GLOB))


def _has_media(folder):
    try:
        with os.scandir(folder) as entries:
            return any(e.name.casefold().endswith(_VIDEO) for _, e in zip(range(50), entries))
    except OSError:
        return False


def _add_draft(out, folder, days):
    tool = "CapCut" if "/capcut/" in _key(folder) else "剪映"
    out.project(tool, folder, days)
    for rel in targeted_cleanup._DRAFT_CACHES:
        path = os.path.join(folder, rel)
        try:
            if stat.S_ISDIR(os.lstat(path).st_mode) and os.listdir(path):
                out.layers.append((path, "草稿预合成缓存"))
        except OSError:
            pass


def _survey(root, device, deadline, run):
    """Names only, at most MAX_DEPTH levels down. Skips links, other volumes, placeholders and private folders."""
    out, now = _Survey(), run.now
    queue, visited = deque([(root, 0, False, False)]), set()
    entries_seen = 0
    while queue:
        folder, depth, in_repo, in_project = queue.popleft()
        if time.monotonic() >= deadline:
            out.stop("budget")
            break
        if out.folders >= MAX_FOLDERS or entries_seen >= MAX_ENTRIES:
            out.stop("entry_limit")
            break
        dirs, files = [], []
        try:
            st = os.lstat(folder)
            if st.st_dev != device or (st.st_dev, st.st_ino) in visited or not stat.S_ISDIR(st.st_mode):
                continue
            if _dataless(st):
                out.stop("dataless")
                continue
            visited.add((st.st_dev, st.st_ino))
            out.folders += 1
            with os.scandir(folder) as entries:
                for n, entry in enumerate(entries, 1):
                    entries_seen += 1
                    if n > FOLDER_ENTRIES:
                        out.stop("entry_limit")
                        break
                    if not n & 127 and time.monotonic() >= deadline:
                        out.stop("budget")
                        break
                    if entry.name == ".git":
                        in_repo = True
                        out.repo_count += 1
                        if time.monotonic() >= deadline:
                            out.stop("budget")
                            break
                        repo = run.repo(folder) if len(out.repos) < LIST_LIMIT else None
                        if repo:
                            out.repos.append(repo)
                    elif entry.is_symlink():
                        continue
                    elif entry.is_dir(follow_symlinks=False):
                        dirs.append(entry.name)
                    else:
                        files.append(entry.name)
        except OSError:
            out.stop("read_error")

        if not {f.casefold() for f in files}.isdisjoint(_DRAFT_FILES):
            days = _draft_days(folder, now)
            if days is not None:
                _add_draft(out, folder, days)
                continue  # Everything below belongs to this draft.
        for name in sorted(files):
            low = _fold(name)
            tool = _PROJECT_FILES.get(os.path.splitext(low)[1])
            path = os.path.join(folder, name)
            if tool:
                in_project = True
                out.project(tool, path, _age(now, _mtime(path)))
            elif len(out.masters) < LIST_LIMIT and _is_master(low):
                out.masters.append(path)
        for name in sorted(dirs):
            low, path = _fold(name), os.path.join(folder, name)
            if low in _LAYERS:
                out.layers.append((path, _LAYERS[low]))
            elif low in _PROXIES and (in_project or _has_media(path)):
                out.layers.append((path, "代理媒体"))
            elif low.endswith(".fcpbundle"):
                try:
                    inner = [_mtime(e.path) for _, e in zip(range(50), os.scandir(path))]
                except OSError:
                    inner = []
                out.project("FCP", path, _age(now, max([_mtime(path), *inner])))
                queue.append((path, depth, False, True))
            elif (low in _PRUNED or low.endswith(_PACKAGE) or low.endswith("auto-save") or blocked_name(name)
                  or is_library_private(folder, low)):
                continue
            elif low in _CACHES or low.endswith("缓存"):
                if not in_repo or low == ".cache":  # A source folder may well be called cache.
                    out.caches.append(path)
            elif low.startswith("."):
                continue
            else:
                if _MASTER_FOLDER.match(low) and len(out.masters) < LIST_LIMIT:
                    out.masters.append(path)
                elif _RAW_FOLDER.match(low) and len(out.raw) < LIST_LIMIT:
                    out.raw.append(path)
                below = depth if low in _PASS_THROUGH else depth + 1
                if below > MAX_DEPTH:
                    out.depth_limited = True
                else:
                    queue.append((path, below, in_repo, in_project))
    return out


def is_library_private(folder, low):
    """Mail, Messages and the like. Their names alone already lie outside what may be listed."""
    return os.path.basename(folder).casefold() == "library" and low in (
        "keychains", "messages", "mail", "cookies", "safari", "accounts")


def _enclosing(here, run):
    """The nearest repository and draft at or above a folder. A home or volume under Git proves nothing."""
    repo = draft = None
    for _ in range(12):
        if here in ("/", scan_safety.HOME_STR) or os.path.dirname(here) in ("/", "/Volumes", "/Users"):
            break
        if draft is None and _draft_days(here, run.now) is not None:
            draft = here
        if repo is None and os.path.lexists(os.path.join(here, ".git")):
            repo = run.repo(here)
        here = os.path.dirname(here)
    return repo, draft


def _rule_label(path):
    """(label, note, source) if a targeted cleanup rule names exactly this path."""
    for kind in (targeted_cleanup.DEEP, targeted_cleanup.RENDER):
        try:
            rule = targeted_cleanup.classify(kind, path)
        except (targeted_cleanup.Refused, OSError):
            continue
        return rule["label"], rule["warning"], "cleanup_rules"
    return None


# ---------------------------------------------------------------------------
# One item
# ---------------------------------------------------------------------------
class _Case:
    def __init__(self, item, number, stamp):
        self.item = item if isinstance(item, dict) else {}
        path = self.item.get("path")
        self.path = path if isinstance(path, str) and path.startswith("/") and "\0" not in path else ""
        self.id = re.sub(r"[^A-Za-z0-9_]", "_", str(self.item.get("id") or f"item_{number:02d}"))[:40]
        self.stamp = stamp
        self.evidence, self.kinds = [], Counter()
        self.reason, self.skipped = "", ""  # Why the folder was not read to the end, or not at all.
        self.survey = _Survey()
        self.location = ""
        self.memory = self.repo = self.draft = self.layer = self.cache = self.growth = None
        self.logical = None
        self.intent, self.kept, self.memory_failed = "unmarked", False, False
        safety = self.item.get("safety")
        self.safety = safety if isinstance(safety, dict) else None
        days = self.item.get("newest_age_days")
        self.days = days if type(days) is int and days >= 0 else None
        self.partial = bool(self.item.get("partial"))

    def add(self, kind, summary, source, trust="high", counter=False):
        self.kinds[kind] += 1
        n = self.kinds[kind]
        self.evidence.append({"id": f"ev_{self.id}_{kind}" + (f"_{n}" if n > 1 else ""), "kind": kind, "source": source,
                              "trust_level": trust, "summary": _text(summary, 300), "collected_at": self.stamp,
                              "is_counter": counter})

    def has(self, kinds):
        return any(self.kinds[k] for k in kinds)

    def first(self, *kinds):
        return next((e["summary"] for k in kinds for e in self.evidence if e["kind"] == k), "")

    def inner(self, path):
        """A path inside this item, with its size if the scan measured it."""
        if path == self.path:
            return _text(os.path.basename(path), 80)
        size = next((s.get("size_human") for s in self.item.get("sub_items") or ()
                     if isinstance(s, dict) and s.get("path") == path), "")
        name = path[len(self.path) + 1:] if path_is_same_or_inside(path, self.path) else path
        name, parts = shown_path(name), name.split("/")
        if len(parts) > 3 and name.endswith(parts[-1]):
            name = "…/" + "/".join(parts[-2:])
        return _text(name, 80) + (f"（{size}）" if size else "")

    # Evidence the scan already holds ------------------------------------------------------
    def read_safety(self):
        if self.safety is None:
            if self.path and scan_safety._RECOVERY_RE.match(_key(self.path)):
                self.add("recovery", _REASONS[0][2], "scan_safety", counter=True)
            else:
                self.add("no_safety_check", "这一项还没有依赖与占用的核对结果", "scan_item", counter=True)
            return
        for key, kind, text in (("launchd_refs", "launchd", "启动项 {}引用了这里"),
                                ("symlink_refs", "symlink", "软链 {}指向这里"),
                                ("active_procs", "process", "进程 {}正在使用或引用这里")):
            refs = list(dict.fromkeys(_text(shown_path(str(r)), 80) for r in self.safety.get(key) or ()))
            if refs:
                names = "、".join(refs[:3]) + (f" 等 {len(refs)} 项" if len(refs) > 3 else " ")
                self.add(kind, text.format(names), "scan_safety", counter=True)
        for part in str(self.safety.get("hard_reason") or "").split("；") if self.safety.get("hard_protected") else ():
            part = part.strip("。 ")
            if not part or part.startswith(_STRUCTURED):
                continue
            kind, text = next(((k, t) for words, k, t in _REASONS if words in part), ("", ""))
            if not kind:
                user = SENTINEL in part or part.startswith(("已由你设为保护", "内含你设为保护"))
                kind, text = ("user_guard" if user else "guard"), part
                self.kept = self.kept or (user and not part.startswith("内含"))
            if not self.kinds[kind]:
                self.add(kind, text, "scan_safety", counter=True)

    def read_location(self):
        self.location = _location(self.path)
        if self.location:
            self.add("location", f"这是{_spaced(self.location)}", "path_convention", "medium")

    def read_age(self):
        if self.partial:
            self.add("partial_scan", "扫描没有完整读取这一项，大小和时间只代表已读到的部分", "scan_item", counter=True)
        if self.days is not None and self.days <= 30:
            self.add("recent_write", f"最近一次写入是{_ago(self.days)}", "scan_item", "medium", counter=True)
        elif self.days is not None and self.days > 90 and not self.partial:
            self.add("silent", f"已有 {self.days} 天没有新写入", "scan_item", "medium")

    def read_growth(self, rows):
        hits = [r for r in rows if path_is_same_or_inside(r[0], _key(self.path))]
        if hits:
            # The rows may nest, so they are never added up.
            _, path, delta = max(hits, key=lambda r: r[2])
            place = "这里" if _key(path) == _key(self.path) else f"其中的「{self.inner(path)}」"
            self.growth = f"两次索引记录之间，{place}增长了 {fmt_bytes(delta)}"
            self.add("growth", self.growth, "disk_index", "medium")

    def read_models(self, members):
        mine = _key(self.path)
        for key, m in members:
            if not (path_is_same_or_inside(key, mine) or path_is_same_or_inside(mine, key)):
                continue
            name, refs = _text(m.get("name") or os.path.basename(key), 60), m.get("code_refs") or []
            if (m.get("sharing") or {}).get("is_shared_blob_host"):
                self.add("shared_model", f"模型 {name} 的数据被其他模型目录用软链共用", "model_refs", counter=True)
            if refs:
                place = _text(shown_path(str(refs[0][0])), 80)
                self.add("model_ref", f"模型 {name} 在代码中有 {len(refs)} 处引用，如 {place}", "model_refs", counter=True)
            elif not self.kinds["model_no_ref"]:
                self.add("model_no_ref", f"模型 {name} 在代码中没有搜到引用" + ("" if m.get("code_complete") else "，且没有搜完")
                         + "，这不代表没有依赖", "model_refs", "low")

    def read_memory(self, index, moment, deadline):
        if index is None:
            self.memory_failed = True
            self.add("memory_unreadable", "你的标记文件无法读取，暂时按未知处理", "user_memory", counter=True)
            return
        found = user_memory.resolve_memory_for_path(self.path, memories=index, now=moment, deadline=deadline,
                                                    persist_invalidation=False)
        if not found:
            return
        self.memory = found
        day = found["created_at"][:10]
        below = [_text(shown_path(p), 80) for p in found["kept_below"]]
        if below:
            self.add("user_memory", f"里面有你标记为长期保留的 {'、'.join(below[:3])}", "user_memory", counter=True)
        if found["relation"] == "contains":
            return
        if not found["effective"]:
            self.add("memory_void", f"你在 {day} 做的标记暂不生效：{found['reason']}", "user_memory", counter=True)
            return
        self.intent = found["intent"]
        if self.intent == user_memory.KEEP:
            self.kept = True
            where = f"上级 {_text(shown_path(found['display_path']), 80)}" if found["inherited"] else "这里"
            text = f"你在 {day} 把{where}标记为长期保留" + (f"（{found['reason']}）" if found["reason"] else "")
            self.add("user_memory", text, "user_memory", counter=True)
        elif self.intent == user_memory.ARCHIVE:
            self.add("user_memory", f"你在 {day} 标记为准备归档", "user_memory")
        else:
            self.add("user_memory", f"你在 {day} 确认不再需要这里，之后没有新写入", "user_memory")

    # Evidence from disk -------------------------------------------------------------------
    def read_disk(self, deadline, run):
        """One bounded look. May run again with more time, so it only fills self.survey and friends."""
        now = run.now
        self.reason = self.skipped = ""
        if not self.path:
            self.skipped = "invalid_item"
        elif _is_network(self.path, run.mounts):
            self.skipped = "network_volume"
        elif is_blocked_sensitive_path(self.path):
            self.skipped = "private_folder"
        if self.skipped:
            return
        try:
            st = os.lstat(self.path)
        except OSError:
            self.reason = "missing"
            return
        if _dataless(st):
            self.skipped = "dataless"
        elif stat.S_ISLNK(st.st_mode):
            self.skipped = "symlink"
        elif (self.path.startswith(("/System/", "/usr/", "/Library/", "/Applications/"))
              or _key(self.path).endswith(_PACKAGE)):
            self.skipped = "system_or_package"
        if self.skipped:
            return
        self.repo, self.draft = run.around(self.path)
        name, low = os.path.basename(self.path), _fold(os.path.basename(self.path))
        self.layer = _rule_label(self.path)
        if stat.S_ISDIR(st.st_mode):
            self.survey = _survey(self.path, st.st_dev, deadline, run)
            self.reason = self.survey.reason
            if low.endswith(".fcpbundle"):
                self.survey.project("FCP", self.path, _age(now, st.st_mtime))
            if not self.layer and (low in _LAYERS or low in _PROXIES and (self.draft or _has_media(self.path))):
                self.layer = (_LAYERS.get(low, "代理媒体"), "", "filesystem")
            if _MASTER_FOLDER.match(low):
                self.survey.masters.insert(0, self.path)
            elif _RAW_FOLDER.match(low):
                self.survey.raw.insert(0, self.path)
        elif stat.S_ISREG(st.st_mode):
            self.logical = st.st_size
            tool = _PROJECT_FILES.get(os.path.splitext(low)[1])
            if tool:
                self.survey.project(tool, self.path, _age(now, st.st_mtime), name)
            elif _is_master(low) or low.endswith(_VIDEO) and _MASTER_FOLDER.match(
                    _fold(os.path.basename(os.path.dirname(self.path)))):
                self.survey.masters.append(self.path)

    def read_largest(self):
        """The largest files are known from the scan, however deep they lie."""
        s = self.survey
        for row in self.item.get("largest_files") or () if self.item.get("is_dir") and self.path else ():
            name = row.get("name") if isinstance(row, dict) else None
            if not isinstance(name, str) or any(blocked_name(p) for p in name.split("/")):
                continue
            path, low, days = os.path.join(self.path, name), _fold(os.path.basename(name)), row.get("age_days")
            tool = _PROJECT_FILES.get(os.path.splitext(low)[1])
            if tool and all(p["path"] != path for p in s.projects):
                s.project(tool, path, days if type(days) is int and days >= 0 else None)
            elif _is_master(low) and path not in s.masters:
                s.masters.append(path)

    def report_disk(self):
        self.read_largest()
        s = self.survey
        repos = sorted(s.repos, key=lambda r: 10**6 if r["last_activity_days"] is None else r["last_activity_days"])
        fresh = [r for r in repos if r["activity"] in ("active_7d", "recent_30d")]
        for repo in (fresh[:3] or repos[:1]):
            self.add("git_activity", _git_text(repo), "git", counter=repo in fresh)
        if s.repo_count > 1:
            self.add("git_count", f"里面共有 {s.repo_count} 个 Git 工程，其中 {len(fresh)} 个近 30 天有活动", "git",
                     counter=bool(fresh))
        if self.repo:
            self.add("git_parent", "位于" + _git_text(self.repo), "git",
                     counter=self.repo["activity"] in ("active_7d", "recent_30d"))
        for tool in dict.fromkeys(p["tool"] for p in s.projects):
            rows = [p for p in s.projects if p["tool"] == tool]
            newest, kind = rows[0], "草稿" if tool in ("剪映", "CapCut") else "工程"
            more = "" if s.project_count <= LIST_LIMIT else "以上"
            when = (f"如「{newest['name']}」" if newest["days"] is None
                    else f"最近改动的是「{newest['name']}」，{_ago(newest['days'])}")
            self.add("creative_project", f"有 {len(rows)} 个{more}{_spaced(tool)}{kind}，{when}", "filesystem",
                     counter=True)
        if self.draft:
            self.add("creative_parent", f"属于剪映草稿「{_text(os.path.basename(self.draft), 60)}」", "filesystem",
                     counter=True)
        if s.masters:
            names = ["这个文件夹" if m == self.path and self.item.get("is_dir") else self.inner(m) for m in s.masters]
            self.add("master", f"按名称判断含成片或母版{_names(names)}", "filesystem", "medium", counter=True)
        if s.raw:
            names = ["这个文件夹" if m == self.path else self.inner(m) for m in s.raw]
            self.add("source_material", f"按名称判断含原始素材{_names(names)}", "filesystem", "medium", counter=True)
        if self.layer:
            label, note, source = self.layer
            self.add("regenerable", f"位置和名称符合「{label}」，{note or '重新渲染可再次生成'}", source, "medium")
        elif "/library/caches/" in _key(self.path):
            self.cache = True
            self.add("cache_folder", "按系统约定，这类内容通常可以重建，但个别应用会在这里存放状态", "filesystem", "low")
        if s.layers:
            labels = "、".join(dict.fromkeys(label for _, label in s.layers))
            self.add("inner_layers", f"内部有可重新生成的中间层{_names([self.inner(p) for p, _ in s.layers])}，属于{labels}",
                     "filesystem", "medium")
        if s.caches:
            self.add("inner_caches", f"内部有独立的缓存目录{_names([self.inner(p) for p in s.caches])}", "filesystem", "low")
        texts = {"network_volume": "位于网络盘，没有读取内部", "private_folder": "属于私密目录，没有读取内部",
                 "dataless": "内容在 iCloud，本机只有占位，没有触发下载", "symlink": "这是软链，没有进入它指向的位置",
                 "budget": "限时内没有查完内部", "entry_limit": "条目太多，没有查完内部",
                 "read_error": "有部分文件夹无法读取", "missing": "现在已找不到这个路径"}
        gap = self.skipped or self.reason
        if gap in texts:
            self.add("coverage_gap", texts[gap], "local_context", counter=True)

    # Conclusions --------------------------------------------------------------------------
    def project_days(self):
        s = self.survey
        return _least(*(p["days"] for p in s.projects), *(r["last_activity_days"] for r in s.repos),
                      self.repo and self.repo["last_activity_days"])

    def dimensions(self):
        s, worked = self.survey, self.project_days()
        days = _least(worked, self.days)
        project = bool(s.projects or s.repos or self.repo or self.draft)
        if self.kinds["process"]:
            usage = "active"
        elif self.has(_SYSTEM) and not self.has(("launchd", "symlink")):
            usage = "unknown"  # An application is written to by updates, not by use.
        elif days is not None and days <= 7:
            usage = "active"
        elif (days is not None and days <= 30) or self.has(
                ("launchd", "symlink", "recovery", "model_ref", "shared_model")):
            usage = "recently_referenced"
        else:
            usage = "dormant" if days is not None and days > 90 and not self.partial else "unknown"

        archived = bool(self.path) and any(_ARCHIVE_NAME.search(_fold(p))
                                           for p in targeted_cleanup._own_parts(self.path))
        # Copying a delivered project refreshes the folder, not the project. Its own files decide.
        worked = self.days if worked is None else worked
        if self.has(_SYSTEM) or worked is None:
            stage = "unknown"
        elif archived:  # A name against fresh work settles nothing.
            stage = "archived" if worked > 30 else "unknown"
        elif project and s.masters:
            stage = "delivering" if worked <= 30 else "delivered"
        else:
            stage = "in_production" if project and worked <= 30 else "unknown"

        if self.has(_DEPENDENCY | _SYSTEM | {"model_ref"}):
            role = "runtime_dependency"
        elif s.masters:
            role = "master"
        elif self.layer:
            role = "cache" if "缓存" in self.layer[0] else "derivative"
        elif project or s.raw:
            role = "source_material"  # Project files and source code cannot be rendered again either.
        else:
            role = "cache" if self.cache else "unknown"
        locked = self.locked()
        return {
            "usage_state": usage, "project_stage": stage, "content_role": role,
            "recoverability": "regenerable" if self.layer and not s.masters and not locked else "unknown",
            "user_intent": "keep_long_term" if self.kept else self.intent,
            "action_permission": self.permission(locked, usage),
        }

    def locked(self):
        return bool(self.kept or (self.memory and self.memory["kept_below"]) or self.kinds["process"]
                    or self.kinds["recovery"] or (self.safety or {}).get("hard_protected"))

    def permission(self, locked, usage):
        """Repeats what the scan decided or less. A mark that something is obsolete adds nothing."""
        if locked:
            return "forbidden"
        if self.safety is None or self.safety.get("hard_protected") is not False or self.memory_failed or self.partial:
            return "view_only"
        if self.item.get("can_trash") is True and self.item.get("recommended_action") == "trash":
            return "specific_action"
        if (self.item.get("can_offload") is True and self.item.get("recommended_action") == "move_external"
                and usage != "active" and not self.survey.projects and not self.draft):
            return "verifiable_archive"
        return "view_only"

    def badge(self, dims):
        s, fresh = self.survey, [r for r in self.survey.repos if r["activity"] in ("active_7d", "recent_30d")]
        around = self.repo and self.repo["activity"] in ("active_7d", "recent_30d")
        hard = bool((self.safety or {}).get("hard_protected"))
        if self.kept:
            return "kept"
        if self.has(_DEPENDENCY):
            return "dependency"
        if self.has(_SYSTEM):
            return "system"
        if self.has(("process", "owner_running")):
            return "in_use"
        if self.skipped == "dataless":
            return "cloud"
        if self.kinds["model_ref"]:
            return "model"
        if self.memory and self.memory["kept_below"]:
            return "guarded"
        if fresh and len(fresh) > s.project_count:
            return "git"
        if self.intent == user_memory.OBSOLETE and not hard:
            return "obsolete"
        if self.intent == user_memory.ARCHIVE and not hard:
            return "archive"
        if self.layer and not hard and not s.masters:
            return "regenerable"
        if s.projects or s.masters or self.draft:
            return "creative"
        if fresh or around:
            return "git"
        if hard:
            return "guarded"
        if self.cache:
            return "regenerable"
        if dims["usage_state"] == "dormant":
            return "dormant"
        return "unfinished" if self.reason else "unknown"

    def insight(self, badge):
        """One or two sentences, each taken from the evidence above."""
        s = self.survey
        quiet = f"虽然{self.first('silent')}，" if self.kinds["silent"] else ""
        refs = "，".join(filter(None, (self.first("launchd"), self.first("symlink"), self.first("process"))))
        measured = {c.get("path") for c in self.item.get("sub_items") or () if isinstance(c, dict)}
        review = sorted(s.caches + [p for p, _ in s.layers], key=lambda p: (p not in measured, p.count("/"), p))
        inner = f"内部的{_names([self.inner(p) for p in review], 2)}可以单独审阅。" if review else ""
        if badge == "kept":
            return (self.first("user_memory") or self.first("user_guard")) + "。" + (f"{refs}。" if refs else inner)
        if badge == "dependency":
            why = self.first("recovery", "sensitive", "app_state", "shared_model")
            if not why and self.kinds["service_tree"]:
                where = self.first("location")
                why = (f"{where}，但保护规则把它算作运行环境，挪动后相关程序可能出错" if where.endswith("缓存目录")
                       else f"{where}，挪动后它可能无法启动或丢失数据" if where else self.first("service_tree"))
            text = f"{quiet}{why or self.first('location')}"
            text += f"。{refs}" if why or self.location else refs
            text = text.strip("。") if not refs else text
            return f"{text}，请整体保留。" + inner
        if badge in ("system", "in_use", "guarded"):
            why = [self.first("location")] if badge != "guarded" or self.location else []
            if badge != "system" or not self.location:
                why.append(self.first("user_memory", "process", "owner_running", "system_root", "app_bundle",
                                      "workspace", "alias", "app_state", "user_guard", "guard"))
            elif self.kinds["process"]:
                why.append(self.first("process"))
            extra = self.first("git_activity", "creative_project", "master") if badge == "guarded" else ""
            return "，".join(filter(None, why)) + "，请保留。" + (f"{extra}。" if extra else "")
        if badge == "cloud":
            return "内容在 iCloud，本机只有占位，几乎不占空间。"
        if badge == "model":
            return f"{quiet}{self.first('model_ref')}，换掉或删除前先确认这些代码。"
        if badge == "git":
            repo = self.first("git_activity", "git_parent")
            return f"{repo}。" + (f"{self.first('git_count')}。" if self.kinds["git_count"] else inner)
        if badge in ("obsolete", "archive"):
            extra = self.first("creative_project", "master", "source_material")
            return f"{self.first('user_memory')}。" + (f"不过{extra}，请再看一眼。" if extra else "操作前仍会重新核对依赖和占用。")
        if badge == "creative":
            first = self.first("creative_project", "creative_parent", "master")
            second = self.first("master") if self.kinds["creative_project"] else ""
            if second:
                second += "，请先确认是否还会返工。" if self.kinds["silent"] else "。"
            return f"{first}。{second or inner}"
        if badge == "regenerable":
            text = self.first("regenerable") or "，".join(
                filter(None, (self.first("location"), self.first("cache_folder"))))
            caution = "清理前仍需核对占用" + ("，也要确认源工程还在" if self.layer and "缓存" not in self.layer[0] else "")
            return f"{text}。{caution}。" + (inner if not self.layer else "")
        extra = f"{self.growth}，" if self.growth else ""
        fact = self.first("git_activity", "source_material", "silent", "recent_write", "model_no_ref")
        gap = f"{self.first('coverage_gap')}，" if self.kinds["coverage_gap"] else ""
        return f"{fact + '，' if fact else ''}{extra}{gap}{NO_EVIDENCE}" + inner

    def metrics(self, mounts):
        action = self.item.get("recommended_action")
        target = self.item.get("recommended_volume")
        if action == "move_external" and isinstance(target, str) and target and _is_network(target, mounts):
            action = "archive"  # A share only ever receives a copy.
        item = self.item if self.logical is None else {"logical_bytes": self.logical, **self.item}
        return space_metrics.build_space_metrics(item, action if action in space_metrics.ACTIONS else "keep")

    def finish(self, mounts):
        self.report_disk()
        dims = self.dimensions()
        self.badge_key = self.badge(dims)
        gap = self.reason or self.skipped
        return {**self.item, "evidence": self.evidence, "dimensions": dims, "space_metrics": self.metrics(mounts),
                "offline_badge": BADGES[self.badge_key], "offline_insight": self.insight(self.badge_key),
                "offline_coverage": {"complete": not gap, "reason": gap, "depth_limited": self.survey.depth_limited}}


# ---------------------------------------------------------------------------
# The whole scan
# ---------------------------------------------------------------------------
def _growth_map(rows):
    out = []
    for r in rows or ():
        if isinstance(r, dict) and isinstance(r.get("path"), str) and type(r.get("delta")) is int and r["delta"] > 0:
            out.append((_key(r["path"]), r["path"], r["delta"]))
    return out


def _model_map(groups):
    return [(_key(m["path"]), m) for g in groups or () if isinstance(g, dict)
            for m in g.get("members") or () if isinstance(m, dict) and isinstance(m.get("path"), str)]


def _budget(value):
    return min(30.0, max(0.0, float(value))) if type(value) in (int, float) and math.isfinite(value) else BUDGET_SEC


def enrich_scan_items(items, *, memory_path=None, growth_rows=None, model_groups=None, budget_sec=BUDGET_SEC):
    """{"items": [...], "offline_profile": {...}}. The input is left as it is.

    Each item is returned with evidence, dimensions, space_metrics, offline_badge,
    offline_insight and offline_coverage added. growth_rows are rows of inspect_growth_diff and
    model_groups those of model_duplicates.

    Dependencies and marks are always evaluated. Only the look inside folders is cut short when
    the budget runs out, and whatever was cut reports complete False.
    """
    started, budget = time.monotonic(), _budget(budget_sec)
    deadline, now = started + budget * 0.92, time.time()  # The rest is for putting the answer together.
    moment = dt.datetime.fromtimestamp(now, BEIJING)
    mounts, stamp = _mounts(), moment.isoformat(timespec="seconds")
    memory_status = "ok"
    try:
        index = user_memory.MemoryIndex(user_memory.load_memories(memory_path))
    except (OSError, ValueError):
        index, memory_status = None, "unreadable"
    growth, models = _growth_map(growth_rows), _model_map(model_groups)

    cases = [_Case(item, n, stamp) for n, item in enumerate(items, 1)]
    marks_until = started + budget * 0.3  # Verifying an obsolete mark may walk a large tree.
    for case in cases:
        case.read_safety()
        case.read_age()
        if case.path:
            case.read_location()
            case.read_growth(growth)
            case.read_models(models)
            # A mark on a share still counts, but nothing is searched for later writes there.
            case.read_memory(index, moment, 0 if _is_network(case.path, mounts) else marks_until)

    # A first round gives everyone an equal share, so one huge folder cannot use up the time of
    # all. What is left over then goes to the unfinished ones.
    waiting, run = cases, _Run(now, mounts)
    for _ in range(ROUNDS):
        again = []
        for n, case in enumerate(waiting):
            clock = time.monotonic()
            share = clock + (deadline - clock) / (len(waiting) - n)
            if clock >= deadline:
                case.reason = "budget"
                continue
            before = case.survey
            case.read_disk(share, run)
            if case.reason and case.survey.folders < before.folders:
                case.survey = before  # The second look got less far than the first.
            if case.reason == "budget":
                again.append(case)
        waiting = again

    rows = [case.finish(mounts) for case in cases]
    return {"items": rows, "offline_profile": _profile(cases, rows, memory_status, index, budget, started, stamp)}


def _profile(cases, rows, memory_status, index, budget, started, stamp):
    repos, projects = {}, {}
    for case in cases:
        for repo in (*case.survey.repos, *([case.repo] if case.repo else [])):
            repos[_key(repo["root"])] = repo
        for p in case.survey.projects:
            projects[_key(p["path"])] = p
        if case.draft:
            projects.setdefault(_key(case.draft), {"tool": "剪映", "name": _text(os.path.basename(case.draft), 60),
                                                   "path": case.draft, "days": None})
    active = sorted((r for r in repos.values() if r["activity"] in ("active_7d", "recent_30d")),
                    key=lambda r: r["last_activity_days"])
    creative = sorted(projects.values(), key=lambda p: 10**6 if p["days"] is None else p["days"])
    extra = sum(max(0, c.survey.project_count - len(c.survey.projects)) for c in cases)

    hard = [(c, r) for c, r in zip(cases, rows) if r["dimensions"]["action_permission"] == "forbidden"]
    reasons = Counter(label for c, _ in hard for label in {_REASON_LABELS[k] for k in _REASON_LABELS if c.kinds[k]})
    held = sum(r["space_metrics"]["allocated_bytes"] or 0 for _, r in hard)
    regenerable = [r for c, r in zip(cases, rows) if c.badge_key == "regenerable"]
    skipped = Counter(c.skipped for c in cases if c.skipped)
    cut = Counter(c.reason for c in cases if c.reason)
    examined = sum(not c.skipped and (not c.reason or c.survey.folders > 0) for c in cases)

    hard_text = "没有发现必须保留的依赖" if not cut else "已查部分没有发现必须保留的依赖"
    if hard:
        hard_text = (f"{len(hard)} 项共 {fmt_bytes(held)} 需要保留，主要是"
                     + "、".join(f"{label} {n} 项" for label, n in reasons.most_common(4)))
    headline = [f"识别到 {len(active)} 个近 30 天活跃的代码工程、{len(creative) + extra} 个创作工程", hard_text]
    if cut:
        headline.append(f"{sum(cut.values())} 项没有查完，结论只覆盖已读到的部分")
    marks = [r for r in index.rows if r["status"] == user_memory.ACTIVE] if index else []
    doubtful = {c.memory["id"] for c in cases if c.memory and c.memory["needs_reconfirm"]}
    return {
        "generated_at": stamp,
        "active_project_count": len(active), "git_project_count": len(repos),
        "creative_project_count": len(creative) + extra,
        "active_projects": [{"name": r["name"], "display_path": _place(r["root"]), "branch": r["branch"],
                             "activity": r["activity"], "last_commit_days": r["last_commit_days"],
                             "last_activity_days": r["last_activity_days"]} for r in active[:8]],
        "creative_projects": [{"tool": p["tool"], "name": p["name"], "display_path": _place(p["path"]),
                               "last_change_days": p["days"]} for p in creative[:8]],
        "hard_dependency_summary": {"count": len(hard), "allocated_bytes": held, "reasons": dict(reasons.most_common()),
                                    "text": hard_text},
        "regenerable_candidates": {
            "count": len(regenerable), "note": "占用不等于可释放空间",
            "allocated_bytes": sum(r["space_metrics"]["allocated_bytes"] or 0 for r in regenerable)},
        "memory": {"status": memory_status, "active_count": len(marks), "needs_reconfirm_ids": sorted(doubtful)},
        "coverage": {"complete": not cut, "reason": cut.most_common(1)[0][0] if cut else "", "items_total": len(cases),
                     "items_examined": examined, "items_cut_short": sum(cut.values()), "cut_reasons": dict(cut),
                     "skipped": dict(skipped), "max_depth": MAX_DEPTH, "budget_sec": budget,
                     "elapsed_ms": int((time.monotonic() - started) * 1000)},
        "headline": "；".join(headline) + "。",
    }
