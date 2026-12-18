"""Narrow rules for the review-only cleanup views and their executor.

The views list candidates from the index. safe_executor.py trash-targeted derives
the rule again from kind and path alone, then repeats every check on live data.
Anything that cannot be proven is refused.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from collections import Counter, deque, namedtuple
from contextlib import closing
import fnmatch
import gzip
import json
import os
from pathlib import Path
import plistlib
import re
import sqlite3
import stat
import subprocess
import time
import unicodedata
from urllib.parse import quote
from xml.parsers.expat import ExpatError
from xml.sax.saxutils import escape
import zlib

from apfs_ledger import fmt_bytes
from index_query import Covered, StaleIndex, canonical_path
from path_privacy import blocked_name, shown_path
import scan_safety
from scan_safety import (_PACKAGE_SUFFIXES, MASTER_GLOB, MASTER_HOURS, PARTITION_CACHES, PARTITION_LOCK, SENTINEL, _key,
                         collect_safety_context, evaluate_safety, get_safety_policy, is_package_path,
                         is_partition_state, outer_app, path_is_same_or_inside, protected_glob_match, recent_master,
                         require_native_idle, user_protection)
from scan_tree import file_identity

HOME = Path.home()
TMP_ROOT = Path("/private/tmp")
APPS_DIR = Path("/Applications")
APP_GRAPH = HOME / ".cache/macpulse/app_graph.sqlite"

HOUR, DAY = 3600, 86400
INSTALLER_MIN_BYTES = 20_000_000
LIST_LIMIT = 200
LIST_SECONDS = 25
WALK_LIMIT = 500_000
PROJECT_FILE_LIMIT = 512 * 1024 * 1024
# SF_DATALESS from <sys/stat.h>, plus a bit that other tools have used for the same purpose.
SF_DATALESS = 0x40000000
_ICLOUD_FLAGS = SF_DATALESS | 0x01000000
_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)

RENDER, DEEP, INSTALLERS, MODELS = KINDS = (
    "render_intermediates", "app_deep_caches", "stale_installers", "model_duplicates")

_TEMP_NAMES = ("overlay_chunks", ".render_tmp", "render_tmp", "tmp*")
# Generic names prove nothing. People keep real work in a folder called tmp.
_GENERIC_TEMP = ("scratch", "tmp", "temp")
_WORK_SUFFIXES = (".mov", ".mp4", ".m4v", ".mkv", ".mxf", ".avi", ".webm", ".wav", ".aif", ".aiff", ".mp3", ".m4a",
                  ".flac", ".prproj", ".aep", ".fcpxml", ".fcpxmld", ".fcpbundle", ".drp", ".blend", ".c4d", ".logicx")
_WORK_DAYS, _WORK_BYTES = 14, 100_000_000
# Only what the editor renders again by itself. Algorithm results such as separated
# vocals may come from a paid cloud service and are left out on purpose.
_DRAFT_CACHES = ("Resources/combination", "Resources/proxy", "proxy")
_DRAFT_DAYS = 21
PARTITION_MIN_BYTES = 50_000_000
_JIANYING_CACHES = ("effect", "sticker", "music_cache", "temp")
# The international edition keeps the same layout under its own name.
_JIANYING_DATA = (("Movies/JianyingPro/User Data", "剪映"), ("Movies/CapCut/User Data", "CapCut"))
_JIANYING_DRAFTS = "Projects/com.lveditor.draft"
_CHROME_TMP = ("puppeteer_dev_chrome_profile-", "org.chromium.Chromium.")
_BROWSER_CACHES = (
    ("Google/Chrome", "Chrome", ("chrome",)),
    ("Google/Chrome Canary", "Chrome Canary", ("app:Google Chrome Canary",)),
    ("Google/Chrome Beta", "Chrome Beta", ("app:Google Chrome Beta",)),
    ("Arc", "Arc", ("app:Arc",)),
    ("BraveSoftware/Brave-Browser", "Brave", ("app:Brave Browser",)),
    ("Microsoft Edge", "Edge", ("app:Microsoft Edge",)),
    ("Vivaldi", "Vivaldi", ("app:Vivaldi",)),
)
_UPDATER_SUFFIXES = ("-updater", ".shipit")
_PRUNED_NAMES = {".git", "node_modules", ".venv", "venv", "__pycache__", "site-packages", ".Trash", ".Trashes"}
CLAUDE_WARNING = "删除后下次使用 Claude Cowork/VM 需重下镜像并丢失 VM 内未同步临时文件"
CHROME_STORAGE_GUIDE = "仅供查看。请在 Chrome 打开 chrome://settings/content/all，按站点清理，不提供直接删除。"
PARTITION_STORAGE_GUIDE = "仅供查看。该目录为应用内嵌浏览器网站缓存存储，请在对应应用内清理缓存。"


class Refused(ValueError):
    """A specific condition is not met. The text is shown to the user."""


# ---------------------------------------------------------------------------
# Lexical rules. The only way a path becomes eligible.
# ---------------------------------------------------------------------------
def _fold(name):
    return unicodedata.normalize("NFC", name).casefold()


def _matches(name, patterns):
    name = _fold(name)
    return any(fnmatch.fnmatchcase(name, _fold(p)) for p in patterns)


def _inside(path, parent):
    return path != os.fspath(parent) and path_is_same_or_inside(path, os.fspath(parent))


def _own_parts(path):
    """Components below the volume or account root, whose own name is no evidence."""
    parts = path.split("/")[1:]
    return parts[2:] if parts[0] in ("Volumes", "Users") else parts


def _render_zone(path, temp_dirs):
    if any(_inside(path, d) for d in temp_dirs):
        return True
    if _inside(path, HOME):
        first = path[len(str(HOME)) + 1:].split("/", 1)[0]
        return not first.startswith(".") and first != "Library"
    return path.startswith(("/Volumes/", "/Users/Shared/")) or _inside(path, TMP_ROOT)


def is_render_temp_dir(path):
    norm = os.path.normpath(os.fspath(path))
    k = _key(norm)
    for root in (_key(TMP_ROOT), "/private/tmp", "/tmp"):
        if k == root:
            return False
        if path_is_same_or_inside(k, root):
            rel = k[len(root):].lstrip("/")
            return any(_matches(part, _TEMP_NAMES) for part in rel.split("/") if part)
    return any(_matches(part, _TEMP_NAMES) for part in _own_parts(norm))


def _render_rule(path, policy):
    """An artifact name counts only inside a temporary folder, never on its own.

    overlay_chunks is both: a temporary folder by name and an artifact as a whole.
    """
    temp_dirs = policy["render_temp_dirs"]
    parent, name = os.path.split(path)
    if not _matches(name, policy["render_artifact_globs"]):
        return None
    in_temp = any(_inside(path, d) for d in temp_dirs) or is_render_temp_dir(parent)
    if not in_temp and not _matches(name, _TEMP_NAMES[:3]):
        return None
    if not _render_zone(path, temp_dirs):
        return None
    return dict(group="render", label="渲染中间层", min_age=72 * HOUR, hosts=("render",), is_dir=None, warning="")


def _deep_rule(path):
    parent, name = os.path.split(path)
    support = HOME / "Library/Application Support"
    if path == str(support / "Claude/vm_bundles/claudevm.bundle"):
        return dict(group="claude_vm", label="Claude VM 镜像", min_age=14 * DAY, hosts=("claude",),
                    is_dir=True, warning=CLAUDE_WARNING)
    for data, title in _JIANYING_DATA:
        if parent == str(HOME / data / "Cache") and name in _JIANYING_CACHES:
            return dict(group="jianying", label=f"{title}可再生缓存", min_age=0, hosts=("jianying",), is_dir=True,
                        warning=f"{title}下次使用时会重新下载这些素材")
    if parent == str(TMP_ROOT) and name.startswith(_CHROME_TMP):
        return dict(group="chrome_tmp", label="无头 Chrome 临时目录", min_age=48 * HOUR, hosts=(), is_dir=True,
                    warning="")
    for rel, title, hosts in _BROWSER_CACHES:
        cache = HOME / "Library/Caches" / rel
        if name in ("Cache", "Code Cache") and os.path.dirname(parent) == str(cache):
            return dict(group="chrome_cache" if title == "Chrome" else "browser_cache",
                        label=f"{title} 网页缓存", min_age=0, hosts=hosts, is_dir=True,
                        warning=f"{title} 会在下次浏览时重建缓存")
    # App auto-updater staging caches under ~/Library/Caches/*-updater or *.ShipIt
    if parent == str(HOME / "Library/Caches") and _fold(name).endswith(_UPDATER_SUFFIXES):
        return dict(group="updater_cache", label="应用自动更新缓存", min_age=3 * DAY, hosts=(), is_dir=True,
                    warning="应用需要升级时会重新下载更新包，不影响当前已安装版本与用户数据")
    # Xcode DerivedData per-project build caches & CoreSimulator Caches
    if parent == str(HOME / "Library/Developer/Xcode/DerivedData"):
        return dict(group="xcode_derived", label="Xcode 编译索引缓存", min_age=7 * DAY, hosts=("xcode",), is_dir=True,
                    warning="Xcode 下次打开该项目时会重新编译与建立索引，源码与工程不受影响")
    if path == str(HOME / "Library/Developer/CoreSimulator/Caches"):
        return dict(group="simulator_cache", label="iOS 模拟器临时缓存", min_age=3 * DAY, hosts=("simulator",), is_dir=True,
                    warning="模拟器下次启动时会重建缓存，模拟器设备与数据不受影响")
    return None


def _app_support_cache_rule(path):
    """One top-level pure Chromium/Electron cache directly under ~/Library/Application Support/<App>/<Cache>."""
    parts = path[len(str(HOME)) + 1:].split("/") if _inside(path, HOME) else []
    if len(parts) != 4 or parts[:2] != ["Library", "Application Support"]:
        return None
    if parts[3] not in PARTITION_CACHES:
        return None
    apps = support_apps(parts[2])
    stems = list(dict.fromkeys(Path(p).stem for a in apps for p in (a, os.path.realpath(a))))
    owner = f"（{stems[0]}）" if stems and _fold(stems[0]) != _fold(parts[2]) else ""
    return dict(group="app_support_cache", label=f"{parts[2]} 应用缓存{owner}", min_age=0,
                hosts=tuple(f"app:{n}" for n in stems or [parts[2]]), bundles=apps,
                is_dir=True, warning="应用下次打开时会重建缓存，登录状态与本地数据不受影响")


def _partition_rule(path):
    """One pure cache inside one Electron partition. The partition itself is never eligible."""
    parts = path[len(str(HOME)) + 1:].split("/") if _inside(path, HOME) else []
    if len(parts) != 6 or parts[:2] != ["Library", "Application Support"] or parts[3] != "Partitions":
        return None
    if parts[5] not in PARTITION_CACHES:
        return None
    apps = support_apps(parts[2])
    # A process shows its real path, which may be named differently from the link in /Applications.
    stems = list(dict.fromkeys(Path(p).stem for a in apps for p in (a, os.path.realpath(a))))
    owner = f"（{stems[0]}）" if stems and _fold(stems[0]) != _fold(parts[2]) else ""
    return dict(group="partition_cache", label=f"{parts[2]} 分区网页缓存{owner}", min_age=0,
                hosts=tuple(f"app:{n}" for n in stems or [parts[2]]), bundles=apps,
                is_dir=True, warning="应用下次打开时会重建缓存，登录状态与本地数据不受影响")


def _draft_rule(path):
    """Generated previews of a project that has been idle for three weeks."""
    for data, title in _JIANYING_DATA:
        drafts = str(HOME / data / _JIANYING_DRAFTS)
        if _inside(path, drafts):
            draft, _, rest = path[len(drafts) + 1:].partition("/")
            if rest not in _DRAFT_CACHES:
                return None
            return dict(group="jianying_draft", label=f"{title}陈旧草稿预合成缓存", min_age=_DRAFT_DAYS * DAY,
                        hosts=("jianying",), is_dir=True, project=os.path.join(drafts, draft),
                        warning=f"再次打开该草稿时，{title}需要重新预合成。时间线与原始素材不动")
    parts = path.split("/")
    packages = [i for i, part in enumerate(parts) if part.casefold().endswith(_PACKAGE_SUFFIXES)]
    if len(packages) != 1 or not parts[packages[0]].casefold().endswith(".fcpbundle") or not _render_zone(path, ()):
        return None
    library, inner = packages[0], parts[packages[0] + 1:]
    media = ("Original Media", "Transcoded Media", "Analysis Files")
    render = inner[-1:] == ["Render Files"] and (len(inner) == 2 or len(inner) == 3 and inner[1] not in media)
    if not render and (len(inner) != 3 or inner[1:] != ["Transcoded Media", "Proxy Media"]):
        return None
    return dict(group="fcp_cache", label="FCP 陈旧资源库" + ("渲染文件" if render else "代理媒体"),
                min_age=_DRAFT_DAYS * DAY, hosts=("fcp",), is_dir=True, project="/".join(parts[:library + 1]),
                warning="再次打开该资源库时需要重新" + ("渲染" if render else "生成代理") + "。时间线与原始媒体不动")


InstallerFolder = namedtuple("InstallerFolder", "entry real volume title")


def installer_folders():
    """Downloads and Desktop, and where their files really are.

    volume stays None for a folder kept in the home. A link is followed only if this account
    made it and it leads to a folder on a mounted local disk, never to that disk as a whole.
    It is read again on every call: once it points elsewhere, the old target is out of scope.
    """
    out = []
    for name in ("Downloads", "Desktop"):
        entry = os.fspath(HOME / name)
        real, volume = entry, None
        try:
            link = os.lstat(entry)
            if stat.S_ISLNK(link.st_mode) and link.st_uid == os.getuid():
                target = canonical_path(entry)
                disk = next((v for v in scan_safety._local_volumes() if _inside(target, v)), None)
                st = os.stat(target)
                if disk and stat.S_ISDIR(st.st_mode) and st.st_dev == os.stat(disk).st_dev:
                    real, volume = target, disk
        except OSError:
            pass
        out.append(InstallerFolder(entry, real, volume, f"~/{name}"))
    return out


def _installer_rule(path):
    if not path.casefold().endswith((".dmg", ".pkg")):
        return None
    folder = next((f for f in installer_folders() if _inside(path, f.real)), None)
    if not folder:
        return None
    return dict(group="installer", label="废弃安装包" + (f"（{folder.title}）" if folder.volume else ""),
                min_age=7 * DAY, hosts=(), is_dir=False, warning="", folder=folder)


def _besides_entry(ctx, folder):
    """The link that makes this folder Downloads is no dependency on a file in it. Any other link is."""
    key, entry = _key(folder.real), scan_safety.tilde_path(folder.entry)
    targets = ctx["symlink_targets"]
    return {**ctx, "symlink_targets": {**targets, key: frozenset(targets.get(key, ())) - {entry}}}


def classify(kind, path):
    """The single rule that covers this path, or Refused."""
    policy = get_safety_policy()
    if policy["invalid"]:
        raise Refused("工作室保护配置读取失败")
    if (not isinstance(path, str) or not os.path.isabs(path) or os.path.normpath(path) != path
            or path.startswith("//") or "\0" in path):
        raise Refused("需要原始绝对路径")
    if is_partition_state(_key(path)):
        raise Refused(PARTITION_LOCK)
    rule = None
    if kind == RENDER:
        rule = None if is_package_path(path) else _render_rule(path, policy)
    elif kind == DEEP:
        rule = _deep_rule(path) or _partition_rule(path) or _app_support_cache_rule(path) or _draft_rule(path)
    elif kind == INSTALLERS:
        rule = None if is_package_path(path) else _installer_rule(path)
    if not rule:
        raise Refused("不在定向清理白名单内")
    return rule


def find_rule_kind(path):
    """Return the first targeted cleanup kind in KINDS[:3] matching path, or None."""
    for kind in KINDS[:3]:
        try:
            classify(kind, path)
            return kind
        except Refused:
            continue
    return None


# ---------------------------------------------------------------------------
# Live evidence
# ---------------------------------------------------------------------------
def newest_write(path, reject=None):
    """Physical bytes, entry count and newest write below path, without following links.

    The folder's own mtime says nothing about writes inside existing files, so it
    only counts when there are no files at all. Names of one hard-linked file share its blocks.
    """
    top = os.lstat(path)
    if not stat.S_ISDIR(top.st_mode):
        return {"bytes": top.st_blocks * 512, "files": 1, "newest": top.st_mtime}
    size = files = entries = 0
    newest, folders = None, top.st_mtime
    linked = set()

    def fail(exc):
        raise exc

    for _, dirs, names, fd in os.fwalk(path, onerror=fail, follow_symlinks=False):
        for name in dirs + names:
            entries += 1
            if entries > WALK_LIMIT:
                raise Refused("目录内条目过多，无法完整核对")
            if _fold(name) == SENTINEL:
                raise Refused(f"目录内有 {SENTINEL} 保护标记")
            if reject:
                reject(name)
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if st.st_uid != top.st_uid or st.st_dev != top.st_dev:
                raise Refused("目录内含其他用户的文件或挂载点")
            if stat.S_ISDIR(st.st_mode):
                folders = max(folders, st.st_mtime)
            else:
                files += 1
                if st.st_nlink == 1 or st.st_ino not in linked:
                    size += st.st_blocks * 512
                if st.st_nlink > 1:
                    linked.add(st.st_ino)
                newest = st.st_mtime if newest is None else max(newest, st.st_mtime)
    return {"bytes": size, "files": files, "newest": folders if newest is None else newest}


def generic_temp_root(path):
    """The outermost scratch, tmp or temp folder at or above path, unless a folder that by its
    name only holds render output lies in between. Listing it in render_temp_dirs is no proof
    of its content. The system's own /private/tmp does not count."""
    found, here = None, path
    while here not in ("/", str(TMP_ROOT), str(HOME)) and not os.path.ismount(here):
        if _matches(os.path.basename(here), _TEMP_NAMES[:3]):
            return None
        if _matches(os.path.basename(here), _GENERIC_TEMP):
            found = here
        here = os.path.dirname(here)
    return found


