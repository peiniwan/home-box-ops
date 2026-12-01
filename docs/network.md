# 网络：远程接入、出口节点、DNS

> ⚠️ 代理与跨境访问涉及各地法律法规差异，使用前请先读 [DISCLAIMER.md](../DISCLAIMER.md)。

> 这一页解决三件事：**人在外面怎么进家**、**某台设备怎么走代理**、**域名解析为什么不干净**。
> 顺序很重要——先把「能连上」搞定，再谈「走哪条路」。

---

## 1. 三种拓扑，选一种（别混着来）

| 模式 | 谁发 DHCP | 盒子挂了会怎样 | 适合 |
| --- | --- | --- | --- |
| **A. 纯服务机**（推荐） | 主路由 | 只是自己那几个页面打不开 | 99% 的人 |
| B. 旁路由（盒子接管网关/DNS） | 主路由 | 依赖它的设备断网 | 想全屋去广告 / 全屋透明代理 |
| C. 旁路由 + 盒子发 DHCP | 盒子 | **全家断网** | 不要再用了 |

**这个仓库默认 A。** 原因很实在：家用网络里最不该出现的单点就是「那台用二手硬件搭的机器」。

### 从 C 退到 A 的完整姿势（如果你已经踩进去了）

顺序错了会先断 DNS，照这个来：

```bash
# 1. 先改容器/盒子的上游 DNS 指回主路由，验证解析正常
echo 'nameserver <GATEWAY_IP>' > /etc/resolv.conf
nslookup www.baidu.com <GATEWAY_IP>        # 必须出真实 IP

# 2. 主路由上打开 DHCP（池子避开静态设备）
#    盒子侧的 DHCP 关闭：dhcp.lan.ignore=1（OpenWrt）/ 停掉 dnsmasq 的 dhcp-range（Debian）

# 3. 确认盒子不再监听 67
ss -lnup | grep ':67 ' || echo "OK，已不发地址"

# 4. 让设备重新拿地址（旧租约最长 24h）
#    逐台关开一次 WiFi
```

> 🔴 **两个 DHCP 不能同时在线**。先开一个再关另一个，中间隔着验证。

退回 A 之后你会失去「按设备指定网关」的能力（家用路由基本不支持下发自定义网关 option 3）。
想要「按设备走代理」，见下面第 3 节。

---

## 2. 远程接入：Tailscale

**别开公网端口、别搞动态域名。** 家庭宽带大多是 NAT 后面，端口映射成功率低，暴露服务还会被扫。

```bash
curl -fsSL https://tailscale.com/install.sh | sh
tailscale up --accept-routes=false --ssh=false
tailscale status
```

装完你会拿到一个固定的 `100.x` 地址。手机、电脑、盒子登同一个账号，就是同一个内网。

### 关掉 Tailscale SSH

```bash
tailscale set --ssh=false
tailscale debug prefs | grep -i RunSSH     # 必须是 false
```

官方披露过它的端口转发能在目标机上拿 root（前提是攻击者先控住 tailnet 里任意一台设备）。
日常 SSH 走普通 OpenSSH + 公钥，关掉零影响。

### 「一用 4G 就卡成狗」

症状：在外面连盒子，延迟 130ms+，刷国内 App 慢到不能忍。

```bash
tailscale status          # 看那台设备是 direct 还是 relay "xxx"
tailscale netcheck        # 看 UDP / IPv6 / 端口映射能力
tailscale debug portmap   # 看映射出来的 external= 落在哪个网段
```

判据：

| `external=` 是 | 含义 | 解法 |
| --- | --- | --- |
| 公网 IP | 直连没问题 | 不用管 |
| `192.168.x.x` / `10.x.x.x` | **家里是双层 NAT**（光猫还在拨号） | 光猫改桥接，或把 DMZ 指向主路由 WAN |
| `100.64.0.0/10` | **运营商级 NAT（CGNAT）** | 端口映射/UPnP 全部无效，只能靠 IPv6 或中继 |

走中继时的真实代价：流量绕到国外节点再回家，**国内请求也绕一圈**，抖音/小红书这类必卡。
这不是分流问题，别去改规则。

**最省事的缓解**：刷国内 App 时把出口节点关掉（直连最快），要看外面再开。

---

## 3. 按设备走代理：出口节点

比「改网关」好在：一台设备一个开关、全 App 生效（含 Android 上那些不认系统代理的）、随时可撤。

### 盒子侧

```bash
# 1. 广播成出口节点
tailscale set --advertise-exit-node
# 2. 去 Tailscale 管理台批准：Machines → 你的盒子 → Edit route settings → 勾 Use as exit node
# 3. 验证
tailscale status --json | grep -i ExitNodeOption    # 必须 true
```

> ⚠️ **改 Tailscale 偏好一律用 `set`，不要用 `up`** —— `up` 会重置其他偏好。

### 把隧道流量导进代理内核

