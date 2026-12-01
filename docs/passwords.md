# 密码库：Vaultwarden

> ⚠️ 把数据放在自建服务上，安全责任就从厂商转到了你；见 [DISCLAIMER.md](../DISCLAIMER.md)。

> 一句话：它是 **Bitwarden 服务端的轻量实现**，单个 Rust 二进制，跑在一个 docker 容器里，
> 手机和电脑继续用官方 Bitwarden 客户端，只是数据落在你自己的硬盘上。

跑起来之后的样子：手机 App 里那一堆密码，同步地址从 `bitwarden.com` 变成你自己的域名/IP，
条目一条不少、自动填充照用。占内存 30–60 MB，是这台机器上最省的重头服务。

---

## 1. 是不是必须 docker

**是主流做法，但不是必须。**

| 方式 | 优点 | 代价 |
| --- | --- | --- |
| **docker（推荐）** | 升级就是换镜像；依赖全打包好；arm64/amd64 官方镜像都有 | 多占一份镜像层（~50 MB） |
| 裸二进制 | 没有 docker 依赖 | 要自己解决 `web-vault` 静态文件、自启、升级 |
| 系统包 | 最省事 | 发行版里的版本通常落后很多，漏洞修得慢 |

低配盒子上一律用 docker，理由很简单：**它是唯一一个"你绝对不希望自己手搓"的服务**。
密码库出问题不是"打不开"，是"打不开而且里面的东西你还敢不敢用"。

---

## 2. 起容器

```bash
docker run -d --name vaultwarden --restart always \
  -p 8080:80 \
  -e DOMAIN="https://<你的域名或 tailnet 地址>" \
  -e SIGNUPS_ALLOWED=true \
  -e ADMIN_TOKEN='<先生成一个临时值>' \
  -e WEBSOCKET_ENABLED=true \
  -v <DATA_ROOT>/app/vaultwarden:/data \
  vaultwarden/server:latest
```

- **`/data` 是全部身家**：SQLite 库、附件、`rsa_key*`、`sends`。备份就是备份这一个目录。
- `DOMAIN` 必须填**客户端实际访问的地址**（含协议），填错会导致「能登录但附件打不开」。
- `SIGNUPS_ALLOWED=true` 只用于自己注册第一个账号，**注册完立刻改回 false 并重建容器**。
- `ADMIN_TOKEN` 别用明文：容器日志会警告，而且 `/admin` 页面对全网是一个入口。

```bash
# 生成 argon2 哈希当 ADMIN_TOKEN
docker run --rm -it vaultwarden/server /vaultwarden hash
```

> 🔴 **改任何 `-e` 都要重建容器**（`docker rm -f` 再 run），`docker restart` 不会重新读环境变量。

---

## 3. 怎么访问

| 场景 | 地址 | 说明 |
| --- | --- | --- |
| 家里 | `http://<BOX_IP>:8080` | 只在局域网，最省事 |
| 在外面 | `https://<tailnet 域名>` | 走 Tailscale，**不用开公网** |
| 给家人用 | 同上 | 每人一个账号，别共用 |

**不建议直接开公网。** 真要开，必须满足三条：HTTPS（有效证书）、反向代理、登录失败限流。
密码库暴露在公网上被爆破是常见事故，而 Tailscale 方案零成本、安全性还更高。

> 🔴 **手机 App 对证书很挑**：自签证书要么在手机上装 CA，要么 App 直接拒绝连接。
> 用 Tailscale 的 HTTPS 证书（`tailscale serve`）能省掉这一步。

---

## 4. 每天怎么备份

密码库的数据量很小（几 MB 到几十 MB），但**必须是一致性快照**——直接 `cp` 一个正在写的 SQLite 文件，
有概率拷到半截，恢复时打不开。

```bash
# 04:40 的备份脚本，核心三行
sqlite3 <DATA_ROOT>/app/vaultwarden/db.sqlite3 ".backup '/tmp/vw.db'"
tar czf <BACKUP_DIR>/vaultwarden-$(date +%F).tar.gz -C <DATA_ROOT>/app/vaultwarden \
    --exclude=db.sqlite3-wal --exclude=db.sqlite3-shm .
mv /tmp/vw.db <BACKUP_DIR>/ 2>/dev/null || true
```

三层（见 `docs/storage-backup.md` 第 5 节）：

1. 数据盘上每天一份归档（留 7 天）；
2. 夜间镜像把归档带到那块断电的备份盘；
3. 每周加密后推一份到云端（防「家里烧了」）。

> 🔴 **`rsa_key.pem` 必须一起备份**。丢了它，所有已登录的客户端会全部失效，得重新登录一遍；
> 条目还在，但家人会以为你把他们的数据弄丢了。

---

## 5. 灾难演练（别跳过）

备份有没有用，只有恢复过才知道。这套流程走一遍约 20 分钟：

```bash
# 1. 在另一台机器（或临时目录）起一个干净的容器，挂空目录
docker run -d --name vw-test -p 8081:80 -e DOMAIN="http://localhost:8081" \
  -v /tmp/vwtest:/data vaultwarden/server:latest

# 2. 停掉它，把备份解进去，再起来
docker stop vw-test
tar xzf vaultwarden-<日期>.tar.gz -C /tmp/vwtest/
docker start vw-test

# 3. 用手机/浏览器登录，确认条目数、附件、2FA 都在
# 4. 销毁测试容器
```

**验收标准**：能看到条目列表、能打开一个附件、能正常新增一条。

---

## 6. 坑

| 症状 | 根因 | 解法 |
| --- | --- | --- |
| 能登录，附件/图标打不开 | `DOMAIN` 配错（协议或端口不对） | 填客户端实际访问的完整地址，改完重建容器 |
| 手机 App 报证书错误 | 自签证书 / 域名与证书不匹配 | 用有效证书（Tailscale serve 或 Let's Encrypt） |
| 🔴 恢复后所有设备都要重新登录 | `rsa_key.pem` 没备份 | 备份整个 `/data`，不要只备 `db.sqlite3` |
| 🔴 恢复后库打不开 | `cp` 了正在写的 SQLite | 用 `sqlite3 .backup` 或先停容器 |
| 忘了主密码 | 零知识设计，**服务端也解不开** | 用 `/admin` 给账号发密码重置邮件（`SMTP` 配好才有用），或删账号重建（条目一起没） |
| 2FA 丢了进不去 | TOTP 只在手机上 | `/admin` 里手动关掉该账号的两步验证 |
| 升级后起不来 | 跨版本跳太多 | 先备份 `/data`，再按发布说明逐个大版本升 |
| 内存突然涨到 200MB | 图标抓取/WebSocket 堆积 | 关 `ICON_DOWNLOAD`，或给它 `MemoryMax` |

---

## 7. 验收

```bash
docker ps | grep vaultwarden                    # 在跑
curl -s -o /dev/null -w '%{http_code}\n' http://<BOX_IP>:8080/    # 200
ls -lh <DATA_ROOT>/app/vaultwarden/ | head      # db.sqlite3 + rsa_key 都在
ls -lh <BACKUP_DIR>/ | grep vaultwarden         # 今天的归档有
# 手机：改一条密码 → 电脑上刷新能看到 → 双向同步正常
```
