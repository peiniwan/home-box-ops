---
name: home-box-ops
description: 运维一台低配 Linux 小盒子（电视盒子 / 树莓派 / 退役迷你主机）搭成的家庭服务器：Tailscale 远程接入与出口节点、Vaultwarden 密码库、PhotoPrism 相册、Syncthing 多设备同步、Samba 共享、aria2 下载机（自动改中文名 / 补中文字幕 / 内封 / 码率限制）、mihomo 代理、网页面板、定时任务（备份盘断电镜像、清理、设备巡检、掉电取证）、以及常驻在 Telegram 里的 Hermes AI 管家和纯命令行的备胎 pi（含 Telegram 话题分区：运维/告警/日报/下载）。用户说「家里没网了 / 盒子连不上 / 盒子起不来 / 数据没了 / 下个电影 / 手机看片卡 / 电视看不了 / 直播源失效 / 相册不显示 / 同步没反应 / 备份跑了吗 / 磁盘满了 / 面板打不开 / 帮我叫醒电脑 / 哪个节点快 / AI 不回话 / 消息发错话题」时使用。
---

# 低配家庭服务器（小盒子）运维

## 0. 先读参数，再动手

**每次会话开始，先找并读 `box.env`**（与本文件同级，或用户指定路径）。里面是这台机器唯一的真相：
地址、账号、路径、端口、通知目标。全部命令里的 `<BOX_IP>`、`<DATA_ROOT>` 之类占位符都从它替换。

```bash
cat box.env || echo "没有 box.env —— 先问用户要参数，不要猜"
```

**没有 `box.env` 就别开工。** 猜 IP、猜路径、猜密码是这类任务里最常见的翻车原因。

> 另外先扫一眼 **`docs/agent-notes.md`**：那里记的是「另一个 Agent 接手这份手册时会踩的坑」——
> 包括会把你自己锁在门外的操作、命令不通用、以及只有哪三种证据算证据。

参数含义见 `scripts/box.env.example`，关键几项：

| 变量 | 含义 | 典型值 |
| --- | --- | --- |
| `BOX_IP` | 盒子局域网地址 | `192.168.1.10` |
| `BOX_USER` | SSH 用户 | `root` |
| `LAN_CIDR` | 内网段 | `192.168.1.0/24` |
| `GATEWAY_IP` | 主路由 | `192.168.1.1` |
| `DATA_ROOT` | 数据盘挂载点 | `/mnt/data` |
| `BACKUP_ROOT` | 备份盘挂载点 | `/mnt/backup` |
| `MEDIA_DIR` | 影音落地目录 | `/mnt/data/share/media/movies` |
| `PANEL_PORT` | 面板端口 | `8765` |
| `TAILSCALE_IP` | 盒子的 tailnet 地址 | `100.64.0.10` |
| `TG_CHAT_ID` / `TG_THREAD_ID` | 通知目标 | 用户私聊 / 话题 |
| `MIHOMO_API` / `MIHOMO_SECRET` | 代理内核 API | `127.0.0.1:9090` |

---

## 1. 纪律（违反过的都出过事）

1. **改网络 / 存储 / 挂载之前必须备份**，并把**回滚命令**写进给用户的回复里。
   备份落 `<DATA_ROOT>/netbak/<变更名>-<日期>/`，不要落在系统盘根目录。
2. **一次只改一个变量。** 同时改网关和 DNS，你不知道是哪条修好的，也不知道是哪条搞坏的。
3. **生效靠租约、缓存、重启，不靠「应该生效了」。** 改完必须用真实工具的输出验证（`ss -tlnp`、`curl`、`systemctl is-active`、计数器），不接受「已改好」这种结论。
4. **会让全家上网行为变化的改动，先跟用户确认。** 其余自主执行，不要反复追问。
5. **数据只放 `DATA_ROOT`。** 系统盘（eMMC / TF 卡）通常只有 8G，写满就是全盘故障。
6. **断电/重启有固定姿势。** 关机用 `poweroff`，别拔电源；拔数据盘前必须关机（上面可能有 swapfile）。
7. **长时间任务不要挂在你的 shell 上。** 用 `systemd-run --unit=<名> --collect` 起，否则会话结束就被带走，表现是「日志停在中途、进程消失」。
8. **验证密钥永不回显。** 判有无用 `${VAR:+已设置}`，比一致性比哈希；凭据从 `.env` 内联取，不要先赋值再 echo。
9. **别整份读大 JSON。** 状态文件动辄几百 KB，用 `python3 -c` 只取需要的字段。
10. **改之前先确认没有另一个会话在改同一台机器。** 判据：`ps aux | grep -E 'agent|gateway'` 里有你不认识的进程、目标文件 mtime 比你刚读它时更新、`/etc` 下多出你没建的 unit。命中就先问用户。

