/* tgweb Service Worker：把 <video> 的 Range 请求改写成加密帧流，本地用 WebCrypto 边收边解。
 *
 * 为什么要它：<video> 只会说 HTTP Range / 206 / video/mp4，这些特征走 Cloudflare 一眼就能被识别、
 * 也容易被规则掐。这里把播放链路的“上网”那一半换成我们的私密协议：
 *
 *   <video src="/<WEB_PATH>/media/12/345">     （只在浏览器内部，永远不出网）
 *     └─ 本 SW 拦截 → POST /<WEB_PATH>/api/blob  {c:12,m:345,o:偏移,e:结束}
 *          ← 200 application/octet-stream + 连续帧 [4 字节长度][密文]
 *     └─ 每收到一帧就用 AES-CTR 解密，立刻 enqueue 回给 <video>
 *
 * AES-CTR 的妙处：keystream 只跟“16 字节块号”有关，第 k 帧的 counter 只由它的文件偏移决定，
 * 所以拖进度条可以直接从任意一帧开始解，不用从头下、不用攒整个文件、也不用转码。
 *
 * 服务端对应的实现见 app.py 的 /api/blob（帧格式、counter、nonce 必须与这里严格一致）。
 */
'use strict';

const ENC_VERSION = 1;
const DEFAULT_FRAME = 512 * 1024;      // 每帧明文 512KB，和 Telethon 单块对齐
const DEFAULT_CAP = 2 * 1024 * 1024;     // 服务端没给 cap 时的单次请求明文上限（老版本 app.py 是 2MB）
const FIRST_SEG = 2 * 1024 * 1024;       // 每次响应的第一段只要 2MB：起播/拖动后出画面快
const SW_WINDOW = 32 * 1024 * 1024;      // SW 给 <video> 的单次响应上限（只在浏览器内部，不出网），后面的段按服务端 cap（默认 8MB）一段段要
                                         // 大了会被 Cloudflare 边缘缓冲/524，起播就卡死
const KEY_TTL = 5 * 60 * 1000;         // 会话密钥在 SW 内存里留 5 分钟
const BLOB_CONNECT_TIMEOUT_MS = 10 * 1000;  // blob 连接超时（到响应头）：挂住的域名 10 秒就掐掉换下一个，
                                            // auto 逐域名试也不用每个等 30 秒
const BLOB_STALL_TIMEOUT_MS = 60 * 1000;    // 读流 stall 超时：已在收字节的慢播放别误杀，
                                            // 真挂死 60 秒无字节才掐掉走重试/换域名
const META_TTL = 60 * 1000;            // 视频大小/mime 缓存 1 分钟

// SW 的作用域就是部署路径（例如 /abc123/），所有接口都相对它拼，子路径部署不用改代码。
let BASE = '';
if (typeof self !== 'undefined' && self.registration && typeof self.registration.scope === 'string') {
  try { BASE = new URL(self.registration.scope).pathname.replace(/\/+$/, ''); } catch (e) { BASE = ''; }
}

let keyCache = null;      // {at, kid, key, frame, cap}
let keyPending = null;
let keySeq = 0;           // getKeys 序号：force 并发时只认最后一次的结果，旧密钥不覆盖新密钥
let cacheGen = 0;         // resetCaches 代次：退出登录后，在飞请求完成也不许把旧缓存写回来
const metaCache = new Map();  // "c:m:u" -> {at, size, mime, frame, cap}

// ---------- CDN 域名：页面（哈哈 🌐 里选的“视频走哪里”）推过来，加密帧流按它挑域名 ----------
// '' 表示和页面同源的主域名（哈希过的加密帧流本来就走它）。off / 节点 -> 只走主域名；
// auto -> 先主域名，失败依次换 CDN；c:<id> -> 先用指定 CDN，坏了换回主域名。
// 一个域名坏过一次就在 cdnBad 里冷却 60 秒，不会被下一集 / 下一段重新选中。
// 注意：getKeys()/getMeta() 永远走同源主域名——密钥和元数据不能交给外域。
const CDN_COOLDOWN = 60 * 1000;
let cdnState = { pxs: 'off', cdns: [], pt: '' };
const cdnBad = new Map();   // 域名 -> 冷却到期时间

// cdnState 只放内存里的坑：安卓上 SW 闲置几分钟（或切后台）会被系统杀掉，续播 / 拖进度条时
// 再唤醒就是一个全新的实例，cdnState 变回初始的 off——用户明明选了 CDN，却悄悄退回主域名，
// 角标上的域名也一起没了。所以往 CacheStorage 里存一份，新实例第一次发 blob 请求前读回来。
// 页面通过 tg_cdn 推过来的配置永远优先：只要页面推过（cdnBooted = true），绝不用旧缓存覆盖。
const CDN_CACHE = 'tgweb-cdn-v1';
const CDN_STATE_TTL = 24 * 60 * 60 * 1000;  // 持久化的 CDN 配置（含票据 pt）只留 24 小时，过期作废，不长期落盘
const CDN_STATE_KEY = '/_tgweb_cdn_state';
let cdnBooted = false;      // 内存里的 cdnState 可不可信（页面推过 / 已经读过缓存）
let cdnBooting = null;      // 正在读缓存的那一次（并发进来共用，不重复读）
let cdnPersist = null;      // 最近一次写/删缓存（消息事件里用 waitUntil 挡住，SW 被立刻回收也不会丢）

function cdnStateDefault() { return { pxs: 'off', cdns: [], pt: '' }; }

// 把当前 cdnState 写进 CacheStorage。Node 单测里没有 caches，直接跳过（不影响别的逻辑）。
function saveCdnState() {
  try {
    if (typeof caches === 'undefined' || !caches || typeof caches.open !== 'function' || typeof Response !== 'function') return Promise.resolve();
    const snap = JSON.stringify({ pxs: cdnState.pxs, cdns: cdnState.cdns, pt: cdnState.pt, at: nowMs() });
    cdnPersist = caches.open(CDN_CACHE).then(function (c) {
      return c.put(CDN_STATE_KEY, new Response(snap, { headers: { 'Content-Type': 'application/json' } }));
    }).catch(function () { /* 无痕 / 配额满：内存里还有，不影响这次播放 */ });
    return cdnPersist;
  } catch (e) { return Promise.resolve(); }
}

function dropCdnState() {
  try {
    if (typeof caches === 'undefined' || !caches || typeof caches.open !== 'function') return Promise.resolve();
    cdnPersist = caches.open(CDN_CACHE).then(function (c) { return c.delete(CDN_STATE_KEY); }).catch(function () { /* 忽略 */ });
    return cdnPersist;
  } catch (e) { return Promise.resolve(); }
}

