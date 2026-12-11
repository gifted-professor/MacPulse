#!/usr/bin/env bash
# MacPulse 本地服务与 LaunchAgent 管理脚本
#
# 用法:
#   service/macpulse-service.sh status         查看进程、内存占用、安装版本、LaunchAgent 与额度缓存状态
#   service/macpulse-service.sh start          启动 /Applications/MacPulse.app
#   service/macpulse-service.sh stop           优雅停止 MacPulse 进程
#   service/macpulse-service.sh restart        重启 /Applications/MacPulse.app
#   service/macpulse-service.sh build-install  重新编译 v2 并安装到 /Applications/MacPulse.app 后启动
#   service/macpulse-service.sh install-agent  将 service/ 下的 plist 同步安装到 ~/Library/LaunchAgents/
#   service/macpulse-service.sh sync-agent     将 ~/Library/LaunchAgents/ 当前 plist 同步回本仓库 service/
#   service/macpulse-service.sh logs           查看标准输出与错误日志

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LABEL="com.giftedprofessor.macpulse"
APP_PATH="/Applications/MacPulse.app"
APP_BIN="$APP_PATH/Contents/MacOS/MacPulse"
BUILD_BIN="$ROOT_DIR/build/v2/MacPulse.app/Contents/MacOS/MacPulse"
REPO_PLIST="$SCRIPT_DIR/${LABEL}.plist"
LIVE_PLIST="$HOME/Library/LaunchAgents/${LABEL}.plist"
OUT_LOG="/tmp/macpulse.out.log"
ERR_LOG="/tmp/macpulse.err.log"
QUOTA_CACHE="$HOME/.claude/macpulse_quota_cache.json"
UID_NUM="$(id -u)"

cmd_status() {
    echo "=== MacPulse 运行状态 ==="
    local pid
    pid="$(pgrep -x MacPulse | head -n 1 || true)"
    if [[ -n "$pid" ]]; then
        ps -p "$pid" -o pid=,ppid=,pcpu=,rss=,etime=,comm=
        footprint -p "$pid" 2>/dev/null | grep -E "Footprint:|Malloc Small|IOSurface" | head -n 4 || true
    else
        echo "进程未运行"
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
    if [[ -f "$LIVE_PLIST" ]]; then
        echo "系统已启用: $LIVE_PLIST"
        if diff -q "$REPO_PLIST" "$LIVE_PLIST" >/dev/null 2>&1; then
            echo "  与仓库 service/$(basename "$REPO_PLIST") 一致"
        else
            echo "  警告: 与仓库 service/$(basename "$REPO_PLIST") 存在差异（可用 sync-agent 或 install-agent 对齐）"
        fi
    else
        echo "系统未启用开机自启 ($LIVE_PLIST 不存在)"
    fi
    launchctl list 2>/dev/null | grep -i macpulse || echo "  (launchctl 未见常驻项)"

    echo ""
    echo "=== 用户偏好设置 ($LABEL) ==="
    defaults read "$LABEL" 2>/dev/null || echo "(尚未写入偏好设置)"

    echo ""
    echo "=== AI 额度缓存 ==="
    if [[ -f "$QUOTA_CACHE" ]]; then
        ls -lh "$QUOTA_CACHE"
    else
        echo "(无缓存文件: $QUOTA_CACHE)"
    fi
}

cmd_start() {
    if pgrep -x MacPulse >/dev/null 2>&1; then
        echo "MacPulse 已在运行 (PID: $(pgrep -x MacPulse | tr '\n' ' '))"
        return 0
    fi
    open "$APP_PATH"
    sleep 1
    echo "已启动 MacPulse (PID: $(pgrep -x MacPulse | head -n 1 || echo 'starting'))"
}

cmd_stop() {
    if pgrep -x MacPulse >/dev/null 2>&1; then
        pkill -x MacPulse || true
        sleep 0.4
        echo "已停止 MacPulse"
    else
        echo "MacPulse 当前未运行"
    fi
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_build_install() {
    bash "$ROOT_DIR/v2/scripts/build_v2.sh" --install
    cmd_start
}

cmd_install_agent() {
    plutil -lint "$REPO_PLIST"
    mkdir -p "$HOME/Library/LaunchAgents"
    # 注意：复制到系统盘而非软链到外接盘 /Volumes/SN580X，确保开机登录阶段外接盘尚未挂载完成时 launchd 仍能正常加载
    cp -f "$REPO_PLIST" "$LIVE_PLIST"
    echo "已安装 LaunchAgent 到: $LIVE_PLIST"
    if [[ "${1:-}" == "--bootstrap" ]]; then
        launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
        launchctl bootstrap "gui/${UID_NUM}" "$LIVE_PLIST"
        echo "已加载到 gui/${UID_NUM}"
    fi
}

cmd_sync_agent() {
    if [[ ! -f "$LIVE_PLIST" ]]; then
        echo "错误: $LIVE_PLIST 不存在" >&2
        exit 1
    fi
    plutil -lint "$LIVE_PLIST"
    cp -f "$LIVE_PLIST" "$REPO_PLIST"
    echo "已同步 $LIVE_PLIST -> $REPO_PLIST"
}

cmd_logs() {
    for f in "$OUT_LOG" "$ERR_LOG"; do
        echo "=== $f ==="
        if [[ -f "$f" ]]; then
            tail -n 50 "$f"
        else
            echo "(不存在)"
        fi
    done
}

case "${1:-status}" in
    status)        cmd_status ;;
    start)         cmd_start ;;
    stop)          cmd_stop ;;
    restart)       cmd_restart ;;
    build-install) cmd_build_install ;;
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
