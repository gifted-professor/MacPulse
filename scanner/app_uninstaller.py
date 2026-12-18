#!/usr/bin/env python3
"""D5. Review an installed app, trash its whole bundle and restore by transaction.

Only the top-level app is movable. Support paths and roots from the graph are
evidence for review, never a list of additional files to move.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import argparse
from contextlib import contextmanager
import ctypes
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import subprocess
import uuid
from xml.parsers.expat import ExpatError

from native_helpers import helper_path
from scan_io import (BEIJING, _install_cli_signal_handlers, _run_tracked, atomic_write, json_bytes,
                     uninterrupted)
from scan_safety import _PACKAGE_SUFFIXES, user_protection
from scan_tree import file_identity

HOME = Path.home()
CACHE = HOME / ".cache" / "macpulse"
LEDGER = CACHE / "uninstall_ledger.json"
TRASH = HOME / ".Trash"
_NOFOLLOW = getattr(os, "O_NOFOLLOW_ANY", 0x20000000)  # Darwin <sys/fcntl.h>
_RENAME_EXCL = 0x00000004  # Darwin <sys/stdio.h>
_TXN = re.compile(r"[a-f0-9]{32}")
_LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,254}")
_ROOTS = (Path("/Library/LaunchDaemons"), Path("/Library/PrivilegedHelperTools"))


def _require(ok, reason):
    if not ok:
        raise ValueError(reason)


@contextmanager
def _directory(path, private=False):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | _NOFOLLOW)
    try:
        st = os.fstat(fd)
        if private:
            _require(st.st_uid == os.getuid() and not (st.st_mode & 0o077), "private_directory_required")
        yield fd
    finally:
        os.close(fd)


def _prepare_cache():
    for folder in (CACHE.parent, CACHE):
        folder.mkdir(mode=0o700, exist_ok=True)
        with _directory(folder) as fd:
            _require(os.fstat(fd).st_uid == os.getuid(), "cache_owner")
            if folder == CACHE and stat.S_IMODE(os.fstat(fd).st_mode) != 0o700:
                os.fchmod(fd, 0o700)


def _app_location(raw):
    app = Path(raw)
    _require(app.is_absolute() and str(app) == str(raw) and ".." not in app.parts and
             app.suffix.casefold() == ".app" and not app.name.startswith(".") and
             not any(ord(ch) < 32 for ch in str(app)), "invalid_app_path")
    _require(any(root in app.parents for root in (HOME / "Applications", Path("/Applications"))) and
             not str(app).casefold().startswith(("/system/", "/library/", "/usr/", "/bin/", "/sbin/")) and
             not any(part.casefold().endswith(_PACKAGE_SUFFIXES) for part in app.parent.parts),
             "top_level_app_required")
    return app


def _location_id(fd):
    st = os.fstat(fd)
    return [st.st_dev, st.st_ino]


def _bundle(path):
    """No parent symlinks, no forged .app directory and no arbitrary plist paths."""
    with _directory(path) as fd:
        root = os.fstat(fd)
        _require(root.st_uid in (0, os.getuid()) and not os.path.ismount(path), "untrusted_app")
        info = os.open("Contents/Info.plist", os.O_RDONLY | os.O_NONBLOCK | _NOFOLLOW, dir_fd=fd)
        with os.fdopen(info, "rb") as f:
            st = os.fstat(info)
            _require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= 4 * 1024**2, "invalid_info_plist")
            raw = f.read(st.st_size)
        pl = plistlib.loads(raw)
        _require(isinstance(pl, dict) and pl.get("CFBundlePackageType") == "APPL", "invalid_bundle")
        bundle_id, exe = pl.get("CFBundleIdentifier"), pl.get("CFBundleExecutable")
        _require(isinstance(bundle_id, str) and _LABEL.fullmatch(bundle_id) and
                 not bundle_id.casefold().startswith("com.apple."), "system_or_invalid_bundle")
        _require(isinstance(exe, str) and exe and exe not in (".", "..") and "/" not in exe, "invalid_executable")
        binary = os.open(f"Contents/MacOS/{exe}", os.O_RDONLY | os.O_NONBLOCK | _NOFOLLOW, dir_fd=fd)
        try:
            executable = os.fstat(binary)
            _require(stat.S_ISREG(executable.st_mode) and executable.st_mode & 0o111, "invalid_executable")
        finally:
            os.close(binary)
    return {"bundle_id": bundle_id, "identity": file_identity(root),
            "plist_sha256": hashlib.sha256(raw).hexdigest(), "executable": file_identity(executable)}


def _graph(app, db):
    helper = helper_path("mp_app_graph")
    _require(helper, "missing_mp_app_graph")
    cmd = [helper, "check", str(app)]
    if db is not None:
        cmd.extend(["--db", str(db)])
    p = _run_tracked(cmd, timeout=180)
    _require(p.returncode == 0, f"graph_check_failed:{_graph_error(p)}")
    try:
        doc = json.loads(p.stdout)
    except ValueError:
        doc = None
    _require(isinstance(doc, dict) and doc.get("ok") is True, "graph_check_failed")
    return doc


def _graph_error(p):
    """The helper's own error code. A crash prints none, so its exit status has to do."""
    try:
        code = json.loads(p.stdout)["error"]
    except (ValueError, KeyError, TypeError):
        code = None
    return code if isinstance(code, str) else f"exit_{p.returncode}"


