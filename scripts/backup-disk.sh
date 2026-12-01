#!/usr/bin/env bash
# backup-disk.sh —— 备份盘上电 / 安全断电 / 查状态
#
# 用法:
#   backup-disk.sh status          看现在是不是断电状态
#   backup-disk.sh on              上电并挂载
#   backup-disk.sh off             安全断电（有守卫，永不硬拔）
#   backup-disk.sh off --force     占着盘时仍尝试（依然先 sync + 卸载，卸不掉就放弃）
#
# 退出码: 0 正常 / 10 需要人确认 / 20 拒绝执行 / 1 出错
#
# 设计要点（踩过的坑，别改）:
#   1. 断电前必须 sync + blockdev --flushbufs + sleep 3；
#      直接 echo 0 会截断 USB 桥缓存里的 journal，上电后文件系统变脏。
#   2. fstab 条目会被 systemd 生成为 <mount>.mount 单元，裸 umount 会被它拉回来，
#      所以卸载走 systemctl stop。
#   3. 镜像服务在 active 或 activating 时一律拒绝断电（oneshot 跑起来是 activating）。

set -uo pipefail

ENVF="${BOX_ENV:-/etc/home-box/box.env}"
if [ -f "$ENVF" ]; then . "$ENVF"; fi

: "${BACKUP_ROOT:=/mnt/backup}"
: "${BACKUP_USB:=1-1}"
: "${MIRROR_UNIT:=mirror.service}"
: "${LOG_DIR:=/var/log}"
: "${BUSY_BYTES:=65536}"

USB_AUTH="/sys/bus/usb/devices/${BACKUP_USB}/authorized"
MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$BACKUP_ROOT" 2>/dev/null || echo '')"
LOG="$LOG_DIR/backup-disk.log"

log() {
    mkdir -p "$LOG_DIR" 2>/dev/null
    printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null
}

die() { echo "ERROR: $*" >&2; log "ERROR: $*"; exit 1; }

[ -e "$USB_AUTH" ] || die "找不到 $USB_AUTH —— 检查 BACKUP_USB 是否写对（ls /sys/bus/usb/devices/）"

powered() { [ "$(cat "$USB_AUTH")" = "1" ]; }

mounted() { mountpoint -q "$BACKUP_ROOT"; }

disk_of_mount() {
    local src
    src="$(findmnt -no SOURCE "$BACKUP_ROOT" 2>/dev/null)" || return 1
    lsblk -no PKNAME "$src" 2>/dev/null | head -1
}

# 读 /proc/diskstats 两次，估算这块盘的吞吐（字节/秒）
io_rate() {
    local dev="$1" a b i
    [ -n "$dev" ] || { echo 0; return; }
    read_sectors() {
        awk -v d="$1" '$3==d {print $6+$10}' /proc/diskstats 2>/dev/null || echo 0
    }
    a="$(read_sectors "$dev")"
    sleep 2
    b="$(read_sectors "$dev")"
    i=$(( (b - a) * 512 / 2 ))
    [ "$i" -lt 0 ] && i=0
    echo "$i"
}

status() {
    local p m d
    powered && p="上电" || p="断电"
    mounted && m="已挂载" || m="未挂载"
    d="$(disk_of_mount)"
    echo "备份盘: $p / $m"
    echo "  USB 节点      : $BACKUP_USB ($(cat "$USB_AUTH"))"
    echo "  挂载点        : $BACKUP_ROOT"
    echo "  设备          : ${d:-未识别}"
    if mounted; then
        df -h "$BACKUP_ROOT" | tail -1
        echo "  当前读写      : $(io_rate "$d") B/s"
    fi
    if systemctl is-active --quiet "$MIRROR_UNIT" 2>/dev/null; then
        echo "  镜像任务      : running（此时不会执行 off）"
    fi
    if [ -n "$MOUNT_UNIT" ] && systemctl is-active --quiet "$MOUNT_UNIT" 2>/dev/null; then
        echo "  systemd 单元  : $MOUNT_UNIT active"
    fi
    return 0
}

do_on() {
    if powered; then
        echo "已经上电"
    else
        echo 1 >"$USB_AUTH" || die "上电失败（需要 root）"
        log "power on"
    fi

    # 设备节点出现要等一会儿
    local i dev
    for i in $(seq 1 20); do
        dev="$(blkid -L "$BACKUP_LABEL" 2>/dev/null)" || true
        [ -n "${dev:-}" ] && break
        sleep 1
    done

    if mounted; then
        echo "已挂载：$BACKUP_ROOT"
        return 0
    fi

    if [ -n "$MOUNT_UNIT" ] && systemctl start "$MOUNT_UNIT" 2>/dev/null; then
        :
    else
        mount "$BACKUP_ROOT" || die "挂载失败，检查 fstab 和卷标"
    fi

    mounted && { echo "挂载完成"; log "mounted $BACKUP_ROOT"; return 0; }
    die "挂载后仍不可见"
}

do_off() {
    local force="${1:-}"

    # 守卫 1：镜像任务在跑
    if systemctl is-active --quiet "$MIRROR_UNIT" 2>/dev/null \
       || systemctl is-activating --quiet "$MIRROR_UNIT" 2>/dev/null; then
        echo "拒绝：$MIRROR_UNIT 正在运行（active/activating）。等它结束再断电。" >&2
        log "refuse off: mirror busy"
        return 20
    fi

    if ! powered; then
        echo "已经是断电状态"
        log "off: already off"
        return 0
    fi

    if mounted; then
        # 守卫 2：有进程占用或吞吐偏高 → 要人确认
        local users rate dev
        users="$(fuser -m "$BACKUP_ROOT" 2>/dev/null | tr -s ' ')"
        dev="$(disk_of_mount)"
        rate="$(io_rate "$dev")"

        if [ "$force" != "--force" ]; then
            if [ -n "$users" ]; then
                echo "需要确认：有进程占用 $BACKUP_ROOT（PID:$users）" >&2
                log "need confirm: pid $users"
                return 10
            fi
            if [ "$rate" -gt "$BUSY_BYTES" ]; then
                echo "需要确认：读写约 ${rate} B/s（> $BUSY_BYTES）" >&2
                log "need confirm: rate $rate"
                return 10
            fi
        fi

        sync
        dev="$(findmnt -no SOURCE "$BACKUP_ROOT" 2>/dev/null)"
        [ -n "$dev" ] && blockdev --flushbufs "$dev" 2>/dev/null

        if [ -n "$MOUNT_UNIT" ] && systemctl stop "$MOUNT_UNIT" 2>/dev/null; then
            :
        else
            umount "$BACKUP_ROOT" 2>/dev/null || umount -l "$BACKUP_ROOT" 2>/dev/null
        fi

        if mounted; then
            echo "拒绝：卸载失败，不执行断电。" >&2
            log "refuse off: umount failed"
            return 20
        fi

        # 关键：给 USB 桥自己的缓存留时间
        sleep 3
    fi

    echo 0 >"$USB_AUTH" || die "断电失败（需要 root）"
    echo "已断电：$BACKUP_ROOT 从系统中消失"
    log "power off"
    return 0
}

cmd="${1:-status}"; shift || true
case "$cmd" in
    status) status ;;
    on)     do_on ;;
    off)    do_off "${1:-}"; rc=$?; exit $rc ;;
    *)      echo "用法: $0 {status|on|off [--force]}"; exit 1 ;;
esac
