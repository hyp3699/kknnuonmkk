#!/bin/bash
set -e
umask 077   # .env 等文件一建出来就只有自己能读，不留可读窗口
# 一键安装：Debian / Ubuntu，root 运行
# 用法：bash <(curl -fsSL https://raw.githubusercontent.com/hyp3699/kknnuonmkk/main/filer/tgweb/install.sh)
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  echo "用法：bash <(curl -fsSL https://raw.githubusercontent.com/hyp3699/kknnuonmkk/main/filer/tgweb/install.sh)"
  echo "  已安装过再跑一次就是更新：重新下载最新代码并重建，已有 .env 和 data 不会被覆盖。"
  echo "安装目录：\${TGWEB_DIR:-/root/telegram-stream}，已有 .env 不会被覆盖，改配置用 tg 命令。"
  echo "安装后必须绑定域名或有证书的 IP，不提供 HTTP 访问；证书要先放在 /root/cert/<域名或IP>/ 里，或用 TGWEB_DOMAIN 环境变量指定要绑的域名/IP。"
  exit 0
fi
# 代码只从哈哈仓库 hyp3699/kknnuonmkk 的 filer/tgweb 下载，不用 git，也不连别的仓库。
# 只覆盖代码文件，.env 和 data/（session）不动。install.sh 和 tg 里各有一份，改一处同步另一处。
# ---------- 安装目录防护 ----------
# TG_APP_DIR/TGWEB_DIR 写错时，卸载 rm -rf、更新覆盖代码都可能伤到系统目录。
# 系统目录和一级目录一律拒绝；删除/搬移前还必须确认目录里有 tgweb 标记文件。
# 路径归一化：去尾斜杠、折叠 // 和 .、解 ..（纯字符串，不碰文件系统）。
# 不归一化的话 /etc/、/root/../etc、//etc 都能绕过下面的系统目录判断。
_normalize_dir() {
  local p="$1" part out="" parts=()
  case "$p" in /*) ;; *) echo "$p"; return 0 ;; esac
  local IFS='/'
  read -ra parts <<< "$p"
  for part in "${parts[@]}"; do
    case "$part" in
      ''|.) ;;
      ..) out="${out%/*}" ;;
      *) out="$out/$part" ;;
    esac
  done
  echo "${out:-/}"
}
_is_system_dir() {
  local p
  p="$(_normalize_dir "$1")"
  case "$p" in
    /|/root|/etc|/home|/usr|/var|/opt|/bin|/sbin|/boot|/dev|/proc|/sys|/tmp|/lib|/lib64) return 0 ;;
  esac
  case "$p" in
    /*/*) return 1 ;;   # 至少两级，如 /root/telegram-stream
    *) return 0 ;;      # 一级目录或相对路径都不行
  esac
}
_is_tgweb_dir() { [ -f "$1/docker-compose.yml" ] && [ -f "$1/app.py" ]; }
# nginx 配置是不是 tgweb 的：tgweb-domain* 是自己的；sites-available/video 这种通用名
# 必须带 tgweb 特征（写了 tgweb/telegram-stream，或 server_name 和已绑域名一致）才许改/删，
# 免得误伤服务器上另一个反代本机端口的无关站点。
_nginx_is_tgweb() {
  case "$1" in */tgweb-domain.conf|*/tgweb-domain-*.conf) return 0 ;; esac
  grep -qiE 'tgweb|telegram-stream' "$1" 2>/dev/null && return 0
  local _dom=""
  if [ -f /etc/nginx/conf.d/tgweb-domain.conf ]; then
    _dom=$(awk '$1=="server_name"{sub(/;$/,"",$2); print $2; exit}' /etc/nginx/conf.d/tgweb-domain.conf 2>/dev/null)
  fi
  [ -n "$_dom" ] && grep -qE "server_name[^;]*[[:space:]]${_dom}([[:space:];]|$)" "$1" 2>/dev/null && return 0
  return 1
}
TG_RAW="${TG_RAW:-https://raw.githubusercontent.com/hyp3699/kknnuonmkk/main/filer/tgweb}"
TG_FILES=".env.example .gitignore Dockerfile README.md app.py docker-compose.yml index.html install.sh requirements.txt sw.js tg tg-domain.sh"
tg_fetch_code() {
  local dir="$1" tmp f prev newprev
  if _is_system_dir "$dir"; then
    echo "安装目录 $dir 是系统目录或一级目录，拒绝往里面写代码。检查 TG_APP_DIR/TGWEB_DIR。"
    return 1
  fi
  # 已有非空目录但不像 tgweb（没有 docker-compose.yml）：别把代码文件覆盖进别人的目录
  if [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ] && [ ! -f "$dir/docker-compose.yml" ]; then
    echo "$dir 里已有别的东西且不像 tgweb 安装目录，拒绝覆盖。换个目录或先手动处理。"
    return 1
  fi
  tmp="$(mktemp -d)" || return 1
  for f in $TG_FILES; do
    curl -fsSL --connect-timeout 10 --max-time 120 "$TG_RAW/$f?t=$(date +%s)" -o "$tmp/$f" || { echo "下载失败：$f，代码没动。"; rm -rf "$tmp"; return 1; }
  done
  mkdir -p "$dir/data" || { rm -rf "$tmp"; return 1; }
  # 更新前把现有代码备份到 .prev-code：构建失败时 tg_rollback_code 能整套换回去
  prev="$dir/.prev-code"
  if [ -f "$dir/app.py" ]; then
    newprev="$(mktemp -d "$dir/.prev.XXXXXX")" || { rm -rf "$tmp"; return 1; }
    for f in $TG_FILES; do [ -f "$dir/$f" ] && cp -f "$dir/$f" "$newprev/$f"; done
    rm -rf "$prev"
    mv "$newprev" "$prev"
  fi
  # 逐文件原子替换：先拷到同目录临时文件再 mv，断电/被杀也不会留下写一半的文件
  for f in $TG_FILES; do
    local _t
    _t="$(mktemp "$dir/.tmp.XXXXXX")" || { rm -rf "$tmp"; tg_rollback_code "$dir"; return 1; }
    if ! cp -f "$tmp/$f" "$_t" || ! mv -f "$_t" "$dir/$f"; then
      rm -f "$_t"; rm -rf "$tmp"; tg_rollback_code "$dir"; return 1
    fi
  done
  for f in $TG_FILES; do [ -f "$dir/$f" ] && chmod 644 "$dir/$f" 2>/dev/null; done
  chmod 755 "$dir/tg" "$dir/tg-domain.sh" "$dir/install.sh" 2>/dev/null
  rm -rf "$tmp" "$dir/.git"   # 以前 git clone 装的：去掉 .git，以后只从哈哈仓库更新
}
# 把 .prev-code 里的上一版代码换回去（更新构建失败时用），同样逐文件原子替换
tg_rollback_code() {
  local dir="$1" f _t
  [ -d "$dir/.prev-code" ] || return 1
  for f in $TG_FILES; do
    if [ ! -f "$dir/.prev-code/$f" ]; then
      rm -f "$dir/$f"   # 新版才有的文件：回滚后不许残留，免得新旧混跑
      continue
    fi
    _t="$(mktemp "$dir/.tmp.XXXXXX")" || return 1
    cp -f "$dir/.prev-code/$f" "$_t" && mv -f "$_t" "$dir/$f" || { rm -f "$_t"; return 1; }
  done
  # umask 077 下拷出来的文件默认 600：代码文件明确给 644、脚本 755，不然非 root 连 tg 命令都执行不了
  for f in $TG_FILES; do [ -f "$dir/$f" ] && chmod 644 "$dir/$f" 2>/dev/null; done
  chmod 755 "$dir/tg" "$dir/tg-domain.sh" "$dir/install.sh" 2>/dev/null
  # /usr/local/bin 里的 tg/tg-domain 也换回上一版（更新时先换的 bin，构建失败只回滚代码会新旧不一致）
  if [ -f "$dir/tg" ] && [ -d /usr/local/bin ]; then
    _t="$(mktemp /usr/local/bin/.tg.XXXXXX 2>/dev/null)" && cp "$dir/tg" "$_t" && chmod 755 "$_t" && mv -f "$_t" /usr/local/bin/tg || rm -f "$_t"
  fi
  if [ -f "$dir/tg-domain.sh" ] && [ -d /usr/local/bin ]; then
    _t="$(mktemp /usr/local/bin/.tg-domain.XXXXXX 2>/dev/null)" && cp "$dir/tg-domain.sh" "$_t" && chmod 755 "$_t" && mv -f "$_t" /usr/local/bin/tg-domain || rm -f "$_t"
  fi
  echo "已回滚到上一版代码（.prev-code）。"
}
DIR="${TGWEB_DIR:-/root/telegram-stream}"
if _is_system_dir "$DIR"; then
  echo "安装目录 $DIR 是系统目录或一级目录，拒绝安装。检查 TGWEB_DIR（至少两级，如 /root/telegram-stream）。"
  exit 1