def live_work(folder, now):
    """Media and project files in folder that are recent or large: (count, example name)."""
    count, example, entries = 0, "", 0

    def fail(exc):
        raise exc

    for base, dirs, names in os.walk(folder, onerror=fail, followlinks=False):
        for name in dirs + names:
            entries += 1
            if entries > WALK_LIMIT:
                raise Refused("临时目录内条目过多，无法完整核对")
            key = _fold(name)
            if not key.endswith(_WORK_SUFFIXES) and key not in ("draft_content.json", "draft_info.json"):
                continue
            st = os.lstat(os.path.join(base, name))
            if now - st.st_mtime <= _WORK_DAYS * DAY or st.st_size > _WORK_BYTES:
                count, example = count + 1, example or name
    return count, example


def _needles(name):
    """How project files spell a name: plain, percent-encoded, XML and JSON escaped."""
    out = set()
    for form in ("NFC", "NFD"):
        text = unicodedata.normalize(form, name)
        for value in (text, quote(text), quote(text, safe="/()!'*&+,;=:@$"), escape(text),
                      escape(text, {'"': "&quot;", "'": "&apos;"}), json.dumps(text)[1:-1]):
            out.add(value.encode("utf-8", "surrogateescape").lower())
        out.add(text.lower().encode("utf-16-le", "surrogatepass").lower())
        out.add(text.encode("utf-16-le", "surrogatepass").lower())
    return out


