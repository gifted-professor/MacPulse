"""Privacy boundary shared by the built-in agent and local MCP server."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import os
import re
import unicodedata

_PRIVATE = frozenset((".ssh", ".gnupg", ".aws", ".codex", ".slock", ".config",
                      ".claude", ".gemini", ".cursor", ".agents", ".netrc", ".npmrc", ".kube", ".docker"))
_LIBRARY = frozenset(("keychains", "messages", "mail", "cookies", "safari", "accounts"))
_KEYS = ("id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "auth.json", "token", "secret", "credentials")
_SUFFIX = (".pem", ".p12", ".key", ".keystore", ".kdbx", ".env", ".keychain", ".keychain-db")
# Model files named after tokens in text, which are no credentials.
_ML_NAMES = re.compile(r"(?:de)?tokeni[sz](?:er|ed|ation|e)|tiktoken|special_tokens_map|added_tokens")
_WXID = re.compile(r"wxid_[A-Za-z0-9_-]+", re.IGNORECASE)


def redact_wxid(text: str) -> str:
    return _WXID.sub("[redacted]", text)


_MASK = "[redacted]"
# "key" counts after a word that makes it a credential, or as a word of its own (OPENAI_KEY, --key,
# openaiKey). Inside another word (keyboard, monkey), or naming a shortcut or a column, it does not.
_PLAIN_KEY = "".join(rf"(?<!{w})(?<!{w}[_-])" for w in (
    "hot", "shortcut", "primary", "foreign", "unique", "sort", "partition", "cache", "index"))
_SECRET_KEY = (r"(?:api|access|secret|private|auth|account|encryption|signing|licen[sc]e|client|session|master|shared|"
               r"service|security|ssh)[_-]?key"
               rf"|{_PLAIN_KEY}(?:(?<![a-z0-9])|(?-i:(?<=[a-z0-9])(?=K)))keys?(?![a-z])")
_SECRET_WORD = rf"(?:token|secret|passw(?:or)?d|passwd|pwd|credential|signature|authorization|cookie|{_SECRET_KEY})"
# Bounded repeats after a fixed left edge, so a long base64 blob stays linear.
_SECRET_RULES = (
    (re.compile(r"-----BEGIN [A-Z ]{0,40}PRIVATE KEY-----.*?(?:-----END [A-Z ]{0,40}PRIVATE KEY-----|\Z)", re.S), _MASK),
    (re.compile(r"(\b[a-z][a-z0-9+.-]{0,20}://)[^\s/?#@\"'<>]{1,400}@", re.I), r"\1"),
    (re.compile(r"(\b[a-z][a-z0-9+.-]{0,20}://[^\s?#\"'<>]{0,4000})[?#][^\s\"'<>]*", re.I), r"\1?" + _MASK),
    (re.compile(r"\b(Bearer|Basic)\s+[^\s\"',;]+", re.I), r"\1 " + _MASK),
    (re.compile(r"(?<![A-Za-z0-9])(?:sk-[A-Za-z0-9_-]+|AIza[\w-]{20,}|gh[a-z]_\w{16,}|github_pat_\w{16,}|xox[a-z]-[\w-]{8,}|"
                r"A[KS]IA[A-Z0-9]{12,}|eyJ[\w-]{8,}\.[\w-]{4,}(?:\.[\w-]*)?)"), _MASK),
    (re.compile(rf"(?<![\w-])(-{{0,2}}[\w-]{{0,40}}{_SECRET_WORD}[\w-]{{0,40}}[\"']?\s{{0,4}}[=:]\s{{0,4}})"
                r"(?:([\"'])(?:\\.|(?!\2)[^\\])*\2|[^\s,;&\"'}]+)", re.I),
     lambda m: m[1] + (m[2] or "") + _MASK + (m[2] or "")),
    (re.compile(rf"(?<![\w-])(--?[\w-]{{0,40}}{_SECRET_WORD}[\w-]{{0,40}}\s+)"
                r"(?:([\"'])(?:\\.|(?!\2)[^\\])*\2|(?!-)[^\s\"']+)", re.I),
     lambda m: m[1] + (m[2] or "") + _MASK + (m[2] or "")),
    (re.compile(r"(?<![\w.+-])[\w.+-]{1,64}@[\w-]{1,63}(?:\.[\w-]{1,63}){0,5}\.[A-Za-z]{2,24}\b"), _MASK),
    (_WXID, _MASK),
)
_SECRET_FIELD = re.compile(r"token|secret|passw|credential|authorization|cookie|api[_-]?key|access[_-]?key|private[_-]?key",
                           re.I)


def redact_secrets(text: str) -> str:
    """Remove URL queries, keys, tokens, sign-ins, addresses and WeChat ids. Same input, same output,
    and a second pass changes nothing. Fixed patterns only, no guess about what else may be private."""
    for pattern, replacement in _SECRET_RULES:
        text = pattern.sub(replacement, text)
    return text


_FIELD_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")


def redact_tree(value, home: str = ""):
    """redact_secrets on every string of a JSON value. The home path becomes ~ and the account
    name, which also appears in launchd labels, becomes [user].

    The account name is left alone in field names, or a user called "data" would break the schema.
    A dictionary keyed by paths or labels carries data in its keys, so those are cleaned as well.
    """
    if home:
        home = (home.rstrip("/") or "/") if home != "/" else "/"
    if isinstance(value, str):
        if home and home != "/":
            value = re.sub(re.escape(home) + r"(?=/|$|[^\w.-])", "~", value, flags=re.I)
            user = os.path.basename(home)
            if len(user) >= 4:
                value = re.sub(rf"(?<![A-Za-z0-9]){re.escape(user)}(?![A-Za-z0-9])", "[user]", value, flags=re.I)
        return redact_secrets(value)
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            name = str(k)
            secret = _SECRET_FIELD.search(name) and isinstance(v, (str, list, dict)) and v
            name = redact_secrets(name) if _FIELD_NAME.fullmatch(name) else redact_tree(name, home)
            out[name] = _MASK if secret else redact_tree(v, home)
        return out
    if isinstance(value, (list, tuple)):
        return [redact_tree(v, home) for v in value]
    return value


def blocked_name(name: str) -> bool:
    """Check an individual path component or a requested literal search term."""
    if not isinstance(name, str) or not name or "/" in name or name in (".", ".."):
        return True
    key = unicodedata.normalize("NFC", name).casefold()
    plain = _ML_NAMES.sub("/", key)
    return (any(ord(c) < 32 or 0xd800 <= ord(c) <= 0xdfff for c in key)
            or key in _PRIVATE or key.endswith(_SUFFIX) or key.startswith(".env.")
            or any(pattern in plain for pattern in _KEYS))


def _folded_parts(path: str) -> list:
    return [s for s in unicodedata.normalize("NFC", path).lower().casefold().split("/") if s]


def _private_folder(parts, i) -> bool:
    """A folder private by its well-known name. The name itself tells nothing about the user."""
    name = parts[i]
    return (name in _PRIVATE or bool(i) and parts[i-1] == "library" and name in _LIBRARY
            or i >= 2 and parts[i-2:i] == ["library", "application support"] and name == "mobilesync"
            or bool(i) and parts[i-1] == ".cache" and name == "macpulse")


def _blocked(path: str) -> bool:
    parts = _folded_parts(path)  # An APFS data volume prefix changes nothing below it.
    return any(blocked_name(name) or _private_folder(parts, i) for i, name in enumerate(parts))


def shown_path(path: str) -> str:
    """A path as a reason or a notification may show it: nothing below a private folder is
    named, nor any component that looks like a credential."""
    parts = _folded_parts(path)
    names = [s for s in path.split("/") if s]
    for i, name in enumerate(parts):
        private = _private_folder(parts, i)
        if private and i + 1 == len(parts):
            break
        if private or blocked_name(name):
            path = ("/" if path.startswith("/") else "") + "/".join((*names[:i + private], "…"))
            break
    return redact_wxid(path)


def is_blocked_sensitive_path(path) -> bool:
    """Deny lexical and resolved matches, even for offline APFS aliases.

    Match at component boundaries on *all* users' home paths. A safe alias
    may target a private file, or a private alias may point to a safe target.
    """
    try:
        path = os.fspath(path)
        if not isinstance(path, str) or len(path) > 4096:
            return True
        if path == "~" or path.startswith("~/"):
            path = os.path.expanduser(path)
        return (not os.path.isabs(path) or _blocked(path) or _blocked(os.path.realpath(path)))
    except (TypeError, ValueError, OSError, RecursionError):
        return True
