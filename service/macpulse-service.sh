#!/usr/bin/env bash
# MacPulse 本地服务与 LaunchAgent 管理脚本
#
# 用法:
#   service/macpulse-service.sh status         查看进程、内存占用、安装版本、LaunchAgent 与额度缓存状态
#   service/macpulse-service.sh start          启动 /Applications/MacPulse.app
#   service/macpulse-service.sh stop           优雅停止 MacPulse 进程
#   service/macpulse-service.sh restart        重启 /Applications/MacPulse.app
#   service/macpulse-service.sh build-install  重新编译并安装到 /Applications/MacPulse.app 后启动（参数传给 build_v2.sh）
#   service/macpulse-service.sh install-agent  将 service/ 下的 plist 安装到 ~/Library/LaunchAgents/（加 --bootstrap 立即重启加载）
#   service/macpulse-service.sh sync-agent     将 ~/Library/LaunchAgents/ 当前 plist 同步回本仓库 service/
#   service/macpulse-service.sh logs           查看标准输出与错误日志

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LABEL="com.giftedprofessor.macpulse"
APP_PATH="/Applications/MacPulse.app"
APP_BIN="$APP_PATH/Contents/MacOS/MacPulse"
BUILD_DIR="${MACPULSE_BUILD_DIR:-build/v2}"
[[ "$BUILD_DIR" == /* ]] || BUILD_DIR="$ROOT_DIR/$BUILD_DIR"
BUILD_BIN="${BUILD_DIR%/}/MacPulse.app/Contents/MacOS/MacPulse"
REPO_PLIST="$SCRIPT_DIR/${LABEL}.plist"
LIVE_PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
LOG_DIR="$HOME/Library/Logs/MacPulse"
OUT_LOG="$LOG_DIR/macpulse.out.log"
ERR_LOG="$LOG_DIR/macpulse.err.log"
LOG_LIMIT=$((5 * 1024 * 1024))
LOCK_FILE="$HOME/.cache/macpulse/.service.lock"
QUOTA_CACHE="$HOME/.cache/macpulse/macpulse_quota_cache.json"
OLD_QUOTA_CACHE="$HOME/.claude/macpulse_quota_cache.json"
VPS_CACHE="$HOME/.cache/macpulse/vps_quota_cache.json"
STUDIO_VPS_CACHE="$HOME/Library/Caches/studio-ip/vps-quota-cache.json"
TS_CACHE="$HOME/.cache/macpulse/tailscale_cache.json"
UID_NUM="$(id -u)"
DOMAIN="gui/$UID_NUM"
TARGET="$DOMAIN/$LABEL"

# Same order as MPResolvePythonPath() in v2/ui/MPJSONTask.m, independent of PATH.
# /usr/bin/python3 is a shim that opens an installer when no real copy backs it.
resolve_python3() {
    local path
    for path in /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if [[ -f "$path" && -x "$path" ]]; then echo "$path"; return 0; fi
    done
    for path in /Library/Developer/CommandLineTools/usr/bin/python3 \
                /Applications/Xcode.app/Contents/Developer/usr/bin/python3; do
        if [[ -f "$path" && -x "$path" && -x /usr/bin/python3 ]]; then echo /usr/bin/python3; return 0; fi
    done
    echo "未找到 Python 3，请安装 Homebrew Python 或 Xcode 命令行工具" >&2
    return 1
}

run_python3() {
    local python
    python="$(resolve_python3)" || return 1
    "$python" -I -B "$@"
}

holds_lock() {
    local held
    held="$({ stat -f%d:%i <&9; } 2>/dev/null)" || return 1
    [[ "$held" == "$(stat -f%d:%i "$LOCK_FILE" 2>/dev/null)" ]]
}

# One change at a time across terminals. The lock belongs to descriptor 9, so it
# ends with this script however that exits. build-install hands the descriptor
# down to build_v2.sh, whose nested "stop" recognizes it and does not wait.
acquire_lock() {
    local wait="${MACPULSE_LOCK_TIMEOUT:-15}"
    [[ "$wait" =~ ^[0-9]+(\.[0-9]+)?$ ]] || wait=15
    if [[ -L "$LOCK_FILE" || ( -e "$LOCK_FILE" && ( ! -f "$LOCK_FILE" || ! -O "$LOCK_FILE" ) ) ]]; then
        echo "拒绝使用不安全的锁文件: $LOCK_FILE" >&2
        return 1
    fi
    if holds_lock; then return 0; fi
    mkdir -p -m 700 "${LOCK_FILE%/*}"
    ( umask 077; : >> "$LOCK_FILE" )
    exec 9<>"$LOCK_FILE"
    run_python3 - "$wait" "PID $$ $1" <<'PY'
import fcntl, os, sys, time
deadline = time.monotonic() + float(sys.argv[1])
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            holder = os.pread(9, 200, 0).decode("utf-8", "replace").strip() or "未知进程"
            sys.exit(f"另一项 MacPulse 服务操作正在进行（{holder}），请稍后重试")
        time.sleep(0.1)
os.ftruncate(9, 0)
os.pwrite(9, (sys.argv[2] + "\n").encode(), 0)
PY
}

read_api_port() {
    local raw
    raw="$(defaults read "$LABEL" apiPort 2>/dev/null || true)"
    if [[ "$raw" =~ ^[0-9]{1,6}$ ]] && (( 10#$raw >= 1024 && 10#$raw <= 65535 )); then
        echo $((10#$raw))
    else
        echo 18791
    fi
}

read_enable_local_api() {
    local raw
    raw="$(defaults read "$LABEL" enableLocalAPI 2>/dev/null || echo 1)"
    case "$raw" in
        0|false|FALSE|no|NO) echo 0 ;;
        *) echo 1 ;;
    esac
}

# launchd does not expand '~'. Render the portable service template only when
# writing a per-user plist. A legacy v3 plist retains its other local settings.
agent_plist() {
    run_python3 - "$1" "$REPO_PLIST" "$LIVE_PLIST" "$LABEL" <<'PY'
import os, plistlib, sys, tempfile
from pathlib import Path
from xml.parsers.expat import ExpatError
mode, repo, live, label = sys.argv[1:]
repo, live = Path(repo), Path(live)
source = repo if mode in ("install", "check") else live
dest = repo if mode == "sync" else live
try:
    orig = plistlib.loads(source.read_bytes())
except (plistlib.InvalidFileException, ExpatError, OSError, ValueError) as exc:
    sys.stderr.write(f"无法解析 plist ({source}): {exc}\n")
    sys.exit(1)
if not isinstance(orig, dict) or orig.get("Label") != label:
    sys.exit("LaunchAgent label 不匹配")
cfg = dict(orig)
logs = Path("~" if mode == "sync" else Path.home()) / "Library/Logs/MacPulse"
cfg.update(KeepAlive={"SuccessfulExit": False}, StandardOutPath=str(logs / "macpulse.out.log"),
           StandardErrorPath=str(logs / "macpulse.err.log"))
if mode == "check":
    try:
        live_cfg = plistlib.loads(live.read_bytes())
    except (plistlib.InvalidFileException, ExpatError, OSError, ValueError) as exc:
        sys.stderr.write(f"无法解析本机 LaunchAgent plist ({live}): {exc}\n")
        sys.exit(1)
    sys.exit(0 if cfg == live_cfg else 1)
if dest.is_symlink():
    sys.exit("拒绝覆盖软链 plist")
if mode == "migrate" and cfg == orig:
    sys.exit(0)
dest.parent.mkdir(parents=True, exist_ok=True)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as f:
        tmp_path = f.name
        plistlib.dump(cfg, f)
    if mode == "sync":
        os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, dest)
    tmp_path = None
except Exception as exc:
    if tmp_path is not None:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
    sys.stderr.write(f"写入 plist 失败 ({dest}): {exc}\n")
    sys.exit(1)
PY
}

check_logs() {
    local f
    [[ ! -L "$LOG_DIR" ]] || { echo "拒绝使用软链日志目录" >&2; return 1; }
    mkdir -p -m 700 "$LOG_DIR"
    [[ -O "$LOG_DIR" ]] || { echo "日志目录不属于当前用户" >&2; return 1; }
    chmod 700 "$LOG_DIR"
    for f in "$OUT_LOG" "$ERR_LOG" "$OUT_LOG.1" "$ERR_LOG.1"; do
        if [[ -L "$f" || ( -e "$f" && ( ! -f "$f" || ! -O "$f" || "$(stat -f%l "$f")" != 1 ) ) ]]; then
            echo "拒绝使用不安全的日志路径: $f" >&2
            return 1
        fi
    done
}

# Call only while MacPulse is stopped. A running process would keep writing to
# the renamed file. launchd creates the new one at the next start.
prepare_logs() {
    local f
    check_logs
    for f in "$OUT_LOG" "$ERR_LOG"; do
        if [[ -f "$f" ]] && (( $(stat -f%z "$f") > LOG_LIMIT )); then
            mv -f "$f" "$f.1"
            chmod 600 "$f.1"
        fi
    done
}

cmd_status() {
    echo "=== MacPulse 运行状态 ==="
    local pids pid
    if pids="$(app_pids 2>&1)"; then
        if [[ -n "$pids" ]]; then
            for pid in $pids; do
                ps -ww -p "$pid" -o pid=,ppid=,pcpu=,rss=,etime=,comm= || true
                footprint -p "$pid" 2>/dev/null | grep -E "Footprint:|Malloc Small|IOSurface" | head -n 4 || true
            done
        else
            echo "进程未运行"
        fi
    else
        echo "警告: $pids"
    fi

    echo ""
    echo "=== 安装包与构建一致性 ==="
    if [[ -x "$APP_BIN" ]]; then
        local ver
        ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
        echo "已安装: $APP_PATH (v${ver})"
        echo "  APP SHA256:   $(shasum -a 256 "$APP_BIN" | awk '{print $1}')"
        if [[ -x "$BUILD_BIN" ]]; then
            echo "  BUILD SHA256: $(shasum -a 256 "$BUILD_BIN" | awk '{print $1}')"
        fi
    else
        echo "未安装: $APP_PATH 不存在"
    fi

    echo ""
    echo "=== LaunchAgent 开机自启配置 ==="
    if [[ -L "$LIVE_PLIST" ]]; then
        echo "警告: $LIVE_PLIST 是软链接（指向 $(readlink "$LIVE_PLIST" 2>/dev/null || echo '?')），开机登录阶段可能无法可靠加载，请删除软链后执行 install-agent"
    elif [[ -f "$LIVE_PLIST" ]]; then
        echo "系统已启用: $LIVE_PLIST"
        if agent_plist check; then
            echo "  与仓库 service/$(basename "$REPO_PLIST") 一致"
        else
            echo "  警告: 与仓库 service/$(basename "$REPO_PLIST") 存在差异或无法解析（可用 sync-agent 或 install-agent 对齐）"
        fi
    else
        echo "系统未启用开机自启 ($LIVE_PLIST 不存在)"
    fi
    launchctl list 2>/dev/null | grep -i macpulse || echo "  (launchctl 未见常驻项)"

    echo ""
    echo "=== 用户偏好设置 ($LABEL) ==="
    defaults read "$LABEL" 2>/dev/null | sed -E \
        -e 's/(apiToken[[:space:]]*=).*/\1 <redacted>;/' \
        -e 's#(://)[^/[:space:]"]+@#\1<redacted>@#g' \
        || echo "(尚未写入偏好设置)"

    echo ""
    echo "=== AI 额度缓存 ==="
    if [[ -f "$QUOTA_CACHE" ]]; then
        ls -lh "$QUOTA_CACHE"
    elif [[ -f "$OLD_QUOTA_CACHE" ]]; then
        ls -lh "$OLD_QUOTA_CACHE"
    else
        echo "(无缓存文件: $QUOTA_CACHE)"
    fi

    echo ""
    echo "=== VPS 流量缓存 ==="
    if [[ -f "$VPS_CACHE" ]]; then
        ls -lh "$VPS_CACHE"
    else
        echo "(无缓存文件: $VPS_CACHE)"
    fi
    if [[ -f "$STUDIO_VPS_CACHE" ]]; then
        ls -lh "$STUDIO_VPS_CACHE"
    else
        echo "(无共享缓存: $STUDIO_VPS_CACHE)"
    fi

    echo ""
    echo "=== 内置 HTTP Hub & Tailscale 状态 ==="
    if [[ -f "$TS_CACHE" ]]; then
        ls -lh "$TS_CACHE"
    else
        echo "(无 Tailscale 缓存: $TS_CACHE)"
    fi
    local api_port enable_local
    api_port="$(read_api_port)"
    enable_local="$(read_enable_local_api)"
    if [[ "$enable_local" == "0" ]]; then
        echo "本地 API 已关闭 (enableLocalAPI=0)"
    else
        run_python3 - "$api_port" <<'PY' || true
import http.client, json, sys
port = int(sys.argv[1])
try:
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=1.5)
    c.request("GET", "/health")
    r = c.getresponse()
    body = r.read().decode("utf-8", "replace")
    d = json.loads(body)
    print(f"本机 API (127.0.0.1:{port}): HTTP {r.status} | local={d.get('local_api')} ts={d.get('tailscale_api')} ts_ip={d.get('tailscale_ip') or '-'}")
    ts_ip = d.get("tailscale_ip")
    if ts_ip and d.get("tailscale_api"):
        c2 = http.client.HTTPConnection(ts_ip, port, timeout=1.5)
        c2.request("GET", "/health")
        r2 = c2.getresponse()
        r2.read()
        print(f"Tailscale API ({ts_ip}:{port}): HTTP {r2.status} OK")
except Exception as exc:
    print(f"API (:{port}) 未响应: {exc}")
PY
    fi
}