def _file_mentions(path, needles):
    overlap = max(map(len, needles))
    flags_mask = SF_DATALESS | _ICLOUD_FLAGS
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode) or (getattr(st, "st_flags", 0) & flags_mask):
        raise Refused(f"无法核对工程文件 {os.path.basename(path)}")
    fd = os.open(path, os.O_RDONLY | _NOFOLLOW | os.O_NONBLOCK)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or (getattr(fst, "st_flags", 0) & flags_mask):
            raise Refused(f"无法核对工程文件 {os.path.basename(path)}")
    except BaseException:
        os.close(fd)
        raise
    with os.fdopen(fd, "rb") as raw:
        zipped = raw.read(2) == b"\x1f\x8b"
        raw.seek(0)
        source = gzip.GzipFile(fileobj=raw) if zipped else raw  # .prproj is gzipped XML
        tail, total = b"", 0
        while True:
            block = source.read(1 << 20)
            if not block:
                return False
            total += len(block)
            if total > PROJECT_FILE_LIMIT:
                raise Refused(f"工程文件过大，无法核对引用 {os.path.basename(path)}")
            window = tail + block.lower()
            if any(n in window for n in needles):
                return True
            tail = window[-overlap:]


def _project_files(folder):
    with os.scandir(folder) as entries:
        for e in entries:
            name = e.name.casefold()
            if name.endswith(".fcpxmld"):
                yield os.path.join(e.path, "Info.fcpxml")
            elif name.endswith((".fcpxml", ".prproj")) or name in ("draft_content.json", "draft_info.json"):
                yield e.path


def project_reference(path):
    """First project file in the same folder or two levels up that mentions path."""
    needles = _needles(os.path.basename(path))
    folder = os.path.dirname(path)
    for _ in range(3):
        for project in _project_files(folder):
            try:
                if _file_mentions(project, needles):
                    return project
            except (OSError, EOFError, zlib.error) as exc:
                raise Refused(f"无法核对工程文件 {os.path.basename(project)}") from exc
        if folder == os.path.dirname(folder) or os.path.ismount(folder):
            break
        folder = os.path.dirname(folder)
    return None


def processes():
    """(pid, executable, argv) for every process. ps failures propagate."""
    def ps(column):
        proc = subprocess.run(["/bin/ps", "-axo", f"pid=,{column}="], capture_output=True, text=True,
                              errors="replace", timeout=5, check=True)
        rows = (line.split(None, 1) for line in proc.stdout.splitlines())
        return {int(r[0]): r[1] for r in rows if len(r) == 2}

    names, args = ps("comm"), ps("args")
    if not names or not args:
        raise Refused("进程检查失败")
    return [(pid, names.get(pid, ""), args.get(pid, "")) for pid in names.keys() | args.keys() if pid != os.getpid()]


def _is_host(host, exe, argv):
    name = os.path.basename(exe)
    if host == "render":
        return (name.casefold().startswith("ffmpeg") or "After Effects" in exe or _is_host("jianying", exe, argv)
                or any(os.path.basename(a).startswith("render_overlay") for a in argv.split()))
    if host == "jianying":
        return any(s in exe for s in ("JianyingPro", "CapCut", "VideoFusion")) or name.startswith("VE")
    if host == "claude":  # The claude CLI is a different program and does not own the VM.
        return "/Claude.app/" in exe or name == "Claude" or name.startswith("Claude Helper")
    if host == "chrome":
        return "/Google Chrome.app/" in exe or name == "Google Chrome" or name.startswith("Google Chrome Helper")
    if host == "fcp":
        return "/Final Cut Pro" in exe or name in ("Final Cut Pro", "Compressor", "Motion")
    if host == "xcode":
        return "/Xcode.app/" in exe or name in ("Xcode", "xcodebuild", "swift-frontend", "SourceKitService")
    if host == "simulator":
        return "/Simulator.app/" in exe or name in ("Simulator", "com.apple.CoreSimulator.CoreSimulatorService")
    if host.startswith("app:"):
        return f"/{host[4:]}.app/".casefold() in exe.casefold()
    raise Refused("未知的宿主进程规则")