// SW 被回收过（新实例、内存还是初始值）时，第一次挑域名前调一次：
// 只在还没被页面推过配置的时候恢复一次；恢复途中页面推了新配置，也不覆盖它。
function ensureCdnState() {
  if (cdnBooted) return Promise.resolve();
  if (cdnBooting) return cdnBooting;
  cdnBooting = (async function () {
    try {
      if (typeof caches !== 'undefined' && caches && typeof caches.open === 'function') {
        const c = await caches.open(CDN_CACHE);
        const r = await c.match(CDN_STATE_KEY);
        if (r && !cdnBooted) {
          const d = await r.json();
          // 票据过期（或老版本没写时间戳）：旧票据不能再用，但选路（pxs/cdns）保留——
          // 整份作废会让指定 CDN 静默变回主域名，用户根本不知道。清掉 pt、通知页面重推
          // 新票据（pt 是哈哈推过来的，SW 自己拿不到）；重推前走指定 CDN 会如实报错，不偷换线路。
          if (d && !(d.at && nowMs() - d.at < CDN_STATE_TTL)) {
            try { await c.delete(CDN_STATE_KEY); } catch (e) { /* 忽略 */ }
            if (!cdnBooted) {
              cdnState = {
                pxs: String(d.pxs || 'off'),
                cdns: Array.isArray(d.cdns) ? d.cdns.filter(function (x) { return x && x.url; }) : [],
                pt: ''
              };
              postToClients({ type: 'tgweb-cdn-expired' });
            }
          }
          else if (d && !cdnBooted) {
            cdnState = {
              pxs: String(d.pxs || 'off'),
              cdns: Array.isArray(d.cdns) ? d.cdns.filter(function (x) { return x && x.url; }) : [],
              pt: String(d.pt || '')
            };
          }
        }
      }
    } catch (e) { /* 读不出来就用内存里的（默认只走主域名），绝不能让续播卡死 */ }
    if (!cdnBooted) cdnBooted = true;
  })().then(function () { cdnBooting = null; });
  return cdnBooting;
}

// 候选域名，按优先顺序；'' = 主域名。和哈哈里 pxBases() 的规则一致。
// 指定 CDN（c:<id>）只返回它一个：失败了就该报错，不能偷着退回主域名/别的域名。
function cdnList(st) {
  const s = (st && st.pxs) || 'off';
  const cdns = ((st && st.cdns) || []).filter(function (c) { return c && c.url; });
  const urls = cdns.map(function (c) { return c.url; });
  if (s === 'auto') return [''].concat(urls);
  if (s.indexOf('c:') === 0) {
    const hit = cdns.filter(function (c) { return 'c:' + c.id === s; })[0];
    return hit ? [hit.url] : [''];
  }
  return [''];
}

function cdnGood(base, now) {
  const t = cdnBad.get(base);
  return !(t && t > (now === undefined ? nowMs() : now));
}

// 按候选顺序取第一个不在冷却期、也不在 skip 里的；都试过了返回 null
function cdnPick(st, skip, now) {
  const bs = cdnList(st);
  const t = now === undefined ? nowMs() : now;
  for (let i = 0; i < bs.length; i++) {
    const b = bs[i];
    if (skip && skip.indexOf(b) >= 0) continue;
    if (!cdnGood(b, t)) continue;
    return b;
  }
  return null;
}

// 走 CDN 的地址：<域名><页面前缀>/api/blob?pt=<票据>；主域名还是原来的同源地址
function cdnUrl(ctx, base, path) {
  if (!base) return ctx.base + path;
  const pt = (cdnState && cdnState.pt) || '';
  return base + ctx.base + path + (pt ? '?pt=' + encodeURIComponent(pt) : '');
}

// 跨域请求不带 cookie（CDN 上没有登录 cookie，全靠 ?pt= 票据），CORS 模式才读得到响应头和流
function cdnInit(ctx, base, body) {
  const init = blobInit(ctx, body);
  if (base) {
    init.credentials = 'omit';
    init.mode = 'cors';
  }
  return init;
}

// 给所有被控制的页面发一条消息（SW 控制台在手机上看不到，页面才是用户能看到的地方）
function postToClients(msg) {
  try {
    if (typeof self === 'undefined' || !self.clients || typeof self.clients.matchAll !== 'function') return;
    const p = self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    if (!p || typeof p.then !== 'function') return;
    p.then(function (list) {
      (list || []).forEach(function (c) {
        try { c.postMessage(msg); } catch (e) { /* 忽略 */ }
      });
    }).catch(function () { /* 忽略 */ });
  } catch (e) { /* 忽略 */ }
}

// 换了域名就告诉页面，角标上能看出这一段是从哪个域名来的
function notifyCdn(base) {
  postToClients({ type: 'tgweb-cdn', base: base });
}

// 进展心跳：只要加密流还在稳定收字节，就每 1.5 秒跟页面说一声。
// 页面收到它就把“起播超时”往后推——加载慢不再被当成“⚠ 加密失败”（老版本 15 秒一到就误报）。
// 同一毫秒里连着解好几帧也只发一条，手机上 postMessage 不刷屏。
const PROGRESS_MS = 1500;
let lastProgressAt = 0;

function notifyProgress(force) {
  const t = nowMs();
  if (!force && t - lastProgressAt < PROGRESS_MS) return;
  lastProgressAt = t;
  postToClients({ type: 'tgweb-progress' });
}

function nowMs() { return Date.now(); }

function defaultFetch(url, init) { return fetch(url, init); }

function b64ToBytes(s) {
  if (typeof atob === 'function') {
    const bin = atob(String(s));
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i) & 0xff;
    return out;
  }
  return new Uint8Array(Buffer.from(String(s), 'base64'));
}

