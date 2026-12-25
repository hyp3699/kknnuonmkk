"""
Telegram 频道视频小网页：登录 / 搜索 / 加频道 / 流式播放
架构：浏览器 -> 本服务 -> Telegram (MTProto, Telethon)
视频不先落盘：/stream 按浏览器的 Range 请求，从 Telegram 按需取片段转发。
只给自己用：不要把 9393 端口公开给全网，见 README 的安全一节。
"""
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import time
from collections import OrderedDict

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, RedirectResponse, Response, StreamingResponse
from pydantic import BaseModel
from telethon import TelegramClient
from telethon.errors import FileReferenceExpiredError, FloodWaitError, SessionPasswordNeededError
from telethon.tl.functions.channels import JoinChannelRequest
from telethon.tl.functions.contacts import SearchRequest, UnblockRequest
from telethon.tl.functions.messages import ImportChatInviteRequest, DeleteHistoryRequest, CheckChatInviteRequest
from telethon.tl.functions.users import GetFullUserRequest
from telethon.tl.types import (Channel, Chat, User, DocumentAttributeFilename, DocumentAttributeVideo,
                               DocumentAttributeAudio, DocumentAttributeSticker, DocumentAttributeImageSize,
                               PeerChannel, PeerChat, PeerUser, InputMessagesFilterVideo)

try:
    API_ID = int(os.environ.get("TG_API_ID", "0") or 0)
except ValueError:
    API_ID = 0  # .env 里填错成非数字时别让整个 app 起不来，按"未配置"处理
API_HASH = os.environ.get("TG_API_HASH", "")
SESSION_PATH = os.environ.get("TG_SESSION", "data/tg.session")
WEB_PASSWORD = os.environ.get("WEB_PASSWORD", "")
# 网页账号（可选）：不设就一直兼容老版——登录页账号框留空、只验密码；
# 设了就必须账号和密码同时对。strip 一下：.env 里不小心带了回车/空格也不会把登录锁死。
WEB_USERNAME = os.environ.get("WEB_USERNAME", "").strip()
WEB_PATH = os.environ.get("WEB_PATH", "").strip().strip("/")
# 访问路径开关（tg path-on / tg path-off），默认开启。关闭时路径值仍保留在 .env，重新开启还是原来的地址。
if os.environ.get("WEB_PATH_ENABLED", "1").strip().lower() in ("0", "false", "off", "no"):
    WEB_PATH = ""
WEB_SESSION_DAYS = 30

# ---------- 加密流（application-layer streaming encryption）-----------
# 视频不再走 /stream 明文（206 + video/mp4），改成：
#   浏览器 <video src=/media/...>  ->  Service Worker 拦截，改成 POST /api/blob
#   ->  服务端把视频按帧加密（AES-CTR，每帧独立可解密）推回来（200 + application/octet-stream）
#   ->  Service Worker 收到一帧立刻解密 enqueue 给 <video>。
# 这样 Cloudflare 只看到 POST /<路径>/api/blob 200 application/octet-stream 的二进制，
# 看不到 /stream、看不到 206 Partial Content、看不到 video/mp4。
# 帧大小和 Telethon 的单块 512KB 对齐：拖动进度条时最多多下一个块，不整块重复下。
ENC_FRAME = 512 * 1024
# 单次请求的明文上限 = 2MB（正好 4 个 512KB 帧）。
# 不能开大：走 Cloudflare / Tunnel 时，POST + application/octet-stream 的响应体在边缘会被
# 检查/缓冲，16MB 要拉几十秒才冲出边缘，浏览器那边一直等不到第一个字节，最后 524 超时——
# 这正是“显示加密传输但视频卡死播不出”的直接原因。2MB 只要一两秒就能整段送达，
# 就算中间任何一层把整个响应体缓冲下来也能很快起播；不够的部分 <video> 会自己接着要下一段
# （后者由 sw.js 按 cap 分段连续拉，播放不受影响）。
# 2.5.30：改成可配置，默认 8MB（TG_ENC_CAP_MB，1~32）。sw.js 每次响应第一段仍只要 2MB（起播快），
# 后面的段才用这个上限，大段摊薄每次请求的冷启动开销（CDN 往返 + Telegram 首块延迟）。
try:
    ENC_CAP = max(1, min(32, int(os.environ.get("TG_ENC_CAP_MB", "8") or 8))) * 1024 * 1024
except ValueError:
    ENC_CAP = 8 * 1024 * 1024
# strict（默认）：只允许加密流，/stream 直接 403（最严格；老浏览器/无痕等没有 Service Worker
#   的环境就看不了视频，这是有意的取舍，防止任何情况下静默回落明文）；
# auto：能走加密就走，Service Worker 不可用（老 iOS / 无痕）时自动回落明文 /stream；
# off：关掉加密接口，完全回到原来的 /stream 明文行为（只用于排查问题）。
# 用环境变量 TG_STREAM_ENC 显式覆盖；不设、设空或设成非法值都是 strict——默认绝不回落明文。
ENC_MODE = (os.environ.get("TG_STREAM_ENC", "strict").strip().lower() or "strict")
if ENC_MODE not in ("auto", "strict", "off"):
    ENC_MODE = "strict"
# 密钥根：可用环境变量 TG_BLOB_SECRET 固定（多实例/重启后想保持同一把密钥时用），
# 不设就是每次启动随机生成 32 字节——只存在进程内存里，不写磁盘、不进仓库。
# 网页账号密码的会话本来也是内存里的，重启后所有人要重新登录，密钥跟着换没有额外代价。
_ENC_SECRET = (os.environ.get("TG_BLOB_SECRET", "") or "").encode() or secrets.token_bytes(32)


def _clamp_parallel(v):
    try:
        n = int(v)
    except Exception:
        return 4
    return max(1, min(4, n))


# 并行下载数：全局设置，默认 4，tg set-parallel 最多改到 4（再多容易 FloodWait）。
# 默认值从 2 调到 4：Telegram 单连接只有几百 KB/s，单连接慢了整段起播都慢；
# 4 条并行在 2 核 2G 的机器上也不吃力，实测启动快一倍左右（FloodWait 仍受下面的全局名额约束）。
# 读启动时的环境变量，改完要重启容器才生效，和 WEB_USERNAME / WEB_PASSWORD / WEB_PATH 一样。
PARALLEL = _clamp_parallel(os.environ.get("TG_PARALLEL", "4"))
# 全局并发下载任务封顶：一个视频用满自己的窗口时，别的视频要等当前窗口放出名额，
# 避免多个视频同时播时总并发超标。缩略图/图片是小文件单次下载，不占这个名额，否则 30 张图会把视频饿死。
# 不能写死成 4：<video> 起播时会同时开好几条（0-2MB 取 moov + 几条还没用的探测），
# 这些探测很快就会被浏览器取消、但取消前已经占着名额，4 个槽位一满，真正要 moov 的那条
# 排在后面一直等——表现就是“点了播放要等很久才出画面”。按并行数放宽到至少 6 个
# （默认并行 4 时就是 8 个）。
_download_sem = asyncio.Semaphore(max(6, PARALLEL * 2))
_web_sessions: dict = {}  # token -> expiry timestamp，cookie 本身不再是密码的哈希，泄露也推不出密码
_web_attempts: dict = {}  # ip -> [失败时间戳]，10 分钟内 5 次失败就限流 10 分钟
# Telegram 登录限流，和网页账号密码限流分开记：发验证码、验证码、二次密码各算一次，
# 成功发码不算“清零”（否则反复发码就能绕开验证码爆破计数），只有整套登录成功才清。
_tg_attempts: dict = {}  # ip -> [失败时间戳]


def _tg_failures(ip):
    now = time.time()
    v = [ts for ts in _tg_attempts.get(ip, []) if now - ts < 600]
    _tg_attempts[ip] = v
    if len(_tg_attempts) > 1000:
        for k in sorted(_tg_attempts.keys(), key=lambda x: min(_tg_attempts[x]) if _tg_attempts[x] else 0)[:500]:
            _tg_attempts.pop(k, None)
        v = _tg_attempts.get(ip, [])
    return v


def _tg_rate_limited(ip):
    return len(_tg_failures(ip)) >= 5


def _tg_record_failure(ip):
    _tg_attempts.setdefault(ip, []).append(time.time())


def _tg_clear(ip):
    _tg_attempts.pop(ip, None)
    # 登录成功后发码计数也清：不清的话成功登录的人 10 分钟内再登录会被旧计数误限
    globals().get("_tg_send_attempts", {}).pop(ip, None)
_client_lock = asyncio.Lock()
_entity_lock = asyncio.Lock()

