# 坑总表

> 出问题先查这里。格式统一：**症状 → 根因 → 一句判据 → 解法**。
> 标 🔴 的是「踩过不止一次」或者「会静默失败、不报错」的那类。

---

## A. 系统 / 通用

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 🔴 日志一直是开机时间、时间戳倒错 | 盒子没有 RTC 电池，断电后时间归零，靠 NTP 拉回来 | `timedatectl`；`journalctl -b \| head -3` 的时间是不是内核编译时间 | 装 `systemd-timesyncd`/`chrony`；判断「真断电」就看时间有没有归零 |
| 🔴 系统盘慢慢变满 | logrotate 指向 `/var/log.hdd/`，目录不存在 + `missingok` → 所有轮转静默跳过 | `grep -rn "log.hdd" /etc/logrotate.d/`；`grep -c "considering log /var/log.hdd" /var/log/syslog` | 改路径为 `/var/log/`；**`.bak` 不能留在 `logrotate.d/`**（每个文件都会被当配置） |
| `journalctl -b -1` 报没有持久 journal | `/var/log/journal` 是指向不存在目录的断链 | `ls -ld /var/log/journal` | 拆链，建真实目录，`systemd-journald` 重启 |
| 改了 `/etc/sysctl.d/*.conf` 不生效 | `sysctl --system` 按序加载，`/etc/sysctl.conf` 最后会覆盖 | `grep -rn <key> /etc/sysctl.conf /etc/sysctl.d/` | 改**源头那行**，别只加新文件 |
| 重启原因查不到 | 没装取证 / 没持久 journal | `dmesg \| grep -E 'recovery complete\|orphan inodes'` | 有 recovery = 上次脏断电；配合 boot 时间归零判断 |
| `pgrep -f "xxx"` 永远返回真 | 自己那条 `sh -c` 的命令行里就含这串字 | `ps -eo args \| grep -c '^<进程名>'` | 行首锚定；`pkill` 用 `name[-]segment` |
| 后台跑的脚本中途消失 | 挂在 agent/session 的 shell 上，会话结束被带走 | 日志停在中途 + 进程不存在 | `systemd-run --unit=<名> --collect bash <脚本>` |
| 服务「在跑」但功能失效 | procd/systemd 状态滞后 | 看端口 `ss -tlnp`，不看 `status` | 以端口和真实请求为准 |

---

## B. 网络

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 🔴 全屋没网，第一反应查盒子 | 盒子根本没承担网络职能 | WiFi 名字还在广播吗？ | **先查主路由**，别看盒子 |
| 所有内网探测超时 | 本机根本没连家里 WiFi | `ipconfig` / `ip addr` 看自己网段 | 走 Tailscale，别在原地排查 |
| 设备拿不到 IP | 两个 DHCP 同时在，或者唯一那个挂了 | `ss -lnup \| grep :67` | 任何时刻只留一个 DHCP |
| 🔴 改了 DHCP 但设备还是老地址 | 租约没到期（24h） | `ip -4 addr` 看租期 | 让用户关开一次 WiFi |
| 用 4G 连家里特别卡，延迟 130ms+ | 走了中继，流量绕国外 | `tailscale status` 看 `relay "xxx"`；`tailscale debug portmap` 看 `external=` 网段 | 光猫桥接（双层 NAT）/ 或开 IPv6；最省事是刷国内 App 时关掉出口节点 |
| 开了出口节点打不开内网 | 少了 `-d <LAN_CIDR> -j RETURN` | `iptables -t nat -L PREROUTING -n -v` | 补 RETURN 规则，顺序在 REDIRECT 之前 |
| 🔴 App 能开、一进功能就报地区错误 | 只 REDIRECT 了 TCP，UDP/QUIC 和 IPv6 漏了 | `ip6tables -L FORWARD -n -v`；看 FORWARD 有没有 udp/443 REJECT | 加 QUIC REJECT + IPv6 REJECT（见 `docs/network.md`） |
| App 正常、浏览器打不开 | DNS 污染 | 直接向设备用的 DNS 查记录，对比干净解析 | `dnsmasq` 按域名分流到 clean DNS，**国内域名别一起甩进去** |
| 改了 dnsmasq 配置没生效 | dnsmasq 不读 SIGHUP | `ps -ef \| grep dnsmasq` 看是哪个 unit 在跑 | `systemctl restart <那个 unit>` |
| 浏览器里「DNS 解析成功」但上不了网 | fake-ip：本地就能返回假地址，不需要外网 | 查一个 `fake-ip-filter` 里的域名，看是不是真实 IP | 端到端发真实 HTTP 请求才算通 |
| 测内网一直返回 `000` | 环境变量里有 `https_proxy` | `env \| grep -i proxy` | `curl --noproxy '*'` |
| 🔴 内核日志报 `bind: cannot assign requested address` | listener 绑的地址比内核启动晚出现（tailscale0 / macvlan） | `ss -tlnp` 少了那几个口 | systemd drop-in `ExecStartPre` 等地址出现 |
| API 返回 400 而不是 401 | 配置是 CRLF，secret 末尾带 `\r` | `awk '/^secret:/{print $2}' cfg \| xxd \| tail -1` | 取值时 `\| tr -d '\r'` |