function concatBytes(a, b) {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

function readBe32(b, o) {
  return (b[o] & 0xff) * 16777216 + ((b[o + 1] & 0xff) << 16) + ((b[o + 2] & 0xff) << 8) + (b[o + 3] & 0xff);
}

// AES-CTR 计数器块：前 8 字节是这次文件的固定 nonce，后 8 字节是大端块号（块号 = 明文偏移 / 16）。
// 和服务端 app.py 的 _ctr_block 一模一样。块号用两段 32 位整数拼，不用 BigInt（老浏览器也能跑）。
function counterBlock(nonce, blockIndex) {
  const c = new Uint8Array(16);
  c.set(nonce, 0);
  const hi = Math.floor(blockIndex / 4294967296);
  const lo = blockIndex - hi * 4294967296;
  c[8] = (hi >>> 24) & 255; c[9] = (hi >>> 16) & 255; c[10] = (hi >>> 8) & 255; c[11] = hi & 255;
  c[12] = (lo >>> 24) & 255; c[13] = (lo >>> 16) & 255; c[14] = (lo >>> 8) & 255; c[15] = lo & 255;
  return c;
}

// 单帧解密：一帧最多 512KB，一次 subtle.decrypt 就够（这是“分帧”的全部理由——
// 原生 WebCrypto 只能整块解，不能喂无限流）。
async function aesCtrDecrypt(ct, nonce, blockIndex, key) {
  if (!ct || !ct.length) return new Uint8Array(0);
  const buf = await crypto.subtle.decrypt(
    { name: 'AES-CTR', counter: counterBlock(nonce, blockIndex), length: 128 }, key, ct);
  return new Uint8Array(buf);
}

// Range 解析：闭合 0-99 / 开放式 100- / 后缀式 -500，只取第一段（多段 Range 视频播放器基本不发）。
// 开放式按 cap 截断后回 206 + 完整 Content-Range，浏览器需要更多会自己接着要下一段。
function parseRange(header, total, cap) {
  const out = { ok: true, ranged: false, start: 0, end: total - 1, open: false };
  if (header === null || header === undefined || String(header).trim() === '') return out;
  if (!(total > 0)) return { ok: false };
  const m = /^bytes\s*=\s*([^,]+)/i.exec(String(header).trim());
  if (!m) return { ok: false };
  const mm = /^(\d*)-(\d*)$/.exec(m[1].trim());
  if (!mm) return { ok: false };
  const a = mm[1], b = mm[2];
  if (a === '' && b === '') return { ok: false };
  let start, end;
  if (a === '') {
    const n = parseInt(b, 10);
    if (!(n > 0)) return { ok: false };
    start = Math.max(0, total - n);
    end = total - 1;
  } else {
    start = parseInt(a, 10);
    end = b === '' ? total - 1 : parseInt(b, 10);
    out.open = b === '';
  }
  if (!isFinite(start) || !isFinite(end)) return { ok: false };
  if (start < 0 || start >= total || end < start) return { ok: false };
  if (end > total - 1) end = total - 1;
  // 单次最多 cap（服务端 ENC_CAP 同一个值）：闭合 Range 也一样截。
  // 浏览器要多的话会拿着 206 的 Content-Range 接着要下一段，和原来 /stream 的行为一致。
  const limit = Math.max(SW_WINDOW, cap || DEFAULT_CAP);
  if (end - start + 1 > limit) end = start + limit - 1;
  out.ranged = true;
  out.start = start;
  out.end = end;
  return out;
}

// 会话密钥：只由本 SW 持有，页面 JS 拿不到（两个全局环境隔离），退出登录后服务端不再给。
async function getKeys(opts) {
  const o = opts || {};
  if (!o.force) {
    if (keyCache && nowMs() - keyCache.at < KEY_TTL) return keyCache;
    if (keyPending) return keyPending;
  }
  const base = o.base !== undefined ? o.base : BASE;
  const doFetch = o.fetchImpl || defaultFetch;
  const gen = cacheGen;
  const seq = ++keySeq;
  const pending = (async () => {
    const r = await doFetch(base + '/api/blob-key', {
      method: 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: { 'Content-Type': 'application/json' }, body: '{}'
    });
    if (!r.ok) {
      const e = new Error('blob-key ' + r.status);
      e.code = r.status === 401 ? 'auth' : 'key';
      throw e;
    }
    const d = await r.json();
    const raw = b64ToBytes(d.k);
    const key = await crypto.subtle.importKey('raw', raw, { name: 'AES-CTR' }, false, ['decrypt']);
    if (gen !== cacheGen) { const e = new Error('已退出登录'); e.code = 'auth'; throw e; }
    const out = {
      at: nowMs(), kid: d.kid, key: key,
      frame: d.f || DEFAULT_FRAME, cap: d.cap || DEFAULT_CAP
    };
    if (seq === keySeq) keyCache = out;   // 后发的 force 已经在路上时，这次的旧结果不许覆盖
    return out;
  })();
  keyPending = pending;
  try {
    return await pending;
  } finally {
    if (keyPending === pending) keyPending = null;   // 别把后一次 force 的 pending 误清掉
  }
}

// 元数据（真实大小 + 真实 mime）也是加密的：网络上只有一段 base64 密文，
// 不会出现 video/mp4 这种字面量。
async function getMeta(opts) {
  const o = opts || {};
  const base = o.base !== undefined ? o.base : BASE;
  const doFetch = o.fetchImpl || defaultFetch;
  const gen = cacheGen;
  const cacheKey = o.channel + ':' + o.msg + ':' + (o.username || '') + ':' + (o.q || 0);
  const hit = metaCache.get(cacheKey);
  if (!o.noCache && hit && nowMs() - hit.at < META_TTL) return hit;
  let keys = null;
  let meta = null;
  // 冷启动时不要先等密钥再发元数据请求：/api/blob-key 和 /api/blob-meta 服务端都只认登录 cookie，
  // 互不依赖。串行的话每多一次往返就是手机上一段白等（SW 闲置被回收后点播放特别明显）。
  // 两条一起拉起，拿到响应再用密钥解密。
  let keysP = getKeys(o);
  let metaP = null;
  for (let attempt = 0; attempt < 2; attempt++) {
    if (!metaP) {
      metaP = doFetch(base + '/api/blob-meta', {
        method: 'POST', credentials: 'same-origin', cache: 'no-store',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ c: o.channel, m: o.msg, u: o.username || null, q: o.q || null })
      });
      // 密钥先失败时这条还在飞：先接住它的异常，别在 Node 里变成未处理的 rejection
      metaP.catch(function () { /* 下面 await 会再抛出来 */ });
    }
    const pair = await Promise.all([keysP, metaP]);
    keys = pair[0];
    const r = pair[1];
    keysP = null;
    metaP = null;
    if (!r.ok) {
      // 被 Cloudflare 拦下时也可能是一页 HTML：把状态码带出去，页面上能看出是哪一层挂了。
      const e = new Error('blob-meta http ' + r.status);
      e.code = r.status === 401 ? 'auth' : (r.status === 404 ? 'nf' : 'http');
      throw e;
    }
    const d = await r.json();
    try {
      const pt = await aesCtrDecrypt(b64ToBytes(d.d), b64ToBytes(d.iv), 0, keys.key);
      meta = JSON.parse(new TextDecoder().decode(pt));
      break;
    } catch (err) {
      // 解出来不是 JSON：基本只可能是服务端重启换了密钥（SW 里还是旧钥匙）。
      // 重取一次密钥、重发一次元数据请求再试，不行就真报错。
      if (attempt === 0) {
        keysP = getKeys({ base: base, fetchImpl: doFetch, force: true });
        keysP.catch(function () { /* 由下面的 await 接住 */ });
        continue;
      }
      throw err;
    }
  }
  const out = {
    at: nowMs(), size: meta.s, mime: meta.t || 'video/mp4',
    frame: meta.f || keys.frame, cap: keys.cap
  };
  if (gen !== cacheGen) { const e = new Error('已退出登录'); e.code = 'auth'; throw e; }
  if (metaCache.size > 50) metaCache.clear();
  metaCache.set(cacheKey, out);
  notifyProgress(true);   // 元数据到了：告诉页面“还在动”，把起播超时重新算
  return out;
}

