"""Consent-gated, read-only local session context index for MacPulse v5.

Four independent privacy permissions are stored in ~/.config/macpulse/context_consent.json
(0600, atomic write):
  1. allow_project_discovery  — index project/session titles, workspace paths, timestamps
  2. allow_session_read       — bounded read of relevant session snippets / brain artifacts
  3. allow_cloud_summary      — allow sending double-redacted summary payloads to a cloud model
  4. allow_mcp_context        — allow exposing context association counts to external MCP clients

Enabling any one permission never implies any of the other three. Credentials are hard-denied
at every adapter boundary, upstream databases are opened strictly read-only in short transactions,
and every stored or outbound snippet passes through double path_privacy.redact_secrets().
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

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
import sqlite3
import stat
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

from path_privacy import redact_secrets, redact_tree, redact_wxid, shown_path
from scan_io import BEIJING, atomic_write, json_bytes
import scan_safety
from scan_safety import _key, path_is_same_or_inside, tilde_path

CONSENT_PATH = Path.home() / ".config/macpulse/context_consent.json"
CACHE_DIR = Path.home() / ".cache/macpulse/context"
INDEX_DB_PATH = CACHE_DIR / "context_index.sqlite"

CONSENT_SCHEMA_VERSION = 1
INDEX_SCHEMA_VERSION = 1

CONSENT_FLAGS = (
    "allow_project_discovery",
    "allow_session_read",
    "allow_cloud_summary",
    "allow_mcp_context",
)
ALL_SOURCES = ("antigravity", "codex", "claude", "session_mesh")
DEFAULT_SOURCES = {
    "antigravity": True,
    "codex": False,
    "claude": False,
    "session_mesh": False,
}
DEFAULT_CONSENT = {
    "schema_version": CONSENT_SCHEMA_VERSION,
    "allow_project_discovery": False,
    "allow_session_read": False,
    "allow_cloud_summary": False,
    "allow_mcp_context": False,
    "sources": dict(DEFAULT_SOURCES),
    "include_memories": False,
    "include_archived": False,
    "excluded_paths": [],
    "retention_days": 90,
}

_CONSENT_KEYS = frozenset(DEFAULT_CONSENT.keys())
_CONSENT_FILE_LIMIT = 256 * 1024
_LOCK_SECONDS = 3.0

# Hardcoded NEVER-read credential filenames, directory names and suffixes.
DENIED_FILENAMES = frozenset({
    "auth.json",
    "config.toml",
    ".env",
    "cookies",
    "cookies-journal",
    "cookies-wal",
    "login data",
    "login data-journal",
    "login data-wal",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    "credentials",
    "credentials.json",
})
DENIED_DIRNAMES = frozenset({
    "keychains",
    "cookies",
    ".ssh",
    ".aws",
    ".gnupg",
})
DENIED_SUFFIXES = (
    ".key",
    ".pem",
    ".p12",
    ".keystore",
    ".kdbx",
    ".keychain",
    ".keychain-db",
)

# Sampling bounds
HEAD_SAMPLE_BYTES = 16 * 1024
TAIL_SAMPLE_BYTES = 64 * 1024
FINGERPRINT_EDGE_BYTES = 4096
BRAIN_FILE_MAX_BYTES = 64 * 1024
PROJECT_JSON_MAX_BYTES = 256 * 1024
SESSION_INDEX_MAX_BYTES = 4 * 1024 * 1024
SESSION_MESH_MAX_BYTES = 2 * 1024 * 1024
SESSION_MESH_TIMEOUT_SEC = 2.0
SQLITE_RO_TIMEOUT_SEC = 1.5
BRAIN_FILES = ("task.md", "implementation_plan.md", "walkthrough.md")

SF_DATALESS = 0x40000000
_CONTROL = frozenset(("Cc", "Cs", "Zl", "Zp"))
_REORDER = frozenset(("LRE", "RLE", "LRO", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"))
_CAMEL_RE = re.compile(r"[A-Z]+(?=[A-Z][a-z]|\d|\b)|[A-Z]?[a-z]+|\d+")
_CJK_RUN_RE = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+")
_WORD_RE = re.compile(r"[A-Za-z0-9]+|[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+")
_SESSION_REF_RE = re.compile(r"^(antigravity|codex|claude|session_mesh):([^\0\n\r]{1,256})$")


class ConsentStoreError(ValueError):
    """Raised when the consent configuration file is untrusted, symlinked or corrupt."""


class ContextStoreError(ValueError):
    """Raised when the private context cache directory or index is unsafe."""


# ---------------------------------------------------------------------------
# Text hygiene, double redaction & credential hard-deny
# ---------------------------------------------------------------------------
def _clean_text(value: str, limit: int = 400) -> str:
    """Apply redact_secrets twice and scrub control/BiDi characters."""
    raw = str(value or "")
    # Explicit double redaction pass before storage or egress.
    pass1 = redact_secrets(raw)
    pass2 = redact_secrets(pass1)
    cleaned = "".join(
        " " if (c != "\n" and unicodedata.category(c) in _CONTROL) or unicodedata.bidirectional(c) in _REORDER else c
        for c in pass2
    )
    cleaned = re.sub(r"[ \t\r]+", " ", cleaned)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned).strip()
    if limit > 0 and len(cleaned) > limit:
        return cleaned[: max(1, limit - 1)] + "…"
    return cleaned


def _fold_parts(path_str: str) -> list[str]:
    norm = unicodedata.normalize("NFC", path_str).casefold()
    return [p for p in norm.replace("\\", "/").split("/") if p]


def is_credential_path(path: str | os.PathLike[str]) -> bool:
    """Hard-deny credential filenames, directories and suffixes on lexical and resolved paths."""
    try:
        raw = os.fspath(path)
    except TypeError:
        return True
    if not isinstance(raw, str) or not raw or "\0" in raw or len(raw) > 4096:
        return True
    expanded = os.path.expanduser(raw) if raw == "~" or raw.startswith("~/") else raw
    candidates = [expanded]
    try:
        real = os.path.realpath(expanded)
        if real != expanded:
            candidates.append(real)
    except (OSError, ValueError, RecursionError):
        return True

    for candidate in candidates:
        parts = _fold_parts(candidate)
        for i, part in enumerate(parts):
            if part in DENIED_FILENAMES or part in DENIED_DIRNAMES:
                return True
            if part.startswith(".env.") or part == ".env":
                return True
            if part.endswith(DENIED_SUFFIXES):
                return True
            if i > 0 and parts[i - 1] == "library" and part in ("keychains", "cookies"):
                return True
    return False


def _is_excluded(path_str: str, excluded_keys: tuple[str, ...]) -> bool:
    if not path_str or not excluded_keys:
        return False
    p_key = _key(path_str)
    try:
        r_key = _key(os.path.realpath(path_str))
    except OSError:
        r_key = p_key
    for ex in excluded_keys:
        if path_is_same_or_inside(p_key, ex) or path_is_same_or_inside(r_key, ex):
            return True
    return False


def _excluded_keys(consent: dict) -> tuple[str, ...]:
    out = []
    for p in consent.get("excluded_paths") or ():
        if isinstance(p, str) and p.strip():
            expanded = os.path.abspath(os.path.expanduser(p.strip()))
            out.append(_key(expanded))
            try:
                real = os.path.realpath(expanded)
                rk = _key(real)
                if rk not in out:
                    out.append(rk)
            except OSError:
                pass
    return tuple(out)


# ---------------------------------------------------------------------------
# Mount & filesystem safety (non-blocking MNT_NOWAIT kernel mount table)
# ---------------------------------------------------------------------------
def _mounts() -> list[tuple[str, bool]]:
    """Return [(mount_point_key, is_local)] sorted longest prefix first."""
    size = 2168  # macOS struct statfs with 64-bit inodes
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        getfsstat = getattr(libc, "getfsstat$INODE64", None) or libc.getfsstat
        getfsstat.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
        getfsstat.restype = ctypes.c_int
        count = getfsstat(None, 0, 2)  # MNT_NOWAIT
        buf = ctypes.create_string_buffer(size * (max(count, 0) + 8))
        count = min(getfsstat(buf, len(buf), 2), len(buf) // size)
    except (OSError, AttributeError, ValueError):
        count = 0
    rows: list[tuple[str, bool]] = []
    for i in range(count):
        row = buf.raw[i * size:(i + 1) * size]
        mount = os.fsdecode(row[88:1112].split(b"\0", 1)[0])
        is_local = bool(int.from_bytes(row[64:68], sys.byteorder) & 0x1000)  # MNT_LOCAL
        rows.append((_key(mount), is_local))
    if not rows:
        rows = [(_key(v), True) for v in scan_safety._local_volumes()] + [("/volumes", False), ("/", True)]
    return sorted(rows, key=lambda r: -len(r[0]))


def _is_network_path(path: str, mounts: list[tuple[str, bool]] | None = None) -> bool:
    table = _mounts() if mounts is None else mounts
    key = _key(path)
    return not next((local for mount, local in table if path_is_same_or_inside(key, mount)), True)


def _is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)


def _verify_local_dir(path: str | Path, *, allow_symlink_root: bool = False,
                      mounts: list[tuple[str, bool]] | None = None) -> tuple[str | None, str]:
    """Verify a directory exists, sits on a local volume, and is owned by current UID.

    Returns (resolved_path, error_reason).
    """
    raw = os.path.abspath(os.path.expanduser(os.fspath(path)))
    if is_credential_path(raw):
        return None, "credential_path_denied"
    try:
        lst = os.lstat(raw)
    except OSError:
        return None, "not_found"
    if stat.S_ISLNK(lst.st_mode) and not allow_symlink_root:
        return None, "symlink_rejected"
    try:
        real = os.path.realpath(raw)
    except OSError:
        return None, "unresolvable"
    if is_credential_path(real):
        return None, "credential_path_denied"
    if _is_network_path(real, mounts):
        return None, "network_mount_rejected"
    try:
        st = os.stat(real)
    except OSError:
        return None, "target_unavailable"
    if not stat.S_ISDIR(st.st_mode):
        return None, "not_a_directory"
    if _is_dataless(st):
        return None, "dataless_placeholder"
    if st.st_uid != os.getuid():
        return None, "unowned_target_rejected"
    return real, ""


# ---------------------------------------------------------------------------
# 4-Way Separate Consent Store (~/.config/macpulse/context_consent.json)
# ---------------------------------------------------------------------------
def _need_consent(cond: bool, msg: str = "隐私授权配置无效") -> None:
    if not cond:
        raise ConsentStoreError(msg)


def _validate_consent(cfg: object, *, strict_keys: bool = True) -> dict:
    """Validate and normalize a consent dict without ever auto-enabling any flag."""
    _need_consent(isinstance(cfg, dict), "隐私授权配置必须是 JSON 对象")
    if strict_keys:
        unknown = set(cfg.keys()) - _CONSENT_KEYS
        _need_consent(not unknown, f"隐私授权配置包含未知字段: {sorted(unknown)}")
    out = {
        "schema_version": CONSENT_SCHEMA_VERSION,
        "allow_project_discovery": False,
        "allow_session_read": False,
        "allow_cloud_summary": False,
        "allow_mcp_context": False,
        "sources": dict(DEFAULT_SOURCES),
        "include_memories": False,
        "include_archived": False,
        "excluded_paths": [],
        "retention_days": 90,
    }
    if "schema_version" in cfg:
        _need_consent(type(cfg["schema_version"]) is int and cfg["schema_version"] == CONSENT_SCHEMA_VERSION,
                      "隐私授权配置版本不受支持")
    for flag in CONSENT_FLAGS:
        if flag in cfg:
            _need_consent(type(cfg[flag]) is bool, f"授权开关 {flag} 必须是布尔值")
            out[flag] = cfg[flag]
    for flag in ("include_memories", "include_archived"):
        if flag in cfg:
            _need_consent(type(cfg[flag]) is bool, f"选项 {flag} 必须是布尔值")
            out[flag] = cfg[flag]
    if "sources" in cfg:
        srcs = cfg["sources"]
        _need_consent(isinstance(srcs, dict), "sources 必须是对象")
        bad_src = set(srcs.keys()) - set(ALL_SOURCES)
        _need_consent(not bad_src, f"包含不支持的上下文来源: {sorted(bad_src)}")
        merged = dict(DEFAULT_SOURCES)
        for k, v in srcs.items():
            _need_consent(type(v) is bool, f"来源开关 {k} 必须是布尔值")
            merged[k] = v
        out["sources"] = merged
    if "excluded_paths" in cfg:
        exc = cfg["excluded_paths"]
        _need_consent(isinstance(exc, list) and len(exc) <= 500, "excluded_paths 格式无效")
        cleaned_exc: list[str] = []
        for item in exc:
            _need_consent(isinstance(item, str) and 0 < len(item.strip()) <= 4096 and "\0" not in item,
                          "excluded_paths 包含无效路径")
            cleaned_exc.append(item.strip())
        out["excluded_paths"] = list(dict.fromkeys(cleaned_exc))
    if "retention_days" in cfg:
        rd = cfg["retention_days"]
        _need_consent(type(rd) is int and 1 <= rd <= 3650, "retention_days 必须为 1–3650 之间的整数")
        out["retention_days"] = rd
    return out


@contextmanager
def _private_dir_fd(path: Path, *, create: bool = False, err_cls=ConsentStoreError):
    parent = path.parent
    if create:
        parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        yield None
        return
    except OSError as exc:
        raise err_cls("配置目录不可用或是软链") from exc
    try:
        st = os.fstat(fd)
        if st.st_uid != os.getuid() or (st.st_mode & 0o022):
            raise err_cls("配置目录归属或权限不安全")
        yield fd
    finally:
        os.close(fd)


def _flock_dir(fd: int, err_cls=ConsentStoreError) -> None:
    deadline = time.monotonic() + _LOCK_SECONDS
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise err_cls("配置文件正被其他进程占用") from None
            time.sleep(0.02)


def load_consent(path: str | os.PathLike[str] | None = None) -> dict:
    """Load the 4-way consent store. Missing file returns all-False fail-closed defaults."""
    target = Path(path) if path is not None else CONSENT_PATH
    with _private_dir_fd(target, create=False, err_cls=ConsentStoreError) as dir_fd:
        if dir_fd is None:
            return _validate_consent(DEFAULT_CONSENT)
        try:
            fd = os.open(target.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
        except FileNotFoundError:
            return _validate_consent(DEFAULT_CONSENT)
        except OSError as exc:
            msg = "隐私授权文件是软链" if exc.errno == errno.ELOOP else "隐私授权文件不可读"
            raise ConsentStoreError(msg) from exc
        with os.fdopen(fd, "rb") as src:
            st = os.fstat(fd)
            _need_consent(stat.S_ISREG(st.st_mode) and st.st_nlink == 1, "隐私授权文件不是独立普通文件")
            _need_consent(st.st_uid == os.getuid(), "隐私授权文件不属于当前用户")
            _need_consent(stat.S_IMODE(st.st_mode) == 0o600, "隐私授权文件权限须为 0600")
            _need_consent(st.st_size <= _CONSENT_FILE_LIMIT, "隐私授权文件过大")
            raw = src.read(_CONSENT_FILE_LIMIT + 1)
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError) as exc:
        raise ConsentStoreError("隐私授权文件不是有效 JSON") from exc
    return _validate_consent(doc, strict_keys=True)


def save_consent(cfg: dict, path: str | os.PathLike[str] | None = None) -> dict:
    """Validate and atomically write the 4-way consent store with 0600 permissions."""
    cleaned = _validate_consent(cfg, strict_keys=True)
    target = Path(path) if path is not None else CONSENT_PATH
    data = json_bytes(cleaned)
    with _private_dir_fd(target, create=True, err_cls=ConsentStoreError) as dir_fd:
        _need_consent(dir_fd is not None, "配置目录不可用")
        _flock_dir(dir_fd, err_cls=ConsentStoreError)
        # Ensure we do not replace through a symlink at target.
        try:
            lst = os.lstat(target)
            if stat.S_ISLNK(lst.st_mode):
                raise ConsentStoreError("目标授权文件是软链，拒绝写入")
        except FileNotFoundError:
            pass
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".macpulse-consent-", delete=False) as tf:
            tmp = Path(tf.name)
            try:
                os.fchmod(tf.fileno(), 0o600)
                tf.write(data)
                tf.flush()
                os.fsync(tf.fileno())
                tf.close()
                os.replace(tmp, target)
                os.fsync(dir_fd)
            finally:
                tmp.unlink(missing_ok=True)
    return cleaned


def _resolve_consent(consent: dict | None, consent_path: str | os.PathLike[str] | None = None) -> tuple[dict | None, str]:
    """Return (normalized_consent, error_reason). Fails closed on error."""
    try:
        if consent is None:
            return load_consent(consent_path), ""
        return _validate_consent(consent, strict_keys=True), ""
    except (ConsentStoreError, OSError, ValueError) as exc:
        return None, f"consent_invalid:{exc}"


def check_mcp_context_allowed(consent: dict | None = None, *, consent_path: str | os.PathLike[str] | None = None) -> bool:
    """Independent gate for external MCP context exposure (never implied by other flags)."""
    cfg, err = _resolve_consent(consent, consent_path)
    return bool(cfg and not err and cfg["allow_mcp_context"] is True)


# ---------------------------------------------------------------------------
# Tokenizer: canonical path, dir prefixes, project names, CamelCase, CJK bigrams
# ---------------------------------------------------------------------------
def tokenize_for_index(text: str = "", paths: tuple[str, ...] | list[str] = ()) -> str:
    """Produce searchable space-separated tokens for FTS5."""
    tokens: list[str] = []
    seen: set[str] = set()

    def push(tok: str) -> None:
        t = unicodedata.normalize("NFC", tok).casefold().strip()
        if t and t not in seen:
            seen.add(t)
            tokens.append(t)

    def push_text(chunk: str) -> None:
        if not chunk:
            return
        norm = unicodedata.normalize("NFC", chunk)
        for m in _WORD_RE.finditer(norm):
            seg = m.group(0)
            if _CJK_RUN_RE.fullmatch(seg):
                push(seg)
                if len(seg) >= 2:
                    for i in range(len(seg) - 1):
                        push(seg[i:i + 2])
            else:
                push(seg)
                # CamelCase splitting
                parts = _CAMEL_RE.findall(seg)
                if len(parts) > 1:
                    for p in parts:
                        push(p)
        # Also split underscore/hyphen compounds explicitly
        for raw_piece in re.split(r"[/\\._\-:\s]+", norm):
            if raw_piece:
                push(raw_piece)
                for p in _CAMEL_RE.findall(raw_piece):
                    push(p)

    for p in paths:
        if not isinstance(p, str) or not p.strip():
            continue
        clean_p = os.path.normpath(p.strip())
        push(clean_p)
        parts = [seg for seg in clean_p.split("/") if seg]
        # Directory prefixes for exact/prefix matching, and leaf/parent tokens (skip generic system ancestors)
        acc = ""
        for idx, seg in enumerate(parts):
            acc = f"{acc}/{seg}"
            if idx >= len(parts) - 2:
                push(acc)
                push_text(seg)

    if text:
        push_text(text)

    return " ".join(tokens[:1024])


def _fts_query_terms(query: str, path: str | None = None) -> list[str]:
    """Build safe FTS5 MATCH tokens from user query and optional path basename.

    Parent directories are matched via exact canonical path prefixes in session_paths,
    never as loose OR tokens in FTS5 (which would falsely collide siblings under /Users/me or /tmp).
    Bare numeric tokens (e.g., '04', '2025') are omitted from loose OR queries to avoid cross-project noise.
    """
    leaf = os.path.basename(os.path.normpath(path)) if path else ""
    combined = f"{query or ''} {leaf}".strip()
    raw_tokens = tokenize_for_index(combined, ()).split()
    safe: list[str] = []
    seen: set[str] = set()
    for t in raw_tokens:
        if t.startswith("/") or (len(t) == 1 and t.isascii()) or t.isdigit():
            continue
        escaped = t.replace('"', "")
        if escaped and escaped not in seen:
            seen.add(escaped)
            safe.append(escaped)
        if len(safe) >= 16:
            break
    # FTS splits full paths on punctuation. A leaf like tmp_ablation_exp_04
    # under /tmp_work would otherwise match every sibling through "tmp".
    # Keep explicit single-term searches and genuinely repeated names.
    if path and len(safe) > 1:
        parent = os.path.dirname(os.path.normpath(path))
        ancestors = {part.casefold() for part in _WORD_RE.findall(unicodedata.normalize("NFC", parent))}
        return [t for t in safe if t not in ancestors] or safe
    return safe


# ---------------------------------------------------------------------------
# Bounded file reading & 6-tuple incremental fingerprint
# ---------------------------------------------------------------------------
def compute_file_fingerprint(path: str, *, read_offset: int | None = None) -> dict | None:
    """Compute (dev, ino, mtime_ns, size, read_offset, content_sha256_prefix).

    Refuses symlinks, credentials, dataless placeholders and non-regular files.
    """
    if is_credential_path(path):
        return None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or _is_dataless(st):
            return None
        size = st.st_size
        hasher = hashlib.sha256()
        if size <= FINGERPRINT_EDGE_BYTES * 2:
            head = os.pread(fd, size, 0) if size > 0 else b""
            hasher.update(head)
        else:
            head = os.pread(fd, FINGERPRINT_EDGE_BYTES, 0)
            tail = os.pread(fd, FINGERPRINT_EDGE_BYTES, size - FINGERPRINT_EDGE_BYTES)
            hasher.update(head)
            hasher.update(b"\x00TAIL\x00")
            hasher.update(tail)
        offset = size if read_offset is None else min(size, max(0, int(read_offset)))
        return {
            "dev": st.st_dev,
            "ino": st.st_ino,
            "mtime_ns": st.st_mtime_ns,
            "size": size,
            "read_offset": offset,
            "content_sha256_prefix": hasher.hexdigest()[:24],
        }
    except OSError:
        return None
    finally:
        os.close(fd)


def _fingerprint_tuple(fp: dict) -> tuple:
    return (
        int(fp["dev"]),
        int(fp["ino"]),
        int(fp["mtime_ns"]),
        int(fp["size"]),
        int(fp["read_offset"]),
        str(fp["content_sha256_prefix"]),
    )


def _read_bounded_head_tail(path: str, head_bytes: int = HEAD_SAMPLE_BYTES,
                            tail_bytes: int = TAIL_SAMPLE_BYTES) -> tuple[bytes, bytes, str, dict | None]:
    """Read full file if small, else head_bytes + tail_bytes with seek.

    Returns (head_data, tail_data, sampling, fingerprint).
    sampling is 'full' or 'head_tail'.
    """
    if is_credential_path(path):
        return b"", b"", "denied", None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return b"", b"", "unavailable", None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or _is_dataless(st):
            return b"", b"", "unavailable", None
        size = st.st_size
        hasher = hashlib.sha256()
        if size <= head_bytes + tail_bytes:
            data = os.pread(fd, size, 0) if size > 0 else b""
            if size <= FINGERPRINT_EDGE_BYTES * 2:
                hasher.update(data)
            else:
                hasher.update(data[:FINGERPRINT_EDGE_BYTES])
                hasher.update(b"\x00TAIL\x00")
                hasher.update(data[-FINGERPRINT_EDGE_BYTES:])
            fp = {
                "dev": st.st_dev,
                "ino": st.st_ino,
                "mtime_ns": st.st_mtime_ns,
                "size": size,
                "read_offset": size,
                "content_sha256_prefix": hasher.hexdigest()[:24],
            }
            return data, b"", "full", fp
        head = os.pread(fd, head_bytes, 0)
        tail = os.pread(fd, tail_bytes, size - tail_bytes)
        hasher.update(head[:FINGERPRINT_EDGE_BYTES])
        hasher.update(b"\x00TAIL\x00")
        hasher.update(tail[-FINGERPRINT_EDGE_BYTES:])
        fp = {
            "dev": st.st_dev,
            "ino": st.st_ino,
            "mtime_ns": st.st_mtime_ns,
            "size": size,
            "read_offset": size,
            "content_sha256_prefix": hasher.hexdigest()[:24],
        }
        return head, tail, "head_tail", fp
    except OSError:
        return b"", b"", "unavailable", None
    finally:
        os.close(fd)


def _read_bounded_file(path: str, max_bytes: int) -> tuple[bytes | None, bool]:
    """Read up to max_bytes from a regular non-symlink non-credential file. Returns (data, truncated)."""
    if is_credential_path(path):
        return None, False
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return None, False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or _is_dataless(st):
            return None, False
        chunk = os.pread(fd, max_bytes + 1, 0)
        truncated = len(chunk) > max_bytes
        return chunk[:max_bytes], truncated
    except OSError:
        return None, False
    finally:
        os.close(fd)


# ---------------------------------------------------------------------------
# Timestamp helpers
# ---------------------------------------------------------------------------
def _parse_ts(value: object, fallback_ts: float = 0.0) -> tuple[str, float]:
    """Parse ISO string or numeric epoch into (ISO+08:00, epoch_seconds)."""
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        ts = float(value)
        if ts > 1e12:  # milliseconds
            ts /= 1000.0
        if 0 < ts < 4e9:
            return dt.datetime.fromtimestamp(ts, BEIJING).isoformat(timespec="seconds"), ts
    if isinstance(value, str) and value.strip():
        s = value.strip()
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        # SQLite/Go datetime strings like "2026-12-15 10:20:30" or RFC3339 with nanoseconds
        s = re.sub(r"(\.\d{6})\d+", r"\1", s)
        try:
            parsed = dt.datetime.fromisoformat(s)
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=dt.timezone.utc)
            ts = parsed.timestamp()
            return parsed.astimezone(BEIJING).isoformat(timespec="seconds"), ts
        except ValueError:
            pass
    if fallback_ts > 0:
        return dt.datetime.fromtimestamp(fallback_ts, BEIJING).isoformat(timespec="seconds"), fallback_ts
    now_ts = time.time()
    return dt.datetime.fromtimestamp(now_ts, BEIJING).isoformat(timespec="seconds"), now_ts


def _extract_uris_to_paths(raw: object) -> list[str]:
    """Convert workspace_uris JSON array or text into canonical filesystem paths."""
    items: list[str] = []
    if isinstance(raw, list):
        items = [str(x) for x in raw if x]
    elif isinstance(raw, str) and raw.strip():
        s = raw.strip()
        if s.startswith("["):
            try:
                parsed = json.loads(s)
                if isinstance(parsed, list):
                    items = [str(x) for x in parsed if x]
            except ValueError:
                items = [s]
        else:
            items = [part.strip() for part in re.split(r"[\n,;]+", s) if part.strip()]
    out: list[str] = []
    seen: set[str] = set()
    for entry in items:
        p = entry
        if entry.startswith("file://"):
            parsed = urllib.parse.urlparse(entry)
            p = urllib.parse.unquote(parsed.path)
        elif entry.startswith("~/"):
            p = os.path.expanduser(entry)
        if p.startswith("/") and "\0" not in p:
            norm = os.path.normpath(p)
            if not is_credential_path(norm) and norm not in seen:
                seen.add(norm)
                out.append(norm)
    return out


# ---------------------------------------------------------------------------
# Private Context SQLite Index (~/.cache/macpulse/context/context_index.sqlite)
# ---------------------------------------------------------------------------
class _ContextDB:
    """Private 0700/0600 SQLite context store with PRAGMA secure_delete and FTS5."""

    def __init__(self, db_path: Path, *, create: bool = True, readonly: bool = False):
        self.db_path = Path(db_path)
        self.create = create
        self.readonly = readonly and not create
        self.conn: sqlite3.Connection | None = None
        self.fts_secure_delete = False

    def __enter__(self) -> _ContextDB:
        parent = self.db_path.parent
        if self.create:
            parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            try:
                os.chmod(parent, 0o700)
            except OSError:
                pass
        if not parent.exists():
            return self
        lst_parent = os.lstat(parent)
        if stat.S_ISLNK(lst_parent.st_mode) or lst_parent.st_uid != os.getuid():
            raise ContextStoreError("上下文缓存目录不安全")
        if not self.create and not self.db_path.exists():
            return self
        if self.db_path.exists():
            lst = os.lstat(self.db_path)
            if stat.S_ISLNK(lst.st_mode) or lst.st_uid != os.getuid():
                raise ContextStoreError("上下文索引文件不安全")
        if self.readonly:
            uri = f"file:{urllib.parse.quote(str(self.db_path), safe='/')}?mode=ro"
            conn = sqlite3.connect(uri, uri=True, timeout=SQLITE_RO_TIMEOUT_SEC)
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA query_only = ON")
            conn.execute("PRAGMA busy_timeout = 1500")
        else:
            conn = sqlite3.connect(str(self.db_path), timeout=SQLITE_RO_TIMEOUT_SEC)
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA secure_delete = ON")
            conn.execute("PRAGMA busy_timeout = 1500")
            conn.execute("PRAGMA foreign_keys = ON")
            if self.create:
                conn.execute("PRAGMA journal_mode = WAL")
                self._init_schema(conn)
                self._ensure_mode_0600()
        self.conn = conn
        return self

    def _ensure_mode_0600(self) -> None:
        for suffix in ("", "-wal", "-shm"):
            p = Path(str(self.db_path) + suffix)
            if p.exists() and not p.is_symlink():
                try:
                    os.chmod(p, 0o600)
                except OSError:
                    pass

    def _init_schema(self, conn: sqlite3.Connection) -> None:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS source_files (
                file_key TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                real_path TEXT NOT NULL,
                dev INTEGER NOT NULL,
                ino INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                size INTEGER NOT NULL,
                read_offset INTEGER NOT NULL,
                content_sha256_prefix TEXT NOT NULL,
                sampling TEXT NOT NULL,
                synced_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_source_files_source ON source_files(source);
            CREATE TABLE IF NOT EXISTS sessions (
                session_ref TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                native_id TEXT NOT NULL,
                title TEXT NOT NULL,
                preview TEXT NOT NULL,
                workspace_paths_json TEXT NOT NULL,
                project_name TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                updated_ts REAL NOT NULL,
                archived INTEGER NOT NULL DEFAULT 0,
                is_memory INTEGER NOT NULL DEFAULT 0,
                sampling TEXT NOT NULL DEFAULT 'metadata',
                source_file TEXT NOT NULL DEFAULT '',
                fingerprint_json TEXT NOT NULL DEFAULT '{}',
                collected_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_sessions_source ON sessions(source);
            CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_ts DESC);
            CREATE TABLE IF NOT EXISTS session_paths (
                session_ref TEXT NOT NULL,
                canonical_path TEXT NOT NULL,
                path_key TEXT NOT NULL,
                PRIMARY KEY (session_ref, path_key)
            );
            CREATE INDEX IF NOT EXISTS idx_session_paths_key ON session_paths(path_key);
            CREATE VIRTUAL TABLE IF NOT EXISTS sessions_fts USING fts5(
                session_ref UNINDEXED,
                source UNINDEXED,
                tokens,
                title,
                workspace,
                project,
                preview,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            """
        )
        try:
            conn.execute("INSERT INTO sessions_fts(sessions_fts, rank) VALUES('secure-delete', 1)")
            self.fts_secure_delete = True
        except sqlite3.Error:
            self.fts_secure_delete = False
        conn.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', ?)",
                     (str(INDEX_SCHEMA_VERSION),))
        conn.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('fts_secure_delete', ?)",
                     ("1" if self.fts_secure_delete else "0",))
        conn.commit()

    def __exit__(self, exc_type, exc, tb) -> None:
        if self.conn is not None:
            try:
                if exc_type is None and self.create:
                    self._ensure_mode_0600()
            finally:
                self.conn.close()
                self.conn = None