def _gate(doc, app, bundle):
    item, identity = doc.get("app"), bundle["identity"]
    _require(isinstance(item, dict) and item.get("path") == str(app)
             and item.get("bundle_id") == bundle["bundle_id"]
             and item.get("dev") == identity["device"] and item.get("ino") == identity["inode"],
             "graph_identity_mismatch")
    _require(doc.get("complete") is True and doc.get("limited") is False, "incomplete_graph")
    team, refs = item.get("team_id"), doc.get("team_refcount")
    _require(isinstance(team, str) and type(refs) is int and refs >= 0, "invalid_vendor_evidence")
    _require(type(doc.get("active_pids")) is int and doc["active_pids"] >= 0, "invalid_lock_evidence")
    for name in ("symlinks", "launchd", "login_items", "support", "root_components", "receipts"):
        _require(isinstance(doc.get(name), list), "incomplete_graph")
    for key in ("root_components", "receipts", "login_items"):
        _require(all(isinstance(v, str) for v in doc[key]), "invalid_graph_field")
    blocked = []
    if item.get("is_system") is not False:
        blocked.append("system_app")
    if doc.get("cross_uid_unknown") is not False:
        blocked.append("unknown_locks")
    if doc["active_pids"]:
        blocked.append("active_processes")
    if doc["symlinks"]:
        blocked.append("developer_symlinks")
    if any(not isinstance(v, dict) or Path(v.get("path", "")).parent != _ROOTS[0] for v in doc["launchd"]):
        blocked.append("launch_agent_dependency")
    if user_protection(str(app)):
        blocked.append("user_protected")
    app_st = os.lstat(app)
    if app_st.st_uid != os.getuid():  # A rename would fail half way through. System Settings can remove it.
        blocked.append("owned_by_root_use_system_settings_storage")
    if not os.access(app.parent, os.W_OK | os.X_OK):
        blocked.append("parent_not_writable")
    trash_dev = os.lstat(TRASH).st_dev if os.path.lexists(TRASH) else os.stat(HOME).st_dev
    if app_st.st_dev != trash_dev:
        blocked.append("cross_volume_trash")
    return blocked


def _root_script(doc, txn):
    """Generate review text only. Shared or unsigned vendor evidence never authorizes root work."""
    _require(_TXN.fullmatch(txn), "invalid_transaction")
    if doc["team_refcount"] or not doc["app"]["team_id"]:
        return ""
    components = sorted(set(doc["root_components"]))
    receipts = sorted(set(doc["receipts"]))
    if not components and not receipts:
        return ""
    for path in components:
        p = Path(path)
        _require(p.parent in _ROOTS and path == str(p) and _LABEL.fullmatch(p.name)
                 and not p.name.casefold().startswith("com.apple.")
                 and (p.parent != _ROOTS[0] or p.suffix.casefold() == ".plist"), "unsafe_root_component")
    _require(all(_LABEL.fullmatch(r) and "." in r and not r.casefold().startswith("com.apple.")
                 for r in receipts), "unsafe_receipt")
    # No interpolation of app names, plist labels or other arbitrary strings.
    # The root-owned private directory must not be preempted with a symlink.
    lines = [
        "#!/bin/sh", "# Review each path before running manually. MacPulse never executes this file.",
        "set -eu", "umask 077", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "export PATH",
        "base=/Users/Shared/.MacPulse_Trash", f'txn="$base/{txn}"',
        '[ ! -L /Users/Shared ] && [ ! -L "$base" ] || exit 1',
        'if [ ! -d "$base" ]; then sudo /bin/mkdir -m 700 "$base"; fi',
        '[ "$(sudo /usr/bin/stat -f %u:%Lp "$base")" = 0:700 ] || exit 1',
        'sudo /bin/mkdir -m 700 "$txn"',
    ]
    for path in components:
        p = Path(path)
        src = shlex.quote(path)
        dst = f'"$txn/{p.parent.name}-{p.name}"'
        lines.extend([
            f'[ ! -L {p.parent} ] && [ ! -L {src} ] && [ -f {src} ] || exit 1',
            f'[ "$(sudo /usr/bin/stat -f %u {src})" = 0 ] || exit 1',
            f'sudo /bin/mv -n {src} {dst}',
            f'# Restore manually with sudo /bin/mv -n {dst} {src}',
        ])
    if receipts:
        lines.extend([
            "printf '%s\\n' 'Forgetting package receipts is irreversible. Type FORGET to proceed.'",
            "read -r choice", '[ "$choice" = FORGET ] || exit 0',
            *(f"sudo /usr/sbin/pkgutil --forget {shlex.quote(receipt)}" for receipt in receipts),
        ])
    return "\n".join(lines) + "\n"


