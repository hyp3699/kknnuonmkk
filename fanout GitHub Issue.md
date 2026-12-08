# fanout 代码审查 · GitHub Issue 草稿

> **使用说明**
> - 下面每个 `---` 分隔的部分是一个独立的 Issue：标题、建议标签、正文，可以直接复制。
> - **S1–S6 是安全问题，建议先走 GitHub 的私密漏洞报告**（仓库 → Security → Report a vulnerability），或者私下联系作者，等修复后再公开。在公开 Issue 里贴出来，等于告诉所有人怎么利用。
> - 审查基于 `main` 分支（2026-12-08 拉取），是纯代码阅读，没有编译和运行。行号以当时的代码为准。

---

## Issue 0（汇总）

**标题：** [Tracking] 代码审查发现的问题汇总

**标签：** `tracking`

**正文：**

读了 fanout 的核心代码（认证、SOCKS5/UDP、隧道生命周期、健康检查、状态持久化、更新、nginx/证书、订阅服务、前端），发现以下问题。审查是纯代码阅读，没有实际运行，欢迎指正。

**严重（安全）**
- [ ] S1 隧道没有防泄漏开关，掉线或重连时流量从母机真实 IP 出去
- [ ] S2 SOCKS5 域名解析很可能走母机 DNS
- [ ] S3 代理用户能访问本机服务：面板免登录接口、登录限流绕过、订阅泄露
- [ ] S4 UDP ASSOCIATE 中继端口对任何来源开放
- [ ] S5 二进制更新缺少可靠校验，以 root 身份运行未校验的下载文件
- [ ] S6 `sb.sh` 把 `/etc/sing-box` 设为 777，可在本机提权

**中等**
- [ ] M1 并发与数据一致性（state.json 写坏、Tunnel 字段数据竞争、Swap 竞态、Stop 资源泄漏、登录限流竞态）
- [ ] M2 回滚与运维可靠性（nginx 删除回滚失效、sing-box 回滚 ETXTBSY、绕过 netns 防护、IP 证书续期强杀 80 端口、固定 `/tmp` 路径）

**轻微**
- [ ] L1 若干小问题汇总

---

## Issue S1

**标题：** [Security] 隧道没有防泄漏开关：OpenVPN 掉线或重连期间，SOCKS5 流量从母机真实 IP 出去

**标签：** `security` `bug`

**正文：**

### 问题
隧道网络命名空间的默认路由是 `default via 10.x.x.1`（`tunnel.go:172`），出网靠母机做 MASQUERADE。VPN 路由只是 OpenVPN 推下来、盖在这条默认路由上面。OpenVPN 一旦不在，命名空间照样能上网，只不过出口变回了母机 IP。`health.go` 里 `tunnelHealthy` 的注释也写到了这一点。

### 泄漏窗口
1. **掉线到被发现之间**：健康检查每 10 秒一次，连续失败 2 次才判定掉线，至少约 20 秒。
2. **重连期间**：`reconnect` 会重建命名空间，但旧的 SOCKS 监听不关（`manager.go:233`，`t.listener != nil` 时跳过）。等 tun0 最多 40 秒，每轮最多试 6 个候选节点，`persist=true` 时还会无限退避重试。这段时间里新建的 SOCKS 连接都走母机出口。
3. **出口 IP 判定**：`probeExitIP` 只检查返回值是不是合法 IP，不和母机公网 IP 比较。节点配置没推 `redirect-gateway` 时，会把母机 IP 当作出口 IP 标记为 `up`。

### 复现思路
1. 建一条隧道，确认 SOCKS5 出口是 VPN IP。
2. `ip netns exec fo<N> pkill openvpn`
3. 20 秒内通过这个 SOCKS5 端口访问 `api.ipify.org`，返回的是母机 IP。

### 建议修复
- 命名空间里只给 VPN 服务器 IP 留一条走 veth 的主机路由，默认路由指向 tun0；或者在命名空间里加 iptables 规则，丢弃所有不走 `tun0` 的出站（发往 VPN 服务器的除外）。
- 隧道状态不是 `up` 时，拒绝新的 SOCKS 连接。
- `probeExitIP` 拿到的 IP 和母机公网 IP 相同时，判定失败。

