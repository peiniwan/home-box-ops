#!/usr/bin/env bash
# movie-rename.sh —— 下载完成后按映射表改中文名、拍平子目录、刷新播放列表
#
# 映射表每行：英文名片段|中文名（不含扩展名）
#   Dune Part Two 2024 1080p WEB-DL|沙丘2 (2024) 1080p
#
# 为什么是「下完再改」而不是「下载时改名」：
#   BT 种里的文件名由种子决定，改 name 会改 info_hash，直接连不上 peer。
#
# 部署: 复制到 /usr/local/sbin/，cron */2 * * * *
#   */2 * * * * /usr/local/sbin/movie-rename.sh >/dev/null 2>&1

set -uo pipefail

ENVF="${BOX_ENV:-/etc/home-box/box.env}"
[ -f "$ENVF" ] && . "$ENVF"
: "${MEDIA_DIR:=/mnt/data/share/media/movies}"
: "${SHARE_USER:=share}"
: "${RENAME_MAP:=/mnt/data/app/aria2/rename.map}"
: "${LOG_DIR:=/mnt/data/logs}"
: "${PLAYLIST_GEN:=}"

LOG="$LOG_DIR/movie-rename.log"
mkdir -p "$LOG_DIR"
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

[ -d "$MEDIA_DIR" ] || exit 0
[ -f "$RENAME_MAP" ] || exit 0

changed=0

# 判断文件是否还在下载：同名 .aria2 控制文件存在就是没下完
downloading() { [ -f "$1.aria2" ]; }

rename_one() {
    local src="$1" want="$2" ext target
    ext="${src##*.}"
    target="$MEDIA_DIR/${want}.${ext}"
    [ "$src" = "$target" ] && return 1
    [ -e "$target" ] && { log "skip（目标已存在）: $(basename "$target")"; return 1; }
    mv -f "$src" "$target" || { log "FAILED mv: $src"; return 1; }
    chown "$SHARE_USER:$SHARE_USER" "$target" 2>/dev/null
    chmod 644 "$target" 2>/dev/null
    log "rename: $(basename "$src") -> $(basename "$target")"
    return 0
}

while IFS='|' read -r key want; do
    # 去空行、注释、首尾空白
    case "$key" in ''|\#*) continue ;; esac
    key="$(printf '%s' "$key" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    want="$(printf '%s' "$want" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [ -z "$key" ] || [ -z "$want" ]; then continue; fi

    # 在媒体目录两层内找匹配的文件
    while IFS= read -r -d '' f; do
        downloading "$f" && continue
        rename_one "$f" "$want" && changed=1
    done < <(find "$MEDIA_DIR" -maxdepth 2 -type f -iname "*${key}*" \
                \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.avi' -o -iname '*.ts' \) -print0)
done <"$RENAME_MAP"

# 拍平：把子目录里的视频挪到主目录，删空目录
while IFS= read -r -d '' d; do
    find "$d" -maxdepth 1 -type f \
        \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.avi' -o -iname '*.ts' \) -print0 \
    | while IFS= read -r -d '' f; do
        downloading "$f" && continue
        base="$(basename "$f")"
        [ -e "$MEDIA_DIR/$base" ] && continue
        mv -f "$f" "$MEDIA_DIR/$base" && {
            chown "$SHARE_USER:$SHARE_USER" "$MEDIA_DIR/$base" 2>/dev/null
            changed=1
        }
    done
    # 只在目录空了才删，别动还有东西的
    rmdir "$d" 2>/dev/null && log "rmdir: $(basename "$d")"
done < <(find "$MEDIA_DIR" -mindepth 1 -maxdepth 1 -type d -print0)

if [ "$changed" = "1" ] && [ -n "$PLAYLIST_GEN" ] && [ -x "$PLAYLIST_GEN" ]; then
    "$PLAYLIST_GEN" >/dev/null 2>&1 && log "playlist refreshed"
fi

exit 0
