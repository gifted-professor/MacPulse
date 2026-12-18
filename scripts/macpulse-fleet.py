#!/usr/bin/env python3
"""MacPulse v4.0 Fleet CLI — ultra-fast local & Tailscale Keep-Alive + ETag client.

Features:
  - Direct HTTP/1.1 Keep-Alive connection pool (bypasses system/Clash proxies).
  - If-None-Match ETag `304 Not Modified` caching (~0.08 ms local, ~1 ms Tailscale LAN).
  - Concurrent ThreadPoolExecutor fan-out across online Tailscale peers.
  - Persistent negative-probe circuit breaker (~/.cache/macpulse/fleet_circuit.json, 120s TTL)
    so non-MacPulse Tailscale peers are skipped in <1 ms on subsequent calls.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import ipaddress
import json
import os
import socket
import statistics
import sys
import tempfile
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

DEFAULT_PORT = 18791
DEFAULT_CIRCUIT_PATH = os.path.expanduser("~/.cache/macpulse/fleet_circuit.json")
CIRCUIT_TTL_SEC = 120.0
# The app refreshes VPS data every 3 minutes and Tailscale every minute.
VPS_STALE_SEC, TAILSCALE_STALE_SEC = 600, 300

_TAILNET = ipaddress.ip_network("100.64.0.0/10")


class UntrustedHost(RuntimeError):
    """The token would leave this Mac and the tailnet."""


def trusted_ip(text: str) -> bool:
    """The only addresses a token may go to, which are also the only ones MacPulse answers on."""
    try:
        ip = ipaddress.ip_address(text)
    except ValueError:
        return False
    return ip.version == 4 and (ip in _TAILNET or ip.is_loopback)


def token_address(host: str, port: int) -> str:
    """The address to connect to when a token goes along.

    A name is resolved here, once, and the result is what gets connected, so it cannot lead
    elsewhere between this check and the request.
    """
    if trusted_ip(host):
        return host
    found = sorted({str(info[4][0]) for info in socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)})
    if not found or not all(map(trusted_ip, found)):
        raise UntrustedHost(f"{host} 不在本机或 Tailscale 网段 100.64.0.0/10，未发送令牌。请改用对方的 100.x 地址")
    return found[0]


def _http_error(status: int, where: str, body: bytes) -> RuntimeError:
    detail = body.decode("utf-8", "replace").strip()[:200]
    return RuntimeError(f"HTTP {status} from {where}" + (f": {detail}" if detail else ""))


class FleetClient:
    def __init__(
        self,
        *,
        port: int = DEFAULT_PORT,
        token: Optional[str] = None,
        timeout: float = 1.5,
        circuit_path: str = DEFAULT_CIRCUIT_PATH,
        use_circuit: bool = True,
    ) -> None:
        self.port = port
        self.token = token
        self.timeout = timeout
        self.circuit_path = circuit_path
        self.use_circuit = use_circuit
        self._lock = threading.Lock()
        self._origin_locks: Dict[Tuple[str, int], threading.Lock] = {}
        self._conns: Dict[Tuple[str, int], http.client.HTTPConnection] = {}
        self._etags: Dict[Tuple[str, int, str], str] = {}
        self._payloads: Dict[Tuple[str, int, str], Dict[str, Any]] = {}
        self._addresses: Dict[str, str] = {}
        self._circuit: Dict[str, float] = self._load_circuit() if use_circuit else {}

    def _load_circuit(self) -> Dict[str, float]:
        try:
            with open(self.circuit_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                now = time.time()
                return {str(k): float(v) for k, v in data.items() if float(v) > now}
        except Exception:
            pass
        return {}

    def save_circuit(self) -> None:
        if not self.use_circuit or not self.circuit_path:
            return
        try:
            parent = os.path.dirname(self.circuit_path)
            if parent:
                os.makedirs(parent, mode=0o700, exist_ok=True)
            now = time.time()
            with self._lock:
                active = {k: v for k, v in self._circuit.items() if v > now}
            fd, tmp = tempfile.mkstemp(prefix=".fleet-circuit-", suffix=".tmp", dir=parent or None)
            try:
                os.fchmod(fd, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    json.dump(active, f, separators=(",", ":"))
                os.replace(tmp, self.circuit_path)
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
        except Exception:
            pass

    def _origin_lock(self, key: Tuple[str, int]) -> threading.Lock:
        # Serialize each HTTP/1.1 request through its response/cache update.
        # Never hold the global dictionary lock across network I/O.
        with self._lock:
            if key not in self._origin_locks:
                self._origin_locks[key] = threading.Lock()
            return self._origin_locks[key]

    def close(self) -> None:
        with self._lock:
            origins = list(self._origin_locks.items())
        for key, lock in origins:
            with lock:
                with self._lock:
                    conn = self._conns.pop(key, None)
                if conn is not None:
                    try:
                        conn.close()
                    except OSError:
                        pass

    def _circuit_key(self, host: str) -> str:
        return f"{host}:{self.port}"

    def is_circuit_open(self, host: str) -> bool:
        if not self.use_circuit:
            return False
        key = self._circuit_key(host)
        with self._lock:
            exp = self._circuit.get(key, 0.0)
            return exp > time.time()

    def mark_circuit_open(self, host: str) -> None:
        if not self.use_circuit:
            return
        key = self._circuit_key(host)
        with self._lock:
            self._circuit[key] = time.time() + CIRCUIT_TTL_SEC

    def clear_circuit(self, host: str) -> None:
        key = self._circuit_key(host)
        with self._lock:
            self._circuit.pop(key, None)

    def get_raw(self, host: str, path: str, *, use_etag: bool = True) -> Tuple[int, str, bytes, bool]:
        with self._origin_lock((host, self.port)):
            return self._request(host, path, use_etag)

    def _address(self, host: str) -> str:
        if not self.token:
            return host
        with self._lock:
            known = self._addresses.get(host)
        if known is None:
            known = token_address(host, self.port)
            with self._lock:
                self._addresses[host] = known
        return known

    def _request(self, host: str, path: str, use_etag: bool) -> Tuple[int, str, bytes, bool]:
        key = (host, self.port)
        cache_key = (host, self.port, path)
        headers: Dict[str, str] = {"Accept": "application/json", "Connection": "keep-alive"}
        address = self._address(host)
        if address != host:
            headers["Host"] = f"{host}:{self.port}"
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        if use_etag:
            with self._lock:
                et = self._etags.get(cache_key)
            if et:
                headers["If-None-Match"] = et

        for attempt in range(2):
            with self._lock:
                conn = self._conns.get(key)
                reused = conn is not None
                if conn is None:
                    conn = http.client.HTTPConnection(address, self.port, timeout=self.timeout)
                    self._conns[key] = conn
            try:
                conn.request("GET", path, headers=headers)
                resp = conn.getresponse()
                body = resp.read()
                etag = resp.getheader("ETag") or ""
                if resp.status != 304:
                    with self._lock:
                        self._payloads.pop(cache_key, None)
                        if etag and resp.status == 200:
                            self._etags[cache_key] = etag
                        else:
                            self._etags.pop(cache_key, None)
                return resp.status, etag, body, (resp.status == 304)
            except Exception:
                try:
                    conn.close()
                except Exception:
                    pass
                with self._lock:
                    self._conns.pop(key, None)
                    self._addresses.pop(host, None)  # Ask again next time, the peer may have moved.
                if not reused or attempt == 1:
                    raise
        raise RuntimeError("unreachable")

    def get_json(self, host: str, path: str, *, use_etag: bool = True,
                 diagnostic: Tuple[int, ...] = ()) -> Tuple[Dict[str, Any], bool]:
        """(object, served from the ETag cache). diagnostic lists error statuses whose JSON body
        explains the failure and is returned as well. It is never cached."""
        cache_key = (host, self.port, path)
        with self._origin_lock((host, self.port)):
            with self._lock:
                cached = self._payloads.get(cache_key)
            # A prior raw request can prime an ETag without a JSON payload.
            status, _, body, is_304 = self._request(host, path, use_etag and cached is not None)
            if is_304 and cached is not None:
                return cached, True
            data = None
            if status in diagnostic:
                try:
                    data = json.loads(body.decode("utf-8"))
                except ValueError:
                    pass
                if isinstance(data, dict):
                    return data, False
            if status != 200:
                raise _http_error(status, f"{host}:{self.port}{path}", body)
            data = json.loads(body.decode("utf-8"))
            if not isinstance(data, dict):
                raise RuntimeError(f"Expected JSON object from {host}:{self.port}{path}")
            with self._lock:
                self._payloads[cache_key] = data
            return data, False


def _probe_peer(client: FleetClient, peer: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    ip = str(peer.get("ip") or "")
    if not ip:
        return None

    def row(macpulse: bool, **fields: Any) -> Dict[str, Any]:
        return {"host_name": peer.get("host_name") or ip, "ip": ip, "os": peer.get("os") or "",
                "online": bool(peer.get("online")), "macpulse": macpulse, **fields}

    if not peer.get("online"):
        return row(False, skipped="offline")
    if client.is_circuit_open(ip):
        return row(False, skipped="circuit_open")
    t0 = time.perf_counter()
    conn = http.client.HTTPConnection(ip, client.port, timeout=client.timeout)
    try:
        # Probe unauthenticated GET /health first so Bearer tokens are never sent to non-MacPulse peers.
        try:
            conn.request("GET", "/health", headers={"Accept": "application/json", "Connection": "keep-alive"})
            hr = conn.getresponse()
            hbody = hr.read()
            health = json.loads(hbody.decode("utf-8")) if hr.status == 200 else None
        except Exception:
            health = None
        if not isinstance(health, dict) or health.get("service") != "macpulse":
            client.mark_circuit_open(ip)
            return row(False, skipped="no_macpulse")

        # From here on this is MacPulse. Whatever goes wrong next is worth asking again soon.
        client.clear_circuit(ip)
        name = {"host_name": health.get("host") or peer.get("host_name") or ip}
        if client.token and not trusted_ip(ip):
            return row(True, **name, skipped="untrusted_ip")
        headers = {"Accept": "application/json", "Connection": "close"}
        if client.token:
            headers["Authorization"] = f"Bearer {client.token}"

        def fetch(link: http.client.HTTPConnection) -> Tuple[int, bytes]:
            link.request("GET", "/api/v1/all", headers=headers)
            reply = link.getresponse()
            return reply.status, reply.read()

        try:
            try:
                if hr.will_close:
                    raise ConnectionResetError
                status, body = fetch(conn)
            except (ConnectionError, http.client.BadStatusLine):  # The kept connection was closed. A timeout is not retried.
                conn.close()
                conn = http.client.HTTPConnection(ip, client.port, timeout=client.timeout)
                status, body = fetch(conn)
        except (socket.timeout, TimeoutError):
            return row(True, **name, skipped="timeout")
        except (OSError, http.client.HTTPException) as exc:
            return row(True, **name, skipped="api_error", detail=_plain(exc) or type(exc).__name__)
        ms = round((time.perf_counter() - t0) * 1000.0, 2)
        if status == 401:
            return row(True, **name, latency_ms=ms, skipped="unauthorized")
        data = None
        if status == 200:
            try:
                data = json.loads(body.decode("utf-8"))
            except ValueError:
                pass
        if not isinstance(data, dict):
            detail = "JSON 无效" if status == 200 else f"HTTP {status}"
            return row(True, **name, latency_ms=ms, skipped="api_error", detail=detail)
        tel = data.get("telemetry") or {}
        name["host_name"] = data.get("host") or name["host_name"]
        return row(True, **name, latency_ms=ms, cpu_pct=(tel.get("cpu") or {}).get("total_pct"),
                   mem_pct=(tel.get("memory") or {}).get("used_pct"),
                   root_avail_gb=_gigabytes(tel.get("root_avail_bytes")))
    finally:
        conn.close()


def collect_snapshot(client: FleetClient, host: str, args: argparse.Namespace) -> Dict[str, Any]:
    out: Dict[str, Any] = {"host": host, "port": client.port}
    if args.local or (not args.vps and not args.fleet and not args.metrics):
        data, from_304 = client.get_json(host, "/api/v1/all")
        out["local"] = data
        out["local_304"] = from_304
    elif args.vps:
        # 503 means that no node answered. Its body says why for each of them.
        data, from_304 = client.get_json(host, "/api/v1/vps", diagnostic=(503,))
        out["vps"] = data
        out["vps_304"] = from_304

    if args.fleet:
        ts_data = (out.get("local") or {}).get("tailscale")
        if not ts_data:
            ts_data, _ = client.get_json(host, "/api/v1/tailscale")
        peers = ts_data.get("peers") or []
        fleet_rows: List[Dict[str, Any]] = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, max(1, len(peers)))) as ex:
            futs = [ex.submit(_probe_peer, client, p) for p in peers]
            for fut in concurrent.futures.as_completed(futs):
                res = fut.result()
                if res:
                    fleet_rows.append(res)
        fleet_rows.sort(key=lambda r: (not r.get("macpulse", False), not r.get("online", False), r.get("host_name", "")))
        out["tailscale_summary"] = {
            "self_ip": ts_data.get("self_ip"),
            "online_peers": ts_data.get("online_peers"),
            "total_peers": ts_data.get("total_peers"),
            "direct_peers": ts_data.get("direct_peers"),
            "ok": ts_data.get("ok"),
            "error": ts_data.get("error"),
            "from_cache": ts_data.get("from_cache"),
            "updated_at": ts_data.get("updated_at"),
        }
        out["fleet"] = fleet_rows
        client.save_circuit()
    return out


def run_benchmark(client: FleetClient, host: str, iterations: int) -> Dict[str, Any]:
    # Warm up Keep-Alive socket + ETag
    first_data, _ = client.get_json(host, "/api/v1/all", use_etag=True)
    ts_ip = (first_data.get("tailscale_ip") or "").strip()

    def bench_route(target_host: str, path: str, use_etag: bool) -> Dict[str, float]:
        if use_etag:
            client.get_raw(target_host, path, use_etag=True)  # prime ETag
        times: List[float] = []
        hits_304 = 0
        for _ in range(iterations):
            t0 = time.perf_counter()
            _, _, _, is_304 = client.get_raw(target_host, path, use_etag=use_etag)
            times.append((time.perf_counter() - t0) * 1000.0)
            if is_304:
                hits_304 += 1
        times.sort()
        return {
            "iters": iterations,
            "p50_ms": round(statistics.median(times), 4),
            "p99_ms": round(times[min(len(times) - 1, int(len(times) * 0.99))], 4),
            "min_ms": round(times[0], 4),
            "hits_304": hits_304,
        }

    res: Dict[str, Any] = {
        "local_200": bench_route(host, "/api/v1/all", False),
        "local_304_etag": bench_route(host, "/api/v1/all", True),
        "local_vps_200": bench_route(host, "/api/v1/vps", False),
    }
    if ts_ip:
        res["tailscale_200"] = bench_route(ts_ip, "/api/v1/all", False)
        res["tailscale_304_etag"] = bench_route(ts_ip, "/api/v1/all", True)

    # Fleet fan-out cold vs warm circuit
    ts_data, _ = client.get_json(host, "/api/v1/tailscale", use_etag=False)
    peers = ts_data.get("peers") or []
    persist_circuit = client.use_circuit
    prev_use_circuit = client.use_circuit
    with client._lock:
        saved_circuit = dict(client._circuit)
        client._circuit.clear()
    try:
        client.use_circuit = True
        t0 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, max(1, len(peers)))) as ex:
            list(ex.map(lambda p: _probe_peer(client, p), peers))
        cold_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        if persist_circuit:
            client.save_circuit()

        t1 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, max(1, len(peers)))) as ex:
            list(ex.map(lambda p: _probe_peer(client, p), peers))
        warm_ms = round((time.perf_counter() - t1) * 1000.0, 2)
    finally:
        client.use_circuit = prev_use_circuit
        if not persist_circuit:
            with client._lock:
                client._circuit = saved_circuit
    res["fleet_fanout"] = {"peers": len(peers), "cold_probe_ms": cold_ms, "warm_circuit_ms": warm_ms}
    return res


def _plain(value: Any, limit: int = 120) -> str:
    """Text from another machine on one line, without control characters for the terminal."""
    text = "" if value is None else str(value)
    return " ".join("".join(c if c.isprintable() else " " for c in text).split())[:limit]


def _num(value: Any, unit: str = "") -> str:
    return f"{value}{unit}" if isinstance(value, (int, float)) and not isinstance(value, bool) else "n/a"


def _gigabytes(count: Any) -> Optional[float]:
    return round(count / 1e9, 1) if isinstance(count, (int, float)) else None


def _age_note(source: Dict[str, Any], key: str, limit: int, now: float) -> str:
    """Says so when the data is older than it should be, or comes from the last run."""
    stamp = source.get(key)
    age = now - stamp if isinstance(stamp, (int, float)) and stamp > 0 else 0
    if age > limit:
        return f"已过期，{int(age // 60)} 分钟前更新"
    return "来自缓存" if source.get("from_cache") else ""


def _vps_lines(vps: Dict[str, Any], explicit: bool, now: float) -> List[str]:
    nodes = [n for n in vps.get("nodes") or [] if isinstance(n, dict)]
    if not nodes:
        return ["VPS: 暂无节点数据"] if explicit else []
    s = vps.get("summary") or {}
    failed = sum(1 for n in nodes if not n.get("ok"))
    notes = [f"{failed}/{len(nodes)} 个节点不可用" if failed else "", _age_note(vps, "generated_ts", VPS_STALE_SEC, now)]
    note = "，".join(filter(None, notes))
    if failed == len(nodes):
        lines = ["VPS: " + note]
    else:
        lines = [f"VPS: 总剩 {_num(s.get('total_remaining_gb'))} GB / {_num(s.get('total_quota_gb'))} GB "
                 f"({_num(s.get('total_pct_remaining'), '%')})" + (f" [{note}]" if note else "")]
    for n in nodes:
        error = _plain(n.get("error"))
        if not n.get("ok"):  # No figures were ever received, so there are none to show.
            lines.append(f"  - {_plain(n.get('id'))}: 不可用，{error or '原因未知'}")
            continue
        q, rt = n.get("quota") or {}, n.get("realtime") or {}
        lines.append(
            f"  - {_plain(n.get('id'))}: 剩 {_num(q.get('remaining_gb'))} GB ({_num(q.get('pct_remaining'), '%')}) | "
            f"今日 {_num(rt.get('today_used_gb'))} GB | 5m {_num(rt.get('recent_5m_mbps'))} Mbps"
            + (f" | 旧数据，{error or '本次刷新失败'}" if n.get("stale") else "")
        )
    return lines


_SKIPPED = {
    "unauthorized": "unauthorized", "timeout": "接口超时", "api_error": "接口异常",
    "untrusted_ip": "地址不在 100.64.0.0/10，未发送令牌",
}


def format_human(snap: Dict[str, Any], now: Optional[float] = None) -> str:
    lines: List[str] = []
    local = snap.get("local")
    if now is None:
        # Ages are measured by the clock that wrote the stamps, when the reply carries it.
        now = (local or {}).get("generated_ts") or time.time()
    if local:
        tel = local.get("telemetry") or {}
        cpu = tel.get("cpu") or {}
        mem = tel.get("memory") or {}
        net = tel.get("network") or {}
        health = tel.get("health") or {}
        lines.append(
            f"=== {local.get('host')} ({local.get('tailscale_ip') or 'no-ts'}) | "
            f"{health.get('title', '')} ==="
        )
        lines.append(
            f"CPU: {_num(cpu.get('total_pct'), '%')} (load {_num(cpu.get('load_1m'))}) | "
            f"RAM: {_num(mem.get('used_pct'), '%')} | "
            f"Net: ↓{_num(net.get('rx_bps'))} B/s ↑{_num(net.get('tx_bps'))} B/s | "
            f"RootAvail: {_num(_gigabytes(tel.get('root_avail_bytes')), ' GB')}"
        )
        ai = local.get("ai_quota") or {}
        pools = (
            ("Claude", ai.get("claude") or {}),
            ("Codex", ai.get("codex") or {}),
            ("AGY Gemini", ai.get("agy_gemini") or {}),
            ("AGY Claude/GPT", ai.get("agy_claude_gpt") or {}),
        )
        ai_parts = []
        for label, pool in pools:
            rem = pool.get("primary_remaining_pct")
            plan = pool.get("plan_label")
            suffix = f" ({plan})" if plan else ""
            # An unavailable pool reports nothing used, which would read as 100% left.
            if not pool.get("available") or rem is None:
                ai_parts.append(f"{label} n/a")
            else:
                ai_parts.append(f"{label} 剩 {rem}%{suffix}")
        lines.append("AI: " + " | ".join(ai_parts))
    vps = snap.get("vps") or (local or {}).get("vps")
    if isinstance(vps, dict):
        lines.extend(_vps_lines(vps, "vps" in snap, now))
    fleet = snap.get("fleet")
    ts = snap.get("tailscale_summary") if fleet is not None else (local or {}).get("tailscale")
    ts = ts if isinstance(ts, dict) else {}
    trouble = "，".join(filter(None, [
        "错误：" + _plain(ts.get("error")) if ts.get("error") else
        "状态不可用" if fleet is not None and ts.get("ok") is False else "",
        _age_note(ts, "updated_at", TAILSCALE_STALE_SEC, now)]))
    if fleet is None:
        if trouble:
            lines.append(f"Tailscale: {trouble}")
    else:
        lines.append(
            f"Tailscale Fleet: {_num(ts.get('online_peers'))}/{_num(ts.get('total_peers'))} 在线 "
            f"(direct {_num(ts.get('direct_peers'))})" + (f" [{trouble}]" if trouble else "")
        )
        for p in fleet:
            where = f"{_plain(p['host_name'])} ({p['ip']})"
            skipped = p.get("skipped")
            if p.get("macpulse") and not skipped:
                lines.append(
                    f"  * {where} [MacPulse {p['latency_ms']}ms] CPU {_num(p.get('cpu_pct'), '%')} "
                    f"RAM {_num(p.get('mem_pct'), '%')} 磁盘剩 {_num(p.get('root_avail_gb'), 'GB')}"
                )
            elif p.get("macpulse"):
                reason = _SKIPPED.get(skipped, skipped) + (f"，{_plain(p['detail'])}" if p.get("detail") else "")
                lines.append(f"  ! {where} [MacPulse {reason}]")
            else:
                lines.append(f"  - {where} [{skipped or 'n/a'}]")
    return "\n".join(lines)


def render(client: FleetClient, args: argparse.Namespace) -> str:
    """One round of output in the requested form."""
    if args.metrics:
        status, _, body, _ = client.get_raw(args.host, "/metrics", use_etag=False)
        if status != 200:
            raise _http_error(status, f"{args.host}:{args.port}/metrics", body)
        return body.decode("utf-8", "replace")
    snap = collect_snapshot(client, args.host, args)
    if args.pretty:
        return json.dumps(snap, ensure_ascii=False, indent=2)
    if args.json:
        return json.dumps(snap, ensure_ascii=False, separators=(",", ":"))
    return format_human(snap)


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="MacPulse v4.0 local & Tailscale fleet client")
    ap.add_argument("--host", default="127.0.0.1", help="Target MacPulse host/Tailscale IP (default: 127.0.0.1)")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"Port (default: {DEFAULT_PORT})")
    ap.add_argument("--token", default=os.environ.get("MACPULSE_API_TOKEN"), help="Optional bearer token, sent only to this Mac and 100.64.0.0/10")
    ap.add_argument("--timeout", type=float, default=1.5, help="HTTP timeout in seconds (default: 1.5)")
    ap.add_argument("--local", action="store_true", help="Fetch local telemetry + quotas + Tailscale bundle")
    ap.add_argument("--vps", action="store_true", help="Fetch VPS quota JSON")
    ap.add_argument("--fleet", action="store_true", help="Fan-out probe online Tailscale peers")
    ap.add_argument("--metrics", action="store_true", help="Print Prometheus /metrics text")
    ap.add_argument("--json", action="store_true", help="JSON output")
    ap.add_argument("--pretty", action="store_true", help="Pretty JSON output")
    ap.add_argument("--no-circuit", action="store_true", help="Bypass negative-probe circuit breaker")
    ap.add_argument("--watch", type=float, default=0.0, help="Repeat every N seconds, also with --metrics")
    ap.add_argument("--benchmark", type=int, nargs="?", const=100, default=0, help="Benchmark Keep-Alive/ETag/Fleet")
    args = ap.parse_args(argv)
    if args.timeout <= 0:
        print("error: --timeout must be > 0", file=sys.stderr)
        return 2

    client = FleetClient(
        port=args.port,
        token=args.token,
        timeout=args.timeout,
        use_circuit=not args.no_circuit,
    )
    try:
        if args.benchmark > 0:
            bench = run_benchmark(client, args.host, args.benchmark)
            print(json.dumps(bench, ensure_ascii=False, indent=2))
            return 0
        while True:
            try:
                text = render(client, args)
            except UntrustedHost:
                raise  # Asking again changes nothing.
            except (OSError, RuntimeError, ValueError, http.client.HTTPException) as exc:
                if args.watch <= 0:
                    raise
                print(f"[macpulse-fleet] transient error: {exc}", file=sys.stderr, flush=True)
            else:
                print(text, end="" if args.metrics else "\n", flush=True)
            if args.watch <= 0:
                break
            time.sleep(args.watch)
    except KeyboardInterrupt:
        return 0
    except (OSError, RuntimeError, ValueError, http.client.HTTPException) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    finally:
        client.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
