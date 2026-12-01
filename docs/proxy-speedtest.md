# 怎么测「哪个节点快」（以及为什么你上次测错了）

> 这份文档存在的理由：第一次测「三个订阅谁快」，凭单次测量得出「A 比 B 快 28%」，
> 40 分钟后再测**结论完全反转**（B 快一倍）。下面这套流程就是那次翻车之后定的。

---

## 三条铁律

1. **延迟 ≠ 速度 ≠ 页面体感。** 三个指标要分开测，谁也不代表谁。
2. **单次测量不作数。** 同一时间段、每项至少 3 次，取平均或中位数。跨时间对比更别做。
3. **按目标站点分开测。** 同一个节点测 Cloudflare 和测 Google，会得出相反的排名。

---

## 一、测延迟（最快，但只反映握手）

```bash
TOK=$(sed -n 's/^secret: *//p' /etc/mihomo/config.yaml | head -1 | tr -d '\r')
P=<provider 名>

# 触发整组健康检查（会刷新每个节点的 history.delay）
curl -s -H "Authorization: Bearer $TOK" \
     "http://127.0.0.1:9090/providers/proxies/$P/healthcheck"

# 读结果：有效数 / 中位数 / 最快三个
curl -s -H "Authorization: Bearer $TOK" \
     "http://127.0.0.1:9090/providers/proxies/$P" | python3 -c "
import json,sys,statistics
d=json.load(sys.stdin); ps=d.get('proxies') or []
v=[(x['history'][-1]['delay'],x['name']) for x in ps
   if x.get('history') and x['history'][-1].get('delay')]
v.sort(); good=[x for x in v if 0 < x[0] < 900]
print('有效 %d/%d  中位 %s ms  最快 %s ms' % (len(good), len(ps),
      int(statistics.median([x[0] for x in good])) if good else '-',
      good[0][0] if good else '-'))
for dly,nm in good[:3]: print('  %4dms  %s' % (dly, nm))"
```

- 只信 `alive == true` **且** `delay > 0` 的。`delay=0` 是「没测到」，不是 0 毫秒。
- 组内 `url-test` 的打分和这里的 healthcheck 是**两次独立测试**（时刻不同），结果可能不一致。

---

## 二、测吞吐（必须切到具体节点）

🔴 **`PUT /proxies/GLOBAL` 不生效** —— 实测怎么切 `now` 都是 `DIRECT`。别在这上面浪费时间。

能用的入口只有策略组：

```bash
put(){  # $1=组名 $2=目标节点
  local g=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$1")
  curl -s -o /dev/null -X PUT -H "Authorization: Bearer $TOK" \
       -H "Content-Type: application/json" -d "{\"name\":\"$2\"}" \
       "http://127.0.0.1:9090/proxies/$g"
}

SRC="https://speed.cloudflare.com/__down?bytes=20000000"
put <组名> "<节点名>"; sleep 1
for i in 1 2 3; do
  curl -s -o /dev/null -m 7 -x http://127.0.0.1:7890 -w "%{speed_download}\n" "$SRC"
done   # 输出是 B/s：÷1048576 = MB/s，×8 = Mbps
```

- 🔴 **`bytes=20000000`（2000 万）合适；`bytes=100000000`（1 亿）会返回 0 字节**。
- `-m 7` 就够，别设太长。
- 测完记得 `put` 回默认值；脚本里用 `trap ... EXIT` 兜底。

---

## 三、测真实页面（最贴近体感，必做）

```bash
curl -s -o /dev/null -m 15 -x http://127.0.0.1:7890 \
  -w "DNS %{time_namelookup}  连接 %{time_connect}  TLS %{time_appconnect}  总 %{time_total}\n" \
  https://www.google.com
```

**拆开看，TLS 那一段才是浏览器的体感大头。** 实测：

| 节点 | DNS | TCP | **TLS** | 总 |
| --- | --- | --- | --- | --- |
| A 家 日本05 | 0.08ms | 0.6ms | **1.34s** | 1.10s |
| B 家 美国05 | 0.08ms | 0.6ms | **0.39s** | 0.79s |

而组内 `url-test` 当时用裸 HTTP 测，完全看不出这个差别 —— 这就是把测速口径从 `http://` 改成 `https://` 的原因。

---

## 四、按目标站点选源

| 要判断的 | 用什么源 | 备注 |
| --- | --- | --- |
| 通用带宽 | `https://speed.cloudflare.com/__down?bytes=20000000` | 最稳 |
| **YouTube** | `https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb`（147MB） | Google 自家 CDN，与 googlevideo 同网络 |
| Telegram | `https://telegram.org` | 顺带验 TG 组 |
| 网页体感 | `https://www.google.com` | 取 `time_total` 平均值 |

🔴 `https://storage.googleapis.com/gtv-videos-bucket/sample/BigBuckBunny.mp4` **已经 403**，别再试。

🔴 **同一节点测 Cloudflare 和测 Google 会反转排名**（实测）：

| 节点 | Cloudflare | Google CDN |
| --- | --- | --- |
| A 家 日本10 | **10.5 MB/s** | 3.73 MB/s |
| B 家 新加坡 | 8.9 MB/s | **6.90 MB/s** |

前者是专线中转，到 CF 快、到 Google 一般；后者直连落地，到 Google 互连更好。
**判断「能不能看 YouTube」，只看 Google 口径。**

---

## 五、踩过的坑

| 坑 | 现象 | 真相 / 解法 |
| --- | --- | --- |
| `PUT /proxies/GLOBAL` | 切换后 `now` 永远是 DIRECT | GLOBAL 不支持手动指定，换常规策略组 |
| 临时实例的 `file` provider | `path is not subpath of home directory` | path 必须在 `-d` 目录**里面**：先 `cp` 到 `./providers/` 再用相对路径 |
| 临时实例 kill 不干净 | 新实例 `bind: address already in use` 之后**静默空转**（进程在、API 能读、流量全不通、测速全 0） | 起之前 `pkill -f "mihomo -d /tmp/xxx"` + `ss -lntp \| grep 端口` 确认。**更省事：不开临时实例，直接在生产的组上切** |
| 查 `/proxies/{节点名}` 返回 404 | — | 不是错误，是「已经到节点层」的信号 |
| Python `urllib` 走 http 代理测 https | `speed_download` 恒为 0 | 用 `curl -x`，别用 urllib |
| 组测速用 `http://` generate_204 | 自动选中的节点实际浏览很慢 | 裸 HTTP 量不到 TLS；全改 `https://` + `expected-status` |
| 单次测量 | 结论 40 分钟后反转 | 同时间段 + 多次 + 取平均 |

---

## 六、一分钟体检

```bash
TOK=$(sed -n 's/^secret: *//p' /etc/mihomo/config.yaml | head -1 | tr -d '\r')
curl -s -H "Authorization: Bearer $TOK" http://127.0.0.1:9090/version
for g in 节点选择 自动选择 快速站点 AI节点 TG; do
  enc=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$g")
  printf "%-8s " "$g"
  curl -s -H "Authorization: Bearer $TOK" "http://127.0.0.1:9090/proxies/$enc" | grep -oE '"now":"[^"]*"'
done
```

---

## 七、对外汇报别把话说满

- 单线程测速偏保守，多线程并发下绝对值都会更高，**相对差距基本不变**。
- `dl.google.com` 与 `googlevideo.com` 同属 Google CDN，但**不完全等同**，用它代表 YouTube 是近似。
- 样本量小（每项 3–4 次）时，**只报趋势，别报精确倍数**。
- 「延迟 200ms 但很快」和「延迟 20ms 但很慢」都真实存在 —— 中转节点就长这样。
