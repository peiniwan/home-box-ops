# 存储与备份：让备份盘每天只醒来两分钟

> 这套方案里唯一不能省的部分。相册丢了可以再攒，密码库丢了就没了。

---

## 1. 盘位规划

```
系统盘（eMMC / TF / 小 SSD）   只放系统 + 容器镜像
数据盘 <DATA_ROOT>             SSD / 移动硬盘，天天读写
备份盘 <BACKUP_ROOT>           旧硬盘，平时断电，每天凌晨上电一次
```

**为什么不用 RAID1**：这套硬件的瓶颈在 USB 和 CPU，软 RAID 重建一次要一天，期间还更脆。
一颗随时可以拔走的、物理断开的备份盘，对勒索病毒和误删的防御力比 RAID 高得多。

---

## 2. 备份盘「逻辑断电」

### 原理

USB 设备的供电可以单独控制：

```bash
echo 0 > /sys/bus/usb/devices/<BACKUP_USB>/authorized   # 断电（系统里看不见这块盘）
echo 1 > /sys/bus/usb/devices/<BACKUP_USB>/authorized   # 上电
```

`<BACKUP_USB>` 是 USB 拓扑地址（形如 `1-1`），用 `lsusb -t` 或 `ls /sys/bus/usb/devices/` 找。

**效果**：24 小时里有 23 小时 58 分钟，这块盘在内核里根本不存在。勒索病毒扫不到，误操作删不到。

> 🔴 **只碰你确认过的那个 USB 口**。认错口会把正在用的数据盘断电，正在跑的 swap 立刻 I/O 雪崩。

### 断电顺序（踩过，别省）

```bash
sync                      # 强制缓存落盘
blockdev --flushbufs /dev/sdX
umount <BACKUP_ROOT>      # 卸载
sleep 3                   # 等 USB 桥自己的缓存也排空
echo 0 > /sys/bus/usb/devices/<BACKUP_USB>/authorized
```

**顺序错了会怎样**：USB 桥缓存里的 journal / superblock 被硬切断 → 上电后 `JBD2 I/O error`，
文件系统变脏。数据通常不坏，但要 `e2fsck` 修，而且你会以为盘坏了。

> 脚本见 `scripts/backup-disk.sh`，它把这套顺序、守卫、幂等都写死了。**不要绕过它手敲 `echo 0`。**

### 两个守卫（脚本里已有）

1. **镜像任务在跑（`active` 或 `activating`）时拒绝断电。**
   注意 oneshot 服务启动后状态是 `activating`，只判 `active` 会误放行。
2. **有进程占着盘、或读写速度 > 64KB/s 时，返回「需要确认」**，让调用方二次确认。
   二次确认也**不跳过** sync/umount —— 卸不掉就放弃，永不硬拔。

### 挂载点被 systemd 抢回去

症状：日志显示 umount 成功，但盘还挂着；断电脚本拒绝执行，盘挂了一整天。

原因：fstab 里的条目会被 systemd 生成 `mnt-backup.mount` 单元，裸 `umount` 之后它会把挂载**拉回来**。

```bash
systemctl status mnt-backup.mount      # 一看就知道
systemctl stop mnt-backup.mount        # 卸载走它，别用 umount
systemctl start mnt-backup.mount       # 挂载也走它
```

> 卸载失败时要把占用进程记进日志（`fuser -m` / `lsof`），因为 oneshot 服务的 journal 可能一条不留。

### 另一个坑：断电写在脚本最后一行

如果断电动作只写在 wrapper 脚本末尾，服务被 kill 或超时就不会执行 → 盘挂一整天。

修法：给镜像服务加

```ini
ExecStopPost=-/usr/local/sbin/backup-disk.sh off
```

`-` 表示失败也继续，`off` 本身幂等（已经断了就什么都不做）。

---

## 3. 夜间镜像

### 半夜这两分钟到底发生了什么

一次完整的夜间备份就一条链，全部由 systemd timer 触发，不需要人参与：

```
03:00  mirror.timer 触发 mirror.service（oneshot，随机延后 0~5 分钟）
  │
  ├─ ExecStart  backup-disk.sh on
  │               echo 1 > authorized        盘上电
  │               等设备节点出现（最多 20 秒）
  │               systemctl start mnt-backup.mount
  │
  ├─ ExecStart  mirror.sh
  │               rsync -aHAX --delete --delete-excluded  (几十分钟，看数据量)
  │               周日那次额外带 --checksum（逐字节核对，一轮几小时）
  │
  └─ ExecStopPost  backup-disk.sh off          ← 不管服务是正常结束、超时还是被 kill，都会执行
                  sync → blockdev --flushbufs → stop mnt-backup.mount → sleep 3 → echo 0
  │
  磁盘从系统里消失，直到第二天 03:00
```