def plan(raw, db=None):
    """Stage 1 discovers evidence. Stage 2 vetoes dependencies and freezes a review token."""
    app = _app_location(raw)
    before = _bundle(app)
    doc = _graph(app, db)
    blocked = _gate(doc, app, before)
    _require(_bundle(app) == before, "app_changed")
    try:
        _root_script(doc, "0" * 32)
    except ValueError as exc:  # A component whose name cannot go into a script. Still worth a review.
        blocked.append(str(exc))
    # Only a separately confirmed top-level app is ever moved. Never trash
    # support directories, including those whose last vendor app is removed.
    doc["vendor_assets_protected"] = doc["team_refcount"] >= 1 or not doc["app"]["team_id"]
    decision = {"app": str(app), "bundle": before, "team_id": doc["app"]["team_id"],
                "team_refcount": doc["team_refcount"], "components": sorted(doc["root_components"]),
                "receipts": sorted(doc["receipts"]), "login_items": sorted(doc["login_items"]),
                "btm_available": bool(doc.get("btm_available"))}
    token = hashlib.sha256(json_bytes(decision)).hexdigest() if not blocked else None
    return {"ok": True, "stage": 2, "can_uninstall": not blocked, "blockers": blocked, "graph": doc,
            "review_token": token, "bundle": before, "scope": "top_level_app_only"}


@contextmanager
def _transactions():
    _prepare_cache()
    fd = os.open(CACHE / ".uninstall.lock", os.O_RDWR | os.O_CREAT | _NOFOLLOW, 0o600)
    try:
        lock = os.fstat(fd)
        _require(stat.S_ISREG(lock.st_mode) and lock.st_nlink == 1 and lock.st_uid == os.getuid(), "invalid_lock")
        fcntl.flock(fd, fcntl.LOCK_EX)
        rows = []
        try:
            ledger_fd = os.open(LEDGER, os.O_RDONLY | os.O_NONBLOCK | _NOFOLLOW)
        except FileNotFoundError:
            pass
        else:
            with os.fdopen(ledger_fd, "rb") as ledger:
                st = os.fstat(ledger_fd)
                _require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                         and not (st.st_mode & 0o077), "invalid_ledger")
                rows = json.load(ledger)
        _require(isinstance(rows, list) and all(isinstance(r, dict) and isinstance(r.get("id"), str)
                 and _TXN.fullmatch(r["id"]) for r in rows)
                 and len({r["id"] for r in rows}) == len(rows), "invalid_ledger")
        yield rows
    finally:
        os.close(fd)


def _publish(rows):
    atomic_write(LEDGER, json_bytes(rows), sync=True)
    with _directory(CACHE, private=True) as fd:
        os.fsync(fd)


def _same_bundle(path, expected):
    current = _bundle(path)
    # rename changes ctime on the directory itself, not its contents.
    current["identity"]["ctime_ns"] = expected["identity"]["ctime_ns"]
    _require(current == expected, "bundle_identity_changed")


def _rename(src, dest, expected, parent_id, private_dest):
    """Pin both parents and use Darwin's atomic no-replace operation."""
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    with _directory(src.parent, private=not private_dest) as source, \
            _directory(dest.parent, private=private_dest) as target:
        _require(_location_id(source if private_dest else target) == parent_id, "app_parent_changed")
        _require(os.fstat(source).st_dev == os.fstat(target).st_dev, "cross_volume_trash")
        _require(_bundle(src) == expected, "app_changed")
        st = os.stat(src.name, dir_fd=source, follow_symlinks=False)
        _require(file_identity(st) == expected["identity"], "app_changed")
        if rename(source, os.fsencode(src.name), target, os.fsencode(dest.name), _RENAME_EXCL):
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err))
        _same_bundle(dest, expected)
        os.fsync(target)
        os.fsync(source)