---

## C. 代理内核

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| `redir` 口连不上 | 顶层 `redir-port` 在 `allow-lan: false` 时只绑回环 | `ss -tlnp \| grep 7892` | 写进 `listeners`，`type: redir` + 指定 `listen` |
| 启动失败 `cannot unmarshal !!seq into string` | `bind-address` 只接受单个字符串 | 看报错行 | 用 `listeners` 表达多地址 |
| 被污染的域名判成国内直连 | 关了 `sniffer` | `grep -A3 sniffer cfg` | 打开 `parse-pure-ip` + `override-destination` |
| 昨天还好，今天全挂 | 订阅在服务端被拒 | 直连和走代理各 curl 一次订阅 URL | 两个都 403 = 换订阅；只有直连 403 = 给 provider 加 `proxy:` |
| 订阅 curl 200，内核报 EOF | 内核 HTTP 栈被挡 | `journalctl -u mihomo \| grep -i eof` | provider 加 `proxy: <组名>` 走代理拉 |
| 节点名字是日本，服务仍报地区不支持 | 落地不在日本 | `curl -x ... -I https://www.google.com/ \| grep -i location` | 换到 200 的线；名字不可信 |
| 自动切换永远不切 | `select` 只认手动；`fallback` 对子组失明；`url-test` 只懂延迟 | `PUT /proxies/<组>` 手动切看是否生效 | 业务语义（地区封锁/验证码页）的判断放到外层脚本 |
| 组测速全绿但实际很慢 | 探针是裸 HTTP `generate_204`，量不到 TLS | 对比组内延迟和真实页面耗时 | 探针换 `https://` 并配 `expected-status` |
| 想测某组但 `PUT /proxies/GLOBAL` 没反应 | GLOBAL 组不支持手动指定 | `now` 永远是 DIRECT | 用常规策略组控制出口 |

---

