# 装机：从一块裸板到能 SSH 进去

> 目标：走完这一页，你得到一台「静态 IP 固定、数据盘挂好、docker 能拉镜像、目录结构定好」的机器。
> 应用层的东西一律不在这一步装。

---

## 1. 选机器

| 类型 | 优点 | 坑 | 适合 |
| --- | --- | --- | --- |
| 电视盒子（S905 / RK3328 级） | 便宜、无风扇、5W | 只有 USB2、eMMC 小、部分镜像缺 arm64 版 | 预算敏感、只跑轻服务 |
| 树莓派 4/5 | 生态好、文档多 | 供电要求高、TF 卡容易坏 | 想折腾硬件、需要 GPIO |
| x86 迷你主机（N100 / J4125） | 能硬解、能跑 x86 镜像、SATA 直连 | 贵一点、功耗 15–30W | 想要相册转码、长期主力 |
| 退役笔记本 | 免费、自带电池（等于 UPS） | 合盖会睡、要改电源策略 | 家里正好有一台吃灰的 |

**共同要求**：能刷 Linux、有千兆有线口、能外挂硬盘。**别再拿它当 WiFi 设备**——服务器走网线。

---

## 2. 刷系统

推荐 Debian 系（Armbian / Debian minimal / Ubuntu server）。理由：apt 生态全、docker 官方支持好、出问题搜得到。

1. 下载对应板子的镜像（Armbian 站点按 SoC 型号选，别选错 dtb）。
2. 用 balenaEtcher / Rufus 写入 TF 卡或 U 盘。
3. 首次启动接**网线 + 显示器**（或串口），完成初始账号设置。
4. 立刻做两件事：

```bash
# 换国内源（可选，但 apt 会快十倍）
sed -i 's|deb.debian.org|mirrors.aliyun.com|g' /etc/apt/sources.list
apt update && apt -y upgrade

# 时区 + NTP（很多盒子没有 RTC 电池，时间必须靠 NTP）
timedatectl set-timezone Asia/Shanghai
apt -y install systemd-timesyncd chrony
```

> ⚠️ **盒子通常没有 RTC 电池**。断电后开机时间会回到内核编译时间，然后靠 NTP 校正。
> 所以日志里开机头几分钟的时间戳可能倒错，别被误导；判断「是不是真断电」看时间有没有归零。

---

## 3. 固定 IP（必须做）

**不要靠 DHCP 拿地址。** 原因：盒子重启后换了 IP，你所有书签、定时任务、其他设备上的挂载全断。

两种做法，选一种：

**A. 在主路由里做静态绑定**（推荐，最不容易被系统更新冲掉）
登主路由 → 设备管理 → 找到盒子的 MAC → 绑定固定 IP。盒子侧继续用 DHCP。

**B. 盒子侧写死**（NetworkManager / systemd-networkd 都行）

```bash
# NetworkManager
nmcli con mod "Wired connection 1" ipv4.method manual \
  ipv4.addresses <BOX_IP>/24 ipv4.gateway <GATEWAY_IP> ipv4.dns "<GATEWAY_IP>"
nmcli con up "Wired connection 1"

# 验证
ip -4 addr show; ip route
```

> ⚠️ 用 netplan 的系统（Ubuntu）改 `nmcli` 重启会丢，必须改 `/etc/netplan/*.yaml`。
> 判断你的系统用哪套：`systemctl is-active NetworkManager systemd-networkd`。

**顺便关掉 IPv6（可选，但强烈建议在家庭环境里关）**：家用路由下发的 IPv6 DNS 经常被污染，
表现是「有的网站能开、有的打不开」，排查起来极其费时。要么在主路由关 IPv6，要么在盒子上：

```bash
sysctl -w net.ipv6.conf.all.disable_ipv6=1
# 持久化：写进 /etc/sysctl.conf 的源头那一行（见下条坑）
```

> 🔴 **改 sysctl 的坑**：只写 `/etc/sysctl.d/99-xxx.conf` 可能**不生效**——`sysctl --system` 按序加载，
> `/etc/sysctl.conf` 排最后会把你的值覆盖回去。先 `grep -rn <key> /etc/sysctl.conf /etc/sysctl.d/` 找源头。

---

## 4. 挂数据盘