---

## 2. 先确认你站在哪台机器上

| 现象 | 结论 |
| --- | --- |
| `hostname` 是盒子、`ip -4 addr` 里有 `BOX_IP` | **你就在盒子上**，直接本地执行，不用 SSH |
| `ssh <BOX_USER>@<BOX_IP>` 通 | 在别处，走 SSH |
| 局域网不通、但 `tailscale status` 里有盒子 | 不在家，走 Tailscale 地址 |

**SSH 模板**（只认公钥时最稳）：

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null <BOX_USER>@<BOX_IP> 'bash -s' <<'REMOTE'
<命令>
REMOTE
```

**连不上时先别怀疑盒子**：

```bash
ipconfig            # 或 ip addr —— 先确认本机在哪个网段
tailscale status    # 认准盒子的那一行，别看串本机自己的地址
```

> 实战教训：所有 `192.168.x.x` 探测超时，最常见的原因是**本机根本没连家里 WiFi**，不是盒子挂了。

---

## 3. 分模块入口

| 用户说的话 | 读这个 |
| --- | --- |
| 「装系统 / 换新盒子 / 怎么开始」 | `docs/install.md` |
| 「家里没网了 / 某个网站打不开 / 出口节点」 | `docs/network.md` |
| 「磁盘满了 / 备份跑了吗 / 备份盘没断电 / 换盘」 | `docs/storage-backup.md` |
| 「密码库打不开 / 换手机登不上 / 恢复演练」 | `docs/passwords.md` |
| 「相册不显示 / 标签太少 / 同步没反应 / 电视连不上共享盘」 | `docs/photos-sync.md` |
| 「下个电影 / 有字幕的 1080p / 下完没字幕 / 手机看片卡」 | `docs/media.md` |
| 「让电脑睡 / 定时叫醒 / 电脑没醒 / 唤醒没反应」 | `docs/pc-power.md` |
| 「AI 管家不回话 / 怎么让它干活 / 它挂了 / 消息发错话题」 | `docs/ai-agent.md` |
| 「面板打不开 / 想加个卡 / 流量数字不对」 | `docs/dashboard.md` |
| 「签到 / 积分 / 蹲价格 / 每日任务没跑」 | `docs/daily-tasks.md` |
| 「哪个节点快 / 帮我测速 / 看 YouTube 走哪条」 | `docs/proxy-speedtest.md` |
| 「电视看不了 / 直播源失效 / 频道列表空了 / 怎么更新源」 | `docs/iptv.md` |
| 「网盘 / 夸克 / 百度网盘 / 网盘空间满了」 | `docs/cloud-drive.md` |
| 「盒子起不来 / 数据没了 / 忘记密码 / 怎么恢复」 | `docs/disaster.md` |
| 「磁盘满了 / 定时任务没执行 / 通知没发出来」 | `docs/automation.md` |
| 任何报错、任何「上次是怎么修的」 | `docs/pitfalls.md` ← **优先查这里** |

---

## 4. 排障总顺序（照这个走，别乱猜）

1. **先分清范围**：全屋断 / 只有一台设备 / 只有一个服务。
   - 全屋断 → 先看主路由（WiFi 名字还在不在广播），**别默认是盒子**。
   - 只有一台 → 那台设备的网关/DNS/代理设置。
   - 只有一个服务 → 直接查那个服务。
2. **分层验证，从下往上**：物理/链路 → IP → DNS → 端口监听 → 应用层真实请求。
3. **只认端到端证据**：在目标机器上发真实 HTTP 请求（`curl -s -o /dev/null -w '%{http_code}'`），不要拿 ping、DNS 解析、进程存在当「能用」。
4. **结论必须带证据链**：时间戳、日志行、连接记录、计数器。说不清就是还没查清。
5. **改之前先看现状**：用户手上的手册、旧文档、自救卡片都只是线索，**现场核实**。经常能查出文档本身是错的。

---

## 5. 常用一行体检

```bash
# 系统
uptime; free -m; df -h / <DATA_ROOT>; sensors 2>/dev/null | head -5

# 常驻服务（按你实际装的替换）
systemctl --no-pager --failed
systemctl is-active docker tailscaled mihomo smbd syncthing aria2 2>/dev/null

# 端口（最容易被记错的东西）
ss -tlnp | grep -E ':(22|445|6800|8384|8765)\b'