def uninstall(raw, token, confirm, db=None):
    """Stage 3 re-runs all live checks under the ledger lock before one exclusive rename."""
    _require(confirm is True and isinstance(token, str) and len(token) == 64, "confirmation_required")
    app = _app_location(raw)
    with _transactions() as rows:
        review = plan(raw, db)
        _require(review["can_uninstall"], "blocked:" + ",".join(review["blockers"]))
        _require(token == review["review_token"], "stale_review")
        txn = uuid.uuid4().hex
        dest = TRASH / f"MacPulse-{txn}.app"
        script = _root_script(review["graph"], txn)
        script_path = CACHE / f"review-root-{txn}.sh"
        TRASH.mkdir(mode=0o700, exist_ok=True)
        with _directory(app.parent) as parent:
            parent_id = _location_id(parent)
        row = {"id": txn, "source": str(app), "trash": str(dest), "bundle": review["bundle"],
               "parent_id": parent_id,
               "team_id": review["graph"]["app"]["team_id"],
               "remaining_team_apps": review["graph"]["team_refcount"],
               "root_review_script": str(script_path) if script else None,
               "state": "moving", "time": dt.datetime.now(BEIJING).isoformat()}
        with uninterrupted():  # All quick. A cancel waits for the ledger to name the outcome.
            rows.append(row)
            _publish(rows)
            try:
                _rename(app, dest, row["bundle"], parent_id, private_dest=True)
            except Exception:
                try:
                    if (os.path.lexists(app) and not os.path.lexists(dest)
                            and file_identity(os.lstat(app)) == row["bundle"]["identity"]):
                        rows.remove(row)
                        _publish(rows)
                except (OSError, ValueError):
                    pass
                raise
            if script:
                atomic_write(script_path, script.encode("utf-8"), sync=True)
            row.update(state="trashed", trashed_bundle=_bundle(dest))
            _publish(rows)
    return {"ok": True, "stage": 3, "ledger_path": str(LEDGER), **row}


def restore(txn, confirm):
    _require(confirm is True and _TXN.fullmatch(txn), "confirmed_transaction_required")
    with _transactions() as rows:
        row = next((r for r in rows if r["id"] == txn), None)
        _require(row and row.get("state") in ("moving", "trashed", "restoring"), "unknown_or_restored")
        app, trash = _app_location(row["source"]), TRASH / f"MacPulse-{txn}.app"
        _require(row["trash"] == str(trash), "invalid_trash_path")
        with uninterrupted():
            if row["state"] in ("moving", "restoring") and not os.path.lexists(trash):
                # Stopped before the move out, or after the move back. Either way the reviewed
                # app has to be in its place, and only the ledger is behind.
                _same_bundle(app, row["bundle"])
            else:
                _require(not os.path.lexists(app), "destination_exists")
                _same_bundle(trash, row["bundle"])
                if row.get("trashed_bundle") is not None:
                    _same_bundle(trash, row["trashed_bundle"])
                live_expected = _bundle(trash)
                row["state"] = "restoring"
                _publish(rows)
                try:
                    _rename(trash, app, live_expected, row["parent_id"], private_dest=False)
                except Exception:
                    if os.path.lexists(trash) and not os.path.lexists(app):
                        row["state"] = "trashed"
                        try:
                            _publish(rows)
                        except (OSError, ValueError):
                            pass
                    raise
            row.update(state="restored", restored_at=dt.datetime.now(BEIJING).isoformat())
            _publish(rows)
    return {"ok": True, "id": txn, "state": "restored", "source": str(app)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("plan", "uninstall"):
        p = sub.add_parser(command)
        p.add_argument("app")
        p.add_argument("--db", type=Path)
        if command == "uninstall":
            p.add_argument("--review-token", required=True)
            p.add_argument("--confirm", action="store_true")
    p = sub.add_parser("restore")
    p.add_argument("transaction_id")
    p.add_argument("--confirm", action="store_true")
    args = parser.parse_args()
    try:
        if args.command == "plan":
            result = plan(args.app, args.db)
        elif args.command == "uninstall":
            result = uninstall(args.app, args.review_token, args.confirm, args.db)
        else:
            result = restore(args.transaction_id, args.confirm)
    except (OSError, KeyError, ValueError, TypeError, RuntimeError, subprocess.SubprocessError,
            plistlib.InvalidFileException, ExpatError) as exc:
        result = {"ok": False, "error": str(exc)}
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    _install_cli_signal_handlers()
    raise SystemExit(main())