三个关键点：

1. **断电挂在 `ExecStopPost`，不写在脚本最后一行。**
   写在最后一行的话，服务被 kill 或超时就不会执行，盘会挂一整天（踩过）。
2. **只在一个上电窗口里干完所有事。**
   校验不要再单独排一个 timer —— 实测「镜像 04:16 结束、校验 04:20 开始」，刚断的盘 4 分钟又被拉起来，
   而且校验要跑两轮。改成周日那次镜像自己带 `--checksum`。
3. **中途有人要看文件怎么办？** 手动 `backup-disk.sh on` 上电，用完 `off`。
   别去 `echo 1 > authorized` 绕过脚本——守卫和 flush 都没了。

```bash
rsync -aHAX --delete --delete-excluded "${EXC[@]}" <DATA_ROOT>/ <BACKUP_ROOT>/
```

- `-aHAX`：保留权限、硬链接、扩展属性（相册和容器数据需要）。
- `--delete`：让备份盘跟源保持一致（源删了备份也删）。
- `--delete-excluded`：**新加的排除项会在备份盘上真删**（源还在）—— 加规则前必须先干跑。

### 排除规则怎么写

先看一次分布，再动手：

```bash
backup-disk.sh on
rsync -n --delete --delete-excluded "${EXC[@]}" <DATA_ROOT>/ <BACKUP_ROOT>/ \
  | grep '^\*deleting' | awk -F/ '{print $2"/"$3}' | sort | uniq -c | sort -rn | head -30
```

典型的该排除项（都是能重建的）：

| 排除 | 为什么 | 实测省下 |
| --- | --- | --- |
| 相册缩略图缓存 | 十几万个小文件，重建只要一次索引 | 13 G / 13.4 万文件 |
| `node_modules` / 包管理器缓存 | 能重装 | 700 M+ |
| 日志、`*.tmp`、`*.pyc`、`__pycache__` | 无价值 | — |
| 同步软件的版本历史（`.stversions`） | 体积大，非必要 | 500 M |
| 回收站归档目录 | 用户明确要留就留，别自动删 | 800 M |

**故意不排除**（删了就找不回）：自制容器镜像、运行时二进制、系统整盘备份（这是系统盘唯一的恢复副本）。

> 🔴 改完排除规则，要同步改「统计源文件数」的那段代码，否则日报里的数字会对不上。
> 🔴 `*deleting` 行的路径**不带前导 `/`**，分组统计时字段位置和平常不一样。

### 每周校验

`--checksum` 一轮很慢（几百 G 的 USB 盘要 4 小时以上）。所以别单独排一个 timer，
**在周日那次夜间镜像里顺手带上** —— 一个上电窗口干完，不额外唤醒一次盘。

> 踩过：单独排了个「周日 04:20 校验」，结果每天镜像 04:16 才结束、刚断电 4 分钟又被拉起来。
> 而且它还要跑两轮（对比 + 修）。现在改成开关控制。

### 时间表（都错开，别挤一起）

```
03:00  镜像（周日带校验）
04:07  AI 管家定时重启
04:40  密码库备份
04:44  （留空，别排）
每月 1 / 16 日 04:10  清理任务
```

---

## 4. 换盘恢复

数据盘挂了怎么顶回来。**先跑体检，确认是盘坏了还是挂载坏了**：

```bash
dmesg | tail -40                  # 有没有 I/O error / reset
smartctl -a /dev/sdX | head -30   # SMART 有没有 FAILED
mount | grep <DATA_ROOT>          # 是不是根本没挂上
```

如果确认盘坏，流程（脚本化，带 `--dry-run`）：

1. 新盘分区、`mkfs`（**这一步让用户自己确认盘符，不可逆**）。
2. 取新盘 UUID 写回 fstab（**不要手改 UUID**，用 `blkid` 读出来）。
3. `rsync -aHAX` 从备份盘拷回去。
4. 重建 swapfile。
5. 修属主（`chown -R share:share <DATA_ROOT>/share`）。
6. 起服务，逐项验收。

**代价要如实说**：备份盘是 5200rpm 的机械盘，拷回几百 G 要几小时；期间它是唯一副本，别再拿它做别的事。

---

