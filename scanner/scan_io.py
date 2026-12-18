"""Shared local persistence for scan snapshots and transfer records, and cancellable child processes."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from contextlib import contextmanager
import datetime as dt
import json
import os
import signal
import subprocess
import tempfile
from pathlib import Path

BEIJING = dt.timezone(dt.timedelta(hours=8))


def json_bytes(data) -> bytes:
    return json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")


def atomic_write(path: Path, data: bytes, *, sync: bool = False) -> None:
    """Publish a complete file using a private staging file on the same volume."""
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".macpulse-", delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(data)
            f.flush()
            if sync:
                os.fsync(f.fileno())
            f.close()
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


# ---------------------------------------------------------------------------
# Cancellation. The window sends SIGTERM and, soon after, SIGKILL. Everything here
# has to end well before that, or the helpers would outlive the tool that started them.
# ---------------------------------------------------------------------------
TERM_GRACE, KILL_GRACE = 0.8, 0.3
_groups: dict[int, bool] = {}  # Process group of each running child, and whether it was asked to stop.
_held = 0
_cancelled = False


def _ask_to_stop(pgid):
    """SIGTERM once. A second one would cut the child's own cleanup short."""
    if _groups.get(pgid) is False:
        _groups[pgid] = True
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass


def _unwind():
    for pgid in tuple(_groups):
        _ask_to_stop(pgid)
    raise SystemExit(143)


def _on_sigterm(_signum, _frame):
    global _cancelled
    if _cancelled:
        return  # Already unwinding. Another exception would abandon the children it waits for.
    _cancelled = True
    if not _held:
        _unwind()


@contextmanager
def uninterrupted():
    """Finish a short step, such as a rename plus its ledger line, before a cancel takes effect."""
    global _held
    _held += 1
    try:
        yield
    finally:
        _held -= 1
        if _cancelled and not _held:
            _unwind()


def _install_cli_signal_handlers() -> None:
    """For command line entry points only. Leads a group so that the window reaches all of it."""
    try:
        os.setpgrp()
    except OSError:
        pass
    signal.signal(signal.SIGTERM, _on_sigterm)


def _stop_child(proc) -> None:
    with uninterrupted():
        _ask_to_stop(proc.pid)
        try:
            proc.wait(timeout=TERM_GRACE)
        except subprocess.TimeoutExpired:
            pass
        try:  # The leader may be gone while something it started is not.
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            proc.wait(timeout=KILL_GRACE)
        except subprocess.TimeoutExpired:
            pass  # Stuck in the kernel, for instance on a lost share. Nothing more can be done.


def _run_tracked(args, *, timeout, text=False, env=None):
    """subprocess.run with a process group of its own. No part of it survives a timeout or a cancel."""
    proc = None
    try:
        with uninterrupted():  # Either the child is on record or it was never started.
            proc = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    start_new_session=True, env=env, text=text, errors="replace" if text else None)
            _groups[proc.pid] = False
        stdout, stderr = proc.communicate(timeout=timeout)
    except BaseException:
        if proc is not None:
            _stop_child(proc)
        raise
    finally:
        if proc is not None:
            _groups.pop(proc.pid, None)
            proc.stdout.close()
            proc.stderr.close()
    return subprocess.CompletedProcess(args, proc.returncode, stdout, stderr)
