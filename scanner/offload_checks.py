"""Transfer verification. No file operations here modify source or destination."""
from __future__ import annotations

import hashlib
import os
import stat
from pathlib import Path
from typing import NamedTuple


class Entry(NamedTuple):
    kind: str
    size: int
    link: str
    device: int
    inode: int
    mtime: int
    ctime: int


def manifest(root: Path) -> dict[str, Entry]:
    """Include the root, empty directories and link text. Fail on unreadable entries."""
    initial = root.lstat()
    pending = []
    out = {}

    def add(rel, path, st):
        if st.st_dev != initial.st_dev:
            raise ValueError(f"目录内有其他挂载卷，已停止：{rel}")
        link, size = "", 0
        if stat.S_ISDIR(st.st_mode):
            kind = "dir"
            pending.append((rel, path))
        elif stat.S_ISREG(st.st_mode):
            if st.st_nlink > 1:
                raise ValueError(f"存在共享硬链接，需单独确认：{rel or root.name}")
            kind, size = "file", st.st_size
        elif rel and stat.S_ISLNK(st.st_mode):
            kind, link = "link", os.readlink(path)
        else:
            raise ValueError(f"无法完整验证该类型的文件：{rel or root.name}")
        out[rel] = Entry(kind, size, link, st.st_dev, st.st_ino, st.st_mtime_ns, st.st_ctime_ns)

    add("", os.fspath(root), initial)
    while pending:
        parent, folder = pending.pop()
        with os.scandir(folder) as entries:
            for e in entries:
                rel = parent + "/" + e.name if parent else e.name
                add(rel, e.path, e.stat(follow_symlinks=False))
    return out


def sha256(path: str, buffer: bytearray) -> str:
    h = hashlib.sha256()
    view = memoryview(buffer)
    with open(path, "rb", buffering=0) as f:
        while True:
            n = f.readinto(buffer)
            if not n:
                break
            h.update(view[:n])
    return h.hexdigest()


def verify(source: Path, destination: Path, before: dict[str, Entry], progress, *, copied=None):
    if copied is None:
        copied = manifest(destination)
    if copied.keys() != before.keys():
        raise ValueError("副本路径清单与源目录不符")
    for rel, entry in before.items():
        if copied[rel][:3] != entry[:3]:
            raise ValueError(f"文件类型、大小或软链目标不一致：{rel or source.name}")
    buffer = bytearray(1024 * 1024)
    total = sum(e.size for e in before.values())
    checked = done = previous = 0
    inventory_hash = hashlib.sha256()
    examples = []
    src, dst = os.fspath(source), os.fspath(destination)
    for rel in sorted(before):
        entry = before[rel]
        digest = ""
        if entry.kind == "file":
            digest = sha256(os.path.join(src, rel) if rel else src, buffer)
            if digest != sha256(os.path.join(dst, rel) if rel else dst, buffer):
                raise ValueError(f"SHA-256 校验不一致：{rel or source.name}")
            checked += 1
            if len(examples) < 3:
                examples.append({"file": rel or source.name, "sha256": digest})
            done += entry.size
            pct = 80 + 13 * done // max(1, total)
            if pct != previous:
                progress(pct, f"已核对 {checked} 个文件的 SHA-256")
                previous = pct
        # Length-delimited fields make the aggregate independent of the order
        # returned by scandir, even for paths with tabs, newlines and Unicode.
        for value in (rel, entry.kind, str(entry.size), entry.link, digest):
            data = os.fsencode(value)
            inventory_hash.update(len(data).to_bytes(8, "big"))
            inventory_hash.update(data)
    if manifest(destination) != copied:
        raise ValueError("校验期间副本发生变化")
    if manifest(source) != before:
        raise ValueError("拷贝或校验期间原件发生变化")
    return {"verified_sha256_count": checked, "manifest_sha256": inventory_hash.hexdigest(),
            "verified_hashes": examples}