---

## Issue S2

**标题：** [Security] SOCKS5 域名目标的 DNS 解析很可能走母机，泄露访问目标

**标签：** `security` `bug`

**正文：**

### 问题
`netns.go:45` 在切进隧道命名空间的线程上调用 `net.Dial(forceIPv4Network(network), addr)`。`addr` 是域名时（SOCKS5 ATYP=0x03，`socks5.go` 注释也写了"域名在本进程内解析"），Go 解析器有两个问题：

- 解析读的是母机的 `/etc/resolv.conf`。`/etc/netns/<ns>/resolv.conf` 只对 `ip netns exec` 启动的进程生效，对本进程无效。
- Go 内部的解析会在另一个 goroutine 里进行（singleflight），那个 goroutine 可能跑在没有切进命名空间的线程上。

结果是，DNS 查询很可能从母机网络、用母机配置的 DNS 发出去，访问了哪些域名就暴露出来了。

### 验证思路
在母机的出口网卡上 `tcpdump -n port 53`，然后通过 SOCKS5 访问一个域名目标（`socks5h://`），看看有没有对应的 DNS 查询。

### 建议修复
- 先在隧道里把域名解析成 IP，再拨号。可以用自定义的 `net.Resolver{PreferGo: true, Dial: ...}`，让它的 `Dial` 同样走 `dialerInNetns`，DNS 服务器写死成隧道内可达的地址。
- 或者干脆把解析交给隧道内的一个小代理/解析器进程。

---

## Issue S3

**标题：** [Security] 代理用户可以访问本机服务：面板免登录接口、登录限流绕过、任意用户订阅泄露

**标签：** `security` `bug`

**正文：**

### 根因
很多地方把"请求来自本机（loopback）"当成可信，但代理用户本来就能连到本机：

- 面板监听在 `127.0.0.1`。
- 订阅服务 `sub_service.py` 监听在 `127.0.0.1:18080`，路径是 `/sub/<用户名>`，没有任何密钥。
- sing-box 的路由会把发往私有地址的流量直连（例如 `sb.sh:11612` 生成的 `ip_is_private → direct`），审查中没找到针对 `127.0.0.0/8` 或本机 IP 的 reject 规则。

所以任何一个 sing-box 订阅用户，都能通过自己的代理去访问 `127.0.0.1` 上的这些服务。

### 本机来源享有的特权
| 位置 | 行为 |
|---|---|
| `auth.go:430` | `/sub-json/<用户名>` 只要来自本机就免登录，返回该用户的完整节点配置 |
| `auth.go` 里的 `clientIP` | 本机来源时直接采信 `X-Real-IP` / `X-Forwarded-For` |
| `settings.go` 里的 `httpsOnly` | 只看 `X-Forwarded-Proto: https` 请求头，客户端可以自己带 |
| `sub_service.py` | 猜中用户名就能拿到对方的订阅（含 UUID 和密码） |

### 影响
- 订阅用户可以枚举用户名，拿走其他用户的凭据。
- 每次请求换一个伪造的 `X-Real-IP`，登录失败锁定（8 次 / 2 分钟）就完全失效，可以无限暴力破解面板口令。
- 面板里添加 Cloudflare 隧道路由时可以填任意端口（`cf_manage.go:201`、`:873`）。如果有人把公网域名指向面板端口，所有公网请求看起来都"来自本机"，上面这些特权就对全网开放了。

### 复现思路
用任一订阅节点作为代理，请求 `http://127.0.0.1:<面板端口>/sub-json/<已知用户名>`，带上 `X-Forwarded-Proto: https`；或者请求 `http://127.0.0.1:18080/sub/<用户名>`。

### 建议修复
- sing-box 路由最前面加一条规则：目标是 `127.0.0.0/8`、`::1` 和本机 IP 时直接 reject。
- `/sub-json/` 和 `sub_service.py` 都改成校验每个用户自己的随机令牌（或者 localtoken），不要只看来源 IP。
- 只信任 nginx 加上的请求头：让 nginx 额外带一个共享密钥头，面板校验它，并且忽略客户端自带的 `X-Real-IP` / `X-Forwarded-*`。
- 隧道路由禁止指向面板端口和 18080。