# Never target unrelated processes that happen to be called MacPulse.
app_pids() {
    ps -axww -o uid=,pid=,comm= | awk -v u="$UID_NUM" -v app="$APP_BIN" -v build="$BUILD_BIN" -v mode="${1:-strict}" '
        { uid=$1; pid=$2; sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "") }
        $0==app || $0==build {
            if (uid != u) {
                if (mode=="starting") exit 75
                print "MacPulse is running in another session" > "/dev/stderr"; exit 1
            }
            print pid
        }'
}

wait_for_app_pids() {
    local i pids rc
    # A launchd child may briefly have the executable path before ps reports
    # the login UID. Retry only this read-only post-launch observation. The
    # preflight and stop paths must still reject foreign processes immediately.
    for ((i=0; i<50; i++)); do
        if pids="$(app_pids starting)"; then
            if [[ -n "$pids" ]]; then
                printf '%s\n' "$pids"
                return 0
            fi
        else
            rc=$?
            if [[ "$rc" != 75 ]]; then return "$rc"; fi
            if (( i == 49 )); then
                echo "MacPulse is running in another session" >&2
                return "$rc"
            fi
        fi
        sleep 0.1
    done
    return 124
}

wait_for_local_health() {
    local pids="$1"
    if [[ "${MACPULSE_SKIP_HEALTH_WAIT:-0}" == "1" ]]; then
        return 0
    fi
    if [[ "${MACPULSE_FORCE_HEALTH_WAIT:-0}" != "1" && "$(type -t launchctl 2>/dev/null || true)" == "function" ]]; then
        return 0
    fi
    if [[ "$(read_enable_local_api)" == "0" ]]; then
        sleep 1  # Nothing to ask. Give a failing start time to show.
        return 0
    fi
    local port first_pid check_pid=1
    port="$(read_api_port)"
    first_pid="$(awk '{print $1; exit}' <<< "$pids")"
    if [[ "${MACPULSE_FORCE_HEALTH_WAIT:-0}" == "1" ]]; then
        check_pid=0
    fi
    run_python3 - "$port" "${first_pid:-0}" "$check_pid" <<'PY' || true
import http.client, os, sys, time
port = int(sys.argv[1])
pid = int(sys.argv[2]) if sys.argv[2].isdigit() else 0
check_pid = sys.argv[3] == "1"
deadline = time.monotonic() + 3.0
while True:
    if check_pid and pid > 0:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        except PermissionError:
            pass
    c = None
    try:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=0.3)
        c.request("GET", "/health")
        r = c.getresponse()
        r.read()
        if r.status == 200:
            break
    except Exception:
        pass
    finally:
        if c is not None:
            try:
                c.close()
            except Exception:
                pass
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        break
    time.sleep(min(0.1, remaining))