# ---------- 加密流：密钥派生 / 分帧 AES-CTR ----------
def _hkdf(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    # RFC 5869，只用 SHA-256 一个 PRF，够用且不引依赖
    prk = hmac.new(salt or b"\x00", ikm, hashlib.sha256).digest()
    out = b""
    t = b""
    i = 1
    while len(out) < length:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest()
        out += t
        i += 1
    return out[:length]


_enc_key_cache: dict = {}
_ENC_KEY_CACHE_MAX = 200


def _enc_keys(token: str):
    # 每会话一把钥匙：HKDF(根密钥, salt=登录 token, info=用途)。
    # token 变了（重新登录）钥匙就换，退出登录后旧钥匙再也拿不到（token 已从 _web_sessions 删掉）。
    if not token:
        return None
    hit = _enc_key_cache.get(token)
    if hit is not None:
        return hit
    key = _hkdf(_ENC_SECRET, token.encode(), b"tgweb-blob-v1/key", 32)
    info = (_hkdf(key, b"", b"tgweb-blob-v1/kid", 8).hex(), key)
    if len(_enc_key_cache) >= _ENC_KEY_CACHE_MAX:
        # 会话 token 一换就没人再用了，超上限直接整表清（只影响缓存，不影响正确性）
        _enc_key_cache.clear()
    _enc_key_cache[token] = info
    return info


def _ctr_block(nonce8: bytes, block_index: int) -> bytes:
    # AES-CTR 计数器块：前 8 字节是本次文件（或元数据）固定的 nonce，后 8 字节是大端块号。
    # 块号 = 明文偏移 // 16，所以任意一段 16 字节对齐的数据都能脱离前面的数据独立加/解密，
    # 拖动进度条只要知道偏移就能直接算出 counter，不用从头算 keystream。
    return nonce8 + (block_index & 0xFFFFFFFFFFFFFFFF).to_bytes(8, "big")


def _ctr_xor(data: bytes, key: bytes, nonce8: bytes, block_index: int) -> bytes:
    if not data:
        return b""
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    enc = Cipher(algorithms.AES(key), modes.CTR(_ctr_block(nonce8, block_index))).encryptor()
    return enc.update(data) + enc.finalize()


# cryptography 只用来做 AES-CTR：python:3.12-slim 上装的是 manylinux 轮子，不需要 gcc。
# 以前没引入它是因为用不到；cryptg 虽然也在依赖里，但它没有覆盖所有 CPU 架构的轮子，
# 不适合当唯一实现。import 放在函数里，cryptography 出任何问题都只影响加密接口，
# 不会让整个 app（登录/搜索/缩略图）起不来。


def _b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


class BlobIn(BaseModel):
    c: int              # channel_id
    m: int              # msg_id
    o: int = 0          # 起始明文偏移（可以是任意值，服务端自己按帧向下取整）
    e: int | None = None  # 结束明文偏移（含），None 表示到文件末尾
    u: str | None = None  # 用户名，私密频道解析实体用
    q: int | None = None  # 清晰度：Telegram 转好的低清版本的文件 id（alt_documents），空/0 = 原画


app = FastAPI(title="app", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def _security_headers(request, call_next):
    if WEB_PATH:
        raw = request.scope.get("path", "")
        prefix = "/" + WEB_PATH
        # 关键：/<WEB_PATH> 不带末尾斜杠时，页面在 SW 的 scope /<WEB_PATH>/ 之外，
        # navigator.serviceWorker.ready 永远不 resolve，前端 initEncryptedStream() 永久挂住，
        # 播放器连 p.src 都设不上（表现为点开播放器什么都不加载）。
        # 所以 GET/HEAD 访问 /<WEB_PATH> 一律 302 到 /<WEB_PATH>/[?query]，把地址栏钉在 scope 内；
        # 接口和静态路径都在 prefix + "/" 之后，不受影响。
        if raw == prefix and request.method in ("GET", "HEAD"):
            query = request.url.query
            return RedirectResponse(url=prefix + "/" + (("?" + query) if query else ""), status_code=302)
        if raw == prefix or raw.startswith(prefix + "/"):
            rest = raw[len(prefix):] or "/"
            request.scope["path"] = rest
            request.scope["raw_path"] = rest.encode()
        else:
            return Response(status_code=404, content="Not Found")
    # 请求体封顶：接口都是小 JSON（发消息最长也就几千字），超大的直接拒，
    # 免得有人拿超大 body 把内存吃满。只看 Content-Length，正常浏览器都会带。
    if request.method in ("POST", "PUT", "PATCH"):
        try:
            if int(request.headers.get("content-length") or 0) > 64 * 1024:
                return Response(status_code=413, content="请求体太大")
        except ValueError:
            pass
    resp = await call_next(request)
    # 不加 CSP default-src：页面用了内联 script，严格 CSP 会直接打断；只加不会打断的防 framing / 嗅探头
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["Referrer-Policy"] = "no-referrer"
    resp.headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=()"
    return resp


def _chmod_session():
    for path in (SESSION_PATH, SESSION_PATH + "-journal"):
        try:
            if path and __import__("os").path.exists(path):
                __import__("os").chmod(path, 0o600)
        except Exception:
            pass


def _client_ip(request):
    # nginx 是用 $remote_addr 覆盖写 X-Real-IP 的，伪造不了；X-Forwarded-For 是追加的，第一个值就是攻击者填的，绝不能当 IP 用。
    # 上一版只认 127.0.0.1/::1 是错的：程序跑在 Docker 里，nginx 连进来时容器里看到的来源是 Docker 网关 IP（如 172.18.0.1），不是回环，
    # 结果所有人都共用网关 IP 一个限流名额，别人输错 5 次就能把所有人锁在门外。
    # 修法：连接来源不是公网 IP 时才认 X-Real-IP——回环、私网（含 Docker 网关）、链路本地都算非公网，远程公网直连则不认任何头。
    # 这么认是安全的，因为应用端口只绑了宿主回环，远程攻击者到不了容器端口，只能走 nginx，而 nginx 会覆盖写 X-Real-IP。
    # Cloudflare 隧道（cloudflared）不发 X-Real-IP，只发 CF-Connecting-IP，而且这个头由 Cloudflare 边缘覆盖写，
    # 访客伪造不了；不认它的话，走隧道的所有人都成了同一个 Docker 网关 IP，共用一个登录限流名额。
    # 走 nginx 时 tg-domain 生成的配置会把 CF-Connecting-IP 清空，防止有人绕过隧道直接带这个头冒充。
    # 所以：来源是可信代理时，先认 CF-Connecting-IP，再认 X-Real-IP。
    host = request.client.host if request.client else None
    real = request.headers.get("cf-connecting-ip", "").strip() or request.headers.get("x-real-ip", "").strip()
    # 只认明确的代理来源，不用 is_global/is_private：Python 里文档段 203.0.113.x、198.51.100.x 的 is_global 也是 False，is_private 也是 True，
    # 靠这两个判断会把文档 IP 也当成可信代理。白名单只列回环、私网（含 Docker 网关 172.17/172.18）、链路本地、IPv6 本地。
    _trusted = [ipaddress.ip_network("127.0.0.0/8"), ipaddress.ip_network("10.0.0.0/8"),
                ipaddress.ip_network("172.16.0.0/12"), ipaddress.ip_network("192.168.0.0/16"),
                ipaddress.ip_network("169.254.0.0/16"), ipaddress.ip_network("::1/128"),
                ipaddress.ip_network("fe80::/10"), ipaddress.ip_network("fd00::/8")]
    if real and host:
        try:
            ipaddress.ip_address(real)
            host_ip = ipaddress.ip_address(host)
            if any(host_ip in net for net in _trusted):
                return real
        except ValueError:
            pass
    return host or "unknown"
_client: TelegramClient | None = None
# 手机号和验证码哈希只在内存里留着，第一步到第二步之间要用，验证完就删，
# 从来不写磁盘、不写日志、不进 session 文件。二次验证密码连这里都不进，
# 只在验证那一下传给 sign_in，用完就清。
# 按网页会话 token 分开存：两个浏览器同时登录不会互相覆盖手机号/need_password 标记。
_login_state: dict = {}  # web_token -> {"phone":..., "phone_code_hash":...} 或 {"need_password": True}
# Telegram 登录三步共用一把锁串行执行：限流是"先查后记"，不串行的话并发几十个请求
# 能全部在记录失败之前通过检查，限流等于没有。单用户自用，串行没代价。
_tg_login_lock = asyncio.Lock()
# 发验证码单独计数（成功也算）：不计数的话拿到网页密码的人能对任意手机号反复发码，
# 短信轰炸/把账号发到被风控。10 分钟最多发 5 次，和失败限流分开记。
_tg_send_attempts: dict = {}  # ip -> [发码时间戳]


def _login_key(request):
    return request.cookies.get("web_token") or ("ip:" + _client_ip(request))


def _clear_login_state(request=None):
    if request is None:
        _login_state.clear()
    else:
        _login_state.pop(_login_key(request), None)


def check_web_auth(request: Request):
    if not WEB_PASSWORD:
        # 没设密码等于不设防：所有接口都不放行。文案直接告诉运维去 tg reset-auth 设账号密码。
        raise HTTPException(status_code=401, detail="网页账号密码未设置，请在服务器上用 tg reset-auth 设置")
    # 下面这个 need_web_auth 是前端认的协议标识（看到它就把登录框弹出来），不要改。
    token = request.cookies.get("web_token")
    exp = _web_sessions.get(token) if token else None
    if exp is None or exp < time.time():
        if token:
            _web_sessions.pop(token, None)
        raise HTTPException(status_code=401, detail="need_web_auth")


async def get_client() -> TelegramClient:
    global _client
    if not API_ID or not API_HASH:
        raise HTTPException(status_code=500, detail="服务器未配置凭证")
    async with _client_lock:
        if _client is None:
            # flood_sleep_threshold 调低到 5：默认 60 秒内的 FloodWait 会在请求里直接 sleep，
            # 一次就能把搜索/列表/解析堵一分钟；调低后超过 5 秒的立刻抛 FloodWaitError，
            # 由各接口翻译成 429 告诉用户等多久，播放路径自己有原地重试逻辑不受影响。
            _client = TelegramClient(SESSION_PATH, API_ID, API_HASH, flood_sleep_threshold=5)
        if not _client.is_connected():
            await _client.connect()
        _chmod_session()
        return _client


@app.on_event("shutdown")
async def _shutdown_client():
    global _client
    if _client is not None and _client.is_connected():
        try:
            await _client.disconnect()
        except Exception:
            pass


def _tg_error(e, kind=None):
    # 把 Telethon 抛出的错误翻译成用户能看懂的 400/429，不再直接 500
    # kind：channel/chat/bot/private，发送类错误按对象类型给文案（群里别报“广播频道”）
    name = type(e).__name__
    msg = str(e)
    up = msg.upper()
    uname = name.upper()
    if "FLOOD" in name.upper() or "FLOOD" in up:
        sec = getattr(e, "seconds", None)
        if sec is None:
            import re as _re
            m = _re.search(r"(\d+)", msg)
            sec = m.group(1) if m else "?"
        return 429, f"请求太频繁，请 {sec} 秒后再试"
    if "INVITEREQUESTSENT" in name.upper() or "INVITE_REQUEST" in up:
        return 400, "这个频道/群组需要管理员审批，加入申请已提交，等通过后再来"
    if "PHONE_CODE_INVALID" in up or "CODE_INVALID" in up:
        return 400, "验证码不对，请重新输入"
    if "PHONE_CODE_EXPIRED" in up or "CODE_EXPIRED" in up:
        return 400, "验证码已过期，请重新获取"
    if "PASSWORD_HASH_INVALID" in up or "PASSWORD_INVALID" in up:
        return 400, "两步验证密码不对"
    if "PHONE_NUMBER_INVALID" in up or "PHONE_INVALID" in up:
        return 400, "手机号格式不对，请带区号，如 +86138xxxxxxx"
    if "INVITE_HASH_EXPIRED" in up or "INVITE_EXPIRED" in up:
        return 400, "邀请链接已过期"
    if "INVITE_HASH_INVALID" in up or "INVITE_INVALID" in up:
        return 400, "邀请链接无效"
    if "USER_ALREADY_PARTICIPANT" in up or "ALREADY_PARTICIPANT" in up:
        return 400, "已经在群组里了"
    if "SLOWMODE" in uname or "SLOWMODE" in up:
        sec = getattr(e, "seconds", None)
        if sec is None:
            m = re.search(r"(\d+)", msg)
            sec = m.group(1) if m else "?"
        return 429, f"这个群组开了慢速模式，请 {sec} 秒后再发"
    if "USER_IS_BLOCKED" in up or "USERISBLOCKED" in uname:
        return 403, "你已拉黑这个机器人，先解除拉黑才能继续"
    if "USER_BANNED_IN_CHANNEL" in up or "USERBANNED" in uname:
        return 403, "你已被这个频道/群组封禁，不能发言"
    if "USER_NOT_PARTICIPANT" in up or "USERNOTPARTICIPANT" in uname:
        return 403, "你还没加入，先点加入再发言"
    if "CHAT_RESTRICTED" in up or "USER_RESTRICTED" in up or "CHATRESTRICTED" in uname or "USERRESTRICTED" in uname:
        return 403, "你的账号被限制，暂时不能发言"
    if "MESSAGE_TOO_LONG" in up or "MESSAGETOOLONG" in uname:
        return 400, "消息太长了，最多 4096 字"
    if "CHAT_MIGRATED" in up or "CHATMIGRATED" in uname:
        return 400, "这个基本群已升级为超级群，请从列表里打开升级后的群组"
    if "WRITE_FORBIDDEN" in up or "WRITEFORBIDDEN" in uname:
        if kind == "channel":
            return 403, "这个频道不允许发言，广播频道只有管理员能发消息"
        if kind == "chat":
            return 403, "这个群组不允许你发言，可能被禁言或只有管理员能发消息"
        return 403, "这里不允许发言"
    if "ADMIN_REQUIRED" in up or "ADMINREQUIRED" in uname:
        if kind == "channel":
            return 403, "这个频道不允许发言，需要管理员权限"
        return 403, "需要管理员权限才能这样做"
    if "CHANNEL_PRIVATE" in up or "CHANNELPRIVATE" in uname:
        return 403, "这个频道/群组是私密的或无法访问，可能需要先加入"
    if "MSG_ID_INVALID" in up or "MESSAGE_ID_INVALID" in up or "MSGIDINVALID" in uname:
        return 404, "这条消息不存在或已删除"
    return 400, f"请求失败：{msg[:200]}" if msg else "请求失败"


@app.exception_handler(FloodWaitError)
async def _flood_wait_handler(request, exc):
    code, detail = _tg_error(exc)
    return JSONResponse(status_code=code, content={"detail": detail})


async def require_login() -> TelegramClient:
    client = await get_client()
    if not await client.is_user_authorized():
        raise HTTPException(status_code=401, detail="未登录账号，请先登录")
    return client


# ---------- 网页账号 + 密码 ----------
class WebLoginIn(BaseModel):
    username: str = ""
    password: str = ""


@app.post("/api/web-login")
async def web_login(request: Request, body: WebLoginIn):
    if not WEB_PASSWORD:
        raise HTTPException(status_code=401, detail="网页账号密码未设置，请在服务器上用 tg reset-auth 设置")
    ip = _client_ip(request)
    now = time.time()
    # 失败记录加上限：先清掉过期/空的，超过 1000 个 IP 就删掉最旧的一半，防止伪造 IP 撑大字典耗内存
    for k in list(_web_attempts.keys()):
        v = [ts for ts in _web_attempts[k] if now - ts < 600]
        if v:
            _web_attempts[k] = v
        else:
            _web_attempts.pop(k, None)
    if len(_web_attempts) > 1000:
        for k in sorted(_web_attempts.keys(), key=lambda x: min(_web_attempts[x]) if _web_attempts[x] else 0)[:500]:
            _web_attempts.pop(k, None)
    if len(_web_sessions) > 100:
        # 先清过期的；还超就按过期时间从早到晚踢掉最旧的，只留 100 个。
        # 以前只清过期，100 个都有效时字典就一直涨，重启前不会收敛。
        for k in list(_web_sessions.keys()):
            if _web_sessions[k] < now:
                _web_sessions.pop(k, None)
        if len(_web_sessions) > 100:
            for k in sorted(_web_sessions.keys(), key=lambda x: _web_sessions[x])[:len(_web_sessions) - 100]:
                _web_sessions.pop(k, None)
    attempts = _web_attempts.get(ip, [])
    if len(attempts) >= 5:
        raise HTTPException(status_code=429, detail="尝试太多次，请 10 分钟后再试")
    # 密码一定要比；账号只在设了 WEB_USERNAME 时比。
    # 比的是 UTF-8 字节：secrets.compare_digest 传 str 时只支持 ASCII，
    # 中文账号/密码会直接抛异常变成 500，先 encode 就都不会了。
    ok_p = secrets.compare_digest((body.password or "").encode("utf-8"), WEB_PASSWORD.encode("utf-8"))
    if WEB_USERNAME:
        ok_u = secrets.compare_digest((body.username or "").encode("utf-8"), WEB_USERNAME.encode("utf-8"))
    else:
        # 兼容旧版：刚 tg update 上来、.env 里还没有 WEB_USERNAME 的老用户，
        # 登录页账号框留空就能进，不会被升级锁在门外。
        ok_u = not (body.username or "")
    # 按位与汇总，两项都比完才判断：不让人从响应快慢看出是账号错还是密码错。
    if not (ok_u & ok_p):
        attempts.append(now)
        _web_attempts[ip] = attempts
        raise HTTPException(status_code=401, detail="网页账号或密码不对")
    _web_attempts.pop(ip, None)
    token = secrets.token_urlsafe(32)
    _web_sessions[token] = now + WEB_SESSION_DAYS * 24 * 3600
    resp = JSONResponse({"ok": True})
    secure = request.headers.get("x-forwarded-proto", "") == "https" or request.url.scheme == "https"
    resp.set_cookie("web_token", token, httponly=True, samesite="lax", path=_cookie_path(), secure=secure, max_age=WEB_SESSION_DAYS * 24 * 3600)
    return resp


def _cookie_path():
    # 设了 WEB_PATH（独立部署带秘密路径）时 cookie 只发给这个路径下，
    # 同域名其它应用的请求就不会带上 tgweb 的会话 token。
    # 没设时可能是经哈哈 /tg/ 反代进来的，服务端看不到外部前缀，
    # 只能用 "/"，否则浏览器不回传 cookie、登录直接坏掉。
    return "/" + WEB_PATH if WEB_PATH else "/"


# ---------- Telegram 登录 ----------
class PhoneIn(BaseModel):
    phone: str


class CodeIn(BaseModel):
    code: str


class PasswordIn(BaseModel):
    password: str


_known_logged_in = None  # 最近一次确认的登录状态：FloodWait 时别误报未登录把人踢回登录页


@app.get("/api/status")
async def status(request: Request):
    global _known_logged_in
    check_web_auth(request)
    # enc 告诉前端：加密流开关、帧大小、单次上限。前端据此决定 <video> 走 /media/ 还是 /stream。
    enc = {"mode": ENC_MODE, "frame": ENC_FRAME, "cap": ENC_CAP}
    if not API_ID or not API_HASH:
        return {"configured": False, "logged_in": False, "enc": enc}
    try:
        client = await get_client()
        logged_in = await client.is_user_authorized()
        _known_logged_in = bool(logged_in)
        me = None
        if logged_in:
            try:
                u = await client.get_me()
                me = {"id": u.id, "name": (u.first_name or "") + (" " + u.last_name if u.last_name else ""),
                      "username": u.username}
            except FloodWaitError:
                pass  # 已确认登录，只是取资料被限流：照常报已登录，别踢回登录页
        return {"configured": True, "logged_in": logged_in, "me": me, "enc": enc}
    except FloodWaitError:
        # 限流不等于未登录：按最近一次确认的状态报，从没确认过也先按已登录报并提示稍后，
        # 真未登录时后续接口会 401，前端再走登录流程，不会把已登录的人误踢出去
        return {"configured": True, "logged_in": True if _known_logged_in is None else _known_logged_in,
                "error": "请求太频繁，请稍后再试", "enc": enc}
    except Exception as e:
        return {"configured": True, "logged_in": False, "error": "连接 Telegram 失败，请稍后再试", "enc": enc}


@app.post("/api/login")
async def login_phone(request: Request, body: PhoneIn):
    check_web_auth(request)
    ip = _client_ip(request)
    async with _tg_login_lock:  # 串行：查限流和记账之间不能被并发请求插队绕过
        if _tg_rate_limited(ip):
            raise HTTPException(status_code=429, detail="Telegram 登录尝试太多次，请 10 分钟后再试")
        now = time.time()
        sends = [ts for ts in _tg_send_attempts.get(ip, []) if now - ts < 600]
        if len(sends) >= 5:
            raise HTTPException(status_code=429, detail="验证码发太多次了，请 10 分钟后再试")
        sends.append(now)  # 先占名额再发：成功失败都算一次，并发也绕不过
        _tg_send_attempts[ip] = sends
        if len(_tg_send_attempts) > 1000:
            for k in list(_tg_send_attempts.keys())[:500]:
                _tg_send_attempts.pop(k, None)
        client = await get_client()
        phone = body.phone.strip()
        body.phone = ""
        try:
            sent = await client.send_code_request(phone)
        except Exception as e:
            _tg_record_failure(ip)
            code, detail = _tg_error(e)
            raise HTTPException(status_code=code, detail=detail)
        _login_state[_login_key(request)] = {"phone": phone, "phone_code_hash": sent.phone_code_hash}
        return {"ok": True, "need_code": True}


@app.post("/api/code")
async def login_code(request: Request, body: CodeIn):
    check_web_auth(request)
    ip = _client_ip(request)
    async with _tg_login_lock:
        if _tg_rate_limited(ip):
            raise HTTPException(status_code=429, detail="Telegram 登录尝试太多次，请 10 分钟后再试")
        client = await get_client()
        st = _login_state.get(_login_key(request)) or {}
        phone = st.get("phone")
        if not phone:
            raise HTTPException(status_code=400, detail="请先填手机号获取验证码")
        code = body.code.strip()
        body.code = ""
        try:
            await client.sign_in(phone, code, phone_code_hash=st.get("phone_code_hash"))
        except SessionPasswordNeededError:
            # 验证码已通过，手机号和哈希不再需要，二次验证那步不用它们，直接删，
            # 但要留一个 need_password 标记：/api/password 只认这个标记，不认直接调用。
            _login_state[_login_key(request)] = {"need_password": True}
            return {"ok": False, "need_password": True}
        except Exception as e:
            # 验证码不对时不删，留着让用户直接重填验证码重试，不用重新发；
            # 成功、需要二次验证、退出、重启、下一次填新手机号时都会清掉
            _tg_record_failure(ip)
            code, detail = _tg_error(e)
            raise HTTPException(status_code=code, detail=detail)
        # 验证码已通过，手机号和哈希用完就删
        _clear_login_state(request)
        _tg_clear(ip)
        globals()["_known_logged_in"] = True
        return {"ok": True, "logged_in": True}


@app.post("/api/password")
async def login_password(request: Request, body: PasswordIn):
    check_web_auth(request)
    ip = _client_ip(request)
    async with _tg_login_lock:
        if _tg_rate_limited(ip):
            raise HTTPException(status_code=429, detail="Telegram 登录尝试太多次，请 10 分钟后再试")
        # 以前这里不校验状态：没走过验证码那一步也能直接调它试二次密码。
        # 现在只认 /api/code 走到二次验证时留下的标记（按网页会话分开存），密码错了标记还在，
        # 可以直接重输密码重试，不用重新收验证码；成功后标记清掉。
        if not (_login_state.get(_login_key(request)) or {}).get("need_password"):
            raise HTTPException(status_code=400, detail="请先填手机号和验证码，走到二次验证这一步再输密码")
        client = await get_client()
        pw = body.password
        body.password = ""
        try:
            await client.sign_in(password=pw)
        except Exception as e:
            _tg_record_failure(ip)
            code, detail = _tg_error(e)
            raise HTTPException(status_code=code, detail=detail)
        finally:
            pw = ""
        _clear_login_state(request)
        _tg_clear(ip)
        globals()["_known_logged_in"] = True
        return {"ok": True, "logged_in": True}


@app.post("/api/web-logout")
async def web_logout(request: Request):
    check_web_auth(request)
    token = request.cookies.get("web_token")
    if token:
        _web_sessions.pop(token, None)
    resp = JSONResponse({"ok": True})
    resp.set_cookie("web_token", "", max_age=0, path=_cookie_path(), httponly=True, samesite="lax")
    if _cookie_path() != "/":
        # 旧版 cookie 是 path=/ 的，一并清掉，免得残留一个还能用的 token
        resp.set_cookie("web_token", "", max_age=0, path="/", httponly=True, samesite="lax")
    return resp


class LogoutIn(BaseModel):
    api_id: str = ""


# 退出账号的 api_id 校验：输错 1 次就锁 10 分钟。锁是全局的，不按 IP：
# 按 IP 锁的话换个 IP（代理、隧道）就能接着猜；全局锁最多让自己 10 分钟内退不了，
# 退出本来就是很少用的操作，可以接受。和网页账号密码、Telegram 登录的限流互不影响。
LOGOUT_LOCK_SECONDS = 600
_logout_locked_until = 0.0


@app.post("/api/logout")
async def logout(request: Request, body: LogoutIn):
    # 退出 Telegram 账号会让服务器上的 session 作废，要重新收验证码登录，
    # 所以必须输入正确的 api_id 才能退出，防止误点或别人拿到网页账号密码后直接把账号踢掉。
    global _logout_locked_until
    check_web_auth(request)
    given = (body.api_id or "").strip()
    body.api_id = ""
    if not API_ID:
        raise HTTPException(status_code=400, detail="服务器还没配置 api_id")
    now = time.time()
    if now < _logout_locked_until:
        left = int(_logout_locked_until - now + 59) // 60
        raise HTTPException(status_code=429, detail=f"api_id 输错过，退出功能已锁定，约 {left} 分钟后再试")
    # 用 bytes 比较：compare_digest 遇到非 ASCII 的 str 会直接抛异常变成 500
    if not secrets.compare_digest(given.encode("utf-8"), str(API_ID).encode("utf-8")):
        _logout_locked_until = now + LOGOUT_LOCK_SECONDS
        raise HTTPException(status_code=403, detail="api_id 不对，没有退出，退出功能锁定 10 分钟")
    _clear_login_state()
    try:
        client = await get_client()
        await client.log_out()
    except Exception as e:
        # 以前这里出错（网络断了、Telegram 那边超时）会直接变成 500，前端只看到“请求失败”
        code, detail = _tg_error(e)
        raise HTTPException(status_code=code, detail="退出失败：" + str(detail))
    _clear_login_state()
    # 退出后把上一个账号的全部缓存清掉：不清的话换账号登录，消息/实体/分块缓存
    # 还命中旧账号的，等于新账号能看到旧账号私密频道内容。收藏是用户自己存的链接，不清。
    _clear_all_caches()
    globals()["_known_logged_in"] = False
    return {"ok": True}


# ---------- 搜索 / 加频道 / 我的频道 ----------
# 搜到的实体缓存：Telethon 解析未加入的频道/群组需要 access_hash，只靠数字 id 解析会失败。
# 搜完立刻把实体存下来，后面点加入/聊天/视频时直接用缓存的实体，不再只靠数字 id。
_entity_cache: dict = {}
_entity_cache_by_username: dict = {}
_recently_joined: list = []
# 实体缓存以前永不过期、只按数字 id 存：搜到后改名、退群、换号都还是旧实体，
# _recently_joined 更是重启前一直留着。改成 30 分钟过期、最多 2000 条，
# 最近加入的也只保留 1 小时，过期后下次走 get_entity / 对话列表重新取。
_ENTITY_TTL = 1800
_ENTITY_MAX = 2000
_RECENTLY_JOINED_TTL = 3600
_entity_cache_time: dict = {}
_entity_cache_by_username_time: dict = {}
_recently_joined_time: dict = {}


def _entity_key(entity):
    # Telegram 里用户 123、频道 123、基本群 123 是三个不同实体，缓存 key 必须带类型，
    # 只按裸 id 存会互相覆盖，发消息/退出/清空就可能打错对象。
    if isinstance(entity, Channel):
        return ("c", entity.id)
    if isinstance(entity, Chat):
        return ("g", entity.id)
    return ("u", getattr(entity, "id", None))


def _cached_entity(eid):
    # 调用方只知道数字 id、不知道类型：三种命名空间都查。
    # 同号实体同时在缓存里时优先频道（本服务主要操作频道/群组），
    # 存储是分开的，不会再被后存的同号用户覆盖掉。
    for kind in ("c", "g", "u"):
        key = (kind, eid)
        ent = _entity_cache.get(key)
        if ent is None:
            continue
        if time.time() - _entity_cache_time.get(key, 0) > _ENTITY_TTL:
            _entity_cache.pop(key, None)
            _entity_cache_time.pop(key, None)
            continue
        return ent
    return None


def _cached_entity_by_username(uname_lower):
    ent = _entity_cache_by_username.get(uname_lower)
    if ent is None:
        return None
    if time.time() - _entity_cache_by_username_time.get(uname_lower, 0) > _ENTITY_TTL:
        _entity_cache_by_username.pop(uname_lower, None)
        _entity_cache_by_username_time.pop(uname_lower, None)
        return None
    return ent

# 对话列表缓存：iter_dialogs(limit=1000) 原来在搜索、加入、我的频道、实体解析 5 处各拉一遍，
# 加入一次可能拉 2～3 遍，又慢又容易 FloodWait。缓存 5 分钟，5 分钟内所有地方共用同一份；
# 网页上加入/邀请加入成功时立刻失效，下一次拉取就是最新的。经 Telegram App 加入的，
# 最多晚 5 分钟才出现在列表里，这是缓存的代价。
_dialogs_cache: dict = {"time": 0.0, "dialogs": [], "fetched": False, "gen": 0}
_dialogs_lock = asyncio.Lock()
_dialogs_task = None  # 正在拉取的任务，后来者等同一份，不重复拉也不持锁堵人
_DIALOGS_TTL = 300


async def _get_dialogs(client, max_age=None):
    # max_age：调用方要的最长缓存秒数（“所有频道”列表用 15 秒：在 Telegram App 里刚和机器人聊过、
    # 刚加的频道，回到网页列表就能看到，不用等 5 分钟）
    global _dialogs_task
    ttl = _DIALOGS_TTL if max_age is None else min(_DIALOGS_TTL, max_age)
    if _dialogs_cache["fetched"] and time.time() - _dialogs_cache["time"] < ttl:
        return _dialogs_cache["dialogs"]
    async with _dialogs_lock:
        if _dialogs_cache["fetched"] and time.time() - _dialogs_cache["time"] < ttl:
            return _dialogs_cache["dialogs"]
        if _dialogs_task is None or _dialogs_task.done():
            gen = _dialogs_cache["gen"]
            _dialogs_task = asyncio.ensure_future(_fetch_dialogs(client, gen))
        task = _dialogs_task
    # 拉取在锁外等：FloodWait/慢网络时不堵住其它只要读缓存的请求
    return await asyncio.shield(task)


async def _fetch_dialogs(client, gen):
    dialogs = []
    async for dialog in client.iter_dialogs(limit=1000):
        dialogs.append(dialog)
        _cache_entity(dialog.entity)
    # 拉取途中有人失效过缓存（刚加入/退出）：这份是加入前的旧快照，
    # 不能以新时间戳写回，否则刚加入的频道最多 5 分钟不出现。
    if _dialogs_cache["gen"] == gen:
        _dialogs_cache["dialogs"] = dialogs
        _dialogs_cache["time"] = time.time()
        _dialogs_cache["fetched"] = True
    return dialogs


def _invalidate_dialogs():
    _dialogs_cache["dialogs"] = []
    _dialogs_cache["time"] = 0.0
    _dialogs_cache["fetched"] = False
    _dialogs_cache["gen"] += 1


def _mark_recently_joined(entity):
    if entity is None:
        return
    # 普通私聊不进“全部频道”：给没聊过的人发第一条消息后曾被顶进列表 1 小时，
    # 和列表“只算频道/群组/机器人”的口径矛盾。机器人可以进。
    if isinstance(entity, User) and not getattr(entity, "bot", False):
        return
    key = _entity_key(entity)
    if key[1] is None:
        return
    _recently_joined[:] = [e for e in _recently_joined if _entity_key(e) != key]
    _recently_joined.insert(0, entity)
    _recently_joined_time[key] = time.time()
    del _recently_joined[50:]
    alive = {_entity_key(e) for e in _recently_joined}
    for k in list(_recently_joined_time.keys()):
        if k not in alive:
            _recently_joined_time.pop(k, None)


def _rights_fp(rights):
    if rights is None:
        return None
    until = getattr(rights, "until_date", None)
    return (bool(getattr(rights, "send_messages", False)), bool(getattr(rights, "send_plain", False)),
            bool(getattr(rights, "post_messages", False)),
            until.isoformat() if hasattr(until, "isoformat") else until)


def _entity_fingerprint(entity):
    # 指纹带权限字段：被禁言/解禁、变管理员、默认权限变化时必须刷新缓存，
    # 不然 can_send 拿旧实体算，输入框该藏不藏/不该藏乱藏，最长错 30 分钟
    return (getattr(entity, "left", None), getattr(entity, "username", None),
            getattr(entity, "title", None), getattr(entity, "first_name", None),
            bool(getattr(entity, "creator", False)), bool(getattr(entity, "deactivated", False)),
            bool(getattr(entity, "megagroup", False)), bool(getattr(entity, "broadcast", False)),
            bool(getattr(entity, "min", False)), getattr(entity, "blocked", None),
            _rights_fp(getattr(entity, "admin_rights", None)),
            _rights_fp(getattr(entity, "banned_rights", None)),
            _rights_fp(getattr(entity, "default_banned_rights", None)))


def _cache_entity(entity):
    if entity is None:
        return
    eid = getattr(entity, "id", None)
    if eid is not None:
        key = _entity_key(entity)
        old = _entity_cache.get(key)
        # 状态（left/用户名/标题）没变就不刷新 TTL：对话列表每 15 秒就把全部实体
        # 重新缓存一遍，无条件刷新的话实体永不过期，退群/改名后 left 永远是旧的，
        # 加入按钮判断随之失真。状态变了才更新并重新计时。
        if old is None or _entity_fingerprint(old) != _entity_fingerprint(entity) or (getattr(old, 'min', False) and not getattr(entity, 'min', False)):
            if len(_entity_cache) >= _ENTITY_MAX and key not in _entity_cache:
                oldest = sorted(_entity_cache_time.items(), key=lambda kv: kv[1])[:500]
                for k, _ in oldest:
                    _entity_cache.pop(k, None)
                    _entity_cache_time.pop(k, None)
            _entity_cache[key] = entity
            _entity_cache_time[key] = time.time()
    uname = getattr(entity, "username", None)
    if uname:
        ukey = uname.lower()
        old = _entity_cache_by_username.get(ukey)
        if old is None or _entity_key(old) != _entity_key(entity) or _entity_fingerprint(old) != _entity_fingerprint(entity):
            if len(_entity_cache_by_username) >= _ENTITY_MAX and ukey not in _entity_cache_by_username:
                oldest = sorted(_entity_cache_by_username_time.items(), key=lambda kv: kv[1])[:500]
                for k, _ in oldest:
                    _entity_cache_by_username.pop(k, None)
                    _entity_cache_by_username_time.pop(k, None)
            _entity_cache_by_username[ukey] = entity
            _entity_cache_by_username_time[ukey] = time.time()

def _bot_joined(entity):
    # 机器人 joined 真值：对话缓存里有它就是聊过（已开始），没有就是没开始；
    # 缓存还没拉过时不知道，给 None，别造假。搜索流程拉完对话后还会再校准一次。
    if not _dialogs_cache.get("fetched"):
        return None
    key = _entity_key(entity)
    return any(_entity_key(d.entity) == key for d in _dialogs_cache["dialogs"])


def _chat_info(entity):
    # 机器人是 User 类型，不是 Channel/Chat：原来 type 一律算 chat，搜索里也分不出来。
    # 超级群组在 Telethon 里也是 Channel，但对用户来说它是群组：删的时候文案写“群组”
    # 才对，写“频道”会让人以为退的是频道，动作虽然一样，提示不能错。
    if isinstance(entity, Channel) and getattr(entity, "megagroup", False):
        typ = "chat"
    elif isinstance(entity, Channel):
        typ = "channel"
    elif isinstance(entity, User) and getattr(entity, "bot", False):
        typ = "bot"
    elif isinstance(entity, User):
        # 私聊：原来一律算 chat，搜索结果里会显示成群组，删除提示也会写错。
        # 现在单独算 private，删除时文案写“私聊”才对。
        typ = "private"
    else:
        typ = "chat"
    # joined：频道/群组看 left 标记——没加入的公开频道也能预览消息，
    # 以前前端拿"能看到消息/在对话列表里"当已加入，加入按钮就被藏掉了。
    # 机器人看对话缓存里有没有它（聊过=已开始），查不到给 None。
    joined = None
    if isinstance(entity, (Channel, Chat)):
        joined = not getattr(entity, "left", False)
    elif typ == "bot":
        joined = _bot_joined(entity)
    # can_send / is_admin：前端据此决定输入框显不显示、placeholder 写什么，
    # 不然广播频道/未加入/被禁言时都能打字，写完才吃一个报错。
    creator = bool(getattr(entity, "creator", False))
    admin_rights = getattr(entity, "admin_rights", None)
    is_admin = bool(creator or admin_rights)
    deactivated = bool(getattr(entity, "deactivated", False))
    left = bool(getattr(entity, "left", False))
    # blocked：普通 User 实体不带这个字段（在 UserFull 里），拿得到才给真值，
    # 拿不到给 None，前端据此显示解除拉黑；发消息撞 USER_IS_BLOCKED 时也会提示
    blocked = getattr(entity, "blocked", None)
    blocked = bool(blocked) if blocked is not None else None

    def _banned_now(rights):
        # 禁言是否还生效：until_date 过了就是已解禁，旧实体上的 send_messages 不能再算数；
        # send_plain 是“禁止发纯文字”，同样挡住输入框
        if not rights or not (getattr(rights, "send_messages", False) or getattr(rights, "send_plain", False)):
            return False
        until = getattr(rights, "until_date", None)
        if until is not None:
            try:
                ts = until.timestamp() if hasattr(until, "timestamp") else float(until)
                if ts and ts <= time.time():
                    return False
            except Exception:
                pass
        return True

    # min 实体是残缺版（搜索/转发里常见），admin_rights/banned_rights 可能缺失：
    # 拿它算 can_send 会把管理员误判成不能发、把输入框藏掉。残缺时不藏，发送时真报错再提示
    is_min = bool(getattr(entity, "min", False))
    if isinstance(entity, Channel) and (getattr(entity, "broadcast", False) or not getattr(entity, "megagroup", False)):
        # 广播频道（含 gigagroup：broadcast+megagroup 都是真，只有管理员能发）
        can_send = bool(not left and (is_min or creator
                        or (admin_rights and getattr(admin_rights, "post_messages", False))))
    elif isinstance(entity, Channel):
        # 超级群：没加入/被禁言（未过期）/群默认禁言（且不是管理员）时不能发
        can_send = bool(not left and not deactivated and (is_min or (
                        not _banned_now(getattr(entity, "banned_rights", None))
                        and not (_banned_now(getattr(entity, "default_banned_rights", None)) and not is_admin))))
    elif isinstance(entity, Chat):
        # 基本群也有 default_banned_rights（全员禁言）和个人 banned_rights，原来没查
        can_send = bool(not left and not deactivated and (is_min or (
                        not _banned_now(getattr(entity, "banned_rights", None))
                        and not (_banned_now(getattr(entity, "default_banned_rights", None)) and not is_admin))))
    else:
        can_send = blocked is not True  # 机器人/私聊：明确拉黑了才藏输入框
    # restricted：Channel.restricted 是布尔，原因在 restriction_reason 列表里
    restricted = bool(getattr(entity, "restricted", False))
    restriction_text = None
    reasons = getattr(entity, "restriction_reason", None)
    if reasons:
        try:
            restriction_text = "；".join(str(getattr(r, "text", "") or getattr(r, "reason", "")) for r in reasons) or None
        except Exception:
            restriction_text = None
    # linked_id：频道关联的讨论组 id。Channel 本体不一定带这个字段（多在 ChannelFull 里），
    # 拿得到才给，拿不到给 None，不造假；my_channels 里再用它标记讨论组。
    linked_id = getattr(entity, "linked_chat_id", None)
    return {"id": getattr(entity, "id", None),
            "title": getattr(entity, "title", None) or getattr(entity, "first_name", ""),
            "username": getattr(entity, "username", None),
            "type": typ, "joined": joined,
            "can_send": can_send, "is_admin": is_admin, "creator": creator, "blocked": blocked,
            "broadcast": bool(getattr(entity, "broadcast", False)),
            "megagroup": bool(getattr(entity, "megagroup", False)),
            "forum": bool(getattr(entity, "forum", False)),
            "deactivated": deactivated,
            "participants_count": getattr(entity, "participants_count", None),
            "verified": bool(getattr(entity, "verified", False)),
            "scam": bool(getattr(entity, "scam", False)),
            "fake": bool(getattr(entity, "fake", False)),
            "restricted": restricted, "restriction_text": restriction_text,
            "linked_id": linked_id, "linked": False,
            "slowmode_seconds": getattr(entity, "slowmode_seconds", None)}


def _joined_info(entity):
    # join 成功后的实体信息：left 还是加入前的旧值，先改掉再算 _chat_info，
    # can_send 才会按“已加入”重算（原来只覆盖 joined，输入框还按未加入藏着）
    if entity is None:
        # 拿不到实体也给标记不给 null：前端别把成功误报成“等审批”
        return {"joined": True, "id": None, "title": "", "username": None, "type": None, "can_send": True}
    try:
        entity.left = False
    except Exception:
        pass
    _cache_entity(entity)
    info = _chat_info(entity)
    info["joined"] = True
    return info


@app.get("/api/search")
async def search(request: Request, q: str):
    check_web_auth(request)
    client = await require_login()
    q = q.strip()
    if not q:
        return {"results": []}
    results, seen = [], set()
    flood = None  # 任一步撞 FloodWait 都记下来：没结果时如实报 429，不假装“没搜到”

    def add(entity):
        if entity is None or _entity_key(entity) in seen:
            return
        # 已退出/已升级的基本群是死路：加入按钮点了报错、聊天也进不去，搜索里直接过滤
        if isinstance(entity, Chat) and (getattr(entity, "left", False) or getattr(entity, "deactivated", False)):
            return
        seen.add(_entity_key(entity))
        _cache_entity(entity)
        results.append(_chat_info(entity))

    # 邀请链接粘进搜索框：搜是搜不到的，直接把链接原样标出来给前端走预览/加入流程，
    # 别再拿整条链接去全局搜索然后提示“私密订阅搜不到”。
    _inv = re.search(r"t\.me/(?:\+|joinchat/)([A-Za-z0-9_-]+)", q)
    # 裸 + 开头只认像邀请码的：至少 16 位且不全是数字，不然 +86138… 手机号会被当邀请链接
    if (_inv and len(_inv.group(1)) >= 8) or re.fullmatch(r"\+(?![0-9]+$)[A-Za-z0-9_-]{16,}", q):
        return {"results": [], "invite": q}
    # 1) 直接解析：t.me/jisou、https://t.me/jisou、jisou、@jisou 一律当成 @jisou
    invite = "/+" in q or "joinchat" in q
    norm = None if invite else _normalize_username(q)
    target = norm if norm else q
    search_q = norm[1:] if norm else q  # 全局搜索要用干净的用户名，不能带 t.me/ 前缀
    if not invite:
        try:
            add(await client.get_entity(target))
        except FloodWaitError as e:
            flood = e
        except Exception:
            pass
    # 2) Telegram 全局搜索（公开频道/群组/用户）
    try:
        res = await client(SearchRequest(q=search_q, limit=50))
        for c in res.chats:
            add(c)
        # 机器人在全局搜索里是 users，不在 chats：原来只取 chats，按名字搜机器人搜不到
        for u in res.users:
            if getattr(u, "bot", False):
                add(u)
    except FloodWaitError as e:
        flood = e
    except Exception:
        pass
    # 3) 已加入的对话里按名字过滤（中文名、已加的私密频道主要靠这个），标题和用户名都匹配
    dialogs = None
    try:
        dialogs = await _get_dialogs(client)
        for dialog in dialogs:
            title = dialog.title or ""
            uname = getattr(dialog.entity, "username", "") or ""
            if q.lower() in title.lower() or (search_q and search_q.lower() in title.lower()) \
                    or (search_q and search_q.lower() in uname.lower()):
                add(dialog.entity)
    except FloodWaitError as e:
        flood = e
    except Exception:
        pass
    # 机器人 joined 校准：全局搜索那步对话缓存可能还没拉，_chat_info 给的是 None；
    # 现在对话列表到手了，按“在不在对话里”给真值，前端才知道显示开始还是已开始。
    if dialogs is not None:
        dialog_keys = {_entity_key(d.entity) for d in dialogs}
        for r in results:
            if r.get("type") == "bot":
                r["joined"] = ("u", r.get("id")) in dialog_keys
    if not results and flood is not None:
        code, detail = _tg_error(flood)
        raise HTTPException(status_code=code, detail=detail)
    return {"results": results[:100]}



@app.get("/api/resolve")
async def resolve_entity(request: Request, username: str):
    check_web_auth(request)
    client = await require_login()
    q = username.strip()
    if "/+" in q or "joinchat" in q:
        raise HTTPException(status_code=400, detail="这是邀请链接，请用加入按钮加入，不要直接打开")
    norm = _normalize_username(q) or q
    if norm.startswith("@"):
        _cached = _cached_entity_by_username(norm[1:].lower())
        if _cached is not None:
            return _chat_info(_cached)
    try:
        entity = await client.get_entity(norm)
        _cache_entity(entity)
        return _chat_info(entity)
    except Exception:
        raise HTTPException(status_code=404, detail="找不到这个频道/群组，可能是私密的或用户名不对")


class JoinIn(BaseModel):
    channel: str  # @用户名 / t.me/... / t.me/+邀请码 / 数字 id
    start: str | None = None  # 机器人深链 ?start= 参数，开始时拼成 /start 参数


@app.post("/api/join")
async def join(request: Request, body: JoinIn):
    check_web_auth(request)
    client = await require_login()
    s = body.channel.strip()
    # 机器人深链参数：请求体 start 优先，链接里带 ?start= 的也兜底解析，别丢推广/绑定参数
    start_param = (body.start or "").strip()
    if not start_param:
        sm = re.search(r"[?&]start=([A-Za-z0-9_=-]+)", s)
        if sm:
            start_param = sm.group(1)
    start_param = start_param.split()[0][:128] if start_param else ""
    # 私密邀请链接
    m = re.search(r"t\.me/(?:\+|joinchat/)([A-Za-z0-9_-]+)", s)
    if m:
        try:
            res = await client(ImportChatInviteRequest(m.group(1)))
        except Exception as e:
            # 已经是成员：当成功，解析出实体正常打开，别报错把用户踢出 tgweb
            if "ALREADY" in str(e).upper() or "PARTICIPANT" in str(e).upper():
                entity = None
                try:
                    chk = await client(CheckChatInviteRequest(m.group(1)))
                    entity = getattr(chk, "chat", None)
                except Exception:
                    pass
                if entity is not None:
                    _mark_recently_joined(entity)
                    return {"ok": True, "joined": _joined_info(entity)}
                raise HTTPException(status_code=400, detail="你已经在这个频道/群组里了")
            code, detail = _tg_error(e)
            raise HTTPException(status_code=code, detail=detail)
        # 新版 ImportChatInvite 返回 ChatInviteJoinResultOk(updates=...)，没有 .chats；
        # 旧版 Updates 才有 .chats。两种都兜底，WebView 结果单独提示去 App 里完成验证
        if "WebView" in type(res).__name__ or getattr(res, "url", None) and not getattr(res, "updates", None) and not getattr(res, "chats", None):
            raise HTTPException(status_code=400, detail="这个邀请链接需要网页验证，请在 Telegram App 里打开链接加入")
        chats = getattr(res, "chats", None) or getattr(getattr(res, "updates", None), "chats", None) or []
        entity = chats[0] if chats else None
        _mark_recently_joined(entity)
        _invalidate_dialogs()
        return {"ok": True, "joined": _joined_info(entity)}
    # 数字 id：先在已加入对话里找，找不到再按 Peer 解析（失败给 400 明示，不抛 500）。
    # 同号实体（用户/频道/基本群 123 是三个）对话里可能同时存在：按类型优先
    # 频道 > 基本群 > 用户选，没退出的优先，别拿错对象。
    entity = None
    if re.fullmatch(r"-?\d+", s):
        # Bot API 格式 -1001234567：Telethon 的频道 id 是去掉 -100 前缀的 1234567，不是 abs() 的 1001234567
        cands = []
        if s.startswith("-100"):
            cands.append(int(s[4:]))
        cands.append(abs(int(s)))
        dialogs = await _get_dialogs(client)
        for cid in cands:
            entity = _cached_entity(cid)
            if entity is not None:
                # 缓存命中的类型为准：对话里同号但类型不同的不能顶替
                for dialog in dialogs:
                    if _entity_key(dialog.entity) == _entity_key(entity):
                        entity = dialog.entity
                        break
                break
            matches = [d.entity for d in dialogs if d.entity.id == cid]
            if matches:
                def _rank(e):
                    kind = 0 if isinstance(e, Channel) else 1 if isinstance(e, Chat) else 2
                    return (bool(getattr(e, "left", False) or getattr(e, "deactivated", False)), kind)
                entity = sorted(matches, key=_rank)[0]
                _cache_entity(entity)
                break
        if entity is None:
            for cid in cands:
                for peer_cls in (PeerChannel, PeerChat, PeerUser):
                    try:
                        entity = await client.get_entity(peer_cls(cid))
                        break
                    except Exception:
                        continue
                if entity is not None:
                    break
            if entity is None:
                raise HTTPException(status_code=400, detail="找不到这个频道，请重新搜索一次再点加入")
    else:
        # jisou / t.me/jisou / @jisou 一律归一化成 @jisou 再解析
        arg = _normalize_username(s) or s
        if arg.startswith("@"):
            entity = _cached_entity_by_username(arg[1:].lower())
            if entity is None:
                try:
                    entity = await client.get_entity(arg)
                    _cache_entity(entity)
                except Exception:
                    raise HTTPException(status_code=400, detail="找不到这个频道，请确认用户名/链接正确")
        else:
            try:
                entity = await client.get_entity(arg)
                _cache_entity(entity)
            except Exception:
                raise HTTPException(status_code=400, detail="找不到这个频道，请确认用户名/链接正确")
    # 机器人：“加入”就是发 /start，一律真发，不走下面“已在对话里就成功”的短路——
    # 清空历史后对话还在列表里，短路会假成功，机器人永远启动不了。重复发 /start 无害。
    if isinstance(entity, User) and getattr(entity, "bot", False):
        try:
            await client.send_message(entity, "/start" + (" " + start_param if start_param else ""),
                                      parse_mode=None)
        except Exception as e:
            code, detail = _tg_error(e, "bot")
            raise HTTPException(status_code=code, detail="启动机器人失败：" + str(detail))
        _mark_recently_joined(entity)
        _invalidate_dialogs()
        return {"ok": True, "joined": _joined_info(entity)}
    # 已经在对话里且没退出的就是已经加入，直接当成功（之前这里对 Chat 类型直接报错，
    # 导致已在群组里的结果点加入也失败，用户就看到“频道不能加入”）。
    # 注意 left=True 的是预览过的公开频道：也在对话列表里，但根本没加入，
    # 以前这里直接报成功、没发 JoinChannelRequest，用户以为加了其实没加。
    for dialog in await _get_dialogs(client):
        if dialog.entity.id == entity.id and type(dialog.entity) is type(entity) \
                and not getattr(dialog.entity, "left", False):
            _mark_recently_joined(entity)
            return {"ok": True, "joined": _joined_info(entity)}
    if not isinstance(entity, Channel):
        raise HTTPException(status_code=400, detail="这不是频道，这是群组/用户，无法用加入频道的方式加入；群组请用邀请链接，点聊天可以直接进入")
    try:
        await client(JoinChannelRequest(entity))
        _mark_recently_joined(entity)
        _invalidate_dialogs()
    except Exception as e:
        msg = str(e)
        if "ALREADY" in msg.upper() or "PARTICIPANT" in msg.upper():
            _mark_recently_joined(entity)
            _invalidate_dialogs()
        elif "INVITEREQUESTSENT" in type(e).__name__.upper() or "INVITE_REQUEST" in msg.upper():
            # 需审批的频道：申请已提交但还没加入，如实告诉用户，不当成功
            raise HTTPException(status_code=400, detail="这个频道需要管理员审批，加入申请已提交，等通过后再来")
        elif "PRIVATE" in msg.upper():
            raise HTTPException(status_code=400, detail="这个频道是私密的，需要邀请链接才能加入")
        else:
            code, detail = _tg_error(e)
            raise HTTPException(status_code=code, detail=f"加入失败：{detail}")
    return {"ok": True, "joined": _joined_info(entity)}


class InvitePreviewIn(BaseModel):
    channel: str | None = None  # 邀请链接，和 join 一样传 channel
    url: str | None = None


@app.post("/api/invite-preview")
async def invite_preview(request: Request, body: InvitePreviewIn):
    # 点邀请链接先预览再确认（像官方 App）：返回标题/人数/是否需审批/是否已加入，
    # 前端弹确认框，用户点了加入才真加入，误点转发消息里的链接不会直接进私密群。
    check_web_auth(request)
    client = await require_login()
    s = (body.channel or body.url or "").strip()
    m = re.search(r"t\.me/(?:\+|joinchat/)([A-Za-z0-9_-]+)", s)
    if not m:
        raise HTTPException(status_code=400, detail="这不是邀请链接")
    try:
        chk = await client(CheckChatInviteRequest(m.group(1)))
    except Exception as e:
        code, detail = _tg_error(e)
        raise HTTPException(status_code=code, detail=detail)
    chat = getattr(chk, "chat", None)  # ChatInviteAlready / ChatInvitePeek 带实体
    if chat is not None:
        _cache_entity(chat)
        info = _chat_info(chat)
        already = type(chk).__name__ == "ChatInviteAlready"
        if already:
            info = _joined_info(chat)
        return {"ok": True, "already": already, "joined": already,
                "title": info["title"], "participants_count": info["participants_count"],
                "request_needed": False, "type": info["type"], "chat": info}
    # ChatInvite：还没加入，只能拿到标题/人数/类型标记
    typ = "channel" if getattr(chk, "broadcast", False) else "chat"
    return {"ok": True, "already": False, "joined": False,
            "title": getattr(chk, "title", "") or "",
            "about": getattr(chk, "about", None),
            "participants_count": getattr(chk, "participants_count", None),
            "request_needed": bool(getattr(chk, "request_needed", False)),
            "type": typ, "verified": bool(getattr(chk, "verified", False)),
            "scam": bool(getattr(chk, "scam", False)), "chat": None}


class UnblockIn(BaseModel):
    channel_id: int
    username: str | None = None


@app.post("/api/unblock")
async def unblock_user(request: Request, body: UnblockIn):
    # 解除拉黑机器人/用户：在 TG 里 block 过的机器人发不了消息，这里给个入口不用回 App。
    check_web_auth(request)
    client = await require_login()
    entity = await _channel_entity(client, body.channel_id, body.username)
    if not isinstance(entity, User):
        raise HTTPException(status_code=400, detail="只有机器人/用户能解除拉黑")
    try:
        await client(UnblockRequest(id=await client.get_input_entity(entity)))
    except Exception as e:
        code, detail = _tg_error(e, "bot")
        raise HTTPException(status_code=code, detail=detail)
    try:
        entity.blocked = False
    except Exception:
        pass
    _cache_entity(entity)
    return {"ok": True, "blocked": False, "can_send": True}


@app.get("/api/bot-commands")
async def bot_commands(request: Request, channel_id: int, username: str | None = None):
    # 机器人命令菜单：前端输入 / 时弹列表，不用手打记命令。
    check_web_auth(request)
    client = await require_login()
    entity = await _channel_entity(client, channel_id, username)
    if not (isinstance(entity, User) and getattr(entity, "bot", False)):
        raise HTTPException(status_code=400, detail="这不是机器人")
    try:
        full = await client(GetFullUserRequest(entity))
    except Exception as e:
        code, detail = _tg_error(e, "bot")
        raise HTTPException(status_code=code, detail=detail)
    bot_info = getattr(getattr(full, "full_user", None), "bot_info", None)
    cmds = getattr(bot_info, "commands", None) or []
    return {"commands": [{"command": getattr(c, "command", ""), "description": getattr(c, "description", "")}
                         for c in cmds]}


class LeaveIn(BaseModel):
    channel_id: int
    username: str | None = None


class ClearIn(BaseModel):
    channel_id: int
    username: str | None = None
    revoke: bool = False


def _drop_chat_media_caches(ekey):
    # 退出/清空后失效这个会话的消息/缩略图/原图/起播头缓存：
    # 不清的话退出私密频道后收藏里的视频、图片还能靠缓存看一阵
    for k in list(globals().get("_msg_cache", {}).keys()):
        if k[0] == ekey[0] and k[1] == ekey[1]:
            _msg_cache.pop(k, None)
    for cache_name in ("_thumb_cache", "_photo_cache", "_head_cache"):
        cache = globals().get(cache_name)
        drop = getattr(cache, "drop_matching", None)
        if drop is not None:
            drop(lambda k: isinstance(k, tuple) and len(k) >= 2 and k[0] == ekey[0] and k[1] == ekey[1])


@app.post("/api/clear-history")
async def clear_history(request: Request, body: ClearIn):
    # 清空消息（像 TG 客户端的“清空历史记录”）：只清记录，对话保留在列表里，不退出。
    # 机器人/私聊/群组/频道都支持；revoke=True 时私聊对方那边也一起删（其余忽略）。
    check_web_auth(request)
    client = await require_login()
    entity = await _channel_entity(client, body.channel_id, body.username)
    revoke = bool(body.revoke) and isinstance(entity, User) and not getattr(entity, "bot", False)
    done = False
    try:
        for _ in range(100):
            r = await client(DeleteHistoryRequest(peer=entity, max_id=0, just_clear=True, revoke=revoke))
            if not getattr(r, "offset", 0):
                done = True
                break
    except Exception as e:
        code, detail = _tg_error(e)
        raise HTTPException(status_code=code, detail=detail)
    _drop_chat_media_caches(_entity_key(entity))
    _invalidate_dialogs()
    if not done:
        # 100 轮还没清完（offset 一直非 0）：如实报没清完，别假成功
        raise HTTPException(status_code=409, detail="消息太多还没清完，请再点一次清空继续")
    return {"ok": True}


_FAV_PATH = os.path.join(os.path.dirname(SESSION_PATH) or "data", "favorites.json")
_FAV_MAX = 2000
_fav_lock = asyncio.Lock()  # 读-改-写串行：并发 add 不丢条、tmp 不互相覆盖


def _fav_read():
    try:
        with open(_FAV_PATH, "r", encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, list) else []
    except Exception:
        return []


def _fav_write(items):
    os.makedirs(os.path.dirname(_FAV_PATH) or ".", exist_ok=True)
    tmp = _FAV_PATH + "." + secrets.token_hex(4) + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(items, f, ensure_ascii=False)
        os.replace(tmp, _FAV_PATH)
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass


@app.get("/api/favs")
async def favs_get(request: Request):
    # 收藏的视频：只存链接和显示用的标题，不存视频本身
    check_web_auth(request)
    return {"favs": _fav_read()}


@app.post("/api/favs")
async def favs_post(request: Request):
    check_web_auth(request)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(status_code=400, detail="参数错误")
    if not isinstance(body, dict) or body.get("action") not in ("add", "del"):
        raise HTTPException(status_code=400, detail="参数错误")
    try:
        c, m = int(body.get("c")), int(body.get("m"))
    except Exception:
        raise HTTPException(status_code=400, detail="参数错误")
    async with _fav_lock:
        items = [x for x in _fav_read() if isinstance(x, dict) and not (x.get("c") == c and x.get("m") == m)]
        if body.get("action") == "add":
            u = str(body.get("u") or "")[:64]
            ty = str(body.get("ty") or body.get("type") or body.get("chat_type") or "")[:16]
            if not ty:
                # 前端没带类型时看实体缓存：基本群（Chat）没有 t.me/c 链接，拼了必挂
                ent = globals().get("_cached_entity", lambda _i: None)(c)
                if ent is not None and type(ent).__name__ == "Chat":
                    ty = "chat"
            link = f"https://t.me/{u}/{m}" if u else ("" if ty in ("chat", "basic", "group") else f"https://t.me/c/{c}/{m}")
            items.insert(0, {"c": c, "m": m, "u": u, "ty": ty, "ct": str(body.get("ct") or "")[:120],
                             "t": str(body.get("t") or "")[:200], "l": link, "at": int(time.time())})
            items = items[:_FAV_MAX]
        _fav_write(items)
    return {"ok": True, "favs": items}


@app.post("/api/leave")
async def leave_channel(request: Request, body: LeaveIn):
    # 删除频道/群组/机器人：全部频道列表里三种都会出现，所以这里不分类型，
    # 一律用 Telethon 的 delete_dialog：频道和群组就是退出，机器人就是删对话。
    # 私密频道/群组退出后没有邀请链接就回不来了，前端长按弹出的确认框里会先说明这一点。
    # 频道创建者等删不掉的情况会直接报 Telegram 的错，不会假装成功。
    check_web_auth(request)
    client = await require_login()
    entity = await _channel_entity(client, body.channel_id, body.username)
    # 私聊也要能删：上一版这里拦了私聊 User，现在按用户要求放开。
    # Telethon 的 delete_dialog 对 User 就是清对话记录（只清自己这边，revoke 默认关），
    # 不会动对方那边的记录，频道/群组/机器人还是原来的退出/清对话。
    info = _chat_info(entity)
    try:
        await client.delete_dialog(entity)
    except Exception as e:
        code, detail = _tg_error(e)
        raise HTTPException(status_code=code, detail=detail)
    _invalidate_dialogs()
    ekey = _entity_key(entity)
    _recently_joined[:] = [e for e in _recently_joined if _entity_key(e) != ekey]
    _recently_joined_time.pop(ekey, None)
    _entity_cache.pop(ekey, None)
    _entity_cache_time.pop(ekey, None)
    for uname in list(_entity_cache_by_username.keys()):
        ent = _entity_cache_by_username[uname]
        if _entity_key(ent) == ekey:
            _entity_cache_by_username.pop(uname, None)
            _entity_cache_by_username_time.pop(uname, None)
    # 退出后清这个会话的消息/缩略图/原图/起播头缓存：不然退出私密频道后
    # 30 分钟内收藏里的视频还能靠缓存播、图片还能看
    _drop_chat_media_caches(ekey)
    _avatar = globals().get("_avatar_cache")
    if _avatar is not None and getattr(_avatar, "drop_matching", None) is not None:
        _avatar.drop_matching(lambda k: k == ekey)
    return {"ok": True, "deleted": info}


@app.get("/api/channels")
async def my_channels(request: Request):
    check_web_auth(request)
    client = await require_login()
    out = []
    seen = set()
    for dialog in await _get_dialogs(client, max_age=15):
        e = dialog.entity
        _cache_entity(e)
        # 原来只算 Channel/Chat，机器人是 User，被过滤掉了：刚加入时靠内存里的 _recently_joined
        # 临时顶在前面才看得到，服务一重启（重新 build、改密码、改路径都会重启容器）临时列表就清空，
        # 机器人就从所有频道里消失了，但其实你从没离开过，消息当然还在。改成机器人也算上，
        # 普通私聊 User 还是不算（只给自己用，不想把私聊都摊在列表里）。
        is_bot = isinstance(e, User) and getattr(e, "bot", False)
        # 预览过但没加入的公开频道也会出现在对话列表里（left=True），不算已加入，别混进列表；
        # 已升级为超级群的基本群（deactivated）是只读旧壳，和新超级群并排会让人点错，一并过滤。
        if isinstance(e, (Channel, Chat)) and getattr(e, "left", False):
            continue
        if isinstance(e, Chat) and getattr(e, "deactivated", False):
            continue
        if (isinstance(e, (Channel, Chat)) or is_bot) and _entity_key(e) not in seen:
            seen.add(_entity_key(e))
            out.append(_chat_info(e))
    # 最近加入的只保留 1 小时：以前是重启前一直留着，在 Telegram App 里退了群，
    # 这里还一直顶在前面，点进去才报错。现在超时的直接从列表里清掉。
    now = time.time()
    _recently_joined[:] = [e for e in _recently_joined
                           if now - _recently_joined_time.get(_entity_key(e), now) <= _RECENTLY_JOINED_TTL]
    alive = {_entity_key(e) for e in _recently_joined}
    for k in list(_recently_joined_time.keys()):
        if k not in alive:
            _recently_joined_time.pop(k, None)
    front = []
    for ent in _recently_joined:
        if isinstance(ent, User) and not getattr(ent, "bot", False):
            continue  # 普通私聊不进全部频道（旧版本标记过的也过滤掉）
        if isinstance(ent, (Channel, Chat)) and getattr(ent, "left", False):
            continue
        if isinstance(ent, Chat) and getattr(ent, "deactivated", False):
            continue
        if _entity_key(ent) not in seen:
            seen.add(_entity_key(ent))
            front.append(_chat_info(ent))
    channels = front + out
    # 讨论组标记：频道实体若带 linked_chat_id，它指向的群就是讨论组，标 linked=True
    # 前端可显示“XX 的讨论组”；实体没带这个字段时不标记，不造假。
    linked_ids = {c["linked_id"] for c in channels if c.get("linked_id")}
    for c in channels:
        if c["id"] in linked_ids:
            c["linked"] = True
    return {"channels": channels}


# ---------- 归一化：t.me/jisou / jisou / @jisou 都当成 @jisou ----------
def _normalize_username(s):
    if not s:
        return None
    s = s.strip()
    if "/+" in s or "joinchat" in s:
        return None  # 邀请码不是用户名，走邀请流程
    m = re.search(r"t\.me/(?:@)?([A-Za-z0-9_]+)", s)
    if m:
        if m.group(1) in ("c", "s"):
            return None  # t.me/c/123/45 是私密频道消息链接，t.me/s/xxx 是公开预览，都不是用户名
        return "@" + m.group(1)
    if s.startswith("@"):
        return s
    if re.fullmatch(r"[A-Za-z0-9_]+", s):
        return "@" + s
    return None


# ---------- 视频列表 ----------
async def _channel_entity(client, channel_id: int, username=None):
    # Bot API 格式的负 id 先归一化成 Telethon 的正 id
    if isinstance(channel_id, int) and channel_id < 0 and str(channel_id).startswith("-100"):
        channel_id = int(str(channel_id)[4:])
    uname = _normalize_username(username) if username else None

    def _by_username():
        # username 只作解析线索：解析出的实体 id 必须等于 channel_id 才用。
        # 频道改名后旧用户名可能被别人注册，不校验的话发消息/退出/清空会打错对象。
        if not uname:
            return None
        ent = _cached_entity_by_username(uname[1:].lower())
        return ent if ent is not None and ent.id == channel_id else None

    # 先查缓存：缩略图/视频/流式播放每次都先遍历 1000 个对话会慢还容易 FloodWait
    # 这里走带过期时间的 helper，不直接查字典，否则 30 分钟 TTL 等于没设。
    # 带 username 时先按 username 定类型：同号实体缓存优先级（频道>群>用户）不能把
    # username 已确定的类型顶掉，不然发消息/退出会打错同号对象
    _cached = _by_username() or _cached_entity(channel_id)
    if _cached is not None:
        return _cached
    async with _entity_lock:
        # 锁里再查一次：30 张缩略图并发时，第一个遍历完缓存后，后面的直接命中，不再重复遍历
        _cached = _by_username() or _cached_entity(channel_id)
        if _cached is not None:
            return _cached
        # 对话遍历比类型：同号用户/频道/基本群可能同时在列表里，只比 id 会拿错对象。
        # 只有一个匹配直接用；多个匹配且带 username 时先按 username 解析定类型，
        # 还定不了就按频道 > 基本群 > 用户优先（和 _cached_entity 口径一致）。
        matches = [d.entity for d in await _get_dialogs(client) if d.entity.id == channel_id]
        if len(matches) == 1:
            _cache_entity(matches[0])
            return matches[0]
        if len(matches) > 1 and not uname:
            def _rank(e):
                return 0 if isinstance(e, Channel) else 1 if isinstance(e, Chat) else 2
            ent = sorted(matches, key=_rank)[0]
            _cache_entity(ent)
            return ent
    if uname:
        try:
            entity = await client.get_entity(uname)
            if entity.id == channel_id:
                _cache_entity(entity)
                return entity
            # id 对不上：用户名已换人，绝不能拿它当目标频道，继续走 Peer 兜底
        except FloodWaitError:
            raise
        except Exception:
            pass
    # Peer 兜底依次试频道/基本群/用户：基本群不在对话列表时只试 PeerChannel 必然失败。
    for peer_cls in (PeerChannel, PeerChat, PeerUser):
        try:
            entity = await client.get_entity(peer_cls(channel_id))
            _cache_entity(entity)
            return entity
        except FloodWaitError:
            raise
        except Exception:
            continue
    raise HTTPException(status_code=404, detail="找不到这个频道，请重新搜索一次再点进入")


# 消息对象缓存：缩略图一张、视频拖进度一次 Range，原来每次都 get_messages 重新取消息，
# 一页 30 张就是 30 次。列表加载时把消息对象存下来，缩略图/播放直接用，不再重复取。
# 只存消息元数据（媒体引用），不存视频字节，所以占内存很小；30 分钟过期，过期后回落到 get_messages。
_msg_cache: dict = {}
_MSG_TTL = 1800
_MSG_MAX = 2000


def _msg_key(channel_id, msg_id, msg=None):
    # key 带 peer 类型：用户 123 和频道 123 的消息不能串。
    # 存的时候从 msg.peer_id 拿真实类型；查的时候只知道数字 id，三种都试。
    peer = getattr(msg, "peer_id", None) if msg is not None else None
    for attr, kind in (("channel_id", "c"), ("chat_id", "g"), ("user_id", "u")):
        pid = getattr(peer, attr, None)
        if pid is not None:
            return (kind, pid, msg_id)
    return ("c", channel_id, msg_id)


def _cache_msg(channel_id, msg):
    if msg is None:
        return
    key = _msg_key(channel_id, msg.id, msg)
    if len(_msg_cache) >= _MSG_MAX and key not in _msg_cache:
        oldest = sorted(_msg_cache.items(), key=lambda kv: kv[1][1])[:500]
        for k, _ in oldest:
            _msg_cache.pop(k, None)
    _msg_cache[key] = (msg, time.time())


def _cached_msg(channel_id, msg_id):
    for kind in ("c", "g", "u"):
        key = (kind, channel_id, msg_id)
        item = _msg_cache.get(key)
        if item is None:
            continue
        msg, ts = item
        if time.time() - ts > _MSG_TTL:
            _msg_cache.pop(key, None)
            continue
        return msg
    return None


def _drop_cached_msg(channel_id, msg_id):
    for kind in ("c", "g", "u"):
        _msg_cache.pop((kind, channel_id, msg_id), None)


async def _get_message(client, channel_id, msg_id, username=None):
    msg = _cached_msg(channel_id, msg_id)
    if msg is not None:
        return msg
    entity = await _channel_entity(client, channel_id, username)
    msg = await client.get_messages(entity, ids=msg_id)
    if msg is not None:
        _cache_msg(channel_id, msg)
    return msg


# 按字节限的 LRU 图片缓存：原来原图按 100 张、缩略图按 300 张算，满了就一次全清，
# 原图 1～2MB 一张最坏吃一两百 MB，清完又全部重新下。改成按总字节淘汰最久没用的，
# 缩略图 20MB、原图 50MB；单张超上限的不缓存，避免一张大图把整个缓存挤空。
class _BytesLRU:
    # OrderedDict 版：get/put 的“移到最新”都是 O(1)，不再用列表 remove（O(n) 线性扫描）。
    # 淘汰从最旧一端 pop，同样 O(1)，总字节数单独记，不用每次求和。
    def __init__(self, max_bytes):
        self.max_bytes = max_bytes
        self._data = OrderedDict()
        self._total = 0

    def get(self, key):
        if key not in self._data:
            return None
        self._data.move_to_end(key)
        return self._data[key]

    def put(self, key, data):
        size = len(data)
        if size > self.max_bytes:
            return
        if key in self._data:
            self._total -= len(self._data[key])
            del self._data[key]
        self._data[key] = data
        self._total += size
        while self._total > self.max_bytes and self._data:
            _old_key, old_data = self._data.popitem(last=False)
            self._total -= len(old_data)


    def clear(self):
        self._data.clear()
        self._total = 0

    def drop_matching(self, pred):
        for k in list(self._data.keys()):
            if pred(k):
                self._total -= len(self._data.pop(k))


# 缩略图/原图/头像并发去重：同一张图 30 个请求同时来只下一次，其余等同一份结果，
# 不然一页图能把同一头像重复下几十遍，白撞 FloodWait。
_img_inflight: dict = {}


async def _dedup_download(key, factory):
    task = _img_inflight.get(key)
    if task is None:
        task = asyncio.ensure_future(factory())
        _img_inflight[key] = task
        task.add_done_callback(lambda _t, k=key: _img_inflight.pop(k, None))
    return await asyncio.shield(task)


async def _download_media_retry(client, channel_id, msg_id, username, **kw):
    # FileReference 过期时跳过消息缓存重取一次再下（播放路径早有这个处理，图片这边补上），
    # 不然消息缓存 30 分钟内引用过期，缩略图/原图直接 500。
    msg = await _get_message(client, channel_id, msg_id, username)
    if msg is None:
        return None, None
    try:
        return msg, await client.download_media(msg, file=bytes, **kw)
    except FileReferenceExpiredError:
        _drop_cached_msg(channel_id, msg_id)
        msg = await _get_message(client, channel_id, msg_id, username)
        if msg is None:
            return None, None
        return msg, await client.download_media(msg, file=bytes, **kw)


def _video_info(msg, entity=None):
    doc = msg.video or msg.document
    if doc is None:
        return None
    duration = None
    filename = None
    for a in doc.attributes or []:
        if isinstance(a, DocumentAttributeVideo):
            duration = a.duration
        if isinstance(a, DocumentAttributeFilename):
            filename = a.file_name
    # 标题优先级：说明文字 > 文件名 > 空（前端再用日期兜底，不再显示“无标题”）
    # 很多频道视频本身就没有说明文字，之前只取说明文字，所以看起来“没有名字”
    caption = (msg.raw_text or "").strip()
    title = caption[:120] if caption else (filename[:120] if filename else None)
    replies_obj = getattr(msg, "replies", None)
    replies_count = 0
    has_comments = False
    if replies_obj is not None:
        try:
            replies_count = int(getattr(replies_obj, "replies", 0) or 0)
            # 评论区只对广播频道成立：超级群带回复串的消息 replies.channel_id 可能是群自身，
            # 不分类型会给群视频挂假“评论”按钮，点开报没有评论区。
            is_broadcast = isinstance(entity, Channel) and not getattr(entity, "megagroup", False)
            has_comments = bool(is_broadcast and getattr(replies_obj, "channel_id", None))
        except Exception:
            pass
    return {"msg_id": msg.id,
            "title": title,
            "caption": caption[:120],
            "filename": filename,
            "date": msg.date.isoformat() if msg.date else None,
            "size": doc.size,
            "mime": doc.mime_type or "video/mp4",
            "duration": duration,
            "has_thumb": bool(getattr(doc, "thumbs", None)),
            "replies": replies_count,
            "has_comments": has_comments,
            "views": getattr(msg, "views", None),
            "forwards": getattr(msg, "forwards", None),
            "post_author": getattr(msg, "post_author", None),
            "grouped_id": getattr(msg, "grouped_id", None),
            "spoiler": bool(getattr(getattr(msg, "media", None), "spoiler", False))}


@app.get("/api/videos")
async def videos(request: Request, channel_id: int, limit: int = 30, offset_id: int = 0, username: str | None = None):
    check_web_auth(request)
    client = await require_login()
    limit = max(1, min(limit, 100))
    entity = await _channel_entity(client, channel_id, username)
    # offset_id 是上一页最后一个视频的 msg_id，Telethon 只返回比它更旧的消息（不含它本身）
    # 多取 1 条用来判断还有没有下一页
    out = []
    # 原来是 (limit+1)*3：已经用了只取视频的过滤器，服务端返回的就全是视频，没必要多取 3 倍。
    async for msg in client.iter_messages(entity, limit=limit + 1, offset_id=offset_id,
                                          filter=InputMessagesFilterVideo):
        _cache_msg(channel_id, msg)
        info = _video_info(msg, entity)
        if info:
            out.append(info)
        if len(out) > limit:
            break
    has_more = len(out) > limit
    if has_more:
        out = out[:limit]
    return {"videos": out, "has_more": has_more,
            "next_offset_id": out[-1]["msg_id"] if has_more and out else None}



def _peer_kind(channel_id, username=None, msg=None, msg_id=None):
    # 缓存 key 带实体类型：用户 123 和频道 123 的缩略图/原图/起播头不能串。
    # 类型依次从消息 peer、消息缓存、username 实体缓存、id 实体缓存推断，都不知道给 "?"
    peer = getattr(msg, "peer_id", None) if msg is not None else None
    for attr, kind in (("channel_id", "c"), ("chat_id", "g"), ("user_id", "u")):
        if getattr(peer, attr, None) is not None:
            return kind
    mid = msg_id if msg_id is not None else getattr(msg, "id", None)
    if mid is not None:
        for kind in ("c", "g", "u"):
            if (kind, channel_id, mid) in _msg_cache:
                return kind
    uname = _normalize_username(username) if username else None
    ent = None
    if uname:
        ent = _cached_entity_by_username(uname[1:].lower())
        if ent is not None and ent.id != channel_id:
            ent = None
    if ent is None:
        ent = _cached_entity(channel_id)
    return _entity_key(ent)[0] if ent is not None else "?"


def _media_key(channel_id, msg_id, username=None, msg=None, q=None):
    key = (_peer_kind(channel_id, username, msg, msg_id), channel_id, msg_id)
    return key + (q or 0,) if q is not None else key


# ---------- 视频缩略图：取视频自带的最大缩略图，不下载正片 ----------
_thumb_cache = _BytesLRU(20 * 1024 * 1024)

def _sniff_image_type(data: bytes) -> str:
    if data.startswith(b"\xff\xd8"):
        return "image/jpeg"
    if data.startswith(b"\x89PNG"):
        return "image/png"
    if data.startswith(b"RIFF") and b"WEBP" in data[:12]:
        return "image/webp"
    return "image/jpeg"


@app.get("/thumb/{channel_id}/{msg_id}")
async def thumb(request: Request, channel_id: int, msg_id: int, username: str | None = None):
    check_web_auth(request)
    client = await require_login()
    key = _media_key(channel_id, msg_id, username)
    data = _thumb_cache.get(key)
    if data is None:
        async def _dl():
            # thumb=-1 取最大的那张缩略图；没有缩略图返回 None
            _msg, d = await _download_media_retry(client, channel_id, msg_id, username, thumb=-1)
            if _msg is None:
                raise HTTPException(status_code=404, detail="找不到这条视频")
            return _msg, d
        _msg, data = await _dedup_download(("thumb",) + key, _dl)
        if data is None:
            raise HTTPException(status_code=404, detail="这条视频没有缩略图")
        _thumb_cache.put(_media_key(channel_id, msg_id, username, _msg), data)
    return Response(content=data, media_type=_sniff_image_type(data),
                    headers={"Cache-Control": "private, max-age=86400"})


# ---------- 聊天模式：全部消息（不只是视频）+ 发文字 ----------

def _button_type(cls_name, is_reply_markup):
    # 按按钮类型名定 type：新版 TL 按钮是统一 KeyboardButton，类型在 raw.type 里
    # （KeyboardButtonTypeWebView 等），只看 raw 类名全是 KeyboardButton，分不出来。
    # 回复键盘（reply）点了是发送按钮文字，不能走 callback；
    # webview/game/buy 在网页里打不开，前端要明确提示去 Telegram 里打开，别裸开/报错。
    name = cls_name or ""
    if "WebView" in name or "Webview" in name or "SimpleWebView" in name:
        return "webview"
    if "Game" in name:
        return "game"
    if "Buy" in name:
        return "buy"
    if "Callback" in name:
        return "callback"
    if "SwitchInline" in name:
        return "switch"
    if "UrlAuth" in name or "Url" in name:
        return "url"  # url-auth 也给 url，前端按普通链接打开
    if is_reply_markup:
        return "reply"  # KeyboardButton 及 RequestPhone/Geo/Poll 等回复键盘按钮
    return "other"


def _raw_button_kind_url(raw):
    # 返回 (类型名, url, query)：类型和 url 可能在 raw 本体，也可能在 raw.type 对象里
    if raw is None:
        return "", None, None
    rtype = getattr(raw, "type", None)
    if isinstance(rtype, str):
        kind = rtype
    elif rtype is not None:
        kind = type(rtype).__name__
    else:
        kind = type(raw).__name__
    url = getattr(raw, "url", None) or getattr(rtype, "url", None)
    query = getattr(raw, "query", None)
    if query is None:
        query = getattr(rtype, "query", None)
    return kind, url, query


def _inline_buttons(msg):
    # Telethon 1.45: msg.buttons 是 MessageButton 列表的列表，text / data / url / inline_query 都现成；
    # 原始 TL 按钮在 b.button，markup 类型在 msg.reply_markup 上，两者结合才能分清回复键盘。
    markup = getattr(msg, "reply_markup", None)
    is_reply = type(markup).__name__ == "ReplyKeyboardMarkup"
    try:
        btns = getattr(msg, "buttons", None)
        if btns:
            rows = []
            for row in btns:
                r = []
                for b in row:
                    text = getattr(b, "text", "") or ""
                    data = getattr(b, "data", None)
                    url = getattr(b, "url", None)
                    query = getattr(b, "inline_query", None)
                    raw = getattr(b, "button", None)
                    cls, raw_url, raw_query = _raw_button_kind_url(raw)
                    typ = _button_type(cls, is_reply)
                    if not url:
                        url = raw_url  # webview/url/url-auth 的 url 常只在 raw.type 里
                    if query is None:
                        query = raw_query
                    if typ == "other":
                        if data is not None:
                            typ = "callback"
                        elif url:
                            typ = "url"
                        elif query is not None:
                            typ = "switch"
                    r.append({"text": text, "type": typ, "url": url, "query": query})
                rows.append(r)
            return rows
    except Exception:
        pass
    # 旧版 reply_markup 兜底
    try:
        rows = getattr(markup, "rows", None) if markup else None
        if rows:
            out = []
            for row in rows:
                r = []
                for b in getattr(row, "buttons", []):
                    text = getattr(b, "text", "") or ""
                    cls, url, query = _raw_button_kind_url(b)
                    typ = _button_type(cls, is_reply)
                    if typ == "other":
                        if getattr(b, "data", None) is not None:
                            typ = "callback"
                        elif url:
                            typ = "url"
                        elif query is not None:
                            typ = "switch"
                    r.append({"text": text, "type": typ, "url": url, "query": query})
                out.append(r)
            return out
    except Exception:
        pass
    return []


def _entity_name_by_id(kind, eid):
    # 只查缓存不发网络：服务消息/转发来源里只有 id 时，缓存里有就给名字，没有给 None
    ent = _entity_cache.get((kind, eid))
    if ent is None:
        return None, None
    name = (getattr(ent, "title", None)
            or ((getattr(ent, "first_name", "") or "") + " " + (getattr(ent, "last_name", "") or "")).strip()
            or getattr(ent, "username", None))
    return name or None, getattr(ent, "username", None)


def _peer_ref(peer):
    # PeerUser/PeerChat/PeerChannel -> (类型, id, 名字, username)，名字只查缓存
    if peer is None:
        return None
    for attr, kind in (("channel_id", "channel"), ("chat_id", "chat"), ("user_id", "user")):
        pid = getattr(peer, attr, None)
        if pid is not None:
            name, uname = _entity_name_by_id(kind[0] if kind != "chat" else "g", pid)
            return {"type": kind, "id": pid, "title": name, "username": uname}
    return None


_ENTITY_TYPES = {
    "MessageEntityTextUrl": "text_url", "MessageEntityUrl": "url",
    "MessageEntityMention": "mention", "MessageEntityMentionName": "mention_name",
    "InputMessageEntityMentionName": "mention_name",
    "MessageEntityBold": "bold", "MessageEntityItalic": "italic",
    "MessageEntityCode": "code", "MessageEntityPre": "pre",
    "MessageEntityStrike": "strike", "MessageEntityUnderline": "underline",
    "MessageEntitySpoiler": "spoiler", "MessageEntityBlockquote": "blockquote",
    "MessageEntityCustomEmoji": "custom_emoji", "MessageEntityHashtag": "hashtag",
    "MessageEntityCashtag": "cashtag", "MessageEntityBotCommand": "bot_command",
    "MessageEntityEmail": "email", "MessageEntityPhone": "phone",
}


def _msg_entities(msg, text_limit_utf16=None):
    # 原样返回 entities：offset/length 是 Telegram 的 UTF-16 偏移，前端按 UTF-16 切片处理，
    # 这里不换算（换算错了比不换更糟）。text_url 带 url，mention_name 带 user_id。
    # 文本被截断时过滤/裁剪超界实体，不然前端按偏移切到截断点外，链接渲染错位
    out = []
    for e in getattr(msg, "entities", None) or []:
        offset = getattr(e, "offset", 0) or 0
        length = getattr(e, "length", 0) or 0
        if text_limit_utf16 is not None:
            if offset >= text_limit_utf16:
                continue
            length = min(length, text_limit_utf16 - offset)
        item = {"type": _ENTITY_TYPES.get(type(e).__name__, type(e).__name__),
                "offset": offset, "length": length}
        if getattr(e, "url", None):
            item["url"] = e.url
        if getattr(e, "user_id", None) is not None:
            item["user_id"] = e.user_id
        if getattr(e, "document_id", None) is not None:
            item["document_id"] = e.document_id
        if getattr(e, "language", None):
            item["language"] = e.language
        out.append(item)
    return out


def _action_text(msg, actor):
    # 服务消息翻译成中文文案：不处理的话改名/置顶/加入/直播全是“[这条消息没有文字]”空泡。
    action = getattr(msg, "action", None)
    if action is None:
        return None
    cls = type(action).__name__
    who = actor or "有人"
    title = getattr(action, "title", None)
    if cls == "MessageActionChatCreate":
        return f"{who} 创建了群组" + (f"「{title}」" if title else "")
    if cls == "MessageActionChannelCreate":
        return f"频道「{title or ''}」已创建"
    if cls == "MessageActionChatAddUser":
        names = []
        for uid in getattr(action, "users", None) or []:
            name, _u = _entity_name_by_id("u", uid)
            names.append(name or "新成员")
        return f"{who} 邀请 {'、'.join(names) or '新成员'} 加入了群组"
    if cls == "MessageActionChatJoinedByLink":
        return f"{who} 通过邀请链接加入了群组"
    if cls == "MessageActionChatJoinedByRequest":
        return f"{who} 的加入申请已通过"
    if cls == "MessageActionChatDeleteUser":
        uid = getattr(action, "user_id", None)
        name, _u = _entity_name_by_id("u", uid) if uid else (None, None)
        if uid is not None and uid == getattr(msg, "sender_id", None):
            return f"{who} 退出了群组"
        return f"{who} 移除了 {name or '一位成员'}"
    if cls == "MessageActionChatEditTitle":
        return f"{who} 将名称改为「{title or ''}」"
    if cls == "MessageActionChatEditPhoto":
        return f"{who} 更换了头像"
    if cls == "MessageActionChatDeletePhoto":
        return f"{who} 删除了头像"
    if cls == "MessageActionPinMessage":
        return f"{who} 置顶了一条消息"
    if cls == "MessageActionHistoryClear":
        return "聊天记录已清空"
    if cls == "MessageActionScreenshotTaken":
        return f"{who} 截了屏"
    if cls == "MessageActionContactSignUp":
        return f"{who} 加入了 Telegram"
    if cls == "MessageActionChatMigrateTo":
        return "这个群组已升级为超级群"
    if cls == "MessageActionChannelMigrateFrom":
        return "这个超级群由基本群升级而来"
    if cls == "MessageActionGroupCall":
        dur = getattr(action, "duration", None)
        return "语音/视频聊天已结束" + (f"（{dur} 秒）" if dur else "") if dur else "开始了语音/视频聊天"
    if cls == "MessageActionGroupCallScheduled":
        return "已预约语音/视频聊天"
    if cls == "MessageActionInviteToGroupCall":
        return f"{who} 邀请成员加入语音聊天"
    if cls == "MessageActionTopicCreate":
        return f"{who} 创建了话题「{title or ''}」"
    if cls == "MessageActionTopicEdit":
        if getattr(action, "closed", None):
            return f"{who} 关闭了话题"
        if title:
            return f"{who} 将话题改名为「{title}」"
        return f"{who} 修改了话题"
    if cls == "MessageActionSetMessagesTTL":
        period = getattr(action, "period", 0) or 0
        return f"{who} 设置了自动删除（{period} 秒）" if period else f"{who} 关闭了自动删除"
    if cls == "MessageActionSetChatTheme":
        return f"{who} 更换了聊天主题"
    if cls == "MessageActionGameScore":
        return f"{who} 在游戏中得了 {getattr(action, 'score', '')} 分"
    if cls == "MessageActionPhoneCall":
        return "通话记录"
    if cls == "MessageActionGiftPremium":
        return f"{who} 赠送了 Premium"
    if cls == "MessageActionBoostApply":
        return f"频道获得了 {getattr(action, 'boosts', '')} 次助力"
    if cls == "MessageActionGiveawayLaunch":
        return "开始了抽奖活动"
    if cls == "MessageActionGiveawayResults":
        return "抽奖活动已结束"
    if cls == "MessageActionPaymentSent":
        return "已付款"
    if cls == "MessageActionWebViewDataSent":
        return f"{who} 通过机器人提交了数据"
    if cls == "MessageActionSuggestProfilePhoto":
        return f"{who} 建议更换头像"
    if cls == "MessageActionSetChatWallPaper":
        return f"{who} 更换了聊天壁纸"
    return "一条系统消息"


def _media_extra(msg):
    # 发票/投票/联系人/位置/骰子/游戏：提取成文本+结构化字段，不再显示空气泡
    media = getattr(msg, "media", None)
    cls = type(media).__name__ if media is not None else ""
    extra = {}
    text = None
    poll = getattr(msg, "poll", None)
    if poll is not None or cls == "MessageMediaPoll":
        p = getattr(poll, "poll", poll)
        results = getattr(poll, "results", None)
        voters = {}
        for r in getattr(results, "results", None) or []:
            voters[bytes(getattr(r, "option", b"") or b"")] = getattr(r, "voters", 0)
        def _txt(v):
            # PollAnswer.text / question 可能是 TextWithEntities 对象，取里面的 .text 字符串
            if isinstance(v, str):
                return v
            inner = getattr(v, "text", None)
            return inner if isinstance(inner, str) else (str(v) if v is not None else "")
        options = [{"text": _txt(getattr(o, "text", "")), "voters": voters.get(bytes(getattr(o, "option", b"") or b""), 0)}
                   for o in getattr(p, "answers", None) or []]
        question = _txt(getattr(p, "question", ""))
        extra["poll"] = {"question": question, "options": options,
                         "total_voters": getattr(results, "total_voters", None),
                         "closed": bool(getattr(p, "closed", False)),
                         "multiple_choice": bool(getattr(p, "multiple_choice", False)),
                         "quiz": bool(getattr(p, "quiz", False))}
        lines = [f"[投票] {question}"] + [f"· {o['text']}（{o['voters']} 票）" for o in options]
        text = "\n".join(lines)
    elif cls == "MessageMediaInvoice":
        amount = getattr(media, "total_amount", 0) or 0
        extra["invoice"] = {"title": getattr(media, "title", ""), "description": getattr(media, "description", ""),
                            "currency": getattr(media, "currency", ""), "total_amount": amount,
                            "start_param": getattr(media, "start_param", None)}
        text = f"[发票] {extra['invoice']['title']} {amount / 100:g} {extra['invoice']['currency']}".strip()
    elif cls == "MessageMediaContact" or getattr(msg, "contact", None) is not None:
        c = media if cls == "MessageMediaContact" else msg.contact
        name = ((getattr(c, "first_name", "") or "") + " " + (getattr(c, "last_name", "") or "")).strip()
        extra["contact"] = {"name": name, "phone_number": getattr(c, "phone_number", None),
                            "user_id": getattr(c, "user_id", None)}
        text = f"[联系人] {name} {extra['contact']['phone_number'] or ''}".strip()
    elif cls in ("MessageMediaGeo", "MessageMediaGeoLive", "MessageMediaVenue"):
        geo = getattr(media, "geo", None)
        extra["geo"] = {"lat": getattr(geo, "lat", None), "long": getattr(geo, "long", None),
                        "title": getattr(media, "title", None), "address": getattr(media, "address", None)}
        text = "[位置] " + (extra["geo"]["title"] or extra["geo"]["address"] or
                            (f"{extra['geo']['lat']}, {extra['geo']['long']}" if extra["geo"]["lat"] is not None else "")).strip()
    elif cls == "MessageMediaDice" or getattr(msg, "dice", None) is not None:
        d = media if cls == "MessageMediaDice" else msg.dice
        extra["dice"] = {"emoticon": getattr(d, "emoticon", None), "value": getattr(d, "value", None)}
        text = f"{extra['dice']['emoticon'] or '[骰子]'} {extra['dice']['value'] or ''}".strip()
    elif cls == "MessageMediaGame" or getattr(msg, "game", None) is not None:
        g = getattr(media, "game", None) or getattr(msg, "game", None)
        extra["game"] = {"title": getattr(g, "title", ""), "description": getattr(g, "description", "")}
        text = f"[游戏] {extra['game']['title']}".strip()
    elif cls == "MessageMediaWebPage":
        wp = getattr(media, "webpage", None)
        extra["webpage"] = {"url": getattr(wp, "url", None), "title": getattr(wp, "title", None),
                            "description": getattr(wp, "description", None),
                            "site_name": getattr(wp, "site_name", None)}
    return extra, text


def _message_info(msg, entity=None):
    doc = msg.video or msg.document
    duration = None
    filename = None
    audio_title = audio_performer = sticker_alt = None
    is_voice = is_sticker = False
    vw = vh = None
    if doc is not None:
        for a in doc.attributes or []:
            if isinstance(a, DocumentAttributeVideo):
                duration = a.duration
                vw, vh = getattr(a, "w", None), getattr(a, "h", None)
            elif isinstance(a, DocumentAttributeAudio):
                duration = a.duration
                is_voice = bool(getattr(a, "voice", False))
                audio_title = getattr(a, "title", None)
                audio_performer = getattr(a, "performer", None)
            elif isinstance(a, DocumentAttributeSticker):
                is_sticker = True
                sticker_alt = getattr(a, "alt", None)
            elif isinstance(a, DocumentAttributeImageSize):
                vw, vh = getattr(a, "w", None), getattr(a, "h", None)
            if isinstance(a, DocumentAttributeFilename):
                filename = a.file_name
    if getattr(msg, "sticker", None) is not None:
        is_sticker = True
    media_cls = type(getattr(msg, "media", None)).__name__
    if getattr(msg, "action", None) is not None:
        kind = "service"
    elif msg.photo:
        kind = "photo"
    elif is_sticker:
        kind = "sticker"  # 视频贴纸 mime 是 video/webm，必须排在 video 前面
    elif msg.video or (doc is not None and (doc.mime_type or "").startswith("video/")):
        kind = "video"
    elif is_voice:
        kind = "voice"
    elif doc is not None and ((doc.mime_type or "").startswith("audio/") or audio_title or audio_performer):
        kind = "audio"
    elif media_cls == "MessageMediaPoll" or getattr(msg, "poll", None) is not None:
        kind = "poll"
    elif media_cls == "MessageMediaInvoice":
        kind = "invoice"
    elif media_cls == "MessageMediaContact" or getattr(msg, "contact", None) is not None:
        kind = "contact"
    elif media_cls in ("MessageMediaGeo", "MessageMediaGeoLive", "MessageMediaVenue"):
        kind = "geo"
    elif media_cls == "MessageMediaDice" or getattr(msg, "dice", None) is not None:
        kind = "dice"
    elif media_cls == "MessageMediaGame" or getattr(msg, "game", None) is not None:
        kind = "game"
    elif doc is not None:
        kind = "document"
    else:
        kind = "text"
    # 照片尺寸：前端用 width/height 属性先把位置占好，图片后加载时高度不变，
    # 否则先只显示日期，图片一到就把下面内容顶下去，加载更早消息时就会跳。
    # 没尺寸的照片（极少）就返回空，前端按老样子显示，仍可能轻微跳一下。
    pw = ph = None
    if kind == "sticker" and vw and vh:
        pw, ph = vw, vh  # 贴纸尺寸给前端占位，图片后到不跳版
    if msg.photo:
        try:
            sizes = [s for s in (msg.photo.sizes or [])
                     if getattr(s, "w", None) and getattr(s, "h", None)]
            if sizes:
                best = max(sizes, key=lambda s: s.w * s.h)
                pw, ph = best.w, best.h
        except Exception:
            pw = ph = None
    # 发送人：App 样式的气泡、头像、名字用。sender 可能是 User 或 Channel，
    # 没有就是 None（比如已删号），频道帖子还可能只有 post_author 签名。
    sender = getattr(msg, "sender", None)
    sender_name = None
    sender_username = None
    sender_is_user = False
    if sender is not None:
        try:
            first = getattr(sender, "first_name", "") or ""
            last = getattr(sender, "last_name", "") or ""
            sender_name = (first + (" " + last if last else "")).strip()
            if not sender_name:
                sender_name = getattr(sender, "title", "") or getattr(sender, "username", "") or None
            sender_username = getattr(sender, "username", None)
            # 直接看类型：以前靠 first_name/title 猜，没名字只有用户名的用户会被误判
            sender_is_user = isinstance(sender, User)
        except Exception:
            sender_name = None
            sender_username = None
            sender_is_user = False
    elif getattr(msg, "post_author", None):
        sender_name = msg.post_author
    sender_type = ("user" if isinstance(sender, User)
                   else "channel" if isinstance(sender, Channel)
                   else "chat" if isinstance(sender, Chat) else None)
    # 评论：频道帖子的评论不在频道本身，在关联的讨论组里。
    # msg.replies 就是 Telegram 给的评论信息：replies 是条数，channel_id 是讨论组 id，
    # 没有就是 0 / 没有评论区，前端只在有评论区时才显示“查看评论”按钮。
    # 只对广播频道成立：超级群回复串的 channel_id 可能是群自身，会挂假按钮。
    replies_obj = getattr(msg, "replies", None)
    replies_count = 0
    has_comments = False
    if replies_obj is not None:
        try:
            replies_count = int(getattr(replies_obj, "replies", 0) or 0)
            is_broadcast = isinstance(entity, Channel) and not getattr(entity, "megagroup", False)
            has_comments = bool(is_broadcast and getattr(replies_obj, "channel_id", None))
        except Exception:
            replies_count = 0
            has_comments = False
    extra, media_text = _media_extra(msg)
    action_text = _action_text(msg, sender_name) if kind == "service" else None
    raw_text = msg.raw_text or ""
    text = raw_text[:2000]
    # entities 只对原文成立：截断时按截断后文本的 UTF-16 长度裁剪；无原文（系统/媒体文案）不给实体
    entities = _msg_entities(msg, len(text.encode("utf-16-le")) // 2) if raw_text else []
    if not text:
        text = (action_text or media_text or "")[:2000]
    # via_bot：前端按 m.via_bot 读名字，旧字段 via_bot_id 它不认。名字只查缓存不发网络
    via_bot_id = getattr(msg, "via_bot_id", None)
    via_bot = None
    _vb = getattr(msg, "via_bot", None)
    if _vb is not None:
        via_bot = getattr(_vb, "username", None) or getattr(_vb, "first_name", None)
        if via_bot_id is None:
            via_bot_id = getattr(_vb, "id", None)
    if not via_bot and via_bot_id is not None:
        _name, _uname = _entity_name_by_id("u", via_bot_id)
        via_bot = _uname or _name
    # 转发来源：from_name 是隐藏账号时的名字，from_id 是来源 peer（名字只查缓存不发网络）
    fwd = None
    fwd_from = getattr(msg, "fwd_from", None)
    if fwd_from is not None:
        ref = _peer_ref(getattr(fwd_from, "from_id", None))
        fwd = {"from_name": getattr(fwd_from, "from_name", None),
               "from_id": ref["id"] if ref else None,
               "from_type": ref["type"] if ref else None,
               "title": ref["title"] if ref else None,
               "username": ref["username"] if ref else None,
               "channel_post": getattr(fwd_from, "channel_post", None),
               "date": fwd_from.date.isoformat() if getattr(fwd_from, "date", None) else None}
    # 回复/引用/话题：reply_to_top_id 是话题 id（话题群靠它标注属于哪个话题）
    reply = None
    reply_to = getattr(msg, "reply_to", None)
    reply_msg_id = getattr(reply_to, "reply_to_msg_id", None) or getattr(msg, "reply_to_msg_id", None)
    top_id = getattr(reply_to, "reply_to_top_id", None)
    if reply_msg_id or top_id:
        reply = {"msg_id": reply_msg_id, "top_id": top_id,
                 "quote_text": getattr(reply_to, "quote_text", None),
                 "peer": _peer_ref(getattr(reply_to, "reply_to_peer_id", None))}
    info = {"msg_id": msg.id,
            "replies": replies_count,
            "has_comments": has_comments,
            "kind": kind,
            "text": text,
            "text_truncated": len(msg.raw_text or "") > 2000,
            "entities": entities,
            "date": msg.date.isoformat() if msg.date else None,
            "edit_date": msg.edit_date.isoformat() if getattr(msg, "edit_date", None) else None,
            "size": doc.size if doc is not None else None,
            "mime": doc.mime_type if doc is not None else None,
            "duration": duration,
            "filename": filename,
            "audio_title": audio_title, "audio_performer": audio_performer,
            "sticker_alt": sticker_alt,
            "has_thumb": bool(doc is not None and getattr(doc, "thumbs", None)),
            "pw": pw, "ph": ph, "vw": vw, "vh": vh,
            "sender_id": getattr(msg, "sender_id", None),
            "sender_name": sender_name,
            "sender_username": sender_username,
            "sender_is_user": sender_is_user,
            "sender_type": sender_type,
            "post_author": getattr(msg, "post_author", None),
            "views": getattr(msg, "views", None),
            "forwards": getattr(msg, "forwards", None),
            "pinned": bool(getattr(msg, "pinned", False)),
            "grouped_id": getattr(msg, "grouped_id", None),
            "spoiler": bool(getattr(getattr(msg, "media", None), "spoiler", False)),
            "via_bot": via_bot, "via_bot_id": via_bot_id,
            "fwd_from": fwd,
            "reply_to": reply,
            "action_text": action_text,
            "media_text": media_text,
            "out": bool(getattr(msg, "out", False)),
            "buttons": _inline_buttons(msg)}
    info.update(extra)  # poll/invoice/contact/geo/dice/game/webpage 结构化字段
    return info


@app.get("/api/messages")
async def messages(request: Request, channel_id: int, limit: int = 30, offset_id: int = 0, username: str | None = None,
                   around_id: int = 0, after_id: int = 0, read: int = 0):
    check_web_auth(request)
    client = await require_login()
    limit = max(1, min(limit, 100))
    entity = await _channel_entity(client, channel_id, username)
    # after_id：取比它新的消息（跳到老消息后往下“加载更新的消息”），按从新到旧返回
    if after_id > 0:
        newer = []
        async for msg in client.iter_messages(entity, min_id=after_id, reverse=True, limit=limit + 1):
            _cache_msg(channel_id, msg)
            info = _message_info(msg, entity)
            if info:
                newer.append(info)
        has_newer = len(newer) > limit
        newer = newer[:limit]
        newer.reverse()
        return {"messages": newer, "has_newer": has_newer}
    # around_id：直接定位到某条消息（机器人搜索结果点进频道，消息可能在几千条以前），
    # 取它和它前面 limit 条，再取后面 15 条；有更新的消息时 has_newer=True
    if around_id > 0:
        older, newer = [], []
        async for msg in client.iter_messages(entity, offset_id=around_id + 1, limit=limit + 1):
            _cache_msg(channel_id, msg)
            info = _message_info(msg, entity)
            if info:
                older.append(info)
        has_more = len(older) > limit
        older = older[:limit]
        async for msg in client.iter_messages(entity, min_id=around_id, reverse=True, limit=16):
            _cache_msg(channel_id, msg)
            info = _message_info(msg, entity)
            if info:
                newer.append(info)
        has_newer = len(newer) > 15
        newer = newer[:15]
        newer.reverse()
        out = newer + older
        return {"messages": out, "has_more": has_more,
                "next_offset_id": older[-1]["msg_id"] if has_more and older else None,
                "has_newer": has_newer}
    out = []
    async for msg in client.iter_messages(entity, limit=limit + 1, offset_id=offset_id):
        _cache_msg(channel_id, msg)
        info = _message_info(msg, entity)
        if info:
            out.append(info)
        if len(out) > limit:
            break
    has_more = len(out) > limit
    if has_more:
        out = out[:limit]
    # read=1 且看的是最新一页：标已读，不然网页看完了 Telegram App 里未读数/@提醒还在。
    # 只在最新页标，翻旧消息/定位老消息不标，免得把没看的新消息也标掉。
    if read and offset_id == 0 and out:
        try:
            await client.send_read_acknowledge(entity, max_id=out[0]["msg_id"])
        except Exception:
            pass
    # 返回最新在前，前端聊天页翻转成从旧到新显示
    return {"messages": out, "has_more": has_more,
            "next_offset_id": out[-1]["msg_id"] if has_more and out else None}


async def _discussion_info(client, channel_id, msg_id, username=None):
    # 找帖子的讨论组：先取原帖，再用 Telethon 的 GetDiscussionMessage 拿到讨论组 peer
    # 和原帖在讨论组里的那条镜像消息 id，评论就是回复那条镜像消息的消息。
    # _get_comment_data 是 Telethon 内部方法（1.45 里有），没有公开的取评论接口，所以直接用它。
    # 异常要区分：以前全吞成“没有评论区”，未加入讨论组/FloodWait/帖子已删全都误报。
    msg = await _get_message(client, channel_id, msg_id, username)
    if msg is None:
        raise HTTPException(status_code=404, detail="原帖不存在或已删除")
    entity = await _channel_entity(client, channel_id, username)
    try:
        peer, disc_msg_id = await client._get_comment_data(entity, msg)
    except FloodWaitError:
        raise
    except Exception as e:
        name = type(e).__name__
        up = str(e).upper()
        if "PRIVATE" in up or "ADMIN_REQUIRED" in up or "NOT_PARTICIPANT" in up \
                or "ChannelPrivate" in name or "ChatAdminRequired" in name:
            raise HTTPException(status_code=403, detail="讨论组无法访问，可能需要先加入讨论组")
        if "MSG_ID_INVALID" in up or "MESSAGE_ID_INVALID" in up:
            # 原帖没有讨论组镜像：真没有评论区
            return None
        replies_obj = getattr(msg, "replies", None)
        if replies_obj is not None and getattr(replies_obj, "channel_id", None):
            # 明明有讨论组却打不开：如实报，别误报没评论区
            code, detail = _tg_error(e, "chat")
            raise HTTPException(status_code=code, detail=f"评论区暂时打不开：{detail}")
        return None
    disc_channel_id = getattr(peer, "channel_id", None)
    return (peer, disc_msg_id, disc_channel_id, msg)


@app.get("/api/comments")
async def comments(request: Request, channel_id: int, msg_id: int, limit: int = 30, offset_id: int = 0, username: str | None = None):
    check_web_auth(request)
    client = await require_login()
    limit = max(1, min(limit, 100))
    disc = await _discussion_info(client, channel_id, msg_id, username)
    if disc is None:
        raise HTTPException(status_code=404, detail="这个帖子没有评论区")
    peer, disc_msg_id, disc_channel_id, _orig = disc
    out = []
    async for msg in client.iter_messages(peer, reply_to=disc_msg_id, limit=limit + 1, offset_id=offset_id):
        if disc_channel_id:
            _cache_msg(disc_channel_id, msg)
        info = _message_info(msg)  # 讨论组是超级群，has_comments 本就该为 False
        if info:
            out.append(info)
        if len(out) > limit:
            break
    has_more = len(out) > limit
    if has_more:
        out = out[:limit]
    return {"messages": out, "has_more": has_more,
            "next_offset_id": out[-1]["msg_id"] if has_more and out else None,
            "discussion_channel_id": disc_channel_id,
            "discussion_msg_id": disc_msg_id}


class CommentIn(BaseModel):
    channel_id: int
    msg_id: int
    text: str
    username: str | None = None


@app.post("/api/comment")
async def post_comment(request: Request, body: CommentIn):
    check_web_auth(request)
    client = await require_login()
    text = (body.text or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="评论不能为空")
    disc = await _discussion_info(client, body.channel_id, body.msg_id, body.username)
    if disc is None:
        raise HTTPException(status_code=404, detail="这个帖子没有评论区")
    if len(text) > 4096:
        raise HTTPException(status_code=400, detail="评论太长了，最多 4096 字")
    peer, disc_msg_id, disc_channel_id, _orig = disc
    try:
        # parse_mode=None 原样发送：默认 markdown 会把用户打的 * _ ` 格式化或吞掉
        sent = await client.send_message(peer, text, reply_to=disc_msg_id, parse_mode=None)
    except Exception as e:
        code, detail = _tg_error(e, "chat")
        raise HTTPException(status_code=code, detail=f"评论发送失败：{detail}")
    if disc_channel_id:
        _cache_msg(disc_channel_id, sent)
    return {"ok": True, "message": _message_info(sent), "discussion_channel_id": disc_channel_id}


@app.get("/api/search-messages")
async def search_messages(request: Request, channel_id: int, q: str, limit: int = 30, offset_id: int = 0, username: str | None = None):
    check_web_auth(request)
    client = await require_login()
    limit = max(1, min(limit, 100))
    q = (q or "").strip()
    if not q:
        return {"messages": [], "has_more": False, "next_offset_id": None}
    entity = await _channel_entity(client, channel_id, username)
    out = []
    async for msg in client.iter_messages(entity, search=q, limit=limit + 1, offset_id=offset_id):
        _cache_msg(channel_id, msg)
        info = _message_info(msg, entity)
        if info:
            out.append(info)
        if len(out) > limit:
            break
    has_more = len(out) > limit
    if has_more:
        out = out[:limit]
    return {"messages": out, "has_more": has_more,
            "next_offset_id": out[-1]["msg_id"] if has_more and out else None}


class CallbackIn(BaseModel):
    channel_id: int
    msg_id: int
    row: int
    col: int
    username: str | None = None


@app.post("/api/callback")
async def callback(request: Request, body: CallbackIn):
    check_web_auth(request)
    client = await require_login()
    entity = await _channel_entity(client, body.channel_id, body.username)
    msg = await client.get_messages(entity, ids=body.msg_id)
    if msg is None:
        raise HTTPException(status_code=404, detail="找不到这条消息")
    # 行列必须落在按钮矩阵内：负数会按 Python 负索引点到最后一行最后一列，
    # 机器人按钮可能触发删除/确认类动作，绝不能让它回绕。
    rows = _inline_buttons(msg)
    if body.row < 0 or body.col < 0 or body.row >= len(rows) or body.col >= len(rows[body.row]):
        raise HTTPException(status_code=400, detail="按钮位置不对")
    if rows[body.row][body.col].get("type") != "callback":
        # 回复键盘/webview/游戏/支付按钮不能走 callback，前端应分别处理，这里兜底拦住
        raise HTTPException(status_code=400, detail="这个按钮不能这样点")
    try:
        result = await msg.click(i=body.row, j=body.col)
    except Exception as e:
        if "Timeout" in type(e).__name__ or "timeout" in str(e).lower():
            return {"ok": True, "timeout": True}
        code, detail = _tg_error(e)
        raise HTTPException(status_code=code, detail=f"点击失败：{detail}")
    if isinstance(result, str):
        return {"ok": True, "url": result}
    if result is None:
        return {"ok": True}
    return {"ok": True, "alert": getattr(result, "message", None), "url": getattr(result, "url", None)}


class SendIn(BaseModel):
    channel_id: int
    text: str
    username: str | None = None
    reply_to: int | None = None  # 回复某条消息的 msg_id
    top_id: int | None = None    # 话题群的话题 id（话题首条消息 id），不带就发到 General


@app.post("/api/send")
async def send_message(request: Request, body: SendIn):
    check_web_auth(request)
    client = await require_login()
    text = (body.text or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="消息不能为空")
    if len(text) > 4096:
        raise HTTPException(status_code=400, detail="消息太长了，最多 4096 字")
    entity = await _channel_entity(client, body.channel_id, body.username)
    kind = _chat_info(entity)["type"]
    try:
        # parse_mode=None 原样发送：发给机器人的参数/密码类文本不能被 markdown 变形。
        # reply_to 回复某条；话题群带 top_id 时以话题首条为 reply_to 落进该话题。
        sent = await client.send_message(entity, text, parse_mode=None,
                                         reply_to=body.reply_to or body.top_id or None)
    except Exception as e:
        code, detail = _tg_error(e, kind)
        raise HTTPException(status_code=code, detail=f"发送失败：{detail}")
    # 和没聊过的机器人发第一条消息后它才进对话列表：标记一下，回到列表马上能看到。
    # 普通私聊不标记：全部频道列表不收私聊。
    if isinstance(entity, User) and getattr(entity, "bot", False):
        _mark_recently_joined(entity)
        _invalidate_dialogs()
    return {"ok": True, "message": _message_info(sent, entity)}


_photo_cache = _BytesLRU(50 * 1024 * 1024)
_avatar_cache = _BytesLRU(20 * 1024 * 1024)


@app.get("/avatar/{channel_id}/{msg_id}")
async def avatar(request: Request, channel_id: int, msg_id: int, username: str | None = None):
    # 按消息找发送人头像：先从消息缓存里拿原消息，再按发送人 id 查头像缓存，
    # 没缓存才走一次 Telegram 下载，之后都走缓存，内存有 20MB 上限，不会无限涨。
    # 没有头像（或发送人未知）就 404，前端会显示首字母占位，不会破图。
    check_web_auth(request)
    client = await require_login()
    msg = await _get_message(client, channel_id, msg_id, username)
    if msg is None:
        raise HTTPException(status_code=404, detail="找不到这条消息")
    sender = getattr(msg, "sender", None)
    sender_id = getattr(msg, "sender_id", None)
    if sender is None or sender_id is None:
        raise HTTPException(status_code=404, detail="这条消息没有发送人头像")
    akey = _entity_key(sender)  # 带类型：用户 123 和频道 123 的头像不能串
    data = _avatar_cache.get(akey)
    if data is None:
        async def _dl():
            try:
                return await client.download_profile_photo(sender, file=bytes)
            except FloodWaitError:
                raise
            except Exception:
                return None
        data = await _dedup_download(("avatar",) + akey, _dl)
        if not data:
            raise HTTPException(status_code=404, detail="发送人没有头像")
        _avatar_cache.put(akey, data)
    return Response(content=data, media_type=_sniff_image_type(data),
                    headers={"Cache-Control": "private, max-age=86400"})


@app.get("/photo/{channel_id}/{msg_id}")
async def photo(request: Request, channel_id: int, msg_id: int, username: str | None = None):
    check_web_auth(request)
    client = await require_login()
    key = _media_key(channel_id, msg_id, username)
    data = _photo_cache.get(key)
    if data is None:
        async def _dl():
            _msg, d = await _download_media_retry(client, channel_id, msg_id, username)
            # 贴纸是 document 不是 photo：只认 photo 时贴纸图永远 404
            if _msg is None or not (getattr(_msg, "photo", None) or getattr(_msg, "sticker", None)):
                raise HTTPException(status_code=404, detail="这条消息没有图片")
            return _msg, d
        _msg, data = await _dedup_download(("photo",) + key, _dl)
        if data is None:
            raise HTTPException(status_code=404, detail="图片下载失败")
        _photo_cache.put(_media_key(channel_id, msg_id, username, _msg), data)
    return Response(content=data, media_type=_sniff_image_type(data),
                    headers={"Cache-Control": "private, max-age=86400"})


# ---------- 流式播放：按 Range 从 Telegram 取片段，不落盘 ----------
def _parse_range(range_header: str | None, total: int):
    # 返回 (start, end)，非法返回 None，调用方回 416；不要在这里抛 int() 的 ValueError 变成 500
    if not range_header or not range_header.startswith("bytes="):
        return 0, total - 1
    spec = range_header[6:].split(",")[0].strip()
    try:
        if spec.startswith("-"):
            n = int(spec[1:])
            if n <= 0:
                return None
            return max(0, total - n), total - 1
        parts = spec.split("-")
        if len(parts) != 2:
            return None
        start = int(parts[0]) if parts[0] else 0
        end = int(parts[1]) if parts[1] else total - 1
    except ValueError:
        return None
    if start < 0 or end < start or start >= total:
        return None
    return start, min(total - 1, end)


# 起播头缓存：每次点播放浏览器都会先要开头几百 KB 读视频信息（Safari 还会先发 bytes=0-1 探测）。
# 内存里缓存最近视频的前 512KB（总共最多 50MB，复用图片的 _BytesLRU），探测和元数据请求不用再走 Telegram。
# 只在本来就要下载 >=512KB 的请求里顺带攒满 512KB 才存，小探测（2 字节）不会为了攒缓存多下 Telegram 的流量，
# 也不会用 2 字节的头把之前攒好的 512KB 覆盖掉。
_HEAD_SIZE = 512 * 1024
_RANGE_CAP = 16 * 1024 * 1024
_CHUNK = 512 * 1024  # Telethon 的 request_size 默认就是 512KB，对齐这个尺寸下才不浪费
_head_cache = _BytesLRU(50 * 1024 * 1024)


# 分块硬盘缓存（哈哈加）：看过的 512KB 块存 data/chunkcache，往回拖/重看不用再从 Telegram 下；
# 总量上限 TG_CACHE_MB（默认 500MB，所有视频共用），满了删最久没用的。0 = 关闭。
# 预读：每交出一块就在后台把后面 TG_PREFETCH 块（默认 16 块 = 8MB）先下好放缓存，同一块不会重复下。
_CC_DIR = os.path.join(os.path.dirname(SESSION_PATH) or "data", "chunkcache")
try:
    _CC_MAX = max(0, int(os.environ.get("TG_CACHE_MB", "500"))) * 1024 * 1024
except ValueError:
    _CC_MAX = 500 * 1024 * 1024
try:
    _PREFETCH = max(0, min(32, int(os.environ.get("TG_PREFETCH", "16"))))
except ValueError:
    _PREFETCH = 16
_cc_index = OrderedDict()  # 文件名 -> 大小，按最近使用排序
_cc_size = 0
_cc_pending = {}  # (doc_id, chunk_start) -> Task，同一块只下一次
_cc_waiters = {}  # (doc_id, chunk_start) -> 等待者数，最后一个等待者断开才取消下载
_prefetch_sem = asyncio.Semaphore(2)
_prefetch_queued = set()  # 已排队等信号量的预读块：spawn 前先登记，同一块不重复排队堆积
_prefetch_wanted = {}  # doc_id -> 最近一次播放交出块的时间，停播超过 30 秒的排队预读直接放弃
import threading as _thr
_cc_lock = _thr.Lock()


def _cc_init():
    global _cc_size
    if not _CC_MAX:
        return
    try:
        os.makedirs(_CC_DIR, exist_ok=True)
        fs = []
        for n in os.listdir(_CC_DIR):
            fp = os.path.join(_CC_DIR, n)
            if n.endswith(".tmp"):
                # 上次写一半崩掉的残留：不是完整块，清掉，也不当缓存计数
                try:
                    os.remove(fp)
                except OSError:
                    pass
                continue
            if not re.fullmatch(r"\d+_\d+", n):
                continue  # 不是缓存文件（用户放的别的东西）：不计数、淘汰时也不删
            try:
                st = os.stat(fp)
                fs.append((st.st_mtime, n, st.st_size))
            except OSError:
                pass
        for _, n, sz in sorted(fs):
            _cc_index[n] = sz
            _cc_size += sz
        _cc_evict()
    except OSError:
        pass


def _cc_evict():
    global _cc_size
    while _cc_size > _CC_MAX and _cc_index:
        n, sz = _cc_index.popitem(last=False)
        _cc_size -= sz
        try:
            os.remove(os.path.join(_CC_DIR, n))
        except OSError:
            pass


def _cc_name(doc_id, chunk_start):
    return "%s_%d" % (doc_id, chunk_start // _CHUNK)


def _cc_get(name):
    with _cc_lock:
        return _cc_get_l(name)


def _cc_get_l(name):
    if name not in _cc_index:
        return None
    try:
        with open(os.path.join(_CC_DIR, name), "rb") as f:
            data = f.read()
        _cc_index.move_to_end(name)
        return data
    except OSError:
        global _cc_size
        _cc_size -= _cc_index.pop(name, 0)
        return None


def _cc_put(name, data):
    with _cc_lock:
        _cc_put_l(name, data)


def _cc_put_l(name, data):
    global _cc_size
    if not _CC_MAX or name in _cc_index:
        return
    tmp = os.path.join(_CC_DIR, name + "." + secrets.token_hex(4) + ".tmp")
    try:
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, os.path.join(_CC_DIR, name))
        _cc_index[name] = len(data)
        _cc_size += len(data)
        _cc_evict()
    except OSError:
        pass
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass


_cc_init()


def _doc_id(media):
    d = getattr(media, "document", None) or media
    return getattr(d, "id", None)


def _vid_hw(doc):
    for a in getattr(doc, "attributes", None) or []:
        if isinstance(a, DocumentAttributeVideo):
            return int(getattr(a, "w", 0) or 0), int(getattr(a, "h", 0) or 0)
    return 0, 0


def _alt_videos(msg):
    # Telegram 给部分视频转好的低清版本（720p/480p…，大多是频道里的大视频）：
    # msg.media.alt_documents，只要 mp4 视频，HLS 播放列表那类跳过
    media = getattr(msg, "media", None)
    out = []
    for a in getattr(media, "alt_documents", None) or []:
        if not getattr(a, "size", None) or not (getattr(a, "mime_type", "") or "").startswith("video/"):
            continue
        w, h = _vid_hw(a)
        if not h:
            continue
        out.append(a)
    return out


def _pick_media(msg, q=None):
    # 返回 (下载用的 media, 文件 doc)。q 是低清版本的文件 id，找不到就回原画
    doc = msg.video or msg.document
    if q:
        for a in _alt_videos(msg):
            if a.id == q:
                return a, a
    return msg.media, doc


async def _download_one_chunk(client, media, total, chunk_start, chunk_len):
    # 先查硬盘缓存/正在下的同一块；整块（或文件最后一块）才进缓存，首块小探测从缓存整块里裁
    did = _doc_id(media) if _CC_MAX else None
    if did is None:
        return await _download_one_chunk_raw(client, media, total, chunk_start, chunk_len)
    name = _cc_name(did, chunk_start)
    data = await asyncio.to_thread(_cc_get, name)
    if data is not None and len(data) >= chunk_len:
        return data[:chunk_len]
    full = min(_CHUNK, total - chunk_start)
    key = (did, chunk_start)
    t = _cc_pending.get(key)
    if t is None:
        t = asyncio.ensure_future(_cc_fetch(client, media, total, chunk_start, full, name))
        _cc_pending[key] = t
        t.add_done_callback(lambda _t, k=key: _cc_pending.pop(k, None))
    # 等待者计数：预读/别的请求也在等同一块时，浏览器断开只取消自己这次等待，
    # 块照样下完进缓存；只有纯播放独占的块，断开就取消下载、放出名额，
    # 不让已放弃的下载占着 _download_sem 饿死拖动后的新位置。
    _cc_waiters[key] = _cc_waiters.get(key, 0) + 1
    try:
        data = await asyncio.shield(t)
    except asyncio.CancelledError:
        if _cc_waiters.get(key, 0) <= 1 and key not in _prefetch_queued:
            t.cancel()
        raise
    finally:
        _cc_waiters[key] = _cc_waiters.get(key, 1) - 1
        if _cc_waiters[key] <= 0:
            _cc_waiters.pop(key, None)
    return data[:chunk_len]


async def _cc_fetch(client, media, total, chunk_start, full, name):
    data = await _download_one_chunk_raw(client, media, total, chunk_start, full)
    if len(data) == full:
        await asyncio.to_thread(_cc_put, name, data)
    return data


def _prefetch(client, media, total, after):
    # after = 刚交出那块之后的下一个对齐位置；在后台把后面几块先下进缓存
    if not _CC_MAX or not _PREFETCH:
        return
    did = _doc_id(media)
    if did is None:
        return
    _prefetch_wanted[did] = time.time()
    if len(_prefetch_wanted) > 1000:  # 只留最近的，防长期运行缓慢增长
        for k in sorted(_prefetch_wanted, key=_prefetch_wanted.get)[:500]:
            _prefetch_wanted.pop(k, None)
    p = (after // _CHUNK) * _CHUNK
    for _ in range(_PREFETCH):
        if p >= total:
            break
        key = (did, p)
        # spawn 前先登记占位：以前任务要等拿到信号量才登记，同一块被反复 spawn，
        # 长视频能堆出几万个待执行任务，播放结束后还继续把旧位置后面的块下完。
        if key not in _cc_pending and key not in _prefetch_queued and _cc_name(did, p) not in _cc_index:
            _prefetch_queued.add(key)
            async def run(p=p, key=key):
                try:
                    async with _prefetch_sem:
                        # 排队期间播放已停（30 秒没交出新块）：放弃，别白下流量
                        if time.time() - _prefetch_wanted.get(did, 0) > 30:
                            return
                        if key in _cc_pending or _cc_name(did, p) in _cc_index:
                            return
                        try:
                            await _download_one_chunk(client, media, total, p, min(_CHUNK, total - p))
                        except BaseException:
                            pass
                finally:
                    _prefetch_queued.discard(key)
            asyncio.ensure_future(run())
        p += _CHUNK


async def _download_one_chunk_raw(client, media, total, chunk_start, chunk_len):
    # 只取一个 512KB 对齐块：调用方保证 chunk_start 是 512KB 倍数（首块除外，首块在调用方对齐后自己裁掉前面的 skip），
    # 这样 Telethon 不用走 Generic 的“每块多下 512KB 再裁”路线，实测单连接几百 KB/s 时这点很关键。
    # 全局信号量在这里拿：4 个任务占满时，后来的窗口要等，不会无限制并发去撞 FloodWait。
    # 取完第一块必须 close 迭代器：不同 DC 时它会借一个 exported sender，不还回去会越借越多。
    # 不要只取迭代器的第一个 yield 就返回：正常是 512KB 一块，但万一 Telethon
    # 切成更小的片，只取第一片就会少字节，Content-Length 对不上，流就悄悄短一截。
    # 攒满 chunk_len 才返回，不够就说明文件被改小了，调用方按空块报错处理。
    async with _download_sem:
        it = client.iter_download(media, offset=chunk_start, file_size=total)
        buf = bytearray()
        try:
            async for chunk in it:
                buf.extend(chunk)
                if len(buf) >= chunk_len:
                    break
            return bytes(buf[:chunk_len])
        finally:
            close = getattr(it, "close", None)
            if close is not None:
                try:
                    res = close()
                    if asyncio.iscoroutine(res):
                        await res
                except Exception:
                    pass


async def _refresh_media(client, channel_id, msg_id, username=None, q=None):
    # FileReference 过期时用：跳过消息缓存，删掉旧缓存再重新 get_messages 取一次，
    # 新消息里的媒体引用是新的，旧引用再下就会一直过期。取不到就返回 None，调用方再报错。
    if channel_id is None or msg_id is None:
        return None
    _drop_cached_msg(channel_id, msg_id)
    try:
        msg = await _get_message(client, channel_id, msg_id, username)
    except Exception:
        return None
    if msg is None:
        return None
    media, doc = _pick_media(msg, q)
    if q and (doc is None or doc.id != q):
        # 低清版本已不存在：不能回落原画——调用方 total 还是低清大小，
        # 拿原画按低清长度下会拼出错误内容。返回 None 让上层报错重开。
        return None
    return media


async def _parallel_gen(client, media, total, start, end, channel_id=None, msg_id=None, username=None, q=None):
    # 滑动窗口并行下，不再是“分组”：窗口 = 并行数 × 512KB（默认 4 → 2MB，最小 1 → 512KB），
    # 始终保持并行数个块在下载，最前面一块一交给浏览器就立刻补发下一块，不用等整组都回来。
    # 以前是分组：并行 2 时 A 快 B 慢，A 交出后要等 B 回来才开始下 C，C 的下载和 B 的等待是串行的；
    # 现在 A 一交出 C 就开始和 B 并行下，B 交出后 D 也立刻开始，组与组之间那个完整往返的空档没了。
    # 内存不变：同一时刻在途的还是并行数个块（已下完但还没按顺序交出的块本来就在窗口里），
    # 并发数也不变：新块只在旧块交出时补发，不是一口气全发出去，全局信号量还是 4 封顶。
    # 起点不对齐时：先从对齐起点下首块、自己裁掉前面的 skip，只浪费首块前面不到 512KB，
    # 后面所有块都是对齐的，不会像直接把不对齐起点交给 Telethon 那样每块都多下 512KB。
    # 播放中途报错有重试（只针对已经开始发的流，开始前取消息失败还是直接报 HTTP 错）：
    # FloodWait 且 seconds <= 30：原地 sleep 这么久后重试这一块，超过 30 秒或重试 3 次还不行就报错断流；
    # 以前是 5 秒，Telegram 动不动就给十几秒，5 秒一到就断流，播放器还以为流正常结束了。
    # nginx 的 proxy_read_timeout 是 3600 秒，等 30 秒不会被代理先掐掉，卡一下总比直接断好。
    # FileReferenceExpired：跳过消息缓存重取一次消息，用新媒体引用重试这一块，最多重取 2 次。
    # 空块不再悄悄 break：Content-Length 已经发出去了，空块直接结束等于告诉浏览器“流正常播完了”，
    # 实际是少了一截；现在改成抛错断开连接，播放器会按缺失段重新发 Range 请求续上。
    # 浏览器断开/拖进度时，生成器被取消，在途任务一并取消，不会继续白下 Telegram 的流量。
    aligned_start = (start // _CHUNK) * _CHUNK
    skip = start - aligned_start
    specs = []
    p = aligned_start
    while p <= end:
        # 首块的下载长度：从对齐起点到请求终点（不超过一整块），调用方再裁掉前面的 skip；
        # 其余块就是本块在请求范围内的长度（最后一块可能不足 512KB）。
        # 注意不能用 total-p：小范围（比如 Safari 0-1 探测）终点就在首块内，用 total 会多回一整块，超 Content-Length。
        if p == aligned_start:
            dl_len = min(_CHUNK, end - aligned_start + 1)
        else:
            dl_len = min(_CHUNK, end - p + 1)
        specs.append((p, dl_len))
        p += _CHUNK
    if not specs:
        return
    cur_media = media
    in_flight = {}
    next_to_issue = 0
    next_to_yield = 0
    head_buf = bytearray()

    def _issue(idx):
        s, l = specs[idx]
        in_flight[idx] = asyncio.create_task(_download_one_chunk(client, cur_media, total, s, l))

    try:
        while next_to_issue < min(PARALLEL, len(specs)):
            _issue(next_to_issue)
            next_to_issue += 1
        while next_to_yield < len(specs):
            idx = next_to_yield
            flood_retries = 0
            ref_retries = 0
            transient_retries = 0
            while True:
                try:
                    data = await in_flight[idx]
                    # 空块/短块 = 这一块没下全（Telegram 那头连接被瞬断，迭代器提前结束），
                    # 也按瞬断处理：原位重试这一块，而不是直接断流。
                    if len(data) < specs[idx][1]:
                        data = b""
                        if transient_retries >= 2:
                            raise RuntimeError("Telegram 返回空数据块，流中断")
                        transient_retries += 1
                        # 短退避：手机上一闪而过的断线，0.4s/1.2s 基本就恢复了；
                        # 绝不吃掉 CancelledError（浏览器断开时要立刻停，接着白下就浪费流量）
                        try:
                            await asyncio.sleep(0.4 if transient_retries == 1 else 1.2)
                        except asyncio.CancelledError:
                            raise
                        _issue(idx)
                        continue
                    break
                except asyncio.CancelledError:
                    raise
                except (asyncio.TimeoutError, TimeoutError, OSError, ConnectionError):
                    # 翻页/跳尾读 moov 时单块下载经常被上游瞬断一次（读超时、连接重置）。
                    # 以前这里直接往外抛，整段流就断了，SW 只能重开一段，角标还会闪一下“加密失败”。
                    # 现在原位重试同一块，最多 2 次（0.4s、1.2s），还不行才真报错。
                    if transient_retries >= 2:
                        raise
                    transient_retries += 1
                    try:
                        await asyncio.sleep(0.4 if transient_retries == 1 else 1.2)
                    except asyncio.CancelledError:
                        raise
                    _issue(idx)
                    continue
                except FloodWaitError as e:
                    secs = getattr(e, "seconds", None)
                    if secs is not None and secs <= 30 and flood_retries < 3:
                        flood_retries += 1
                        try:
                            await asyncio.sleep(secs)
                        except asyncio.CancelledError:
                            raise
                        _issue(idx)
                        continue
                    raise
                except FileReferenceExpiredError:
                    if ref_retries < 2:
                        ref_retries += 1
                        new_media = await _refresh_media(client, channel_id, msg_id, username, q)
                        if new_media is not None:
                            cur_media = new_media
                            _issue(idx)
                            continue
                    raise
            # 这一块交出去了，窗口空出一个名额，立刻补发下一块（如果还有的话）
            del in_flight[idx]
            next_to_yield += 1
            # 预读：从当前窗口之后开始（窗口里的块本来就在下）
            _prefetch(client, cur_media, total, specs[idx][0] + _CHUNK * (PARALLEL + 1))
            if next_to_issue < len(specs):
                _issue(next_to_issue)
                next_to_issue += 1
            if not data:
                raise RuntimeError("Telegram 返回空数据块，流中断")
            if idx == 0 and skip:
                data = data[skip:]
                if not data:
                    raise RuntimeError("Telegram 返回空数据块，流中断")
            if start == 0 and idx == 0 and channel_id is not None:
                # 起点是 0 时首块就是头缓存：只有攒满 512KB（或文件本身不足 512KB）才存，
                # 小探测不会把 2 字节的头存进去覆盖旧的
                head_buf.extend(data[:_HEAD_SIZE - len(head_buf)])
                if len(head_buf) >= _HEAD_SIZE or len(head_buf) == total:
                    _head_cache.put(_media_key(channel_id, msg_id, username, None, q or 0), bytes(head_buf))
            yield data
    except asyncio.CancelledError:
        for t in in_flight.values():
            t.cancel()
        if in_flight:
            await asyncio.gather(*in_flight.values(), return_exceptions=True)
        raise
    except Exception:
        for t in in_flight.values():
            t.cancel()
        if in_flight:
            await asyncio.gather(*in_flight.values(), return_exceptions=True)
        raise
    return


def _clear_all_caches():
    # Telegram 退出登录后清掉上一个账号的全部缓存（收藏是用户自己的链接，不清）。
    # 不清的话换账号登录，消息/实体/图片/分块缓存还命中旧账号的私密内容。
    global _cc_size
    _entity_cache.clear()
    _entity_cache_time.clear()
    _entity_cache_by_username.clear()
    _entity_cache_by_username_time.clear()
    _recently_joined[:] = []
    _recently_joined_time.clear()
    _invalidate_dialogs()
    _msg_cache.clear()
    _thumb_cache.clear()
    _photo_cache.clear()
    _avatar_cache.clear()
    _head_cache.clear()
    _enc_key_cache.clear()
    _img_inflight.clear()
    _prefetch_queued.clear()
    _prefetch_wanted.clear()
    for t in list(_cc_pending.values()):
        t.cancel()
    _cc_pending.clear()
    _cc_waiters.clear()
    with _cc_lock:
        for n in list(_cc_index.keys()):
            try:
                os.remove(os.path.join(_CC_DIR, n))
            except OSError:
                pass
        _cc_index.clear()
        _cc_size = 0


# ---------- 加密流接口：只回 200 + application/octet-stream，没有任何视频特征 ----------
def _blob_resp(kind: str, body=b""):
    # 出错也是 200：Cloudflare 那头看不出哪次是错、哪次是视频，只看到一次空的 octet-stream。
    # 真正的状态放在一个中性响应头里（X-Blob-S），只有我们自己的 Service Worker 会去看。
    # no-transform：明确禁止 Cloudflare 压缩/改写响应体（压缩会把流式响应整段攒起来再发）。
    return Response(status_code=200, content=body, media_type="application/octet-stream",
                    headers={"Cache-Control": "private, no-store, no-transform", "X-Blob-S": kind,
                             "X-Accel-Buffering": "no", "X-Content-Type-Options": "nosniff"})


def _enc_ready_or_raise():
    if ENC_MODE == "off":
        raise HTTPException(status_code=404, detail="加密流已关闭")


@app.post("/api/blob-key")
async def blob_key(request: Request):
    # 会话密钥下发给已登录的页面：只给 Service Worker 用，页面 JS 拿不到（两个全局环境隔离）。
    # 没登录拿不到；换账号/重新登录就换一把；退出登录后旧 token 从 _web_sessions 删掉，
    # 这个接口直接 401，旧钥匙也就没用了（已在 SW 内存里的那把，服务端重启/改密码后也解不开新流）。
    _enc_ready_or_raise()
    check_web_auth(request)
    token = request.cookies.get("web_token") or ""
    keys = _enc_keys(token)
    if keys is None:
        raise HTTPException(status_code=401, detail="need_web_auth")
    kid, key = keys
    # 不下发固定 nonce：nonce 每次响应随机，跟着响应头（帧流）/ JSON（元数据）走。
    # 同一把会话密钥、同一个视频反复拉，用的也是不同的 keystream，不会出现复用。
    resp = JSONResponse({"v": 1, "f": ENC_FRAME, "cap": ENC_CAP, "k": _b64(key), "kid": kid})
    resp.headers["Cache-Control"] = "private, no-store"
    return resp


@app.post("/api/blob-meta")
async def blob_meta(request: Request, body: BlobIn):
    # 视频大小和真实 mime 不进网络：用同一把会话密钥加密成一段 base64，SW 解密后才拿到。
    # 这个接口是普通 JSON 接口（错误还是普通 401/404），它不带任何媒体特征，也不带 206。
    _enc_ready_or_raise()
    check_web_auth(request)
    client = await require_login()
    token = request.cookies.get("web_token") or ""
    keys = _enc_keys(token)
    if keys is None:
        raise HTTPException(status_code=401, detail="need_web_auth")
    msg = await _get_message(client, body.c, body.m, body.u)
    if msg is None:
        raise HTTPException(status_code=404, detail="找不到这条视频")
    _m, doc = _pick_media(msg, body.q)
    if doc is None or getattr(doc, "size", None) is None:
        raise HTTPException(status_code=404, detail="这条消息没有文件")
    kid, key = keys
    meta = {"s": int(doc.size), "t": doc.mime_type or "video/mp4", "f": ENC_FRAME}
    payload = json.dumps(meta, separators=(",", ":"), ensure_ascii=False).encode()
    iv = secrets.token_bytes(8)   # 每次响应一个新 nonce，AES-CTR 不能复用 keystream
    resp = JSONResponse({"v": 1, "iv": _b64(iv), "d": _b64(_ctr_xor(payload, key, iv, 0))})
    resp.headers["Cache-Control"] = "private, no-store"
    return resp


@app.post("/api/blob")
async def blob(request: Request, body: BlobIn):
    # 加密帧流。格式：重复的 [4 字节大端长度][该帧密文]，密文长度 = 该帧明文长度。
    # 帧 k 的明文是 [k*ENC_FRAME, (k+1)*ENC_FRAME)，counter 块号 = k*ENC_FRAME//16，
    # 所以 SW 从任意一帧开始都能独立解密，不用从头下。
    if ENC_MODE == "off":
        return _blob_resp("off")
    try:
        check_web_auth(request)
    except HTTPException:
        return _blob_resp("auth")
    try:
        client = await require_login()
    except HTTPException:
        return _blob_resp("auth")
    token = request.cookies.get("web_token") or ""
    keys = _enc_keys(token)
    if keys is None:
        return _blob_resp("auth")
    try:
        msg = await _get_message(client, body.c, body.m, body.u)
    except FloodWaitError:
        return _blob_resp("flood")  # 限流不是"视频不存在"，别误报 nf 让 SW 当永久失败
    except Exception:
        msg = None
    if msg is None:
        return _blob_resp("nf")
    media, doc = _pick_media(msg, body.q)
    if media is None or doc is None or not getattr(doc, "size", 0):
        return _blob_resp("na")
    total = int(doc.size)
    kid, key = keys
    nf = secrets.token_bytes(8)   # 本次响应的文件 nonce：每帧的 counter 都是 nf || 块号
    # 起点向下取整到帧首（帧首是 512KB 的倍数，所以也是 16 字节的倍数），
    # SW 用同一个公式算帧号，两边对得上；不对齐的起点由 SW 自己裁掉前面几个字节。
    start = max(0, min(int(body.o or 0), total - 1))
    end = total - 1 if body.e is None else int(body.e)
    end = max(start, min(end, total - 1))
    # 服务端自己也封顶：SW 正常不会超过 ENC_CAP，万一被手改请求也不会一次拉完整部片
    end = min(end, start + ENC_CAP - 1)
    frame0 = start // ENC_FRAME
    frame_start = frame0 * ENC_FRAME
    stop = end + 1  # 明文右开边界
    # 响应体的长度是算得出来的（从帧首到 end，每帧 4 字节长度头），直接给 Content-Length：
    # 不带 Content-Length 就只能 chunked，Cloudflare 对 chunked 的 POST 响应会等整段攒完
    # 才转发（起播就卡住），而带确定长度它可以边收边转、也不必要地改写编码。
    _plain_bytes = stop - frame_start
    _num_frames = (_plain_bytes + ENC_FRAME - 1) // ENC_FRAME
    _enc_total = _plain_bytes + 4 * _num_frames

    async def gen():
        pos_node = frame_start
        need = min(ENC_FRAME, stop - pos_node)
        buf = bytearray()
        emitted = 0
        try:
            # 起播头缓存（同 /stream 的那份）：<video> 每次探测/跳尾读 moov/回开头都是从这里要数据，
            # 以前 /api/blob 完全不看缓存，每一段都要重新走一遍 Telegram，于是“加载很慢”。
            # 帧 0 的 counter 从 0 算，跟这里内存加密用的 0 完全一致；head 只会是 512KB（整块）
            # 或整个小文件，所以第 0 帧正好是 head 里的一段，缓存里的一帧不多不少。
            head = _head_cache.get(_media_key(body.c, body.m, body.u, msg, body.q or 0)) if frame_start == 0 else None
            if head:
                take_head = min(stop, len(head))
                if take_head > 0:
                    ct = _ctr_xor(head[:take_head], key, nf, 0)
                    yield len(ct).to_bytes(4, "big") + ct
                    emitted += take_head
                    pos_node += take_head
                    need = min(ENC_FRAME, stop - pos_node)
                if pos_node >= stop:
                    # 整段都在缓存里：零等待、不走 Telegram、不占 _download_sem 名额
                    return
            async for piece in _parallel_gen(client, media, total, pos_node, stop - 1,
                                             channel_id=body.c, msg_id=body.m, username=body.u, q=body.q):
                buf.extend(piece)
                while len(buf) >= need and need > 0:
                    plain = bytes(buf[:need])
                    del buf[:need]
                    # pos_node 一定是 16 的倍数（帧首是 512KB 的倍数），可以整块算 counter
                    ct = _ctr_xor(plain, key, nf, pos_node // 16)
                    yield len(ct).to_bytes(4, "big") + ct
                    emitted += len(plain)
                    pos_node += need
                    need = min(ENC_FRAME, stop - pos_node)
                    if need <= 0:
                        return
        except asyncio.CancelledError:
            raise
        # 少发了（Telegram 没给全、文件被改小）：直接把连接掐掉，SW 那头会按“流不完整”
        # 认成失败，播放器会重新发 Range 续上，不会像悄悄结束那样被当成播完了。
        if emitted < stop - frame_start:
            raise RuntimeError("加密流提前结束")

    return StreamingResponse(gen(), media_type="application/octet-stream",
                             headers={"Cache-Control": "private, no-store, no-transform",
                                      "Content-Length": str(_enc_total),
                                      "X-Blob-S": "ok",
                                      "X-Blob-Kid": kid, "X-Blob-N": _b64(nf),
                                      "X-Accel-Buffering": "no",
                                      "X-Content-Type-Options": "nosniff"})


@app.get("/api/qualities")
async def qualities(request: Request, c: int, m: int, username: str | None = None):
    # 播放器“清晰度”按钮用：原画 + Telegram 转好的低清版本（没有就只有原画）
    check_web_auth(request)
    client = await require_login()
    msg = await _get_message(client, c, m, username)
    if msg is None:
        raise HTTPException(status_code=404, detail="找不到这条视频")
    doc = msg.video or msg.document
    if doc is None:
        raise HTTPException(status_code=404, detail="这条消息没有视频")
    w, h = _vid_hw(doc)
    out = [{"q": "", "w": w, "h": h, "size": int(doc.size or 0), "orig": True}]
    seen = set()
    for a in sorted(_alt_videos(msg), key=lambda a: -_vid_hw(a)[1]):
        aw, ah = _vid_hw(a)
        if ah in seen or (h and ah >= h):
            continue
        seen.add(ah)
        # 文件 id 是 64 位，按字符串给前端（JS 数字超过 2^53 会丢精度）
        out.append({"q": str(a.id), "w": aw, "h": ah, "size": int(a.size), "orig": False})
    return {"list": out}


@app.get("/sw.js")
async def service_worker():
    # Service Worker 必须带 application/javascript 才能注册；no-cache 保证换了 sw.js
    # 之后浏览器下次打开就拿到新的，不会被长缓存钉在旧版本上。
    resp = FileResponse("sw.js", media_type="application/javascript")
    resp.headers["Cache-Control"] = "no-cache"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    # 允许这个 SW 声明到根作用域（默认只能最宽到脚本所在目录 /<WEB_PATH>/）。
    # 浏览器只会按页面里 register() 传的 scope 注册，加上这个头不会自己扩大控制范围，
    # 但能避免个别内核/反代组合下因 scope 校验失败而注册不上。
    resp.headers["Service-Worker-Allowed"] = "/"
    return resp


@app.get("/stream/{channel_id}/{msg_id}")
async def stream(request: Request, channel_id: int, msg_id: int, username: str | None = None, q: int | None = None):
    check_web_auth(request)
    client = await require_login()
    msg = await _get_message(client, channel_id, msg_id, username)
    if msg is None:
        raise HTTPException(status_code=404, detail="找不到这条视频")
    media, doc = _pick_media(msg, q)
    if media is None or doc is None or not getattr(doc, "size", None):
        raise HTTPException(status_code=404, detail="这条消息没有视频")
    total = int(doc.size)
    mime = doc.mime_type or ""
    # strict 模式只拦视频明文（视频走 Service Worker 解密播放）；
    # 音频/语音/文件下载没有加密通道，一并 403 会让它们彻底打不开，放行明文
    is_video = mime.startswith("video/") or getattr(msg, "video", None) is not None
    if ENC_MODE == "strict" and is_video:
        raise HTTPException(status_code=403, detail="已设置为只走加密流，这个浏览器不支持 Service Worker 播放")
    if not mime:
        mime = "video/mp4" if is_video else "application/octet-stream"
    # mime 白名单：频道能发任意文档，text/html 内联返回会在 tgweb 同源下执行（XSS 面）。
    # 只有 video/audio 内联播放，其余一律 octet-stream + attachment 下载。
    inline = mime.startswith("video/") or mime.startswith("audio/")
    if not inline:
        mime = "application/octet-stream"
    range_header = request.headers.get("range")
    parsed = _parse_range(range_header, total)
    if parsed is None:
        return Response(status_code=416, headers={"Content-Range": f"bytes */{total}"})
    start, end = parsed
    # 所有 Range（开放/闭合/后缀）都封顶 16MB：拖进度、关播放器时旧请求不用等发现断开才停，
    # 最多白费 16MB；浏览器拿到 206 + 真实 Content-Range 后需要更多数据时会自己接着要下一段，
    # 播放不受影响。无 Range 的整文件请求不封顶，否则直接下载会被截断。
    if range_header:
        end = min(end, start + _RANGE_CAP - 1)
    length = end - start + 1

    headers = {"Accept-Ranges": "bytes", "Content-Length": str(length),
               "Cache-Control": "private, no-store"}
    if not inline:
        headers["Content-Disposition"] = "attachment"
    if range_header:
        headers["Content-Range"] = f"bytes {start}-{end}/{total}"
    if request.method == "HEAD":
        # HEAD 只回头不下数据：以前会真跑生成器把整段从 Telegram 下一遍
        return Response(content=b"", status_code=206 if range_header else 200,
                        media_type=mime, headers=headers)

    head = _head_cache.get(_media_key(channel_id, msg_id, username, msg, q or 0))
    if head is not None and start < len(head):
        # 请求的整段都在已缓存的头里（Safari 探测、元数据小段）：直接回缓存，不走 Telegram
        if length <= len(head) - start:
            data = head[start:start + length]
            if range_header:
                return Response(content=data, status_code=206, media_type=mime, headers=headers)
            return Response(content=data, media_type=mime, headers=headers)
        # 头只覆盖前半段：先回缓存的头，再从 Telegram 并行拉剩余部分（剩余起点 512KB 对齐，正好走并行快路）
        cached_part = head[start:]
        remainder_start = len(head)

        async def gen_cached():
            yield cached_part
            async for chunk in _parallel_gen(client, media, total, remainder_start, end,
                                             channel_id=channel_id, msg_id=msg_id, username=username, q=q):
                yield chunk

        return StreamingResponse(gen_cached(), status_code=206 if range_header else 200,
                                 media_type=mime, headers=headers)

    # 正常路径也走并行：单连接只有几百 KB/s，默认并行 4 最多能翻 4 倍（原来默认 2 只翻倍；受 Telegram 单连接限速和服务器带宽制约）。
    # 注意 Content-Length 还是按 length 算，并行生成器保证回的字节数正好是 length，不多不少。
    gen = _parallel_gen(client, media, total, start, end, channel_id=channel_id, msg_id=msg_id, username=username, q=q)
    if range_header:
        return StreamingResponse(gen, status_code=206, media_type=mime, headers=headers)
    return StreamingResponse(gen, media_type=mime, headers=headers)


@app.get("/")
async def index():
    # 首页是经常改的前端代码，绝不能让手机浏览器缓存旧版：
    # 旧版里 t.me 链接会跳到 t.me、进而跳到 Telegram App，新版是在网页里提示加入。
    # 之前就有用户更新了服务器、手机还用旧页面，导致链接仍跳 App 的情况。
    return FileResponse("index.html", headers={
        "Cache-Control": "no-cache, no-store, must-revalidate",
        "Pragma": "no-cache",
        "Expires": "0",
    })