---

## Issue S4

**标题：** [Security] UDP ASSOCIATE 中继端口不校验来源，任何人都能免认证借用出口

**标签：** `security` `bug`

**正文：**

### 问题
`udp.go:31` 的中继 socket 监听在 `0.0.0.0` 的随机端口上；`udp.go:68` 收包时不检查来源地址。只要这条关联还活着（每收到一个包就续 60 秒），任何扫到这个 UDP 端口的人都能不经认证通过 VPN 出口发 UDP 流量，也可能被用来做反射或放大攻击。

另外，`sessions` 没有数量上限。往一条关联里灌大量不同的目标地址，就能耗尽文件描述符和 goroutine。

### 建议修复
- RFC 1928 要求中继只接受来自对应客户端的包：只处理来源 IP 等于 TCP 控制连接对端 IP 的包。如果客户端在请求里给出了 DST.ADDR/PORT，还要按它限制来源端口。
- 给每条关联的会话数设上限，比如 256，超过就丢弃。

---

## Issue S5

**标题：** [Security] 二进制更新缺少可靠校验：sing-box 网页更新会以 root 身份运行未经任何校验的下载文件

**标签：** `security`

**正文：**

### 问题
| 更新路径 | 现状 |
|---|---|
| sing-box 网页更新（`update_singbox.go` 的 `applySingboxUpdateInner`） | **没有任何哈希或签名校验**。解包后立刻以 root 运行新二进制（`newBin version`、`newBin check -C <配置目录>`）。所谓的"版本号校验"，看的是这个二进制自己打印出来的版本号，起不到校验作用 |
| fanout 自我更新（`update.go` 的 `applyUpdate`） | `checksums.txt` 不存在就直接跳过校验；存在时也和安装包来自同一个 release，只能防传输损坏，防不了篡改 |
| cloudflared 首次安装（`tunnel_quick.go:245-247`） | 直接 curl 下载 `releases/latest`，不校验。而 cloudflared 的更新路径会核对 SHA256，两边不一致 |
| `sb.sh:3104-3106` | 安装 sing-box 时同样不校验 |

### 影响
release 仓库或发布账号一旦被盗，用户点一下"更新"，服务器就会被拿下（root 权限）。

### 建议修复
- 发布时对安装包签名（minisign、cosign 或 GPG），公钥内置在程序里，验签通过后才解包、才执行。
- 至少做到：没有可信校验和就拒绝安装；验签通过之前不运行下载回来的二进制。
- cloudflared 首次安装复用更新路径里的 SHA256 校验逻辑。

---

## Issue S6

**标题：** [Security] `sb.sh` 把 `/etc/sing-box` 设为 777，本机任意用户可以替换以 root 运行的二进制

**标签：** `security` `bug`

**正文：**

### 问题
`sb.sh:3089`：

```bash
[ ! -d "${work_dir}" ] && mkdir -p "${work_dir}" && chmod 777 "${work_dir}" && mkdir -p "${conf_dir}"
```

后面 3108 行只做了 `chown root:root ${work_dir}`，权限没有收回来。

### 影响
这个目录里有以 root 运行的 `/etc/sing-box/sing-box`、TLS 私钥和全部配置。机器上任何普通用户，或者任何被攻破的低权限服务，都可以：
- 替换 sing-box 二进制，等下次重启拿到 root；
- 读取或替换私钥和配置，拿到全部用户凭据。

### 建议修复
改成 `chmod 700`（或者 755），私钥单独设 600。另外给已经装好的实例补一个迁移步骤，把权限改回来。

---

## Issue M1

**标题：** 并发与数据一致性问题：state.json 可能写坏、Tunnel 字段数据竞争、Swap/Stop 竞态、登录限流可被并发绕过

**标签：** `bug` `concurrency`

**正文：**

建议先用 `go test -race` 和一次手动的"快速连点换节点 + 停止"压测确认。