## D. 存储 / 备份

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 🔴 备份盘一天都挂着没断电 | fstab 生成的 `.mount` 单元和裸 `umount` 打架，挂载被拉回 | `systemctl status mnt-backup.mount` | 挂/卸都走 `systemctl start/stop mnt-backup.mount` |
| 🔴 上电后文件系统报 `JBD2 I/O error` | 卸载后立刻断电，USB 桥缓存里的 journal 被截断 | `dmesg \| grep -i jbd2` | 顺序：`sync` → `blockdev --flushbufs` → 等 3 秒 → 断电；已经脏了用 `e2fsck -fn` 再 `-p` |
| 镜像跑完但盘没断电 | 断电动作写在 wrapper 最后一行，服务被 kill 就不执行 | `journalctl -u <mirror>` 有没有收尾行 | 服务加 `ExecStopPost=-...backup-disk.sh off` |
| 校验任务把刚断的盘又拉起来 | 两个 timer 排太近 | `systemctl list-timers \| grep -E 'mirror\|verify'` | 合并成一个上电窗口（周日那次带校验） |
| 加了排除规则后备份盘少了一大堆 | `--delete-excluded` 会在备份盘真删 | `rsync -n ... \| grep '^\*deleting'` 干跑看分布 | 先干跑再上线；必要时先手工确认 |
| `du` 报表比实际少几十 G | 超时截断（大目录/USB 盘元数据慢） | 手工跑一次计时 | 超时就不落盘，保留上一份；周期放 6 小时 |
| 拔盘后系统卡死 | 数据盘上跑着 swapfile | `swapon --show` | 拔盘前 `swapoff -a` + `poweroff` |
| 开机卡在 fsck 不动 | fstab 没加 `nofail` | `cat /etc/fstab` | 补 `nofail,x-systemd.device-timeout=10` |
| 备份盘卷标/UUID 对不上 | 换过盘 | `blkid` | 用 LABEL 挂载，别写 UUID；换盘后重新核 |
| 🔴 整盘镜像恢复后起不来 | 运行中 `dd` 出来的系统盘镜像不一致（journal/数据库在写） | `e2fsck -fn` 看有没有错 | 一张卡启动、把系统盘当从盘 dd；或接受恢复后 fsck 一次 |

---

## E. 相册 / 同步 / 共享

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 新照片不进库 | `AUTO_INDEX` 只防空转，不保证收新文件 | 对比 `files.created_at` 和源目录 mtime | 排每日 `index --mode update`，顺序在相册同步之前 |
| 改了 `-e` 没效果 | `docker restart` 不重建环境变量 | `docker inspect <容器> \| grep -A20 Env` | `docker rm -f` 重建 |
| 「人物」侧栏不出现、标签是灰的 | `Features: People` 默认 false | `/api/v1/config` 看 `settings.features.people` | 改 true + `docker restart` |
| 删照片报「未选择任何项目」 | 删除分两步（归档 → 归档视图永久删除） | 看照片 `deleted_at` | 走两步；`READONLY=false` + 原图 `rw` |
| 同步一直 `connected=false` | 只单向添加了设备 | 两边设备列表 | 双向添加；接受 offer 时复用对方的文件夹 ID |
| 手机把自己传的照片又下载回来 | 嵌套文件夹被外层再转发一遍 | 看文件夹嵌套关系 | 只共享最外层 |
| 🔴 忽略规则写完，对方文件被删了 | 误解：忽略只影响新同步，不删已有 | `localFiles` 是否停止增长 | 忽略不删；要空间得手动删 |
| 同步只有 0.2 MB/s | 走中继 | `syncthing cli show connections` | 先暂停，回到局域网再开 |
| 看片卡，但网络没问题 | 播放器 SMB 小读块被 RTT 拖死 | 实测发送速率 > 峰值码率，且 `TcpRetransSegs` 为零 | 调大播放器缓存，或改 HTTP 直链 |
| 老电视连不上共享 | 只支持 SMB1 | 电视端报错 | 临时降 `server min protocol = NT1`（清楚代价） |
| 🔴 播放列表里只有一个视频 | m3u 条目写了相对路径 | 看文件内容 | 每条写**完整 URL** |

---

