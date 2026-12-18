"""Resolve only executables shipped alongside this signed scanner."""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import os
from pathlib import Path
from typing import Optional


def helper_path(name: str) -> Optional[str]:
    if name not in ("mp_indexer", "mp_locks", "mp_apfs_ledger", "mp_transfer", "mp_app_graph"):
        return None
    scanner = Path(__file__).resolve().parent
    contents = scanner.parent.parent
    if contents.name != "Contents" or scanner.parent.name != "Resources":
        return None
    path = contents / "Helpers" / name
    if path.parent.is_symlink() or path.is_symlink():
        return None
    return str(path) if path.is_file() and os.access(path, os.X_OK) else None
