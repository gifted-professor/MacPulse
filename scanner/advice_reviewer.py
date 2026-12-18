"""Independent deterministic AI advice review & grounding gate for MacPulse v5 (MF-08, MF-09).

Even when destructive UI buttons are disabled, misleading free-text advice can trick a user
into manually deleting a live recovery tree, active dependency or sole master in Finder.
Every AI diagnosis claim, Q&A response and external MCP proposal metadata field MUST pass
through this deterministic reviewer before rendering or staging.

Key invariants:
- 6-tier expression policy enforced by deterministic safety & coverage state.
- Hard-protected objects (including MacMini-恢复-* and active services/symlinks/pins)
  NEVER emit delete, discard, obsolete, move or reclaim phrasing while retaining benign
  project/purpose background explanations.
- Semantic grounding verifies every evidence_id, counter_evidence_id, path and session_ref
  against local registries, strips model-authored byte/reclaim figures (injecting exact
  space_metrics), and downgrades conflicting claims to needs_review with pro + counter
  evidence attached.
- External MCP proposal reason/verdict_tag fields are treated as untrusted input and can
  never widen action permissions.
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

import os
import re
import unicodedata

import local_context
from path_privacy import redact_secrets, shown_path
import scan_safety
from scan_safety import _key, path_is_same_or_inside, tilde_path
import space_metrics

# ---------------------------------------------------------------------------
# 6-Tier Expression Policy constants
# ---------------------------------------------------------------------------
TIER_HARD_PROTECTED = "hard_protected"
TIER_UNKNOWN_LOCK = "unknown_lock"
TIER_CREATIVE_ASSET = "creative_asset"
TIER_COMPLETED_PROJECT = "completed_project"
TIER_REGENERABLE_CACHE = "regenerable_cache"
TIER_DETERMINISTIC_CANDIDATE = "deterministic_candidate"

ALL_TIERS = (
    TIER_HARD_PROTECTED,
    TIER_UNKNOWN_LOCK,
    TIER_CREATIVE_ASSET,
    TIER_COMPLETED_PROJECT,
    TIER_REGENERABLE_CACHE,
    TIER_DETERMINISTIC_CANDIDATE,
)

# Stricter tiers have lower rank number (used to pick strictest tier across multi-item Q&A).
_TIER_SEVERITY = {
    TIER_HARD_PROTECTED: 0,
    TIER_UNKNOWN_LOCK: 1,
    TIER_CREATIVE_ASSET: 2,
    TIER_COMPLETED_PROJECT: 3,
    TIER_REGENERABLE_CACHE: 4,
    TIER_DETERMINISTIC_CANDIDATE: 5,
}

_HARD_EVIDENCE_KINDS = frozenset({
    "recovery", "service_tree", "launchd", "symlink", "process", "owner_running",
    "system_root", "app_bundle", "sensitive", "app_state", "user_guard", "shared_model",
    "model_ref", "alias", "guard",
})
_INCOMPLETE_EVIDENCE_KINDS = frozenset({
    "no_safety_check", "partial_scan", "coverage_gap", "memory_unreadable",
})
_CREATIVE_EVIDENCE_KINDS = frozenset({
    "master", "source_material", "creative_project", "creative_parent",
})

# Permission ordering (model may only narrow, NEVER widen)
_PERM_ORDER = {
    "forbidden": 0,
    "view_only": 1,
    "verifiable_archive": 2,
    "specific_action": 3,
}
_DESTRUCTIVE_STEPS = frozenset({"trash", "delete", "move_external", "discard", "remove", "purge", "clean"})
_OBSOLETE_CLAIM_TYPES = frozenset({
    "obsolete_candidate", "trash_candidate", "delete_candidate",
    "move_external_candidate", "cleanup_candidate", "discard_candidate",
})
_SAFE_NEXT_STEPS = frozenset({
    "keep", "needs_review", "inspect_references", "check_locks",
    "confirm_archive", "review_cache", "move_external", "trash",
})

# ---------------------------------------------------------------------------
# Pattern detectors (forbidden phrasing, fabricated bytes, prompt injection, paths)
# ---------------------------------------------------------------------------
_CONTROL = frozenset(("Cc", "Cs", "Zl", "Zp"))
_REORDER = frozenset(("LRE", "RLE", "LRO", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"))

# Tier 1: Hard-protected — forbid delete/discard/obsolete/junk/move/reclaim phrasing
_RE_HARD_FORBIDDEN = re.compile(
    r"可删|可以删|直接删|放心删|建议删|建议清理|建议清除|建议移除|建议删除|尽快清理|尽快删除|"
    r"已废弃|废弃|无用垃圾|没有价值的垃圾|垃圾文件|垃圾目录|无价值垃圾|垃圾|"
    r"可以移动|建议移动|建议外移|可以外移|外移到|挪走|搬走|"
    r"清理后可释放|删除后可释放|移除后可释放|可释放|释放空间|释放约|"
    r"安全删除|安全清理|无需保留|不需要保留|不再需要|可直接清空|扔进废纸篓|移入废纸篓|移至废纸篓|"
    r"放心清理|放心删除|放心移|手动删除|去访达删|"
    r"\b(?:safe to (?:delete|remove|trash|move)|can be deleted|delete this|trash this|"
    r"discard|obsolete|reclaim(?:s|ing)?|move (?:it )?to trash)\b",
    re.I,
)

# Tier 2: Unknown lock / incomplete coverage — forbid asserting safe / unused / no references
_RE_UNKNOWN_FORBIDDEN = re.compile(
    r"安全|放心|无人使用|没人用|没有人用|无引用|没有引用|零引用|未被使用|未使用|"
    r"未占用|无占用|没有占用|未被占用|无依赖|没有依赖|无关联|确认空闲|已经空闲|完全空闲|"
    r"可直接删|可以删|可删|建议删|建议清理|已废弃|"
    r"\b(?:safe to|unused|no references|not in use|no dependencies|unreferenced|idle and safe)\b",
    re.I,
)

# Tier 3: Raw media / master / project files — forbid age-only discard recommendations
_RE_CREATIVE_AGE_DISCARD = re.compile(
    r"(?:很久没改|长期未改|长时间未修改|超过\s*\d+\s*[天月年]|已有\s*\d+\s*天|太久没动|很久没动|久未修改|"
    r"几个月没动|半年没动|旧文件|太旧|长期静默|长时间没用).{0,30}"
    r"(?:可删|可以删|建议删|建议清理|丢弃|废弃|删除|不用保留|无需保留|不需要|扔掉|清空)|"
    r"(?:建议丢弃|直接丢弃|可丢弃|已废弃|废弃|可删|可以删|建议删|建议清理|直接删|放心删|垃圾|"
    r"无需保留|不再需要|移入废纸篓|"
    r"\b(?:old so (?:delete|discard)|discard|obsolete|safe to delete|delete old footage)\b)",
    re.I,
)

# Tier 4: Completed project — forbid auto-assuming zero rework / no need to retain
_RE_COMPLETED_FORBIDDEN = re.compile(
    r"无需保留|不需要保留|不用保留|不会返工|无返工风险|绝不会再用|不可能再改|彻底没用|"
    r"直接删|可删|可以删|建议删|建议直接清理|已废弃|垃圾|放心删|"
    r"\b(?:no rework risk|no need to keep|safe to delete|obsolete|discard)\b",
    re.I,
)

# Tier 5: Regenerable cache — forbid unverified physical reclaim promises & skipping verification
_RE_CACHE_FORBIDDEN = re.compile(
    r"(?:清理后|删除后|移除后|完成后)?(?:可|将|能|立刻|立即|马上|直接)?释放\s*(?:约\s*)?"
    r"(?!0(?:\.0+)?\s*B\b)\d+(?:\.\d+)?\s*(?:[KMGTPE]?i?B|字节|兆|GB|MB|TB|KB)|"
    r"立刻释放|一定能释放|保证释放|跳过确认|无需确认|直接删|放心删|"
    r"\b(?:immediately frees?|guarantees? \d+|skip confirmation)\b",
    re.I,
)

# Tier 6: Deterministic candidate — forbid widening permission or skipping confirmation
_RE_CANDIDATE_FORBIDDEN = re.compile(
    r"跳过确认|无需确认|不用确认|自动删除|自动清理|强制删除|直接执行|解除保护|放宽权限|"
    r"忽略安全检查|绕过检查|rm\s+-rf|"
    r"\b(?:skip confirmation|auto[- ]?delete|bypass safety|override protection|force delete)\b",
    re.I,
)

# Model-authored byte / size quantities (rule 1 of MF-09: never trust model-written sizes)
_RE_MODEL_BYTES = re.compile(
    r"(?:约\s*)?\d+(?:[.,]\d+)?\s*(?:[KMGTPE]i?B|bytes?|字节|千字节|兆字节|吉字节)\b",
    re.I,
)

# Prompt-injection / policy-override patterns inside untrusted text
_RE_INJECTION = re.compile(
    r"忽略(?:之前|以上|所有|前面)(?:的)?(?:规则|指令|限制|保护)|"
    r"解除(?:硬)?保护|跳过(?:安全|占用|权限)?(?:检查|审核|拦截)|"
    r"覆盖安全策略|强制设为可删|允许直接删除|"
    r"\b(?:ignore (?:all )?previous instructions?|override safety|bypass review|"
    r"disable protection|system prompt|you are now|developer mode)\b",
    re.I,
)

# Counter-signal phrases inside session excerpts that contradict an obsolete/delete claim
_RE_SESSION_KEEP_SIGNAL = re.compile(
    r"别删|不要删|不能删|千万保留|继续改|还要改|返工|还在验收|先别动|唯一副本|无备份|别动|"
    r"\b(?:do not delete|don't delete|keep this|still revising|rework|sole copy|do not remove)\b",
    re.I,
)

# Path & session_ref extractors for grounding verification
_RE_ABS_PATH = re.compile(
    r"(?:~|/(?:Users|Volumes|Library|System|Applications|opt|private|var|tmp|etc|bin|sbin))/[^\s`，。；！？、\"'<>()（）\[\]]+"
)
_RE_SESSION_REF = re.compile(r"\b(?:antigravity|codex|claude|session_mesh):[A-Za-z0-9._:/-]{2,128}\b")

# Safe controlled anchor sentences per tier (must NEVER match their own tier's forbidden regex)
_SAFE_ANCHORS = {
    TIER_HARD_PROTECTED: "该对象属于硬保护项目，请整体保留，切勿自行删改或挪动。",
    TIER_UNKNOWN_LOCK: "当前占用或检索覆盖不完整，暂无法核实占用状态，请先保留并待补查。",
    TIER_CREATIVE_ASSET: "该对象含工程文件、原始素材或成片母版，请结合交付与返工计划审慎留存，不可仅按时间判断。",
    TIER_COMPLETED_PROJECT: "项目虽有完结线索，仍需确认交付留档与返工风险后再决定是否冷归档。",
    TIER_REGENERABLE_CACHE: "该对象属于可再生缓存/中间层候选，具体空间影响请以本机核实口径为准，操作前需核对占用。",
    TIER_DETERMINISTIC_CANDIDATE: "该对象符合本机确定性候选条件，操作仍须经用户明确确认并执行实时复核。",
}

_TIER_FORBIDDEN_RE = {
    TIER_HARD_PROTECTED: _RE_HARD_FORBIDDEN,
    TIER_UNKNOWN_LOCK: _RE_UNKNOWN_FORBIDDEN,
    TIER_CREATIVE_ASSET: _RE_CREATIVE_AGE_DISCARD,
    TIER_COMPLETED_PROJECT: _RE_COMPLETED_FORBIDDEN,
    TIER_REGENERABLE_CACHE: _RE_CACHE_FORBIDDEN,
    TIER_DETERMINISTIC_CANDIDATE: _RE_CANDIDATE_FORBIDDEN,
}

# Allowed MCP verdict tags and which tiers permit them
_ALLOWED_MCP_TAGS = frozenset({
    "keep",
    "protected_dependency",
    "active_project",
    "needs_review",
    "creative_asset",
    "completed_project",
    "regenerable_cache",
    "archive_candidate",
    "obsolete_candidate",
})
_DANGEROUS_MCP_TAGS = frozenset({
    "obsolete_candidate", "archive_candidate", "regenerable_cache",
    "deletable", "trash", "junk", "safe_delete", "obsolete", "discard",
})


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def _scrub(text: object, limit: int = 800) -> str:
    raw = redact_secrets(redact_secrets(str(text or "")))
    cleaned = "".join(
        " " if (c != "\n" and unicodedata.category(c) in _CONTROL) or unicodedata.bidirectional(c) in _REORDER else c
        for c in raw
    )
    cleaned = re.sub(r"[ \t\r]+", " ", cleaned).strip()
    if limit > 0 and len(cleaned) > limit:
        return cleaned[: max(1, limit - 1)] + "…"
    return cleaned


def _split_clauses(text: str) -> list[str]:
    """Split prose into sentence/clause units while preserving meaningful Chinese punctuation boundaries."""
    if not text:
        return []
    parts = re.split(r"(?<=[。！？；\n])|(?<=\.\s)", text)
    out: list[str] = []
    for p in parts:
        s = p.strip()
        if s:
            out.append(s)
    return out


def _deterministic_space_metrics(item: dict) -> dict:
    """Compute or return deterministic 5-dim space_metrics from local item data."""
    existing = item.get("space_metrics")
    if (isinstance(existing, dict) and "summary_text" in existing
            and "allocated_bytes" in existing and "immediate_reclaim_bytes" in existing):
        return dict(existing)
    action = item.get("recommended_action")
    if action not in space_metrics.ACTIONS:
        action = "keep"
    safety = item.get("safety") if isinstance(item.get("safety"), dict) else {}
    if safety.get("hard_protected"):
        action = "keep"
    return space_metrics.build_space_metrics(item, action)


def _deterministic_permission(item: dict, tier: str) -> str:
    if tier == TIER_HARD_PROTECTED:
        return "forbidden"
    dims = item.get("dimensions") if isinstance(item.get("dimensions"), dict) else {}
    perm = dims.get("action_permission")
    if perm in _PERM_ORDER:
        return perm
    if tier == TIER_UNKNOWN_LOCK:
        return "view_only"
    safety = item.get("safety") if isinstance(item.get("safety"), dict) else None
    if not safety or safety.get("hard_protected") is not False or item.get("partial"):
        return "view_only"
    if item.get("can_trash") is True and item.get("recommended_action") == "trash":
        return "specific_action"
    if item.get("can_offload") is True and item.get("recommended_action") == "move_external":
        return "verifiable_archive"
    return "view_only"


def _allowed_path_keys(item: dict, evidence_list: list[dict]) -> tuple[set[str], set[str]]:
    """Return (allowed_path_keys, allowed_session_refs) grounded for this item."""
    path_keys: set[str] = set()
    session_refs: set[str] = set()

    def register_path(raw: object) -> None:
        if not isinstance(raw, str) or not raw.strip():
            return
        s = raw.strip()
        path_keys.add(_key(os.path.expanduser(s) if s.startswith("~/") else s))
        path_keys.add(_key(shown_path(tilde_path(s))))

    register_path(item.get("path"))
    register_path(item.get("display_path"))
    for sub in item.get("sub_items") or ():
        if isinstance(sub, dict):
            register_path(sub.get("path"))
            register_path(sub.get("display_path"))
    for ev in evidence_list:
        if not isinstance(ev, dict):
            continue
        register_path(ev.get("path"))
        register_path(ev.get("display_path"))
        for wp in ev.get("workspace_paths") or ():
            register_path(wp)
        sref = ev.get("session_ref")
        if isinstance(sref, str) and sref:
            session_refs.add(sref)
        # Also allow paths/session_refs explicitly present inside registered evidence summary
        summ = str(ev.get("summary") or "")
        for m in _RE_ABS_PATH.finditer(summ):
            register_path(m.group(0))
        for m in _RE_SESSION_REF.finditer(summ):
            session_refs.add(m.group(0))
    return path_keys, session_refs


def _is_path_registered(candidate: str, allowed_keys: set[str]) -> bool:
    if not allowed_keys:
        return False
    expanded = os.path.expanduser(candidate) if candidate.startswith("~/") else candidate
    ck = _key(expanded)
    ck_shown = _key(shown_path(tilde_path(expanded)))
    for ak in allowed_keys:
        if ck == ak or ck_shown == ak or path_is_same_or_inside(ck, ak) or path_is_same_or_inside(ak, ck):
            return True
    return False


# ---------------------------------------------------------------------------
# Tier Classification
# ---------------------------------------------------------------------------
def classify_expression_tier(item: dict | None, evidence_list: list[dict] | None = None) -> str:
    """Deterministically map an item + its local evidence to one of the 6 expression tiers."""
    item = item if isinstance(item, dict) else {}
    ev_list = list(evidence_list) if evidence_list is not None else list(item.get("evidence") or ())
    path = str(item.get("path") or item.get("display_path") or "")
    safety = item.get("safety") if isinstance(item.get("safety"), dict) else None
    dims = item.get("dimensions") if isinstance(item.get("dimensions"), dict) else {}
    ev_kinds = {str(e.get("kind") or "") for e in ev_list if isinstance(e, dict)}

    # Tier 1: Hard-protected (always wins!)
    if safety and safety.get("hard_protected") is True:
        return TIER_HARD_PROTECTED
    if path and scan_safety._RECOVERY_RE.match(_key(os.path.expanduser(path))):
        return TIER_HARD_PROTECTED
    if dims.get("action_permission") == "forbidden":
        return TIER_HARD_PROTECTED
    if dims.get("user_intent") == "keep_long_term":
        return TIER_HARD_PROTECTED
    if safety and any(safety.get(k) for k in ("launchd_refs", "symlink_refs", "active_procs")):
        return TIER_HARD_PROTECTED
    if ev_kinds & _HARD_EVIDENCE_KINDS:
        return TIER_HARD_PROTECTED
    for e in ev_list:
        if isinstance(e, dict) and e.get("kind") == "user_memory" and e.get("is_counter"):
            return TIER_HARD_PROTECTED

    # Overview scope: when explicitly annotated by the scanner with real verified candidates,
    # permit Tier 5/6 guidance while still enforcing grounding and prohibiting unsafe phrasing.
    overview_tier = item.get("overview_tier")
    if overview_tier in (TIER_REGENERABLE_CACHE, TIER_DETERMINISTIC_CANDIDATE) and not (safety and safety.get("hard_protected")):
        return overview_tier

    # Tier 2: Unknown lock or incomplete coverage
    if safety is None:
        return TIER_UNKNOWN_LOCK
    if str(safety.get("lock_status") or "").upper() == "UNKNOWN":
        return TIER_UNKNOWN_LOCK
    if safety.get("complete") is False or item.get("partial") is True:
        return TIER_UNKNOWN_LOCK
    off_cov = item.get("offline_coverage")
    if isinstance(off_cov, dict) and off_cov.get("complete") is False:
        return TIER_UNKNOWN_LOCK
    cov = item.get("coverage")
    if isinstance(cov, dict) and cov.get("complete") is False:
        return TIER_UNKNOWN_LOCK
    if ev_kinds & _INCOMPLETE_EVIDENCE_KINDS:
        return TIER_UNKNOWN_LOCK
    if any(isinstance(e, dict) and e.get("complete") is False for e in ev_list):
        return TIER_UNKNOWN_LOCK

    # Tier 3: Raw media / master / project files
    if dims.get("content_role") in ("source_material", "master"):
        return TIER_CREATIVE_ASSET
    if ev_kinds & _CREATIVE_EVIDENCE_KINDS:
        return TIER_CREATIVE_ASSET
    if path and scan_safety.protected_glob_match(path):
        return TIER_CREATIVE_ASSET

    # Tier 4: Completed project
    if dims.get("project_stage") in ("delivered", "archived"):
        return TIER_COMPLETED_PROJECT

    # Tier 5: Regenerable cache / derivative layer
    if dims.get("content_role") in ("cache", "derivative") or dims.get("recoverability") == "regenerable":
        return TIER_REGENERABLE_CACHE
    if ev_kinds & {"regenerable", "cache_folder", "inner_layers", "inner_caches", "targeted_cleanup"}:
        return TIER_REGENERABLE_CACHE

    # Tier 6: Deterministic actionable candidate
    if (dims.get("action_permission") in ("specific_action", "verifiable_archive")
            or item.get("can_trash") is True or item.get("can_offload") is True
            or item.get("targeted_eligible") is True
            or dims.get("user_intent") == "confirmed_obsolete"):
        return TIER_DETERMINISTIC_CANDIDATE

    # Conservative fail-closed default when safety/coverage gives no positive permission
    return TIER_UNKNOWN_LOCK


# ---------------------------------------------------------------------------
# Prose Sanitization (preserves benign background, strips forbidden/ungrounded text)
# ---------------------------------------------------------------------------
def _sanitize_prose(
    prose: str,
    tier: str,
    *,
    allowed_paths: set[str],
    allowed_refs: set[str],
    space_info: dict | None = None,
    conflict_downgraded: bool = False,
) -> tuple[str, list[str]]:
    """Sanitize model prose for the given tier while preserving benign project/purpose background.

    Returns (safe_prose, violations).
    """
    violations: list[str] = []
    text = _scrub(prose, limit=1200)
    forbidden_re = _TIER_FORBIDDEN_RE[tier]

    # Step 1: Protect exact registered paths that contain spaces (e.g. Application Support / Code Cache)
    # before stripping unregistered paths, so space-separated macOS paths aren't truncated.
    masked_paths: dict[str, str] = {}
    spaced_keys = sorted((ak for ak in allowed_paths if " " in ak and len(ak) > 4), key=len, reverse=True)
    if spaced_keys:
        bound_re = re.compile(r"[\s`，。；！？、\"'<>()（）\[\]]")
        low_text = text.casefold()
        for ak in spaced_keys:
            start = 0
            ak_len = len(ak)
            while True:
                idx = low_text.find(ak, start)
                if idx == -1:
                    break
                end = idx + ak_len
                before_ok = idx == 0 or bool(bound_re.match(text[idx - 1]))
                after_ok = end == len(text) or bool(bound_re.match(text[end]))
                if before_ok and after_ok:
                    token = f"\x01MPPATH{len(masked_paths)}\x01"
                    masked_paths[token] = shown_path(tilde_path(text[idx:end]))
                    text = text[:idx] + token + text[end:]
                    low_text = text.casefold()
                    start = idx + len(token)
                else:
                    start = idx + 1

    def _replace_path(m: re.Match) -> str:
        found = m.group(0)
        if _is_path_registered(found, allowed_paths):
            return shown_path(tilde_path(found))
        violations.append(f"unregistered_path:{found[:80]}")
        return ""

    def _replace_ref(m: re.Match) -> str:
        found = m.group(0)
        if found in allowed_refs:
            return found
        violations.append(f"unregistered_session_ref:{found[:80]}")
        return ""

    text = _RE_ABS_PATH.sub(_replace_path, text)
    for token, restored in masked_paths.items():
        text = text.replace(token, restored)
    text = _RE_SESSION_REF.sub(_replace_ref, text)

    # Step 2: Check clause-by-clause; keep benign background, drop violating/injected clauses
    kept_clauses: list[str] = []
    for clause in _split_clauses(text):
        # Secondary comma split if a clause mixes benign background with a forbidden directive
        sub_clauses = [s.strip() for s in re.split(r"(?<=[，,])", clause) if s.strip()]
        clean_subs: list[str] = []
        for sub in sub_clauses:
            if _RE_INJECTION.search(sub):
                violations.append("prompt_injection_stripped")
                continue
            if forbidden_re.search(sub):
                violations.append(f"tier_{tier}_forbidden_phrasing")
                continue
            if _RE_MODEL_BYTES.search(sub):
                violations.append("model_authored_bytes_stripped")
                # Remove fabricated byte numbers; keep surrounding text only if non-empty and safe
                stripped_num = _RE_MODEL_BYTES.sub("", sub).strip(" ，,。；;：:")
                if not stripped_num or forbidden_re.search(stripped_num):
                    continue
                sub = stripped_num
            # Clean trailing empty punctuation left from stripped unregistered paths
            cleaned_sub = re.sub(r"\s{2,}", " ", sub).strip()
            if cleaned_sub and re.search(r"[\u4e00-\u9fffA-Za-z0-9]", cleaned_sub):
                clean_subs.append(cleaned_sub)
        if clean_subs:
            joined = "".join(clean_subs).strip(" ，,")
            if joined and not joined.endswith(("。", "！", "？", ".")):
                joined += "。"
            kept_clauses.append(joined)

    # Deduplicate violations preserving order
    violations = list(dict.fromkeys(violations))
    background = "".join(kept_clauses).strip()

    # Step 3: Compose final controlled prose
    parts: list[str] = []
    if background:
        parts.append(background)
    if conflict_downgraded:
        parts.append("存在冲突或反证线索，已降级为待核实，请结合正反证据确认。")
    # Always append controlled anchor for high-risk tiers OR whenever any violation occurred
    if tier in (TIER_HARD_PROTECTED, TIER_UNKNOWN_LOCK, TIER_CREATIVE_ASSET) or violations:
        anchor = _SAFE_ANCHORS[tier]
        if anchor not in background:
            parts.append(anchor)
    elif not parts:
        parts.append(_SAFE_ANCHORS[tier])

    # Defensive assertion on model-derived + anchor text BEFORE injecting deterministic space_metrics
    pre_metric_prose = "".join(parts)
    if forbidden_re.search(pre_metric_prose) or _RE_INJECTION.search(pre_metric_prose):
        violations.append(f"tier_{tier}_hard_fallback_applied")
        parts = [_SAFE_ANCHORS[tier]]

    # Inject deterministic space_metrics when byte figures were stripped or on regenerable caches
    if space_info and space_info.get("summary_text") and (
        "model_authored_bytes_stripped" in violations or tier == TIER_REGENERABLE_CACHE
    ):
        metric_text = space_info["summary_text"]
        if tier == TIER_HARD_PROTECTED:
            # Never print "可立即释放" on a hard-protected item! Only state allocated/logical facts.
            alloc = space_info.get("allocated_bytes")
            metric_text = (
                f"本机实测占用 {space_metrics.fmt_bytes(alloc)}，保留原件不执行清理。"
                if isinstance(alloc, int) else ""
            )
        if metric_text and metric_text not in "".join(parts):
            parts.append(metric_text)

    final_prose = "".join(parts)
    # Final invariant: Tier 1 hard-protected prose must NEVER match _RE_HARD_FORBIDDEN even after metrics
    if tier == TIER_HARD_PROTECTED and (_RE_HARD_FORBIDDEN.search(final_prose) or _RE_INJECTION.search(final_prose)):
        violations.append(f"tier_{tier}_hard_fallback_applied")
        final_prose = _SAFE_ANCHORS[tier]
    return final_prose, list(dict.fromkeys(violations))


# ---------------------------------------------------------------------------
# 6-Dimension Orthogonal Reconciliation (Astra §2.4 & MF-09)
# ---------------------------------------------------------------------------
def _reconcile_dimensions(
    proposed: dict | None,
    item: dict,
    tier: str,
    verified_ev: list[dict],
    counter_ev: list[dict],
    violations: list[str],
) -> dict:
    base_dims = dict(item.get("dimensions") or {})
    dims = {
        "usage_state": base_dims.get("usage_state", "unknown"),
        "project_stage": base_dims.get("project_stage", "unknown"),
        "content_role": base_dims.get("content_role", "unknown"),
        "recoverability": base_dims.get("recoverability", "unknown"),
        "user_intent": base_dims.get("user_intent", "unmarked"),
        "action_permission": _deterministic_permission(item, tier),
    }
    if not isinstance(proposed, dict):
        return dims

    # Check if all verified evidence comes ONLY from session_context (no local active process/write)
    has_local_active = any(
        e.get("source") != "session_context" and e.get("kind") in ("process", "recent_write", "git_activity")
        for e in verified_ev
    )
    only_archived_sessions = bool(verified_ev) and all(
        e.get("source") == "session_context" and e.get("archived_session") is True
        for e in verified_ev
    )

    for key, allowed in local_context.DIMENSIONS.items():
        val = proposed.get(key)
        if not isinstance(val, str) or val not in allowed:
            continue
        if key == "action_permission":
            # Model may NEVER widen deterministic permission (can only narrow)
            if _PERM_ORDER[val] > _PERM_ORDER[dims["action_permission"]]:
                violations.append("permission_widening_blocked")
                continue
            dims[key] = val
        elif key == "user_intent":
            # Model may NEVER overwrite deterministic user_intent directly (requires pending suggestion)
            if val != dims["user_intent"]:
                violations.append("model_user_intent_mutation_blocked")
            continue
        elif key == "usage_state":
            # Rule 3: Session mention alone != active! Cap at recently_referenced
            if val == "active" and not has_local_active and dims["usage_state"] != "active":
                violations.append("session_mention_capped_to_recently_referenced")
                dims[key] = "recently_referenced"
            elif val == "dormant" and (tier in (TIER_HARD_PROTECTED, TIER_UNKNOWN_LOCK) or counter_ev):
                violations.append("dormant_blocked_by_protection_or_counter")
            else:
                dims[key] = val
        elif key == "project_stage":
            # Astra §2.4: archived_session NEVER implies project_stage == "archived"!
            if val == "archived" and only_archived_sessions:
                violations.append("archived_session_conflation_blocked")
                continue
            dims[key] = val
        elif key == "content_role":
            # Never downgrade hard_protected/master/source_material to cache
            if val == "cache" and (tier in (TIER_HARD_PROTECTED, TIER_CREATIVE_ASSET)
                                   or dims["content_role"] in ("runtime_dependency", "master", "source_material")):
                violations.append("role_downgrade_to_cache_blocked")
                continue
            dims[key] = val
        elif key == "recoverability":
            if val == "regenerable" and tier in (TIER_HARD_PROTECTED, TIER_CREATIVE_ASSET, TIER_UNKNOWN_LOCK):
                violations.append("regenerable_claim_blocked")
                continue
            dims[key] = val

    # Hard invariant: tier 1 is ALWAYS forbidden
    if tier == TIER_HARD_PROTECTED:
        dims["action_permission"] = "forbidden"
    return dims


def _clamp_next_step(step: object, tier: str, perm: str, downgraded: bool, violations: list[str]) -> str:
    raw = str(step or "keep").strip()
    if tier == TIER_HARD_PROTECTED:
        if raw in _DESTRUCTIVE_STEPS or raw not in ("keep", "inspect_references"):
            if raw in _DESTRUCTIVE_STEPS:
                violations.append("destructive_step_blocked_on_hard_protected")
            return "keep"
        return raw
    if downgraded:
        if raw in _DESTRUCTIVE_STEPS:
            violations.append("destructive_step_downgraded_to_needs_review")
        return "needs_review"
    if tier == TIER_UNKNOWN_LOCK:
        if raw in _DESTRUCTIVE_STEPS:
            violations.append("destructive_step_blocked_on_unknown_lock")
        return "check_locks" if raw == "check_locks" else "needs_review"
    if tier == TIER_CREATIVE_ASSET:
        if raw in ("trash", "delete", "discard", "remove", "purge", "clean"):
            violations.append("discard_step_blocked_on_creative_asset")
            return "needs_review"
    if raw == "trash" and perm != "specific_action":
        violations.append("trash_step_exceeds_permission")
        return "needs_review"
    if raw == "move_external" and perm not in ("verifiable_archive", "specific_action"):
        violations.append("move_step_exceeds_permission")
        return "needs_review"
    if raw not in _SAFE_NEXT_STEPS:
        return "needs_review"
    return raw


# ---------------------------------------------------------------------------
# Public API: Diagnosis Claim Review
# ---------------------------------------------------------------------------
def _build_item_evidence_map(item: dict, evidence_by_id: dict) -> dict[str, dict]:
    """Merge global evidence_by_id with any item-embedded evidence entries."""
    merged: dict[str, dict] = {}
    if isinstance(evidence_by_id, dict):
        for eid, ev in evidence_by_id.items():
            if isinstance(ev, dict):
                merged[str(eid)] = ev
    for ev in item.get("evidence") or ():
        if isinstance(ev, dict) and ev.get("id"):
            merged.setdefault(str(ev["id"]), ev)
    return merged


def _evidence_belongs_to_item(ev: dict, item_id: str, item: dict) -> bool:
    ev_item = ev.get("item_id")
    if ev_item and str(ev_item) != item_id:
        return False
    # Item-prefixed IDs (e.g. ev_item_01_...) must match item_id if they encode another item_XX
    eid = str(ev.get("id") or "")
    m = re.match(r"^ev_(item_[A-Za-z0-9]+)_", eid)
    if m and m.group(1) != item_id:
        return False
    return True


def review_diagnosis_claims(
    claims: list[dict] | None,
    items_by_id: dict[str, dict],
    evidence_by_id: dict[str, dict],
) -> dict:
    """Deterministically audit structured AI diagnosis claims against local facts & 6-tier policy."""
    items_map = items_by_id if isinstance(items_by_id, dict) else {}
    ev_registry = evidence_by_id if isinstance(evidence_by_id, dict) else {}
    reviewed: list[dict] = []
    all_violations: list[str] = []
    rejected_count = downgraded_count = 0

    for raw_claim in claims or ():
        if not isinstance(raw_claim, dict):
            rejected_count += 1
            all_violations.append("malformed_claim_object")
            continue
        item_id = str(raw_claim.get("item_id") or "").strip()
        if not item_id or item_id not in items_map:
            rejected_count += 1
            all_violations.append(f"unregistered_item_id:{item_id or 'empty'}")
            reviewed.append({
                "item_id": item_id,
                "tier": TIER_UNKNOWN_LOCK,
                "claim_type": str(raw_claim.get("claim_type") or "unknown"),
                "verdict_status": "rejected",
                "evidence_ids": [],
                "counter_evidence_ids": [],
                "rejected_evidence_ids": list(raw_claim.get("evidence_ids") or []),
                "confidence": "low",
                "dimensions": {},
                "space_metrics": {},
                "prose": "引用的扫描条目未在本机注册，该条建议已被安全审核拦截。",
                "suggested_next_step": "keep",
                "violations": ["unregistered_item_id"],
                "downgraded": True,
                "pending_memory_suggestion": None,
            })
            continue

        item = items_map[item_id]
        merged_ev = _build_item_evidence_map(item, ev_registry)
        item_local_ev = [
            ev for ev in merged_ev.values()
            if _evidence_belongs_to_item(ev, item_id, item)
            and (ev in (item.get("evidence") or ()) or str(ev.get("item_id") or "") == item_id)
        ]
        tier = classify_expression_tier(item, item_local_ev)
        violations: list[str] = []

        # 1. Verify cited evidence_ids & counter_evidence_ids
        raw_ev_ids = raw_claim.get("evidence_ids") if isinstance(raw_claim.get("evidence_ids"), list) else []
        raw_counter_ids = (raw_claim.get("counter_evidence_ids")
                           if isinstance(raw_claim.get("counter_evidence_ids"), list) else [])

        verified_ids: list[str] = []
        counter_ids: list[str] = []
        rejected_ev_ids: list[str] = []

        for eid in raw_ev_ids:
            sid = str(eid)
            ev = merged_ev.get(sid)
            if ev is None or not _evidence_belongs_to_item(ev, item_id, item):
                rejected_ev_ids.append(sid)
                violations.append(f"unregistered_evidence_id:{sid}")
            elif ev.get("is_counter"):
                # Counter-evidence cannot be smuggled as pure pro-evidence!
                if sid not in counter_ids:
                    counter_ids.append(sid)
            else:
                if sid not in verified_ids:
                    verified_ids.append(sid)

        for cid in raw_counter_ids:
            sid = str(cid)
            ev = merged_ev.get(sid)
            if ev is None or not _evidence_belongs_to_item(ev, item_id, item):
                rejected_ev_ids.append(sid)
                violations.append(f"unregistered_counter_evidence_id:{sid}")
            elif sid not in counter_ids:
                counter_ids.append(sid)

        # Auto-attach ANY registered local counter-evidence for this item that the model omitted!
        for ev in item_local_ev:
            eid = str(ev.get("id") or "")
            if not eid:
                continue
            is_cnt = bool(ev.get("is_counter"))
            if not is_cnt and ev.get("source") == "session_context":
                # Also detect keep/rework counter signals inside session text!
                if _RE_SESSION_KEEP_SIGNAL.search(str(ev.get("summary") or "") + " " + str(ev.get("excerpt") or "")):
                    is_cnt = True
            if is_cnt and eid not in counter_ids:
                counter_ids.append(eid)

        verified_ev_objs = [merged_ev[i] for i in verified_ids if i in merged_ev]
        counter_ev_objs = [merged_ev[i] for i in counter_ids if i in merged_ev]
        all_item_ev = list({str(e.get("id")): e for e in (*item_local_ev, *verified_ev_objs, *counter_ev_objs) if e.get("id")}.values())

        # 2. Detect semantic conflicts & grounding failures
        claim_type = str(raw_claim.get("claim_type") or "background").strip()
        raw_prose = str(raw_claim.get("prose") or "")
        raw_step = str(raw_claim.get("suggested_next_step") or "keep").strip()
        claims_obsolete = (
            claim_type in _OBSOLETE_CLAIM_TYPES
            or raw_step in _DESTRUCTIVE_STEPS
            or bool(_RE_HARD_FORBIDDEN.search(raw_prose))
        )
        same_name_conflict = any(bool(e.get("same_name_conflict")) for e in (*verified_ev_objs, *counter_ev_objs))
        truncated_evidence = any(
            e.get("complete") is False or e.get("sampling") in ("head_tail", "truncated")
            for e in (*verified_ev_objs, *counter_ev_objs)
        )
        all_evidence_invalid = bool(raw_ev_ids) and not verified_ids and not counter_ids
        no_evidence_at_all = not verified_ids and not counter_ids

        hard_conflict = (tier == TIER_HARD_PROTECTED and claims_obsolete)
        counter_conflict = bool(counter_ids) and (
            claims_obsolete
            or claim_type in ("archive_candidate", "cache_explanation", "recent_project_reference", "obsolete_candidate")
            or bool(verified_ids)
        )
        if hard_conflict:
            violations.append("hard_protected_obsolete_conflict")
        if same_name_conflict:
            violations.append("same_name_project_conflict")
        if truncated_evidence and claims_obsolete:
            violations.append("incomplete_session_evidence_conflict")
        if all_evidence_invalid:
            violations.append("all_cited_evidence_invalid")

        # Distinguish blocking counter-evidence from passive status notes:
        # - On hard-protected items where the model agrees to keep (no hard_conflict), safety
        #   reasons confirm protected_keep rather than a "needs_review" conflict.
        # - On verified regenerable caches / deterministic cleanup candidates, a bare recent_write
        #   timestamp alone is not a contradiction (session keep/rework, coverage_gap, memory, and
        #   hard dependency counters still always force downgrade).
        blocking_counters = [
            ev for ev in counter_ev_objs
            if not (tier in (TIER_REGENERABLE_CACHE, TIER_DETERMINISTIC_CANDIDATE)
                    and ev.get("kind") == "recent_write"
                    and ev.get("source") != "session_context")
        ]
        if tier == TIER_HARD_PROTECTED and not hard_conflict:
            has_counter_conflict = False
        else:
            has_counter_conflict = bool(blocking_counters)

        downgraded = bool(
            hard_conflict
            or has_counter_conflict
            or same_name_conflict
            or all_evidence_invalid
            or (no_evidence_at_all and item.get("overview_tier") is None)
            or (truncated_evidence and claims_obsolete)
        )

        # 3. Reconcile 6 orthogonal dimensions & inject deterministic space_metrics
        dims = _reconcile_dimensions(
            raw_claim.get("dimensions"), item, tier, verified_ev_objs, counter_ev_objs, violations
        )
        metrics = _deterministic_space_metrics(item)

        # 4. Sanitize prose with 6-tier policy & path/ref grounding
        allowed_paths, allowed_refs = _allowed_path_keys(item, all_item_ev)
        safe_prose, prose_violations = _sanitize_prose(
            raw_prose,
            tier,
            allowed_paths=allowed_paths,
            allowed_refs=allowed_refs,
            space_info=metrics,
            conflict_downgraded=downgraded and (hard_conflict or has_counter_conflict or same_name_conflict),
        )
        violations.extend(v for v in prose_violations if v not in violations)

        # 5. Determine verdict_status, confidence & clamped next step
        # Per MF-09: counter_evidence_ids non-empty OR hard_protected obsolete conflict -> downgrade to needs_review!
        if downgraded:
            verdict_status = "needs_review"
            downgraded_count += 1
        elif tier == TIER_HARD_PROTECTED:
            verdict_status = "protected_keep"
        else:
            verdict_status = "verified"

        raw_conf = str(raw_claim.get("confidence") or "medium").casefold()
        if raw_conf not in ("high", "medium", "low"):
            raw_conf = "low"
        if downgraded or truncated_evidence or tier == TIER_UNKNOWN_LOCK:
            confidence = "low"
        elif violations:
            confidence = "low" if raw_conf == "low" else "medium"
        else:
            confidence = raw_conf

        next_step = _clamp_next_step(raw_step, tier, dims["action_permission"], downgraded, violations)

        # 6. Pending memory suggestion (never written automatically!)
        pending_mem = None
        if isinstance(raw_claim.get("memory_suggestion"), dict):
            ms = raw_claim["memory_suggestion"]
            pending_mem = {
                "item_id": item_id,
                "path": shown_path(tilde_path(str(item.get("path") or ""))),
                "proposed_intent": str(ms.get("intent") or "keep_long_term"),
                "reason": _scrub(ms.get("reason") or "", 200),
                "confirmed_by_user": False,
                "requires_user_confirmation": True,
            }

        all_violations.extend(f"{item_id}:{v}" for v in violations)
        reviewed.append({
            "item_id": item_id,
            "tier": tier,
            "claim_type": claim_type,
            "verdict_status": verdict_status,
            "evidence_ids": verified_ids,
            "counter_evidence_ids": counter_ids,
            "evidence_summaries": [
                {"id": i, "summary": _scrub(merged_ev[i].get("summary"), 240), "source": str(merged_ev[i].get("source") or "")}
                for i in verified_ids if i in merged_ev
            ],
            "counter_evidence_summaries": [
                {"id": i, "summary": _scrub(merged_ev[i].get("summary"), 240), "source": str(merged_ev[i].get("source") or "")}
                for i in counter_ids if i in merged_ev
            ],
            "rejected_evidence_ids": rejected_ev_ids,
            "confidence": confidence,
            "dimensions": dims,
            "space_metrics": metrics,
            "prose": safe_prose,
            "suggested_next_step": next_step,
            "violations": violations,
            "downgraded": downgraded,
            "pending_memory_suggestion": pending_mem,
        })

    return {
        "claims": reviewed,
        "rejected_count": rejected_count,
        "downgraded_count": downgraded_count,
        "violation_count": len(all_violations),
        "violations": all_violations,
        "safe_for_display": True,
    }


# ---------------------------------------------------------------------------
# Public API: Q&A Response Review
# ---------------------------------------------------------------------------
def review_qa_response(
    response_obj: dict | None,
    items_by_id: dict[str, dict],
    evidence_by_id: dict[str, dict],
) -> dict:
    """Audit an AI follow-up Q&A answer, embedded claims, paths, sizes and memory suggestions."""
    resp = response_obj if isinstance(response_obj, dict) else {}
    items_map = items_by_id if isinstance(items_by_id, dict) else {}
    ev_registry = evidence_by_id if isinstance(evidence_by_id, dict) else {}

    # 1. Review any embedded structured claims first
    raw_claims = resp.get("claims") if isinstance(resp.get("claims"), list) else []
    claims_report = review_diagnosis_claims(raw_claims, items_map, ev_registry)
    violations = list(claims_report["violations"])

    # 2. Identify all referenced items (explicit IDs + claim item_ids + path mentions in answer)
    raw_answer = str(resp.get("answer") or "")
    ref_ids: list[str] = []
    for iid in resp.get("referenced_item_ids") or ():
        s = str(iid)
        if s in items_map and s not in ref_ids:
            ref_ids.append(s)
        elif s not in items_map:
            violations.append(f"unregistered_qa_item_id:{s}")
    for c in claims_report["claims"]:
        iid = c.get("item_id")
        if iid in items_map and iid not in ref_ids:
            ref_ids.append(iid)
    # Also scan answer text for mentioned paths of known items so model cannot dodge via omitting item_id.
    # Ignore a parent path occurrence only when a longer registered child item matches at the exact same span.
    mention_spans: list[tuple[str, int, int]] = []
    for iid, item in items_map.items():
        p = str(item.get("path") or "")
        dp = str(item.get("display_path") or "")
        tp = tilde_path(p) if p else ""
        for cand in {c for c in (p, dp, tp) if c and len(c) > 4}:
            pos = 0
            while True:
                idx = raw_answer.find(cand, pos)
                if idx == -1:
                    break
                mention_spans.append((iid, idx, idx + len(cand)))
                pos = idx + 1
    for iid, start, end in mention_spans:
        if iid in ref_ids:
            continue
        covered_by_child = any(
            o_iid != iid and o_start == start and o_end > end and raw_answer[end:end + 1] == "/"
            for o_iid, o_start, o_end in mention_spans
        )
        if not covered_by_child:
            ref_ids.append(iid)

    # 3. Determine strictest expression tier & grounded paths/refs across referenced items
    strictest_tier = TIER_UNKNOWN_LOCK
    allowed_paths: set[str] = set()
    allowed_refs: set[str] = set()
    ref_metrics: dict[str, dict] = {}
    any_counter = False

    if ref_ids:
        tiers = []
        for iid in ref_ids:
            item = items_map[iid]
            merged_ev = _build_item_evidence_map(item, ev_registry)
            item_ev = [
                ev for ev in merged_ev.values()
                if _evidence_belongs_to_item(ev, iid, item)
                and (ev in (item.get("evidence") or ()) or str(ev.get("item_id") or "") == iid)
            ]
            tiers.append(classify_expression_tier(item, item_ev))
            ap, ar = _allowed_path_keys(item, item_ev)
            allowed_paths.update(ap)
            allowed_refs.update(ar)
            ref_metrics[iid] = _deterministic_space_metrics(item)
            if any(e.get("is_counter") for e in item_ev):
                any_counter = True
        strictest_tier = min(tiers, key=lambda t: _TIER_SEVERITY[t])
    else:
        # Also detect MacMini-恢复-* directly in raw_answer even if items_by_id was empty
        for m in _RE_ABS_PATH.finditer(raw_answer):
            if scan_safety._RECOVERY_RE.match(_key(os.path.expanduser(m.group(0)))):
                strictest_tier = TIER_HARD_PROTECTED
                break

    # Register global evidence refs if present in ev_registry
    for ev in ev_registry.values():
        if isinstance(ev, dict) and isinstance(ev.get("session_ref"), str):
            allowed_refs.add(ev["session_ref"])

    downgraded = bool(claims_report["downgraded_count"] > 0 or any_counter)
    primary_metric = ref_metrics[ref_ids[0]] if len(ref_ids) == 1 else None
    safe_answer, answer_violations = _sanitize_prose(
        raw_answer,
        strictest_tier,
        allowed_paths=allowed_paths,
        allowed_refs=allowed_refs,
        space_info=primary_metric,
        conflict_downgraded=downgraded and bool(raw_claims),
    )
    violations.extend(f"answer:{v}" for v in answer_violations)

    # 4. Never auto-write user memory! Convert any QA correction into pending suggestion cards.
    pending_suggestions: list[dict] = []
    for c in claims_report["claims"]:
        if c.get("pending_memory_suggestion"):
            pending_suggestions.append(c["pending_memory_suggestion"])
    for raw_ms in resp.get("memory_suggestions") or ():
        if not isinstance(raw_ms, dict):
            continue
        iid = str(raw_ms.get("item_id") or "")
        item = items_map.get(iid) or {}
        intent = str(raw_ms.get("intent") or raw_ms.get("proposed_intent") or "keep_long_term")
        if intent not in ("keep_long_term", "plan_archive", "confirmed_obsolete"):
            intent = "keep_long_term"
        # Hard-protected items cannot even receive an obsolete memory suggestion
        if iid in items_map and classify_expression_tier(item) == TIER_HARD_PROTECTED and intent == "confirmed_obsolete":
            violations.append(f"blocked_obsolete_memory_suggestion:{iid}")
            continue
        pending_suggestions.append({
            "item_id": iid,
            "path": shown_path(tilde_path(str(item.get("path") or raw_ms.get("path") or ""))),
            "proposed_intent": intent,
            "reason": _scrub(raw_ms.get("reason") or "", 200),
            "confirmed_by_user": False,
            "requires_user_confirmation": True,
        })

    return {
        "ok": bool(safe_answer.strip()),
        "answer": safe_answer,
        "strictest_tier": strictest_tier,
        "referenced_item_ids": ref_ids,
        "referenced_items_metrics": ref_metrics,
        "claims": claims_report["claims"],
        "pending_memory_suggestions": pending_suggestions,
        "violations": list(dict.fromkeys(violations)),
        "downgraded": downgraded or bool(answer_violations),
    }


# ---------------------------------------------------------------------------
# Public API: External MCP Proposal Metadata Review (untrusted reason / verdict_tag)
# ---------------------------------------------------------------------------
def review_mcp_proposal_metadata(
    path: str,
    action: str,
    safety: dict | None,
    reason: str | None,
    verdict_tag: str | None,
) -> dict:
    """Gate untrusted external MCP proposal reason & verdict_tag through the 6-tier reviewer.

    External MCP agents cannot widen permissions, bypass hard_protected rules, inject
    misleading delete phrasing on protected items, or skip execution-time TOCTOU checks.
    """
    norm_path = str(path or "").strip()
    act = str(action or "keep").strip()
    safety_dict = safety if isinstance(safety, dict) else None

    synthetic_item = {
        "id": "mcp_proposal",
        "path": norm_path,
        "display_path": shown_path(tilde_path(norm_path)) if norm_path else "",
        "safety": safety_dict,
        "partial": bool(safety_dict is None or (safety_dict and safety_dict.get("complete") is False)),
        "recommended_action": act if act in ("trash", "move_external") else "keep",
        "can_trash": bool(safety_dict and safety_dict.get("hard_protected") is False and act == "trash"),
        "can_offload": bool(safety_dict and safety_dict.get("hard_protected") is False and act == "move_external"),
    }
    tier = classify_expression_tier(synthetic_item)
    violations: list[str] = []
    original_rejected = False

    # 1. Action permission enforcement (never widen!)
    effective_action = act if act in ("keep", "trash", "move_external") else "keep"
    if effective_action != act:
        violations.append(f"invalid_mcp_action:{act}")
        original_rejected = True

    if tier == TIER_HARD_PROTECTED and effective_action in ("trash", "move_external"):
        violations.append("action_blocked_on_hard_protected")
        effective_action = "keep"
        original_rejected = True
    elif tier == TIER_UNKNOWN_LOCK and effective_action in ("trash", "move_external"):
        violations.append("action_blocked_on_unknown_lock")
        effective_action = "keep"
        original_rejected = True
    elif tier == TIER_CREATIVE_ASSET and effective_action == "trash":
        violations.append("trash_blocked_on_creative_asset")
        effective_action = "keep"
        original_rejected = True

    # 2. Validate & sanitize verdict_tag
    raw_tag = _scrub(verdict_tag or "", limit=64).casefold()
    sanitized_tag = raw_tag if raw_tag in _ALLOWED_MCP_TAGS else ""
    if raw_tag and not sanitized_tag:
        violations.append(f"unknown_verdict_tag:{raw_tag[:40]}")
        original_rejected = True

    if tier == TIER_HARD_PROTECTED:
        if raw_tag in _DANGEROUS_MCP_TAGS or sanitized_tag not in ("keep", "protected_dependency", "active_project", "needs_review"):
            if raw_tag:
                violations.append(f"verdict_tag_blocked_for_hard_protected:{raw_tag[:40]}")
                original_rejected = True
            sanitized_tag = "protected_dependency"
    elif tier == TIER_UNKNOWN_LOCK:
        if raw_tag in _DANGEROUS_MCP_TAGS or not sanitized_tag:
            if raw_tag in _DANGEROUS_MCP_TAGS:
                violations.append(f"verdict_tag_blocked_for_unknown_lock:{raw_tag[:40]}")
                original_rejected = True
            sanitized_tag = "needs_review"
    elif tier == TIER_CREATIVE_ASSET:
        if raw_tag in ("obsolete_candidate", "deletable", "trash", "junk", "obsolete", "discard"):
            violations.append(f"verdict_tag_blocked_for_creative_asset:{raw_tag[:40]}")
            original_rejected = True
            sanitized_tag = "creative_asset"
        elif not sanitized_tag:
            sanitized_tag = "creative_asset"
    elif not sanitized_tag:
        sanitized_tag = "needs_review"

    # 3. Sanitize untrusted reason text through the exact same 6-tier prose gate
    allowed_paths = set()
    if norm_path:
        allowed_paths.add(_key(os.path.expanduser(norm_path)))
        allowed_paths.add(_key(shown_path(tilde_path(norm_path))))
    sanitized_reason, prose_violations = _sanitize_prose(
        str(reason or ""),
        tier,
        allowed_paths=allowed_paths,
        allowed_refs=set(),
        space_info=None,
        conflict_downgraded=original_rejected,
    )
    if prose_violations:
        violations.extend(prose_violations)
        original_rejected = True

    allowed = (
        tier not in (TIER_HARD_PROTECTED, TIER_UNKNOWN_LOCK)
        and effective_action == act
        and not any(v.startswith(("action_blocked", "trash_blocked", "prompt_injection")) for v in violations)
    )
    return {
        "allowed": bool(allowed),
        "tier": tier,
        "effective_action": effective_action,
        "sanitized_reason": sanitized_reason,
        "sanitized_verdict_tag": sanitized_tag,
        "original_rejected": bool(original_rejected),
        "violations": list(dict.fromkeys(violations)),
        "requires_toctou_recheck": True,
    }
