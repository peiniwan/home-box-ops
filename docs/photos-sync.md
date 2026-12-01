# 相册、多设备同步、共享盘

> 三件事经常一起出现：「手机照片自动回家」「电视能看电脑里的片」「笔记在几个设备之间对齐」。
> 它们共用同一个目录和同一个属主，装之前先把 `docs/install.md` 第 6 节的目录约定做完。

---

## 1. PhotoPrism（自建相册）

### 起容器

```bash
docker run -d --name photoprism --restart always \
  -p 2342:2342 \
  -e PHOTOPRISM_ADMIN_USER="admin" \
  -e PHOTOPRISM_ADMIN_PASSWORD="<自己定一个，别用默认>" \
  -e PHOTOPRISM_SITE_URL="http://<BOX_IP>:2342/" \
  -e PHOTOPRISM_ORIGINALS_LIMIT=5000 \
  -e PHOTOPRISM_READONLY=false \
  -e PHOTOPRISM_AUTO_INDEX=86400 \
  -e PHOTOPRISM_DISABLE_TENSORFLOW=true \
  -e PHOTOPRISM_DISABLE_FACES=true \
  -e PHOTOPRISM_DISABLE_CLASSIFICATION=true \
  -e GOMEMLIMIT=384MiB -e GOGC=50 \
  -v <DATA_ROOT>/app/photoprism:/photoprism/storage \
  -v <DATA_ROOT>/share/photos:/photoprism/originals \
  photoprism/photoprism:latest
```

`GOMEMLIMIT` + `GOGC` 这两个环境变量是低配机器上的救命参数，实测 RSS 从 469M 降到 336M。

> 🔴 **改任何 `-e` 都必须重建容器**（`docker rm -f` 再 `docker run`）。`docker restart` 不生效。

### 索引：别指望 `AUTO_INDEX`

`AUTO_INDEX=86400` 只是「防止空转」，**不保证新同步进来的照片被收进库**（实测有两天没捡到）。
所以自己排一个任务：

```bash
# 每天 05:30 索引（mode:update），06:00 同步相册
# 顺序不能反：先索引，再同步相册，否则相册会引用不存在的照片
photoprism index --path <originals> --mode update
```

- `mode:update` 是增量的，每天跑没问题。
- `mode:cleanup`（清孤儿索引和缩略图）一周一次足够，缓存能占十几 G。
- **`--force` 全量重扫永远不要自动化**：一万五千张要跑一整晚，还顶内存。

### 人脸 / 自动分类：默认关着

理由很实在：2G 内存下，分类准确率对家庭照片基本不可用（实测两个标签全错），而人脸聚类峰值要 600M。

真要用：

```bash
# 1. 打开特性（settings.yml 里 Features: People 默认是 false）
# 2. 按月份切段跑，每段跑完写 done 文件，才能断点续跑
# 3. 跑完 docker restart photoprism 才生效
```

> 🔴 **聚类跑完「人物」侧栏不出现、标签是灰的，不是识别失败** —— 是 `Features: People` 还是 `false`。
> 用 API 复核 `settings.features.people=true` 且 `count.people>0` 才算成功。
> 而且这时你也没法「先给一张脸命名」——那个入口就在灰标签里。要造第一个人只能写库（先备份 `index.db`），
> 或者干脆等它自己出现。

### 删照片要真的删磁盘

需要同时满足：`READONLY=false` + 原图目录 `rw` 挂载。而且删除是**两步**：
先归档（`deleted_at` 置值），再在「归档」视图里永久删除。直接删未归档的会报「未选择任何项目」——
**这不是权限问题**。

> ⚠️ 归档的照片**不进任何相册**，搜索也为空。所以别做「归档相册」，做不出来。

### 相册页是空的

索引只建相册壳，不写关联表。来源相册要用 API 建（`Type:"album"`），再每天补一次新照片。
没有新增时保持静默，别每天推一条「同步完成 0 张」。

---

## 2. Syncthing（多设备同步）

### 配对必须双向

```
盒子：添加设备（填手机的 device ID）→ 共享文件夹
手机：接受 → 添加盒子为设备
```

只做单向 → 永远 `connected=false`，手机端只会显示「未找到文件夹」。

接受对方的 offer 时**复用它的文件夹 ID**，不要新建一个。

### 嵌套文件夹会被转发两遍

如果 A 文件夹包含了 B 文件夹，而两个都共享了，手机会把自己上传的照片再下载回来一次。
**同一份数据只共享最外层那一个。**

### 不必连 WiFi：同步走公网，用流量也能传

手机上装 Syncthing 后，它和盒子之间是**走公网打洞**的，不需要和盒子在同一个 WiFi 下。
所以人在外面拍的照片，一样会自己传回家。

但两件事得知道：

- **走中继时很慢**：两边都在 NAT 后面、打不通直连时会走中继，实测只有 0.2 MB/s 左右。
  几十 G 的相册在这种速度下要走好几天，而且吃手机流量。