def _upsert_session(conn: sqlite3.Connection, row: dict) -> None:
    """Insert or replace one redacted session record and its path/FTS rows."""
    ref = row["session_ref"]
    title = _clean_text(row.get("title") or "", 240)
    preview = _clean_text(row.get("preview") or "", 600)
    paths = [p for p in (row.get("workspace_paths") or []) if isinstance(p, str) and p.startswith("/")
             and not is_credential_path(p)]
    project_name = _clean_text(row.get("project_name") or (os.path.basename(paths[0]) if paths else ""), 120)
    tokens = tokenize_for_index(f"{title} {project_name} {preview}", paths)

    conn.execute("DELETE FROM sessions_fts WHERE session_ref = ?", (ref,))
    conn.execute("DELETE FROM session_paths WHERE session_ref = ?", (ref,))
    conn.execute(
        """
        INSERT OR REPLACE INTO sessions (
            session_ref, source, native_id, title, preview, workspace_paths_json,
            project_name, updated_at, updated_ts, archived, is_memory,
            sampling, source_file, fingerprint_json, collected_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            ref,
            row["source"],
            str(row.get("native_id") or ""),
            title,
            preview,
            json.dumps(paths, ensure_ascii=False),
            project_name,
            str(row.get("updated_at") or ""),
            float(row.get("updated_ts") or 0.0),
            1 if row.get("archived") else 0,
            1 if row.get("is_memory") else 0,
            str(row.get("sampling") or "metadata"),
            str(row.get("source_file") or ""),
            json.dumps(row.get("fingerprint") or {}, ensure_ascii=False),
            str(row.get("collected_at") or ""),
        ),
    )
    for p in paths:
        conn.execute(
            "INSERT OR IGNORE INTO session_paths(session_ref, canonical_path, path_key) VALUES(?, ?, ?)",
            (ref, p, _key(p)),
        )
    conn.execute(
        """
        INSERT INTO sessions_fts(session_ref, source, tokens, title, workspace, project, preview)
        VALUES(?, ?, ?, ?, ?, ?, ?)
        """,
        (ref, row["source"], tokens, title, " ".join(shown_path(tilde_path(p)) for p in paths), project_name, preview),
    )


def _delete_sessions_for_source_file(conn: sqlite3.Connection, source: str, file_key: str) -> int:
    refs = [r[0] for r in conn.execute(
        "SELECT session_ref FROM sessions WHERE source = ? AND source_file = ?", (source, file_key)
    ).fetchall()]
    for ref in refs:
        conn.execute("DELETE FROM sessions_fts WHERE session_ref = ?", (ref,))
        conn.execute("DELETE FROM session_paths WHERE session_ref = ?", (ref,))
        conn.execute("DELETE FROM sessions WHERE session_ref = ?", (ref,))
    return len(refs)


def _existing_fingerprints(conn: sqlite3.Connection, source: str) -> dict[str, tuple]:
    rows = conn.execute(
        "SELECT file_key, dev, ino, mtime_ns, size, read_offset, content_sha256_prefix "
        "FROM source_files WHERE source = ?",
        (source,),
    ).fetchall()
    return {
        r["file_key"]: (r["dev"], r["ino"], r["mtime_ns"], r["size"], r["read_offset"], r["content_sha256_prefix"])
        for r in rows
    }


def _save_file_fingerprint(conn: sqlite3.Connection, file_key: str, source: str, real_path: str,
                           fp: dict, sampling: str, synced_at: str) -> None:
    conn.execute(
        """
        INSERT OR REPLACE INTO source_files (
            file_key, source, real_path, dev, ino, mtime_ns, size,
            read_offset, content_sha256_prefix, sampling, synced_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            file_key, source, real_path,
            int(fp["dev"]), int(fp["ino"]), int(fp["mtime_ns"]), int(fp["size"]),
            int(fp["read_offset"]), str(fp["content_sha256_prefix"]),
            sampling, synced_at,
        ),
    )