PY
}

stop_if_loaded_or_running() {
    local rc=0 need_stop=0 pids=""
    if launchctl print "$TARGET" >/dev/null 2>&1; then
        need_stop=1
    else
        rc=$?
        if [[ "$rc" != 113 ]]; then
            echo "无法核实 LaunchAgent 状态 ($rc)" >&2
            return 1
        fi
    fi
    if [[ "$need_stop" -eq 0 ]]; then
        pids="$(app_pids)"
        if [[ -n "$pids" ]]; then
            need_stop=1
        fi
    fi
    if [[ "$need_stop" -eq 1 ]]; then
        cmd_stop
    fi
}

# Only a process that outlives the health wait counts. With KeepAlive a crash loop
# always has some recent PID, so look for the one seen first.
confirm_started() {
    local pids pid now rc=0
    pids="$(wait_for_app_pids)" || rc=$?
    if [[ "$rc" == 124 ]]; then
        echo "未检测到 MacPulse 启动" >&2
        return 1
    fi
    if [[ "$rc" != 0 ]]; then return "$rc"; fi
    wait_for_local_health "$pids"
    now="$(app_pids starting)" || now=""
    for pid in $pids; do
        if grep -Fxq "$pid" <<< "$now"; then
            echo "已启动 MacPulse (PID: $pids)"
            return 0
        fi
    done
    echo "MacPulse 启动后随即退出 (PID: $pids)，请查看 $ERR_LOG" >&2
    return 1
}

