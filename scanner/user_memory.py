"""What the user decided about a file or folder, bound to the object and not only to its path.

A mark to keep something protects everything below it and errs towards protection. A mark
that something is obsolete covers exactly the object the user confirmed, as it was at that
moment. Any sign of change voids it until the user confirms again.

Nothing here grants permission to act. Every writer needs confirmed_by_user=True, which a
caller may only pass on after the user has answered. A model must never supply it.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from bisect import bisect_left
from contextlib import contextmanager
import ctypes
import datetime as dt
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import time
import uuid

import scan_safety
from path_privacy import shown_path
from scan_io import BEIJING, atomic_write, json_bytes
from scan_safety import SENTINEL, _key, _resolve_parent, _valid_pin_path, tilde_path

MEMORY_PATH = Path.home() / ".config/macpulse/user_context_memory.json"
SCHEMA_VERSION = 1

KEEP, ARCHIVE, OBSOLETE = INTENTS = ("keep_long_term", "plan_archive", "confirmed_obsolete")
SOURCES = ("user_click", "user_confirmed_qa", "sentinel")
ACTIVE, INVALIDATED, REVOKED = STATUSES = ("active", "invalidated", "revoked")
IDENTITY_FIELDS = ("device_id", "uid", "volume_uuid", "dev", "ino", "canonical_path", "display_path")
_FIELDS = frozenset(("id", "intent", "source", "note", "created_at", "updated_at", "expires_at", "status",
                     "invalidated_reason", *IDENTITY_FIELDS))

NOTE_LIMIT = 500
ROW_LIMIT = 2000
FILE_LIMIT = 4 * 1024 * 1024
LOCK_SECONDS = 3.0
CHECK_SECONDS = 1.0
WALK_LIMIT = 200_000
SF_DATALESS = 0x40000000
# Finder rewrites these when a folder is merely looked at.
_VIEW_FILES = frozenset((".DS_Store", ".localized"))
_ID = re.compile(r"mem_[0-9a-f]{16}")


class MemoryStoreError(ValueError):
    """The file cannot be trusted or understood. It is never overwritten in that state."""


class ConfirmationRequired(PermissionError):
    """A change was requested without an explicit decision by the user."""


def _need(condition, message="用户标记文件内容无效"):
    if not condition:
        raise MemoryStoreError(message)


def _need_user(confirmed_by_user):
    if confirmed_by_user is not True:  # A truthy string from a model reply is no confirmation.
        raise ConfirmationRequired("用户标记只能在用户明确确认后写入")


# ---------------------------------------------------------------------------
# Object identity
# ---------------------------------------------------------------------------
class _AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_ushort)] + [
        (n, ctypes.c_uint32) for n in ("common", "vol", "dir", "file", "fork")]


def volume_uuid(path) -> str:
    """UUID of the volume that really holds path, spelled as diskutil does, or ''.

    Asked of the path itself. The system and the data volume share one st_dev and the mount
    point /, so neither of them can tell the two apart. Starts no process.
    """
    try:
        call = ctypes.CDLL(None, use_errno=True).getattrlist
        call.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_ulong]
        wanted = _AttrList(5, 0, 0, 0x80000000 | 0x00040000, 0, 0, 0)  # ATTR_VOL_INFO | ATTR_VOL_UUID
        buf = ctypes.create_string_buffer(20)
        if call(os.fsencode(path), ctypes.byref(wanted), buf, len(buf), 0x1):  # FSOPT_NOFOLLOW
            return ""
    except (OSError, AttributeError, ValueError):
        return ""
    raw = buf.raw[4:20]
    return str(uuid.UUID(bytes=raw)).upper() if any(raw) else ""


_device_id = None


def device_id() -> str:
    """A stable pseudonym of this Mac. The hardware UUID itself is never stored."""
    global _device_id
    if _device_id is None:
        raw, wait = (ctypes.c_ubyte * 16)(), (ctypes.c_long * 2)(1, 0)
        try:
            ok = ctypes.CDLL(None).gethostuuid(raw, ctypes.byref(wait)) == 0 and any(raw)
        except (OSError, AttributeError):
            ok = False
        _device_id = "mac_" + hashlib.sha256(b"macpulse-device:" + bytes(raw)).hexdigest()[:16] if ok else "unknown"
    return _device_id


def _absolute(path) -> str:
    text = os.fspath(path)
    if not isinstance(text, str) or "\0" in text or not text.startswith(("/", "~/")):
        raise ValueError("需要绝对路径")
    return os.path.abspath(os.path.expanduser(text))


def object_identity(path) -> dict:
    """The seven identity fields of an existing object. Links are resolved."""
    lexical = _absolute(path)
    real = os.path.realpath(lexical)
    st = os.lstat(real)
    return {"device_id": device_id(), "uid": os.getuid(), "volume_uuid": volume_uuid(real),
            "dev": st.st_dev, "ino": st.st_ino, "canonical_path": real, "display_path": tilde_path(lexical)}


# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------
def _now(now=None):
    now = dt.datetime.now(BEIJING) if now is None else now
    if not isinstance(now, dt.datetime) or now.tzinfo is None:
        raise ValueError("时间须带时区")
    return now.astimezone(BEIJING)


def _stamp(when):
    return when.isoformat(timespec="microseconds")


def _when(text):
    _need(isinstance(text, str) and len(text) <= 40)
    try:
        when = dt.datetime.fromisoformat(text)
    except ValueError:
        raise MemoryStoreError("用户标记文件内的时间无效") from None
    _need(when.tzinfo is not None, "用户标记文件内的时间缺少时区")
    return when


def _ns(when):
    """Exact, as a float second has no room for nanoseconds."""
    return (when - dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc)) // dt.timedelta(microseconds=1) * 1000


def _clean_row(row):
    _need(isinstance(row, dict) and row.keys() == _FIELDS)
    _need(isinstance(row["id"], str) and _ID.fullmatch(row["id"]))
    _need(row["intent"] in INTENTS and row["source"] in SOURCES and row["status"] in STATUSES)
    _need(all(isinstance(row[k], str) for k in ("note", "invalidated_reason", "device_id", "volume_uuid",
                                                "canonical_path", "display_path")))
    _need(len(row["note"]) <= NOTE_LIMIT)
    _need(all(type(row[k]) is int for k in ("uid", "dev", "ino")))
    path = row["canonical_path"]
    _need(path.startswith("/") and "\0" not in path and os.path.normpath(path) == path and _valid_pin_path(path))
    for key in ("created_at", "updated_at"):
        _when(row[key])
    if row["expires_at"] is not None:
        _when(row["expires_at"])
    return dict(row)


@contextmanager
def _folder(path, create=False):
    """Descriptor of the private folder that holds the file. Yields None if there is none."""
    parent = path.parent
    if create:
        parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        yield None
        return
    except OSError as exc:
        raise MemoryStoreError("用户标记所在目录不可用或是软链") from exc
    try:
        st = os.fstat(fd)
        _need(st.st_uid == os.getuid() and not st.st_mode & 0o022, "用户标记所在目录的归属或权限不安全")
        yield fd
    finally:
        os.close(fd)


def _read(folder, name):
    """Checks the opened file, so swapping the name afterwards has no effect."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=folder)
    except FileNotFoundError:
        return []
    except OSError as exc:
        raise MemoryStoreError("用户标记文件是软链" if exc.errno == errno.ELOOP else "用户标记文件不可读") from exc
    with os.fdopen(fd, "rb") as source:
        st = os.fstat(fd)
        _need(stat.S_ISREG(st.st_mode) and st.st_nlink == 1, "用户标记文件不是独立的普通文件")
        _need(st.st_uid == os.getuid(), "用户标记文件不属于当前用户")
        _need(stat.S_IMODE(st.st_mode) == 0o600, "用户标记文件权限须为 0600")
        _need(st.st_size <= FILE_LIMIT, "用户标记文件过大")
        raw = source.read(FILE_LIMIT + 1)
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError) as exc:
        raise MemoryStoreError("用户标记文件不是有效的 JSON") from exc
    _need(isinstance(doc, dict) and doc.keys() == {"schema_version", "memories"}
          and type(doc["schema_version"]) is int and isinstance(doc["memories"], list))
    _need(doc["schema_version"] == SCHEMA_VERSION, "用户标记文件的版本不受支持")
    _need(len(doc["memories"]) <= ROW_LIMIT)
    rows = [_clean_row(r) for r in doc["memories"]]
    _need(len({r["id"] for r in rows}) == len(rows))
    return rows