# ---------------------------------------------------------------------------
# Read-only Source Adapters
# ---------------------------------------------------------------------------
def _load_antigravity_projects(project_dirs: list[Path], excluded: tuple[str, ...],
                               mounts: list[tuple[str, bool]]) -> dict[str, dict]:
    """Read ~/.gemini/antigravity/projects/*.json & ~/.config/antigravity/projects/*.json."""
    projects: dict[str, dict] = {}
    for pdir in project_dirs:
        real_dir, err = _verify_local_dir(pdir, allow_symlink_root=False, mounts=mounts)
        if err or not real_dir or _is_excluded(real_dir, excluded):
            continue
        try:
            with os.scandir(real_dir) as entries:
                for entry in entries:
                    if not entry.name.endswith(".json") or entry.is_symlink():
                        continue
                    if is_credential_path(entry.path) or _is_excluded(entry.path, excluded):
                        continue
                    raw, _ = _read_bounded_file(entry.path, PROJECT_JSON_MAX_BYTES)
                    if not raw:
                        continue
                    try:
                        doc = json.loads(raw.decode("utf-8", errors="replace"))
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(doc, dict):
                        continue
                    pid = str(doc.get("id") or doc.get("project_id") or Path(entry.name).stem)
                    name = _clean_text(str(doc.get("name") or doc.get("title") or pid), 120)
                    paths: list[str] = []
                    for key in ("workspace_uris", "workspaces", "paths", "roots"):
                        if key in doc:
                            paths.extend(_extract_uris_to_paths(doc[key]))
                    for key in ("workspace_uri", "workspace_path", "path", "root", "cwd"):
                        if key in doc:
                            paths.extend(_extract_uris_to_paths(doc[key]))
                    projects[pid] = {"name": name, "paths": list(dict.fromkeys(paths))}
        except OSError:
            continue
    return projects


