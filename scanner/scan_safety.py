"""Local dependency evidence and file policy shared by scan and execution."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from bisect import bisect_left
from collections import defaultdict
import ctypes
import errno
import fnmatch
import glob
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import subprocess
import time
from types import MappingProxyType
import unicodedata
from xml.parsers.expat import ExpatError

from scan_tree import file_identity
from native_helpers import helper_path
from path_privacy import shown_path

HOME = Path.home()
HOME_STR = str(HOME)

# Optional ~/.config/macpulse/safety_policy.json extends these lists. Only paths
# under Home belong here. Machine-specific roots on other volumes come from the
# config file or from _discover_studio(), which looks at what is really mounted.
_STUDIO_DEFAULTS = {
    "project_roots": [],
    "service_trees": [
        "~/中台工作", "~/Desktop/coding", "~/Library/Caches/jimeng-web-api", "~/Library/Caches/flow-web-api",
    ],
    "link_dirs": [],
    "recovery_prefixes": [],
}
_PROTECTED_GLOBS = (
    "成片*", "原材料*", "*.prproj", "*.fcpxml", "*.fcpbundle", "*.drp", "*.logicx", "*.aep", "*.blend", "*.c4d",
    "draft_content.json", ".git", ".ssh", ".env", ".env.*", ".aws", ".gnupg",
    "*.py", "*.mjs", "*.ts", "*.sh", "*.sqlite", "*.sqlite3", "*.db",
)
_SENSITIVE_DOTFILES = frozenset({".git", ".ssh", ".env", ".aws", ".gnupg"})
_RENDER_ARTIFACT_GLOBS = ("overlay*rgba*.mov", "overlay_chunks", "*_rgba_tmp*.mov")
_ALERT_LIMITS = {
    "disk_warn_gb": (0, 100_000), "disk_crit_gb": (0, 100_000),
    "nas_warn_pct": (0, 100), "nas_crit_pct": (0, 100), "nas_min_free_pct": (0, 100),
    "uptime_warn_days": (1, 3650),
}
# Remote access, network and studio services. The process drawer never touches them.
# Keep in sync with mp_default_daemons in MPProcInspector.m.
_PROTECTED_DAEMONS = ("tailscaled", "tailscale", "clash", "mihomo", "uuremote", "raft", "phone-publish", "session-bridge")
_POLICY_KEYS = frozenset((*_STUDIO_DEFAULTS, "protected_globs", "render_temp_dirs", "render_artifact_globs",
                          "alerts", "vps_script", "protected_daemons"))
_CONFIG_LIMIT = 256 * 1024


def _require(condition):
    if not condition:
        raise ValueError("invalid safety policy")


def _policy_paths(value):
    _require(isinstance(value, list) and all(
        isinstance(p, str) and p.startswith(("/", "~/")) and "\0" not in p for p in value))
    return tuple(os.path.normpath(os.path.expanduser(p)) for p in value)


def _policy_globs(value):
    """Patterns match one directory entry, so separators and control characters are errors."""
    _require(isinstance(value, list) and all(
        isinstance(g, str) and 0 < len(g) <= 255 and g == g.strip() and g not in (".", "..")
        and "/" not in g and all(ord(c) >= 32 and ord(c) != 127 for c in g) for g in value))
    return tuple(value)


def _is_specific(pattern):
    """The name itself must identify an artifact. "*", "*.mov" and "**.tar.gz" describe whole folders."""
    stem = re.sub(r"(?:\.[^.*?\[\]]{1,8})+$", "", pattern)
    return sum(c.isalnum() for c in re.sub(r"\[[^\]]*\]", "", stem)) >= 3


def _parse_policy_extras(extra):
    """Validate the v4.1 keys. Protection can only grow, cleanup scope stays narrow."""
    temp_dirs = _policy_paths(extra.get("render_temp_dirs", []))
    # A whole volume, a home directory or a top-level root is never a temporary folder.
    _require(all(len(Path(p).parts) > 3 and p != HOME_STR for p in temp_dirs))
    artifacts = _policy_globs(extra.get("render_artifact_globs", list(_RENDER_ARTIFACT_GLOBS)))
    _require(all(_is_specific(g) for g in artifacts))
    daemons = _policy_globs(extra.get("protected_daemons", []))
    _require(all(len(d) <= 64 and any(c.isalnum() for c in d) and not set(d) & set("*?[]") for d in daemons))
    alerts = extra.get("alerts", {})
    _require(isinstance(alerts, dict) and alerts.keys() <= _ALERT_LIMITS.keys())
    for key, value in alerts.items():
        low, high = _ALERT_LIMITS[key]
        # bool is an int. NaN fails both comparisons.
        _require(type(value) in (int, float) and low <= value <= high)
    script = _policy_paths([extra["vps_script"]])[0] if "vps_script" in extra else ""
    return {
        "protected_globs": tuple(dict.fromkeys((*_PROTECTED_GLOBS, *_policy_globs(extra.get("protected_globs", []))))),
        "render_temp_dirs": tuple(dict.fromkeys(temp_dirs)),
        "render_artifact_globs": tuple(dict.fromkeys(artifacts)),
        "alerts": dict(alerts),
        "vps_script": script,
        "protected_daemons": tuple(dict.fromkeys((*_PROTECTED_DAEMONS, *daemons))),
    }


def _trusted_json(path, flags=0):
    """Parse a settings file that only this account can have written.

    The checks apply to the opened file, so swapping the path afterwards has no effect.
    """
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | flags)
    with os.fdopen(fd, "rb") as source:
        st = os.fstat(fd)
        _require(stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and not st.st_mode & 0o022
                 and st.st_size <= _CONFIG_LIMIT)
        return json.loads(source.read().decode("utf-8"))


def _load_studio_policy(path):
    try:
        extra = _trusted_json(path)
        _require(isinstance(extra, dict) and extra.keys() <= _POLICY_KEYS)
        paths = {k: _policy_paths(extra.get(k, [])) for k in _STUDIO_DEFAULTS}
        parsed = _parse_policy_extras(extra)
        invalid = False
    except FileNotFoundError:
        paths, parsed, invalid = {}, _parse_policy_extras({}), False
    except (OSError, ValueError, RecursionError):
        paths, parsed, invalid = {}, _parse_policy_extras({}), True
    for key, defaults in _STUDIO_DEFAULTS.items():
        parsed[key] = tuple(dict.fromkeys((*_policy_paths(defaults), *paths.get(key, ()))))
    return parsed, invalid


def _local_volumes():
    """Mounted local volumes directly under /Volumes. Never touches a network mount,
    so a sleeping NAS cannot block a scan, and needs no subprocess."""
    size = 2168  # struct statfs with 64-bit inodes
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        getfsstat = getattr(libc, "getfsstat$INODE64", None) or libc.getfsstat
        getfsstat.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
        getfsstat.restype = ctypes.c_int
        count = getfsstat(None, 0, 2)  # MNT_NOWAIT
        buf = ctypes.create_string_buffer(size * (max(count, 0) + 8))
        count = min(getfsstat(buf, len(buf), 2), len(buf) // size)
        _require(count > 0)
    except (OSError, AttributeError, ValueError):
        # Without a mount table, over-protect: treat every entry as a local volume.
        return sorted(p for p in glob.glob("/Volumes/*") if not os.path.islink(p))
    out = []
    for i in range(count):
        row = buf.raw[i * size:(i + 1) * size]
        mount = os.fsdecode(row[88:1112].split(b"\0", 1)[0])
        if int.from_bytes(row[64:68], sys.byteorder) & 0x1000 and os.path.dirname(mount) == "/Volumes":  # MNT_LOCAL
            out.append(mount)
    return sorted(out)


def _discover_studio():
    """Workspace conventions on whichever volumes are mounted now: <volume>/coding, its
    numbered project groups, <volume>/服务器 and a relocated ~/Desktop/Coding."""
    found = {"project_roots": [], "service_trees": [], "link_dirs": []}
    for volume in _local_volumes():
        root = os.path.join(volume, "coding")
        if os.path.isdir(root):
            found["project_roots"].append(root)
            try:
                with os.scandir(root) as entries:
                    found["link_dirs"] += sorted(e.path for e in entries
                                                 if re.match(r"\d\d-", e.name) and e.is_dir(follow_symlinks=False))
            except OSError:
                pass  # collect_safety_context scans the root itself and reports it as unreadable.
        trees = [os.path.join(volume, "服务器")]
        trees += sorted(glob.glob(os.path.join(glob.escape(volume), "Users", "*", "Desktop", "[Cc]oding")))
        found["service_trees"] += [p for p in trees if os.path.isdir(p)]
    return found


POLICY_PATH = HOME / ".config/macpulse/safety_policy.json"
_DATA = "/system/volumes/data"


def _fold(text):
    return unicodedata.normalize("NFC", text).casefold()


def _key(path):
    path = _fold(os.path.normpath(os.fspath(path)))
    if path.startswith("//"):
        path = path[1:]
    if path == _DATA:
        return "/"
    if path.startswith(_DATA + "/"):
        path = path[len(_DATA):]
    return path


def _resolve_parent(path):
    """Resolve ancestor symlinks without dereferencing the final path leaf."""
    norm = os.path.abspath(os.path.expanduser(os.fspath(path)))
    parent, leaf = os.path.split(norm)
    if not leaf:
        return os.path.realpath(norm)
    return os.path.join(os.path.realpath(parent), leaf)


def _stat_sig(path_obj, stat_call=os.stat):
    try:
        st = stat_call(path_obj)
        return (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_size, st.st_mode, st.st_uid)
    except OSError:
        return None


def _link_sig(path_obj):
    return _stat_sig(path_obj, os.lstat)


def _policy_file_sig():
    return (str(POLICY_PATH), _link_sig(POLICY_PATH), _stat_sig(POLICY_PATH))


def _policy_stat_sig():
    # The discovered roots depend on the mounted disks as much as on the file.
    return (*_policy_file_sig(), tuple(_local_volumes()))


def path_is_same_or_inside(path: str, parent: str) -> bool:
    p = path.rstrip("/") or "/"
    par = parent.rstrip("/") or "/"
    if par == "/":
        return p.startswith("/")
    return p == par or p.startswith(par + "/")


_BASE_SERVICE_TREES = (
    "/opt/homebrew", "/usr/local", "/Library/LaunchAgents", "/Library/LaunchDaemons",
    *(str(HOME / name) for name in (
        ".Trash", ".aws", ".ssh", ".gnupg", "Library/LaunchAgents", "Library/Keychains",
        "Library/CloudStorage", "Library/Accounts", "Library/Mail", "Library/Messages", "Library/Safari",
        ".codex", ".slock", ".claude", ".gemini", ".cursor", ".agents", ".config", ".local", ".venvs",
        ".cache/codex-runtimes", ".cache/macpulse", ".cache/uv", ".cache/pip",
        ".cache/ms-playwright", "Library/Logs",
        "Library/Application Support", "Library/Containers", "Library/Group Containers",
        "Library/Preferences", "Library/Caches/Adobe", "Library/Caches/Codex",
    )),
)
_BASE_LINK_DIRS = (
    HOME, HOME / ".codex", HOME / ".cache", HOME / ".local", HOME / ".local/bin", HOME / ".local/share",
    HOME / ".gemini/config/skills", HOME / ".claude", HOME / ".claude/skills", HOME / ".agents/skills",
    HOME / ".slock", HOME / "Desktop",
    Path("/opt"), Path("/usr/local/bin"), Path("/opt/homebrew/bin"),
)

_POLICY_SIG = None
_STUDIO = {}
_POLICY_INVALID = False
_PROTECTED_GLOB_KEYS = ()
PROJECTS_DIR = None
_DEFAULT_PROJECTS_DIR = None
_PROJECTS_DIR_KEY = ""
_EXTRA_PROJECT_KEYS = ()
_RECOVERY_PREFIXES = ()
SERVICE_TREES = None
_DEFAULT_SERVICE_TREES = None
_SERVICE_TREES_KEYS = ()
LINK_DIRS = None
_DEFAULT_LINK_DIRS = None


def _apply_policy(parsed, invalid):
    global _STUDIO, _POLICY_INVALID, _PROTECTED_GLOB_KEYS
    global PROJECTS_DIR, _DEFAULT_PROJECTS_DIR, _PROJECTS_DIR_KEY, _EXTRA_PROJECT_KEYS
    global _RECOVERY_PREFIXES, SERVICE_TREES, _DEFAULT_SERVICE_TREES, _SERVICE_TREES_KEYS
    global LINK_DIRS, _DEFAULT_LINK_DIRS

    _STUDIO = parsed
    _POLICY_INVALID = invalid
    _PROTECTED_GLOB_KEYS = tuple((_fold(g), g) for g in _STUDIO["protected_globs"])
    _EXTRA_PROJECT_KEYS = tuple(_key(r) for r in _STUDIO["project_roots"][1:])
    _RECOVERY_PREFIXES = tuple(_key(r) for r in _STUDIO["recovery_prefixes"])

    new_projects = next(iter(_STUDIO["project_roots"]), str(HOME / "Desktop/coding"))
    if PROJECTS_DIR == _DEFAULT_PROJECTS_DIR:
        PROJECTS_DIR = new_projects
        _DEFAULT_PROJECTS_DIR = new_projects
        _PROJECTS_DIR_KEY = _key(new_projects)

    new_service_trees = _BASE_SERVICE_TREES[:4] + _STUDIO["service_trees"] + _BASE_SERVICE_TREES[4:]
    if SERVICE_TREES is _DEFAULT_SERVICE_TREES:
        SERVICE_TREES = new_service_trees
        _DEFAULT_SERVICE_TREES = new_service_trees
        _SERVICE_TREES_KEYS = tuple(_key(r) for r in new_service_trees)

    new_link_dirs = _BASE_LINK_DIRS + tuple(Path(p) for p in _STUDIO["project_roots"] + _STUDIO["link_dirs"])
    if LINK_DIRS is _DEFAULT_LINK_DIRS:
        LINK_DIRS = new_link_dirs
        _DEFAULT_LINK_DIRS = new_link_dirs


def _refresh_policy():
    global _POLICY_SIG
    sig = _policy_stat_sig()
    if sig == _POLICY_SIG:
        return
    parsed, invalid = _load_studio_policy(POLICY_PATH)
    for name, found in _discover_studio().items():
        parsed[name] = tuple(dict.fromkeys((*found, *parsed[name])))
    _apply_policy(parsed, invalid)
    _POLICY_SIG = sig


_refresh_policy()


def get_safety_policy():
    """Read-only view of the effective policy, including defaults and discovered roots."""
    _refresh_policy()
    return MappingProxyType({**_STUDIO, "alerts": MappingProxyType(dict(_STUDIO["alerts"])),
                             "invalid": _POLICY_INVALID})


GIB = 1 << 30


def nas_min_free_pct(alerts=None) -> float:
    """Share of a NAS that must stay free, in percent. Policy may lower it to 10, not below."""
    if alerts is None:
        _refresh_policy()
        alerts = _STUDIO["alerts"]
    value = float(alerts.get("nas_min_free_pct", 15))
    if 0 < value < 1:
        value *= 100  # Written as a fraction.
    return min(100.0, max(10.0, value))


def nas_required_free(total: int, pct: float) -> int:
    """The NAS red line for scan and execution. mp_transfer enforces the same one on its own."""
    return max(20 * GIB, min(250 * GIB, int(total * pct / 100)))


def nas_has_room(total: int, avail: int, size: int, pct: float) -> bool:
    return total > 0 and avail - size >= nas_required_free(total, pct)


def protected_globs():
    _refresh_policy()
    return _STUDIO["protected_globs"]


def _glob_candidates(name_or_path):
    """Path components to check against protected globs: bare name, or leaf + ancestors under Home/root."""
    raw = os.fspath(name_or_path)
    if not raw:
        return ()
    if not isinstance(name_or_path, os.PathLike) and "/" not in raw:
        return (raw,)
    text = os.path.expanduser(raw) if raw == "~" or raw.startswith("~/") else raw
    norm = os.path.normpath(text)
    if norm in ("", ".", "..", "/"):
        return ()
    if norm.startswith("//"):
        norm = norm[1:]
    folded = _fold(norm)
    if folded == _DATA:
        return ()
    if folded.startswith(_DATA + "/"):
        folded = folded[len(_DATA):]
    home_key = _key(HOME)
    if path_is_same_or_inside(folded, home_key):
        rel = folded[len(home_key):].lstrip("/")
        parts = [p for p in rel.split("/") if p and p not in (".", "..")]
    else:
        parts = [p for p in folded.split("/") if p and p not in (".", "..")]
    return tuple(reversed(parts))


def protected_glob_match(name):
    """The rule protecting a filename or any ancestor component of a path, or None."""
    # Asked once per file of a tree. The rules come from the file alone, so skip the mount table.
    if _policy_file_sig() != _POLICY_SIG[:3]:
        _refresh_policy()
    candidates = _glob_candidates(name)
    if not candidates:
        return None
    for part in candidates:
        key = _fold(part)
        hit = next((g for pattern, g in _PROTECTED_GLOB_KEYS if fnmatch.fnmatchcase(key, _fold(pattern))), None)
        if hit:
            return hit
    return None


_PACKAGE_SUFFIXES = (".app", ".photoslibrary", ".musiclibrary", ".tvlibrary", ".fcpbundle",
                     ".logicx", ".xcodeproj", ".xcworkspace", ".sparsebundle", ".framework",
                     ".appex", ".prefpane", ".qlgenerator")


def tilde_path(p: str) -> str:
    if p == HOME_STR:
        return "~"
    if p.startswith(HOME_STR + "/"):
        return "~" + p[len(HOME_STR):]
    return p


HARD_PROTECTED_EXACT = {
    "/", "/System", "/usr", "/bin", "/sbin", "/private", "/private/var", "/private/var/vm",
    "/private/var/db", "/private/var/folders", "/private/tmp", "/tmp", "/Library", "/Applications",
    "/Users", "/Volumes", HOME_STR, *(str(HOME / name) for name in (
        "Desktop", "Documents", "Downloads", "Movies", "Pictures", "Library", "Library/Caches", ".cache",
    )),
}

HARD_PROTECTED_PREFIXES = ("/System/", "/usr/", "/bin/", "/sbin/", "/private/", "/tmp/",
                           "/Library/", "/Applications/")

PLIST_DIRS = (HOME / "Library/LaunchAgents", Path("/Library/LaunchAgents"), Path("/Library/LaunchDaemons"))
# Ignore common container roots, never short paths in general (/opt, /srv).
_CONTAINERS = {"/", "/Users", "/Volumes", HOME_STR, "/Library", "/Applications", "/System/Volumes/Data"}
_USER_APPS = _key(HOME / "Applications")


def _is_package_or_user_app(key):
    return (path_is_same_or_inside(key, _USER_APPS)
            or any(part.endswith(_PACKAGE_SUFFIXES) for part in key.split("/")))


def _paths(value):
    """Absolute argv entries, --flag=/path, shell wrappers and PATH lists."""
    if isinstance(value, (list, dict)):
        for el in (value.values() if isinstance(value, dict) else value):
            yield from _paths(el)
    elif isinstance(value, str):
        tokens = [value]
        if " " in value or "\t" in value:
            try:
                tokens.extend(shlex.split(value))
            except ValueError:
                pass
        for token in tokens:
            if "=" in token and not token.startswith(("/", "~/")):
                token = token.split("=", 1)[1]
            for part in token.split(":"):
                if part.startswith(("/", "~/")):
                    yield os.path.expanduser(part)


# Lexical on purpose. The rule holds for any volume name, mounted or not.
_RECOVERY_RE = re.compile(r"/volumes/[^/]+/macmini-恢复-[^/]*(?:/|$)")
_APP_PATH_RE = re.compile(r"(/Applications/[^/]+\.app)", re.I)
_STATIC_SAFETY_CACHE: dict[tuple[tuple[str, ...], tuple[str, ...]], dict[str, object]] = {}


_LINK_PASSES = 3


def _read_links(folder):
    """{name: link text} for the links directly in folder, plus whether one changed underneath.

    Only a single entry that disappears is harmless. Any other error propagates, because
    a link that cannot be read may point anywhere.
    """
    found, changed = {}, False
    with os.scandir(folder) as entries:
        for entry in entries:
            try:
                if entry.is_symlink():
                    found[entry.name] = os.readlink(entry.path)
            except OSError as exc:  # EINVAL: replaced by something that is not a link.
                if exc.errno not in (errno.ENOENT, errno.EINVAL):
                    raise
                changed = True
    return found, changed


def _folder_links(folder):
    """Every (name, link text) seen in folder. An absent folder or a plain file holds no links.

    After a change the folder is read again, a bounded number of times, so that a link recreated
    under another name is not missed. An entry that stays gone points nowhere and is dropped.
    """
    try:
        if not stat.S_ISDIR(os.stat(folder).st_mode):
            return set()
    except OSError as exc:
        if exc.errno in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP):
            return set()
        raise
    links = set()
    for _ in range(_LINK_PASSES):
        try:
            found, changed = _read_links(folder)
        except (FileNotFoundError, NotADirectoryError):
            break  # The folder itself is gone.
        links.update(found.items())
        if not changed:
            break
    return links


def _collect_static_safety(plist_dirs, link_dirs):
    """Collect launchd & symlink indices, cached by directory/plist stat fingerprints.

    issues locks every action, so it only holds gaps whose reach is unknown: a folder or an
    entry that exists but cannot be read. An entry that vanished meanwhile is not one of them.
    """
    dir_sigs = tuple((str(d), _link_sig(d), _stat_sig(d)) for d in (*plist_dirs, *link_dirs))
    plist_sigs = []
    plist_files = []
    issues = set()
    for folder in plist_dirs:
        try:
            for pf in folder.iterdir():
                if pf.suffix == ".plist":
                    plist_files.append(pf)
                    plist_sigs.append((str(pf), _stat_sig(pf)))
        except FileNotFoundError:
            continue
        except OSError:
            issues.add("启动项目录不可读")

    cache_key = (tuple(str(p) for p in plist_dirs), tuple(str(p) for p in link_dirs))
    cached = _STATIC_SAFETY_CACHE.get(cache_key)
    sig_tuple = (dir_sigs, tuple(plist_sigs), tuple(sorted(issues)))
    if cached and cached["sig"] == sig_tuple:
        if all(os.path.realpath(tgt) == resolved for tgt, resolved in cached["link_resolutions"]):
            return cached["data"]

    launchd = defaultdict(set)
    links = defaultdict(set)
    broad = {_key(p) for p in _CONTAINERS}
    link_resolutions = []

    def record(index, path, source):
        # Preserve the lexical edge as well as the final destination. realpath
        # alone can skip the entire recovery drive after a compatibility fix.
        resolved = os.path.realpath(path)
        for ref in {path, resolved}:
            key = _key(ref)
            if key not in broad:
                index[key].add(source)
        return resolved

    for pf in plist_files:
        try:
            with pf.open("rb") as file:
                pl = plistlib.load(file)
            if not isinstance(pl, dict):
                raise ValueError("invalid plist")
            label = str(pl.get("Label") or pf.stem)
            for path in set(_paths(pl)):
                record(launchd, path, label)
        except FileNotFoundError:
            if os.path.lexists(pf):  # A dangling link, or a file that was just put back. Its job is unknown.
                issues.add("启动项读取失败")
        except (OSError, ValueError, TypeError, plistlib.InvalidFileException, OverflowError, ExpatError):
            issues.add("启动项读取失败")

    for folder in link_dirs:
        try:
            found = _folder_links(folder)
        except OSError:
            issues.add("软链目录不可读")
            continue
        # The kernel starts a relative link at the folder's real location, not at an alias of it.
        base = os.path.realpath(folder) if found else ""
        for name, text in sorted(found):
            target = os.path.join(base, text)
            source = tilde_path(os.path.join(os.fspath(folder), name))
            link_resolutions.append((target, record(links, target, source)))

    data = {
        "launchd_paths": {k: frozenset(v) for k, v in launchd.items()},
        "launchd_index": tuple(sorted(launchd)),
        "symlink_targets": {k: frozenset(v) for k, v in links.items()},
        "symlink_index": tuple(sorted(links)),
        "issues": tuple(sorted(issues)),
    }
    if len(issues) > len(sig_tuple[2]):
        return data  # A read error leaves no trace in the fingerprints, so ask again next time.
    if len(_STATIC_SAFETY_CACHE) >= 32:
        _STATIC_SAFETY_CACHE.clear()
    _STATIC_SAFETY_CACHE[cache_key] = {"sig": sig_tuple, "link_resolutions": tuple(link_resolutions), "data": data}
    return data


# ---------------------------------------------------------------------------
# Decisions made by the user: a marker file in a folder, or a pinned path.
# ---------------------------------------------------------------------------
SENTINEL = ".macpulse-protect"
PINS_PATH = HOME / ".config/macpulse/pinned_decisions.json"
PIN_KEYS = ("keep_paths", "protected_dirs")
_PIN_LIMIT = 2000
_pins_cache: dict[str, object] = {}


def _sentinel_above(path):
    """The nearest folder from path up to its mount root that holds the marker."""
    device = None
    while True:
        try:
            here = os.lstat(path).st_dev
        except (FileNotFoundError, NotADirectoryError):
            here = device  # A path that is already gone still has real parents.
        if device is not None and here != device:
            return None
        device = here
        try:
            os.lstat(os.path.join(path, SENTINEL))
            return path
        except (FileNotFoundError, NotADirectoryError):
            pass
        parent = os.path.dirname(path)
        if parent == path:
            return None
        path = parent


def _valid_pin_path(p: str) -> bool:
    path = Path(p)
    if len(path.parts) > 3:
        return True
    return (len(path.parts) == 3 and path.parent == Path("/Applications")
            and path.suffix.casefold() == ".app" and len(path.name) > 4)


def parse_pins(data):
    _require(isinstance(data, dict) and data.keys() <= {"version", *PIN_KEYS})
    pins = {k: _policy_paths(data.get(k, [])) for k in PIN_KEYS}
    _require(sum(map(len, pins.values())) <= _PIN_LIMIT)
    # A volume, a home or a top-level root would silently disable every view.
    _require(all(_valid_pin_path(p) for paths in pins.values() for p in paths))
    return pins


def load_pins(path=None):
    """Raises unless the file is absent or trustworthy. A link is never followed."""
    try:
        return parse_pins(_trusted_json(path or PINS_PATH, os.O_NOFOLLOW))
    except FileNotFoundError:
        return {k: () for k in PIN_KEYS}


def _pinned():
    """(pin, key) pairs, or None when the file cannot be trusted. Reread when the file changes."""
    sig = (str(PINS_PATH), _link_sig(PINS_PATH))
    if _pins_cache.get("sig") != sig:
        try:
            pins = load_pins()
            rows = tuple((p, _key(q)) for k in PIN_KEYS for p in pins[k] for q in {p, os.path.realpath(p)})
        except (OSError, ValueError, RecursionError):
            rows = None
        _pins_cache.update(sig=sig, rows=rows)
    return _pins_cache["rows"]


def user_protection(path):
    """Why the user wants path left alone, or None. Checked on the spelled and the resolved path."""
    norm = os.path.abspath(os.path.expanduser(os.fspath(path)))
    spellings = dict.fromkeys((norm, _resolve_parent(norm), os.path.realpath(norm)))
    try:
        marked = next(filter(None, map(_sentinel_above, spellings)), None)
    except OSError:
        return "无法核对上级目录中的保护标记"
    if marked:
        return f"{shown_path(tilde_path(marked))} 内有 {SENTINEL} 保护标记"
    pins = _pinned()
    if pins is None:
        return "人工保护名单读取失败，请检查 pinned_decisions.json 的内容与权限"
    for key in map(_key, spellings):
        for pin, pinned in pins:
            if path_is_same_or_inside(key, pinned):
                return f"已由你设为保护 {shown_path(tilde_path(pin))}"
            if path_is_same_or_inside(pinned, key):
                return f"内含你设为保护的 {shown_path(tilde_path(pin))}"
    return None


# Electron keeps one browser profile per partition: sign-ins, databases and drafts
# next to caches. Only the caches below can be rebuilt.
PARTITION_CACHES = ("Cache", "Cache.noindex", "Code Cache", "Code Cache.noindex", "GPUCache",
                    "DawnGraphiteCache", "DawnWebGPUCache")
_PARTITION_CACHE_KEYS = frozenset(c.casefold() for c in PARTITION_CACHES)


PARTITION_LOCK = "应用分区目录 Partitions 含登录状态与本地数据，禁止整目录清理"


def is_partition_state(key):
    """The Partitions folder, a partition, or anything in it that is not a pure cache. Expects _key()."""
    parts = key.split("/")
    if "partitions" not in parts[:-1]:
        return parts[-1] == "partitions"
    rest = parts[parts.index("partitions") + 1:]
    return len(rest) < 2 or rest[1] not in _PARTITION_CACHE_KEYS


def collect_safety_context():
    # The MCP server outlives volume mounts and policy edits, so refresh instead of trusting import time.
    _refresh_policy()
    studio = _discover_studio()
    link_dirs = LINK_DIRS
    if link_dirs is _DEFAULT_LINK_DIRS:
        link_dirs = tuple(dict.fromkeys((*link_dirs, *map(Path, studio["project_roots"] + studio["link_dirs"]))))
    static_data = _collect_static_safety(PLIST_DIRS, link_dirs)
    issues = set(static_data["issues"])
    if _POLICY_INVALID:
        issues.add("工作室保护配置读取失败")

    cmds, names, apps = [], [], set()
    try:
        # comm is the executable path, including spaces. Keep argv separately
        # for dependency evidence but never use it as a display name.
        comm = subprocess.run(["/bin/ps", "-eo", "pid=,comm="], capture_output=True, text=True,
                              errors="replace", timeout=3, check=True)
        executables = {}
        for line in comm.stdout.splitlines():
            parts = line.split(None, 1)
            if len(parts) == 2:
                executables[parts[0]] = os.path.basename(parts[1])
        # Ignore only this scanner's invocation (its argv contains the target).
        proc = subprocess.run(["/bin/ps", "-axo", "pid=,args="], capture_output=True, text=True,
                              errors="replace", timeout=3, check=True)
        if not proc.stdout.strip() or proc.returncode:
            issues.add("进程检查失败")
        my_pid = str(os.getpid())
        for line in proc.stdout.splitlines():
            parts = line.split(None, 1)
            if len(parts) != 2 or parts[0] == my_pid:
                continue
            cmd = parts[1]
            app = _APP_PATH_RE.search(cmd)
            names.append(executables.get(parts[0]) or (os.path.basename(app[1]) if app else "占用进程"))
            cmds.append(_fold(cmd))
            if app:
                apps.add(_key(app[1]))
    except (OSError, subprocess.SubprocessError):
        issues.add("进程检查失败")

    cmd_blob = "\n".join(cmds)
    active_installer_roots = frozenset(
        _key(root) for root, owner_names in INSTALLER_OWNERS.items()
        if any(_fold(x) in cmd_blob for x in owner_names)
    )

    return {"launchd_paths": static_data["launchd_paths"], "launchd_index": static_data["launchd_index"],
            "symlink_targets": static_data["symlink_targets"], "symlink_index": static_data["symlink_index"],
            "running_cmds": cmds, "running_names": names, "running_cmd_blob": cmd_blob,
            "active_installer_roots": active_installer_roots,
            "running_apps": apps, "issues": sorted(issues),
            "project_keys": tuple(_key(p) for p in studio["project_roots"]),
            "service_keys": tuple(_key(p) for p in studio["service_trees"])}


def _references(path, mapping, keys):
    """Exact, ancestor and descendant references, on component boundaries."""
    refs = set(mapping.get(path, ()))
    parent = os.path.dirname(path)
    while parent and parent != os.path.dirname(parent):
        refs.update(mapping.get(parent, ()))
        parent = os.path.dirname(parent)
    prefix = path.rstrip("/") + "/"
    i = bisect_left(keys, prefix)
    while i < len(keys) and keys[i].startswith(prefix):
        refs.update(mapping[keys[i]])
        i += 1
    return refs


def _service_keys():
    if SERVICE_TREES is _DEFAULT_SERVICE_TREES:
        return tuple(dict.fromkeys((*_SERVICE_TREES_KEYS, *(_key(r) for r in _STUDIO["service_trees"]))))
    return tuple(_key(r) for r in SERVICE_TREES)


def evaluate_safety(path, ctx):
    _refresh_policy()
    norm = os.path.abspath(os.path.expanduser(os.fspath(path)))
    parent_real = _resolve_parent(norm)
    real = os.path.realpath(norm)
    labels, links = set(), set()
    reasons = []
    paths = {_key(norm), _key(parent_real), _key(real)}
    guarded = user_protection(norm)
    if guarded:
        reasons.append(guarded)
    for p in paths:
        for name, key, results in (("launchd_paths", "launchd_index", labels),
                                   ("symlink_targets", "symlink_index", links)):
            mapping = ctx[name]
            index = ctx[key] if key in ctx else sorted(mapping)
            results.update(_references(p, mapping, index))

    service_keys = (*_service_keys(), *ctx.get("service_keys", ()))
    projects_key = _PROJECTS_DIR_KEY if PROJECTS_DIR == _DEFAULT_PROJECTS_DIR else _key(PROJECTS_DIR)
    if any(_is_package_or_user_app(p) for p in paths):
        reasons.append("封装包或用户应用目录，禁止删除或外移")
    if any(any(path_is_same_or_inside(p, _key(pref)) for pref in _RECOVERY_PREFIXES) or _RECOVERY_RE.match(p) for p in paths):
        reasons.append("恢复目录仍承载 Homebrew、Codex 和后台服务，移动任何子项都可能断开依赖")
    if any(path_is_same_or_inside(p, root_key) for p in paths for root_key in service_keys):
        reasons.append("服务、运行环境或应用状态目录，移动可能导致服务中断或数据丢失")
    if any(path_is_same_or_inside(p, root) for p in paths for root in (projects_key, *_EXTRA_PROJECT_KEYS, *ctx.get("project_keys", ()))):
        reasons.append("工程与后台任务工作区")
    hard_exact = {_key(c) for c in HARD_PROTECTED_EXACT}
    hard_prefixes = tuple(_key(c) for c in HARD_PROTECTED_PREFIXES)
    if any(p in hard_exact or any(path_is_same_or_inside(p, pref) for pref in hard_prefixes) for p in paths):
        reasons.append("系统、应用或用户资料根目录")
    if any(part in _SENSITIVE_DOTFILES or part.startswith(".env.") for p in paths for part in p.split("/")):
        reasons.append("敏感配置或凭证目录")
    if Path(norm).suffix.lower() in {".db", ".sqlite", ".sqlite3", ".plist", ".keychain-db"}:
        reasons.append("数据库或配置文件")
    if any(is_partition_state(p) for p in paths):
        reasons.append(PARTITION_LOCK)
    if norm != real:
        reasons.append("路径经过软链或别名")
    if labels:
        reasons.append("启动项依赖 " + "、".join(sorted(labels)[:3]))
    if links:
        reasons.append("软链指向此处 " + "、".join(sorted(set(map(shown_path, links)))[:3]))

    active = set()
    cmd_blob = ctx.get("running_cmd_blob")
    cmd_blob_folded = None if cmd_blob is None else _fold(cmd_blob)
    has_cmd_hit = True if cmd_blob_folded is None else any(len(c) > 4 and c in cmd_blob_folded for c in paths)
    if has_cmd_hit:
        names = ctx.get("running_names", ())
        for i, cmd in enumerate(ctx["running_cmds"]):
            cmd_folded = _fold(cmd)
            if any(len(c) > 4 and c in cmd_folded for c in paths):
                if i < len(names):
                    active.add(names[i])
                else:
                    app = _APP_PATH_RE.search(cmd)
                    active.add(Path(app[1]).stem if app else "占用进程")
                if len(active) >= 3:
                    break
    running_apps = {_key(a) for a in ctx.get("running_apps", ())}
    if paths & running_apps:
        active.add(os.path.basename(norm))
    active_roots = ctx.get("active_installer_roots")
    if active_roots is not None:
        if active_roots:
            root_keys = {_key(r) for r in active_roots}
            if any(path_is_same_or_inside(p, rk) for p in paths for rk in root_keys):
                reasons.append("相关软件或更新程序仍在运行")
    else:
        folded_cmds = [_fold(cmd) for cmd in ctx.get("running_cmds", ())]
        for root, owner_names in INSTALLER_OWNERS.items():
            rk = _key(root)
            if (any(path_is_same_or_inside(p, rk) for p in paths)
                    and any(_fold(x) in cmd for cmd in folded_cmds for x in owner_names)):
                reasons.append("相关软件或更新程序仍在运行")
                break
    if active:
        reasons.append("进程正在使用或引用该路径")
    if _POLICY_INVALID and "工作室保护配置读取失败" not in ctx.get("issues", ()):
        reasons.append("工作室保护配置读取失败")
    reasons.extend(ctx.get("issues", []))
    return {"hard_protected": bool(reasons), "hard_reason": "；".join(reasons),
            "launchd_refs": sorted(labels)[:5], "symlink_refs": sorted(links)[:4],
            "active_procs": sorted(active)[:3]}


# Narrow positive rules. A directory called Cache, a large size, an old
# timestamp, or the absence of known references is never sufficient.
INSTALLER_OWNERS = {
    HOME / "Library/Caches/com.lemon.lvpro": ("剪映", "Jianying", "CapCut", "com.lemon.lvpro"),
    HOME / "Library/Caches/com.openai.codex": ("Codex.app", "com.openai.codex"),
    HOME / "Library/Caches/Homebrew/downloads": ("/bin/brew", "/Library/Homebrew/"),
}
MEDIA_DIRS = {HOME / "Desktop", HOME / "Downloads", HOME / "Movies"}
MIN_CACHE_AGE = 7 * 86400


def file_action(path):
    norm = os.path.abspath(os.path.expanduser(os.fspath(path)))
    parent_real = _resolve_parent(norm)
    real = os.path.realpath(norm)
    p = Path(norm)
    if any(_is_package_or_user_app(_key(c)) for c in (norm, parent_real, real)):
        return "keep"
    if any(protected_glob_match(c) for c in (norm, parent_real, real)):
        return "keep"
    if p.suffix.lower() in {".dmg", ".pkg", ".zip"} and any(root in p.parents for root in INSTALLER_OWNERS):
        return "trash"
    if (not p.name.startswith(".")
            and p.parent in MEDIA_DIRS
            and p.suffix.lower() in {".mov", ".mp4", ".m4v", ".mkv", ".wav", ".aiff"}):
        return "move_external"
    return "keep"


def _require_unguarded(path):
    guarded = user_protection(path)
    if guarded:
        raise ValueError(guarded)


def check_file(path, identity, action, safety):
    """Fail closed. Used both for the initial recommendation and right before mutation."""
    if safety["hard_protected"] or safety["active_procs"]:
        raise ValueError(safety["hard_reason"] or "该路径受保护")
    _require_unguarded(path)
    if action not in ("trash", "move_external") or file_action(path) != action:
        raise ValueError("未匹配可操作的文件类型和路径")
    p = Path(path)
    st = p.lstat()
    if p.resolve(strict=True) != p or not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        raise ValueError("只允许独立普通文件，目录、软链和共享硬链接已锁定")
    if file_identity(st) != identity:
        raise ValueError("文件标识缺失或文件已变化，请重新扫描")
    _reject_protected_content(str(p))
    _reject_recent_master(p.name, st)
    if action == "trash" and time.time() - max(st.st_mtime, st.st_ctime) < MIN_CACHE_AGE:
        raise ValueError("更新包最近七天有变化，暂时保留")
    # lsof returns 1 without diagnostics only when no matching open file was found.
    # Use -w (suppress unrelated mount warnings), never -b (which skips stat on the target itself on macOS).
    result = subprocess.run(["/usr/sbin/lsof", "-w", "-nP", "-F", "p", "--", str(p)],
                            capture_output=True, timeout=3)
    if result.stdout or result.returncode == 0:
        raise ValueError("检测到打开的文件句柄")
    if result.returncode != 1 or result.stderr:
        raise ValueError("文件占用检查不完整")


# Whole-directory authority is separate from the installer/file policy.
# A scan must have a complete local snapshot. Only a subsequent user action
# may execute it. The model can veto but cannot widen this scope.
DATA_ROOTS = tuple(HOME / name for name in ("Desktop", "Downloads", "Documents", "Movies", "Pictures"))
_STATE_SUFFIXES = (".sqlite", ".sqlite3", ".db", ".db-wal", ".sqlite-wal", ".plist",
                   ".keychain-db", ".keychain", ".dylib", ".kext", ".bundle", ".xpc",
                   ".plugin", ".component", ".photoslibrary", ".sparseimage")


def is_package_path(path):
    return any(part.endswith(_PACKAGE_SUFFIXES) for part in _key(os.fspath(path)).split("/"))


def in_data_folder(path):
    p = Path(path)
    return (p.is_absolute() and os.path.normpath(p) == os.fspath(p)
            and not _is_package_or_user_app(_key(p))
            and any(base in p.parents and not any(part.startswith(".") or part.casefold().endswith(
                        (".bundle", ".xpc", ".plugin", ".component", ".kext"))
                        for part in p.relative_to(base).parts)
                    for base in DATA_ROOTS))


def _unprotected(safety):
    return (isinstance(safety, dict) and safety.get("hard_protected") is False
            and all(safety.get(k) == [] for k in ("active_procs", "symlink_refs", "launchd_refs")))


def dir_action(path, identity=None, safety=None, *, reviewed=False, partial=True):
    _refresh_policy()
    if (reviewed is not True or partial is not False or not in_data_folder(path)
            or not _unprotected(safety) or not isinstance(identity, dict)
            or any(type(identity.get(k)) is not int for k in ("device", "inode", "mtime_ns", "ctime_ns", "mode"))
            or not stat.S_ISDIR(identity["mode"]) or os.fspath(path).casefold().endswith(_STATE_SUFFIXES)):
        return "keep"
    root = _key(path)
    # A movable ancestor must not smuggle a protected descendant across a volume.
    if any(path_is_same_or_inside(_key(p), root) for p in
           (*SERVICE_TREES, PROJECTS_DIR, *_STUDIO["project_roots"], *_STUDIO["recovery_prefixes"])):
        return "keep"
    return "move_external"


def _lock_report(path, directory):
    """(report, exit status) of one native handle check. Malformed output never passes for evidence."""
    helper = helper_path("mp_locks")
    if not helper:
        raise ValueError("缺少原生占用检查程序")
    args = [helper, *(["--tree"] if directory else []), os.fspath(path)]
    proc = subprocess.run(args, capture_output=True, timeout=180 if directory else 8)
    if proc.returncode not in (0, 1):  # 1 still carries a report: something holds the path, or not all is known.
        raise ValueError(f"原生占用检查异常退出（{proc.returncode}）")
    try:
        doc = json.loads(proc.stdout)
    except ValueError:
        doc = None
    counts = ("matched_pids", "matched_fds", "exact_pids", "cwd_hits", "executable_hits")
    if (not isinstance(doc, dict) or proc.stderr
            or any(type(doc.get(k)) is not int or doc[k] < 0 for k in counts)
            or type(doc.get("pids_listed")) is not int or doc["pids_listed"] <= 0):
        raise ValueError("原生进程检测未返回完整证据")
    return doc, proc.returncode


def outer_app(exe):
    """Outermost .app around an executable, so that a helper counts as its application."""
    parts = os.fspath(exe).split("/")
    for i, part in enumerate(parts[:-1]):
        if i and len(part) > 4 and part.casefold().endswith(".app") and not parts[0]:
            return "/".join(parts[:i + 1])
    return None


def lock_holders(path, *, directory=False):
    """({pid: executable path}, complete). Incomplete evidence must never lead to an action."""
    doc, code = _lock_report(path, directory)
    rows = doc.get("holders")
    if not isinstance(rows, list) or any(not isinstance(r, dict) or type(r.get("pid")) is not int or r["pid"] <= 0
                                         or not isinstance(r.get("path"), str) for r in rows):
        raise ValueError("原生进程检测未返回占用进程")
    complete = (code == 0 and doc.get("ok") is True and doc.get("cross_uid_unknown") is False
                and len(rows) == doc["matched_pids"] >= doc["exact_pids"])
    return {r["pid"]: r["path"] or str(r.get("name") or "") for r in rows}, complete


def require_native_idle(path, *, directory=False):
    doc, code = _lock_report(path, directory)
    if any(doc[k] for k in ("matched_pids", "matched_fds", "exact_pids", "cwd_hits", "executable_hits")):
        raise ValueError(f"检测到进程占用，匹配进程 {doc['matched_pids']}，直接引用 {doc['exact_pids']}")
    if (code or doc.get("ok") is not True or doc.get("cross_uid_unknown") is not False
            or doc.get("is_actively_held") is not False or doc.get("reason") is not None):
        raise ValueError(f"无法完整核实进程句柄，{doc.get('reason') or 'invalid_report'}")


# The complete intermediate render, as opposed to the chunks it is assembled from.
MASTER_GLOB, MASTER_HOURS = "*full_rgba*.mov", 72


def recent_master(name, st, now=None):
    """Moving or copying a file can keep an old mtime, so the inode change counts as well."""
    return (fnmatch.fnmatchcase(unicodedata.normalize("NFC", name).casefold(), MASTER_GLOB)
            and (time.time() if now is None else now) - max(st.st_mtime, st.st_ctime) <= MASTER_HOURS * 3600)


def _reject_recent_master(name, st):
    if recent_master(name, st):
        raise ValueError(f"完整中间母层「{name}」最近 {MASTER_HOURS} 小时内有变化，已锁定")


def _reject_protected_content(name):
    parts = [part for part in os.fspath(name).split("/") if part]
    if any(_fold(part) == SENTINEL for part in parts):
        raise ValueError(f"目录内有 {SENTINEL} 保护标记，禁止整目录外移")
    rule = protected_glob_match(name)
    if rule:
        raise ValueError(f"目录含受保护的工程、源码、数据库或成片素材「{name}」，命中规则 {rule}，禁止整目录外移")


def check_dir_offload(path, identity, safety, *, reviewed=False, partial=True):
    p = Path(path)
    _require_unguarded(p)
    keys = {_key(p), _key(os.path.realpath(p))}
    if any(path_is_same_or_inside(a, b) or path_is_same_or_inside(b, a) for a in keys for b in _service_keys()):
        raise ValueError((safety or {}).get("hard_reason") or "服务、智能体或应用状态目录禁止整目录外移")
    if dir_action(p, identity, safety, reviewed=reviewed, partial=partial) != "move_external":
        raise ValueError((safety or {}).get("hard_reason") or "未通过用户资料目录外移审核")
    st = p.lstat()
    if (p.resolve(strict=True) != p or p.is_mount() or not stat.S_ISDIR(st.st_mode)
            or st.st_uid != os.getuid() or file_identity(st) != identity):
        raise ValueError("目录身份、所有权或挂载状态不符")
    # The folder may itself be, or sit inside, a protected deliverable such as 成片 or 原材料.
    base = next((b for b in DATA_ROOTS if b in p.parents), p.parent)
    for name in p.relative_to(base).parts:
        _reject_protected_content(name)
    # Review the entire tree, including entries omitted from the top-N display.
    def unreadable(exc):
        raise exc
    for _, dirs, files, fd in os.fwalk(p, onerror=unreadable, follow_symlinks=False):
        for name in dirs + files:
            _reject_protected_content(name)
            child = os.stat(name, dir_fd=fd, follow_symlinks=False)
            _reject_recent_master(name, child)
            if (child.st_uid != st.st_uid or child.st_dev != st.st_dev
                    or name.casefold().endswith(_PACKAGE_SUFFIXES + _STATE_SUFFIXES)
                    or (name.startswith(".") and name not in (".DS_Store", ".localized"))
                    or not (stat.S_ISDIR(child.st_mode) or
                            (stat.S_ISREG(child.st_mode) and child.st_nlink == 1
                             and not child.st_mode & 0o111))):
                raise ValueError("目录含封装包、运行状态、挂载点、共享链接或非独立用户资料")
    require_native_idle(p, directory=True)
    if file_identity(p.lstat()) != identity:
        raise ValueError("目录在审核期间发生变化")