**原则：系统盘只放系统，数据一律外挂。** eMMC 通常只有 8G，写满就是全盘故障。

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT    # 先认盘，别认错
```

格式化（**这一步请用户自己确认盘符再执行，格式化不可逆**）：

```bash
mkfs.ext4 -L BOXDATA /dev/sdX1
mkdir -p <DATA_ROOT>
```

写 fstab —— **必须带 `nofail`**：

```fstab
LABEL=BOXDATA  <DATA_ROOT>  ext4  defaults,noatime,nofail,x-systemd.device-timeout=10  0 0
```

```bash
mount -a && df -h <DATA_ROOT>
```

> 🔴 **为什么一定要 `nofail`**：默认 `pass=2` 会在开机时对不存在的盘做 fsck，然后**卡住不开机**。
> 加了 `nofail` 之后，盘不在位也能正常启动，只是数据目录是空的。

**swap 用文件，不要用分区**（方便调大小）：

```bash
fallocate -l 4G <DATA_ROOT>/swapfile
chmod 600 <DATA_ROOT>/swapfile
mkswap <DATA_ROOT>/swapfile
echo '<DATA_ROOT>/swapfile none swap sw,nofail 0 0' >> /etc/fstab
swapon <DATA_ROOT>/swapfile
```

**swap 不是越大越好**。实测：4G swap 长期只用 7M，`vmstat` 的 si/so 恒为 0 —— 说明内核根本没在换页，
吃内存的都是常驻服务。这种情况扩 swap 毫无意义，该做的是砍服务。
把 `vm.swappiness` 从默认 100 降到 20（USB 盘随机 IO 慢，无谓换页只会卡顿）。

---

## 5. docker

```bash
curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
```

**把 docker 数据目录搬到数据盘**（镜像层很占地方，eMMC 撑不住）：

```bash
systemctl stop docker
mkdir -p <DATA_ROOT>/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "data-root": "/mnt/data/docker",
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "2" }
}
EOF
# 如果已有数据，先 rsync -aHAX /var/lib/docker/ <DATA_ROOT>/docker/
systemctl start docker && docker info | grep "Docker Root Dir"
```

> ⚠️ **docker 拉不动镜像**：国内直连镜像站可能只有 100 多 KB/s。
> 给 dockerd 配代理（`/etc/systemd/system/docker.service.d/proxy.conf` 里写 `HTTP_PROXY`/`HTTPS_PROXY`），
> 或者用镜像加速器。**改完要 `systemctl daemon-reload && systemctl restart docker`**。

**这台机器上大概率没有 `docker compose` 插件**。别为了一个容器去装它，直接 `docker run` 或写个 `run.sh`。

---

## 6. 目录约定（先定好，后面所有文档都按这个来）

```
<DATA_ROOT>/
├── app/            各服务的配置与运行数据（aria2、面板 …）
├── docker/         docker 数据目录
├── share/          共享盘根目录（SMB / HTTP 都指这里）
│   ├── media/      影音
│   └── photos/     照片（Syncthing 的落点）
├── netbak/         每次改配置前的备份
├── logs/           自写脚本的日志
└── swapfile
```

**为什么统一在 `share/` 下**：SMB、nginx、Syncthing 三个服务都要访问同一批文件，
路径统一了，权限和属主只需要设一次。

```bash
mkdir -p <DATA_ROOT>/{app,docker,share/media,share/photos,netbak,logs}
useradd -r -M -d <DATA_ROOT>/share -s /usr/sbin/nologin share 2>/dev/null || true
chown -R share:share <DATA_ROOT>/share
```

---

## 7. 远程接入与开机自启

- **Tailscale**：见 `docs/network.md`。装完盒子对公网完全隐身，不用开端口。
- **SSH 只留公钥**：`PasswordAuthentication no`，把自己的公钥写进 `~/.ssh/authorized_keys`。
  密码登录暴露在局域网里，迟早被扫。
- **开机自启**：systemd 服务 `systemctl enable --now <name>`；脚本类用 timer，别用 `@reboot` cron。

---

## 8. 验收清单

全部打勾再往下走：

```bash
ip -4 addr | grep <BOX_IP>          # 固定 IP 生效
df -h | grep <DATA_ROOT>            # 数据盘挂着，容量对
swapon --show                       # swap 有
docker info | grep "Root Dir"       # 指向数据盘
systemctl is-active docker ssh     # 都是 active
tail -5 /var/log/syslog             # 时间戳正常（不是 1970 / 内核编译时间）
curl -s -o /dev/null -w '%{http_code}\n' https://www.baidu.com   # 能出网
```

---

## 9. 1G 内存的裁剪清单

如果只有 1G，别硬装全套。按这个顺序砍：

| 砍掉 | 省多少 | 代价 |
| --- | --- | --- |
| 相册（PhotoPrism） | ~130M 常驻 + 索引时峰值 600M | 没相册了，改用普通 SMB 相册目录 |
| AI 管家改成按需启动 | ~250M | 不能随时在 Telegram 里叫它，要 SSH 手动起 |
| 面板改成静态页 | ~20M | 没有实时数据 |
| Syncthing 只保留一个文件夹 | ~40M | 同步范围变小 |
| 关掉所有容器，只留宿主服务 | ~200M | 密码库也得换方案 |

反过来，**最不该砍的是备份和掉电取证**——它们平时几乎不占资源，出事时是唯一的证据。