def _sync_antigravity(conn: sqlite3.Connection, consent: dict, overrides: dict,
                      deadline: float, mounts: list[tuple[str, bool]],
                      excluded: tuple[str, ...], stamp: str, cutoff_ts: float) -> dict:
    home = Path.home()
    db_file = Path(overrides.get("db_path") or (home / ".gemini/antigravity/conversation_summaries.db"))
    project_dirs = [
        Path(p) for p in (
            overrides.get("projects_dirs")
            or [home / ".gemini/antigravity/projects", home / ".config/antigravity/projects"]
        )
    ]
    allow_read = bool(consent["allow_session_read"])
    include_archived = bool(consent["include_archived"])
    status = {
        "source": "antigravity", "status": "ok", "reason": "",
        "indexed": 0, "updated": 0, "skipped_unchanged": 0, "examined": 0, "sampling": "metadata",
    }

    if is_credential_path(db_file) or _is_excluded(str(db_file), excluded):
        status.update(status="source_unavailable", reason="path_denied_or_excluded")
        return status
    try:
        lst = os.lstat(db_file)
    except OSError:
        status.update(status="source_unavailable", reason="db_not_found")
        return status
    if stat.S_ISLNK(lst.st_mode) or _is_dataless(lst):
        status.update(status="source_unavailable", reason="db_symlink_or_dataless")
        return status
    real_db = os.path.realpath(db_file)
    if _is_network_path(real_db, mounts):
        status.update(status="source_unavailable", reason="network_mount_rejected")
        return status

    projects = _load_antigravity_projects(project_dirs, excluded, mounts)
    existing = _existing_fingerprints(conn, "antigravity")
    fp = compute_file_fingerprint(real_db)
    file_key = f"antigravity:{real_db}"

    # Also incorporate projects & read/archive mode so permission flips re-sync cleanly
    proj_hash = hashlib.sha256(json_bytes({
        "projects": projects,
        "allow_read": allow_read,
        "include_archived": include_archived,
    })).hexdigest()[:12]
    if fp:
        fp["content_sha256_prefix"] = f"{fp['content_sha256_prefix'][:12]}:{proj_hash}"
        if existing.get(file_key) == _fingerprint_tuple(fp):
            status["skipped_unchanged"] = 1
            return status

    # Strictly read-only short transaction on upstream DB; NEVER checkpoint/VACUUM/write!
    uri = f"file:{urllib.parse.quote(real_db, safe='/')}?mode=ro"
    rows_raw: list[dict] = []
    ro_conn: sqlite3.Connection | None = None
    try:
        ro_conn = sqlite3.connect(uri, uri=True, timeout=SQLITE_RO_TIMEOUT_SEC)
        ro_conn.row_factory = sqlite3.Row
        ro_conn.execute("PRAGMA query_only = ON")
        ro_conn.execute(f"PRAGMA busy_timeout = {int(SQLITE_RO_TIMEOUT_SEC * 1000)}")
        cols = {r[1] for r in ro_conn.execute("PRAGMA table_info(conversation_summaries)").fetchall()}
        if not cols or "conversation_id" not in cols:
            status.update(status="source_unavailable", reason="missing_table_or_schema")
            return status
        wanted = [c for c in ("conversation_id", "title", "preview", "last_modified_time",
                              "workspace_uris", "status", "project_id", "archived") if c in cols]
        order_col = "last_modified_time DESC" if "last_modified_time" in cols else "rowid DESC"
        cur = ro_conn.execute(f"SELECT {', '.join(wanted)} FROM conversation_summaries ORDER BY {order_col} LIMIT 2000")
        rows_raw = [dict(r) for r in cur.fetchall()]
        cur.close()
    except sqlite3.Error as exc:
        status.update(status="source_unavailable", reason=f"sqlite_ro_error:{type(exc).__name__}")
        return status
    finally:
        if ro_conn is not None:
            ro_conn.close()

    # Replace stale rows for this source file cleanly
    _delete_sessions_for_source_file(conn, "antigravity", file_key)
    for raw in rows_raw:
        if time.monotonic() >= deadline:
            status["reason"] = "budget_exhausted"
            break
        status["examined"] += 1
        cid = str(raw.get("conversation_id") or "").strip()
        if not cid:
            continue
        row_status = str(raw.get("status") or "").casefold()
        is_archived = bool(raw.get("archived")) or row_status in ("archived", "deleted")
        if is_archived and not include_archived:
            continue
        updated_at, updated_ts = _parse_ts(raw.get("last_modified_time"))
        if cutoff_ts > 0 and updated_ts < cutoff_ts:
            continue
        paths = _extract_uris_to_paths(raw.get("workspace_uris"))
        pid = str(raw.get("project_id") or "").strip()
        proj_info = projects.get(pid) or {}
        if proj_info.get("paths"):
            paths = list(dict.fromkeys([*paths, *proj_info["paths"]]))
        paths = [p for p in paths if not _is_excluded(p, excluded)]
        # Gate preview text strictly behind allow_session_read!
        preview_text = str(raw.get("preview") or "") if allow_read else ""
        _upsert_session(conn, {
            "session_ref": f"antigravity:{cid}",
            "source": "antigravity",
            "native_id": cid,
            "title": str(raw.get("title") or cid),
            "preview": preview_text,
            "workspace_paths": paths,
            "project_name": proj_info.get("name") or (os.path.basename(paths[0]) if paths else ""),
            "updated_at": updated_at,
            "updated_ts": updated_ts,
            "archived": is_archived,
            "is_memory": False,
            "sampling": "metadata_and_preview" if allow_read else "metadata",
            "source_file": file_key,
            "fingerprint": fp or {},
            "collected_at": stamp,
        })
        status["indexed"] += 1
        status["updated"] += 1

    if fp:
        _save_file_fingerprint(conn, file_key, "antigravity", real_db, fp, status["sampling"], stamp)
    return status


def _parse_jsonl_records(head: bytes, tail: bytes) -> list[dict]:
    """Parse complete JSON lines from bounded head + tail chunks."""
    chunks: list[bytes] = []
    if head:
        lines = head.splitlines()
        if tail and len(lines) > 1:
            lines = lines[:-1]  # Last line of head may be mid-line truncated
        chunks.extend(lines)
    if tail:
        lines = tail.splitlines()
        if len(lines) > 1:
            lines = lines[1:]  # First line of tail may be mid-line truncated
        chunks.extend(lines)
    out: list[dict] = []
    for line in chunks:
        line = line.strip()
        if not line or not line.startswith(b"{"):
            continue
        try:
            obj = json.loads(line.decode("utf-8", errors="replace"))
            if isinstance(obj, dict):
                out.append(obj)
        except (ValueError, RecursionError):
            continue
    return out


def _extract_text_from_jsonl_record(rec: dict) -> str:
    """Pull bounded message text from Codex or Claude JSONL events without leaking metadata noise."""
    for key in ("text", "summary", "title", "thread_name"):
        v = rec.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip()
    payload = rec.get("payload")
    if isinstance(payload, dict):
        for key in ("message", "text", "content", "summary"):
            v = payload.get(key)
            if isinstance(v, str) and v.strip():
                return v.strip()
            if isinstance(v, list):
                parts = [str(p.get("text") or "") for p in v if isinstance(p, dict) and p.get("text")]
                if parts:
                    return " ".join(parts).strip()
    msg = rec.get("message")
    if isinstance(msg, dict):
        content = msg.get("content")
        if isinstance(content, str) and content.strip():
            return content.strip()
        if isinstance(content, list):
            parts = [str(p.get("text") or "") for p in content if isinstance(p, dict) and p.get("text")]
            if parts:
                return " ".join(parts).strip()
    content = rec.get("content")
    if isinstance(content, str) and content.strip():
        return content.strip()
    return ""


def _extract_cwd_from_records(records: list[dict]) -> list[str]:
    paths: list[str] = []
    for rec in records:
        candidates = [rec.get("cwd"), rec.get("workspace"), rec.get("project_path")]
        payload = rec.get("payload")
        if isinstance(payload, dict):
            candidates.extend([payload.get("cwd"), payload.get("workspace"), payload.get("project_path")])
        for c in candidates:
            if isinstance(c, str) and c.startswith("/") and not is_credential_path(c):
                norm = os.path.normpath(c)
                if norm not in paths:
                    paths.append(norm)
    return paths


def _sync_codex(conn: sqlite3.Connection, consent: dict, overrides: dict,
                deadline: float, mounts: list[tuple[str, bool]],
                excluded: tuple[str, ...], stamp: str, cutoff_ts: float) -> dict:
    root = Path(overrides.get("root_dir") or (Path.home() / ".codex"))
    allow_read = bool(consent["allow_session_read"])
    include_archived = bool(consent["include_archived"])
    include_memories = bool(consent["include_memories"])
    status = {
        "source": "codex", "status": "ok", "reason": "",
        "indexed": 0, "updated": 0, "skipped_unchanged": 0, "examined": 0, "sampling": "full",
    }
    real_root, err = _verify_local_dir(root, allow_symlink_root=True, mounts=mounts)
    if err or not real_root:
        status.update(status="source_unavailable", reason=err or "root_unavailable")
        return status
    if _is_excluded(real_root, excluded):
        status.update(status="source_unavailable", reason="path_excluded")
        return status

    existing = _existing_fingerprints(conn, "codex")
    seen_files: set[str] = set()
    samplings: set[str] = set()

    # 1. Read session_index.jsonl (metadata index)
    index_path = os.path.join(real_root, "session_index.jsonl")
    if os.path.isfile(index_path) and not is_credential_path(index_path):
        file_key = f"codex:{index_path}"
        seen_files.add(file_key)
        fp = compute_file_fingerprint(index_path)
        if fp and existing.get(file_key) == _fingerprint_tuple(fp):
            status["skipped_unchanged"] += 1
        elif fp:
            raw, trunc = _read_bounded_file(index_path, SESSION_INDEX_MAX_BYTES)
            if raw is not None:
                _delete_sessions_for_source_file(conn, "codex", file_key)
                sampling_tag = "truncated" if trunc else "metadata"
                samplings.add(sampling_tag)
                for line in raw.splitlines():
                    if time.monotonic() >= deadline:
                        status["reason"] = "budget_exhausted"
                        break
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        rec = json.loads(line.decode("utf-8", errors="replace"))
                    except (ValueError, RecursionError):
                        continue
                    if not isinstance(rec, dict):
                        continue
                    status["examined"] += 1
                    sid = str(rec.get("id") or rec.get("session_id") or "").strip()
                    if not sid:
                        continue
                    is_arch = bool(rec.get("archived"))
                    if is_arch and not include_archived:
                        continue
                    updated_at, updated_ts = _parse_ts(rec.get("updated_at") or rec.get("timestamp"))
                    if cutoff_ts > 0 and updated_ts < cutoff_ts:
                        continue
                    paths = _extract_uris_to_paths(rec.get("cwd") or rec.get("workspace") or rec.get("workspaces"))
                    paths = [p for p in paths if not _is_excluded(p, excluded)]
                    title = str(rec.get("thread_name") or rec.get("title") or sid)
                    _upsert_session(conn, {
                        "session_ref": f"codex:{sid}",
                        "source": "codex",
                        "native_id": sid,
                        "title": title,
                        "preview": str(rec.get("preview") or "") if allow_read else "",
                        "workspace_paths": paths,
                        "project_name": os.path.basename(paths[0]) if paths else "",
                        "updated_at": updated_at,
                        "updated_ts": updated_ts,
                        "archived": is_arch,
                        "is_memory": False,
                        "sampling": sampling_tag,
                        "source_file": file_key,
                        "fingerprint": fp,
                        "collected_at": stamp,
                    })
                    status["indexed"] += 1
                    status["updated"] += 1
                _save_file_fingerprint(conn, file_key, "codex", index_path, fp, sampling_tag, stamp)

    # 2. Walk sessions/ (and archived_sessions/ ONLY when include_archived=True)
    scan_dirs: list[tuple[str, bool]] = [(os.path.join(real_root, "sessions"), False)]
    if include_archived:
        scan_dirs.append((os.path.join(real_root, "archived_sessions"), True))

    for base_dir, is_arch_dir in scan_dirs:
        if not os.path.isdir(base_dir) or os.path.islink(base_dir):
            continue
        for dirpath, dirnames, filenames in os.walk(base_dir, followlinks=False):
            dirnames[:] = [d for d in sorted(dirnames) if not is_credential_path(os.path.join(dirpath, d))]
            for fname in sorted(filenames):
                if time.monotonic() >= deadline:
                    status["reason"] = "budget_exhausted"
                    break
                if not fname.endswith(".jsonl"):
                    continue
                fpath = os.path.join(dirpath, fname)
                if is_credential_path(fpath) or _is_excluded(fpath, excluded):
                    continue
                file_key = f"codex:{fpath}"
                seen_files.add(file_key)
                fp = compute_file_fingerprint(fpath)
                if not fp:
                    continue
                if existing.get(file_key) == _fingerprint_tuple(fp):
                    status["skipped_unchanged"] += 1
                    continue
                head, tail, samp, fp2 = _read_bounded_head_tail(fpath)
                if not fp2:
                    continue
                samplings.add(samp)
                status["examined"] += 1
                records = _parse_jsonl_records(head, tail)
                paths = [p for p in _extract_cwd_from_records(records) if not _is_excluded(p, excluded)]
                sid = Path(fname).stem
                for r in records[:5]:
                    cand = r.get("session_id") or r.get("id") or (
                        r.get("payload", {}).get("id") if isinstance(r.get("payload"), dict) else None
                    )
                    if isinstance(cand, str) and cand.strip():
                        sid = cand.strip()
                        break
                st_mtime = fp2["mtime_ns"] / 1e9
                ts_val = None
                for r in reversed(records):
                    if r.get("timestamp") or r.get("updated_at"):
                        ts_val = r.get("timestamp") or r.get("updated_at")
                        break
                updated_at, updated_ts = _parse_ts(ts_val, fallback_ts=st_mtime)
                if cutoff_ts > 0 and updated_ts < cutoff_ts:
                    continue
                texts = [_extract_text_from_jsonl_record(r) for r in records]
                texts = [t for t in texts if t]
                title = texts[0][:120] if texts else sid
                preview = " | ".join(t[:160] for t in texts[-3:]) if (allow_read and texts) else ""
                _delete_sessions_for_source_file(conn, "codex", file_key)
                _upsert_session(conn, {
                    "session_ref": f"codex:{sid}",
                    "source": "codex",
                    "native_id": sid,
                    "title": title,
                    "preview": preview,
                    "workspace_paths": paths,
                    "project_name": os.path.basename(paths[0]) if paths else "",
                    "updated_at": updated_at,
                    "updated_ts": updated_ts,
                    "archived": is_arch_dir,
                    "is_memory": False,
                    "sampling": samp,
                    "source_file": file_key,
                    "fingerprint": fp2,
                    "collected_at": stamp,
                })
                _save_file_fingerprint(conn, file_key, "codex", fpath, fp2, samp, stamp)
                status["indexed"] += 1
                status["updated"] += 1

    # 3. memories/ ONLY when include_memories=True
    if include_memories:
        mem_dir = os.path.join(real_root, "memories")
        if os.path.isdir(mem_dir) and not os.path.islink(mem_dir):
            for dirpath, dirnames, filenames in os.walk(mem_dir, followlinks=False):
                dirnames[:] = [d for d in sorted(dirnames) if not is_credential_path(os.path.join(dirpath, d))]
                for fname in sorted(filenames):
                    if time.monotonic() >= deadline:
                        status["reason"] = "budget_exhausted"
                        break
                    if not fname.endswith((".md", ".txt", ".json")):
                        continue
                    fpath = os.path.join(dirpath, fname)
                    if is_credential_path(fpath) or _is_excluded(fpath, excluded):
                        continue
                    file_key = f"codex:{fpath}"
                    seen_files.add(file_key)
                    fp = compute_file_fingerprint(fpath)
                    if not fp:
                        continue
                    if existing.get(file_key) == _fingerprint_tuple(fp):
                        status["skipped_unchanged"] += 1
                        continue
                    raw, trunc = _read_bounded_file(fpath, BRAIN_FILE_MAX_BYTES)
                    if raw is None:
                        continue
                    samp = "truncated" if trunc else "full"
                    samplings.add(samp)
                    status["examined"] += 1
                    body = raw.decode("utf-8", errors="replace")
                    updated_at, updated_ts = _parse_ts(None, fallback_ts=fp["mtime_ns"] / 1e9)
                    _delete_sessions_for_source_file(conn, "codex", file_key)
                    _upsert_session(conn, {
                        "session_ref": f"codex:memory:{Path(fname).stem}",
                        "source": "codex",
                        "native_id": f"memory:{Path(fname).stem}",
                        "title": f"Codex Memory: {Path(fname).stem}",
                        "preview": body[:600] if allow_read else "",
                        "workspace_paths": [],
                        "project_name": Path(fname).stem,
                        "updated_at": updated_at,
                        "updated_ts": updated_ts,
                        "archived": False,
                        "is_memory": True,
                        "sampling": samp,
                        "source_file": file_key,
                        "fingerprint": fp,
                        "collected_at": stamp,
                    })
                    _save_file_fingerprint(conn, file_key, "codex", fpath, fp, samp, stamp)
                    status["indexed"] += 1
                    status["updated"] += 1

    # Prune deleted files from codex
    for old_key in set(existing.keys()) - seen_files:
        _delete_sessions_for_source_file(conn, "codex", old_key)
        conn.execute("DELETE FROM source_files WHERE file_key = ?", (old_key,))

    status["sampling"] = "head_tail" if "head_tail" in samplings else (
        "truncated" if "truncated" in samplings else ("full" if samplings else "metadata")
    )
    return status


