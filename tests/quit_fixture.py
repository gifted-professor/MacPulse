"""Stands in for the executor in test_disk_scan_window.m. The handle checks are the real ones, the changes are not."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import json
import os
from pathlib import Path

HELPERS = Path(os.environ["MP_TEST_HELPERS"])
sys.path.insert(0, str(HELPERS.parent / "Resources/scanner"))

from safe_executor import cmd_blockers
from scan_safety import require_native_idle

verb, args = sys.argv[1], sys.argv[2:]
source = args[args.index("--source") + 1] if "--source" in args else ""
with open(os.environ["MP_QUIT_LOG"], "a", encoding="utf-8") as log:
    log.write(f"{verb} {os.path.basename(source)}\n")


def idle():
    try:
        require_native_idle(source)
        return ""
    except ValueError as exc:
        return str(exc)


if verb == "blockers":
    out = cmd_blockers(source)
elif verb == "offload":
    error = idle()
    late = "late" in os.path.basename(source)
    out = dict(ok=not error, error=error, source=source, verified_sha256_count=1,
               destination="/Volumes/Fixture/copy" if late or not error else "")
elif verb == "preflight-trash":
    error = idle()
    out = dict(ok=not error, error=error, source=source, identity=json.loads(args[args.index("--identity") + 1]))
    if not error:  # The window must notice this and leave the file alone, so the test never fills a real Trash.
        os.utime(source, (1, 1))
elif verb == "trash-targeted":
    error = idle()
    out = dict(ok=not error, error=error, message="已移入废纸篓")
elif verb == "render_intermediates":
    source = os.environ["MP_QUIT_ROW"]
    busy = bool(idle())
    out = dict(ok=True, notice="样本", rows=[
        dict(title="另一项", detail="", path="/nonexistent", kind=verb, eligible=False, blocked_apps=[]),
        dict(title="渲染中间层", detail="样本", path=source, kind=verb, eligible=not busy, can_trash=not busy,
             identity=None if busy else {"inode": 1}, blocked_apps=[os.environ["MP_QUIT_APP"]] if busy else [])])
else:
    out = dict(ok=True, rows=[], notice="")
print(json.dumps(out, ensure_ascii=False))
raise SystemExit(0 if out["ok"] else 1)