// ---------- 2.5.31：段预取 + 内存帧缓存 ----------
// 以前一段（2MB）下完才去要下一段，中间没有任何预取，吞吐略低于码率缓冲就永远攒不起来。
// 现在：同时保持 PREFETCH 段在下载（当前段 + 下一段），下一段在后台下好，轮到它直接解出来给 <video>。
// 解好的整帧（512KB 明文）放进 SW 内存 LRU（FRAME_CACHE_MAX），回看、重开同一个视频直接用，不再找 Telegram 要。
// 只放内存：不用 Cache Storage——那会把解密后的明文写到磁盘上，和加密流的初衷相反。
// SW 被系统回收 / 退出登录时缓存一起没了。
const PREFETCH = 2;                         // 同时在下载的段数（每段服务端仍 ≤ cap）
const FRAME_CACHE_MAX = 128 * 1024 * 1024;  // 内存帧缓存上限
const frameCache = new Map();               // "c:m:u:q:总大小:帧号" -> Uint8Array（整帧明文），Map 顺序即 LRU 顺序
let frameCacheBytes = 0;
const frameInflight = new Map();            // 帧键 -> {promise, resolve, reject}：同一帧只下一次，后到者等它

function fcKey(ctx, idx) {
  // 键里带文件总大小：消息被编辑换了视频文件（大小变了）就不会命中旧帧混播
  return ctx.channel + ':' + ctx.msg + ':' + (ctx.username || '') + ':' + (ctx.q || '') + ':' + (ctx.total || 0) + ':' + idx;
}
function frameDefer(k) {
  let d = frameInflight.get(k);
  if (d) return d;
  d = { gen: cacheGen };
  d.promise = new Promise(function (res, rej) { d.resolve = res; d.reject = rej; });
  d.promise.catch(function () { /* 没人等的时候别变成未处理 rejection */ });
  frameInflight.set(k, d);
  return d;
}
function frameSettle(k, data, err, gen) {
  const d = frameInflight.get(k);
  if (!d) return;
  // 旧代次（退出登录前）的下载不许 settle 新代次的等待者：帧键相同但账号已换，
  // 把旧明文喂给新会话就是串号。gen 由 startSegment 传入它启动时的代次。
  if (gen !== undefined && d.gen !== gen) return;
  frameInflight.delete(k);
  if (err) d.reject(err); else d.resolve(data);
}
function fcGet(k) {
  const v = frameCache.get(k);
  if (!v) return null;
  frameCache.delete(k); frameCache.set(k, v);   // 挪到最新
  return v;
}
function fcPut(k, v) {
  if (frameCache.has(k)) return;
  frameCache.set(k, v);
  frameCacheBytes += v.length;
  while (frameCacheBytes > FRAME_CACHE_MAX && frameCache.size) {
    const first = frameCache.entries().next().value;
    frameCache.delete(first[0]);
    frameCacheBytes -= first[1].length;
  }
}
function fcClear() {
  frameCache.clear(); frameCacheBytes = 0;
  // 等待者必须叫醒报错：只 clear 的话他们的 promise 永远不 settle，播放器挂死转圈。
  const e = new Error('已退出登录'); e.code = 'auth';
  for (const d of frameInflight.values()) { try { d.reject(e); } catch (e2) { /* 忽略 */ } }
  frameInflight.clear();
}

// 在后台下载一段（帧号 fs..fe，整帧对齐），解出一帧就放进 seg.frames 并叫醒等着的消费者。
// 每段用自己的 ctx 副本：两段同时在下时 lastBase（auto 拉黑用）不会互相覆盖。
// 中途断了原位补一次（规则同以前：abort/auth/nf 不补；只有 auto 才拉黑断掉的域名）。
function startSegment(ctx, state, fs, fe, F, fileEnd) {
  const gen = cacheGen;
  const seg = { fs: fs, fe: fe, frames: [], done: false, err: null, waiters: [] };
  for (let i = fs; i <= fe; i++) frameDefer(fcKey(ctx, i));   // 先占位：别的请求要同一帧就等这里，不重复下
  const wake = function () { const w = seg.waiters; seg.waiters = []; for (const f of w) f(); };
  const sctx = Object.assign({}, ctx);
  (async function () {
    let retried = false;
    for (;;) {
      const s = (fs + seg.frames.length) * F;
      const e = Math.min(fe * F + F - 1, fileEnd);
      if (s > e) break;
      try {
        for await (const chunk of segmentPlaintext(sctx, state, s, e)) {
          const idx = fs + seg.frames.length;
          seg.frames.push(chunk);
          // 只缓存完整的帧（或文件真正的最后一帧），半帧不进缓存；退出登录后（gen 变了）不许回填
          if (gen === cacheGen && (chunk.length === F || (ctx.total > 0 && idx * F + chunk.length === ctx.total))) fcPut(fcKey(ctx, idx), chunk);
          frameSettle(fcKey(ctx, idx), chunk, null, gen);
          wake();
        }
        break;
      } catch (err) {
        let stop = false;
        if (err && err.code === 'abort') stop = true;
        else if (ctx.signal && ctx.signal.aborted) { err = abortError(); stop = true; }
        else if (retried || (err && (err.code === 'auth' || err.code === 'nf' || err.code === 'na' || err.code === 'off'))) stop = true;
        if (stop) { seg.err = err; break; }
        retried = true;
        if (err && err.code === 'flood') {
          // Telegram 限流：等 3 秒再原位重试一次，立刻重发只会再撞限流
          await new Promise(function (r) { setTimeout(r, 3000); });
          if (ctx.signal && ctx.signal.aborted) { seg.err = abortError(); break; }
        }
        const st = cdnState;
        if (st && st.pxs === 'auto' && cdnList(st).length > 1) cdnBad.set(sctx.lastBase || '', nowMs() + CDN_COOLDOWN);
      }
    }
  })().catch(function (e) { if (!seg.err) seg.err = e; }).then(function () {
    seg.done = true;
    // 没下到的帧把等着的人叫醒报错（他们会自己补下），别让 promise 永远挂着
    for (let i = fs + seg.frames.length; i <= fe; i++) frameSettle(fcKey(ctx, i), null, seg.err || new Error('加密帧流提前结束'), gen);
    wake();
  });
  return seg;
}

