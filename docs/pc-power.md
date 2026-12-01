# 让电脑自己睡、自己醒

> 先说结论，省得你走弯路：
>
> **插着网线的台式机 → 直接发魔术包就能唤醒，这是最省事的一条路。**
> **只连 Wi-Fi 的笔记本 → 魔术包基本无效**（睡眠时无线网卡断电），只能靠「系统定时唤醒」。
>
> 这个模块真正的难点不在唤醒，而在**"它到底醒没醒"**：定时器登记成功不等于到点会响，
> 任务返回成功不等于消息发到了。下面全是被这两句话坑出来的。

---

## 1. 四种唤醒方式，先选对

| 方式 | 台式机（有线） | 笔记本（Wi-Fi） | 说明 |
| --- | --- | --- | --- |
| **WoL 魔术包** | ✅ 首选 | ❌ 基本无效 | 网卡要在 S5/S3 下保持供电 |
| **RTC 定时唤醒** | ✅ | ✅ 唯一可行 | 到点自己醒，不依赖网络 |
| **来电自启（AC Recovery）** | 看 BIOS | ❌ 带电池不走 G3 | 断电再来电时自动开机 |
| **智能插座上电** | 同上 | ❌ | 等于强制断电，伤硬盘 |

笔记本为什么不行：S3（睡眠）状态下 Wi-Fi 网卡直接断电，收不到任何包。
实测现象很明确——**醒着时能收到魔术包**（关防火墙后抓得到 102 字节的包），**睡着了一个都收不到**。
所以别再花时间调网卡设置了，这是物理限制。

> 例外：部分支持「现代待机（Modern Standby / S0ix）」的机器，无线 WoL 理论可行，
> 但这类机器睡眠时仍在联网、仍在耗电、还经常自己醒，不适合当"关掉"来用。

---

## 2. 台式机：有线 WoL

### 电脑侧（一次配好）

1. **BIOS/UEFI**：打开 `Wake on LAN` / `Power On By PCI-E`；把 `ErP`（深度节能）**关掉**——
   ErP 一开，关机后网卡也不供电，魔术包永远收不到。
2. **Windows 网卡属性** → 电源管理：勾「允许此设备唤醒计算机」；
   高级页打开 `Wake on Magic Packet`、`Shutdown Wake Up`。
3. 记下**有线网卡**的 MAC（`ipconfig /all`），别用 Wi-Fi 那个。

### 盒子侧（发魔术包）

```bash
# 最省事：装个 wakeonlan
apt -y install wakeonlan
wakeonlan <MAC>

# 或者纯 python，不装任何东西
python3 - <<'EOF'
import socket, sys
mac = "AA:BB:CC:DD:EE:FF"
pkt = b'\xff'*6 + bytes.fromhex(mac.replace(':',''))*16
for addr in ('255.255.255.255', '<LAN_CIDR 的广播地址>', '<目标 IP>'):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    for port in (9, 7):
        s.sendto(pkt, (addr, port))
    s.close()
print("sent")
EOF
```

广播 + 子网广播 + 单播**三个地址都发**、9 和 7 两个端口都发，能覆盖绝大多数网卡的脾气。

> 🔴 **唤醒要在同一广播域**。盒子跟目标机不在一个 VLAN、或者中间隔着路由，魔术包过不去。

---

## 3. 笔记本：RTC 定时唤醒

思路：不是"从外面叫醒它"，而是**睡前给它定个闹钟**。

### 第一步：改电源策略（90% 的人卡在这）

```powershell
powercfg /q SCHEME_CURRENT SUB_SLEEP RTCWAKE      # 先看现值
```

默认是 **2 =「仅限重要的唤醒定时器」**。这个设置下，普通进程登记的定时器**登记成功、到点被静默忽略**，
连报错都没有。

```powershell
powercfg /setacvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1
powercfg /setdcvalueindex SCHEME_CURRENT SUB_SLEEP RTCWAKE 1
powercfg /setactive SCHEME_CURRENT
```

### 第二步：睡前挂定时器 + 睡眠

```python
import ctypes
from ctypes import wintypes

# 睡眠：必须用 ctypes，不能用 rundll32
ctypes.windll.powrprof.SetSuspendState(0, 0, 0)   # (bHibernate=0, bForce=0, bWakeupEventsDisabled=0)
```

> 🔴 **`rundll32 powrprof.dll,SetSuspendState 0,1,0` 是错的**：第二个参数落成 `bForce=1`，
> 会连带把「唤醒事件」一起禁掉，于是你设的定时器全部失效。

```python
# 定时唤醒（wake_at 是 unix 时间戳）
k = ctypes.windll.kernel32
h = k.CreateWaitableTimerW(None, True, None)
due = wintypes.LARGE_INTEGER(-int((wake_at - time.time()) * 10_000_000))  # 100ns 单位，负数=相对时间
k.SetWaitableTimer(h, ctypes.byref(due), 0, None, None, False)
```

```powershell
powercfg -waketimers     # 验证：应该能看到 pythonw.exe 设的那个时间点
```

> 🔴 **取消定时器的顺序不能反**：先 `CancelWaitableTimer(h)` → 再 `CloseHandle(h)` → 最后清字典。
> 反过来写，句柄提前丢了，旧定时器永远关不掉，用户手动唤醒之后还会挂着一颗哑弹。

---

## 4. 架构：让电脑来问盒子，而不是盒子去连电脑

```
面板 ──/pc/sleep?hours=N──► 命令队列（JSON 文件）
                              ▲
电脑 agent ──每 5 秒 GET /pc/poll──┘   取一条命令、上报心跳和 IP
电脑 agent ──POST /pc/report──► 唤醒诊断 → 面板显示 + 通知
面板 ──/pc/wol──► 直接发魔术包（这时电脑正睡着，不经过它）
```