> 系统盘（eMMC/TF）的**整盘镜像备份与恢复**不在这里，见 `docs/disaster.md` 第 6 节 ——
> 那个必须用 `dd` + 压缩做，`rsync` 拷不出引导，恢复时机器起不来。

---

## 5. 密码库的三层备份

| 层 | 位置 | 频率 | 说明 |
| --- | --- | --- | --- |
| 1 | 数据盘（容器 volume） | 实时 | 主副本 |
| 2 | 备份盘 | 每天 | 断电待机，防勒索 |
| 3 | 加密后同步到云端 | 每周 / 手动 | 防「家里烧了」 |

**光有备份不算数，要做演练**：按文档从零走一遍恢复流程，直到亲眼看到密码库重新跑起来、
手机上能登录、条目都在。演练一次大概 20 分钟，比重建一遍整个密码库便宜得多。

---

## 6. 系统盘空间卫生

eMMC 只有 8G，最常见的故障是「悄悄写满」。

```bash
df -h /; du -xh --max-depth=1 / | sort -h | tail -15
journalctl --disk-usage
```

### 🔴 logrotate 配错，日志永远不轮转

很多 ARM 发行版的 `/etc/logrotate.d/*` 指向 `/var/log.hdd/`（一个 SD 卡时代才有的目录），
而这个目录**在现代系统上不存在**。配置里带 `missingok`，于是**所有轮转静默跳过**。

表现：`/var/log/syslog` 从装机那天一路长到几百 M，根分区顶到 80%+，你却在别处找原因。

```bash
grep -rn "log.hdd" /etc/logrotate.d/ | head
grep -c "considering log /var/log.hdd" /var/log/syslog   # 一直降不下来就是没改对
```

修法：把路径改成 `/var/log/`，再给 rsyslog 加一个 `size 50M` 的轮转条件。

> 🔴 **`.bak` 文件绝对不能留在 `/etc/logrotate.d/` 里**：logrotate 把该目录下**每个文件**都当配置加载，
> 留一个 `.bak` = 同一份日志被两套配置轮转，计数永远降不下来。备份请挪到别的目录。

### 能安全清掉的

```bash
apt-get clean                       # 包缓存
journalctl --vacuum-time=14d
rm -rf /root/.npm/_cacache          # 能重建
find /tmp /var/tmp -mtime +7 -delete
```

### 能搬但要想清楚的

| 搬什么 | 收益 | 代价 |
| --- | --- | --- |
| docker / containerd 数据 | 1–2 G | 数据盘掉线，所有容器一起挂 |
| 相册原图 | 几十 G | 索引和缩略图仍在系统盘，别指望彻底腾空 |
| AI 管家本体 | 几百 M | **路径写死在升级流程里，搬了以后升级会失败** |

---

## 7. 长期证据：掉电取证

盒子会「自己重启」，而且不告诉你为什么。三个小装置能留下证据：

| 装置 | 作用 | 实现 |
| --- | --- | --- |
| 开机取证 | 每次启动记录上次的死因 | systemd oneshot，写 `/var/log/reboot-history.log` |
| 生命体征 | 30 秒一行温度/内存/swap/负载 | oneshot + timer，掉电也留着最后 30 秒 |
| journal 持久化 | 跨重启可查内核日志 | `/var/log/journal` 必须是**真实目录** |

**最硬的死因判据**：

```bash
dmesg | grep -E 'orphan inodes deleted|recovery complete'
```

有 = 上次是**脏断电**（正常关机绝不会做 recovery）。

配合时间判断：

```bash
journalctl -b -1 | head -3      # 上次 boot
date                            # 现在
```

如果上次 boot 的时间是「内核编译时间」而不是关机时刻，说明**断电后时间归零**，基本可以确定是真断电（而不是软重启）。

> 🔴 **`/var/log/journal` 常常是一条断链**，指向那个不存在的 `/var/log.hdd/journal`。
> 于是 `Storage=persistent` 写了等于没写，`journalctl -b -1` 永远报 `no persistent journal was found`。
> 这和 logrotate 那个坑**同源**，一起查。

---

## 8. 验收清单

```bash
backup-disk.sh status                                  # 盘是断电状态
cat /sys/bus/usb/devices/<BACKUP_USB>/authorized       # 0
systemctl list-timers | grep -E 'mirror|backup'        # 时间对
journalctl -u <mirror-unit> -n 30                      # 上一轮有结束标记
df -h <DATA_ROOT> <BACKUP_ROOT>                        # 数字合理，别差出几十 G
dmesg | grep -iE 'I/O error|reset high-speed'          # 没有
```