class Busy(Refused):
    """Only a running host stands in the way. apps holds its bundles, empty when any process has none."""
    def __init__(self, names, apps):
        super().__init__("请先退出 " + "、".join(names[:3]))
        self.apps = apps


def host_processes(hosts, snapshot):
    return [(pid, exe) for pid, exe, argv in snapshot if any(_is_host(h, exe, argv) for h in hosts)]


def host_apps(hosts, snapshot):
    """Bundles to quit before the hosts are gone, or [] when quitting apps would not be enough."""
    apps = {outer_app(exe) for _, exe in host_processes(hosts, snapshot)}
    return [] if None in apps else sorted(apps)


def busy_hosts(hosts, snapshot=None):
    if not hosts:
        return []
    rows = processes() if snapshot is None else snapshot
    return sorted({os.path.basename(exe) or "宿主进程" for _, exe in host_processes(hosts, rows)})


def _singleton_dead(path, snapshot):
    """The Chrome that owned this profile must be provably gone.

    A normal exit removes SingletonLock, a crash leaves it behind. Without the lock no command line
    may name the folder. Its random name is compared alone, as /tmp and /private/tmp are the same
    place. Open handles are checked by mp_locks right before the move, as for every other rule.
    """
    try:
        target = os.readlink(os.path.join(path, "SingletonLock"))
    except FileNotFoundError:
        name = _fold(os.path.basename(path))
        users = [pid for pid, _, argv in snapshot() if name in _fold(argv)]
        if users:
            raise Refused(f"没有 SingletonLock，且进程 {users[0]} 的命令行仍引用该目录") from None
        return
    except OSError as exc:
        raise Refused("缺少有效的 SingletonLock，无法确认所属 Chrome 已退出") from exc
    match = re.fullmatch(r".+-(\d{1,10})", target)
    pid = int(match[1]) if match else 0
    if not 1 < pid < 2**31:
        raise Refused("SingletonLock 未记录有效进程号")
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return
    except OSError as exc:
        raise Refused(f"无法确认 Chrome 进程 {pid} 已退出") from exc
    raise Refused(f"Chrome 进程 {pid} 仍在运行")


def mounted_images():
    """Identities of every attached disk image. Unknown counts as a failure."""
    proc = subprocess.run(["/usr/bin/hdiutil", "info", "-plist"], capture_output=True, timeout=15)
    if proc.returncode:
        raise Refused("无法读取已挂载的磁盘映像")
    try:
        images = plistlib.loads(proc.stdout)["images"]
        paths = [i["image-path"] for i in images if i.get("image-path")]
    except (ValueError, KeyError, TypeError, AttributeError, ExpatError) as exc:
        raise Refused("无法读取已挂载的磁盘映像") from exc
    found = set()
    for path in paths:
        found.add(os.path.realpath(path))
        try:
            st = os.stat(path)
            found.add((st.st_dev, st.st_ino))
        except OSError:
            pass
    return found


_NOISE_TOKENS = (
    "macintosh", "universal2", "installer", "universal", "official", "aarch64", "silicon", "install",
    "release", "offline", "macosx", "darwin", "latest", "stable", "arm64e", "build", "macos", "apple",
    "intel", "arm64", "amd64", "x8664", "setup", "beta", "full", "osx", "mac",
    "x86", "x64", "for", "rc", "cn", "zh", "en",
    "安装包", "正式版", "最新版", "安装", "官方",
)
_NOISE_TOKENS_BY_FIRST: dict[str, tuple[str, ...]] = {}
for _tok in _NOISE_TOKENS:
    _NOISE_TOKENS_BY_FIRST[_tok[0]] = (*_NOISE_TOKENS_BY_FIRST.get(_tok[0], ()), _tok)


def _is_noise(text: str) -> bool:
    """Linear-time reachability check for version/platform noise tokens (ReDoS-free)."""
    n = len(text)
    if n == 0:
        return True
    ok = bytearray(n + 1)
    ok[0] = 1
    for i in range(n):
        if not ok[i]:
            continue
        ch = text[i]
        if ch.isdigit():
            ok[i + 1] = 1
            continue
        if ch == "v" and i + 1 < n and text[i + 1].isdigit():
            ok[i + 1] = 1
        elif ch == "m" and i + 1 < n and "1" <= text[i + 1] <= "9":
            ok[i + 2] = 1
        for tok in _NOISE_TOKENS_BY_FIRST.get(ch, ()):
            if text.startswith(tok, i):
                ok[i + len(tok)] = 1
    return bool(ok[n])


def _compact(text):
    return re.sub(r"[\W_]+", "", unicodedata.normalize("NFKC", text).casefold())


def names_match(installer, app):
    """Same product name, followed by nothing but version and platform words."""
    stem, key = _compact(os.path.splitext(installer)[0]), _compact(app)
    return (len(key) >= (3 if key.isascii() else 2) and stem.startswith(key)
            and _is_noise(stem[len(key):]))


def _is_installed_app_path(path, prefix):
    if not path.startswith(prefix + "/") or not path.casefold().endswith(".app"):
        return False
    parts = path[len(prefix) + 1:].split("/")
    if len(parts) == 1:
        return bool(parts[0])
    return len(parts) == 2 and bool(parts[0]) and not parts[0].casefold().endswith(_PACKAGE_SUFFIXES)


def _app_folders():
    """/Applications and ~/Applications. The app graph stores real paths, so a linked folder counts twice."""
    return tuple(dict.fromkeys(p for folder in (APPS_DIR, HOME / "Applications")
                               for p in (os.fspath(folder).rstrip("/"), canonical_path(folder))))


def _graph_rows(sql, params):
    if APP_GRAPH.is_symlink() or not APP_GRAPH.is_file():
        raise Refused("应用图谱尚未建立，请先打开应用页")
    with closing(sqlite3.connect(APP_GRAPH.as_uri() + "?mode=ro", uri=True, timeout=3)) as con, \
            closing(con.cursor()) as c:
        c.execute("PRAGMA query_only=ON")
        c.execute("PRAGMA trusted_schema=OFF")
        c.execute("PRAGMA cache_size=-2048")
        c.execute("PRAGMA mmap_size=0")
        return c.execute(sql, params).fetchall()


def installed_apps():
    """Top-level and vendor-subfolder bundles of both application folders recorded in the app graph.

    A bundle moved to another disk and linked from here is installed too, at its real path.
    """
    out, linked = {}, set()
    for prefix in _app_folders():
        for path, name in _graph_rows("SELECT path,name FROM apps WHERE path>=? AND path<?", (prefix + "/", prefix + "0")):
            if _is_installed_app_path(path, prefix):
                out[path] = name
        try:
            with os.scandir(prefix) as entries:
                linked.update(canonical_path(e.path) for e in entries
                              if e.is_symlink() and e.name.casefold().endswith(".app"))
        except OSError:
            continue
    for path in linked:
        out.update(_graph_rows("SELECT path,name FROM apps WHERE path=?", (path,)))
    return list(out.items())


def support_apps(name):
    """Installed bundles that own ~/Library/Application Support/<name>, or [] when that is not certain.

    Most apps name the folder after themselves. Others do not: VS Code uses Code, Feishu uses
    LarkShell. For those the app graph has matched the folder with names from the bundle itself.
    Names of helpers, URL schemes, vendors and the Electron runtime are shared by unrelated apps
    and prove nothing. Two different products for one folder count as unknown.
    """
    same = [p for p in (os.path.join(f, name + ".app") for f in _app_folders()) if os.path.isdir(p)]
    if same:
        return same
    try:
        rows = _graph_rows("""
            SELECT DISTINCT a.path, a.bid, t.token FROM app_support_tokens t
              JOIN app_aliases x ON x.alias=t.token JOIN apps a ON a.app_id=x.app_id
             WHERE t.path=? AND a.is_system=0 AND x.source IN ('name','bundle','asar','localized')
        """, (os.fspath(HOME / "Library/Application Support" / name),))
        installed = dict(installed_apps()) if rows else {}
    except (Refused, OSError, sqlite3.Error):
        return []
    found = {}
    for path, bundle_id, token in rows:
        ident = bundle_id.casefold()
        if (token != "electron" and token not in ident.split(".")[:-1] and _fold(name).startswith(token)
                and path in installed and os.path.isdir(path)):
            found.setdefault(ident, set()).add(path)
    return sorted(next(iter(found.values()))) if len(found) == 1 else []