为什么是**出站轮询**而不是盒子主动连电脑：

- Windows 的 WLAN 属「公用网络」配置档，**默认入站全 Block**，要放行得改防火墙，还容易改错；
- 笔记本 IP 会变，出站轮询顺便把 IP 自己报上来；
- 防火墙/杀软对"主动外连"更宽容。

---

## 5. 三个会骗人的坑

### ① 被 Windows 更新任务偷偷叫醒

症状：设了早上 8 点，结果睡了 53 分钟就醒。

```powershell
powercfg /lastwake
# 类型: 计时器
# 唤醒源: Windows 将执行 "NT TASK\Microsoft\Windows\UpdateOrchestrator\Reboot_AC" 计划的任务…
```

🔴 **`State=Disabled` 不等于不会被唤醒**。禁用只管"任务不运行"，已注册的唤醒定时器照样生效。
必须单独关 `Settings.WakeToRun`：

```powershell
$p = "\Microsoft\Windows\UpdateOrchestrator\"
$t = Get-ScheduledTask -TaskPath $p -TaskName "Reboot_AC"
$t.Settings.WakeToRun = $false
Set-ScheduledTask -InputObject $t
Disable-ScheduledTask -TaskPath $p -TaskName "Reboot_AC"

# 策略层再上一层保险，防止被 Windows 更新重置
$k = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU"
New-Item -Path $k -Force | Out-Null
New-ItemProperty -Path $k -Name "AUPowerManagement" -Value 0 -PropertyType DWord -Force
```

排查谁还开着唤醒：

```powershell
Get-ScheduledTask | Where-Object { $_.Settings.WakeToRun -eq $true } |
  Select-Object @{n='Task';e={$_.TaskPath + $_.TaskName}}, State
powercfg /waketimers      # 必须是空
```

> 连带后果：**被意外唤醒后，我们自己设的定时器会被取消**（agent 一看"醒了"就清定时器）。
> 所以发现被动醒过之后，要重新设一次。

### ② 关显示器把整个 agent 卡死

```python
# ❌ SendMessageW 是完全同步的广播：只要有一个顶层窗口没在泵消息，它就无限阻塞
user32.SendMessageW(0xFFFF, 0x0112, 0xF170, 2)
```

实测能卡死十分钟：心跳停、面板显示"睡了"、通知没发——但电脑其实早醒了。

```python
# ✅ 带超时 + SMTO_ABORTIFHUNG
res = ctypes.c_size_t(0)
ctypes.windll.user32.SendMessageTimeoutW(0xFFFF, 0x0112, 0xF170, 2, 0x0002, 1000, ctypes.byref(res))
```

判别方法：**面板的 `age_sec` 一直变大、但电脑明明能用** → agent 卡死，不是电脑在睡。

### ③ 「系统说成功」和「事情发生」隔着十万八千里

- 定时器登记返回成功 ≠ 到点会响（策略问题）；
- 唤醒包"已发送" ≠ 电脑收到（无线断电）；
- 面板显示"已下发" ≠ 电脑执行了（agent 掉线）。

所以这套东西的验收标准只有一个：**让它自己发回执**。
电脑醒来后主动上报一次诊断（`powercfg /lastwake` 的结果 + 睡了多久），
面板和通知里显示的是这个回执，不是"我点了按钮"。

**静默唤醒**：醒来先判唤醒源，不是电源键就关屏（`SC_MONITORPOWER=2`），人不在家不用点灯。
物理限制：S3 恢复时主板会先点亮背光，屏幕会闪一下才黑；想完全零亮只能合盖。

---

## 6. 面板上长什么样

| 接口 | 作用 |
| --- | --- |
| `GET /pc/status` | 在线状态、IP、心跳年龄、下次唤醒时间、上次唤醒结论 |
| `GET /pc/sleep?hours=N` / `?at=<unix>` | 入队休眠；`hours>0` 顺带定 N 小时后唤醒 |
| `GET /pc/wol` | 直接发魔术包（不经过电脑） |
| `GET /pc/cancel` | 清空命令队列 |

前端就三个按钮：**立刻睡** / **N 小时后醒** / **定时点醒**（08/12/15/18/20/22 这类钟点）。

> 钟点按钮的语义要写清楚：**目标时间已过就跳到明天**（今天 22:00 点「08」= 明天 08:00）；
> 「24h / 48h」是"从现在起 N 小时"，和钟点的"下一个该时刻"是两套语义，别混。

---

## 7. 验收

```bash
# 1. agent 在线、心跳新鲜
curl -s http://<BOX_IP>:<PANEL_PORT>/pc/status

# 2. 定时器能登记（不睡眠，安全）
#    Windows 侧：powercfg -waketimers  应看到 pythonw.exe 设的点
# 3. 策略是 1 不是 2
powercfg /q SCHEME_CURRENT SUB_SLEEP RTCWAKE | findstr 当前
# 4. 唤醒后确认是谁叫的
powercfg /lastwake      # 「唤醒计时器」= RTC 成功；「电源按钮」= 人为
# 5. age_sec 一直涨但电脑能用 → agent 卡死（见坑 ②）
```

短周期实测（推荐，别等隔夜）：`/pc/sleep?hours=0.05`（3 分钟后唤醒）→ 关掉屏幕走开 →
3 分钟后看它有没有自己醒、有没有发回执。

---

## 8. 这功能不适合谁

- **台式机关机（S5）后想远程开**：先确认 BIOS 支持 WoL + ErP 关闭，否则插智能插座是唯一办法（但等于硬断电）。
- **笔记本长期当服务器**：改"合盖不睡眠"更实际，别跟电源策略较劲。
- **指望它叫醒一台已拔电源的机器**：没有任何软件能做到。