// 从服务端把 [start, end] 这段明文按帧产出给 <video>（pull 一次给一帧，天然背压）。
// 先看内存帧缓存；没缓存的连续帧切成段：每次响应第一段 2MB（起播/拖动后出画面快），
// 后面每段用服务端上限 cap（默认 8MB）。同时保持 PREFETCH 段在下载。
async function* framePlaintext(ctx) {
  const state = { keys: await getKeys(ctx) };
  const F = (state.keys && state.keys.frame) || DEFAULT_FRAME;
  const CAP = Math.max(F, (state.keys && state.keys.cap) || DEFAULT_CAP);
  const fileEnd = ctx.total > 0 ? ctx.total - 1 : ctx.end;
  const f0 = Math.floor(ctx.start / F), f1 = Math.floor(ctx.end / F);
  // 先排好计划：缓存命中的帧直接拿引用（之后被挤出 LRU 也不影响这次），没命中的按段切
  const plan = [];
  for (let f = f0; f <= f1; ) {
    const hit = fcGet(fcKey(ctx, f));
    if (hit) { plan.push({ idx: f, data: hit }); f++; continue; }
    const infl = frameInflight.get(fcKey(ctx, f));
    if (infl) { plan.push({ idx: f, wait: infl.promise }); f++; continue; }   // 别的请求正在下这一帧，等它，不重复下
    const size = f === f0 ? Math.min(FIRST_SEG, CAP) : CAP;
    const maxN = Math.max(1, Math.floor(size / F));
    let fe = f;
    while (fe + 1 <= f1 && fe + 1 - f < maxN && !frameCache.has(fcKey(ctx, fe + 1)) && !frameInflight.has(fcKey(ctx, fe + 1))) fe++;
    plan.push({ seg: true, fs: f, fe: fe, task: null });
    f = fe + 1;
  }
  const segs = plan.filter(function (it) { return it.seg; });
  let started = 0;
  const startUpTo = function (n) {
    while (started < Math.min(n, segs.length)) {
      const it = segs[started++];
      it.task = startSegment(ctx, state, it.fs, it.fe, F, fileEnd);
    }
  };
  // 只裁出这次请求要的那部分
  const trim = function (data, idx) {
    const pos = idx * F;
    const a = Math.max(0, ctx.start - pos);
    const b = Math.min(data.length, ctx.end - pos + 1);
    return a === 0 && b === data.length ? data : data.subarray(a, b);
  };
  let segPos = 0;
  startUpTo(1);   // 先只开第一段：起播时别让预取和第一段抢带宽
  for (const it of plan) {
    if (!it.seg) {
      if (it.wait) {
        try { yield trim(await it.wait, it.idx); continue; }
        catch (e) {
          if (ctx.signal && ctx.signal.aborted) throw abortError();
          if (e && e.code === 'auth') throw e;   // fcClear/退出登录叫醒的：别再自己补下
          // 等的那次失败了：这一帧自己补下（单帧一段，startSegment 里还有一次原位重试）
          const t = startSegment(ctx, state, it.idx, it.idx, F, fileEnd);
          while (!t.frames.length && !t.done) await new Promise(function (r) { t.waiters.push(r); });
          if (!t.frames.length) throw t.err || new Error('加密帧流提前结束');
          yield trim(t.frames[0], it.idx);
          continue;
        }
      }
      yield trim(it.data, it.idx); continue;
    }
    const t = it.task;
    let k = 0;
    for (;;) {
      if (k < t.frames.length) {
        const out = trim(t.frames[k], it.fs + k);
        k++;
        startUpTo(segPos + PREFETCH);   // 第一帧到了再开下一段预取
        yield out;
        continue;
      }
      if (t.done) { if (t.err) throw t.err; break; }
      await new Promise(function (r) { t.waiters.push(r); });
    }
    if (k < it.fe - it.fs + 1) throw new Error('加密帧流提前结束');
    it.task = null;   // 放掉这段的引用（帧还在 LRU 里）
    segPos++;
    startUpTo(segPos + PREFETCH);
  }
}

function blobInit(ctx, body) {
  const init = {
    method: 'POST', credentials: 'same-origin', cache: 'no-store',
    headers: { 'Content-Type': 'application/json' }, body: body
  };
  // 浏览器取消这条响应时，这个 signal 会把还没下载完的 POST 一起掐掉
  if (ctx.signal) init.signal = ctx.signal;
  return init;
}

function abortError() {
  const e = new Error('已取消');
  e.code = 'abort';
  return e;
}

