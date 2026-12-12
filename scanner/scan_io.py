"""Shared local persistence for scan snapshots and transfer records."""
from __future__ import annotations

import datetime as dt
import json
import os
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
