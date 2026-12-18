"""Five numbers about space that must never stand in for one another.

How large the content is, how many blocks it occupies, how many of those belong to it alone,
what an action releases right away, and what was measured afterwards. A number that has not
been verified is None, never a guess.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from apfs_ledger import fmt_bytes

KEEP, TRASH, MOVE, ARCHIVE, DELETE = ACTIONS = ("keep", "trash", "move_external", "archive", "delete")
# What each action releases at the moment it finishes. Only "delete" releases anything itself.
_NOTHING_YET = {
    KEEP: "保留原件，不释放空间",
    TRASH: "清空废纸篓后释放",
    MOVE: "核对副本后原件移入废纸篓，清空废纸篓后释放",
    ARCHIVE: "保留原件不释放本机空间",
}


def _size(value):
    """A byte count, or None. bool is an int and would count as one byte."""
    return value if type(value) is int and value >= 0 else None


def build_space_metrics(item, action="keep", *, shared_bytes=None, measured_delta=None):
    """The five numbers for one scanned row, with the sentence to show next to them.

    shared_bytes is what clones, snapshots or hard links share with this item. Pass it only if
    it was measured for the whole item, as the difference to agent_tools.private_bytes.
    measured_delta is the change of free space observed after the action, and may be negative.
    """
    allocated = _size(item.get("physical_bytes"))
    logical = _size(item.get("logical_bytes"))
    shared = _size(shared_bytes)
    delta = measured_delta if type(measured_delta) is int else None
    partial = bool(item.get("partial"))
    # An item that was not read to the end has more blocks, and perhaps more shared ones.
    exclusive = None if allocated is None or shared is None or partial else max(0, allocated - shared)

    if action in _NOTHING_YET:
        reclaim, note = 0, _NOTHING_YET[action]
    elif action == DELETE:
        reclaim = exclusive
        note = "按已核实的独占空间保守估计" if exclusive is not None else "共享部分尚未核实，不承诺释放量"
    else:
        reclaim, note = 0, "未识别的操作，不承诺释放量"

    parts = ["占用大小未知" if allocated is None else f"占用{'至少' if partial else ''} {fmt_bytes(allocated)}"]
    if logical is not None:
        parts.append(f"内容大小 {fmt_bytes(logical)}")
    if exclusive is None:
        parts.append("独占空间尚未核实")
    else:
        parts.append(f"独占约 {fmt_bytes(exclusive)}" + (f"，另有 {fmt_bytes(min(shared, allocated))} 与其他文件共享"
                                                         if shared else ""))
    if reclaim is None:
        parts.append(f"可立即释放量未知，{note}")
    else:
        parts.append(f"可立即释放 {fmt_bytes(reclaim)}，{note}")
    if delta is not None:
        parts.append(f"操作后实测可用空间{'增加' if delta >= 0 else '减少'} {fmt_bytes(abs(delta))}")
    return {
        "action": action, "logical_bytes": logical, "allocated_bytes": allocated, "exclusive_bytes_est": exclusive,
        "immediate_reclaim_bytes": reclaim, "immediate_reclaim_note": note, "measured_delta_bytes": delta,
        "summary_text": "；".join(parts) + "。",
    }