// 一段（不超过 cap）的明文：一次 POST /api/blob，边读边解边 yield。
// 只有「自动选择（auto）」才换域名：主域名失败就拉黑 60 秒、当场依次换 CDN，最后一定回退到主域名。
// 直连（off）、节点、指定 CDN（c:<id>）失败就把错误抛上去——绝不偷着换线路，也不往 cdnBad 里
// 写东西（否则同一个指定 CDN 在 60 秒里会被当成坏的，等于偷偷换掉用户的选择）。
async function* segmentPlaintext(ctx, state, start, end) {
  const want = end - start + 1;
  const body = JSON.stringify({ c: ctx.channel, m: ctx.msg, u: ctx.username || null, q: ctx.q || null, o: start, e: end });
  await ensureCdnState();   // SW 闲置被系统回收过：先把上次的 CDN 配置读回来，再挑域名
  const st = cdnState;
  const multi = (st && st.pxs === 'auto') && cdnList(st).length > 1;   // 只有 auto 且有备选域名才需要换
  const tried = [];
  let base = '';
  if (multi) { const b = cdnPick(st, null); base = b === null ? '' : b; }
  else base = cdnList(st)[0] || '';   // 指定 c:<id> 时直接用它的域名，不经过 cdnBad
  // 记下这段用的域名：中途断了、auto 要拉黑它时得知道是谁（framePlaintext 里用）
  ctx.lastBase = base;
  let resp = null;
  let kidRetried = false;
  for (;;) {
    let r = null;
    let err = null;
    try {
      // 连接超时：域名挂住不报错也不返回时，10 秒掐掉按 net 走换域名/重试，别一直转圈
      const init = cdnInit(ctx, base, body);
      let timer = null, ctrl = null;
      if (typeof AbortController === 'function') {
        ctrl = new AbortController();
        if (ctx.signal) {
          if (ctx.signal.aborted) throw abortError();
          ctx.signal.addEventListener('abort', function () { try { ctrl.abort(); } catch (e) { /* 忽略 */ } }, { once: true });
        }
        timer = setTimeout(function () { try { ctrl.abort(); } catch (e) { /* 忽略 */ } }, BLOB_CONNECT_TIMEOUT_MS);
        init.signal = ctrl.signal;
      }
      try {
        r = await ctx.fetchImpl(cdnUrl(ctx, base, '/api/blob'), init);
      } finally {
        if (timer) clearTimeout(timer);
        // 响应头到了就把超时控制器摘掉：读流阶段用 ctx.signal + stall 看门狗管，别误掐正常下载
        if (ctrl && ctx.signal) { /* ctx.signal 已通过上面的监听转发，保留即可 */ }
      }
    } catch (e) {
      if (ctx.signal && ctx.signal.aborted) throw abortError();
      err = new Error('blob 请求失败：' + String((e && e.message) || e));
      err.code = 'net';
    }
    if (r) {
      const hst = r.headers.get('X-Blob-S');
      const kid = r.headers.get('X-Blob-Kid');
      // 服务端重启过（密钥换了）：重新取一次密钥再开一次，不用让用户重进页面
      if (kid && kid !== state.keys.kid && !kidRetried) {
        kidRetried = true;
        try { await r.body.cancel(); } catch (e) { /* 忽略 */ }
        state.keys = await getKeys({ base: ctx.base, fetchImpl: ctx.fetchImpl, force: true });
        continue;
      }
      // 光看 X-Blob-S 不够：被 Cloudflare 拦下时拿到的是 502/524 的 HTML 页或质询页，
      // 既不是 200 也没有 X-Blob-S。绝不能把那种 HTML 当成 4 字节帧长去解析（会解出天量垃圾）。
      if (!r.ok || !hst) {
        try { await r.body.cancel(); } catch (e) { /* 忽略 */ }
        err = new Error('blob http ' + r.status + (hst ? ' ' + hst : ' 无 X-Blob-S'));
        err.code = r.status === 401 ? 'auth' : 'http';
      } else if (hst !== 'ok') {
        try { await r.body.cancel(); } catch (e) { /* 忽略 */ }
        err = new Error('blob ' + hst);
        // flood=Telegram 限流（可重试）、off=加密流已关闭、na=这条消息没有媒体（后两者永久失败），
        // 全映射成 nf 会让上层当“视频不存在”直接放弃，限流时明明等一下就能播。
        err.code = hst === 'auth' ? 'auth' : hst === 'flood' ? 'flood'
          : hst === 'off' ? 'off' : hst === 'na' ? 'na' : 'nf';
        // 都是后端状态、和域名无关：换域名也一样，不用白跑（auto 也不换）
        throw err;
      } else if (!r.headers.get('X-Blob-N') || b64ToBytes(r.headers.get('X-Blob-N')).length !== 8) {
        // 缺 nonce 绝不能拿全零凑：同密钥+同 nonce 会复用 keystream。按坏响应处理，走换域名/重试
        try { await r.body.cancel(); } catch (e) { /* 忽略 */ }
        err = new Error('blob 缺 X-Blob-N');
        err.code = 'http';
      } else {
        resp = r;
      }
    }
    // 拿到能用的响应：不管是不是第一跳、不管 base 是 CDN 还是主域名，都告诉页面实际走的哪个域名。
    // 页面每次起播都会先把角标上的域名清空（tgCdnActive = ''），只靠失败分支发通知的话，
    // 选中的 CDN 第一次就成功时角标永远看不到“· 经 xxx”；切回 off 时老名字也会一直留着。
    if (resp) { notifyCdn(base); notifyProgress(true); break; }
    // 不是「自动选择」：不换线路，直接把这个错误抛上去（下一次仍走同一个域名）
    if (!multi) throw err;
    // 这个域名不行：拉黑 60 秒，换下一个（试过的不再试）；实在没得换就拿主域名再试一次，最后才报错。
    cdnBad.set(base, nowMs() + CDN_COOLDOWN);
    tried.push(base);
    let nb = cdnPick(st, tried);
    if (nb === null && base) nb = '';   // 候选都试过了：主域名哪怕是刚失败的那个，也再给它一次机会
    if (nb === null) throw err;
    base = nb;
    ctx.lastBase = base;
    notifyCdn(base);
  }
  if (!resp.body) throw new Error('blob 没有响应体');
  const keys = state.keys;
  const F = keys.frame || DEFAULT_FRAME;
  // 本次响应的 nonce（服务端每次随机给一个，跟着响应头走）：AES-CTR 绝对不能复用 keystream
  const nonce = b64ToBytes(resp.headers.get('X-Blob-N'));   // 上面已校验存在且 8 字节
  const frame0 = Math.floor(start / F);
  let pos = frame0 * F;                       // 当前帧在文件里的明文起点（16 的倍数）
  let skip = start - pos;                     // 第一帧前面要裁掉的字节（起点没有 16 对齐时 > 0）
  const reader = resp.body.getReader();
  let carry = new Uint8Array(0);
  function aborted() { return !!(ctx.signal && ctx.signal.aborted); }
  // 从流里精确取 n 个字节（跨 chunk 拼），取不够说明连接提前断了
  async function take(n) {
    while (carry.length < n) {
      if (aborted()) throw abortError();
      let r;
      try {
        // stall 看门狗：60 秒没字节才掐掉（慢播放帧间隔大，别 30 秒就误杀），按断流走原位重试/换域名
        let stallTimer = null;
        try {
          r = await Promise.race([
            reader.read(),
            new Promise(function (_, rej) {
              stallTimer = setTimeout(function () {
                const e = new Error('加密帧流超时无数据'); e.code = 'net'; rej(e);
              }, BLOB_STALL_TIMEOUT_MS);
            })
          ]);
        } finally { if (stallTimer) clearTimeout(stallTimer); }
      } catch (e) {
        if (aborted()) throw abortError();
        if (e && e.code === 'net') { try { await reader.cancel(); } catch (e2) { /* 忽略 */ } }
        throw e;
      }
      if (r.done) throw new Error('加密帧流提前结束');
      const v = r.value || new Uint8Array(0);
      carry = carry.length ? concatBytes(carry, v) : new Uint8Array(v);
    }
    const out = carry.length === n ? carry : carry.subarray(0, n);
    carry = carry.subarray(n);
    return out;
  }
  try {
    let produced = 0;
    let first = true;
    while (produced < want) {
      const hdr = await take(4);
      const len = readBe32(hdr, 0);
      if (len <= 0 || len > F + 16) throw new Error('帧长度异常：' + len);
      const ct = await take(len);
      const pt = await aesCtrDecrypt(ct, nonce, pos / 16, keys.key);
      pos += pt.length;
      notifyProgress();   // 每解出一帧（节流 1.5s）：流在稳定传字节就别让页面当成卡死
      let data = pt;
      if (first) {
        first = false;
        if (skip > 0) {
          if (skip >= data.length) throw new Error('首帧比请求起点还短：' + data.length);
          data = data.subarray(skip);
        }
      }
      const n = Math.min(data.length, want - produced);
      if (n > 0) {
        produced += n;
        yield data.subarray(0, n);
      }
    }
  } finally {
    // 播够/被取消/出错都主动掐掉上游：服务端会因为连接断开停止从 Telegram 下载
    try { await reader.cancel(); } catch (e) { /* 忽略 */ }
  }
}

