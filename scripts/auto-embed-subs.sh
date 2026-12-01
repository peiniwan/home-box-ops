#!/usr/bin/env bash
# auto-embed-subs.sh —— 发现有外挂字幕但视频里没有中文字幕轨，就内封进去
#
# 为什么要内封：VLC 通过 HTTP 播放时不会去服务器找同名 .srt，
# 自动挂载只对本地文件有效。内封后 HTTP / DLNA / SMB / 手机任何方式都有字幕。
#
# cron: */10 * * * * /usr/local/sbin/auto-embed-subs.sh >/dev/null 2>&1
#
# 防呆（都是踩过的）:
#   flock            防两个实例撞车
#   .aria2 存在      说明还在下
#   -mmin -1         刚写好的文件可能是半截
#   .tmp-embed.mkv   上一次正在做
#   .embed-failed    失败过就别反复重试同一部

set -uo pipefail

ENVF="${BOX_ENV:-/etc/home-box/box.env}"
[ -f "$ENVF" ] && . "$ENVF"
: "${MEDIA_DIR:=/mnt/data/share/media/movies}"
: "${SHARE_USER:=share}"
: "${LOG_DIR:=/mnt/data/logs}"
: "${PLAYLIST_GEN:=}"

LOG="$LOG_DIR/auto-embed.log"
mkdir -p "$LOG_DIR"
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

exec 9>/var/lock/auto-embed.lock
flock -n 9 || { log "skip: another instance running"; exit 0; }

[ -d "$MEDIA_DIR" ] || exit 0
command -v ffmpeg  >/dev/null || { log "ERROR: 没有 ffmpeg";  exit 1; }
command -v ffprobe >/dev/null || { log "ERROR: 没有 ffprobe"; exit 1; }

has_chinese_sub() {
    ffprobe -v error -select_streams s \
        -show_entries stream_tags=language \
        -of csv=p=0 "$1" 2>/dev/null | tr -d ' ' | grep -Eqi '^(chi|zho|zh)'
}

changed=0

while IFS= read -r -d '' f; do
    base="${f%.*}"
    dir="$(dirname "$f")"
    name="$(basename "$f")"

    [ -f "$f.aria2" ] && continue                       # 还在下
    [ -f "$base.embed-failed" ] && continue             # 失败过，不重试
    [ -f "$dir/.tmp-embed.mkv" ] && continue            # 上一轮还没做完
    find "$f" -maxdepth 0 -mmin -1 | grep -q . && continue   # 刚写完，可能不完整

    has_chinese_sub "$f" && continue                    # 已经有中文轨

    sub=""
    for cand in "$base.srt" "$base.ass" "$base.ssa" "$base.SRT" "$base.ASS"; do
        [ -f "$cand" ] && { sub="$cand"; break; }
    done
    [ -z "$sub" ] && continue

    # 剥掉 UTF-8 BOM，部分播放器识别异常
    clean="$base.clean.srt"
    case "${sub##*.}" in
        srt|SRT)
            sed '1s/^\xEF\xBB\xBF//' "$sub" >"$clean" 2>/dev/null || cp -f "$sub" "$clean"
            src="$clean"
            ;;
        *)  src="$sub" ;;   # ass/ssa 保持原样，-c:s copy
    esac

    tmp="$dir/.tmp-embed.mkv"
    log "embed: $name <- $(basename "$sub")"
    if ffmpeg -nostdin -y -v error -i "$f" -i "$src" \
        -map 0:v -map 0:a? -map 1 -c copy -c:s copy \
        -metadata:s:s:0 language=chi -metadata:s:s:0 title="简体中文" \
        "$tmp" >>"$LOG" 2>&1; then

        target="$MEDIA_DIR/$(basename "$base").mkv"
        # 同分区 rename，别 mv 到 /tmp（tmpfs 会满）
        if [ "$f" != "$target" ]; then
            mv -f "$f" "$dir/.old-$name"
        fi
        mv -f "$tmp" "$target"
        rm -f "$dir/.old-$name" "$clean" 2>/dev/null
        chown "$SHARE_USER:$SHARE_USER" "$target" 2>/dev/null
        log "ok: $(basename "$target")"
        changed=1
    else
        rm -f "$tmp" "$clean" 2>/dev/null
        touch "$base.embed-failed"
        log "FAILED: $name（已打标记，不再重试；修好后删掉 $base.embed-failed）"
    fi
done < <(find "$MEDIA_DIR" -maxdepth 2 -type f \
            \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.avi' -o -iname '*.ts' \) -print0)

# 只在真封了字幕时才刷播放列表，避免无意义地改 mtime
if [ "$changed" = "1" ] && [ -n "$PLAYLIST_GEN" ] && [ -x "$PLAYLIST_GEN" ]; then
    "$PLAYLIST_GEN" >/dev/null 2>&1 && log "playlist refreshed"
fi

exit 0