def _lock(folder):
    deadline = time.monotonic() + LOCK_SECONDS
    while True:
        try:
            return fcntl.flock(folder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise MemoryStoreError("用户标记文件正被其他程序写入，请稍后重试") from None
            time.sleep(0.02)


def _edit(memory_path, change):
    """Read, change and publish under one lock. change(rows) returns (new rows, result)."""
    path = Path(memory_path or MEMORY_PATH)
    with _folder(path, create=True) as folder:
        _need(folder is not None, "用户标记所在目录不可用")
        _lock(folder)
        before = _read(folder, path.name)  # Raises rather than replace a file it cannot trust.
        rows, result = change([dict(r) for r in before])
        if rows != before:
            if len(rows) > ROW_LIMIT:
                raise ValueError(f"用户标记已达 {ROW_LIMIT} 条上限，请先清除不再需要的标记")
            data = json_bytes({"schema_version": SCHEMA_VERSION, "memories": [_clean_row(r) for r in rows]})
            if len(data) > FILE_LIMIT:
                raise ValueError("用户标记文件已达大小上限，请先清除不再需要的标记")
            atomic_write(path, data, sync=True)  # A private 0600 staging file is renamed into place.
            os.fsync(folder)
        return result


# ---------------------------------------------------------------------------
# Public store
# ---------------------------------------------------------------------------
def load_memories(memory_path=None) -> list:
    """Every stored mark, including revoked ones. An absent file holds none.

    Raises MemoryStoreError if the file cannot be trusted. Reporting that as "no marks" would
    silently drop a protection.
    """
    path = Path(memory_path or MEMORY_PATH)
    with _folder(path) as folder:
        return [] if folder is None else _read(folder, path.name)


def set_memory(path, intent, *, source, confirmed_by_user=False, note="", expires_at=None,
               expected_identity=None, memory_path=None, now=None) -> dict:
    """Store one decision and return it. There is one mark per object, a new one replaces it.

    expected_identity is the identity of the scanned row the user was looking at. A path that
    has led to something else since then is refused.
    """
    _need_user(confirmed_by_user)
    if intent not in INTENTS or source not in SOURCES:
        raise ValueError("意图或来源无效")
    if not isinstance(note, str) or len(note) > NOTE_LIMIT or any(ord(c) < 32 and c != "\n" for c in note):
        raise ValueError(f"备注须为不超过 {NOTE_LIMIT} 字的文本")
    moment = _now(now)
    if expires_at is not None:
        expires_at = _now(expires_at if isinstance(expires_at, dt.datetime) else _when(expires_at))
        if expires_at <= moment:
            raise ValueError("有效期须晚于当前时间")
    lexical = _absolute(path)
    if intent == OBSOLETE and os.path.islink(_resolve_parent(lexical)):
        raise ValueError("这是软链，请对真实目标单独确认")
    identity = object_identity(lexical)
    # A volume, a home or a top-level root would silently cover nearly everything.
    if not _valid_pin_path(identity["canonical_path"]):
        raise ValueError("不能标记整个卷、用户目录或顶层目录")
    if intent == OBSOLETE and not identity["volume_uuid"]:
        raise ValueError("无法识别所在的卷，不能保存此标记")
    if expected_identity is not None and (
            not isinstance(expected_identity, dict)
            or (expected_identity.get("device"), expected_identity.get("inode")) != (identity["dev"], identity["ino"])):
        raise ValueError("目标已不是扫描时的对象，请重新扫描后再确认")
    if source == "sentinel":
        try:
            marked = intent == KEEP and scan_safety._sentinel_above(identity["canonical_path"])
        except OSError:
            marked = None
        if not marked:
            raise ValueError(f"未找到 {SENTINEL} 保护标记")
    stamp = _stamp(moment)

    def change(rows):
        old = next((r for r in rows if _same_object(r, identity)), None)
        # created_at is the moment the decision rests on. Confirming "obsolete" again restarts it.
        kept = old and old["status"] == ACTIVE and old["intent"] == intent and intent != OBSOLETE
        row = {"id": old["id"] if old else "mem_" + uuid.uuid4().hex[:16], **identity, "intent": intent,
               "source": source, "note": note.strip(), "created_at": old["created_at"] if kept else stamp,
               "updated_at": stamp, "expires_at": _stamp(expires_at) if expires_at else None,
               "status": ACTIVE, "invalidated_reason": ""}
        return [r for r in rows if r is not old] + [row], dict(row)

    return _edit(memory_path, change)


def revoke_memory(target, *, confirmed_by_user=False, memory_path=None, now=None) -> list:
    """Withdraw a mark by its id, or every mark on a path. Returns what was withdrawn."""
    _need_user(confirmed_by_user)
    text = os.fspath(target)
    by_id = bool(_ID.fullmatch(text))
    keys = set() if by_id else {_key(p) for p in (_absolute(text), os.path.realpath(_absolute(text)))}
    stamp = _stamp(_now(now))

    def change(rows):
        done = []
        for r in rows:
            if r["status"] != REVOKED and (r["id"] == text if by_id else _key(r["canonical_path"]) in keys):
                r.update(status=REVOKED, updated_at=stamp)
                done.append(dict(r))
        return rows, done

    return _edit(memory_path, change)


def purge_memories(*, confirmed_by_user=False, memory_path=None, ids=None, status=None, source=None) -> int:
    """Erase marks for good, by default all of them together with the file.

    Without a filter this also removes a damaged file, which nothing else here will touch. Its
    marks cannot be counted, so the result is 0.
    """
    _need_user(confirmed_by_user)
    filters = {"id": ids, "status": status, "source": source}
    filters = {k: {v} if isinstance(v, str) else set(v) for k, v in filters.items() if v is not None}
    if filters:
        def change(rows):
            left = [r for r in rows if not all(r[k] in wanted for k, wanted in filters.items())]
            return left, len(rows) - len(left)
        return _edit(memory_path, change)
    path = Path(memory_path or MEMORY_PATH)
    with _folder(path) as folder:
        if folder is None:
            return 0
        _lock(folder)
        try:
            count = len(_read(folder, path.name))
        except MemoryStoreError:
            count = 0
        try:
            os.unlink(path.name, dir_fd=folder)  # Removes a link itself, never what it leads to.
        except FileNotFoundError:
            return 0
        os.fsync(folder)
        return count


# ---------------------------------------------------------------------------
# Lookup
# ---------------------------------------------------------------------------
def _same_object(row, identity):
    return bool(row["volume_uuid"]) and row["volume_uuid"] == identity["volume_uuid"] and row["ino"] == identity["ino"]


def written_since(path, moment_ns, deadline):
    """True once anything in path is newer than the moment, False if nothing is, None if not all was seen.

    Folder times count too: moving an old file in keeps its own time. Never follows a link,
    enters another volume or opens a cloud placeholder.
    """
    try:
        top = os.lstat(path)
    except OSError:
        return None
    if top.st_mtime_ns > moment_ns:
        return True
    if not stat.S_ISDIR(top.st_mode):
        return False
    if getattr(top, "st_flags", 0) & SF_DATALESS:
        return None
    complete, seen, stack = True, 0, [path]
    while stack:
        if time.monotonic() >= deadline:
            return None
        try:
            with os.scandir(stack.pop()) as entries:
                for entry in entries:
                    seen += 1
                    if seen > WALK_LIMIT or (not seen & 127 and time.monotonic() >= deadline):
                        return None
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        complete = False
                        continue
                    if st.st_mtime_ns > moment_ns and entry.name not in _VIEW_FILES:
                        return True
                    if stat.S_ISDIR(st.st_mode):
                        if st.st_dev != top.st_dev or getattr(st, "st_flags", 0) & SF_DATALESS:
                            complete = False
                        else:
                            stack.append(entry.path)
        except OSError:
            complete = False
    return False if complete else None


class MemoryIndex:
    """Marks arranged for many lookups. Revoked ones are left out."""

    def __init__(self, rows):
        self.rows = [r for r in rows if r["status"] != REVOKED]
        self.by_path, self.by_object = {}, {}
        for r in self.rows:
            self.by_path.setdefault(_key(r["canonical_path"]), []).append(r)
            if r["volume_uuid"]:
                self.by_object.setdefault((r["volume_uuid"], r["ino"]), []).append(r)
        self.keeps = sorted((_key(r["canonical_path"]), r["id"], r) for r in self.rows
                            if r["intent"] == KEEP and r["status"] == ACTIVE)
        self.keep_paths = [k for k, _, _ in self.keeps]

    def kept_below(self, key, moment):
        """Marked descendants that are still there."""
        prefix = key.rstrip("/") + "/"
        out = []
        for i in range(bisect_left(self.keep_paths, prefix), len(self.keeps)):
            if not self.keep_paths[i].startswith(prefix):
                break
            row = self.keeps[i][2]
            if not _expired(row, moment) and os.path.lexists(row["canonical_path"]):
                out.append(row)
        return out


def _expired(row, moment):
    return row["expires_at"] is not None and _when(row["expires_at"]) <= moment


def _live(path):
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return {"volume_uuid": volume_uuid(path), "dev": st.st_dev, "ino": st.st_ino}


def _view(row, relation, below, *, effective=True, reason="", needs_reconfirm=False, conflicts=()):
    return {**row, "relation": relation, "inherited": relation == "ancestor", "effective": effective,
            "reason": reason, "needs_reconfirm": needs_reconfirm or not effective,
            "conflict_ids": [r["id"] for r in conflicts], "kept_below": [r["display_path"] for r in below]}


def _unchanged(row, live):
    """The best that can be said on a volume without a UUID."""
    return row["volume_uuid"] == live["volume_uuid"] and row["ino"] == live["ino"]


def _find_keep(index, real, moment):
    """The nearest mark to keep at or above real: (row, relation, the object was replaced)."""
    here, relation = real, "self"
    while True:
        live, key = _live(here), _key(here)
        exact = index.by_object.get((live["volume_uuid"], live["ino"]), ()) if live and live["volume_uuid"] else ()
        for row in exact:
            if row["intent"] == KEEP and row["status"] == ACTIVE and not _expired(row, moment):
                return row, relation, False
        # The path still carries the mark although another object took it over. Protection stays
        # until the user decides, unless there already is a newer decision on the new object.
        if not any(r["status"] == ACTIVE and _key(r["canonical_path"]) == key for r in exact):
            for row in index.by_path.get(key, ()):
                if row["intent"] == KEEP and row["status"] == ACTIVE and not _expired(row, moment):
                    return row, relation, live is not None and not _unchanged(row, live)
        parent = os.path.dirname(here)
        if parent == here:
            return None
        here, relation = parent, "ancestor"


def _void_reason(row, key, live, moment, newest_mtime, deadline):
    """(reason, final). Final means the mark is dead. Otherwise it only cannot be checked right now."""
    if _expired(row, moment):
        return "标记已过有效期", True
    if row["device_id"] != device_id() or row["uid"] != os.getuid():
        return "标记来自另一台电脑或另一个用户", True
    if live is None:
        return "目标当前不可访问，可能是磁盘未连接", False
    if not live["volume_uuid"] or not row["volume_uuid"]:
        return "无法核实所在的卷", False
    if live["volume_uuid"] != row["volume_uuid"]:
        return "所在的卷已更换", True
    if live["ino"] != row["ino"]:
        return "原路径已被另一个对象使用", True
    if row["intent"] != OBSOLETE:
        return "", False
    if live["dev"] != row["dev"]:
        return "设备号已变化，可能重新挂载过磁盘", True
    if _key(row["canonical_path"]) != key:
        return "目标已移动到其他位置", True
    moment_ns = _ns(_when(row["created_at"]))
    if newest_mtime is not None and int(newest_mtime * 1_000_000_000) > moment_ns:
        return "标记之后又有新的写入", True
    written = written_since(row["canonical_path"], moment_ns, deadline)
    if written:
        return "标记之后又有新的写入", True
    return ("", False) if written is False else ("限时内未能确认标记之后没有新写入", False)


def resolve_memory_for_path(path, *, memories=None, memory_path=None, newest_mtime=None, deadline=None,
                            now=None, persist_invalidation=True):
    """The decision that applies to path, or None.

    The result is the stored mark plus:
      relation         self, ancestor (inherited, only ever keep_long_term) or contains
                       (path holds something the user wants to keep)
      effective        False if the mark was voided or cannot be verified. Never act on it then.
      reason           why it is not effective, or what has to be confirmed again
      needs_reconfirm  the user should decide again
      conflict_ids     other marks that point the other way
      kept_below       paths inside path that the user wants to keep, whatever the mark itself says

    newest_mtime may add a write time the caller already knows. It cannot replace the check here.
    A voided mark is stored as invalidated, unless memories (rows or a MemoryIndex) are supplied
    by the caller or persist_invalidation is False. That is the only write without a confirmation,
    and it can only take a mark away.
    """
    moment = _now(now)
    deadline = time.monotonic() + CHECK_SECONDS if deadline is None else deadline
    stored = memories is None
    if not isinstance(memories, MemoryIndex):
        memories = MemoryIndex(load_memories(memory_path) if stored else memories)
    index = memories
    if not index.rows:
        return None
    lexical = _absolute(path)
    parent_real, real = _resolve_parent(lexical), os.path.realpath(lexical)
    key, live = _key(real), _live(real)

    own = []
    if key == _key(parent_real):  # A link is not the object it leads to. Only protection passes through it.
        rows = [*(index.by_object.get((live["volume_uuid"], live["ino"]), ()) if live and live["volume_uuid"] else ()),
                *index.by_path.get(key, ())]
        own = list({r["id"]: r for r in rows if r["intent"] != KEEP}.values())
    below = index.kept_below(key, moment)

    valid, voided, dead = [], [], {}
    for row in own:
        if row["status"] == INVALIDATED:
            voided.append((row, row["invalidated_reason"]))
            continue
        reason, final = _void_reason(row, key, live, moment, newest_mtime, deadline)
        if final:
            dead[row["id"]] = (row["updated_at"], reason)
            row = {**row, "status": INVALIDATED, "invalidated_reason": reason}
        elif not reason and below:
            reason = f"内含你标记为长期保留的 {shown_path(below[0]['display_path'])}"
        (voided if reason else valid).append((row, reason))
    if dead and stored and persist_invalidation:
        try:
            _invalidate(dead, memory_path, moment)
        except (OSError, MemoryStoreError):
            pass  # The answer below is the same, and the next lookup tries again.

    keep = _find_keep(index, real, moment)
    if keep:
        row, relation, replaced = keep
        return _view(row, relation, below, needs_reconfirm=replaced, conflicts=[r for r, _ in valid],
                     reason="原路径上的对象已被替换，仍按保护处理，请重新确认" if replaced else "")
    if valid:
        return _view(max((r for r, _ in valid), key=lambda r: _when(r["updated_at"])), "self", below)
    if voided:
        row, reason = max(voided, key=lambda v: (v[0]["status"] == ACTIVE, _when(v[0]["updated_at"])))
        return _view(row, "self", below, effective=False, reason=reason, conflicts=below)
    return _view(below[0], "contains", below) if below else None


def _invalidate(dead, memory_path, moment):
    stamp = _stamp(moment)

    def change(rows):
        for r in rows:
            seen, reason = dead.get(r["id"], (None, ""))
            if r["status"] == ACTIVE and r["updated_at"] == seen:  # Not if the user confirmed again meanwhile.
                r.update(status=INVALIDATED, invalidated_reason=reason, updated_at=stamp)
        return rows, None

    _edit(memory_path, change)