1. **`saveState` 并发写同一个临时文件**（`state.go:60`）
   多个 goroutine（隧道拉起、重连、`SetCred`、恢复）同时写 `state.json.tmp`，没有加锁。内容可能交错，也可能把写了一半的文件 rename 成正式文件。state.json 一坏，SOCKS5 凭据就丢了，已分发的客户端会全部断开。另外它在不加锁的情况下读 `t.Cred`，和 `setCredential` 构成数据竞争。
   → 加一把专门的保存锁，或者每次用唯一的临时文件名；读凭据改用 `t.credential()`。

2. **`Tunnel` 字段无锁读写**
   `Status`、`Node`、`Err`、`ExitIP`、`ovpn`、`listener` 会被后台 goroutine、HTTP 处理函数和健康检查同时读写，只有 `Cred`、`swapped`、`prevHost` 有 `t.mu` 保护。
   → 统一用 `t.mu` 保护，或者给这些字段加访问方法。

3. **`Swap` 先检查后执行的竞态**（`manager.go:328`）
   不加锁判断 `Status == "starting"`。两次快速点击，或者点击时正好撞上健康检查触发重连，就可能有两个 `bringUpPersist` 同时操作同一个命名空间和同一个 OpenVPN。
   另外，`WatchHealth` 里的 `fails` 计数在重连后不会清零，刚重连好的隧道只要再失败一次就会立刻再重连，`healthFailures = 2` 实际没起作用。
   → 每条隧道加一个"正在重连"标志，用 CAS 或锁来判断；重连时把失败计数清零。

4. **`Stop` 和正在进行的拉起之间存在竞态，导致资源泄漏**（`tunnel.go:251`、`manager.go:233`）
   `Stop()` 关掉监听、杀掉 OpenVPN 之后，正在跑的 `tryNode` 仍然会给 `t.ovpn` 赋值，或者调用 `t.serve()` 重新监听端口，留下孤儿 OpenVPN 进程或者一直占着的端口。`persist=false` 分支还会把 `stopped` 改写成 `failed`。
   → `tryNode` 每一步之后都检查 `tunnelActive`，失败时自行清理；只有在锁内确认隧道仍然有效时才写 `ovpn`、`listener`。

5. **登录失败锁定可以用并发请求绕过**（`auth.go:539`）
   先 `blocked()` 检查，校验失败后才 `recordFail()`，中间还 `sleep 600ms`。同时发出几百个请求，在被锁之前它们都能通过检查。
   → 检查和计数放进同一把锁里原子完成，或者限制每个 IP 同时只能有一个登录请求在处理。

---

## Issue M2

**标题：** 回滚与运维可靠性问题：nginx 删除回滚失效、sing-box 回滚 ETXTBSY、大量命令绕过 netns 防护等

**标签：** `bug`

**正文：**

1. **删除 nginx 站点时回滚不生效**（`nginx.go` 的 `deleteNginxSite`）
   先 `moveToTrash` 把文件挪走，再调 `writeNginxVerified(path, blob, true)`。后者读"原文件"时文件已经不在了，所以 `had=false`，`nginx -t` 失败时的恢复动作只是再删一次，站点不会被放回来。
   → 先不挪走，改成"原位删除 → 校验 → 失败就把内容写回"；校验通过以后再把备份放进回收目录。

2. **sing-box 更新失败时的回滚可能没有真正发生**（`update_singbox.go`）
   回滚用 `copyFileMode(backup, self)` 原地覆盖可能正在运行的二进制，会遇到 `ETXTBSY`；错误被 `_ =` 忽略了，界面上还是显示"已回滚旧版本"。cloudflared 那边的注释写到过这个坑，已经改用 `replaceBinaryAtomic`。
   → 改用 `replaceBinaryAtomic`，并检查回滚的返回值。

3. **大量系统命令绕过了 netns 防护**
   `netnsguard.go` 记录过一次事故：在隧道命名空间里 fork 出来的子进程会继承隧道的网络环境。但 `adminExec`、`runWithTimeout` 都注释了"故意不走 inMainNetns"，导致下面这些命令都不受保护：
   - `nft add/delete`（约 13 处）
   - `nginx -s`、`systemctl start/restart`
   - `ss -lntu`
   - `curl`、`acme.sh`
   - 更新时运行新二进制

   按事故描述的机制，防火墙规则可能加进隧道内部，nginx 可能被拉起在隧道里。
   → 统一走 `cmdRun` / `cmdCombined`；单测里需要的话，替换执行函数本身，而不是绕开防护。