def _decode_claude_enc_cwd(enc_name: str) -> str:
    """Best-effort decode of Claude's projects/<enc-cwd> folder name (e.g., -Users-me-proj)."""
    if not enc_name or not enc_name.startswith("-"):
        return ""
    guess = "/" + enc_name.lstrip("-").replace("-", "/")
    return os.path.normpath(guess)


def _sync_claude(conn: sqlite3.Connection, consent: dict, overrides: dict,
                 deadline: float, mounts: list[tuple[str, bool]],
                 excluded: tuple[str, ...], stamp: str, cutoff_ts: float) -> dict:
    root = Path(overrides.get("root_dir") or (Path.home() / ".claude"))
    allow_read = bool(consent["allow_session_read"])
    include_memories = bool(consent["include_memories"])
    status = {
        "source": "claude", "status": "ok", "reason": "",
        "indexed": 0, "updated": 0, "skipped_unchanged": 0, "examined": 0, "sampling": "full",
    }
    # Safely resolve ~/.claude symlink verifying mounted local volume & owner UID
    real_root, err = _verify_local_dir(root, allow_symlink_root=True, mounts=mounts)
    if err or not real_root:
        status.update(status="source_unavailable", reason=err or "root_unavailable")
        return status
    if _is_excluded(real_root, excluded):
        status.update(status="source_unavailable", reason="path_excluded")
        return status

    existing = _existing_fingerprints(conn, "claude")
    seen_files: set[str] = set()
    samplings: set[str] = set()

    projects_root = os.path.join(real_root, "projects")
    if os.path.isdir(projects_root) and not os.path.islink(projects_root):
        try:
            proj_entries = sorted(os.scandir(projects_root), key=lambda e: e.name)
        except OSError:
            proj_entries = []
        for p_entry in proj_entries:
            if time.monotonic() >= deadline:
                status["reason"] = "budget_exhausted"
                break
            if not p_entry.is_dir(follow_symlinks=False) or is_credential_path(p_entry.path):
                continue
            decoded_cwd = _decode_claude_enc_cwd(p_entry.name)
            try:
                files = sorted(os.scandir(p_entry.path), key=lambda e: e.name)
            except OSError:
                continue
            for f_entry in files:
                if time.monotonic() >= deadline:
                    status["reason"] = "budget_exhausted"
                    break
                if f_entry.is_symlink() or not f_entry.is_file(follow_symlinks=False):
                    continue
                if not f_entry.name.endswith(".jsonl"):
                    continue
                fpath = f_entry.path
                if is_credential_path(fpath) or _is_excluded(fpath, excluded):
                    continue
                file_key = f"claude:{fpath}"
                seen_files.add(file_key)
                fp = compute_file_fingerprint(fpath)
                if not fp:
                    continue
                if existing.get(file_key) == _fingerprint_tuple(fp):
                    status["skipped_unchanged"] += 1
                    continue
                head, tail, samp, fp2 = _read_bounded_head_tail(fpath)
                if not fp2:
                    continue
                samplings.add(samp)
                status["examined"] += 1
                records = _parse_jsonl_records(head, tail)
                paths = _extract_cwd_from_records(records)
                if not paths and decoded_cwd and not is_credential_path(decoded_cwd):
                    paths = [decoded_cwd]
                paths = [p for p in paths if not _is_excluded(p, excluded)]
                sid = Path(f_entry.name).stem
                ts_val = None
                for r in reversed(records):
                    if r.get("timestamp"):
                        ts_val = r.get("timestamp")
                        break
                updated_at, updated_ts = _parse_ts(ts_val, fallback_ts=fp2["mtime_ns"] / 1e9)
                if cutoff_ts > 0 and updated_ts < cutoff_ts:
                    continue
                texts = [_extract_text_from_jsonl_record(r) for r in records]
                texts = [t for t in texts if t]
                title = texts[0][:120] if texts else sid
                preview = " | ".join(t[:160] for t in texts[-3:]) if (allow_read and texts) else ""
                _delete_sessions_for_source_file(conn, "claude", file_key)
                _upsert_session(conn, {
                    "session_ref": f"claude:{sid}",
                    "source": "claude",
                    "native_id": sid,
                    "title": title,
                    "preview": preview,
                    "workspace_paths": paths,
                    "project_name": os.path.basename(paths[0]) if paths else p_entry.name,
                    "updated_at": updated_at,
                    "updated_ts": updated_ts,
                    "archived": False,
                    "is_memory": False,
                    "sampling": samp,
                    "source_file": file_key,
                    "fingerprint": fp2,
                    "collected_at": stamp,
                })
                _save_file_fingerprint(conn, file_key, "claude", fpath, fp2, samp, stamp)
                status["indexed"] += 1
                status["updated"] += 1

            # MEMORY.md ONLY when include_memories=True
            if include_memories:
                for mem_candidate in (
                    os.path.join(p_entry.path, "memory", "MEMORY.md"),
                    os.path.join(p_entry.path, "MEMORY.md"),
                ):
                    if not os.path.isfile(mem_candidate) or os.path.islink(mem_candidate):
                        continue
                    if is_credential_path(mem_candidate) or _is_excluded(mem_candidate, excluded):
                        continue
                    file_key = f"claude:{mem_candidate}"
                    seen_files.add(file_key)
                    fp = compute_file_fingerprint(mem_candidate)
                    if not fp:
                        continue
                    if existing.get(file_key) == _fingerprint_tuple(fp):
                        status["skipped_unchanged"] += 1
                        continue
                    raw, trunc = _read_bounded_file(mem_candidate, BRAIN_FILE_MAX_BYTES)
                    if raw is None:
                        continue
                    samp = "truncated" if trunc else "full"
                    samplings.add(samp)
                    status["examined"] += 1
                    body = raw.decode("utf-8", errors="replace")
                    updated_at, updated_ts = _parse_ts(None, fallback_ts=fp["mtime_ns"] / 1e9)
                    paths = [decoded_cwd] if decoded_cwd and not _is_excluded(decoded_cwd, excluded) else []
                    _delete_sessions_for_source_file(conn, "claude", file_key)
                    _upsert_session(conn, {
                        "session_ref": f"claude:memory:{p_entry.name}",
                        "source": "claude",
                        "native_id": f"memory:{p_entry.name}",
                        "title": f"Claude MEMORY: {os.path.basename(decoded_cwd) if decoded_cwd else p_entry.name}",
                        "preview": body[:600] if allow_read else "",
                        "workspace_paths": paths,
                        "project_name": os.path.basename(decoded_cwd) if decoded_cwd else p_entry.name,
                        "updated_at": updated_at,
                        "updated_ts": updated_ts,
                        "archived": False,
                        "is_memory": True,
                        "sampling": samp,
                        "source_file": file_key,
                        "fingerprint": fp,
                        "collected_at": stamp,
                    })
                    _save_file_fingerprint(conn, file_key, "claude", mem_candidate, fp, samp, stamp)
                    status["indexed"] += 1
                    status["updated"] += 1

    # Also check root-level MEMORY.md ONLY when include_memories=True
    if include_memories:
        root_mem = os.path.join(real_root, "MEMORY.md")
        if os.path.isfile(root_mem) and not os.path.islink(root_mem) and not is_credential_path(root_mem):
            file_key = f"claude:{root_mem}"
            seen_files.add(file_key)
            fp = compute_file_fingerprint(root_mem)
            if fp and existing.get(file_key) != _fingerprint_tuple(fp):
                raw, trunc = _read_bounded_file(root_mem, BRAIN_FILE_MAX_BYTES)
                if raw is not None:
                    samp = "truncated" if trunc else "full"
                    samplings.add(samp)
                    status["examined"] += 1
                    updated_at, updated_ts = _parse_ts(None, fallback_ts=fp["mtime_ns"] / 1e9)
                    _delete_sessions_for_source_file(conn, "claude", file_key)
                    _upsert_session(conn, {
                        "session_ref": "claude:memory:root",
                        "source": "claude",
                        "native_id": "memory:root",
                        "title": "Claude Root MEMORY.md",
                        "preview": raw.decode("utf-8", errors="replace")[:600] if allow_read else "",
                        "workspace_paths": [],
                        "project_name": "claude-memory",
                        "updated_at": updated_at,
                        "updated_ts": updated_ts,
                        "archived": False,
                        "is_memory": True,
                        "sampling": samp,
                        "source_file": file_key,
                        "fingerprint": fp,
                        "collected_at": stamp,
                    })
                    _save_file_fingerprint(conn, file_key, "claude", root_mem, fp, samp, stamp)
                    status["indexed"] += 1
                    status["updated"] += 1

    for old_key in set(existing.keys()) - seen_files:
        _delete_sessions_for_source_file(conn, "claude", old_key)
        conn.execute("DELETE FROM source_files WHERE file_key = ?", (old_key,))

    status["sampling"] = "head_tail" if "head_tail" in samplings else (
        "truncated" if "truncated" in samplings else ("full" if samplings else "metadata")
    )
    return status