// 组装给 <video> 的响应：对浏览器来说这就是一个正常的 206 视频响应，
// 但它只在浏览器内部存在，一个字节都没出网。
async function buildMediaResponse(opts) {
  const o = opts || {};
  const base = o.base !== undefined ? o.base : BASE;
  const doFetch = o.fetchImpl || defaultFetch;
  const meta = await getMeta({ base: base, fetchImpl: doFetch, channel: o.channel, msg: o.msg, username: o.username, q: o.q, noCache: o.noCache });
  const total = meta.size;
  if (!(total > 0)) return new Response('', { status: 404 });
  const rg = parseRange(o.rangeHeader, total, meta.cap);
  if (!rg.ok) {
    return new Response('', {
      status: 416, headers: { 'Content-Range': 'bytes */' + total, 'Accept-Ranges': 'bytes' }
    });
  }
  const ctx = {
    base: base, fetchImpl: doFetch, channel: o.channel, msg: o.msg, username: o.username, q: o.q,
    total: total, start: rg.start, end: rg.end, signal: null
  };
  // 真实浏览器会主动取消这条流（Chrome 读完 moov 就取消、拖进度条、关掉播放器），
  // 取消时得把还没下完的那个 POST /api/blob 一起 abort：否则旧请求会一直占着服务端的
  // _download_sem 并发槽，连开几个视频就把名额占完，后面全部卡死。
  let abortCtrl = null;
  if (typeof AbortController === 'function') {
    try { abortCtrl = new AbortController(); ctx.signal = abortCtrl.signal; } catch (e) { abortCtrl = null; }
  }
  const gen = framePlaintext(ctx);
  const stream = new ReadableStream({
    async pull(controller) {
      try {
        const r = await gen.next();
        if (r.done) controller.close();
        else controller.enqueue(r.value);
      } catch (e) {
        // 读流中途出的错（上游断流、502/524 被拦成 HTML、帧长异常、服务端重启…）
        // 必须报给页面，否则角标上只剩“🔒 加密传输”，看不出到底哪一层挂了。
        // 用户拖进度条 / 关播放器导致的 abort 不算错误，绝不能拿它去覆盖角标。
        const aborted = (e && e.code === 'abort') || !!(ctx.signal && ctx.signal.aborted);
        if (!aborted) notifyPage((e && e.code) || 'stream', (e && e.message) || String(e));
        try { controller.error(e); } catch (e2) { /* 流已经关掉了 */ }
      }
    },
    cancel() {
      if (abortCtrl) { try { abortCtrl.abort(); } catch (e) { /* 忽略 */ } }
      try {
        const p = gen.return();
        // 正在等的 reader.read() 会因为 abort 而以 AbortError 结束，那个异常会落在
        // 这次 return 的 promise 上；有人接住它，就不会变成未处理的 rejection。
        if (p && typeof p.catch === 'function') p.catch(() => {});
      } catch (e) { /* 忽略 */ }
    }
  }, { highWaterMark: 4 });   // 队列里最多 4 帧（约 2MB），再多就等 <video> 取走，内存不会涨
  const headers = {
    'Content-Type': meta.mime || 'video/mp4',
    'Cache-Control': 'no-store',
    'Accept-Ranges': 'bytes',
    // 长度是确定的（就算得出来），写上它 Chrome 才不用“猜”：
    // 有些内核会校验 206 的长度与 Content-Range 是否一致，不给就报 payload length 不对。
    // 这个头只存在于浏览器内部，不上网。
    'Content-Length': String(rg.end - rg.start + 1)
  };
  if (rg.ranged) headers['Content-Range'] = 'bytes ' + rg.start + '-' + rg.end + '/' + total;
  return new Response(stream, { status: rg.ranged ? 206 : 200, headers: headers });
}

function resetCaches() {
  cacheGen++;          // 在飞的 getKeys/getMeta/分段下载完成后发现代次变了，不许把旧缓存写回来
  keySeq++;
  keyCache = null;
  keyPending = null;
  metaCache.clear();
  fcClear();   // 退出登录：解密后的明文帧一起清掉
}