## F. 下载 / 影音

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 🔴 `addUri` 报 `parameter at 1 has wrong type` | `options` 传了 JSON 字符串 | 看请求体 | 传对象；`dn` 里的中文/空格要 URL 编码 |
| 🔴 删任务报 `Active Download not found` | 磁力转正式任务后 gid 变了 | `tellActive` 里的 gid 和你记的不一样 | 按 `files[].path` 匹配再删 |
| `ls -l` 显示 2.8G 但没下完 | `file-allocation=trunc` 建了稀疏文件 | RPC 的 `completedLength` | 只信 RPC |
| 5 分钟没速度就判死种 | BT 冷启动就是慢 | 等 10 分钟再看 | 前 10 分钟别动它 |
| 试了七八个源全是 100KB/s | 没设「有限尝试」 | 实际速率 | 最多试 3–4 个，接受慢速后台跑 |
| 外网看片一直转圈 | 码率超过链路上限 | `体积×8÷时长` 算一下 | 选 ≤3Mbps 的版本；已下的重下 |
| 字幕挂不上 | 通过 HTTP 播放，播放器不会去服务器找同名文件 | 本地打开同一个文件就有字幕 | 内封成轨道（remux） |
| 字幕前半段有、后半段没有 | 字幕和片源版本不符（残缺版） | 字幕末时间戳 vs 视频时长，差 >30 分钟 | 弃用，换配套字幕或 AI 翻译英轨 |
| 满屋子说英文 | 片源双音轨，英语被标成 default | `ffprobe` 看 `stream_disposition=default` | remux 交换顺序，`-map 0:s?` 别漏 |
| 🔴 替换大文件失败、`/tmp` 满了 | `/tmp` 是 tmpfs，跨分区 `mv` 变成复制 | `df -h /tmp` | 同分区 rename |
| 改完名播放进度归零 | 播放器按 URL 记进度 | — | 交付后别再改名 |
| 🔴 直播源列表突然空了 | 探活全失败仍照写覆盖 | 看日志里「总数/可用」 | 低于上次 30% 判异常，保留旧表不替换 |
| 探活一轮之后源全死 | 并发太高把源站打爆 | 同一域名是否连打几十个 | 并发降到 8–16，按域名分组串行 |
| 频道能点开但黑屏 | 只看 HTTP 200，没验流 | `ffprobe` 读 3 秒有没有 `v:0` | 探活改成真解码 |

---

## G. 面板

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 整片显示 `—` | 后端调宿主 API 的鉴权头是字面量 | 手 curl 那个 API 看 401 | 改成读变量 |
| 点按钮没反应、后端没记录 | HTTPS 页面直连 HTTP 后端，被 Mixed Content 拦 | 浏览器控制台有两条红色报错 | 同源反代，前端不直连 |
| 改完少了一整张卡 | 用本地旧存档覆盖了容器里的新版 | `docker cp` 出来的文件大小/时间 | **先拉回来当基线再改** |
| 偶发 `Failed to fetch` | 轮询间隔 < 采集耗时 | 看单次采集耗时 | 轮询 > 缓存 TTL > 采集耗时 |
| 流量全天 0 | 采集器只在启动时读一次密钥，之后全 401 且被静默吞掉 | 手 curl 内核 API | 按配置 mtime 热读；失败要打日志 |
| 连通性显绿但实际打不开 | 裸 TCP connect 被本地应答 | 同时 `curl` 一下 | 做真实 HTTPS 请求，判 `http_code != 000` |
| 容器访问宿主 IP 超时 | macvlan 隔离 | 宿主 ping 容器也失败 | 走影子网卡地址 |
| 删了 kv 行整页脚本崩 | JS 里还有 `$('id').textContent` | 控制台报 null | 删 DOM 前 grep 引用 |

---