fi
if [ "$(id -u)" != "0" ]; then
  echo "请用 root 运行。"
  exit 1
fi
if ! command -v apt-get >/dev/null 2>&1; then
  echo "只支持 Debian / Ubuntu（需要 apt）。"
  exit 1
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update
# python3：tg 改写 .env、校验密码、随机生成账号密码都要用（docker 镜像里有 python，宿主机上也要有）
apt-get install -y curl ca-certificates openssl python3
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL --connect-timeout 10 --max-time 120 https://get.docker.com | sh
fi
docker compose version >/dev/null 2>&1 || { echo "Docker Compose 未装好，请检查 Docker 安装。"; exit 1; }

# 取代码：已安装过（有 docker-compose.yml）再跑就是更新，直接覆盖代码文件，.env 和 data 不动；
# 目录里有别的东西但不像 tgweb 时先备份，再下载，并把旧 .env 和 data 拷回来
if [ -f "$DIR/docker-compose.yml" ]; then
  tg_fetch_code "$DIR" || { echo "下载失败，已停止，没有用旧代码继续构建，请检查网络后再试。"; exit 1; }
  echo "代码已更新到最新。"
elif [ -d "$DIR" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
  if _is_tgweb_dir "$DIR"; then
    tg_fetch_code "$DIR" || { echo "下载失败，已停止，没有用旧代码继续构建，请检查网络后再试。"; exit 1; }
    echo "代码已更新到最新。"
  else
    # 目录里是别的东西：先把新代码下到临时目录（下失败原目录原封不动），成功了再搬旧目录
    STAGE="$(mktemp -d "$(dirname "$DIR")/.tgweb-stage.XXXXXX")"
    tg_fetch_code "$STAGE" || { rm -rf "$STAGE"; echo "下载失败，旧目录没动。"; exit 1; }
    BACKUP="${DIR}.bak.$(date +%Y%m%d%H%M%S)-$$-$RANDOM"
    while [ -e "$BACKUP" ]; do BACKUP="${DIR}.bak.$(date +%Y%m%d%H%M%S)-$$-$RANDOM"; done
    mv "$DIR" "$BACKUP"
    if ! mv "$STAGE" "$DIR"; then
      mv "$BACKUP" "$DIR"   # 搬新目录失败就把旧的搬回来，不让服务停摆在半路
      echo "安装目录切换失败，旧目录已还原。"
      exit 1
    fi
    [ -f "$BACKUP/.env" ] && cp "$BACKUP/.env" "$DIR/.env"
    [ -d "$BACKUP/data" ] && mkdir -p "$DIR/data" && cp -r "$BACKUP/data/." "$DIR/data/" 2>/dev/null || true
    echo "旧目录已备份到 $BACKUP"
  fi
else
  tg_fetch_code "$DIR" || exit 1
fi

# 装 tg 快捷命令和域名工具
_bin_tmp="$(mktemp /usr/local/bin/.tg.XXXXXX)"; cp "$DIR/tg" "$_bin_tmp"; chmod 755 "$_bin_tmp"; mv -f "$_bin_tmp" /usr/local/bin/tg
_bin_tmp="$(mktemp /usr/local/bin/.tg-domain.XXXXXX)"; cp "$DIR/tg-domain.sh" "$_bin_tmp"; chmod 755 "$_bin_tmp"; mv -f "$_bin_tmp" /usr/local/bin/tg-domain
# tg 默认目录就是 /root/telegram-stream；装到别的目录时用 TG_APP_DIR 指向它
if [ "$DIR" != "/root/telegram-stream" ]; then
  echo "注意：tg 默认目录是 /root/telegram-stream，你装在 $DIR，请用 TG_APP_DIR=$DIR tg"
fi

# ---------- 网页账号 / 密码：随机生成 ----------
# 和 tg 里的 gen_auth_value 一模一样（改一处就要同步另一处，tests/test_web_auth.py 会直接比对函数体）。
# 12-24 位，数字 / 小写 / 大写 / 特殊符号各至少一个；
# 符号只用 .env 里安全、手机键盘好打的 !@%^&*-_=+.,:?~——
# docker compose 解析无引号的 .env 会把 $ # ' " \ 和空白认错，写进去和实际值就不一致了。
gen_auth_value() {
  python3 - << 'PY'
import secrets
SYMBOLS = "!@%^&*-_=+.,:?~"
LOWER = "abcdefghijklmnopqrstuvwxyz"
UPPER = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
DIGITS = "0123456789"
ALL = LOWER + UPPER + DIGITS + SYMBOLS
n = 12 + secrets.randbelow(13)          # 12..24 位，每次都不一样
chars = [secrets.choice(LOWER), secrets.choice(UPPER), secrets.choice(DIGITS), secrets.choice(SYMBOLS)]
chars += [secrets.choice(ALL) for _ in range(n - 4)]
secrets.SystemRandom().shuffle(chars)   # 四类必选位不能固定排在前四位
print("".join(chars))
PY
}

# 手工输入的账号/密码里有没有 .env 认错的字符（$ # ' " \ 和空白）；有就返回 0。
_bad_env_char() {
  # 值走环境变量不走 argv：密码不出现在 ps 里
  VAL="$1" python3 -c 'import os,sys; v=os.environ.get("VAL",""); bad=[chr(36),chr(35),chr(39),chr(34),chr(92)]; sys.exit(0 if any(c in v for c in bad) or any(c.isspace() for c in v) else 1)'
}

# 各退出分支统一打印刚生成的账号密码（或提示去 tg show-auth 看已有值）
_show_new_auth() {
  if [ "$NEW_ENV" = "1" ]; then
    if [ -n "$NEW_USER" ]; then echo "网页账号（刚生成的，请记下来）：$NEW_USER"; else echo "网页账号：用你刚才填的那个（忘了就用 tg show-auth 查看）。"; fi
    if [ -n "$NEW_PW" ]; then echo "网页密码（刚生成的，请记下来）：$NEW_PW"; else echo "网页密码：用你刚才填的那个（忘了就用 tg show-auth 查看）。"; fi
  else
    echo "网页账号密码：已有 .env 的不变，用 tg show-auth 在服务器终端查看。"
  fi
}

# .env：已有就不动，没有就新建
NEW_ENV=0
NEW_PW=""
NEW_USER=""
if [ ! -f "$DIR/.env" ]; then
  NEW_ENV=1
  API_ID="${TG_API_ID:-}"
  API_HASH="${TG_API_HASH:-}"
  WEB_USER="${WEB_USERNAME:-}"
  WEB_PW="${WEB_PASSWORD:-}"
  if [ -t 0 ] && [ -z "$API_ID" ]; then
    read -r -p "api_id（纯数字，回车跳过，装完再用 tg set-id 补）： " API_ID || true
  fi
  if [ -t 0 ] && [ -z "$API_HASH" ]; then
    read -r -s -p "api_hash（输入不显示，回车跳过，装完再用 tg set-hash 补）： " API_HASH || true
    echo ""
  fi
  if [ -t 0 ] && [ -z "$WEB_USER" ]; then
    read -r -p "网页账号（回车自动生成 12-24 位随机账号）： " WEB_USER || true
  fi
  if [ -t 0 ] && [ -z "$WEB_PW" ]; then
    read -r -s -p "网页密码（输入不显示，回车自动生成 12-24 位随机密码）： " WEB_PW || true
    echo ""
  fi
  if [ -n "$API_ID" ] && ! [[ "$API_ID" =~ ^[0-9]+$ ]]; then
    echo "api_id 不是纯数字，已先留空（装完用 tg set-id 补正确的）。"
    API_ID=""
  fi
  if [ -n "$API_HASH" ] && _bad_env_char "$API_HASH"; then
    echo "api_hash 含美元符、井号、引号、空格或反斜杠，写进 .env 会被认错或注入，已先留空（装完用 tg set-hash 补）。"
    API_HASH=""
  fi
  if [ -z "$API_ID" ]; then API_ID="0"; fi
  if [ -z "$API_HASH" ]; then API_HASH="placeholder"; fi
  if [ -n "$WEB_USER" ] && _bad_env_char "$WEB_USER"; then
    echo "提供的网页账号含美元符、井号、引号、空格或反斜杠，.env 会被 docker compose 认错，已改成自动生成的安全账号。"
    WEB_USER=""
  fi
  if [ -z "$WEB_USER" ]; then
    WEB_USER="$(gen_auth_value)"
    if [ -z "$WEB_USER" ]; then echo "生成随机网页账号失败（检查 python3 是否可用）。"; exit 1; fi
    NEW_USER="$WEB_USER"
  fi
  if [ -z "$WEB_PW" ]; then
    WEB_PW="$(gen_auth_value)"
    if [ -z "$WEB_PW" ]; then echo "生成随机网页密码失败（检查 python3 是否可用）。"; exit 1; fi
    NEW_PW="$WEB_PW"
  elif _bad_env_char "$WEB_PW"; then
    echo "提供的网页密码含美元符、井号、引号、空格或反斜杠，.env 会被 docker compose 认错，已改成自动生成的安全密码。"
    WEB_PW="$(gen_auth_value)"
    if [ -z "$WEB_PW" ]; then echo "生成随机网页密码失败（检查 python3 是否可用）。"; exit 1; fi
    NEW_PW="$WEB_PW"
  fi
  WEB_PATH="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
  if [ "${#WEB_PATH}" != "24" ]; then WEB_PATH="$(openssl rand -hex 12)"; fi
  printf 'TG_API_ID=%s\nTG_API_HASH=%s\nWEB_USERNAME=%s\nWEB_PASSWORD=%s\nWEB_PATH=%s\n' "$API_ID" "$API_HASH" "$WEB_USER" "$WEB_PW" "$WEB_PATH" > "$DIR/.env"
  chmod 600 "$DIR/.env"
else
  echo "已有 .env，保留不动，改配置用 tg 命令。"
  chmod 600 "$DIR/.env" 2>/dev/null || true   # 老版本留下的 .env 可能权限过宽，顺手收紧
  # 老版本升级上来的 .env 里只有 WEB_PASSWORD：不用改也能继续用（登录页账号留空），只提醒一句
  if grep -q '^WEB_PASSWORD=' "$DIR/.env" 2>/dev/null && ! grep -q '^WEB_USERNAME=' "$DIR/.env" 2>/dev/null; then
    echo "提示：新版支持网页账号。你现在只设了密码——登录页账号留空、只填密码就能进；想加个账号就运行 tg reset-auth（直接回车会自动生成）。"
  fi
  if ! grep -q "^WEB_PATH=" "$DIR/.env" 2>/dev/null; then
    _NP="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
    if [ "${#_NP}" = "24" ]; then
      printf 'WEB_PATH=%s\n' "$_NP" >> "$DIR/.env"
      echo "已有 .env 里没有访问路径，已自动生成一个24位路径，完整地址见绑定后的提示，或用 tg show-path 查看。"
    fi
  fi
fi

# 容器以非 root 用户（10001）跑：data 属主转过去 session 才读得到（入口脚本也会兜底 chown）
chown -R 10001:10001 "$DIR/data" 2>/dev/null || true
if ! (cd "$DIR" && docker compose up -d --build); then
  echo "构建失败，正在回滚到上一版代码并重新构建…"
  if tg_rollback_code "$DIR"; then
    (cd "$DIR" && docker compose up -d --build) && echo "已回滚并恢复上一版服务。" || echo "回滚后重建也失败，请看 docker compose logs。"
  else
    echo "没有上一版代码可回滚（首次安装），请看上面的构建日志。"
  fi
  _show_new_auth
  exit 1
fi
sleep 5
docker compose -f "$DIR/docker-compose.yml" ps
# 健康检查必须带 WEB_PATH：app 的中间件对不带访问路径的 / 直接回 404，
# 以前这里裸 curl /，新装（一定会生成 WEB_PATH）永远报“启动检查失败”，其实服务是好的。
_HEALTH_PATH="$(grep -E '^WEB_PATH=' "$DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '[:space:]')"
case "$(grep -E '^WEB_PATH_ENABLED=' "$DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '[:space:]' | tr 'A-Z' 'a-z')" in
  0|false|off|no) _HEALTH_PATH="" ;;