// 页面发来的消息：退出网页登录（清缓存）、以及哈哈 🌐 里选的 CDN 走法（tg_cdn）。
// 会话密钥只在 SW 里（页面拿不到，也就删不掉），所以退出时只能由页面通知 SW 自己清：
// 换了账号还留着上一份 keyCache，就会出现“新账号的流拿旧钥匙去解”的情况。
// 抽成纯函数，Node 测试可以直接喂一个假 event。
function handleSwMessage(event) {
  if (!event || !event.data) return false;
  const d = event.data;
  if (d.type === 'tg_cdn') {   // { pxs, cdns, pt }：和哈哈里 pxBases() 同一套规则
    const prev = cdnState || {};
    cdnState = {
      pxs: String(d.pxs || 'off'),
      cdns: Array.isArray(d.cdns) ? d.cdns.filter(function (c) { return c && c.url; }) : [],
      pt: String(d.pt || '')
    };
    // 换了走法 / 换了票据 / 显式要求：清冷却，新选择要能立刻试（不然刚拉黑的域名 60 秒内不会被选）
    if (d.badReset || prev.pxs !== cdnState.pxs || prev.pt !== cdnState.pt) cdnBad.clear();
    cdnBooted = true;     // 页面推的是最新的，之后绝不能再拿缓存里的旧配置覆盖它
    saveCdnState();       // SW 闲置被杀掉后还能接着走这个域名
    return true;
  }
  if (d.type === 'badReset') { cdnBad.clear(); return true; }
  if (d.type !== 'tgweb-logout') return false;
  resetCaches();
  // 退出网页登录：CDN 走法和票据也一起清（票据对的是刚退出的那个会话），持久化的那份一并删掉，
  // 免得 SW 重启后又把上一个账号的票据读回来。下次登录哈哈会重新 tgSync() 推配置。
  cdnState = cdnStateDefault();
  cdnBad.clear();
  cdnBooted = true;
  dropCdnState();
  return true;
}

// 把“为什么播不出来”告诉页面：SW 控制台在手机上看不到，页面才能把原因显示出来。
function notifyPage(code, message) {
  postToClients({ type: 'tgweb-enc-error', code: code, message: message });
}

// ---------- Service Worker 接线 ----------
async function handleMedia(request) {
  await ensureCdnState();   // 新实例第一条 /media/ 就先把 CDN 配置读回来
  const url = new URL(request.url);
  const rest = url.pathname.slice((BASE + '/media/').length);
  const parts = rest.split('/');
  const channel = parseInt(parts[0], 10);
  const msg = parseInt(parts[1], 10);
  if (!isFinite(channel) || !isFinite(msg)) return new Response('', { status: 404 });
  const username = url.searchParams.get('username');
  const q0 = url.searchParams.get('q') || '';
  const q = /^[1-9][0-9]{0,19}$/.test(q0) ? q0 : '';   // 清晰度：低清版本文件 id（64 位，按字符串传，JS 数字会丢精度），空 = 原画
  try {
    const resp = await buildMediaResponse({
      channel: channel, msg: msg, username: username, q: q,
      rangeHeader: request.headers.get('range')
    });
    if (request.method === 'HEAD') {
      // 只需要头部：把刚建好的流取消掉，不要白占一条下载（HEAD 不发 body）
      try { if (resp.body) await resp.body.cancel(); } catch (e) { /* 忽略 */ }
      return new Response(null, { status: resp.status, headers: resp.headers });
    }
    return resp;
  } catch (e) {
    // 没登录就不再往下走：页面自己的 /api 调用会 401 并弹密码框
    if (e && e.code === 'auth') return new Response('', { status: 401 });
    // 浏览器自己取消了这条响应（拖进度条、关播放器、读完 moov 就撒手）：
    // 这是正常行为，不是“加密失败”，静默回一个 499 就行，绝不 notifyPage。
    if (e && e.code === 'abort') {
      return new Response('', { status: 499, headers: { 'X-Tgweb-Err': 'abort' } });
    }
    const code = String((e && e.code) || 'err');
    const message = String((e && e.message) || e);
    notifyPage(code, message);
    return new Response('', { status: 502, headers: { 'X-Tgweb-Err': code } });
  }
}

if (typeof self !== 'undefined' && typeof self.addEventListener === 'function' && self.registration) {
  self.addEventListener('install', function () {
    // 让新版本立刻进入 waiting -> active，用户不用关两次页面
    self.skipWaiting();
  });
  self.addEventListener('activate', function (event) {
    // 立刻接管已经打开的页面，第一次访问也不用再刷新一次
    event.waitUntil(self.clients.claim());
  });
  self.addEventListener('fetch', function (event) {
    const req = event.request;
    if (req.method !== 'GET' && req.method !== 'HEAD') return;
    let url;
    try { url = new URL(req.url); } catch (e) { return; }
    if (url.origin !== self.location.origin) return;
    if (!url.pathname.startsWith(BASE + '/media/')) return;
    event.respondWith(handleMedia(req));
  });
  // 页面退出网页登录时会 postMessage({type:'tgweb-logout'})：把会话密钥和元数据缓存清掉。
  self.addEventListener('message', function (event) {
    handleSwMessage(event);
    // tg_cdn / tgweb-logout 的 CacheStorage 写是异步的，算进这次消息的生命周期里：
    // 不然刚发完消息 SW 就被系统回收，那份持久化根本没落地，续播时又退回主域名。
    if (typeof event.waitUntil === 'function' && cdnPersist) {
      try { event.waitUntil(cdnPersist); } catch (e) { /* 忽略 */ }
    }
  });
}

// Node 里的自动化测试要直接调这些纯逻辑（浏览器里没有 module，这段会被忽略）
if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    ENC_VERSION: ENC_VERSION,
    DEFAULT_FRAME: DEFAULT_FRAME,
    DEFAULT_CAP: DEFAULT_CAP,
    CDN_COOLDOWN: CDN_COOLDOWN,
    b64ToBytes: b64ToBytes,
    readBe32: readBe32,
    counterBlock: counterBlock,
    parseRange: parseRange,
    aesCtrDecrypt: aesCtrDecrypt,
    getKeys: getKeys,
    getMeta: getMeta,
    buildMediaResponse: buildMediaResponse,
    framePlaintext: framePlaintext,
    segmentPlaintext: segmentPlaintext,
    startSegment: startSegment,
    fcClear: fcClear,
    getFrameCacheBytes: function () { return frameCacheBytes; },
    handleMedia: handleMedia,
    notifyPage: notifyPage,
    notifyCdn: notifyCdn,
    notifyProgress: notifyProgress,
    postToClients: postToClients,
    PROGRESS_MS: PROGRESS_MS,
    saveCdnState: saveCdnState,
    ensureCdnState: ensureCdnState,
    dropCdnState: dropCdnState,
    cdnStateDefault: cdnStateDefault,
    getCdnBooted: function () { return cdnBooted; },
    resetCaches: resetCaches,
    handleSwMessage: handleSwMessage,
    cdnList: cdnList,
    cdnPick: cdnPick,
    cdnUrl: cdnUrl,
    getCdnState: function () { return cdnState; },
    getCdnBad: function () { return cdnBad; }
  };
}
