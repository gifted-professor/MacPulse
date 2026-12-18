"""Controlled stateless-inference adapters & shared RequestBudget for MacPulse v5 (MF-05, MF-12).

Each adapter encapsulates its own binary discovery (safe for minimal macOS GUI PATH),
command-line protocol, isolated working directory, bounded streaming I/O (4 MiB hard cap),
response validation and honest isolation/persistence metadata — never claiming unproven
zero-pollution across external agent CLIs.

Error taxonomy (explicit, never turning empty or malformed replies into success):
  - empty_response
  - invalid_json
  - model_mismatch
  - timeout
  - quota_exceeded
  - unavailable
"""
from __future__ import annotations

import sys
sys.dont_write_bytecode = True

from dataclasses import dataclass, field
import http.client
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
from typing import Any
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_GATEWAY_URL = os.environ.get("MACPULSE_GEMINI_URL", "http://127.0.0.1:18860")
MAX_OUTPUT_BYTES = 4 * 1024 * 1024  # 4 MiB hard streaming cap
MAX_INPUT_BYTES = 512 * 1024        # 512 KiB prompt cap
STDERR_TAIL_BYTES = 64 * 1024
MIN_CALL_SEC = 1.0

ERROR_KINDS = frozenset({
    "empty_response",
    "invalid_json",
    "model_mismatch",
    "timeout",
    "quota_exceeded",
    "unavailable",
})

# Explicit model effort mapping verified against `agy models` (1.5.32).
AGY_MODEL_PROFILES: dict[str, dict[str, Any]] = {
    "gemini-4-hydrogen": {
        "gateway_id": "gemini-4-hydrogen",
        "effort_ids": {
            "low": "gemini-4-hydrogen-low",
            "medium": "gemini-4-hydrogen-medium",
            "high": "gemini-4-hydrogen-high",
        },
        "display": "Gemini 4 Hydrogen",
    },
    "gemini-4-neon": {
        "gateway_id": "gemini-4-neon",
        "effort_ids": {
            "low": "gemini-4-neon-low",
            "medium": "gemini-4-neon-medium",
            "high": "gemini-4-neon-high",
        },
        "display": "Gemini 4 Neon",
    },
    "gemini-4-carbon": {
        "gateway_id": "gemini-4-carbon",
        "effort_ids": {
            "low": "gemini-4-carbon-low",
            "medium": "gemini-4-carbon-medium",
            "high": "gemini-4-carbon-high",
        },
        "display": "Gemini 4 Carbon",
    },
}

AGY_READ_ONLY_SETTINGS = json.dumps({
    "permissions": {
        "deny": [
            "command(*)",
            "unsandboxed(*)",
            "write_file(*)",
            "read_file(*)",
            "mcp(*)",
            "read_url(*)",
            "execute_url(*)",
        ]
    }
}, separators=(",", ":"))

_EFFORT_SUFFIX_RE = re.compile(r"-(?:low|medium|high|xhigh|max)$")
_MODEL_VARIANT_RE = re.compile(r"-(?:low|medium|high|xhigh|max|latest|preview|exp|\d[\w.]*)(?:-[\w.]+)*")
_QUOTA_RE = re.compile(
    r"RESOURCE_EXHAUSTED|quota|out of credits|rate[_ ]limit|credits? (?:is |are )?(?:exhausted|depleted)|spend cap",
    re.I,
)
_TIMEOUT_RE = re.compile(r"timed out|timeout|DEADLINE_EXCEEDED|print_timeout", re.I)

_CHILD_LOCK = threading.Lock()
_ACTIVE_PGIDS: set[int] = set()


# ---------------------------------------------------------------------------
# Model normalization & JSON extraction helpers
# ---------------------------------------------------------------------------
def bare_model_id(name: Any) -> str:
    """Strip agy/ and models/ prefixes to obtain a bare model ID for gateway requests."""
    s = str(name or "").strip()
    while True:
        if s.startswith("agy/"):
            s = s[4:]
        elif s.startswith("models/"):
            s = s[7:]
        else:
            break
    return s


def map_agy_cli_model(model: str, effort: str = "medium") -> str | None:
    """Resolve an explicit effort-mapped CLI model ID for `agy`."""
    clean = bare_model_id(model)
    if not clean or clean.startswith("-") or any(c.isspace() for c in clean):
        return None
    base = _EFFORT_SUFFIX_RE.sub("", clean)
    eff = effort if effort in ("low", "medium", "high") else "medium"
    profile = AGY_MODEL_PROFILES.get(base)
    if profile:
        # Preserve an explicitly suffixed effort ID if caller already chose one
        if clean != base:
            return clean
        return profile["effort_ids"][eff]
    return clean


def model_matches(returned: Any, requested: str) -> bool:
    """Verify returned model matches requested model or an effort/date variant of it."""
    used, req = bare_model_id(returned), bare_model_id(requested)
    if not used or not req:
        return False
    req_base = _EFFORT_SUFFIX_RE.sub("", req)
    used_base = _EFFORT_SUFFIX_RE.sub("", used)
    return (
        used == req
        or used == req_base
        or used_base == req_base
        or (used.startswith(req_base) and _MODEL_VARIANT_RE.fullmatch(used[len(req_base):]) is not None)
    )


def extract_json_object(raw_text: str) -> dict[str, Any] | None:
    text = (raw_text or "").strip()
    if not text:
        return None
    fence = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, flags=re.S)
    if fence:
        text = fence.group(1).strip()
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except (ValueError, RecursionError):
        pass
    start = text.find("{")
    end = text.rfind("}")
    if start != -1 and end > start:
        try:
            obj = json.loads(text[start:end + 1])
            return obj if isinstance(obj, dict) else None
        except (ValueError, RecursionError):
            return None
    return None