esac
if [ -n "$_HEALTH_PATH" ]; then
  _HEALTH_URL="http://127.0.0.1:9393/$_HEALTH_PATH"
else
  _HEALTH_URL="http://127.0.0.1:9393/"
fi
if curl -fsS --connect-timeout 5 --max-time 10 "$_HEALTH_URL" >/dev/null 2>&1; then
  echo "服务已启动。"
else
  echo "服务启动检查失败（检查的是 $_HEALTH_URL），请在 $DIR 里看 docker compose logs。"
fi
# 9393 只绑回环，不直接对公网开放；不提供 HTTP 访问：安装后必须绑定域名或有证书的 IP，走 HTTPS 才能进应用
# 旧的 HTTP 反代必须删掉，否则 HTTPS 会被 HTTP 明文绕过
rm -f /etc/nginx/conf.d/tgweb.conf
if ! command -v nginx >/dev/null 2>&1; then
  apt-get install -y nginx 2>/dev/null || true
fi
# 已有 HTTPS 站点（tg domain 绑过的域名，或原来 IP 的 HTTPS 站）就保留不动，不用重新绑
# 注意不能用两个跨文件的 grep 拼结果：一个文件有 443、另一个文件反代 9393，
# 拼起来也会误判成“已有 tgweb 的 HTTPS 站”，然后直接退出不绑定，实际上 tgweb 根本没对外。
# 默认端口从 8000 改成了 9393：旧版生成的 tgweb 反代配置一并改过去，否则保留下来的 HTTPS 站点会连不上。
for _f in /etc/nginx/conf.d/tgweb-domain.conf /etc/nginx/conf.d/tgweb-domain-*.conf /etc/nginx/sites-available/video; do
  [ -f "$_f" ] || continue
  _nginx_is_tgweb "$_f" || continue   # 通用名的 video 站点没 tgweb 特征就不碰
  if grep -q "127.0.0.1:8000" "$_f" 2>/dev/null; then
    sed -i 's#127\.0\.0\.1:8000#127.0.0.1:9393#g' "$_f"
    _PORT_MIGRATED=1
  fi
  if grep -q 'proxy_set_header X-Real-IP' "$_f" 2>/dev/null && ! grep -qi 'CF-Connecting-IP' "$_f" 2>/dev/null; then
    sed -i '/proxy_set_header X-Real-IP/a\        proxy_set_header CF-Connecting-IP "";' "$_f"
    _PORT_MIGRATED=1
  fi