def _sync_session_mesh(conn: sqlite3.Connection, consent: dict, overrides: dict,
                       deadline: float, excluded: tuple[str, ...], stamp: str, cutoff_ts: float) -> dict:
    endpoint = str(overrides.get("endpoint") or "http://127.0.0.1:47660/api/desktop-tree")
    opener = overrides.get("opener")
    allow_read = bool(consent["allow_session_read"])
    include_archived = bool(consent["include_archived"])
    status = {
        "source": "session_mesh", "status": "ok", "reason": "",
        "indexed": 0, "updated": 0, "skipped_unchanged": 0, "examined": 0, "sampling": "metadata",
    }
    parsed_url = urllib.parse.urlsplit(endpoint)
    if parsed_url.scheme not in ("http", "https") or parsed_url.hostname not in ("127.0.0.1", "localhost", "::1"):
        status.update(status="source_unavailable", reason="non_localhost_rejected")
        return status

    timeout = min(SESSION_MESH_TIMEOUT_SEC, max(0.1, deadline - time.monotonic()))
    req = urllib.request.Request(endpoint, headers={"Accept": "application/json"}, method="GET")
    try:
        if opener is None:
            # Explicit proxy bypass so local Hub traffic never touches system proxy
            http_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            resp = http_opener.open(req, timeout=timeout)
        else:
            resp = opener(req, timeout=timeout)
        with resp:
            raw = resp.read(SESSION_MESH_MAX_BYTES + 1)
            if len(raw) > SESSION_MESH_MAX_BYTES:
                status.update(status="source_unavailable", reason="response_too_large")
                return status
        doc = json.loads(raw.decode("utf-8", errors="replace"))
    except (urllib.error.URLError, OSError, ValueError, TimeoutError, RecursionError) as exc:
        status.update(status="source_unavailable", reason=f"hub_error:{type(exc).__name__}")
        return status

    # Only local-node sessions are accepted (Astra §2.5: never pull remote devices/members by default)
    sessions_raw: list[dict] = []
    if isinstance(doc, dict):
        if isinstance(doc.get("sessions"), list):
            sessions_raw = doc["sessions"]
        elif isinstance(doc.get("nodes"), list):
            for node in doc["nodes"]:
                if isinstance(node, dict) and node.get("is_local", False) is True:
                    sessions_raw.extend(node.get("sessions") or [])
        elif isinstance(doc.get("items"), list):
            sessions_raw = doc["items"]
    elif isinstance(doc, list):
        sessions_raw = doc

    file_key = f"session_mesh:{endpoint}"
    _delete_sessions_for_source_file(conn, "session_mesh", file_key)
    for item in sessions_raw:
        if time.monotonic() >= deadline:
            status["reason"] = "budget_exhausted"
            break
        if not isinstance(item, dict):
            continue
        # Reject remote device entries explicitly
        if item.get("is_local") is False or item.get("remote") is True:
            continue
        status["examined"] += 1
        sid = str(item.get("id") or item.get("session_id") or "").strip()
        if not sid:
            continue
        is_arch = bool(item.get("archived"))
        if is_arch and not include_archived:
            continue
        updated_at, updated_ts = _parse_ts(item.get("updated_at") or item.get("last_modified_time"))
        if cutoff_ts > 0 and updated_ts < cutoff_ts:
            continue
        paths = _extract_uris_to_paths(item.get("workspace_paths") or item.get("cwd") or item.get("workspace"))
        paths = [p for p in paths if not _is_excluded(p, excluded)]
        _upsert_session(conn, {
            "session_ref": f"session_mesh:{sid}",
            "source": "session_mesh",
            "native_id": sid,
            "title": str(item.get("title") or sid),
            "preview": str(item.get("preview") or "") if allow_read else "",
            "workspace_paths": paths,
            "project_name": str(item.get("project_name") or (os.path.basename(paths[0]) if paths else "")),
            "updated_at": updated_at,
            "updated_ts": updated_ts,
            "archived": is_arch,
            "is_memory": False,
            "sampling": "metadata",
            "source_file": file_key,
            "fingerprint": {},
            "collected_at": stamp,
        })
        status["indexed"] += 1
        status["updated"] += 1
    return status


# ---------------------------------------------------------------------------
# Public API (all returning explicit coverage envelope)
# ---------------------------------------------------------------------------
def _coverage(complete: bool, reason: str, examined: int, sources_used: list[str], sampling: str) -> dict:
    return {
        "complete": bool(complete),
        "reason": str(reason or ""),
        "examined": int(examined),
        "sources_used": list(sources_used),
        "sampling": str(sampling or "none"),
    }