def find_gui_binary(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
    """Locate a CLI binary even under macOS GUI's stripped default PATH."""
    home = str(Path.home())
    candidates = [
        *extra_paths,
        shutil.which(name),
        f"/opt/homebrew/bin/{name}",
        f"/usr/local/bin/{name}",
        f"{home}/.local/bin/{name}",
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


# ---------------------------------------------------------------------------
# Bounded Streaming Subprocess Runner (4 MiB hard cap, single absolute deadline)
# ---------------------------------------------------------------------------
class OutputLimitExceeded(subprocess.SubprocessError):
    """Raised immediately when child stdout crosses max_output_bytes without unbounded buffering."""


def _stop_process_group(proc: subprocess.Popen) -> None:
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        try:
            if stream is not None and not stream.closed:
                stream.close()
        except OSError:
            pass
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except OSError:
            pass
        try:
            proc.wait(timeout=1.5)
            return
        except subprocess.TimeoutExpired:
            pass
    try:
        proc.kill()
        proc.wait(timeout=1.0)
    except (OSError, subprocess.TimeoutExpired):
        pass


def run_bounded_subprocess(
    args: list[str],
    *,
    input_bytes: bytes = b"",
    deadline: float,
    max_output_bytes: int = MAX_OUTPUT_BYTES,
    cwd: str | None = None,
    env: dict[str, str] | None = None,
) -> tuple[int, bytes, bytes]:
    """Run a child process in its own session with streaming stdout cap & single monotonic deadline.

    Never buffers more than max_output_bytes of stdout; immediately terminates the entire
    process group when the cap or deadline is exceeded.
    """
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise subprocess.TimeoutExpired(args, 0.0)

    child_env = {**(os.environ if env is None else env), "PYTHONDONTWRITEBYTECODE": "1"}
    proc = subprocess.Popen(
        args,
        stdin=subprocess.PIPE if input_bytes is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=cwd,
        env=child_env,
        start_new_session=True,
    )
    with _CHILD_LOCK:
        _ACTIVE_PGIDS.add(proc.pid)

    out = bytearray()
    err = bytearray()
    sent = 0
    view = memoryview(input_bytes or b"")
    finished = False
    try:
        with selectors.DefaultSelector() as sel:
            if proc.stdin is not None:
                if len(view) == 0:
                    proc.stdin.close()
                else:
                    os.set_blocking(proc.stdin.fileno(), False)
                    sel.register(proc.stdin, selectors.EVENT_WRITE)
            assert proc.stdout is not None and proc.stderr is not None
            sel.register(proc.stdout, selectors.EVENT_READ)
            sel.register(proc.stderr, selectors.EVENT_READ)

            while sel.get_map():
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise subprocess.TimeoutExpired(args, max(0.0, remaining))
                for key, _ in sel.select(rem):
                    stream = key.fileobj
                    if stream is proc.stdin:
                        try:
                            sent += os.write(key.fd, view[sent:sent + 65536])
                        except BlockingIOError:
                            continue
                        except OSError:
                            sent = len(view)
                        if sent >= len(view):
                            sel.unregister(stream)
                            stream.close()
                        continue
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        sel.unregister(stream)
                    elif stream is proc.stderr:
                        err += chunk
                        if len(err) > STDERR_TAIL_BYTES:
                            del err[:-STDERR_TAIL_BYTES]
                    else:
                        if len(out) + len(chunk) > max_output_bytes:
                            raise OutputLimitExceeded(f"stdout exceeded {max_output_bytes} bytes")
                        out += chunk
        rem = max(0.01, deadline - time.monotonic())
        proc.wait(timeout=rem)
        finished = True
        return proc.returncode, bytes(out), bytes(err)
    finally:
        with _CHILD_LOCK:
            _ACTIVE_PGIDS.discard(proc.pid)
        if not finished or proc.poll() is None:
            _stop_process_group(proc)
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            try:
                if stream is not None and not stream.closed:
                    stream.close()
            except OSError:
                pass


# ---------------------------------------------------------------------------
# RequestBudget (MF-05: single absolute deadline, call cap, no blind cross-provider retry)
# ---------------------------------------------------------------------------
class RequestBudget:
    """Shared wall-clock, call-count and cross-provider retry budget for one analysis flow."""

    def __init__(
        self,
        deadline: float | None = None,
        max_calls: int = 2,
        allow_cross_provider_retry: bool = False,
        *,
        timeout_sec: float | None = None,
        max_input_bytes: int = MAX_INPUT_BYTES,
        max_output_bytes: int = MAX_OUTPUT_BYTES,
        min_call_sec: float = MIN_CALL_SEC,
    ):
        if deadline is None:
            span = 45.0 if timeout_sec is None else max(0.0, float(timeout_sec))
            deadline = time.monotonic() + span
        self.deadline = float(deadline)
        self.max_calls = max(0, int(max_calls))
        self.allow_cross_provider_retry = bool(allow_cross_provider_retry)
        self.max_input_bytes = max(1024, int(max_input_bytes))
        self.max_output_bytes = max(4096, int(max_output_bytes))
        self.min_call_sec = max(0.05, float(min_call_sec))

        self.calls_made: int = 0
        self.providers_attempted: list[str] = []
        self.quota_uncertain: bool = False
        self.quota_exhausted: bool = False
        self.history: list[dict[str, Any]] = []

    def remaining_sec(self) -> float:
        return max(0.0, self.deadline - time.monotonic())

    def can_call(self, provider: str) -> tuple[bool, str, str]:
        """Return (allowed, error_kind, detail_reason)."""
        if self.quota_exhausted:
            return False, "quota_exceeded", "budget_quota_exhausted"
        if self.calls_made >= self.max_calls:
            return False, "timeout", "max_calls_exceeded"
        if self.remaining_sec() < self.min_call_sec:
            return False, "timeout", "deadline_exhausted"

        if self.providers_attempted:
            prev_providers = set(self.providers_attempted)
            is_cross_provider = provider not in prev_providers
            if self.quota_uncertain:
                # MF-05 hard rule: NEVER blindly retry across providers when previous
                # request's quota/side-effect status is unknown!
                if is_cross_provider:
                    return False, "unavailable", "quota_uncertain_cross_provider_blocked"
                return False, "unavailable", "quota_uncertain_retry_blocked"
            if is_cross_provider and not self.allow_cross_provider_retry:
                return False, "unavailable", "cross_provider_retry_disabled"
        return True, "", ""

    def record_attempt(
        self,
        *,
        adapter: str,
        provider: str,
        model: str,
        ok: bool,
        error_kind: str,
        reason: str,
        quota_uncertain: bool,
        elapsed_ms: int,
        input_bytes: int,
        output_bytes: int,
    ) -> None:
        self.calls_made += 1
        self.providers_attempted.append(provider)
        if quota_uncertain:
            self.quota_uncertain = True
        if error_kind == "quota_exceeded":
            self.quota_exhausted = True
        self.history.append({
            "adapter": adapter,
            "provider": provider,
            "model": model,
            "ok": bool(ok),
            "error_kind": error_kind,
            "reason": reason,
            "quota_uncertain": bool(quota_uncertain),
            "elapsed_ms": int(elapsed_ms),
            "input_bytes": int(input_bytes),
            "output_bytes": int(output_bytes),
        })


# ---------------------------------------------------------------------------
# Adapter Result & Base Class
# ---------------------------------------------------------------------------
@dataclass
class AdapterResult:
    ok: bool
    text: str | None
    parsed_json: dict[str, Any] | None
    adapter: str
    provider: str
    model_requested: str
    model_used: str | None
    model_confirmed: bool
    error_kind: str = ""
    reason: str = ""
    quota_uncertain: bool = False
    elapsed_ms: int = 0
    input_bytes: int = 0
    output_bytes: int = 0
    isolation: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "ok": self.ok,
            "text": self.text,
            "parsed_json": self.parsed_json,
            "adapter": self.adapter,
            "provider": self.provider,
            "model_requested": self.model_requested,
            "model_used": self.model_used,
            "model_confirmed": self.model_confirmed,
            "error_kind": self.error_kind,
            "reason": self.reason,
            "quota_uncertain": self.quota_uncertain,
            "elapsed_ms": self.elapsed_ms,
            "input_bytes": self.input_bytes,
            "output_bytes": self.output_bytes,
            "isolation": dict(self.isolation),
        }


class BaseLLMAdapter:
    """Base contract for controlled stateless-inference adapters."""

    adapter_id: str = "base"
    provider: str = "unknown"
    default_enabled: bool = False
    requires_opt_in: bool = True

    def isolation_info(self) -> dict[str, Any]:
        raise NotImplementedError

    def is_available(self) -> bool:
        return False

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        raise NotImplementedError

    def _fail(
        self,
        *,
        model: str,
        error_kind: str,
        reason: str,
        quota_uncertain: bool = False,
        elapsed_ms: int = 0,
        input_bytes: int = 0,
        output_bytes: int = 0,
    ) -> AdapterResult:
        kind = error_kind if error_kind in ERROR_KINDS else "unavailable"
        return AdapterResult(
            ok=False,
            text=None,
            parsed_json=None,
            adapter=self.adapter_id,
            provider=self.provider,
            model_requested=model,
            model_used=None,
            model_confirmed=False,
            error_kind=kind,
            reason=reason,
            quota_uncertain=quota_uncertain,
            elapsed_ms=elapsed_ms,
            input_bytes=input_bytes,
            output_bytes=output_bytes,
            isolation=self.isolation_info(),
        )

    def _finalize_text(
        self,
        text: str | None,
        *,
        model_requested: str,
        model_returned: str | None,
        want_json: bool,
        elapsed_ms: int,
        input_bytes: int,
        output_bytes: int,
    ) -> AdapterResult:
        if not isinstance(text, str) or not text.strip():
            return self._fail(
                model=model_requested,
                error_kind="empty_response",
                reason="empty_response",
                quota_uncertain=True,
                elapsed_ms=elapsed_ms,
                input_bytes=input_bytes,
                output_bytes=output_bytes,
            )
        returned = model_returned.strip() if isinstance(model_returned, str) and model_returned.strip() else None
        if returned and model_requested and not model_matches(returned, model_requested):
            return self._fail(
                model=model_requested,
                error_kind="model_mismatch",
                reason=f"model_mismatch:{returned}",
                quota_uncertain=True,
                elapsed_ms=elapsed_ms,
                input_bytes=input_bytes,
                output_bytes=output_bytes,
            )
        parsed = None
        if want_json:
            parsed = extract_json_object(text)
            if parsed is None:
                return self._fail(
                    model=model_requested,
                    error_kind="invalid_json",
                    reason="invalid_json",
                    quota_uncertain=True,
                    elapsed_ms=elapsed_ms,
                    input_bytes=input_bytes,
                    output_bytes=output_bytes,
                )
        return AdapterResult(
            ok=True,
            text=text,
            parsed_json=parsed,
            adapter=self.adapter_id,
            provider=self.provider,
            model_requested=model_requested,
            model_used=returned,
            model_confirmed=bool(returned),
            error_kind="",
            reason="",
            quota_uncertain=False,
            elapsed_ms=elapsed_ms,
            input_bytes=input_bytes,
            output_bytes=output_bytes,
            isolation=self.isolation_info(),
        )


# ---------------------------------------------------------------------------
# 1. GatewayAdapter (127.0.0.1:18860/v1/chat/completions, bare model IDs)
# ---------------------------------------------------------------------------
class GatewayAdapter(BaseLLMAdapter):
    adapter_id = "gateway"
    provider = "local_gateway"
    default_enabled = True
    requires_opt_in = False

    def __init__(self, base_url: str = DEFAULT_GATEWAY_URL, *, preflight: bool = True):
        self.base_url = base_url.rstrip("/")
        self.preflight = bool(preflight)

    def isolation_info(self) -> dict[str, Any]:
        return {
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "default_enabled": self.default_enabled,
            "requires_opt_in": self.requires_opt_in,
            "network_access": True,
            "zero_cost": False,
            "tools_disabled": True,
            "claims_zero_pollution": False,
            "persistence_scope": (
                "Stateless OpenAI-compatible HTTP call to local gateway using bare model IDs; "
                "upstream provider data retention and gateway access logs remain outside MacPulse control."
            ),
        }

    def is_available(self) -> bool:
        try:
            ep = urllib.parse.urlsplit(f"{self.base_url}/v1/chat/completions")
            if ep.scheme not in ("http", "https") or not ep.hostname:
                return False
            port = ep.port or (443 if ep.scheme == "https" else 80)
            with socket.create_connection((ep.hostname, port), timeout=0.15):
                return True
        except (OSError, ValueError):
            return False

    def _read_body_bounded(self, resp, deadline: float, limit: int) -> bytes | None:
        sock = getattr(getattr(getattr(resp, "fp", None), "raw", None), "_sock", None)
        body = bytearray()
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("gateway deadline")
            if isinstance(sock, socket.socket) and sock.fileno() >= 0:
                sock.settimeout(rem)
            chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
            if not chunk:
                missing = getattr(resp, "length", None)
                if isinstance(missing, int) and missing > 0:
                    raise http.client.IncompleteRead(bytes(body[:64]))
                return bytes(body)
            body += chunk
            if len(body) > limit:
                return None

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "gemini-4-hydrogen",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        b = budget or RequestBudget(timeout_sec=45.0, max_calls=1)
        bare = bare_model_id(model) or "gemini-4-hydrogen"
        messages = []
        if system:
            messages.append({"role": "system", "content": system})
        messages.append({"role": "user", "content": prompt})
        payload: dict[str, Any] = {
            "model": bare,
            "messages": messages,
            "temperature": 0.1,
        }
        if want_json:
            payload["response_format"] = {"type": "json_object"}
        body_bytes = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        if len(body_bytes) > b.max_input_bytes:
            return self._fail(model=bare, error_kind="unavailable", reason="input_too_large",
                              quota_uncertain=False, input_bytes=len(body_bytes))

        allowed, err_kind, err_reason = b.can_call(self.provider)
        if not allowed:
            return self._fail(model=bare, error_kind=err_kind, reason=err_reason,
                              quota_uncertain=False, input_bytes=len(body_bytes))

        url = f"{self.base_url}/v1/chat/completions"
        ep = urllib.parse.urlsplit(url)
        if ep.scheme not in ("http", "https") or not ep.hostname:
            res = self._fail(model=bare, error_kind="unavailable", reason="invalid_gateway_url",
                             quota_uncertain=False, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=0, input_bytes=len(body_bytes), output_bytes=0)
            return res

        t0 = time.monotonic()
        if self.preflight:
            try:
                port = ep.port or (443 if ep.scheme == "https" else 80)
                with socket.create_connection((ep.hostname, port), timeout=min(0.15, max(0.01, b.remaining_sec()))):
                    pass
            except (OSError, ValueError):
                res = self._fail(model=bare, error_kind="unavailable", reason="gateway_unavailable",
                                 quota_uncertain=False, elapsed_ms=int((time.monotonic() - t0) * 1000),
                                 input_bytes=len(body_bytes))
                b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                                 error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                                 elapsed_ms=res.elapsed_ms, input_bytes=len(body_bytes), output_bytes=0)
                return res

        req = urllib.request.Request(
            url, data=body_bytes, headers={"Content-Type": "application/json"}, method="POST"
        )
        raw_resp: bytes | None = None
        try:
            rem = b.remaining_sec()
            if rem <= 0:
                raise TimeoutError("deadline")
            if ep.hostname in ("127.0.0.1", "::1", "localhost"):
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                ctx_resp = opener.open(req, timeout=rem)
            else:
                ctx_resp = urllib.request.urlopen(req, timeout=rem)
            with ctx_resp as resp:
                raw_resp = self._read_body_bounded(resp, b.deadline, b.max_output_bytes)
        except urllib.error.HTTPError as e:
            elapsed = int((time.monotonic() - t0) * 1000)
            try:
                detail = e.read(65536).decode("utf-8", errors="replace")
            except (OSError, http.client.HTTPException, ValueError):
                detail = ""
            finally:
                e.close()
            if "agy_capacity_exceeded" in detail:
                res = self._fail(model=bare, error_kind="unavailable", reason="gateway_busy",
                                 quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            elif e.code in (402, 429) or _QUOTA_RE.search(detail):
                res = self._fail(model=bare, error_kind="quota_exceeded", reason=f"http_{e.code}_quota",
                                 quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            elif e.code in (408, 504) or _TIMEOUT_RE.search(detail):
                res = self._fail(model=bare, error_kind="timeout", reason=f"http_{e.code}_timeout",
                                 quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            else:
                res = self._fail(model=bare, error_kind="unavailable", reason=f"http_{e.code}",
                                 quota_uncertain=(e.code >= 500), elapsed_ms=elapsed, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=0)
            return res
        except urllib.error.URLError:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=bare, error_kind="unavailable", reason="gateway_unavailable",
                             quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=0)
            return res
        except (socket.timeout, TimeoutError):
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=bare, error_kind="timeout", reason="gateway_timeout",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=0)
            return res
        except (http.client.HTTPException, OSError):
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=bare, error_kind="unavailable", reason="gateway_result_unknown",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=0)
            return res

        elapsed = int((time.monotonic() - t0) * 1000)
        if raw_resp is None:
            res = self._fail(model=bare, error_kind="unavailable", reason="response_too_large",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(body_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=0)
            return res

        try:
            doc = json.loads(raw_resp.decode("utf-8", errors="replace"))
            if not isinstance(doc, dict):
                raise ValueError("not dict")
            choices = doc.get("choices") or []
            content = choices[0].get("message", {}).get("content") if choices else None
            returned_model = doc.get("model")
        except (ValueError, AttributeError, TypeError, IndexError, KeyError, RecursionError):
            res = self._fail(model=bare, error_kind="invalid_json", reason="gateway_invalid_envelope",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(body_bytes),
                             output_bytes=len(raw_resp))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=len(raw_resp))
            return res

        res = self._finalize_text(
            content, model_requested=bare, model_returned=returned_model,
            want_json=want_json, elapsed_ms=elapsed,
            input_bytes=len(body_bytes), output_bytes=len(raw_resp),
        )
        b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=bare, ok=res.ok,
                         error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                         elapsed_ms=elapsed, input_bytes=len(body_bytes), output_bytes=len(raw_resp))
        return res