cmd_start() {
    local pids
    pids="$(app_pids)"
    if [[ -n "$pids" ]]; then
        echo "MacPulse 已在运行 (PID: $pids)"
        return 0
    fi
    if [[ -f "$LIVE_PLIST" ]]; then
        prepare_logs
        agent_plist migrate
        # A user quit may leave an idle job registered with its old settings.
        stop_if_loaded_or_running
        launchctl enable "$TARGET" 2>/dev/null || true
        launchctl bootstrap "$DOMAIN" "$LIVE_PLIST"
    else
        open "$APP_PATH"
    fi
    confirm_started
}

cmd_stop() {
    local job managed="" pids pid i rc loaded=0 bootout_ok=0
    if job="$(launchctl print "$TARGET" 2>/dev/null)"; then
        managed="$(awk '$1=="pid" && $2=="=" {print $3; exit}' <<< "$job")"
        loaded=1
        if launchctl bootout "$TARGET" 2>/dev/null; then bootout_ok=1; fi
    else
        rc=$?
        # 113 = service not found. Fail closed on domain/access errors.
        [[ "$rc" == 113 ]] || { echo "无法核实 LaunchAgent 状态 ($rc)" >&2; return 1; }
    fi
    pids="$(app_pids)"
    for pid in $pids; do
        # A successful bootout already sent SIGTERM to the managed process. After
        # a failed one it has to come from here: the clean exit that follows is
        # what keeps launchd (KeepAlive, SuccessfulExit=false) from restarting it.
        if [[ "$bootout_ok" == 0 || "$pid" != "$managed" ]]; then kill -TERM "$pid" 2>/dev/null || true; fi
    done
    for pid in $pids; do
        for ((i=0; i<50; i++)); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null && app_pids | grep -Fx "$pid" >/dev/null; then
            echo "MacPulse PID $pid 超时，强制停止" >&2
            # SIGKILL counts as a crash, so a job still loaded would be restarted.
            if (( loaded && ! bootout_ok )) && launchctl bootout "$TARGET" 2>/dev/null; then bootout_ok=1; fi
            kill -KILL "$pid" 2>/dev/null || true
            for ((i=0; i<20; i++)); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.1
            done
        fi
    done
    pids="$(app_pids)"
    if [[ -n "$pids" ]]; then echo "MacPulse 仍在运行 ($pids)，中止" >&2; return 1; fi
    if (( loaded )); then
        rc=0
        for ((i=0; i<=50; i++)); do
            if launchctl print "$TARGET" >/dev/null 2>&1; then
                rc=0
            else
                rc=$?
                if [[ "$rc" == 113 ]]; then
                    break
                fi
            fi
            # The process is gone, so an idle job that refused before can go too.
            if (( ! bootout_ok )) && launchctl bootout "$TARGET" 2>/dev/null; then bootout_ok=1; fi
            if (( i < 50 )); then
                sleep 0.1
            fi
        done
        if [[ "$rc" != 113 ]]; then
            echo "LaunchAgent 未在超时内完成卸载 ($rc)" >&2
            return 1
        fi
    fi
    echo "MacPulse 已停止"
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_build_install() {
    bash "$ROOT_DIR/v2/scripts/build_v2.sh" --install ${@+"$@"}
    cmd_start
}

cmd_install_agent() {
    local bootstrap=0
    if (( $# == 1 )) && [[ "$1" == "--bootstrap" ]]; then
        bootstrap=1
    elif (( $# > 0 )); then
        echo "未知参数: $*（install-agent 仅接受 --bootstrap）" >&2
        return 2
    fi
    plutil -lint "$REPO_PLIST"
    check_logs
    if [[ -L "$LIVE_PLIST" ]]; then
        echo "拒绝覆盖软链 plist" >&2
        return 1
    fi
    # Retire the old job first, while its own plist is still in place.
    if (( bootstrap )); then
        stop_if_loaded_or_running
        prepare_logs
    fi
    # 注意：复制到系统盘而非软链到外接盘 /Volumes/SN580X，确保开机登录阶段外接盘尚未挂载完成时 launchd 仍能正常加载
    agent_plist install
    echo "已安装 LaunchAgent 到: $LIVE_PLIST"
    if (( bootstrap )); then
        launchctl enable "$TARGET" 2>/dev/null || true
        launchctl bootstrap "$DOMAIN" "$LIVE_PLIST"
        echo "已加载到 gui/${UID_NUM}"
        confirm_started
    fi
}

cmd_sync_agent() {
    if [[ ! -f "$LIVE_PLIST" ]]; then
        echo "错误: $LIVE_PLIST 不存在" >&2
        exit 1
    fi
    plutil -lint "$LIVE_PLIST"
    agent_plist sync
    echo "已同步 $LIVE_PLIST -> $REPO_PLIST"
}

cmd_logs() {
    for f in "$OUT_LOG" "$ERR_LOG"; do
        echo "=== $f ==="
        if [[ -f "$f" && ! -L "$f" && ! -L "$LOG_DIR" ]]; then
            tail -n 50 "$f"
        else
            echo "(不存在)"
        fi
    done
}

case "${1:-status}" in
    start|stop|restart|build-install|install-agent|sync-agent) acquire_lock "$1" ;;
esac

case "${1:-status}" in
    status)        cmd_status ;;
    start)         cmd_start ;;
    stop)          cmd_stop ;;
    restart)       cmd_restart ;;
    build-install) shift; cmd_build_install "$@" ;;
    install-agent) shift; cmd_install_agent "$@" ;;
    sync-agent)    cmd_sync_agent ;;
    logs)          cmd_logs ;;
    -h|--help)
        sed -n '2,13p' "$0"
        ;;
    *)
        echo "未知命令: $1" >&2
        sed -n '2,13p' "$0" >&2
        exit 2
        ;;
esac