def sync_context_index(
    consent: dict | None = None,
    *,
    db_path: str | os.PathLike[str] | None = None,
    source_overrides: dict | None = None,
    budget_sec: float = 2.0,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Incrementally sync enabled context sources into the private 0600 SQLite index.

    Requires allow_project_discovery=True. Never touches disabled sources or credentials.
    """
    cfg, err = _resolve_consent(consent, consent_path)
    if err or not cfg or not cfg["allow_project_discovery"]:
        reason = err or "consent_required:allow_project_discovery"
        return {
            "ok": False, "denied": True, "reason": reason,
            "indexed": 0, "updated": 0, "skipped_unchanged": 0, "pruned": 0,
            "source_statuses": {},
            "coverage": _coverage(False, "consent_denied", 0, [], "none"),
        }

    started = time.monotonic()
    budget = min(30.0, max(0.1, float(budget_sec)))
    deadline = started + budget
    stamp = dt.datetime.now(BEIJING).isoformat(timespec="seconds")
    cutoff_ts = time.time() - cfg["retention_days"] * 86400
    excluded = _excluded_keys(cfg)
    mounts = _mounts()
    overrides = source_overrides or {}
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH

    source_statuses: dict[str, dict] = {}
    sources_used: list[str] = []
    total_indexed = total_updated = total_skipped = total_examined = pruned = 0
    samplings: set[str] = set()
    incomplete_reasons: list[str] = []

    with _ContextDB(target_db, create=True) as ctx_db:
        conn = ctx_db.conn
        assert conn is not None
        for src in ALL_SOURCES:
            if not cfg["sources"].get(src, False):
                source_statuses[src] = {"source": src, "status": "disabled", "reason": "source_disabled"}
                continue
            if time.monotonic() >= deadline:
                source_statuses[src] = {"source": src, "status": "skipped", "reason": "budget_exhausted"}
                incomplete_reasons.append(f"{src}:budget_exhausted")
                continue
            src_ovr = overrides.get(src) if isinstance(overrides.get(src), dict) else {}
            if src == "antigravity":
                st = _sync_antigravity(conn, cfg, src_ovr, deadline, mounts, excluded, stamp, cutoff_ts)
            elif src == "codex":
                st = _sync_codex(conn, cfg, src_ovr, deadline, mounts, excluded, stamp, cutoff_ts)
            elif src == "claude":
                st = _sync_claude(conn, cfg, src_ovr, deadline, mounts, excluded, stamp, cutoff_ts)
            else:
                st = _sync_session_mesh(conn, cfg, src_ovr, deadline, excluded, stamp, cutoff_ts)
            source_statuses[src] = st
            if st["status"] == "ok":
                sources_used.append(src)
                total_indexed += st.get("indexed", 0)
                total_updated += st.get("updated", 0)
                total_skipped += st.get("skipped_unchanged", 0)
                total_examined += st.get("examined", 0)
                samplings.add(st.get("sampling", "metadata"))
                if st.get("reason"):
                    incomplete_reasons.append(f"{src}:{st['reason']}")
            else:
                incomplete_reasons.append(f"{src}:{st.get('reason') or st['status']}")

        # Retention pruning
        expired_refs = [
            r[0] for r in conn.execute("SELECT session_ref FROM sessions WHERE updated_ts > 0 AND updated_ts < ?",
                                       (cutoff_ts,)).fetchall()
        ]
        for ref in expired_refs:
            conn.execute("DELETE FROM sessions_fts WHERE session_ref = ?", (ref,))
            conn.execute("DELETE FROM session_paths WHERE session_ref = ?", (ref,))
            conn.execute("DELETE FROM sessions WHERE session_ref = ?", (ref,))
        pruned += len(expired_refs)

        # Strip previews if allow_session_read was turned OFF after a prior sync
        if not cfg["allow_session_read"]:
            conn.execute("UPDATE sessions SET preview = '' WHERE preview != ''")

        conn.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('last_sync_at', ?)", (stamp,))
        conn.commit()

    sampling_summary = (
        "head_tail" if "head_tail" in samplings
        else "truncated" if "truncated" in samplings
        else "metadata_and_preview" if "metadata_and_preview" in samplings
        else "full" if "full" in samplings
        else "metadata" if samplings
        else "none"
    )
    complete = (not incomplete_reasons) and sampling_summary not in ("head_tail", "truncated")
    reason = "; ".join(incomplete_reasons) if incomplete_reasons else (
        "head_tail_sampled" if sampling_summary == "head_tail" else ""
    )
    return {
        "ok": True,
        "denied": False,
        "reason": reason,
        "indexed": total_indexed,
        "updated": total_updated,
        "skipped_unchanged": total_skipped,
        "pruned": pruned,
        "elapsed_ms": int((time.monotonic() - started) * 1000),
        "source_statuses": source_statuses,
        "coverage": _coverage(complete, reason, total_examined, sources_used, sampling_summary),
    }


def _query_sessions_on_conn(
    conn: sqlite3.Connection,
    query: str,
    path: str | None,
    *,
    limit: int,
    cfg: dict,
    excluded: tuple[str, ...],
    enabled_sources: list[str],
    cutoff_ts: float,
) -> dict:
    norm_path = ""
    target_key = ""
    if path:
        if is_credential_path(path):
            return {
                "items": [], "denied": True, "reason": "credential_path_denied",
                "coverage": _coverage(False, "credential_path_denied", 0, [], "none"),
            }
        norm_path = os.path.normpath(os.path.abspath(os.path.expanduser(path)))
        if _is_excluded(norm_path, excluded):
            return {
                "items": [], "denied": True, "reason": "path_excluded",
                "coverage": _coverage(False, "path_excluded", 0, [], "none"),
            }
        target_key = _key(norm_path)

    allow_read = bool(cfg["allow_session_read"])
    include_archived = bool(cfg["include_archived"])
    include_memories = bool(cfg["include_memories"])
    limit = max(1, min(50, int(limit)))

    scored: dict[str, dict] = {}
    examined = 0
    samplings: set[str] = set()
    sources_seen: set[str] = set()
    placeholders = ",".join("?" for _ in enabled_sources)

    def _row_allowed(r: sqlite3.Row) -> bool:
        if r["source"] not in enabled_sources:
            return False
        if r["archived"] and not include_archived:
            return False
        if r["is_memory"] and not include_memories:
            return False
        if r["updated_ts"] > 0 and r["updated_ts"] < cutoff_ts:
            return False
        return True

    def _add_candidate(r: sqlite3.Row, score: float, match_kind: str) -> None:
        ref = r["session_ref"]
        ws_paths = json.loads(r["workspace_paths_json"] or "[]")
        if ws_paths and all(_is_excluded(p, excluded) for p in ws_paths):
            return
        ws_paths = [p for p in ws_paths if not _is_excluded(p, excluded)]
        ws_keys = [_key(p) for p in ws_paths]
        same_name_conflict = False
        if target_key and ws_keys:
            path_related = any(
                path_is_same_or_inside(target_key, wk) or path_is_same_or_inside(wk, target_key)
                for wk in ws_keys
            )
            if not path_related:
                same_name_conflict = True
                score = min(score, 0.35)
        prev = scored.get(ref)
        if prev is None or score > prev["score"]:
            samplings.add(r["sampling"])
            sources_seen.add(r["source"])
            scored[ref] = {
                "session_ref": ref,
                "source": r["source"],
                "title": _clean_text(r["title"], 240),
                "preview": _clean_text(r["preview"], 400) if allow_read else "",
                "workspace_paths": [shown_path(tilde_path(p)) for p in ws_paths],
                "canonical_workspace_paths": ws_paths,
                "project_name": _clean_text(r["project_name"], 120),
                "updated_at": r["updated_at"],
                "updated_ts": r["updated_ts"],
                "archived_session": bool(r["archived"]),
                "is_memory": bool(r["is_memory"]),
                "sampling": r["sampling"],
                "match_kind": match_kind,
                "same_name_conflict": same_name_conflict,
                "score": round(score, 4),
            }

    # 1. Exact & prefix canonical path match via session_paths
    if target_key:
        ancestors = [target_key]
        cur_p = os.path.dirname(target_key)
        while cur_p and cur_p != "/" and cur_p != ancestors[-1]:
            ancestors.append(cur_p)
            cur_p = os.path.dirname(cur_p)
        anc_ph = ",".join("?" for _ in ancestors)
        prefix_like = target_key.rstrip("/") + "/%"
        sql = (
            f"SELECT DISTINCT s.*, sp.path_key FROM sessions s "
            f"JOIN session_paths sp ON s.session_ref = sp.session_ref "
            f"WHERE s.source IN ({placeholders}) "
            f"AND (sp.path_key IN ({anc_ph}) OR sp.path_key LIKE ?) "
            f"ORDER BY s.updated_ts DESC LIMIT 64"
        )
        path_rows = conn.execute(sql, (*enabled_sources, *ancestors, prefix_like)).fetchall()
        for r in path_rows:
            examined += 1
            if not _row_allowed(r):
                continue
            pk = r["path_key"]
            if pk == target_key:
                _add_candidate(r, 1.0, "path_exact")
            elif path_is_same_or_inside(target_key, pk):
                _add_candidate(r, 0.88, "path_ancestor")
            else:
                _add_candidate(r, 0.85, "path_descendant")

    # 2. Tokenized FTS5 match (CamelCase, CJK bigrams, project name, query terms)
    terms = _fts_query_terms(query, norm_path if norm_path else None)
    if terms:
        match_expr = " OR ".join(f'"{t}"' for t in terms)
        fts_sql = (
            f"SELECT s.*, bm25(sessions_fts) AS rank_score "
            f"FROM sessions_fts "
            f"JOIN sessions s ON s.session_ref = sessions_fts.session_ref "
            f"WHERE sessions_fts MATCH ? AND s.source IN ({placeholders}) "
            f"ORDER BY rank_score ASC, s.updated_ts DESC LIMIT 64"
        )
        try:
            fts_rows = conn.execute(fts_sql, (match_expr, *enabled_sources)).fetchall()
        except sqlite3.Error:
            fts_rows = []
        for idx, r in enumerate(fts_rows):
            examined += 1
            if not _row_allowed(r):
                continue
            base_score = max(0.45, 0.80 - idx * 0.02)
            _add_candidate(r, base_score, "fts")

    ranked = sorted(
        scored.values(),
        key=lambda x: (-x["score"], x["same_name_conflict"], -x["updated_ts"], x["session_ref"]),
    )[:limit]

    sampling = "head_tail" if "head_tail" in samplings else ("metadata" if not allow_read else (
        next(iter(samplings), "metadata") if samplings else "none"
    ))
    has_partial = ("head_tail" in samplings) or ("truncated" in samplings)
    return {
        "items": ranked,
        "denied": False,
        "reason": "head_tail_sampled" if "head_tail" in samplings else "",
        "coverage": _coverage(
            not has_partial,
            "head_tail_sampled" if "head_tail" in samplings else "",
            examined,
            sorted(sources_seen or set(enabled_sources)),
            sampling,
        ),
    }


def find_sessions_for_path(
    query: str,
    path: str | None = None,
    *,
    limit: int = 6,
    consent: dict | None = None,
    db_path: str | os.PathLike[str] | None = None,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Find indexed sessions associated with a path or query.

    Requires allow_project_discovery=True. Disambiguates same-name unrelated projects
    by comparing canonical workspace paths against the target path.
    """
    cfg, err = _resolve_consent(consent, consent_path)
    if err or not cfg or not cfg["allow_project_discovery"]:
        return {
            "items": [],
            "denied": True,
            "reason": err or "consent_required:allow_project_discovery",
            "coverage": _coverage(False, "consent_denied", 0, [], "none"),
        }
    enabled_sources = [s for s in ALL_SOURCES if cfg["sources"].get(s, False)]
    if not enabled_sources:
        return {
            "items": [], "denied": False, "reason": "no_sources_enabled",
            "coverage": _coverage(True, "no_sources_enabled", 0, [], "none"),
        }
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH
    excluded = _excluded_keys(cfg)
    cutoff_ts = time.time() - cfg["retention_days"] * 86400
    with _ContextDB(target_db, create=False, readonly=True) as ctx_db:
        if ctx_db.conn is None:
            return {
                "items": [], "denied": False, "reason": "index_not_initialized",
                "coverage": _coverage(False, "index_not_initialized", 0, [], "none"),
            }
        return _query_sessions_on_conn(
            ctx_db.conn, query, path, limit=limit, cfg=cfg,
            excluded=excluded, enabled_sources=enabled_sources, cutoff_ts=cutoff_ts,
        )


def find_sessions_batch(
    targets: list[tuple[str, str | None]],
    *,
    limit: int = 6,
    consent: dict | None = None,
    db_path: str | os.PathLike[str] | None = None,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Batch-associate multiple (query, path) targets over one short read-only DB session."""
    cfg, err = _resolve_consent(consent, consent_path)
    if err or not cfg or not cfg["allow_project_discovery"]:
        return {
            "results": [],
            "denied": True,
            "reason": err or "consent_required:allow_project_discovery",
            "coverage": _coverage(False, "consent_denied", 0, [], "none"),
        }
    enabled_sources = [s for s in ALL_SOURCES if cfg["sources"].get(s, False)]
    if not enabled_sources:
        return {
            "results": [], "denied": False, "reason": "no_sources_enabled",
            "coverage": _coverage(True, "no_sources_enabled", 0, [], "none"),
        }
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH
    excluded = _excluded_keys(cfg)
    cutoff_ts = time.time() - cfg["retention_days"] * 86400
    results: list[dict] = []
    examined = 0
    complete = True
    sources_used: set[str] = set()
    samplings: set[str] = set()
    with _ContextDB(target_db, create=False, readonly=True) as ctx_db:
        if ctx_db.conn is None:
            return {
                "results": [], "denied": False, "reason": "index_not_initialized",
                "coverage": _coverage(False, "index_not_initialized", 0, [], "none"),
            }
        for q, p in targets:
            res = _query_sessions_on_conn(
                ctx_db.conn, q, p, limit=limit, cfg=cfg,
                excluded=excluded, enabled_sources=enabled_sources, cutoff_ts=cutoff_ts,
            )
            results.append(res)
            cov = res["coverage"]
            examined += cov["examined"]
            complete = complete and cov["complete"]
            sources_used.update(cov["sources_used"])
            samplings.add(cov["sampling"])
    sampling = "head_tail" if "head_tail" in samplings else ("metadata" if not cfg["allow_session_read"] else "full")
    return {
        "results": results,
        "denied": False,
        "reason": "" if complete else "partial_batch_coverage",
        "coverage": _coverage(complete, "" if complete else "partial_batch_coverage",
                              examined, sorted(sources_used or set(enabled_sources)), sampling),
    }


def _select_focused_lines(text: str, focus: str, max_chars: int) -> tuple[str, bool]:
    """Keep focus-matching lines and newest tail/head lines with per-line bounding up to max_chars.

    Tail lines (most recent decisions) are prioritized ahead of verbose middle/head lines so
    a single long log line never crowds out the latest user instruction.
    """
    if not text:
        return "", False
    if len(text) <= max_chars:
        return text, False
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    if not lines:
        return text[:max_chars], True

    per_line = max(120, max_chars // 3)

    def _cap(s: str) -> str:
        return s if len(s) <= per_line else s[: per_line - 1] + "…"

    focus_terms = {t for t in tokenize_for_index(focus).split() if not t.isdigit()} if focus else set()
    picked: list[str] = []
    used: set[int] = set()
    total = 0

    def _try_add(idx: int) -> None:
        nonlocal total
        if idx in used or idx < 0 or idx >= len(lines):
            return
        piece = _cap(lines[idx])
        sep = 1 if picked else 0
        if total + sep + len(piece) > max_chars:
            return
        picked.append(piece)
        used.add(idx)
        total += sep + len(piece)

    # 1. Most recent tail decisions first (last 3 lines, newest first)
    for i in range(len(lines) - 1, max(-1, len(lines) - 4), -1):
        _try_add(i)
    # 2. Initial head line (original task framing)
    _try_add(0)
    # 3. Focus-matching lines (newest first)
    if focus_terms:
        for i in range(len(lines) - 1, -1, -1):
            if i in used:
                continue
            if set(tokenize_for_index(lines[i]).split()) & focus_terms:
                _try_add(i)
    # 4. Fill remaining room with any other head/tail lines
    for i in (1, 2, len(lines) - 4, len(lines) - 5):
        _try_add(i)

    joined = "\n".join(picked)
    if not joined:
        return text[-max_chars:], True
    return joined, True


def read_session_evidence(
    session_ref: str,
    *,
    focus: str = "",
    max_chars: int = 1200,
    consent: dict | None = None,
    db_path: str | os.PathLike[str] | None = None,
    source_overrides: dict | None = None,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Bounded read of evidence snippets for one indexed session.

    Requires allow_session_read=True! (allow_project_discovery alone is NOT sufficient.)
    Marks excerpt as untrusted_data=True with explicit sampling and coverage.
    """
    cfg, err = _resolve_consent(consent, consent_path)
    if err or not cfg or not cfg["allow_session_read"]:
        return {
            "ok": False, "denied": True,
            "reason": err or "consent_required:allow_session_read",
            "session_ref": str(session_ref or ""),
            "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "consent_denied", 0, [], "none"),
        }

    m = _SESSION_REF_RE.fullmatch(str(session_ref or ""))
    if not m:
        return {
            "ok": False, "denied": False, "reason": "invalid_session_ref",
            "session_ref": str(session_ref or ""),
            "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "invalid_session_ref", 0, [], "none"),
        }
    source, native_id = m.group(1), m.group(2)
    if not cfg["sources"].get(source, False):
        return {
            "ok": False, "denied": True, "reason": f"source_disabled:{source}",
            "session_ref": session_ref,
            "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "source_disabled", 0, [], "none"),
        }

    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH
    max_chars = max(100, min(8000, int(max_chars)))
    overrides = source_overrides or {}
    excluded = _excluded_keys(cfg)

    with _ContextDB(target_db, create=False, readonly=True) as ctx_db:
        if ctx_db.conn is None:
            return {
                "ok": False, "denied": False, "reason": "index_not_initialized",
                "session_ref": session_ref,
                "excerpt": "", "untrusted_data": True,
                "coverage": _coverage(False, "index_not_initialized", 0, [], "none"),
            }
        row = ctx_db.conn.execute("SELECT * FROM sessions WHERE session_ref = ?", (session_ref,)).fetchone()
        if row is None:
            return {
                "ok": False, "denied": False, "reason": "session_not_found",
                "session_ref": session_ref,
                "excerpt": "", "untrusted_data": True,
                "coverage": _coverage(False, "session_not_found", 0, [source], "none"),
            }
        row = dict(row)

    if row["archived"] and not cfg["include_archived"]:
        return {
            "ok": False, "denied": True, "reason": "archived_sessions_disabled",
            "session_ref": session_ref, "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "archived_disabled", 0, [], "none"),
        }
    if row["is_memory"] and not cfg["include_memories"]:
        return {
            "ok": False, "denied": True, "reason": "memories_disabled",
            "session_ref": session_ref, "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "memories_disabled", 0, [], "none"),
        }

    ws_paths = json.loads(row["workspace_paths_json"] or "[]")
    if ws_paths and all(_is_excluded(p, excluded) for p in ws_paths):
        return {
            "ok": False, "denied": True, "reason": "path_excluded",
            "session_ref": session_ref, "excerpt": "", "untrusted_data": True,
            "coverage": _coverage(False, "path_excluded", 0, [], "none"),
        }

    pieces: list[str] = []
    if row["preview"]:
        pieces.append(row["preview"])
    sampling = row["sampling"] or "metadata"
    complete = True
    incomplete_reason = ""
    examined = 1

    # Source-specific bounded read
    if source == "antigravity":
        ag_ovr = overrides.get("antigravity") if isinstance(overrides.get("antigravity"), dict) else {}
        brain_root = Path(ag_ovr.get("brain_dir") or (Path.home() / ".gemini/antigravity/brain"))
        # Prevent path traversal in native_id
        if "/" not in native_id and "\\" not in native_id and native_id not in (".", ".."):
            cid_dir = brain_root / native_id
            real_dir, dir_err = _verify_local_dir(cid_dir, allow_symlink_root=False)
            if not dir_err and real_dir and not _is_excluded(real_dir, excluded):
                for fname in BRAIN_FILES:
                    fpath = os.path.join(real_dir, fname)
                    if is_credential_path(fpath):
                        continue
                    raw, trunc = _read_bounded_file(fpath, BRAIN_FILE_MAX_BYTES)
                    if raw:
                        examined += 1
                        sampling = "brain_artifacts"
                        if trunc:
                            complete = False
                            incomplete_reason = "brain_file_truncated"
                        pieces.append(f"[{fname}]\n{raw.decode('utf-8', errors='replace')}")
    elif source in ("codex", "claude"):
        src_file = str(row.get("source_file") or "")
        prefix = f"{source}:"
        real_file = src_file[len(prefix):] if src_file.startswith(prefix) else ""
        if real_file and real_file.endswith(".jsonl") and os.path.isfile(real_file) and not is_credential_path(real_file):
            head, tail, samp, _ = _read_bounded_head_tail(real_file)
            sampling = samp
            if samp == "head_tail":
                complete = False
                incomplete_reason = "head_tail_sampled"
            records = _parse_jsonl_records(head, tail)
            examined += len(records)
            for rec in records:
                t = _extract_text_from_jsonl_record(rec)
                if t:
                    pieces.append(t)

    combined = "\n".join(p for p in pieces if p)
    # Double redaction before selecting focused excerpt
    redacted_full = _clean_text(combined, limit=0)
    excerpt, trimmed = _select_focused_lines(redacted_full, focus, max_chars)
    excerpt = _clean_text(excerpt, limit=max_chars)
    if trimmed:
        complete = False
        incomplete_reason = incomplete_reason or "excerpt_truncated"

    return {
        "ok": True,
        "denied": False,
        "reason": incomplete_reason,
        "session_ref": session_ref,
        "source": source,
        "title": _clean_text(row["title"], 240),
        "project_name": _clean_text(row["project_name"], 120),
        "workspace_paths": [shown_path(tilde_path(p)) for p in ws_paths],
        "updated_at": row["updated_at"],
        "archived_session": bool(row["archived"]),
        "excerpt": excerpt,
        "untrusted_data": True,
        "sampling": sampling,
        "coverage": _coverage(complete, incomplete_reason, examined, [source], sampling),
    }


def build_work_profile(
    window_days: int = 30,
    *,
    consent: dict | None = None,
    db_path: str | os.PathLike[str] | None = None,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Build a redacted work-context summary from indexed session metadata.

    Requires allow_project_discovery=True. Never includes raw session bodies when
    allow_session_read=False.
    """
    cfg, err = _resolve_consent(consent, consent_path)
    if err or not cfg or not cfg["allow_project_discovery"]:
        return {
            "denied": True,
            "reason": err or "consent_required:allow_project_discovery",
            "window_days": int(window_days),
            "active_projects": [],
            "recent_sessions": [],
            "source_counts": {},
            "coverage": _coverage(False, "consent_denied", 0, [], "none"),
        }

    eff_days = max(1, min(int(window_days), int(cfg["retention_days"])))
    cutoff_ts = time.time() - eff_days * 86400
    enabled_sources = [s for s in ALL_SOURCES if cfg["sources"].get(s, False)]
    excluded = _excluded_keys(cfg)
    include_archived = bool(cfg["include_archived"])
    include_memories = bool(cfg["include_memories"])
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH

    if not enabled_sources:
        return {
            "denied": False, "reason": "no_sources_enabled", "window_days": eff_days,
            "active_projects": [], "recent_sessions": [], "source_counts": {},
            "coverage": _coverage(True, "no_sources_enabled", 0, [], "none"),
        }

    with _ContextDB(target_db, create=False, readonly=True) as ctx_db:
        if ctx_db.conn is None:
            return {
                "denied": False, "reason": "index_not_initialized", "window_days": eff_days,
                "active_projects": [], "recent_sessions": [], "source_counts": {},
                "coverage": _coverage(False, "index_not_initialized", 0, [], "none"),
            }
        placeholders = ",".join("?" for _ in enabled_sources)
        rows = ctx_db.conn.execute(
            f"SELECT * FROM sessions WHERE source IN ({placeholders}) AND updated_ts >= ? "
            f"ORDER BY updated_ts DESC LIMIT 200",
            (*enabled_sources, cutoff_ts),
        ).fetchall()

    project_map: dict[str, dict] = {}
    recent: list[dict] = []
    source_counts: dict[str, int] = {}
    samplings: set[str] = set()
    examined = 0

    for r in rows:
        examined += 1
        if r["archived"] and not include_archived:
            continue
        if r["is_memory"] and not include_memories:
            continue
        ws_paths = [p for p in json.loads(r["workspace_paths_json"] or "[]") if not _is_excluded(p, excluded)]
        src = r["source"]
        source_counts[src] = source_counts.get(src, 0) + 1
        samplings.add(r["sampling"])
        proj_key = _key(ws_paths[0]) if ws_paths else f"name:{r['project_name']}"
        if proj_key not in project_map:
            project_map[proj_key] = {
                "project_name": _clean_text(r["project_name"] or (os.path.basename(ws_paths[0]) if ws_paths else "未命名项目"), 120),
                "display_path": shown_path(tilde_path(ws_paths[0])) if ws_paths else "",
                "session_count": 0,
                "last_updated_at": r["updated_at"],
                "sources": [],
            }
        pm = project_map[proj_key]
        pm["session_count"] += 1
        if src not in pm["sources"]:
            pm["sources"].append(src)
        if len(recent) < 12:
            recent.append({
                "session_ref": r["session_ref"],
                "source": src,
                "title": _clean_text(r["title"], 160),
                "project_name": pm["project_name"],
                "display_path": pm["display_path"],
                "updated_at": r["updated_at"],
                "archived_session": bool(r["archived"]),
            })

    active_projects = sorted(project_map.values(), key=lambda x: (-x["session_count"], x["project_name"]))[:12]
    has_partial = ("head_tail" in samplings) or ("truncated" in samplings)
    sampling = "head_tail" if "head_tail" in samplings else (next(iter(samplings), "metadata") if samplings else "none")
    return {
        "denied": False,
        "reason": "head_tail_sampled" if "head_tail" in samplings else "",
        "window_days": eff_days,
        "active_projects": active_projects,
        "recent_sessions": recent,
        "source_counts": source_counts,
        "coverage": _coverage(
            not has_partial,
            "head_tail_sampled" if "head_tail" in samplings else "",
            examined,
            sorted(source_counts.keys() or set(enabled_sources)),
            sampling,
        ),
    }


def preview_outbound_payload(
    profile: dict | None,
    items: list[dict] | None,
    *,
    consent: dict | None = None,
    consent_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Build the exact double-redacted JSON payload that would leave this Mac.

    Returns allowed=True ONLY when allow_cloud_summary=True. Even when allowed=False,
    returns the redacted preview so the UI can show what would be transmitted before opt-in.
    """
    cfg, err = _resolve_consent(consent, consent_path)
    allowed = bool(cfg and not err and cfg["allow_cloud_summary"] is True)
    allow_read = bool(cfg and not err and cfg["allow_session_read"] is True)
    home_str = str(Path.home())

    safe_items: list[dict] = []
    for idx, it in enumerate(items or (), 1):
        if not isinstance(it, dict):
            continue
        raw_path = str(it.get("display_path") or it.get("path") or "")
        safe_path = shown_path(tilde_path(raw_path)) if raw_path else ""
        # Keep only task-essential non-sensitive fields; strip raw paths & secrets
        entry: dict = {
            "id": str(it.get("id") or f"item_{idx:02d}"),
            "display_path": _clean_text(safe_path, 200),
            "is_dir": bool(it.get("is_dir", False)),
            "dimensions": dict(it.get("dimensions") or {}),
            "space_metrics": dict(it.get("space_metrics") or {}),
            "offline_badge": _clean_text(str(it.get("offline_badge") or ""), 80),
            "hard_protected": bool((it.get("safety") or {}).get("hard_protected")),
        }
        ev_summaries = []
        for ev in (it.get("evidence") or ())[:8]:
            if isinstance(ev, dict):
                ev_summaries.append({
                    "id": str(ev.get("id") or ""),
                    "kind": str(ev.get("kind") or ""),
                    "source": str(ev.get("source") or ""),
                    "is_counter": bool(ev.get("is_counter", False)),
                    "summary": _clean_text(str(ev.get("summary") or ""), 200),
                })
        if ev_summaries:
            entry["evidence"] = ev_summaries
        safe_items.append(entry)

    safe_profile: dict = {}
    if isinstance(profile, dict):
        safe_profile = {
            "window_days": profile.get("window_days", 30),
            "active_projects": [
                {
                    "project_name": _clean_text(str(p.get("project_name") or ""), 100),
                    "display_path": _clean_text(shown_path(tilde_path(str(p.get("display_path") or ""))), 160),
                    "session_count": int(p.get("session_count") or 0),
                    "sources": list(p.get("sources") or []),
                }
                for p in (profile.get("active_projects") or ())[:10]
                if isinstance(p, dict)
            ],
            "recent_sessions": [
                {
                    "session_ref": str(s.get("session_ref") or ""),
                    "source": str(s.get("source") or ""),
                    "title": _clean_text(str(s.get("title") or ""), 140),
                    "project_name": _clean_text(str(s.get("project_name") or ""), 100),
                    "updated_at": str(s.get("updated_at") or ""),
                    **({"excerpt": _clean_text(str(s.get("excerpt") or ""), 300)}
                       if allow_read and s.get("excerpt") else {}),
                }
                for s in (profile.get("recent_sessions") or ())[:10]
                if isinstance(s, dict)
            ],
            "source_counts": dict(profile.get("source_counts") or {}),
        }

    # Explicit DOUBLE redaction pass over the entire outbound JSON tree
    raw_payload = {"work_profile": safe_profile, "items": safe_items}
    pass1 = redact_tree(raw_payload, home=home_str)
    pass2 = redact_tree(pass1, home=home_str)
    serialized = json_bytes(pass2)

    return {
        "allowed": allowed,
        "reason": "" if allowed else (err or "consent_required:allow_cloud_summary"),
        "redaction_passes": 2,
        "bytes": len(serialized),
        "payload": pass2,
        "coverage": _coverage(
            True,
            "" if allowed else "cloud_summary_consent_off",
            len(safe_items),
            list((safe_profile.get("source_counts") or {}).keys()),
            "outbound_summary",
        ),
    }


def revoke_source(
    source: str,
    *,
    db_path: str | os.PathLike[str] | None = None,
) -> dict:
    """Erase every indexed session, path, FTS entry and file fingerprint for one source."""
    if source not in ALL_SOURCES:
        raise ValueError(f"不支持的来源: {source}")
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH
    removed_sessions = removed_files = 0
    with _ContextDB(target_db, create=False) as ctx_db:
        if ctx_db.conn is None:
            return {
                "ok": True, "source": source, "removed_sessions": 0, "removed_files": 0,
                "coverage": _coverage(True, "index_absent", 0, [], "none"),
            }
        conn = ctx_db.conn
        conn.execute("PRAGMA secure_delete = ON")
        refs = [r[0] for r in conn.execute("SELECT session_ref FROM sessions WHERE source = ?", (source,)).fetchall()]
        removed_sessions = len(refs)
        for ref in refs:
            conn.execute("DELETE FROM sessions_fts WHERE session_ref = ?", (ref,))
            conn.execute("DELETE FROM session_paths WHERE session_ref = ?", (ref,))
        conn.execute("DELETE FROM sessions WHERE source = ?", (source,))
        cur = conn.execute("DELETE FROM source_files WHERE source = ?", (source,))
        removed_files = cur.rowcount if cur.rowcount >= 0 else 0

        # If FTS5 secure-delete wasn't configured, trigger an explicit FTS5 rebuild to purge old segments
        meta_row = conn.execute("SELECT value FROM meta WHERE key = 'fts_secure_delete'").fetchone()
        if not meta_row or meta_row["value"] != "1":
            conn.execute("INSERT INTO sessions_fts(sessions_fts) VALUES('rebuild')")
        conn.commit()
        # Compact and zero freed pages cleanly
        conn.execute("VACUUM")
    return {
        "ok": True,
        "source": source,
        "removed_sessions": removed_sessions,
        "removed_files": removed_files,
        "coverage": _coverage(True, "", removed_sessions, [source], "revoked"),
    }


def purge_context_store(*, db_path: str | os.PathLike[str] | None = None) -> dict:
    """Securely wipe and remove the private context SQLite database and its WAL/SHM files."""
    target_db = Path(db_path) if db_path is not None else INDEX_DB_PATH
    removed: list[str] = []

    # First securely delete rows in-place before unlinking so freed blocks are zeroed
    if target_db.exists() and not target_db.is_symlink():
        try:
            with _ContextDB(target_db, create=False) as ctx_db:
                if ctx_db.conn is not None:
                    conn = ctx_db.conn
                    conn.execute("PRAGMA secure_delete = ON")
                    for tbl in ("sessions_fts", "session_paths", "sessions", "source_files", "meta"):
                        try:
                            conn.execute(f"DELETE FROM {tbl}")
                        except sqlite3.Error:
                            pass
                    conn.commit()
                    try:
                        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                    except sqlite3.Error:
                        pass
        except (ContextStoreError, sqlite3.Error, OSError):
            pass

    for suffix in ("", "-wal", "-shm", "-journal"):
        p = Path(str(target_db) + suffix)
        try:
            lst = os.lstat(p)
            if not stat.S_ISLNK(lst.st_mode):
                os.unlink(p)
                removed.append(str(p))
        except FileNotFoundError:
            continue
        except OSError:
            continue

    return {
        "ok": True,
        "removed_files": removed,
        "coverage": _coverage(True, "", len(removed), [], "purged"),
    }