```bash
# /usr/local/sbin/exit-node.sh —— 幂等，可开机自启
# 顺序不能反：先放行不该代理的网段，最后才 REDIRECT
-i tailscale0 -d <LAN_CIDR>        -j RETURN
-i tailscale0 -d 100.64.0.0/10     -j RETURN
-i tailscale0 -d 127.0.0.0/8       -j RETURN
-i tailscale0 -d 224.0.0.0/4       -j RETURN
-i tailscale0 -d 255.255.255.255/32 -j RETURN
-i tailscale0 -p tcp -j REDIRECT --to-ports <REDIR_PORT>
```

> 🔴 **`-d <LAN_CIDR> -j RETURN` 不能少**。少了它，回家访问 NAS/面板的流量会被绕出去再回来，
> 表现为「开着出口节点打不开内网地址」。

### 🔴 两个漏口：UDP/QUIC 和 IPv6

症状很典型：**App 界面能打开，一进对话就报地区错误**；同一时刻电脑上 curl 全部正常。

原因：上面那条规则只 REDIRECT 了 TCP。
- 手机优先走 UDP 443（QUIC），这些包按宿主自己的路由直连出去；
- 宿主如果有公网 IPv6，手机的 v6 流量也从运营商出去。

结果服务端看到的是你的真实地区 IP。修法：

```bash
# QUIC：必须 REJECT。用 DROP 会让客户端等超时才回落 TCP，首屏很慢
iptables  -t filter -I FORWARD 1 -i tailscale0 -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable

# IPv6：只放行 tailnet 内部，其余全拒，逼客户端立刻回落 IPv4 走代理
ip6tables -t filter -I FORWARD 1 -i tailscale0 ! -d fd7a:115c:a1e0::/48 -j REJECT --reject-with icmp6-adm-prohibited
```

> 🔴 **iptables 后端坑**：nft 后端上**没有 `filter PREROUTING` 链**，`mangle PREROUTING` **不认 REJECT**。
> 所以这两条只能挂 `filter FORWARD`。

### 设备侧

```bash
# Windows / macOS / Linux 命令行（GUI 是权威入口，CLI 可能被托盘覆盖）
tailscale set --exit-node=<TAILSCALE_IP> --exit-node-allow-lan-access=true
tailscale set --exit-node=                       # 关
```

> 🔴 **坏状态**：托盘里勾了「使用出口节点」但没选具体节点 → `RouteAll=true` 但 `ExitNodeID=""`，
> 出口节点**实际没生效**（界面还骗你说在用）。判据：`tailscale debug prefs | grep -i exit`。

自检「到底走没走」：访问一个显示 IP 的网站，返回机场/节点 IP = 走了，返回家宽 IP = 没走。
切换瞬间会有几秒到几十秒断流，正常；先等 30 秒再判故障。

---

## 4. 代理内核（mihomo）的几个硬坑

配置骨架见 `templates/mihomo.config.yaml`。只记最容易踩的：

1. **`redir` 必须写进 `listeners`，不能只写顶层 `redir-port`。**
   `allow-lan: false` 时顶层 `redir-port` 只绑回环，REDIRECT 过去连不上。
2. **`bind-address` 只接受单个字符串。** 写列表 → `cannot unmarshal !!seq into string` 启动失败。
3. **`sniffer` 必须开。** REDIRECT 只看得到 IP，域名规则全靠 TLS SNI 还原。
   关掉它，被污染成国内 IP 的域名会被判成直连，然后打不开。
4. **启动竞态**：如果 listener 绑的是 Tailscale / macvlan 这类「后出现」的地址，内核先起来会报
   `bind: cannot assign requested address` 且**不重试**，从此那几个口消失。

```ini
# /etc/systemd/system/mihomo.service.d/10-wait-addr.conf
[Unit]
After=tailscaled.service docker.service
[Service]
ExecStartPre=/bin/sh -c 'for i in $(seq 1 60); do ip -4 addr show tailscale0 2>/dev/null | grep -q "<TAILSCALE_IP>" && exit 0; sleep 1; done; exit 0'
```

> 这类坑同一个形态会踩两次（先 tailscale，后 macvlan）。**看到 `cannot assign requested address` 就想到顺序问题。**

5. **改配置先预检**：`mihomo -t -d /etc/mihomo`，出现 `test is successful` 再 restart。
6. **API 带 `secret`**：`curl -H "Authorization: Bearer $SECRET"`。不带一律 401。
   如果配置文件是 CRLF，`awk` 取出来的 secret 末尾带 `\r`，放 header 里会被回 **400**（不是 401），
   极容易误判成 secret 写错 —— 取值时 `| tr -d '\r'`。

### 「谷歌突然打不开，昨天还好好的」

按这个顺序，别先改规则：