done
if [ "${_PORT_MIGRATED:-0}" = "1" ] && command -v nginx >/dev/null 2>&1; then
  nginx -t 2>/dev/null && systemctl reload nginx 2>/dev/null || true
fi
_HAS_HTTPS=0
for _f in /etc/nginx/conf.d/*.conf /etc/nginx/sites-enabled/*; do
  # listen 写法很多：listen 443 ssl / listen [::]:443 ssl / listen 443; + ssl on; 都算 HTTPS
  if [ -f "$_f" ] && grep -Eq 'listen[[:space:]]+(\[::\]:)?443([[:space:];]|$)' "$_f" 2>/dev/null \
     && { grep -Eq 'listen[^;]*443[^;]*ssl' "$_f" 2>/dev/null || grep -Eq '^[[:space:]]*ssl[[:space:]]+on[[:space:]]*;' "$_f" 2>/dev/null; } \
     && grep -q "proxy_pass http://127.0.0.1:9393" "$_f" 2>/dev/null; then
    _HAS_HTTPS=1
    break
  fi
done
if [ "$_HAS_HTTPS" = "1" ]; then
  echo "检测到已有 HTTPS 站点，保留不动，继续用原来的 https 地址访问。"
  _show_new_auth
  exit 0
fi
if ! command -v nginx >/dev/null 2>&1; then
  echo "Nginx 未装好，无法建 HTTPS 站点。服务只在 127.0.0.1:9393 运行，不提供 HTTP 访问。"
  echo "装好 Nginx、准备好证书后，运行 tg domain <域名或IP> 绑定。"
  exit 1
fi
BIND_NAME="${TGWEB_DOMAIN:-}"
if [ -z "$BIND_NAME" ] && [ -t 0 ]; then
  read -r -p "要绑定的域名或 IP（证书要已在 /root/cert/<域名或IP>/ 里，留空则不绑定）： " BIND_NAME || true
fi
BIND_NAME="$(echo "$BIND_NAME" | tr -d '[:space:]')"
if [ -z "$BIND_NAME" ]; then
  echo ""
  echo "未绑定域名或 IP 证书，外部访问未开通：服务只在 127.0.0.1:9393 运行，不提供 HTTP 访问。"
  echo "请把证书放到 /root/cert/<域名或IP>/fullchain.pem 和 privkey.pem，然后运行 tg domain <域名或IP> 绑定，再用 https://<域名或IP>/<访问路径> 访问（路径用 tg show-path 查看）。"
  if [ -d /root/cert ] || [ -d /etc/nginx/cert ]; then
    echo "本机已有证书："
    for d in /root/cert/* /etc/nginx/cert/*; do
      if [ -f "$d/fullchain.pem" ] && [ -f "$d/privkey.pem" ]; then echo "  $(basename "$d")"; fi
    done 2>/dev/null || true
  fi
  _show_new_auth
  exit 1
fi
if [ -f "/root/cert/$BIND_NAME/fullchain.pem" ] && [ -f "/root/cert/$BIND_NAME/privkey.pem" ]; then
  :
elif [ -f "/etc/nginx/cert/$BIND_NAME/fullchain.pem" ] && [ -f "/etc/nginx/cert/$BIND_NAME/privkey.pem" ]; then
  :
else
  echo ""
  echo "域名/IP $BIND_NAME 的证书不存在：/root/cert/$BIND_NAME/ 或 /etc/nginx/cert/$BIND_NAME/ 里要有 fullchain.pem 和 privkey.pem。"
  echo "安装不会提供 HTTP 访问。请准备好证书后运行 tg domain $BIND_NAME 绑定（tg domain 还能用泛域名/父域名证书），再用 https://$BIND_NAME/<访问路径> 访问（路径用 tg show-path 查看）。"
  _show_new_auth
  exit 1
fi
if /usr/local/bin/tg-domain "$BIND_NAME"; then
  echo ""
  _WP="$(grep -E "^WEB_PATH=" "$DIR/.env" 2>/dev/null | tail -1 | cut -d= -f2-)"
  [ -z "$_HEALTH_PATH" ] && _WP=""   # 访问路径已关闭（WEB_PATH_ENABLED=0）
  if [ -n "$_WP" ]; then
    echo "访问地址：https://$BIND_NAME/$_WP"
  else
    echo "访问地址：https://$BIND_NAME"
  fi
  _show_new_auth
else
  echo "绑定 $BIND_NAME 失败，外部访问未开通，不提供 HTTP 访问。"
  exit 1
fi