def _landed(app):
    """When this copy of the app was written here. Bundle mtimes keep the build date."""
    st = os.stat(os.path.join(app, "Contents/Info.plist"), follow_symlinks=False)
    return max(st.st_ctime, st.st_mtime)


def installed_match(path, apps=None):
    """The installed app this installer belongs to, if it landed after the installer."""
    name = os.path.basename(path)
    matches = [(len(_compact(t)), p) for p, title in (installed_apps() if apps is None else apps)
               for t in {title, Path(p).stem} if names_match(name, t)]
    if not matches:
        raise Refused("未找到对应的已安装应用")
    longest, landed = max(matches)[0], {}
    for app in {p for size, p in matches if size == longest}:
        try:
            landed[app] = _landed(app)
        except OSError:
            continue  # The app graph still lists a copy that is gone.
    if not landed:
        raise Refused("对应的应用已不在应用程序目录")
    app = max(landed, key=lambda p: (landed[p], p))
    if os.lstat(path).st_mtime > landed[app]:
        raise Refused(f"安装包比已安装的 {Path(app).stem} 更新，可能尚未安装")
    return app


def _direct_reference(path, ctx):
    """Launch items, links or commands naming this entry or something inside it.

    References to a parent folder stay valid when a temporary child moves.
    """
    root = _key(path)
    for key, text in (("launchd_paths", "启动项依赖"), ("symlink_targets", "软链指向此处")):
        for target, sources in ctx[key].items():
            if path_is_same_or_inside(target, root):
                return f"{text} {shown_path(sorted(sources)[0])}"
    if any(root in _fold(cmd) for cmd in ctx["running_cmds"]):
        return "进程正在引用该路径"
    if ctx["issues"]:
        return "；".join(ctx["issues"])
    return None