4. **IP 证书每次续期都会强杀 80 端口上的所有进程**（`certs.go` 的 `release80Script`）
   IP 证书用的是 Let's Encrypt shortlived，大约每 3 天续一次。每次续期前，pre-hook 都会 `systemctl stop` 占用 80 端口的服务，再 `kill -9` 加 `fuser -k -9 80/tcp`。sing-box 如果有入站占着 80，所有用户每几天就会断一次线；不是 systemd 管理的进程被杀掉以后不会被拉起。
   → 用 webroot 模式或 nginx 模式签发，或者只在 80 端口空闲时才用 standalone，不要强杀。

5. **root 使用固定的 `/tmp` 路径**
   - `/tmp/acme_install.sh`（`certs.go:935-943`、`sb.sh:2514`）：下载后只粗略检查内容里有没有 "acme.sh"，就用 bash 执行。
   - `/tmp/sing-box-sub.txt`（`sb.sh:4682`）：里面是全部用户的订阅链接，按默认权限其他用户可读。
   - `/tmp/cloudflared.json`（`sb.sh:10819`）。
   - 另外 `sb.sh:2138` 有 `curl ... | sh` 的写法。

   本机普通用户可以预先放好符号链接诱导 root 覆盖文件，可以在检查和执行之间替换脚本，也可以读到凭据。
   → 一律改用 `mktemp`（权限 600），用完删掉。

---

## Issue L1

**标题：** 若干小问题汇总

**标签：** `bug` `minor`

**正文：**

| 位置 | 问题 |
|---|---|
| `socks5.go:237` 的 `relay` | 任一方向读到 EOF 就关闭两端，不支持半关闭，部分协议的响应会被截断；转发阶段没有空闲超时，死连接会一直占着 goroutine |
| `webserver.go:93` + `settings.go` | 监听主机写死为 `127.0.0.1`，`ListenAddr` 设置实际不生效；只改监听地址时，`reload` 会再监听一次同一个地址，必然报"无法监听" |
| `health.go` | 健康检查只依赖 `api.ipify.org`，这个服务一挂，所有隧道会被判定掉线并集体重连；建议换成多个探测源 |
| `auth.go` TOTP | 30 秒窗口内同一个验证码可以重复使用（没有防重放）；关闭两步验证的接口没有失败次数限制 |
| `cred.go` | `v % 56` 有取模偏差；凭据校验没有拦 `# ? %`，会破坏 `socks5://` URL |
| `limiter.go` | `limiterMu` 管不到 Python 进程，注释说"串行化 Go 与 python 两条路径"并不成立；需要用文件锁（`flock`） |
| `worker/worker.js` | 支持把密钥放在 `?k=` 查询参数里，密钥会进入访问日志 |
| `update.go` 的 `restartSelf` | 注释说没有 init 系统时会"直接退出"，代码只打印了一行；界面显示"正在重启"，实际还在跑旧版本 |
| `certs.go` 的 `runWithTimeout` | 没有设置 `cmd.WaitDelay`，子进程占着管道时超时会失效，acme.sh 可能卡住 |
| `nginx.go` 的 `nginxLogs` | 把整个日志文件读进内存再截取，日志很大时会占用大量内存 |
| `update.go` 的 `downloadFile` | 没有大小上限；`f.Close()` 的错误被忽略 |
| `update.go` 的 `versionLess` | 解析失败时回退成 `cur != latest`，可能把较新的版本"更新"成较旧的版本 |
| `update_singbox.go` | `j.Latest` 在没加锁的情况下写入，和 `snapshot()` 构成数据竞争 |
| `sb.sh:278`、`:10679` | 用明文 HTTP 查询 IP 和地区信息，结果可以被中间人伪造 |
| `auth.go` CSP | 有 `'unsafe-inline'`，一旦哪里漏了转义就没有第二道防线（抽查的前端渲染都有 `esc()`，目前没发现 XSS） |