# ---------------------------------------------------------------------------
# 2. AgyAdapter (agy CLI with verified GUI PATH lookup & effort model mapping)
# ---------------------------------------------------------------------------
class AgyAdapter(BaseLLMAdapter):
    adapter_id = "agy"
    provider = "antigravity"
    default_enabled = True
    requires_opt_in = False

    def __init__(self, *, binary_path: str | None = None, use_print_flag: bool = False):
        self._binary_override = binary_path
        # On agy 1.5.32, piped stdin enters non-interactive print mode without exposing
        # sensitive prompts in `ps` argv; use_print_flag=True explicitly passes `-p <prompt>`.
        self.use_print_flag = bool(use_print_flag)

    def binary(self) -> str | None:
        if self._binary_override:
            return self._binary_override if os.path.isfile(self._binary_override) and os.access(self._binary_override, os.X_OK) else None
        return find_gui_binary("agy")

    def is_available(self) -> bool:
        return self.binary() is not None

    def isolation_info(self) -> dict[str, Any]:
        return {
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "default_enabled": self.default_enabled,
            "requires_opt_in": self.requires_opt_in,
            "network_access": True,
            "zero_cost": False,
            "tools_disabled": True,
            "claims_zero_pollution": False,
            "isolated_cwd": True,
            "print_mode": "flag(-p)" if self.use_print_flag else "stdin_pipe",
            "persistence_scope": (
                "Runs `agy` inside an isolated TemporaryDirectory with `--output-format json "
                "--disable-slash-commands --mode plan --sandbox` and explicit session deny-all "
                "tool `--settings`. CLI conversation/log retention in ~/.gemini/antigravity is not "
                "guaranteed zero-pollution."
            ),
        }

    def build_command(self, binary: str, cli_model: str, timeout_sec: float, prompt: str = "") -> list[str]:
        cmd = [
            binary,
            "--output-format", "json",
            "--disable-slash-commands",
            "--mode", "plan",
            "--sandbox",
            "--settings", AGY_READ_ONLY_SETTINGS,
            "--model", cli_model,
            "--print-timeout", f"{max(1, int(timeout_sec) - 1)}s",
        ]
        if self.use_print_flag:
            cmd.extend(["-p", prompt])
        return cmd

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "gemini-4-hydrogen",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        b = budget or RequestBudget(timeout_sec=45.0, max_calls=1)
        full_prompt = f"{system}\n\n{prompt}".strip() if system else prompt.strip()
        prompt_bytes = full_prompt.encode("utf-8")
        if not full_prompt:
            return self._fail(model=model, error_kind="empty_response", reason="empty_prompt", quota_uncertain=False)
        if len(prompt_bytes) > b.max_input_bytes:
            return self._fail(model=model, error_kind="unavailable", reason="input_too_large",
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        allowed, err_kind, err_reason = b.can_call(self.provider)
        if not allowed:
            return self._fail(model=model, error_kind=err_kind, reason=err_reason,
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        bin_path = self.binary()
        if not bin_path:
            res = self._fail(model=model, error_kind="unavailable", reason="agy_not_found",
                             quota_uncertain=False, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=0, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        cli_model = map_agy_cli_model(model, effort=effort)
        if not cli_model:
            return self._fail(model=model, error_kind="model_mismatch", reason="invalid_model_id",
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        t0 = time.monotonic()
        rem = b.remaining_sec()
        cmd = self.build_command(bin_path, cli_model, rem, full_prompt if self.use_print_flag else "")
        stdin_payload = b"" if self.use_print_flag else prompt_bytes

        try:
            with tempfile.TemporaryDirectory(prefix="macpulse-agy-") as tmpdir:
                rc, stdout, stderr = run_bounded_subprocess(
                    cmd, input_bytes=stdin_payload, deadline=b.deadline,
                    max_output_bytes=b.max_output_bytes, cwd=tmpdir,
                )
        except subprocess.TimeoutExpired:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=cli_model, error_kind="timeout", reason="agy_timeout",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=cli_model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res
        except OutputLimitExceeded:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=cli_model, error_kind="unavailable", reason="response_too_large",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=cli_model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=b.max_output_bytes)
            return res
        except OSError:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=cli_model, error_kind="unavailable", reason="agy_spawn_failed",
                             quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=cli_model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        elapsed = int((time.monotonic() - t0) * 1000)
        stderr_text = stderr.decode("utf-8", errors="replace")
        try:
            out = json.loads(stdout.decode("utf-8", errors="replace"))
        except (ValueError, RecursionError):
            out = None

        if rc != 0 or not isinstance(out, dict) or out.get("error") or out.get("is_error") or out.get("status") == "ERROR":
            err_blob = f"{stderr_text} {out.get('error', '') if isinstance(out, dict) else ''}"
            if _QUOTA_RE.search(err_blob):
                kind, reason, unc = "quota_exceeded", "agy_quota_exceeded", False
            elif _TIMEOUT_RE.search(err_blob) or (isinstance(out, dict) and out.get("finished_reason") == "print_timeout"):
                kind, reason, unc = "timeout", "agy_timeout", True
            elif not isinstance(out, dict) and rc == 0:
                kind, reason, unc = "invalid_json", "agy_invalid_json", True
            else:
                kind, reason, unc = "unavailable", f"agy_exit_{rc}", True
            res = self._fail(model=cli_model, error_kind=kind, reason=reason, quota_uncertain=unc,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=cli_model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            return res

        content: str | None = None
        for key in ("response", "text", "result"):
            val = out.get(key)
            if isinstance(val, str) and val.strip():
                content = val
                break
            if isinstance(val, (dict, list)) and val:
                content = json.dumps(val, ensure_ascii=False)
                break

        res = self._finalize_text(
            content, model_requested=cli_model, model_returned=out.get("model"),
            want_json=want_json, elapsed_ms=elapsed,
            input_bytes=len(prompt_bytes), output_bytes=len(stdout),
        )
        b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=cli_model, ok=res.ok,
                         error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                         elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
        return res


# ---------------------------------------------------------------------------
# 3. ClaudeAdapter (opt-in, isolated TemporaryDirectory, documented persistence scope)
# ---------------------------------------------------------------------------
class ClaudeAdapter(BaseLLMAdapter):
    adapter_id = "claude"
    provider = "anthropic"
    default_enabled = False
    requires_opt_in = True

    def __init__(self, *, binary_path: str | None = None):
        self._binary_override = binary_path

    def binary(self) -> str | None:
        if self._binary_override:
            return self._binary_override if os.path.isfile(self._binary_override) and os.access(self._binary_override, os.X_OK) else None
        return find_gui_binary("claude")

    def is_available(self) -> bool:
        return self.binary() is not None

    def isolation_info(self) -> dict[str, Any]:
        return {
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "default_enabled": self.default_enabled,
            "requires_opt_in": self.requires_opt_in,
            "network_access": True,
            "zero_cost": False,
            "tools_disabled": True,
            "claims_zero_pollution": False,
            "isolated_cwd": True,
            "persistence_scope": (
                "Opt-in only. Runs `claude -p --output-format json --no-session-persistence "
                "--strict-mcp-config --mcp-config '{\"mcpServers\":{}}' --tools \"\"` in an empty "
                "TemporaryDirectory so repo CLAUDE.md and MCP servers are excluded. Session transcripts "
                "are not persisted, but host CLI auth/settings/telemetry caches under ~/.claude remain "
                "outside MacPulse control (MF-12)."
            ),
        }

    def build_command(self, binary: str, model: str = "") -> list[str]:
        cmd = [
            binary,
            "-p",
            "--output-format", "json",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--mcp-config", '{"mcpServers":{}}',
            "--tools", "",
        ]
        clean = bare_model_id(model)
        if clean and not clean.startswith("-") and not any(c.isspace() for c in clean):
            cmd.extend(["--model", clean])
        return cmd

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        b = budget or RequestBudget(timeout_sec=45.0, max_calls=1)
        full_prompt = f"{system}\n\n{prompt}".strip() if system else prompt.strip()
        prompt_bytes = full_prompt.encode("utf-8")
        if not full_prompt:
            return self._fail(model=model, error_kind="empty_response", reason="empty_prompt", quota_uncertain=False)
        if len(prompt_bytes) > b.max_input_bytes:
            return self._fail(model=model, error_kind="unavailable", reason="input_too_large",
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        allowed, err_kind, err_reason = b.can_call(self.provider)
        if not allowed:
            return self._fail(model=model, error_kind=err_kind, reason=err_reason,
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        bin_path = self.binary()
        if not bin_path:
            res = self._fail(model=model, error_kind="unavailable", reason="claude_not_found",
                             quota_uncertain=False, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=0, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        t0 = time.monotonic()
        cmd = self.build_command(bin_path, model)
        try:
            with tempfile.TemporaryDirectory(prefix="macpulse-claude-") as tmpdir:
                rc, stdout, stderr = run_bounded_subprocess(
                    cmd, input_bytes=prompt_bytes, deadline=b.deadline,
                    max_output_bytes=b.max_output_bytes, cwd=tmpdir,
                )
        except subprocess.TimeoutExpired:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="timeout", reason="claude_timeout",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res
        except OutputLimitExceeded:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="unavailable", reason="response_too_large",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=b.max_output_bytes)
            return res
        except OSError:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="unavailable", reason="claude_spawn_failed",
                             quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        elapsed = int((time.monotonic() - t0) * 1000)
        stderr_text = stderr.decode("utf-8", errors="replace")
        try:
            out = json.loads(stdout.decode("utf-8", errors="replace"))
        except (ValueError, RecursionError):
            out = None

        if rc != 0 or not isinstance(out, dict) or out.get("is_error") or out.get("type") == "error":
            err_blob = f"{stderr_text} {out.get('result', '') if isinstance(out, dict) else ''}"
            if _QUOTA_RE.search(err_blob):
                kind, reason, unc = "quota_exceeded", "claude_quota_exceeded", False
            elif _TIMEOUT_RE.search(err_blob):
                kind, reason, unc = "timeout", "claude_timeout", True
            elif not isinstance(out, dict) and rc == 0:
                kind, reason, unc = "invalid_json", "claude_invalid_json", True
            else:
                kind, reason, unc = "unavailable", f"claude_exit_{rc}", True
            res = self._fail(model=model, error_kind=kind, reason=reason, quota_uncertain=unc,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            return res

        returned_model = out.get("model")
        if not returned_model and isinstance(out.get("modelUsage"), dict) and len(out["modelUsage"]) == 1:
            returned_model = next(iter(out["modelUsage"].keys()))
        content = None
        for key in ("result", "response", "text"):
            val = out.get(key)
            if isinstance(val, str) and val.strip():
                content = val
                break

        res = self._finalize_text(
            content, model_requested=model, model_returned=returned_model,
            want_json=want_json, elapsed_ms=elapsed,
            input_bytes=len(prompt_bytes), output_bytes=len(stdout),
        )
        b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=res.ok,
                         error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                         elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
        return res


# ---------------------------------------------------------------------------
# 4. CodexAdapter (opt-in, isolated TemporaryDirectory, MF-12 trust-state caveat)
# ---------------------------------------------------------------------------
class CodexAdapter(BaseLLMAdapter):
    adapter_id = "codex"
    provider = "openai"
    default_enabled = False
    requires_opt_in = True

    def __init__(self, *, binary_path: str | None = None):
        self._binary_override = binary_path

    def binary(self) -> str | None:
        if self._binary_override:
            return self._binary_override if os.path.isfile(self._binary_override) and os.access(self._binary_override, os.X_OK) else None
        return find_gui_binary("codex")

    def is_available(self) -> bool:
        return self.binary() is not None

    def isolation_info(self) -> dict[str, Any]:
        return {
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "default_enabled": self.default_enabled,
            "requires_opt_in": self.requires_opt_in,
            "network_access": True,
            "zero_cost": False,
            "tools_disabled": False,
            "sandbox": "read-only",
            "claims_zero_pollution": False,
            "isolated_cwd": True,
            "persistence_caveat": (
                "MF-12 caveat: `codex exec --ephemeral` omits session rollout files, "
                "but Codex trust-state and host config metadata may still persist on disk."
            ),
            "persistence_scope": (
                "Opt-in only. Runs `codex exec --ephemeral --skip-git-repo-check --sandbox read-only "
                "--json -` inside an isolated TemporaryDirectory. Explicitly does NOT guarantee zero "
                "disk side effects because trust-state metadata may persist even with --ephemeral (MF-12)."
            ),
        }

    def build_command(self, binary: str, model: str = "") -> list[str]:
        cmd = [
            binary,
            "exec",
            "--ephemeral",
            "--skip-git-repo-check",
            "--sandbox", "read-only",
            "--json",
        ]
        clean = bare_model_id(model)
        if clean and not clean.startswith("-") and not any(c.isspace() for c in clean):
            cmd.extend(["--model", clean])
        cmd.append("-")
        return cmd

    def _parse_codex_output(self, stdout: bytes) -> tuple[str | None, str | None, str | None]:
        """Parse Codex `--json` NDJSON event stream or single JSON object.

        Returns (content_text, returned_model, error_message).
        """
        raw = stdout.decode("utf-8", errors="replace").strip()
        if not raw:
            return None, None, None
        messages: list[str] = []
        returned_model: str | None = None
        err_msg: str | None = None
        parsed_any = False

        for line in raw.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except (ValueError, RecursionError):
                continue
            if not isinstance(ev, dict):
                continue
            parsed_any = True
            if isinstance(ev.get("model"), str) and ev["model"].strip():
                returned_model = ev["model"].strip()
            ev_type = str(ev.get("type") or "")
            if ev_type in ("error", "turn.failed"):
                err_val = ev.get("message") or ev.get("error") or ev
                err_msg = str(err_val)
            elif ev_type == "item.completed":
                item = ev.get("item")
                if isinstance(item, dict) and item.get("type") in ("agent_message", "message"):
                    txt = item.get("text") or item.get("content")
                    if isinstance(txt, str) and txt.strip():
                        messages.append(txt.strip())
            else:
                for key in ("response", "result", "text"):
                    v = ev.get(key)
                    if isinstance(v, str) and v.strip():
                        messages.append(v.strip())
                        break

        if not parsed_any:
            return None, None, "invalid_json_stream"
        return (messages[-1] if messages else None), returned_model, err_msg

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        b = budget or RequestBudget(timeout_sec=45.0, max_calls=1)
        full_prompt = f"{system}\n\n{prompt}".strip() if system else prompt.strip()
        prompt_bytes = full_prompt.encode("utf-8")
        if not full_prompt:
            return self._fail(model=model, error_kind="empty_response", reason="empty_prompt", quota_uncertain=False)
        if len(prompt_bytes) > b.max_input_bytes:
            return self._fail(model=model, error_kind="unavailable", reason="input_too_large",
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        allowed, err_kind, err_reason = b.can_call(self.provider)
        if not allowed:
            return self._fail(model=model, error_kind=err_kind, reason=err_reason,
                              quota_uncertain=False, input_bytes=len(prompt_bytes))

        bin_path = self.binary()
        if not bin_path:
            res = self._fail(model=model, error_kind="unavailable", reason="codex_not_found",
                             quota_uncertain=False, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=0, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        t0 = time.monotonic()
        cmd = self.build_command(bin_path, model)
        try:
            with tempfile.TemporaryDirectory(prefix="macpulse-codex-") as tmpdir:
                rc, stdout, stderr = run_bounded_subprocess(
                    cmd, input_bytes=prompt_bytes, deadline=b.deadline,
                    max_output_bytes=b.max_output_bytes, cwd=tmpdir,
                )
        except subprocess.TimeoutExpired:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="timeout", reason="codex_timeout",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res
        except OutputLimitExceeded:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="unavailable", reason="response_too_large",
                             quota_uncertain=True, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=True,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=b.max_output_bytes)
            return res
        except OSError:
            elapsed = int((time.monotonic() - t0) * 1000)
            res = self._fail(model=model, error_kind="unavailable", reason="codex_spawn_failed",
                             quota_uncertain=False, elapsed_ms=elapsed, input_bytes=len(prompt_bytes))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=False,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=0)
            return res

        elapsed = int((time.monotonic() - t0) * 1000)
        stderr_text = stderr.decode("utf-8", errors="replace")
        content, returned_model, err_msg = self._parse_codex_output(stdout)

        if rc != 0 or err_msg:
            err_blob = f"{stderr_text} {err_msg or ''}"
            if _QUOTA_RE.search(err_blob):
                kind, reason, unc = "quota_exceeded", "codex_quota_exceeded", False
            elif _TIMEOUT_RE.search(err_blob):
                kind, reason, unc = "timeout", "codex_timeout", True
            elif err_msg == "invalid_json_stream" and rc == 0:
                kind, reason, unc = "invalid_json", "codex_invalid_json", True
            else:
                kind, reason, unc = "unavailable", f"codex_exit_{rc}", True
            res = self._fail(model=model, error_kind=kind, reason=reason, quota_uncertain=unc,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=False,
                             error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                             elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
            return res

        res = self._finalize_text(
            content, model_requested=model, model_returned=returned_model,
            want_json=want_json, elapsed_ms=elapsed,
            input_bytes=len(prompt_bytes), output_bytes=len(stdout),
        )
        b.record_attempt(adapter=self.adapter_id, provider=self.provider, model=model, ok=res.ok,
                         error_kind=res.error_kind, reason=res.reason, quota_uncertain=res.quota_uncertain,
                         elapsed_ms=elapsed, input_bytes=len(prompt_bytes), output_bytes=len(stdout))
        return res


# ---------------------------------------------------------------------------
# 5. OfflineAdapter (0 network, 0 cost, local deterministic fallback)
# ---------------------------------------------------------------------------
class OfflineAdapter(BaseLLMAdapter):
    adapter_id = "offline"
    provider = "offline"
    default_enabled = True
    requires_opt_in = False

    def isolation_info(self) -> dict[str, Any]:
        return {
            "adapter_id": self.adapter_id,
            "provider": self.provider,
            "default_enabled": self.default_enabled,
            "requires_opt_in": self.requires_opt_in,
            "network_access": False,
            "zero_cost": True,
            "tools_disabled": True,
            "claims_zero_pollution": True,
            "local_no_side_effects": True,
            "persistence_scope": "Pure in-process deterministic mode; zero network, zero subprocesses, zero cost.",
        }

    def is_available(self) -> bool:
        return True

    def invoke(
        self,
        prompt: str,
        *,
        system: str = "",
        model: str = "local-rules-offline",
        budget: RequestBudget | None = None,
        want_json: bool = True,
        effort: str = "medium",
    ) -> AdapterResult:
        payload = {"mode": "offline", "claims": [], "note": "离线模式：仅展示本机确定性证据，未发起网络模型请求。"}
        text = json.dumps(payload, ensure_ascii=False)
        in_bytes = len((system + prompt).encode("utf-8"))
        out_bytes = len(text.encode("utf-8"))
        if budget is not None:
            budget.record_attempt(
                adapter=self.adapter_id, provider=self.provider, model="local-rules-offline",
                ok=True, error_kind="", reason="", quota_uncertain=False,
                elapsed_ms=0, input_bytes=in_bytes, output_bytes=out_bytes,
            )
        return AdapterResult(
            ok=True,
            text=text,
            parsed_json=payload if want_json else None,
            adapter=self.adapter_id,
            provider=self.provider,
            model_requested=model or "local-rules-offline",
            model_used="local-rules-offline",
            model_confirmed=True,
            error_kind="",
            reason="",
            quota_uncertain=False,
            elapsed_ms=0,
            input_bytes=in_bytes,
            output_bytes=out_bytes,
            isolation=self.isolation_info(),
        )


# ---------------------------------------------------------------------------
# Adapter Registry & Budgeted Execution Helper
# ---------------------------------------------------------------------------
class AdapterRegistry:
    """Explicit registry of LLM adapters with opt-in enforcement & honest capability introspection."""

    def __init__(self, adapters: list[BaseLLMAdapter] | None = None):
        if adapters is None:
            adapters = [
                GatewayAdapter(),
                AgyAdapter(),
                ClaudeAdapter(),
                CodexAdapter(),
                OfflineAdapter(),
            ]
        self._adapters: dict[str, BaseLLMAdapter] = {a.adapter_id: a for a in adapters}

    def get(self, adapter_id: str) -> BaseLLMAdapter | None:
        return self._adapters.get(adapter_id)

    def register(self, adapter: BaseLLMAdapter) -> None:
        self._adapters[adapter.adapter_id] = adapter

    def list_adapters(self, *, include_opt_in: bool = False) -> list[str]:
        return [
            aid for aid, adp in self._adapters.items()
            if include_opt_in or adp.default_enabled
        ]

    def describe_all(self) -> dict[str, dict[str, Any]]:
        return {
            aid: {**adp.isolation_info(), "available": adp.is_available()}
            for aid, adp in self._adapters.items()
        }


DEFAULT_REGISTRY = AdapterRegistry()


def invoke_with_budget(
    adapters: list[BaseLLMAdapter],
    prompt: str,
    *,
    system: str = "",
    model: str = "gemini-4-hydrogen",
    budget: RequestBudget | None = None,
    want_json: bool = True,
    effort: str = "medium",
    enabled_opt_ins: set[str] | tuple[str, ...] = (),
) -> AdapterResult:
    """Invoke a sequence of adapters under one shared RequestBudget.

    - Refuses opt-in adapters unless explicitly listed in enabled_opt_ins.
    - Stops immediately on quota_exceeded or when quota_uncertain blocks cross-provider retry.
    - Never silently converts empty/invalid responses into success.
    """
    b = budget or RequestBudget(timeout_sec=45.0, max_calls=max(1, len(adapters)))
    opt_in_set = set(enabled_opt_ins)
    last_result: AdapterResult | None = None

    for adapter in adapters:
        if adapter.requires_opt_in and adapter.adapter_id not in opt_in_set:
            last_result = adapter._fail(
                model=model, error_kind="unavailable",
                reason=f"opt_in_required:{adapter.adapter_id}", quota_uncertain=False,
            )
            continue
        allowed, err_kind, err_reason = b.can_call(adapter.provider)
        if not allowed:
            last_result = adapter._fail(
                model=model, error_kind=err_kind, reason=err_reason,
                quota_uncertain=b.quota_uncertain,
            )
            if err_kind in ("quota_exceeded", "timeout") or b.quota_uncertain:
                break
            continue

        res = adapter.invoke(
            prompt, system=system, model=model, budget=b, want_json=want_json, effort=effort
        )
        last_result = res
        if res.ok:
            return res
        if res.error_kind == "quota_exceeded" or res.quota_uncertain:
            # Never blindly retry across providers after quota exhaustion or uncertain billing!
            break

    if last_result is not None:
        return last_result
    return OfflineAdapter()._fail(model=model, error_kind="unavailable", reason="no_adapters_available")