class Evidence:
    """Facts shared by one pass, so a listing asks for each of them only once."""
    def __init__(self):
        self._cache = {}

    def _get(self, key, load):
        if key not in self._cache:
            try:
                self._cache[key] = (load(), None)
            except (Refused, OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as exc:
                self._cache[key] = (None, exc)
        value, exc = self._cache[key]
        if exc:
            raise exc
        return value

    def context(self):
        return self._get("context", collect_safety_context)

    def processes(self):
        return self._get("processes", processes)

    def images(self):
        return self._get("images", mounted_images)

    def apps(self):
        return self._get("apps", installed_apps)

    def live_work(self, folder, now):
        return self._get(("live_work", folder), lambda: live_work(folder, now))

    def project_newest(self, project):
        return self._get(("project_newest", project), lambda: newest_write(project)["newest"])


def inspect(kind, path, evidence=None, now=None):
    """Check everything except open handles. Returns the facts shown for review."""
    facts = evidence or Evidence()
    now = time.time() if now is None else now
    rule = classify(kind, path)
    guarded = user_protection(path)
    if guarded:
        raise Refused(guarded)
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or os.path.realpath(path) != path:
        raise Refused("路径经过软链")
    if st.st_uid != os.getuid():
        raise Refused("不属于当前用户")
    is_dir = stat.S_ISDIR(st.st_mode)
    if not is_dir and not stat.S_ISREG(st.st_mode) or rule["is_dir"] not in (None, is_dir):
        raise Refused("文件类型不符合规则")
    if is_dir and os.path.ismount(path) or not is_dir and st.st_nlink != 1:
        raise Refused("挂载点或共享硬链接已锁定")

    def reject(name):
        hit = protected_glob_match(name)
        if hit:
            raise Refused(f"含受保护内容「{name}」，命中规则 {hit}")

    def reject_project(name):
        if _fold(name) in ("projects", "draft_content.json", "draft_info.json"):
            raise Refused("缓存目录内含剪映工程")

    def reject_timeline(name):
        reject(name)
        if _fold(name).endswith((".json", ".fcpevent", ".flexolibrary", ".locked")) or name == "Original Media":
            raise Refused(f"目录内含时间线或原始素材「{name}」")

    guard = None
    if kind == RENDER:
        for part in _own_parts(path):
            reject(part)
        guard = reject
    elif "project" in rule:
        guard = reject_timeline
    elif rule["group"] in ("partition_cache", "app_support_cache"):
        if not rule["bundles"]:
            raise Refused("未找到同名应用，应用图谱中也没有唯一对应的应用，无法确认它是否已退出")
    elif rule["group"] == "updater_cache":
        guard = reject
    elif rule["group"] == "jianying":
        guard = reject_project
    elif rule["group"] == "chrome_tmp":
        _singleton_dead(path, facts.processes)
    elif kind == INSTALLERS:
        reject(os.path.basename(path))
        if st.st_size < INSTALLER_MIN_BYTES:
            raise Refused("安装包小于 20 MB")
        context, folder = facts.context(), rule["folder"]
        if folder.volume:
            # What the user protected under ~/Downloads is protected at its real location too.
            guarded = user_protection(os.path.join(folder.entry, os.path.relpath(path, folder.real)))
            if guarded:
                raise Refused(guarded)
            context = _besides_entry(context, folder)
        safety = evaluate_safety(path, context)
        if safety["hard_protected"] or safety["active_procs"]:
            raise Refused(safety["hard_reason"] or "该路径受保护")
    if not is_dir and recent_master(os.path.basename(path), st, now):
        raise Refused(f"完整中间母层 {MASTER_HOURS} 小时内有变化，已锁定。仅分片目录 overlay_chunks 或超期后可清理")
    found = newest_write(path, guard)
    if "project" in rule:  # The whole draft must be idle, not just its cache.
        found["newest"] = max(found["newest"], facts.project_newest(rule["project"]))
    age = now - found["newest"]
    if age <= rule["min_age"]:
        limit = rule["min_age"]
        raise Refused(f"最近 {limit // DAY} 天内仍有写入" if limit >= 7 * DAY else f"最近 {limit // HOUR} 小时内仍有写入"
                      if limit else "修改时间晚于当前时间")
    generic = generic_temp_root(path) if (kind == RENDER or (kind == DEEP and rule["group"] != "jianying")) else None
    if generic:
        count, example = facts.live_work(generic, now)
        if count:
            raise Refused(f"「{os.path.basename(generic)}」目录内有 {count} 个近 {_WORK_DAYS} 天或超过 100 MB 的媒体、工程文件，"
                          f"如 {example}，按工作目录处理，仅供查看")
    if kind == RENDER:
        project = project_reference(path)
        if project:
            raise Refused(f"仍被工程 {os.path.basename(project)} 引用")
    if kind == INSTALLERS:
        if path.casefold().endswith(".dmg") and {path, (st.st_dev, st.st_ino)} & facts.images():
            raise Refused("磁盘映像当前已挂载")
        found["app"] = installed_match(path, facts.apps())
    reason = _direct_reference(path, facts.context())
    if reason:
        raise Refused(reason)
    busy = busy_hosts(rule["hosts"], facts.processes()) if rule["hosts"] else []
    if busy:
        raise Busy(busy, host_apps(rule["hosts"], facts.processes()))
    identity = file_identity(os.lstat(path))
    if identity != file_identity(st):
        raise Refused("核对期间发生变化")
    return {**rule, **found, "is_dir": is_dir, "identity": identity, "age_days": int(age // DAY)}


def authorize(kind, path, identity):
    """Full gate right before the rename. Never reuses facts from the listing."""
    st = os.lstat(path)
    if file_identity(st) != identity:
        raise Refused("文件标识缺失或已变化，请刷新列表")
    facts = inspect(kind, path)
    require_native_idle(path, directory=facts["is_dir"])
    if facts["identity"] != identity or file_identity(os.lstat(path)) != identity:
        raise Refused("核对期间发生变化")
    return facts


# ---------------------------------------------------------------------------
# Index listings. Byte ranges only, no cursor held during live checks.
# ---------------------------------------------------------------------------
def _pruned(path):
    """Subtrees the render rule can never accept."""
    if path in ("/System", "/Library", "/Applications", "/private/var", "/usr", "/opt", "/cores"):
        return True
    return os.path.basename(path) in _PRUNED_NAMES or path.casefold().endswith(_PACKAGE_SUFFIXES)


def render_candidates(index, root):
    policy = get_safety_policy()
    if policy["invalid"]:
        raise Refused("工作室保护配置读取失败")
    rows, temps = {}, [root] if is_render_temp_dir(root) else []
    extra = [d for d in policy["render_temp_dirs"] if path_is_same_or_inside(d, root)]

    def folder(path):
        if _render_rule(path, policy):
            rows[path] = True
            return True
        if _pruned(path):
            return True
        if is_render_temp_dir(path) and not is_render_temp_dir(os.path.dirname(path)):
            temps.append(path)
        return False

    for base in (root, *extra):  # A configured folder may sit inside a pruned one.
        index.walk("dirs", base, folder)

    def file(path):
        if not any(p in rows for p in map(str, Path(path).parents)) and _render_rule(path, policy):
            rows[path] = False
        return False

    for base in dict.fromkeys((*temps, *extra)):
        index.walk("top_files", base, file)
    out = []
    for path, is_dir in rows.items():
        measured = index.entry_bytes(path, is_dir)
        if measured is not None and not is_package_path(path):
            out.append((path, measured))
    return out


def _child_dirs(index, path):
    try:
        parent = index.directory(os.fspath(path))
    except StaleIndex:
        return []
    return index.rows("SELECT path,subtree_bytes FROM dirs WHERE parent_id=? ORDER BY path", (parent["dir_id"],))


def _known_dirs(index, paths):
    out = []
    for path in paths:
        out.extend((r[0], r[1]) for r in index.rows("SELECT path,subtree_bytes FROM dirs WHERE path=?", (os.fspath(path),)))
    return out


def partition_candidates(index):
    out = []
    for app in _child_dirs(index, HOME / "Library/Application Support"):
        for partition in _child_dirs(index, os.path.join(app[0], "Partitions")):
            out += [r for r in _known_dirs(index, [os.path.join(partition[0], n) for n in PARTITION_CACHES])
                    if r[1] >= PARTITION_MIN_BYTES]
    return out


def app_support_cache_candidates(index):
    out = []
    for app in _child_dirs(index, HOME / "Library/Application Support"):
        out += [r for r in _known_dirs(index, [os.path.join(app[0], n) for n in PARTITION_CACHES])
                if r[1] >= PARTITION_MIN_BYTES]
    return out


def updater_cache_candidates(index):
    return [(p, size) for p, size in _child_dirs(index, HOME / "Library/Caches")
            if _fold(os.path.basename(p)).endswith(_UPDATER_SUFFIXES) and size >= INSTALLER_MIN_BYTES]


def dev_cache_candidates(index):
    out = [(p, size) for p, size in _child_dirs(index, HOME / "Library/Developer/Xcode/DerivedData")
           if size >= PARTITION_MIN_BYTES]
    out += [r for r in _known_dirs(index, [HOME / "Library/Developer/CoreSimulator/Caches"])
            if r[1] >= PARTITION_MIN_BYTES]
    return out


def draft_candidates(index):
    drafts = [d for data, _ in _JIANYING_DATA for d in _child_dirs(index, HOME / data / _JIANYING_DRAFTS)]
    return [r for r in _known_dirs(index, [os.path.join(d[0], n) for d in drafts for n in _DRAFT_CACHES]) if r[1]]


def fcp_candidates(index, root):
    """Render and proxy folders of every Final Cut library below root."""
    libraries, out = [], []

    def folder(path):
        if path.casefold().endswith(".fcpbundle"):
            libraries.append(path)
            return True
        return _pruned(path) or path == str(HOME / "Library")

    index.walk("dirs", os.fspath(root), folder)
    for library in libraries:
        for event in _child_dirs(index, library):
            inner = [os.path.join(p[0], "Render Files") for p in _child_dirs(index, event[0])]
            paths = [os.path.join(event[0], "Render Files"), os.path.join(event[0], "Transcoded Media/Proxy Media"), *inner]
            out += [r for r in _known_dirs(index, paths) if r[1] and _draft_rule(r[0])]
    return out


def deep_candidates(index):
    """Cleanable folders, then Chrome/Electron site storage that is only ever reported."""
    paths = [HOME / "Library/Application Support/Claude/vm_bundles/claudevm.bundle"]
    paths += [HOME / data / "Cache" / n for data, _ in _JIANYING_DATA for n in _JIANYING_CACHES]
    for rel, _, _ in _BROWSER_CACHES:
        for row in _child_dirs(index, HOME / "Library/Caches" / rel):
            paths += [os.path.join(row[0], n) for n in ("Cache", "Code Cache")]
    found = (_known_dirs(index, paths) + temp_chrome_candidates(index) + partition_candidates(index)
             + app_support_cache_candidates(index) + updater_cache_candidates(index) + dev_cache_candidates(index)
             + draft_candidates(index) + fcp_candidates(index, HOME))
    storage = [os.path.join(r[0], "Service Worker/CacheStorage")
               for r in _child_dirs(index, HOME / "Library/Application Support/Google/Chrome")]
    storage_rows = [r for r in _known_dirs(index, storage) if r[1] > 0]
    for app in _child_dirs(index, HOME / "Library/Application Support"):
        for partition in _child_dirs(index, os.path.join(app[0], "Partitions")):
            storage_rows += [r for r in _known_dirs(index, [os.path.join(partition[0], "Service Worker/CacheStorage")])
                             if r[1] >= PARTITION_MIN_BYTES]
    return found, storage_rows


def temp_chrome_candidates(index):
    """Only direct children of the temporary folder count."""
    return [(p, size) for p, size in _child_dirs(index, TMP_ROOT)
            if os.path.basename(p).startswith(_CHROME_TMP)]


def installer_candidates_live(folders):
    """Bounded 1-level live fallback for symlinked Downloads/Desktop on unindexed external disks."""
    out = []
    for folder in folders:
        try:
            with os.scandir(folder.real) as entries:
                for entry in entries:
                    if len(out) >= LIST_LIMIT:
                        break
                    if not entry.name.casefold().endswith((".dmg", ".pkg")):
                        continue
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_size >= INSTALLER_MIN_BYTES:
                        out.append((entry.path, st.st_blocks * 512))
        except OSError:
            continue
    return out


def installer_candidates(index, folders=None):
    """Installers in the given folders, all of which this index has to cover. The list carries .coverage."""
    out, facts = [], None
    for folder in installer_folders() if folders is None else folders:
        rows = index.largest_files("path,physical_bytes", folder.real, INSTALLER_MIN_BYTES,
                                   "ext IN (?,?)", (".dmg", ".pkg"), LIST_LIMIT)
        out.extend((r["path"], r["physical_bytes"]) for r in rows)
        facts = dict(rows.coverage, examined=rows.coverage["examined"] + (facts["examined"] if facts else 0),
                     reason=facts and facts["reason"] or rows.coverage["reason"])
    return Covered(out, *((facts[k] for k in ("reason", "examined", "scan_gen")) if facts else ()))


def review(kind, candidates, evidence=None):
    """Live facts for each candidate, biggest first. Refusals stay visible with their reason."""
    facts = evidence or Evidence()
    deadline = time.monotonic() + LIST_SECONDS
    out = []
    for path, size in sorted(candidates, key=lambda r: (-r[1], r[0]))[:LIST_LIMIT]:
        row = {"kind": kind, "path": path, "bytes": size, "eligible": False, "warning": "", "reason": "",
               "label": "", "identity": None, "blocked_apps": []}
        try:
            row["label"] = classify(kind, path)["label"]
            if time.monotonic() > deadline:
                raise Refused("本次核对时间已用完，请刷新后再看")
            row.update(inspect(kind, path, facts), eligible=True)
        except FileNotFoundError:
            continue  # Gone since the last scan.
        except (Refused, OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as exc:
            row.update(reason=str(exc), blocked_apps=getattr(exc, "apps", []))
        out.append(row)
    return out


# ---------------------------------------------------------------------------
# Model stores. Reported only, there is no rule that accepts them.
# ---------------------------------------------------------------------------
# Number formats, then bit counts, quantization methods and the names llama.cpp gives its own.
_PRECISION = re.compile(
    r"(?:^|[-_.:])(bf16|fp16|fp32|fp8|f16|f32|int8|int4|nf4|mxfp[468]|(?:[2-8])[-_]?bits?|"
    r"awq|gptq|exl[23]|[2-8](?:\.\d{1,2})?bpw|"
    r"iq[1-4][-_](?:xxs|xs|nl|s|m)|i?q[2-8](?:[-_](?:k|0|1)(?:[-_][a-z]+)?)?)(?=$|[-_.:])", re.I)
_MODEL_FILES = (".safetensors", ".gguf", ".bin", ".pt", ".pth", ".onnx", ".npz")


def split_precision(name):
    """(family, precision labels) with the precision words removed from the name."""
    labels = []

    def take(match):
        labels.append(re.sub(r"[-_]?bits?$", "bit", match[1].lower()))
        return ""

    family = _PRECISION.sub(take, name)
    return re.sub(r"[-_.:]{2,}", "-", family).strip("-_.:").casefold(), labels


def _sibling_links(root, limit=20_000, timeout_sec=5.0):
    """(link, owning child of root, resolved target) for every link below root, and whether all were read."""
    out, entries = [], 0
    issues = []
    deadline = time.monotonic() + timeout_sec
    for base, dirs, names in os.walk(root, onerror=issues.append, followlinks=False):
        if time.monotonic() > deadline:
            return out, False
        for name in dirs + names:
            entries += 1
            if entries > limit or time.monotonic() > deadline:
                return out, False
            path = os.path.join(base, name)
            if os.path.islink(path):
                owner = path[len(root) + 1:].split("/", 1)[0]
                out.append((path, os.path.join(root, owner), os.path.realpath(path)))
    return out, not issues


def inspect_symlink_sharing(target_dir, sibling_root, links=None, *, limit=20_000, timeout_sec=5.0):
    """Whether other folders depend on the blobs stored in target_dir, and the other way round.

    Removing a shared host breaks every sibling that links into it. Hard links make the
    space that would really be released smaller than the folder looks.
    """
    target, root = os.path.realpath(target_dir), os.path.realpath(sibling_root)
    rows, complete = links if links is not None else _sibling_links(root, limit=limit, timeout_sec=timeout_sec)
    users = [link for link, owner, real in rows if owner != target and path_is_same_or_inside(real, target)]
    hosts = {real for _, owner, real in rows if owner == target and not path_is_same_or_inside(real, target)}
    seen, shared = set(), 0
    entries, deadline, capped = 0, time.monotonic() + timeout_sec, False

    def fail(exc):
        raise exc

    try:
        for base, dirs, names in os.walk(target, onerror=fail, followlinks=False):
            entries += len(dirs)
            if entries > limit or time.monotonic() > deadline:
                capped = True
                break
            for name in names:
                entries += 1
                if entries > limit or time.monotonic() > deadline:
                    capped = True
                    break
                st = os.lstat(os.path.join(base, name))
                if stat.S_ISREG(st.st_mode) and st.st_nlink > 1 and (st.st_dev, st.st_ino) not in seen:
                    seen.add((st.st_dev, st.st_ino))
                    shared += st.st_blocks * 512
            if capped:
                break
    except OSError:
        complete = False
    if capped:
        complete = False
    return dict(is_shared_blob_host=bool(users), linked_from=sorted({os.path.relpath(p, root) for p in users})[:5],
                links_in=len(users), links_out=len(hosts), hardlinked_files=len(seen), hardlinked_bytes=shared,
                complete=complete)


_CODE_SUFFIXES = (".py", ".mjs", ".cjs", ".js", ".ts", ".tsx", ".jsx", ".json", ".yaml", ".yml", ".toml", ".sh", ".zsh",
                  ".ini", ".cfg", ".conf", ".swift", ".go", ".rs", ".rb", ".lua")
# Compared without case. Dependencies and build output, which can hold more files than the project itself.
_CODE_PRUNED = {"node_modules", ".venv", "venv", ".git", "build", "__pycache__", "dist", "site-packages", ".trash",
                "target", "pods", "deriveddata", ".next", ".cargo"}
_CODE_FILE_LIMIT = 1_000_000
CodeRefs = namedtuple("CodeRefs", "hits files complete")


def check_code_refs(keywords, roots, timeout_sec=1.5, limit=200, exact=()):
    """Where source and settings files mention a keyword: (relative path, line number, keyword).

    The line itself is never returned, it may hold a key. A file or folder that iCloud has
    not downloaded is skipped by its flags before anything opens it, as reading would block
    on the network. Breadth first, so a short deadline still covers the top of each project.

    Case is ignored, and keywords that differ only in case are all reported. limit applies to each
    keyword, so a common name cannot use up the search for the others. complete is about keywords
    without a hit: true means they are mentioned nowhere in these folders. A keyword in exact has to
    stand alone, so that llama3 finds neither llama3:8b nor llama3.1.
    """
    deadline = time.monotonic() + timeout_sec
    needles, alone = {}, {}
    for k in dict.fromkeys(keywords):
        if isinstance(k, str) and len(k.strip()) >= (3 if k in exact else 4):
            needle = k.encode("utf-8").lower()
            needles.setdefault(needle, []).append(k)
            if k in exact:
                alone[needle] = re.compile(rb"(?<![a-z0-9_.-])" + re.escape(needle) + rb"(?![a-z0-9_/-]|[.:][a-z0-9])")
    hits, files, complete, seen = [], 0, True, Counter()
    queue = deque((os.fspath(r), os.path.dirname(os.fspath(r))) for r in dict.fromkeys(roots))
    while queue and needles:
        folder, base = queue.popleft()
        if time.monotonic() > deadline:
            return CodeRefs(hits, files, False)
        try:
            if os.lstat(folder).st_flags & _ICLOUD_FLAGS:
                complete = False
                continue
            with os.scandir(folder) as entries:
                rows = sorted(entries, key=lambda e: e.name)
        except OSError:
            complete = False
            continue
        for e in rows:
            if time.monotonic() > deadline:
                return CodeRefs(hits, files, False)
            try:
                st = e.stat(follow_symlinks=False)
                if blocked_name(e.name):
                    continue
                if st.st_flags & _ICLOUD_FLAGS:
                    complete = False
                    continue
                if stat.S_ISDIR(st.st_mode):
                    if e.name.casefold() not in _CODE_PRUNED:
                        queue.append((e.path, base))
                    continue
                if (not stat.S_ISREG(st.st_mode) or not e.name.casefold().endswith(_CODE_SUFFIXES)
                        or st.st_size > _CODE_FILE_LIMIT):
                    continue
                with open(os.open(e.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
                    data = source.read(_CODE_FILE_LIMIT).lower()
            except OSError:
                complete = False
                continue
            files += 1
            for needle, spellings in list(needles.items()):
                at = data.find(needle)
                if at >= 0 and needle in alone:
                    match = alone[needle].search(data)
                    at = match.start() if match else -1
                if at >= 0:  # The first mention per file and keyword is enough.
                    line = data.count(b"\n", 0, at) + 1
                    hits += [(os.path.relpath(e.path, base), line, keyword) for keyword in spellings]
                    seen[needle] += 1
                    if seen[needle] >= limit:
                        del needles[needle]
    return CodeRefs(hits, files, complete)


def code_roots():
    """Workspaces on this Mac. A network share could block for minutes, so it is never searched."""
    local = scan_safety._local_volumes()
    roots = [scan_safety.PROJECTS_DIR, *get_safety_policy()["project_roots"]]
    return [r for r in dict.fromkeys(roots)
            if (_inside(r, HOME) or any(path_is_same_or_inside(r, v) for v in local)) and os.path.isdir(r)]


def _snapshots(repo, max_depth=3, entry_limit=5_000):
    """Revisions of one Hugging Face repo and the precisions their file names carry."""
    out, labels = [], {}
    with os.scandir(os.path.join(repo, "snapshots")) as entries:
        revisions = sorted(e.path for e in entries if e.is_dir(follow_symlinks=False))[:50]
    for revision in revisions:
        out.append(os.path.basename(revision))
        queue = deque([(revision, 0)])
        seen_entries = 0
        while queue and seen_entries < entry_limit:
            folder, depth = queue.popleft()
            try:
                with os.scandir(folder) as files:
                    rows = list(files)
            except OSError:
                continue
            for e in rows:
                seen_entries += 1
                if seen_entries > entry_limit:
                    break
                if e.is_dir(follow_symlinks=False):
                    if depth < max_depth:
                        queue.append((e.path, depth + 1))
                    continue
                stem, ext = os.path.splitext(e.name)
                if ext.lower() not in _MODEL_FILES:
                    continue
                try:
                    st = e.stat()  # Follows the link into blobs.
                except OSError:
                    continue
                if not stat.S_ISREG(st.st_mode):
                    continue
                key = "/".join(split_precision(stem)[1]) or "原始精度"
                labels.setdefault(key, {})[(st.st_dev, st.st_ino)] = st.st_blocks * 512
    return out, {k: sum(v.values()) for k, v in labels.items()}


def _model_stores():
    """(Hugging Face hubs, Ollama manifest folders) on this Mac's own disks, at their real location.

    Both tools can be pointed elsewhere by a variable, and people link the default folder to a
    bigger disk. An older store at the default place still takes space, so every one counts.
    A network share could block for minutes and is never opened.
    """
    def local(*choices):
        found = []
        for choice in choices:
            path = os.path.expanduser(choice) if choice else ""
            if not os.path.isabs(path):
                continue
            real = canonical_path(path)
            if not real.startswith("/Volumes/") or any(_inside(real, v) for v in scan_safety._local_volumes()):
                if os.path.isdir(real):
                    found.append(real)
        return list(dict.fromkeys(found))

    hf, ollama = os.environ.get("HF_HOME"), os.environ.get("OLLAMA_MODELS")
    return (local(os.environ.get("HF_HUB_CACHE"), hf and os.path.join(hf, "hub"), str(HOME / ".cache/huggingface/hub")),
            local(ollama and os.path.join(ollama, "manifests"), str(HOME / ".ollama/models/manifests")))


def _live_files(root, limit=20_000):
    """(path, stat) of regular files below root without following links. For a disk that has no index."""
    entries = 0
    for base, _, names in os.walk(root, followlinks=False):
        for name in names:
            entries += 1
            if entries > limit:
                return
            path = os.path.join(base, name)
            try:
                st = os.lstat(path)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode):
                yield path, st


def _hugging_face(index, hub):
    repos = [(r[0], r[1]) for r in _child_dirs(index, hub)]
    if not repos:  # The index of the home volume does not cover this disk.
        try:
            with os.scandir(hub) as entries:
                repos = sorted((e.path, None) for e in entries if e.is_dir(follow_symlinks=False))
        except OSError:
            return
    for path, size in repos:
        name = os.path.basename(path)
        if not name.startswith("models--"):
            continue
        if size is None:
            size = sum({(st.st_dev, st.st_ino): st.st_blocks * 512 for _, st in _live_files(path)}.values())
        repo = name[len("models--"):].replace("--", "/", 1)
        family, labels = split_precision(repo.rsplit("/", 1)[-1])
        try:
            revisions, variants = _snapshots(path)
        except OSError:
            revisions, variants = [], {}
        yield dict(store="Hugging Face", family=family, name=repo, path=path, bytes=size, root=hub, blobs={path: size},
                   precision="/".join(labels) or "原始精度", snapshots=revisions, variants=variants)


def _ollama(index, root):
    manifests = []
    index.walk("top_files", root, lambda p: manifests.append(p) and False)
    for path in (manifests or sorted(p for p, _ in _live_files(root)))[:500]:
        parts = path[len(root) + 1:].split("/")
        if len(parts) < 2:
            continue
        *place, model, tag = parts
        # A model without a tag means latest, so its other precisions belong to the same family.
        family, labels = split_precision(model if tag == "latest" else f"{model}:{tag}")
        try:
            with open(path, "rb") as f:
                layers = json.loads(f.read(1 << 20)).get("layers")
            # Tags of one model share layers. The digest tells which, a layer without one stands alone.
            blobs = {r["digest"] if isinstance(r.get("digest"), str) else (path, i): r["size"]
                     for i, r in enumerate(layers) if type(r.get("size")) is int}
        except (OSError, ValueError, TypeError, AttributeError, KeyError):
            continue
        # The name that code and the command line use: the default registry and library are left out.
        owner = [p for p in place if p not in ("registry.ollama.ai", "library")]
        yield dict(store="Ollama", family=family, name="/".join([*owner, f"{model}:{tag}"]), path=path,
                   bytes=sum(blobs.values()), root=root, blobs=blobs, precision="/".join(labels) or "原始精度",
                   snapshots=[], variants={})


def _untagged(row):
    """What code may say instead of name:latest, or None."""
    name = row["name"]
    return name[:-len(":latest")] if row["store"] == "Ollama" and name.endswith(":latest") else None


def _keywords(row):
    """The spellings under which code would load this model."""
    if row["store"] == "Ollama":
        return list(filter(None, [row["name"], _untagged(row)]))
    return [row["name"], row["name"].rpartition("/")[2], os.path.basename(row["path"])]


def model_duplicates(index):
    families = {}
    hubs, manifests = _model_stores()
    for row in (*(r for hub in hubs for r in _hugging_face(index, hub)),
                *(r for root in manifests for r in _ollama(index, root))):
        families.setdefault((row["store"], row["family"]), []).append(row)
    out = []
    for (store, family), rows in families.items():
        precisions = {r["precision"] for r in rows}
        twice = len({r["name"] for r in rows}) < len(rows)  # The same model in two stores.
        if len(precisions) > 1 or twice or any(len(r["snapshots"]) > 1 or len(r["variants"]) > 1 for r in rows):
            # One blob used by several tags is on disk once. Two stores each keep their own copy.
            blobs = {(r["root"], k): v for r in rows for k, v in r.pop("blobs").items()}
            out.append(dict(store=store, family=family, members=sorted(rows, key=lambda r: (-r["bytes"], r["name"])),
                            bytes=sum(blobs.values()), can_trash=False, tier="review"))
    members = [m for g in out for m in g["members"]]
    refs = (check_code_refs([k for m in members for k in _keywords(m)], code_roots(),
                            exact=set(filter(None, map(_untagged, members)))) if members else CodeRefs([], 0, True))
    links = {hub: _sibling_links(hub) for hub in {m["root"] for m in members if m["store"] == "Hugging Face"}}
    for m in members:
        words = set(_keywords(m))
        # One line can match several spellings of the same model.
        m["code_refs"] = list({h[:2]: h for h in refs.hits if h[2] in words}.values())
        m["code_complete"] = refs.complete
        m["sharing"] = (inspect_symlink_sharing(m["path"], m["root"], links[m["root"]]) if m["store"] == "Hugging Face"
                        else None)
    return sorted(out, key=lambda r: (-r["bytes"], r["family"]))


def summary(rows):
    ready = [r for r in rows if r["eligible"]]
    return f"可清理 {len(ready)} 项，约 {fmt_bytes(sum(r['bytes'] for r in ready))}，共核对 {len(rows)} 项"