- **大文件建议等 WiFi**：手机上把「仅 WiFi 同步」打开，只让照片这类小文件走流量；
  视频备份之类的，回到 WiFi 再传。

> 手机端的开关一般在同步文件夹设置里：`仅通过 WiFi 同步`（Android）/ 后台刷新（iOS 需要 App 在前台）。

### 「这个子目录不要，别的照旧」

在文件夹根的 `.stignore` 里写**根锚定**的路径：

```
/影音/电影
```

验证方式是自证：

```bash
# localFiles 不再增长 = 忽略生效
curl -s -H "X-API-Key: $ST_KEY" "http://127.0.0.1:8384/rest/db/status?folder=<id>" | grep localFiles
```

> 🔴 **忽略不会删两端已有的文件**。要真正腾空间得手动删。
> 🔴 **Syncthing 的 ignores 接口是整表替换**，不是追加。只用 GET 读，别手滑 POST —— 踩过，触发过 2G 回拉。

### 恢复某个被忽略的子目录

删掉那行 → `POST /rest/db/scan` → 首次索引按 USB2 实际速度算（18G ≈ 15 分钟）。
`state: scanning` 且 `globalBytes` 在涨就不是卡死。扫完对端会整份下载，**先确认它有那么大空间**。

### 同步慢

```bash
syncthing cli show connections    # 看是 direct 还是 relay
```

走中继通常只有 0.2 MB/s，还烧流量。**先暂停，等回到局域网再开**。大传输前先看链路，别让几十 G 走手机流量。

### 手机照片的 mtime 不可信

手机经 Syncthing 传上来的照片会保留原始 mtime。所以「今天有没有漏照片」不能看文件 mtime，
要看相册库的 `files.created_at`。

---

## 3. Samba（共享盘）

最小配置：

```ini
# /etc/samba/smb.conf
[global]
   workgroup = WORKGROUP
   server min protocol = SMB2_02
   map to guest = never
   unix charset = UTF-8
   log file = /var/log/samba/log.%m
   max log size = 1000

[share]
   path = <DATA_ROOT>/share
   browseable = yes
   read only = no
   valid users = share
   force user = share
   force group = share
   create mask = 0664
   directory mask = 0775
```

```bash
smbpasswd -a share
systemctl restart smbd
smbclient -L //<BOX_IP> -U share
```

**老电视只能 SMB1**：临时把 `server min protocol` 降到 `NT1`，并且清楚这等于降低了安全性，
只在「这台设备独占一个 VLAN / 只在家庭内网」时接受。

### 「手机/盒子看片卡」

别急着换盘、重装 Samba。先量三样：

1. 实际发送速率（`iftop` / `nload`）；
2. 片子的**每秒峰值码率**（`ffprobe` 算，见 `docs/media.md`）；
3. TCP 重传（`netstat -s | grep -i retrans`）。

**发得比峰值多、且零重传 = 链路没问题**，卡在播放器的 SMB 小读块缓存（一问一答，被 RTT 拖死）。
解法：调大播放器网络缓存，或者改走 HTTP 直链 —— 后者实测能从 1 MB/s 回到 2–3 MB/s。

---

## 4. HTTP 直链 + 播放列表（手机/平板最省事）

```nginx
server {
    listen 8090;
    root <DATA_ROOT>/share/media;
    autoindex on;
    charset utf-8;
    location / {
        add_header Accept-Ranges bytes;      # 拖进度条要靠它
    }
}
```

```bash
nginx -t && systemctl reload nginx            # 🔴 只 reload，不 restart
ss -ltnp | grep 8090                          # 必须真的在听
curl -sI http://127.0.0.1:8090/ | head -3
```

**播放列表 `.m3u` 的条目必须写完整 URL**，不然某些播放器（Android VLC）只出一个视频：

```
#EXTM3U
#EXTINF:-1,沙丘2 (2024)
http://<BOX_IP>:8090/movies/%E6%B2%99%E4%B8%982%20(2024).mkv
```

自动维护：用 systemd path unit 监听目录变化 → 防抖 15 秒 → 重建列表。
生成脚本要**先比对内容**，一样就不重写文件（否则每 15 分钟改一次 mtime，同步软件跟着白推一遍全量）。

> 🔴 **浏览器不能直接播 `.m3u`**：服务器回的是 `audio/mpegurl`，Chrome 把它丢给内置媒体元素 → 黑屏。
> 正确用法是 VLC「打开网络串流」/ PotPlayer / TVBox 把 URL 当订阅地址填。

---

## 5. 验收

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://<BOX_IP>:2342/        # 相册
curl -s -o /dev/null -w '%{http_code}\n' http://<BOX_IP>:8384/        # 同步
smbclient -L //<BOX_IP> -U share -N | head                            # 共享
curl -sI http://<BOX_IP>:8090/<某个文件> | grep -i 'accept-ranges'    # 206/bytes
# 手机上：拍一张照（家里 WiFi 或蜂窝都行）→ 5 分钟内家里出现 → 相册里能看到
```