## H. AI 管家 / 本机侧

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| 网关切完内存省了「-100M」 | cgroup 内存要 1–2 分钟才稳 | 等 `age>=120` 再读 | 动作只报切换前，差值延后算 |
| 🔴 消息发出去了，但话题里看不到 | 漏了 `message_thread_id`，落到「全部」主线 | 返回是 `ok:true`，别拿它判断 | 每条都显式带 thread_id；`getMe` 看 `has_topics_enabled` |
| 🔴 备胎越用越"顺手"，某天救不了 | 给它装了皮肤/插件/扩展/一堆 MCP，内存和依赖一起涨 | 启动要几秒？`ps -o rss= -p <pid>` | 只留「跑命令、读文档、改文件」；插件与 MCP 全删 |
| 备胎装完跑不起来 | 有 MCP 就多一个子进程；2G 机器开三个直接没内存 | `ps --ppid <pid>` 数子进程 | 一个都别挂；需要外部能力就用 shell 调命令 |
| 备胎装不上 / 装完 import 就崩 | 硬装到系统 Python（PEP 668），或源码现场编译 | `pip show <包>` 看装到哪；`uname -m` 看架构 | 独立 venv；优先 arm64 wheel，别在盒子上编译大包 |
| 明明能用却"没反应" | 非交互 shell（cron / ssh 单命令）没有 TTY 或 PATH 不全 | 手动跑正常、脚本里输出为空 | wrapper 里用绝对路径；必要时 `< /dev/null` |
| `hermes config set` 卡住 | 大配置上会卡几十秒 | — | 定点文本替换 + 原子写 |
| 改 YAML 后注释全没了 | 用 YAML 库整体 round-trip | `git diff` 一看 | 只做定点替换 |
| 🔴 定时唤醒电脑，注册成功但不醒 | Windows `RTCWAKE` 默认是「仅限重要定时器」 | `powercfg /q SCHEME_CURRENT SUB_SLEEP RTCWAKE` | AC/DC 都改成 1，再 `setactive` |
| 🔴 电脑被半夜叫醒 | Windows 更新任务的 `WakeToRun` | `powercfg /lastwake`；`Get-ScheduledTask \| ? {$_.Settings.WakeToRun}` | 关 `WakeToRun`（**`Disabled` 状态也会唤醒！**）+ 策略层禁更新唤醒 |
| 唤醒后亮着屏 | — | — | 醒来先 `powercfg /lastwake` 判源，非电源键就关显示器（用 `SendMessageTimeout`，别用 `SendMessage`） |
| 🔴 面板显示「睡了」但其实醒着 | 关显示器的 `SendMessageW` 是同步广播，被一个无响应窗口卡死 | `age_sec` 一直涨但电脑能用 | 换 `SendMessageTimeoutW` + `SMTO_ABORTIFHUNG` |
| 无线 WoL 永远无效 | 睡眠时无线网卡断电 | 醒着时能收到包、睡着收不到 | 判死，改用有线或 RTC 定时唤醒 |
| 排了定时唤醒，结果被自己的动作取消 | 被意外唤醒 → agent 清定时器 → 预定的点没了 | `powercfg -waketimers` 为空 | 发现被动醒过之后重设一次 |

---

## I. 硬件

| 症状 | 根因 | 判据 | 解法 |
| --- | --- | --- | --- |
| USB 硬盘偶尔掉线 | 供电不足 / 无源 hub | `dmesg \| grep -i 'reset high-speed'` | 必须用**带独立电源**的 hub（5V 2A+） |
| 多盘一起跑，速度都很慢 | USB 总线共享带宽 | `lsusb -t` 看是不是都挂在同一个根 | 接受 35–40 MB/s 的总量，别指望叠加 |
| 拷贝上限只有 30MB/s | 插在 USB2 口上 | `lsusb -t` 显示 `480M` | 换 USB3 口（且 hub 也要 3.0） |
| 机械盘寿命 | `Load_Cycle_Count` 而不是通电小时 | `smartctl -a /dev/sdX` | USB 桥接 NVMe 用 `-d sat` 可能没输出，直接 `smartctl -a` |
| 相册转码慢到没法用 | ARM 没有硬件编码器 | CPU 跑满、几小时一部 | 关转码，只存原图 + 缩略图 |

---

## 出问题时的顺序（别跳）

1. 这一页 → 对应模块的文档 → 最后才是搜索引擎。
2. 先分清「全屋 / 一台设备 / 一个服务」。
3. 只认端到端证据：真实请求、端口、日志、计数器。
4. 改之前备份，改完把回滚命令写下来。