```bash
# 1. 订阅/节点是不是整家挂了
journalctl -u mihomo --since -3h | grep -iE "provider|403"
curl -s -o /dev/null -w '%{http_code}\n' "<订阅URL>"                    # 直连
curl -s -o /dev/null -w '%{http_code}\n' -x http://127.0.0.1:7890 "<订阅URL>"  # 走代理
```

- **直连 403、走代理也 403** → 账号/订阅在服务端被拒，换订阅，调什么都没用。
- **直连 403、走代理 200** → IP 风控，给 provider 加 `proxy: <组名>` 让它走代理拉。
- **curl 200 但内核报 EOF** → 内核的 HTTP 栈被对面挡，同样加 `proxy:` 走代理拉。

### 别信节点名，看落地

```bash
curl -x http://127.0.0.1:7890 -I https://www.google.com/ | grep -i location
```

- 跳 `google.cn` 或带 `hkredirect` → 这个 IP 被判成港/陆，地区敏感服务会用不了；
- 200 → 干净。

**名字叫日本不代表落地日本**，同一家服务商里常常只有两三条线是干净的。

---

> 「哪个节点快、怎么测才不算错」单独一篇：`docs/proxy-speedtest.md`。

---

## 5. DNS：为什么「App 正常、浏览器打不开」

同一个毛病有两个完全不同的根因，别混：

| 现象 | 根因 | 查哪里 |
| --- | --- | --- |
| App 报地区不支持 | UDP/QUIC + IPv6 漏口（第 3 节） | `iptables`/`ip6tables` 的 FORWARD |
| App 正常、浏览器打不开 | **DNS 污染** | 设备拿到的 DNS 是谁 |

判据：直接问设备用的那台 DNS 要记录，对比一个干净的解析结果。

```bash
# 没有 dig/nslookup 的机器上，用 python 手搓一个 A 查询
python3 - <<'EOF'
import socket, struct, random
def q(server, name):
    tid = random.randint(0, 65535)
    pkt = struct.pack('>HHHHHH', tid, 0x0100, 1, 0, 0, 0)
    pkt += b''.join(bytes([len(p)]) + p.encode() for p in name.split('.')) + b'\x00'
    pkt += b'\x00\x01\x00\x01'
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
    s.sendto(pkt, (server, 53))
    data, _ = s.recvfrom(512)
    print(server, name, 'status=', data[3] & 0x0F, 'answers=', struct.unpack('>H', data[6:8])[0])
q('<GATEWAY_IP>', 'www.google.com')
EOF
```

回报的 IP 如果是莫名其妙的服务商地址（比如 Twitter 的 IP），就是被污染了。

**修法（按域名分流，别一锅端）**：

```
# /etc/dnsmasq.d/box-dns.conf
server=/google.com/<CLEAN_DNS>
server=/googleapis.com/<CLEAN_DNS>
server=/gstatic.com/<CLEAN_DNS>
server=/youtube.com/<CLEAN_DNS>
# 国内域名继续走主路由，拿真实 IP
server=223.5.5.5
```

> 🔴 **`dnsmasq` 不读 SIGHUP**，改完必须 `systemctl restart`（认准是哪个 unit 在跑，别 restart 错）。
> 🔴 **不要把国内域名也甩到 clean DNS**，会变成「国内站打不开」。

---

## 6. 端口对照表（最容易记错的东西）

| 端口 | 是什么 | 备注 |
| --- | --- | --- |
| `6800` | aria2 RPC | 只绑回环 |
| `8384` | Syncthing Web UI | 面板里嵌不进去时直接开这个 |
| `445` | SMB | 老电视只认 SMB1，要单独开 |
| `8765` | 自建面板 | — |
| `7890/7891` | http / socks | 本机脚本用；绑 tailnet 地址可给外面设备手动填 |
| `7892` | redir | **不能用 `curl -x` 测**，不回包不是故障 |
| `7893` | mixed | 宿主脚本发 Telegram 走这个 |
| `9090` | 代理内核 API | 带 secret |
| `67/68` | DHCP | 按第 1 节决定谁监听 |

---

## 7. 排障顺序（照抄）

```bash
# 1. 谁在发 DHCP / 我拿到的是什么
ip -4 addr; ip route

# 2. DNS 谁在答
cat /etc/resolv.conf

# 3. 出网（不经过任何代理）
curl --noproxy '*' -s -o /dev/null -w '%{http_code}\n' -m 8 https://www.baidu.com

# 4. 经过代理
curl -s -o /dev/null -w '%{http_code}\n' -m 8 -x http://127.0.0.1:7890 https://www.google.com

# 5. 隧道计数器在不在涨（出口节点场景）
iptables -t nat -L PREROUTING -v -n | grep REDIRECT

# 6. 谁在监听
ss -tlnp
```

> 🔴 **本机有代理环境变量时，测内网一定要 `--noproxy '*'`**。
> `https_proxy` 被沙箱/工具链注入是常事，表现是「明明通却返回 000」，能查很久。