# 代理内核
curl -s -H "Authorization: Bearer $MIHOMO_SECRET" "$MIHOMO_API/version"
curl -s -H "Authorization: Bearer $MIHOMO_SECRET" "$MIHOMO_API/proxies" | head -c 300

# 远程接入
tailscale status; tailscale serve status

# 磁盘健康
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT
cat /sys/bus/usb/devices/<BACKUP_USB>/authorized     # 0 = 备份盘已断电（正常）
```

---

## 6. 变更纪律（动手前默念）

- **备份**：`cp -a` 到 `<DATA_ROOT>/netbak/<名>-$(date +%Y%m%d-%H%M%S)/`。
- **预检**：改配置先跑语法检查（`mihomo -t` / `nginx -t` / `bash -n` / `python3 -m py_compile`）。
- **执行**：一次一处。
- **验证**：真实请求 + 端口 + 日志三样都看。
- **回滚**：把「怎么退回去」写进回复里，一行命令。

> 反例（踩过）：`nginx -T` 里能看到新配置，但端口没监听——因为只写了文件没 `reload`。
> 反例（踩过）：`systemctl enable --now` 对已在跑的服务**不会 reload**，配置改了等于没改。

---

## 7. 交付与沟通

- **先说结论，再上证据，最后说下一步。** 不要按排查顺序复述过程。
- **每个数字带主体**：「全屋合计 / 某台设备 / 某个应用」，别让用户以为顺手的数字说的是他问的那件事。
- **给推荐并说明代价**。例：「关掉相册能省 130M 内存，代价是没有相册了」。
- **耗时换成人的单位**：`45秒` / `20分36秒` / `2小时1分`，不要丢裸秒数。
- **中间过程超过一两分钟先吱一声**：正在做什么 + 已经拿到的数字 + 大概还要多久。
- **自己造成的故障照实说**：「我重启时踩到了这个雷，已修好，期间断了 40 秒」。
- **同一台机器上的只读检查合并成一条命令跑**，逐条等待会让用户觉得卡死。

---

## 8. 坑快查（完整版在 `docs/pitfalls.md`）

| 症状 | 第一判据 |
| --- | --- |
| 备份跑完但盘没断电 | `systemctl status mnt-backup.mount` —— fstab 生成的挂载单元会和裸 `umount` 打架 |
| 备份盘文件系统变脏 | 断电前有没有 `sync` + `blockdev --flushbufs` + 等 3 秒 |
| 下载显示 0 B/s 但不是死种 | 前 10 分钟本来就慢，BT 冷启动；看 `tellActive` 的实际速度 |
| 下完了但文件名还是英文 | 映射表里没写、或者 `.aria2` 控制文件还在（表示还在下） |
| 手机看片一直转圈 | 算码率：`体积×8÷时长`，超过链路上限就必然卡 |
| 字幕不生效 | 是通过 HTTP 播的？外挂字幕只在本地文件场景自动加载 |
| 相册新照片不出现 | 索引任务没跑；`files.created_at` 比文件 mtime 可信 |
| 同步卡在 0.2 MB/s | 走了中继而不是局域网直连，先暂停 |
| 面板整片显示 `—` | 先查后端调宿主 API 的鉴权头，别先怀疑数据源 |
| 容器访问宿主 IP 超时 | macvlan 隔离，只能走影子网卡地址 |
| 定时任务没执行 | `systemctl list-timers` + `journalctl -u <unit>`，别只看文件在不在 |
| 系统盘慢慢变满 | logrotate 指向了不存在的目录，轮转静默跳过 |
| 日志里时间戳乱序 | 盒子通常没有 RTC 电池，开机前几分钟靠 NTP 校正 |
| 重启原因不明 | `dmesg \| grep -E 'recovery complete\|orphan inodes'` —— 有 = 上次是脏断电 |

---

## 9. 严禁

- ❌ 不要为了「马上生效」强推设备下线、重启主路由。
- ❌ 不要在没有备份的情况下改 `/etc/fstab`、`/etc/network`、docker 的容器定义。
- ❌ 不要用 `docker restart` 让 `-e` 环境变量生效（必须重建容器）。
- ❌ 不要 `mkfs`、不要 `rm -rf` 用户数据目录、不要动不认识的 USB 设备节点。
- ❌ 不要把密码写进脚本、文档、对话或日志。
- ❌ 不要在 2G 内存的机器上同时跑「全量索引 + 重建容器 + 大文件传输」。
- ❌ 不协助绕过所在地法律限制、平台风控或验证码；不提供订阅、节点、影视资源、直播源、网盘分享链接。
- ❌ 涉及他人权利的操作（下载/转存/分发影视、转发 IPTV、批量抓取），先确认用户有权使用；说不清就停手并说明原因。
