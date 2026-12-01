#!/usr/bin/env bash
# notify.sh —— 往 Telegram 发一条消息，并且保证「发了」= 真发了
#
# 用法:
#   notify.sh "文本"                 发一条
#   notify.sh -q "文本"              静默（只返回退出码）
#   notify.sh --test                 只查身份，不打扰用户
#   notify.sh --retry-pending        重发待补发队列（排进 cron/timer）
#
# 退出码: 0 已送达 / 3 失败（已写待补发） / 2 参数或配置缺失
#
# 为什么不用 `curl ... || true` 然后写「已发送」：
#   代理抖一下 curl 就静默失败，脚本照样记成功，用户当天收不到、隔天才来问。
#   所以这里必须校验返回体里的 "ok":true —— HTTP 200 不算数。

set -uo pipefail

ENVF="${BOX_ENV:-/etc/home-box/box.env}"
[ -f "$ENVF" ] && . "$ENVF"
: "${LOG_DIR:=/mnt/data/logs}"
: "${TG_PROXY:=}"
: "${TG_CHAT_ID:=}"
: "${TG_THREAD_ID:=}"
PENDING_DIR="$LOG_DIR/notify-pending"
LOG="$LOG_DIR/notify.log"
mkdir -p "$PENDING_DIR" "$LOG_DIR"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

TOKEN="${TG_TOKEN:-}"
if [ -z "$TOKEN" ]; then
    # 兼容：从常见的 .env 里取，别把 token 写进本脚本
    for f in /etc/home-box/tg.env /mnt/data/app/agent/.env "$HOME/.agent/.env"; do
        [ -f "$f" ] || continue
        TOKEN="$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$f" | head -1 | tr -d '"'"'"'\r')"
        [ -n "$TOKEN" ] && break
    done
fi

[ -n "$TOKEN" ]      || { echo "缺少 TG_TOKEN" >&2; exit 2; }
[ -n "$TG_CHAT_ID" ] || { echo "缺少 TG_CHAT_ID" >&2; exit 2; }

api() { echo "https://api.telegram.org/bot${TOKEN}/$1"; }

# 有代理就带上，没有就直连（境外环境直连更快）
curl_args=(-s -m 25)
[ -n "$TG_PROXY" ] && curl_args+=(-x "$TG_PROXY")

send() {
    local text="$1" resp
    local args=("${curl_args[@]}" "$(api sendMessage)" \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${text}" \
        --data-urlencode "disable_web_page_preview=true")
    [ -n "$TG_THREAD_ID" ] && args+=(--data-urlencode "message_thread_id=${TG_THREAD_ID}")

    resp="$(curl "${args[@]}" 2>&1)"
    if printf '%s' "$resp" | grep -q '"ok":true'; then
        log "sent: $(printf '%s' "$text" | head -1)"
        return 0
    fi
    log "FAILED: $(printf '%s' "$resp" | head -c 300)"
    return 3
}

queue_pending() {
    local f="$PENDING_DIR/$(date +%s)-$RANDOM.txt"
    printf '%s\n' "$1" >"$f"
    log "queued pending: $f"
}

retry_pending() {
    local f ok=0 bad=0
    shopt -s nullglob
    for f in "$PENDING_DIR"/*.txt; do
        if send "$(cat "$f")"; then rm -f "$f"; ok=$((ok+1)); else bad=$((bad+1)); fi
    done
    echo "补发: 成功 $ok / 失败 $bad"
    [ "$bad" -eq 0 ]
}

quiet=0
case "${1:-}" in
    --test)
        curl "${curl_args[@]}" "$(api getMe)" | head -c 300; echo
        exit 0 ;;
    --retry-pending)
        retry_pending; exit $? ;;
    -q)
        quiet=1; shift ;;
esac

msg="${1:-}"
[ -z "$msg" ] && { echo "用法: $0 [-q] \"文本\" | --test | --retry-pending" >&2; exit 2; }

if send "$msg"; then
    [ "$quiet" = "1" ] || echo "已送达"
    exit 0
else
    queue_pending "$msg"
    [ "$quiet" = "1" ] || echo "发送失败，已记入待补发队列（$PENDING_DIR）" >&2
    exit 3
fi
