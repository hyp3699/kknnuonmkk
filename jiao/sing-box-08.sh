#!/bin/bash

# ========================
# 老王sing-box四合一安装脚本
# vless-version-reality|vmess-ws-tls(tunnel)|hysteria2|tuic5
# 最后更新时间: 2026.3.05
# =========================

export LANG=en_US.UTF-8
# --- 颜色和基础工具函数 ---
re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
skyblue="\e[1;36m"
white="\e[1;37m"
plain="\033[0m"
white="\033[1;37m"
G="\e[1;32m"
N="\033[0m"
B="\e[1;34m"
red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue() { echo -e "\e[1;36m$1\033[0m"; }
reading() { read -r -p "$(red "$1")" "$2" || return 1; }

# 下载远程脚本并校验后才可执行：curl -fsSL（失败即中止），文件必须非空，
# 且第一行是 shebang，或包含指定标记（marker）。不通过则删临时文件并返回 1。
# 绝不直接执行 curl 进程替换流。
verified_download() {
    local url="$1" dest="$2" marker="${3:-}"
    local tmp
    tmp=$(mktemp "${dest}.verified.XXXXXX") || return 1
    if ! curl -fsSL --connect-timeout 10 --max-time 120 "$url" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        return 1
    fi
    if ! head -n 1 "$tmp" | grep -q '^#!/'; then
        if [ -z "$marker" ] || ! grep -qF "$marker" "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if [ -n "$marker" ] && ! grep -qF "$marker" "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    # shell 脚本再过一道语法校验：marker 为空时也不能只凭首行 #! 就放过，
    # 语法错误的文件直接丢弃（非 shell 文件不受影响）。
    if head -n 1 "$tmp" | grep -qE '^#!.*(ba)?sh'; then
        if ! bash -n "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    mv -f "$tmp" "$dest"
}

# 恢复主循环的 Ctrl+C 处理（被 run_ssl_task / run_ip_ssl_task 的临时 trap 覆盖后用）
_reset_int_trap() {
    trap - INT TERM
    trap 'red "已取消操作"; exit' INT
}

# 服务管理统一封装：systemd / OpenRC 自动分流。
# Alpine 等 OpenRC 系统没有 systemctl，原来硬编码的 systemctl 会刷 "not found" 且服务不重载。
# 有 systemctl 先试 systemctl，失败了再回退 rc-service（OpenRC 的 reload 未定义时会返回非零，自动改为 restart）。
svc_is_active() {
    local svc="$1"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    if command -v rc-service >/dev/null 2>&1 && rc-service "$svc" status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

svc_reload_singbox() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reload sing-box 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sing-box reload >/dev/null 2>&1 || rc-service sing-box restart >/dev/null 2>&1
        rc-service sing-box status >/dev/null 2>&1
        return $?
    fi
    return 1
}

svc_restart_singbox() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart sing-box 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sing-box restart >/dev/null 2>&1
        return $?
    fi
    return 1
}

svc_start_singbox() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl start sing-box 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sing-box start >/dev/null 2>&1
        return $?
    fi
    return 1
}

svc_stop_singbox() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl stop sing-box 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sing-box stop >/dev/null 2>&1
        return $?
    fi
    return 1
}

svc_reload_nginx() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reload nginx 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service nginx reload >/dev/null 2>&1 || rc-service nginx restart >/dev/null 2>&1
        return $?
    fi
    return 1
}

svc_restart_nginx() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart nginx 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service nginx restart >/dev/null 2>&1
        return $?
    fi
    return 1
}

# acme.sh --reloadcmd 用：会被写进域名配置、续期时由 acme.sh 自己执行，不能依赖本脚本里的函数，
# 所以自带 systemd / OpenRC 分流。
ACME_RELOAD_CMD='if command -v systemctl >/dev/null 2>&1; then systemctl reload nginx >/dev/null 2>&1; systemctl reload sing-box >/dev/null 2>&1; else rc-service nginx reload >/dev/null 2>&1 || rc-service nginx restart >/dev/null 2>&1; rc-service sing-box reload >/dev/null 2>&1 || rc-service sing-box restart >/dev/null 2>&1; fi; true'

generate_vars() {
    local cc=""
    local c1 c2 n1 n2
    local response
    response=$(curl -4 -sS --connect-timeout 3 --max-time 5 \
        "https://api.ip.sb/geoip" 2>/dev/null)
    cc=$(echo "$response" |
        jq -r '.country_code // empty' 2>/dev/null |
        tr '[:lower:]' '[:upper:]')
    if [[ ! "$cc" =~ ^[A-Z]{2}$ ]]; then
        response=$(curl -4 -sS --connect-timeout 3 --max-time 5 \
            "https://ipapi.co/json/" 2>/dev/null)
        cc=$(echo "$response" |
            jq -r '.country_code // empty' 2>/dev/null |
            tr '[:lower:]' '[:upper:]')
    fi
    if [[ ! "$cc" =~ ^[A-Z]{2}$ ]]; then
        response=$(curl -4 -sS --connect-timeout 3 --max-time 5 \
            "https://ipinfo.io/json" 2>/dev/null)

        cc=$(echo "$response" |
            jq -r '.country // empty' 2>/dev/null |
            tr '[:lower:]' '[:upper:]')
    fi
    if [[ "$cc" =~ ^[A-Z]{2}$ ]]; then
        printf -v c1 '%d' "'${cc:0:1}"
        printf -v c2 '%d' "'${cc:1:1}"
        n1=$((0x1F1E6 + c1 - 65))
        n2=$((0x1F1E6 + c2 - 65))
        printf -v isp '%b' \
            "\\U$(printf '%08X' "$n1")\\U$(printf '%08X' "$n2")"
    else
        isp="🌐"
    fi
}

# 用于存放已分配端口的数组
declare -A used_ports
get_available_port() {
    local port proto="${1:-tcp}"
    while true; do
        port=$(shuf -i 10000-65535 -n 1)
        if [ -n "${used_ports[$port]}" ]; then
            continue
        fi
        if port_is_used "$port" "$proto"; then
            continue
        fi
        used_ports[$port]=1
        echo "$port"
        break
    done
}
# 当前 SSH 端口列表（空格分隔）：sshd -T、配置文件、实际监听的 sshd 三处合并
get_ssh_ports() {
    {
        command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | awk '$1=="port" && $2 ~ /^[0-9]+$/ {print $2}'
        grep -hiE "^[[:space:]]*Port[[:space:]]+[0-9]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}'
        ss -lntpH 2>/dev/null | awk '/sshd/ {x=$4; sub(/^.*:/,"",x); if (x ~ /^[0-9]+$/) print x}'
    } | sort -n -u | tr '\n' ' '
}
port_is_used() {
    local port="$1"
    local protocol="$2"
    if command -v ss >/dev/null 2>&1; then
        if [ "$protocol" = "udp" ]; then
            ss -H -lun | grep -qE "[:.]${port}([[:space:]]|$)"
        else
            ss -H -ltn | grep -qE "[:.]${port}([[:space:]]|$)"
        fi
    elif command -v netstat >/dev/null 2>&1; then
        if [ "$protocol" = "udp" ]; then
            netstat -lun | grep -qE "[:.]${port}([[:space:]]|$)"
        else
            netstat -ltn | grep -qE "[:.]${port}([[:space:]]|$)"
        fi
    else
        # 没有 ss / netstat 时视为未占用，否则 get_available_port 会死循环
        return 1
    fi
}

# 只用 nftables：停用并卸载其他防火墙（ufw / firewalld），清理旧 iptables 持久化规则
# 注意：不卸载 iptables 命令本身（很多系统上它是 iptables-nft 包装）。
remove_other_firewalls() {
    systemctl stop firewalld ufw netfilter-persistent 2>/dev/null || true
    systemctl disable firewalld ufw netfilter-persistent 2>/dev/null || true
    rc-service firewalld stop 2>/dev/null || true
    rc-service ufw stop 2>/dev/null || true
    if [ -f /etc/debian_version ]; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y ufw firewalld iptables-persistent netfilter-persistent 2>/dev/null || true
        DEBIAN_FRONTEND=noninteractive apt-get autoremove -y 2>/dev/null || true
    elif [ -f /etc/redhat-release ]; then
        (dnf remove -y firewalld 2>/dev/null || yum remove -y firewalld 2>/dev/null) || true
    elif [ -f /etc/alpine-release ]; then
        apk del ufw firewalld 2>/dev/null || true
    fi
    rm -f /etc/iptables/rules.v4 /etc/iptables/rules.v6 /etc/sysconfig/iptables /etc/sysconfig/ip6tables 2>/dev/null || true
    if command -v iptables >/dev/null 2>&1; then
        iptables -P INPUT ACCEPT 2>/dev/null || true
        iptables -P FORWARD ACCEPT 2>/dev/null || true
        iptables -F 2>/dev/null || true
        iptables -X 2>/dev/null || true
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -P INPUT ACCEPT 2>/dev/null || true
        ip6tables -P FORWARD ACCEPT 2>/dev/null || true
        ip6tables -F 2>/dev/null || true
        ip6tables -X 2>/dev/null || true
    fi
}

# 自动检测并安装 nftables
check_and_install_nftables() {
    remove_other_firewalls
    if ! command -v nft &> /dev/null; then
        echo -e "\033[0;33m[!] 检测到系统未安装 nftables，正在自动安装...\033[0m"
        if [ -f /etc/debian_version ]; then
            apt-get update -y && apt-get install -y nftables
        elif [ -f /etc/redhat-release ]; then
            yum install -y nftables 2>/dev/null || dnf install -y nftables
        elif [ -f /etc/alpine-release ] || command -v apk >/dev/null 2>&1; then
            apk add --no-cache nftables || { echo -e "\033[0;31m[-] nftables 安装失败，请手动安装！\033[0m"; return 1; }
        else
            echo -e "\033[0;31m[-] 未知的 Linux 系统类型，请手动安装 nftables！\033[0m"
            return 1
        fi
        
        if command -v systemctl >/dev/null 2>&1; then
            systemctl enable nftables >/dev/null 2>&1
            systemctl start nftables >/dev/null 2>&1
        elif command -v rc-update >/dev/null 2>&1; then
            rc-update add nftables default >/dev/null 2>&1 || true
            rc-service nftables start >/dev/null 2>&1 || true
        fi
        echo -e "\033[0;32m[+] nftables 自动安装完成！\033[0m"
        sleep 1
    fi
}
is_cf_supported_port() {
    local port="$1"
    case "$port" in
        80|8080|8880|2052|2082|2086|2095|\
        443|2053|2083|2087|2096|8443)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# 定义常量
server_name="sing-box"
work_dir="/etc/sing-box"
conf_dir="${work_dir}/conf"
config_dir="${conf_dir}/config.json"
client_dir="${work_dir}/url.txt"
export CFIP=${CFIP:-'cf.877774.xyz'} 
export CFPORT=${CFPORT:-'443'} 
username=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 15)
password=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 24)

BASE_DIR="/etc/sing-box"
DATA_DIR="$BASE_DIR/user_manager"
LIMIT_DIR="$DATA_DIR/limits"
TRAFFIC_DIR="$DATA_DIR/traffic"
TRAFFIC_STATE="$TRAFFIC_DIR/state.json"
PYTHON="$(command -v python3 2>/dev/null || true)"

# 订阅文件路径（顶层定义：update_sub_file 等函数不再依赖进入节点菜单才赋值）
SUB_FILE="${work_dir}/sub.txt"
URL_DIR="${work_dir}/url"
CONF_DIR="${conf_dir}"
# 订阅路径 token 文件：与节点密码 $password 分离，持久化保存；轮换订阅
# 路径时只换它，不动节点密码。
SUB_TOKEN_FILE="${work_dir}/sub_password"
get_sub_token() {
    local token=""
    if [ -f "$SUB_TOKEN_FILE" ]; then
        token=$(cat "$SUB_TOKEN_FILE" 2>/dev/null | tr -d '[:space:]')
    fi
    if [ -z "$token" ]; then
        token=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)
        mkdir -p "$(dirname "$SUB_TOKEN_FILE")"
        : > "$SUB_TOKEN_FILE"
        chmod 600 "$SUB_TOKEN_FILE"
        printf '%s' "$token" > "$SUB_TOKEN_FILE"
    fi
    printf '%s' "$token"
}
rotate_sub_token() {
    local token
    token=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)
    mkdir -p "$(dirname "$SUB_TOKEN_FILE")"
    : > "$SUB_TOKEN_FILE"
    chmod 600 "$SUB_TOKEN_FILE"
    printf '%s' "$token" > "$SUB_TOKEN_FILE"
    printf '%s' "$token"
}

# P2-14：域名订阅（sing-box1.conf）与 IP 订阅（sing-box.conf）共用同一 token；
# 轮换成功后同步更新 sing-box1.conf 里的 token。只在 add_nginx_conf 成功后由
# 菜单选项 6 调用（失败回滚时不调用，保证两个 conf 的 token 始终一致）；
# sing-box1.conf 不存在（未配域名订阅）时直接跳过，不报错。恒返回 0。
sync_domain_sub_token() {
    local old_token="$1" new_token="$2"
    local domain_conf="/etc/nginx/conf.d/sing-box1.conf"
    [ -f "$domain_conf" ] || return 0
    [ -n "$old_token" ] && [ -n "$new_token" ] || return 0
    [ "$old_token" = "$new_token" ] && return 0
    grep -Fq "location = /${old_token} {" "$domain_conf" || return 0
    cp "$domain_conf" "${domain_conf}.bak.sb"
    sed -i "s#location = /${old_token} {#location = /${new_token} {#g" "$domain_conf"
    if nginx -t >/dev/null 2>&1; then
        nginx -s reload >/dev/null 2>&1 || restart_nginx >/dev/null 2>&1 || true
        rm -f "${domain_conf}.bak.sb"
    else
        cp "${domain_conf}.bak.sb" "$domain_conf" >/dev/null 2>&1
        rm -f "${domain_conf}.bak.sb"
        restart_nginx >/dev/null 2>&1 || true
        yellow "警告：域名订阅 token 同步失败，域名订阅仍用旧 token"
    fi
    return 0
}

to_chinese() {
    local clean_status=$(echo "$1" | sed 's/\x1b\[[0-9;]*m//g')
    [ -z "$clean_status" ] && clean_status="unknown" 
    case "$clean_status" in
        "running")       echo -e "\033[1;32m运行中\033[0m" ;;
        "not running")   echo -e "\033[1;33m未运行\033[0m" ;;
        "not installed") echo -e "\033[1;31m未安装\033[0m" ;;
        *)               echo -e "\033[0;37m$clean_status\033[0m" ;;
    esac
}

# 检查是否为root下运行
[[ $EUID -ne 0 ]] && red "请在root用户下运行脚本" && exit 1

# 检查命令是否存在
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

check_service() {
    local service_name=$1
    local service_file=$2

    [[ -n "${service_file}" && ! -f "${service_file}" ]] && { red "not installed"; return 2; }

    if command_exists rc-service; then
        rc-service "${service_name}" status 2>&1 | grep -qE "started|running" && { green "running"; return 0; } || { yellow "not running"; return 1; }
    elif command_exists systemctl; then
        systemctl is-active --quiet "${service_name}" && { green "running"; return 0; } || { yellow "not running"; return 1; }
    else
        yellow "service manager not found"
        return 2
    fi
}

# 检查sing-box状态：0=运行中；1=已安装（配置与服务单元齐全）但未运行；
# 2=未安装（二进制、配置或服务单元缺失）。1 与 2 必须区分：主菜单 1 在
# 1 时只启动服务，2 时才走全新安装，否则已装停服会被全量重装并轮换
# Reality 证书。输出固定一行状态文本（与 to_chinese 的映射一致）。
check_singbox() {
    local _out _rc
    _out=$(check_service "sing-box" "${work_dir}/${server_name}" 2>/dev/null)
    _rc=$?
    if [ "$_rc" -eq 2 ]; then
        printf '%s\n' "$_out"
        return 2
    fi
    if [ -d "$conf_dir" ] && [ -f "$config_dir" ] && { [ -f /etc/systemd/system/sing-box.service ] || [ -f /etc/init.d/sing-box ]; }; then
        printf '%s\n' "$_out"
        return "$_rc"
    fi
    red "not installed"
    return 2
}

# 检查nginx状态
check_nginx() {
    command_exists nginx || { red "not installed"; return 2; }
    check_service "nginx" "$(command -v nginx)"
}

# 根据系统类型安装、卸载依赖
manage_packages() {
    if [ $# -lt 2 ]; then
        red "Unspecified package name or action"
        return 1
    fi

    local action="$1"
    shift
    local package bin

    # 只做 apt update + 安装指定包，不做全量系统升级（apt upgrade -y 会
    # 升级内核、耗时很久且无确认）。
    if [ "$action" == "install" ] && command_exists apt; then
        yellow "正在更新软件包索引...\n"
        DEBIAN_FRONTEND=noninteractive apt update -y >/dev/null 2>&1 || yellow "警告：apt update 失败，将继续用缓存安装\n"
    fi

    for package in "$@"; do
        # 包名不等于二进制名的映射（否则 command_exists 永远为假、每次重装）
        case "$package" in
            psmisc) bin="fuser" ;;
            cron) bin="crontab" ;;
            iproute2|iproute) bin="ip" ;;
            *) bin="$package" ;;
        esac
        if [ "$action" == "install" ]; then
            if command_exists "$bin"; then
                green "${package} already installed"
                continue
            fi
            yellow "正在安装 ${package}..."
            if command_exists apt; then
                DEBIAN_FRONTEND=noninteractive apt install -y "$package" || { red "安装 ${package} 失败"; return 1; }
                if [ "$package" = "nginx" ] && [ ! -f /etc/nginx/mime.types ]; then
                    DEBIAN_FRONTEND=noninteractive apt install -y --reinstall -o Dpkg::Options::=--force-confmiss nginx-common >/dev/null 2>&1 || true
                fi
            elif command_exists dnf; then
                dnf install -y "$package" || { red "安装 ${package} 失败"; return 1; }
            elif command_exists yum; then
                yum install -y "$package" || { red "安装 ${package} 失败"; return 1; }
            elif command_exists apk; then
                apk add "$package" || { red "安装 ${package} 失败"; return 1; }
            else
                red "Unknown system!"
                return 1
            fi
        elif [ "$action" == "uninstall" ]; then
            if ! command_exists "$bin"; then
                yellow "${package} is not installed"
                continue
            fi
            yellow "正在卸载 ${package}..."
            if command_exists apt; then
                apt remove -y "$package" && apt autoremove -y || { red "卸载 ${package} 失败"; return 1; }
            elif command_exists dnf; then
                dnf remove -y "$package" && dnf autoremove -y || { red "卸载 ${package} 失败"; return 1; }
            elif command_exists yum; then
                yum remove -y "$package" && yum autoremove -y || { red "卸载 ${package} 失败"; return 1; }
            elif command_exists apk; then
                apk del "$package" || { red "卸载 ${package} 失败"; return 1; }
            else
                red "Unknown system!"
                return 1
            fi
        else
            red "Unknown action: $action"
            return 1
        fi
    done

    return 0
}

# 获取ip
get_realip() {
    local ip=""
    local v6=""
    ip=$(curl -4 -sL --connect-timeout 3 --max-time 5 https://ip.sb 2>/dev/null)
    if [ -z "$ip" ]; then
        v6=$(curl -6 -sL --connect-timeout 3 --max-time 5 https://ip.sb 2>/dev/null)
        if [ -n "$v6" ]; then
            echo "[$v6]"
            return 0
        fi
        return 1
    fi
    if curl -4 -sL --connect-timeout 3 --max-time 5 \
        https://ipinfo.io/org 2>/dev/null |
        grep -qE 'Cloudflare|UnReal|AEZA|Andrei'; then
        v6=$(curl -6 -sL --connect-timeout 3 --max-time 5 \
            https://ip.sb 2>/dev/null)
        if [ -n "$v6" ]; then
            echo "[$v6]"
            return 0
        fi
    fi
    echo "$ip"
}
ip_address() {
    ipv4_address=$(curl -4 -sS -L -m 3 https://ipv4.ip.sb 2>/dev/null | tr -d '[:space:]')
    ipv6_address=$(curl -6 -sS -L -m 3 https://ipv6.ip.sb 2>/dev/null | tr -d '[:space:]')
    [[ "$ipv4_address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || ipv4_address=""
    [[ "$ipv6_address" =~ : ]] || ipv6_address=""
}
nginx_get_domain() {
    local file="$1"
    awk '/server_name/ {
        for(i=2;i<=NF;i++){
            gsub(";","",$i)
            if($i != "_")
                print $i
        }
    }' "$file" | sort -u | tr '\n' ' '
}

# ── 底层请求封装（支持 Global Key 或 Token 自动切换）──
cf_call() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"
    local args=(
        -sS
        --connect-timeout 10 --max-time "${CF_MAX_TIME:-45}"
        -X "$method"
        -H "Content-Type: application/json"
    )
    # CF_NOFAIL=1 时保留 4xx/5xx 的返回内容，方便显示 Cloudflare 的错误原因
    [[ "${CF_NOFAIL:-0}" == "1" ]] || args+=(-f)
    # 只有 GET 是幂等的，超时/网络错误自动重试；POST/PUT/DELETE 不重试，避免重复创建
    [[ "$method" == "GET" ]] && args+=(--retry 2 --retry-delay 2)
    if [[ -n "${CF_TOKEN:-}" ]]; then
        args+=(-H "Authorization: Bearer $CF_TOKEN")
    else
        args+=(
            -H "X-Auth-Email: $CF_EMAIL"
            -H "X-Auth-Key: $CF_KEY"
        )
    fi
    [[ -n "$data" ]] && args+=(-d "$data")
    curl "${args[@]}" \
        "https://api.cloudflare.com/client/v4${endpoint}"
}
# ── 辅助函数：获取 Zone ID  ──────
cf_find_zone() {
    local domain="$1"
    local zones best_name="" best_id=""    
    zones=$(cf_call GET "/zones?per_page=50" 2>/dev/null | \
        jq -r '.result[]? | "\(.name) \(.id)"' 2>/dev/null)
    if [[ -z "$zones" ]]; then
        return 1
    fi
    while IFS=' ' read -r zone_name zone_id; do
        [[ -z "$zone_name" || -z "$zone_id" ]] && continue
        if [[ "$domain" == "$zone_name" ||
              "$domain" == *".$zone_name" ]]; then
            if [[ ${#zone_name} -gt ${#best_name} ]]; then
                best_name="$zone_name"
                best_id="$zone_id"
            fi
        fi
    done <<< "$zones"
    [[ -n "$best_id" ]] || return 1
    echo "$best_id"
}
# ── 自动添加或【修改/覆盖】 DNS 记录 ──────────
cf_upsert_dns() {
    local zone_id="$1" domain="$2" raw_ip="$3"
    local existing rid payload type clean_ip
    clean_ip="${raw_ip//[/}"
    clean_ip="${clean_ip//]/}"
    if [[ "$clean_ip" =~ ":" ]]; then
        type="AAAA"
    else
        type="A"
    fi
    existing=$(cf_call GET "/zones/$zone_id/dns_records?type=$type&name=$domain" | jq '.result[0] // empty')
    payload=$(jq -n --arg n "$domain" --arg c "$clean_ip" --arg t "$type" '{type:$t,name:$n,content:$c,proxied:true,ttl:1}')
    
    local _resp
    if [[ -n "$existing" && "$existing" != "null" ]]; then
        rid=$(echo "$existing" | jq -r '.id')
        _resp=$(cf_call PUT "/zones/${zone_id}/dns_records/${rid}" "$payload")
    else
        _resp=$(cf_call POST "/zones/${zone_id}/dns_records" "$payload")
    fi
    echo "$_resp" | jq -e '.success == true' >/dev/null 2>&1
}
cf_get_zone_id_by_domain() {
    local domain="$1"
    local response zone
    zone="$domain"
    while [[ "$zone" == *.* ]]; do
        response=$(cf_call GET "/zones?name=$zone")
        if echo "$response" | jq -e '.success == true and (.result | length > 0)' >/dev/null 2>&1; then
            selected_zone_id=$(echo "$response" | jq -r '.result[0].id')
            export selected_zone_id
            return 0
        fi
        zone="${zone#*.}"
    done
    return 1
}
# ── 删除 Cloudflare DNS 记录 ──
cf_delete_dns() {
    local zone_id="$1"
    local domain="$2"
    local records rid
    records=$(cf_call GET \
        "/zones/${zone_id}/dns_records?name=${domain}" \
        | jq -r '.result[]? | select(.type=="A" or .type=="AAAA" or .type=="CNAME") | .id')
    [[ -z "$records" ]] && return 0
    # 只删 A / AAAA / CNAME，不碰同名的 MX、TXT、CAA 等记录
    local rc=0
    while read -r rid; do
        [[ -z "$rid" ]] && continue
        cf_call DELETE \
            "/zones/${zone_id}/dns_records/${rid}" \
            >/dev/null || rc=1
    done <<< "$records"
    return $rc
}

# ── 设置 Cloudflare SSL 模式 (Flexible/Full/Strict) ─
cf_set_ssl() {
    local zone_id="$1"
    local ssl_mode="$2"
    local payload
    local response
    local ssl_name
    [[ -z "$zone_id" || -z "$ssl_mode" ]] && return 1
    case "$ssl_mode" in
        flexible)
            ssl_name="灵活(Flexible)"
            ;;
        full)
            ssl_name="完全(Full)"
            ;;
        strict)
            ssl_name="完全严格(Full Strict)"
            ;;
        *)
            ssl_name="$ssl_mode"
            ;;
    esac
    payload=$(jq -n \
        --arg v "$ssl_mode" \
        '{value:$v}')
    response=$(cf_call PATCH \
        "/zones/${zone_id}/settings/ssl" \
        "$payload")
    if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        green "Cloudflare SSL 模式已设置为: $ssl_name"
        return 0
    fi
    yellow "Cloudflare SSL 模式设置失败"
    echo "$response" | jq -r '.errors[]?.message // empty' 2>/dev/null
    return 1
}

# ── Cloudflare Origin Rules 获取 ──
cf_get_origin_rules() {
    local zone_id="$1"
    local response

    [[ -z "$zone_id" ]] && {
        echo "[]"
        return 1
    }
    # 只有 404（还没有任何回源规则）才当作空列表；网络错误、429、5xx 必须失败，
    # 否则调用方会把“空列表 + 新规则” PUT 回去，删掉区域里所有已有的回源规则
    local auth=() code
    if [[ -n "${CF_TOKEN:-}" ]]; then
        auth=(-H "Authorization: Bearer $CF_TOKEN")
    else
        auth=(-H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY")
    fi
    response=$(curl -sS --connect-timeout 10 --max-time 30 -w '\n%{http_code}' "${auth[@]}" \
        "https://api.cloudflare.com/client/v4/zones/${zone_id}/rulesets/phases/http_request_origin/entrypoint" 2>/dev/null)
    code=$(printf '%s\n' "$response" | tail -n1)
    response=$(printf '%s\n' "$response" | sed '$d')
    if [[ "$code" == "404" ]]; then
        echo "[]"
        return 0
    fi
    if [[ "$code" == "200" ]] && echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        echo "$response" | jq -c '.result.rules // []'
        return 0
    fi
    red "读取 Cloudflare 回源规则失败（HTTP ${code:-无响应}），为避免覆盖已有规则，已中止" >&2
    return 1
}

# ── Cloudflare Origin Rules 管理 ─────────────────────────
cf_put_origin_rules() {
    local zone_id="$1"
    local rules_json="$2"
    [[ -z "$zone_id" ]] && return 1
    [[ -z "$rules_json" ]] && return 1
    if ! printf '%s' "$rules_json" | jq -e 'type=="array"' >/dev/null 2>&1; then
        red "Origin Rules 数据不是合法 JSON"
        return 1
    fi
    local max_rules=10
    local count
    local remove_count
    count=$(printf '%s' "$rules_json" | jq length)
    if [[ "$count" -gt "$max_rules" ]]; then
        remove_count=$((count - max_rules))
        yellow "Origin Rules 超过限制，需要清理 ${remove_count} 条旧规则..."
        rules_json=$(printf '%s' "$rules_json" | jq \
            --argjson num "$remove_count" '
            [
                .[]
                | select(
                    (.description // "")
                    | startswith("Auto_Script:")
                )
            ] as $old

            |
            (
                [
                    .[]
                    | select(
                        (.description // "")
                        | startswith("Auto_Script:")
                        | not
                    )
                ]
                +
                ($old[$num:])
            )
        ')
    fi
    local payload
    payload=$(printf '%s' "$rules_json" | jq -c '{rules:.}')
    if [[ -z "$payload" ]]; then
        red "生成 Origin Rules 请求数据失败"
        return 1
    fi
    local response
    response=$(cf_call PUT \
        "/zones/${zone_id}/rulesets/phases/http_request_origin/entrypoint" \
        "$payload")

    if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        return 0
    fi
    yellow "Cloudflare Origin Rules 下发失败："
    echo "$response" | jq -r '.errors[]?.message // empty'
    return 1
}

set_domain_origin_port() {
    local zone_id="$1"
    local domain="$2"
    local target_port="$3"

    local pfx="${MANAGED_PREFIX:-Auto_Script:}"
    local existing
    local kept
    local new_managed
    local merged

    [[ -z "$zone_id" ]] && return 1
    [[ -z "$domain" ]] && return 1

    if [[ ! "$target_port" =~ ^[0-9]+$ ]]; then
        red "无效的回源端口：$target_port"
        return 1
    fi
    existing=$(cf_get_origin_rules "$zone_id") || return 1
    if [[ -z "$existing" || "$existing" == "null" ]]; then
        existing='[]'
    fi
    if ! printf '%s' "$existing" | jq -e 'type == "array"' >/dev/null 2>&1; then
        existing='[]'
    fi
    kept=$(printf '%s' "$existing" | jq -c \
        --arg d "$domain" \
        --arg pfx "$pfx" '
        [
            .[]
            | select(
                (
                    (.description // "")
                    | startswith($pfx)
                ) == false
                or
                (
                    (.expression // "")
                    | ascii_downcase
                    | contains(
                        "http.host eq \"" +
                        ($d | ascii_downcase) +
                        "\""
                    )
                ) == false
            )
        ]
    ' 2>/dev/null)
    [[ -z "$kept" ]] && kept='[]'
    new_managed=$(jq -n -c \
        --arg d "$domain" \
        --arg pfx "$pfx" \
        --arg port "$target_port" '
        [
            {
                description: ($pfx + "VLESS_WSTLS_CDN_" + $d),
                enabled: true,
                expression: ("(http.host eq \"" + $d + "\")"),
                action: "route",
                action_parameters: {
                    origin: {
                        port: ($port | tonumber)
                    }
                }
            }
        ]
    ' 2>/dev/null)

    if [[ -z "$new_managed" ]]; then
        red "生成新的 Cloudflare Origin Rule 失败"
        return 1
    fi
    merged=$(printf '%s\n%s\n' "$kept" "$new_managed" | jq -s -c '.[0] + .[1]' 2>/dev/null)
    if [[ -z "$merged" ]]; then
        red "合并 Cloudflare Origin Rules 失败"
        return 1
    fi
    if cf_put_origin_rules "$zone_id" "$merged"; then
        return 0
    fi
    return 1
}

#手动添加回源规则
cf_add_origin_rule_menu() {
    local port prefix ssl_choice ssl_mode full_domain existing kept new_rule merged server_ip
    echo
    reading "请输入回源端口: " port
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        red "端口号无效"
        return 1
    fi
    echo
    cf_select_zone || return 1
    reading "请输入域名前缀: " prefix
    if [[ -z "$prefix" ]]; then
        red "域名前缀不能为空"
        return 1
    fi
    full_domain="${prefix}.${zone_domain}"
        local current_ssl
    current_ssl=$(cf_call GET "/zones/${zone_id}/settings/ssl" | jq -r '.result.value // empty' 2>/dev/null)
    echo
    skyblue "当前 Cloudflare SSL 模式: ${current_ssl:-未知}"
    green "1) 完全 (Full)"
    green "2) 灵活 (Flexible)"
    reading "请输入选择 [1-2]（回车保持当前）: " ssl_choice
    if [[ -n "$ssl_choice" ]]; then
        case "$ssl_choice" in
            1)
                ssl_mode="full"
                ;;
            2)
                ssl_mode="flexible"
                ;;
            *)
                red "无效选择！"
                return 1
                ;;
        esac
        cf_set_ssl "$zone_id" "$ssl_mode" || return 1
    else
        ssl_mode="$current_ssl"
        green "保持当前 SSL 模式"
    fi
    server_ip=$(get_realip)
    if [[ -z "$server_ip" ]]; then
        red "获取服务器 IP 失败"
        return 1
    fi
    if ! cf_upsert_dns "$zone_id" "$full_domain" "$server_ip"; then
        red "DNS 解析添加失败"
        return 1
    fi
    green "DNS 解析添加成功（已开启小黄云）"
    existing=$(cf_get_origin_rules "$zone_id") || return 1
    [[ -z "$existing" || "$existing" == "null" ]] && existing='[]'
    if ! printf '%s' "$existing" | jq -e 'type == "array"' >/dev/null 2>&1; then
        existing='[]'
    fi
    kept=$(printf '%s' "$existing" | jq -c --arg d "$full_domain" '
        [
            .[]
            | select(
                (
                    (.expression // "")
                    | ascii_downcase
                    | contains("http.host eq \"" + ($d | ascii_downcase) + "\"")
                ) == false
            )
        ]
    ' 2>/dev/null)
    [[ -z "$kept" ]] && kept='[]'
    new_rule=$(jq -n -c --arg d "$full_domain" --arg port "$port" '
        [
            {
                description: $d,
                enabled: true,
                expression: ("(http.host eq \"" + $d + "\")"),
                action: "route",
                action_parameters: {
                    origin: {
                        port: ($port | tonumber)
                    }
                }
            }
        ]
    ' 2>/dev/null)
    if [[ -z "$new_rule" ]]; then
        red "生成 Cloudflare Origin Rule 失败"
        return 1
    fi
    merged=$(printf '%s\n%s\n' "$kept" "$new_rule" | jq -s -c '.[0] + .[1]' 2>/dev/null)
    if [[ -z "$merged" ]]; then
        red "合并 Cloudflare Origin Rules 失败"
        return 1
    fi
    if cf_put_origin_rules "$zone_id" "$merged"; then
        echo
        green "Cloudflare 回源规则创建成功"
        green "域名: $full_domain"
        green "回源端口: $port"
        green "SSL 模式: $ssl_mode"
        return 0
    fi
    red "Cloudflare 回源规则创建失败"
    return 1
}
#手动删除回源规则和dns解析
 cf_delete_origin_rule_menu() {
    local existing count choice selected_rule rule_domain kept desc port confirm i
    echo
    cf_select_zone || return 1
    existing=$(cf_get_origin_rules "$zone_id") || return 1
    if [[ -z "$existing" || "$existing" == "null" ]] || ! printf '%s' "$existing" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
        yellow "该域名没有 Cloudflare 回源规则"
        return 0
    fi
    count=$(printf '%s' "$existing" | jq 'length')
    echo
    skyblue "请选择要删除的回源规则："
    echo "=========================================="
    for ((i=0; i<count; i++)); do
        desc=$(printf '%s' "$existing" | jq -r ".[$i].description // \"未命名规则\"")
        port=$(printf '%s' "$existing" | jq -r ".[$i].action_parameters.origin.port // \"-\"")
        echo "  $((i + 1))) $desc  → 端口: $port"
    done
    echo "=========================================="
    reading "请输入选择 [1-$count]: " choice
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > count )); then
        red "无效选择！"
        return 1
    fi
    selected_rule=$(printf '%s' "$existing" | jq -c ".[$((choice - 1))]")
    rule_domain=$(printf '%s' "$selected_rule" | jq -r '
        .expression
        | capture("http\\.host eq \"(?<domain>[^\"]+)\"")
        | .domain
    ' 2>/dev/null)
    if [[ -z "$rule_domain" || "$rule_domain" == "null" ]]; then
        red "无法从回源规则中获取域名"
        return 1
    fi
    echo
    yellow "将删除回源规则: $rule_domain"
    yellow "同时删除 DNS 解析: $rule_domain"
    read -rp "确认删除？(y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && {
        yellow "已取消"
        return 0
    }
    kept=$(printf '%s' "$existing" | jq -c --argjson index "$((choice - 1))" '
        to_entries
        | map(select(.key != $index))
        | map(.value)
    ')
    if ! cf_put_origin_rules "$zone_id" "$kept"; then
        red "Cloudflare 回源规则删除失败"
        return 1
    fi
    green "Cloudflare 回源规则已删除"
    if cf_delete_dns "$zone_id" "$rule_domain"; then
        green "${rule_domain} DNS 解析已删除"
    else
        red "${rule_domain} DNS 解析删除失败"
        return 1
    fi
    return 0
}
# ── 删除 Cloudflare CDN 回源规则 ──
cf_remove_cdn_rules() {
    local domain="$1"
    [[ -z "$domain" ]] && {
        yellow "未获取到 CDN 域名，跳过删除回源规则"
        return 0
    }
    if [[ -z "${CF_TOKEN:-}" &&
          ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) ]]; then
        echo
        skyblue "请输入 Cloudflare 验证信息"
        green "1) Cloudflare API Token"
        green "2) Cloudflare Global API Key (邮箱 + Key)"
        local cf_type
        reading "请输入选择 [1-2]（默认 1）: " cf_type
        [[ -z "$cf_type" ]] && cf_type=1
        case "$cf_type" in
        1)
            cf_auth_token || return 1
            ;;
        2)
            cf_auth_global || return 1
            ;;
        *)
            red "无效选择！"
            return 1
            ;;
        esac
    fi
    local zone_id
    local rules
    local kept
    zone_id=$(cf_find_zone "$domain" 2>/dev/null)
    if [[ -z "$zone_id" ]]; then
        yellow "未找到 ${domain} 对应 Zone"
        return 1
    fi
    rules=$(cf_get_origin_rules "$zone_id") || return 1
    [[ -z "$rules" || "$rules" == "null" ]] && {
        green "没有 Cloudflare 回源规则"
        cf_delete_dns "$zone_id" "$domain"
        return 0
    }
    kept=$(echo "$rules" | jq -c \
    --arg d "$domain" '
    [
        .[]
        | select(
            (
                (.description // "")
                | startswith("Auto_Script:")
            )
            and
            (
                (.description // "")
                | test("(^|_)"+$d+"$")
            )
            | not
        )
    ]')
    if cf_put_origin_rules "$zone_id" "$kept"; then
        green "${domain} Cloudflare 回源规则已删除"
        cf_delete_dns "$zone_id" "$domain"
        green "${domain} DNS 解析已删除"
        return 0
    else
        yellow "Cloudflare 回源规则删除失败"
        return 1
    fi
}
# ── 查看 / 删除 Cloudflare Tunnel ──
cf_list_tunnels() {
    local tunnels count choice tunnel_id tunnel_name tunnel_status
    local connections config_data hostnames connection_count
    local origin_ip i total
    declare -a tunnel_ids
    ip_address
    tunnels=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?is_deleted=false&per_page=100" 2>/dev/null)
    [[ -z "$tunnels" ]] && { red "获取 Cloudflare Tunnel 失败！"; return 1; }
    if [[ "$(echo "$tunnels" | jq -r '.success // false')" != "true" ]]; then
        red "获取 Cloudflare Tunnel 失败！"
        echo "$tunnels" | jq -r '.errors[]?.message // empty'
        return 1
    fi
    count=$(echo "$tunnels" | jq '.result | length')
    if [[ "$count" -eq 0 ]]; then
        yellow "暂无 Cloudflare Tunnel。"
        reading "按回车返回..." _
        return 0
    fi
    while true; do
        clear
        echo -e "${skyblue}==========================================${re}"
        echo -e "${skyblue}        Cloudflare Tunnel${re}"
        echo -e "${skyblue}==========================================${re}"
        i=1
        unset tunnel_ids
        declare -a tunnel_ids
        while IFS='|' read -r tunnel_id tunnel_name tunnel_status; do
            [[ -z "$tunnel_id" ]] && continue
            tunnel_ids[$i]="$tunnel_id"
            case "$tunnel_status" in
                healthy)   tunnel_status="🟢 正常" ;;
                degraded)  tunnel_status="🟡 异常" ;;
                down)      tunnel_status="🔴 离线" ;;
                inactive)  tunnel_status="⚪ 未运行" ;;
                *)         tunnel_status="⚪ 未知" ;;
            esac
            echo -e "${green}${i})${re} ${tunnel_name}"
            echo "   状态: $tunnel_status"
            config_data=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" 2>/dev/null)
            hostnames=$(echo "$config_data" | jq -r '.result.config.ingress[]?.hostname // empty' | paste -sd ',' -)
            [[ -n "$hostnames" ]] && echo "   域名: $hostnames" || echo "   域名: -"
            connections=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/connections" 2>/dev/null)
            if [[ "$(echo "$connections" | jq -r '.success // false')" == "true" ]]; then
                connection_count=$(echo "$connections" | jq '[.result[]?.conns[]?] | length')
                if [[ "$connection_count" -gt 0 ]]; then
                    echo "   服务器IP:"
                    while read -r origin_ip; do
                        [[ -z "$origin_ip" ]] && continue
                        if [[ "$origin_ip" == "$ipv4_address" || "$origin_ip" == "$ipv6_address" ]]; then
                            echo -e "      ${red}${origin_ip} (本机ip)${re}"
                        else
                            echo "      $origin_ip"
                        fi
                    done < <(echo "$connections" | jq -r '.result[]?.conns[]?.origin_ip // empty' | sort -u)
                else
                    echo "   服务器IP: -"
                fi
            else
                echo "   服务器IP: -"
            fi
            echo "------------------------------------------"
            ((i++))
        done < <(echo "$tunnels" | jq -r '.result[] | "\(.id)|\(.name)|\(.status // "unknown")"')
        total=$((i - 1))
        echo -e "${red}0)${re} 返回"
        echo -e "${skyblue}==========================================${re}"
        reading "请输入选择 [0-$total]: " choice
        [[ "$choice" == "0" ]] && return 0
        if [[ -z "$choice" || ! "$choice" =~ ^[0-9]+$ || "$choice" -lt 1 || "$choice" -gt "$total" ]]; then
            red "无效选择！"
            sleep 1
            continue
        fi
        tunnel_id="${tunnel_ids[$choice]}"
        [[ -z "$tunnel_id" ]] && { red "Tunnel ID 获取失败！"; sleep 1; continue; }
        cf_tunnel_detail "$tunnel_id"
        tunnels=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?is_deleted=false&per_page=100" 2>/dev/null)
        [[ "$(echo "$tunnels" | jq -r '.success // false')" != "true" ]] && return 1
    done
}

# ── Tunnel 详细信息 / 删除 ──
cf_tunnel_detail() {
    local tunnel_id="$1"
    local tunnel_data tunnel_name tunnel_status
    local connections config_data hostnames choice
    local delete_response dns_name dns_zone_id dns_record dns_id
    local origin_ip

    tunnel_data=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" 2>/dev/null)
    if [[ "$(echo "$tunnel_data" | jq -r '.success // false')" != "true" ]]; then
        red "获取 Tunnel 信息失败！"
        sleep 1
        return
    fi

    tunnel_name=$(echo "$tunnel_data" | jq -r '.result.name // "-"')
    tunnel_status=$(echo "$tunnel_data" | jq -r '.result.status // "unknown"')

    case "$tunnel_status" in
        healthy)   tunnel_status="🟢 正常" ;;
        degraded)  tunnel_status="🟡 异常" ;;
        down)      tunnel_status="🔴 离线" ;;
        inactive)  tunnel_status="⚪ 未运行" ;;
        *)         tunnel_status="⚪ 未知" ;;
    esac

    config_data=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" 2>/dev/null)
    hostnames=$(echo "$config_data" | jq -r '.result.config.ingress[]?.hostname // empty' | paste -sd ',' -)

    connections=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/connections" 2>/dev/null)
    clear
    echo -e "${skyblue}==========================================${re}"
    echo -e "${skyblue}        Tunnel 详细信息${re}"
    echo -e "${skyblue}==========================================${re}"
    echo "隧道名称: $tunnel_name"
    echo "域名: ${hostnames:-"-"}"
    echo "状态: $tunnel_status"

    if [[ "$(echo "$connections" | jq -r '.success // false')" == "true" ]]; then
        origin_ip=$(echo "$connections" | jq -r '.result[]?.conns[]?.origin_ip // empty' | sort -u | head -n1)
        echo "服务器IP: ${origin_ip:-"-"}"
    else
        echo "服务器IP: -"
    fi
    echo -e "${skyblue}==========================================${re}"
    echo -e "${yellow}1)${re} 删除此 Tunnel"
    echo -e "${red}0)${re} 返回"
    echo -e "${skyblue}==========================================${re}"
    reading "请输入选择 [0-1]: " choice

    case "$choice" in
 1)
    local connections_ips is_local_tunnel
    local dns_name dns_zone_id dns_record dns_id
    ip_address
    connections_ips=$(echo "$connections" |
        jq -r '.result[]?.conns[]?.origin_ip // empty' |
        sort -u)
    is_local_tunnel=0
    if [[ -n "$ipv4_address" ]] &&
       echo "$connections_ips" | grep -Fxq "$ipv4_address"; then
        is_local_tunnel=1
    fi
    if [[ -n "$ipv6_address" ]] &&
       echo "$connections_ips" | grep -Fxq "$ipv6_address"; then
        is_local_tunnel=1
    fi
    if [[ "$is_local_tunnel" == "1" ]]; then
        svc_stop_singbox 2>/dev/null
        sleep 2
    fi
    delete_response=$(cf_call DELETE \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" \
        2>/dev/null)
    if [[ "$(echo "$delete_response" | jq -r '.success // false')" == "true" ]]; then
        if [[ "$is_local_tunnel" == "1" ]]; then
            rm -f /etc/sing-box/conf/cloudflared.json
        fi
        if [[ -n "$hostnames" ]]; then
            while read -r dns_name; do
                [[ -z "$dns_name" ]] && continue
                dns_zone_id=$(cf_call GET \
                    "/zones?name=${dns_name#*.}&per_page=1" \
                    2>/dev/null |
                    jq -r '.result[0].id // empty')
                [[ -z "$dns_zone_id" ]] && continue
                dns_record=$(cf_call GET \
                    "/zones/${dns_zone_id}/dns_records?name=${dns_name}&type=CNAME&per_page=100" \
                    2>/dev/null)
                while read -r dns_id; do
                    [[ -z "$dns_id" ]] && continue
                    cf_call DELETE \
                        "/zones/${dns_zone_id}/dns_records/${dns_id}" \
                        >/dev/null 2>&1
                done < <(echo "$dns_record" | jq -r '.result[]?.id // empty')
            done <<< "$(echo "$hostnames" | tr ',' '\n')"
        fi
        if [[ "$is_local_tunnel" == "1" ]]; then
            svc_restart_singbox 2>/dev/null
        fi
        green "Tunnel 删除成功！"
    else
        if [[ "$is_local_tunnel" == "1" ]]; then
            svc_start_singbox 2>/dev/null
        fi
        red "Tunnel 删除失败！"
        echo "$delete_response" |
            jq -r '.errors[]?.message // empty'
    fi
    reading "按回车返回..." _
    ;;
        0)
            return 0
            ;;
        *)
            red "无效选择！"
            sleep 1
            ;;
    esac
}
# ── 添加 Cloudflare Tunnel 路由 ──
cf_add_tunnel_route() {
    local account_response
    local tunnel_data tunnel_id tunnel_name token
    local zone_response domain zone_id prefix hostname
    local config_data ingress new_config response
    local choice i total
    local port path
    declare -a zone_names zone_ids
    declare -a route_ports route_paths
    # ── 检查 Cloudflare API ──
    if [[ -z "${CF_TOKEN:-}" &&
          ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) ]]; then
        echo
        skyblue "请输入 Cloudflare 验证信息"
        green "1) Cloudflare API Token"
        green "2) Cloudflare Global API Key (邮箱 + Key)"
        local cf_type
        reading "请输入选择 [1-2]（默认 1）: " cf_type
        [[ -z "$cf_type" ]] && cf_type=1
        case "$cf_type" in
            1) cf_auth_token || return 1 ;;
            2) cf_auth_global || return 1 ;;
            *) red "无效选择！"; return 1 ;;
        esac
    fi
    # ── 获取 Account ID ──
    if [[ -z "${CF_ACCOUNT_ID:-}" ]]; then
        skyblue "正在获取 Cloudflare Account ID..."
        if ! cf_get_account_id; then
            red "获取 Cloudflare Account ID 失败！"
            return 1
        fi
    fi
    if [[ $# -eq 0 ]]; then
        reading "请输入程序端口: " port
        if [[ ! "$port" =~ ^[0-9]+$ || "$port" -lt 1 || "$port" -gt 65535 ]]; then
            red "端口无效！"
            return 1
        fi
        route_ports[0]="$port"
        route_paths[0]="/"
    else
        if (( $# % 2 != 0 )); then
            red "参数错误！"
            red "格式：端口 路径 端口 路径 ..."
            return 1
        fi
        local args=("$@")
        local count=$(( $# / 2 ))
        for ((i=0; i<count; i++)); do
            port="${args[$((i * 2))]}"
            path="${args[$((i * 2 + 1))]}"

            if [[ ! "$port" =~ ^[0-9]+$ || "$port" -lt 1 || "$port" -gt 65535 ]]; then
                red "端口无效：$port"
                return 1
            fi

            [[ -z "$path" ]] && path="/"
            [[ "$path" != /* ]] && path="/$path"

            route_ports[$i]="$port"
            route_paths[$i]="$path"
        done
    fi
# ── 查找当前服务器 Tunnel / 创建 Tunnel ──
cloudflared_conf="/etc/sing-box/conf/cloudflared.json"
local tunnel_list tunnel_data tunnel_id tunnel_name tunnel_token
local connections connections_ips origin_ip
local is_local_tunnel=0
ip_address
tunnel_list=$(cf_call GET \
    "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?per_page=100" \
    2>/dev/null)
if [[ "$(echo "$tunnel_list" |
    jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
    while read -r tunnel_id; do
        [[ -z "$tunnel_id" ]] && continue
        tunnel_data=$(cf_call GET \
            "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" \
            2>/dev/null)
        [[ "$(echo "$tunnel_data" |
            jq -r '.success // false' 2>/dev/null)" != "true" ]] && continue
        connections_ips=$(echo "$tunnel_data" |
            jq -r '.result.connections[]?.origin_ip // empty' |
            sort -u)
        is_local_tunnel=0
        if [[ -n "$ipv4_address" ]] &&
           echo "$connections_ips" | grep -Fxq "$ipv4_address"; then
            is_local_tunnel=1
        fi
        if [[ -n "$ipv6_address" ]] &&
           echo "$connections_ips" | grep -Fxq "$ipv6_address"; then
            is_local_tunnel=1
        fi
        if [[ "$is_local_tunnel" == "1" ]]; then
            tunnel_name=$(echo "$tunnel_data" |
                jq -r '.result.name // "-"')
            break
        fi
    done < <(
        echo "$tunnel_list" |
            jq -r '.result[]?.id // empty'
    )
fi
# ── 当前服务器已有 Tunnel：获取 Token ──
if [[ "$is_local_tunnel" == "1" ]]; then
    green "检测到当前服务器已有 Cloudflare Tunnel"
    green "Tunnel: $tunnel_name"
    tunnel_token_response=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/token" \
        2>/dev/null)
    tunnel_token=$(echo "$tunnel_token_response" |
        jq -r '.result // empty')
    if [[ -z "$tunnel_token" || "$tunnel_token" == "null" ]]; then
        red "获取 Tunnel Token 失败！"
        return 1
    fi
# ── 当前服务器没有 Tunnel：创建新的 ──
else
    yellow "未检测到当前服务器的 Cloudflare Tunnel，正在创建..."
    if ! cf_create_tunnel; then
        return 1
    fi
    tunnel_token="$argo_auth"
    if [[ -z "$tunnel_token" ]]; then
        red "新 Tunnel Token 获取失败！"
        return 1
    fi
    tunnel_id=$(echo "$tunnel_token" |
        base64 -d 2>/dev/null |
        jq -r '.t // empty' 2>/dev/null)

    if [[ -z "$tunnel_id" ]]; then
        red "新 Tunnel ID 获取失败！"
        return 1
    fi
    tunnel_data=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" \
        2>/dev/null)

    if [[ "$(echo "$tunnel_data" |
        jq -r '.success // false' 2>/dev/null)" != "true" ]]; then
        red "新创建的 Tunnel 验证失败！"
        return 1
    fi
    tunnel_name=$(echo "$tunnel_data" |
        jq -r '.result.name // "-"')
fi
# ── 无论新建还是已有，都重新生成 cloudflared.json ──
mkdir -p /etc/sing-box/conf
jq -n \
    --arg token "$tunnel_token" \
    '{
        inbounds: [
            {
                type: "cloudflared",
                tag: "cloudflared-in",
                token: $token,
                ha_connections: 4,
                protocol: "quic",
                post_quantum: true,
				edge_ip_version: 0,
				datagram_version: "v3"
            }
        ]
    }' > "$cloudflared_conf"

if [[ ! -s "$cloudflared_conf" ]]; then
    red "cloudflared.json 生成失败！"
    return 1
fi
token="$tunnel_token"
# ── 获取 Tunnel 名称 ──
tunnel_name=$(echo "$tunnel_data" |
    jq -r '.result.name // "-"')
    tunnel_name=$(echo "$tunnel_data" | jq -r '.result.name // "-"')
    zone_response=$(cf_call GET "/zones?per_page=50" 2>/dev/null)
    if [[ "$(echo "$zone_response" | jq -r '.success // false')" != "true" ]]; then
        red "获取 Cloudflare 域名失败！"
        return 1
    fi
    i=1
    while IFS='|' read -r domain zone_id; do
        [[ -z "$domain" || -z "$zone_id" ]] && continue
        echo "$i) $domain"
        zone_names[$i]="$domain"
        zone_ids[$i]="$zone_id"
        ((i++))
    done < <(
        echo "$zone_response" |
            jq -r '.result[]? | "\(.name)|\(.id)"'
    )
    total=$((i - 1))
    if [[ "$total" -lt 1 ]]; then
        red "没有找到 Cloudflare 域名！"
        return 1
    fi
    reading "请选择域名 [1-$total]: " choice
    if [[ ! "$choice" =~ ^[0-9]+$ ||
          "$choice" -lt 1 ||
          "$choice" -gt "$total" ]]; then
        red "无效选择！"
        return 1
    fi
    domain="${zone_names[$choice]}"
    zone_id="${zone_ids[$choice]}"
    # ── 输入前缀 ──
    reading "请输入前缀或完整域名: " prefix
    prefix=$(echo "$prefix" | tr -d '[:space:]')
    prefix="${prefix#.}"
    prefix="${prefix%.}"
    if [[ -z "$prefix" ]]; then
        hostname="$domain"
    elif [[ "$prefix" == "$domain" ||
            "$prefix" == *".${domain}" ]]; then
        hostname="$prefix"
    else
        hostname="${prefix}.${domain}"
    fi
    echo
    green "Tunnel: $tunnel_name"
    green "域名: $hostname"
    for ((i=0; i<${#route_ports[@]}; i++)); do
        echo "  ${hostname}${route_paths[$i]} → 127.0.0.1:${route_ports[$i]}"
    done
    # ── 获取现有配置 ──
    config_data=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" \
        2>/dev/null)
    if [[ "$(echo "$config_data" | jq -r '.success // false')" != "true" ]]; then
        red "获取 Tunnel 配置失败！"
        return 1
    fi
    ingress=$(echo "$config_data" |
        jq -c '.result.config.ingress // []')
    # ── 检查重复路由 ──
    for ((i=0; i<${#route_ports[@]}; i++)); do
        if echo "$ingress" | jq -e \
            --arg h "$hostname" \
            --arg p "${route_paths[$i]}" \
            'any(.[]?;
                .hostname == $h and
                (.path // "/") == $p
            )' >/dev/null 2>&1; then

            red "路由已存在：${hostname}${route_paths[$i]}"
            return 1
        fi
    done
    # ── 构建新路由 ──
    new_config=$(jq -n \
        --argjson ingress "$ingress" \
        --arg hostname "$hostname" \
        --arg scheme "${CF_TUNNEL_ORIGIN_SCHEME:-http}" \
        --argjson ports \
        "$(printf '%s\n' "${route_ports[@]}" |
            jq -Rsc 'split("\n") | map(select(length > 0) | tonumber)')" \
        --argjson paths \
        "$(printf '%s\n' "${route_paths[@]}" |
            jq -Rsc 'split("\n") | map(select(length > 0))')" \
        '
        {
            config: {
                ingress: (
                    ($ingress | map(select(.service != "http_status:404")))
                    +
                    [
                        range(0; ($ports | length)) as $i |
                        {
                            hostname: $hostname,
                            path: $paths[$i],
                            service: ($scheme + "://127.0.0.1:" + ($ports[$i] | tostring))
                        }
                        + (if $scheme == "https" then {originRequest: {noTLSVerify: true}} else {} end)
                    ]
                    +
                    [{service: "http_status:404"}]
                )
            }
        }')
    # ── 写入 Tunnel ──
    response=$(cf_call PUT \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" \
        "$new_config" \
        2>/dev/null)
        if [[ "$(echo "$response" | jq -r '.success // false')" == "true" ]]; then
        local dns_response dns_record_id dns_type dns_payload dns_content
        dns_content="${tunnel_id}.cfargotunnel.com"
        dns_response=$(cf_call GET \
            "/zones/${zone_id}/dns_records?name=${hostname}" \
            2>/dev/null)
        if [[ "$(echo "$dns_response" | jq -r '.success // false')" != "true" ]]; then
            red "获取 DNS 记录失败！"
            return 1
        fi
        dns_type=$(echo "$dns_response" |
            jq -r '.result[0].type // empty')
        if [[ -n "$dns_type" ]]; then
            if [[ "$dns_type" != "CNAME" ]]; then
                red "DNS 记录已存在且类型为 ${dns_type}，无法创建 Tunnel CNAME！"
                return 1
            fi
            dns_record_id=$(echo "$dns_response" |
                jq -r '.result[0].id // empty')
            dns_payload=$(jq -n \
                --arg n "$hostname" \
                --arg c "$dns_content" \
                '{type:"CNAME",name:$n,content:$c,proxied:true,ttl:1}')
            dns_response=$(cf_call PUT \
                "/zones/${zone_id}/dns_records/${dns_record_id}" \
                "$dns_payload" \
                2>/dev/null)
            if [[ "$(echo "$dns_response" | jq -r '.success // false')" != "true" ]]; then
                red "DNS CNAME 修改失败！"
                echo "$dns_response" |
                    jq -r '.errors[]?.message // empty'
                return 1
            fi
            green "DNS CNAME 已修改：${hostname} → ${dns_content}"
        else
            dns_payload=$(jq -n \
                --arg n "$hostname" \
                --arg c "$dns_content" \
                '{type:"CNAME",name:$n,content:$c,proxied:true,ttl:1}')
            dns_response=$(cf_call POST \
                "/zones/${zone_id}/dns_records" \
                "$dns_payload" \
                2>/dev/null)
            if [[ "$(echo "$dns_response" | jq -r '.success // false')" != "true" ]]; then
                red "DNS CNAME 添加失败！"
                echo "$dns_response" |
                    jq -r '.errors[]?.message // empty'
                return 1
            fi
            green "DNS CNAME 添加成功：${hostname} → ${dns_content}"
        fi
        ArgoDomain="$hostname"
        export ArgoDomain
        green "Tunnel 路由添加成功！"
        for ((i=0; i<${#route_ports[@]}; i++)); do
            green "${hostname}${route_paths[$i]} → 127.0.0.1:${route_ports[$i]}"
        done
        return 0
    fi
    red "Tunnel 路由添加失败！"
    echo "$response" |
        jq -r '.errors[]?.message // empty'
    return 1
}
# ── 删除 Cloudflare Tunnel 路由（cf_add_tunnel_route 的反向操作，P2-13a）──
# 按入站监听端口 + WS 路径匹配 ingress 规则：建路由时写的是
# {hostname, path, service: scheme://127.0.0.1:port}，删时按同一对 (port, path)
# 反查，只删属于该入站的路由；主机名删空后（无剩余 ingress 指向它）才删对应
# DNS CNAME，避免误删共用域名的其他入站路由。
# 无 Cloudflare 凭据时不交互索要，直接跳过并告警（删入站不应被可选清理阻塞）。
cf_remove_tunnel_route() {
    local port="$1"
    local path="${2:-/}"
    local tunnel_list tunnel_data tunnel_id tunnel_name connections_ips is_local_tunnel
    local config_data ingress removed_hostnames kept new_config response
    local hostname zone_id dns_rc
    [[ -z "$port" ]] && { red "未获取到入站端口，无法删除 Tunnel 路由"; return 1; }
    [[ "$path" != /* ]] && path="/$path"
    if [[ -z "${CF_TOKEN:-}" && ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) && -s /etc/sing-box/token ]]; then
        CF_TOKEN=$(tr -d '[:space:]' < /etc/sing-box/token)
        if [[ -n "$CF_TOKEN" ]]; then
            export CF_TOKEN CF_AUTH_TYPE="token"
        else
            unset CF_TOKEN
        fi
    fi
    if [[ -z "${CF_TOKEN:-}" && ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) ]]; then
        yellow "未配置 Cloudflare 凭据，跳过删除 Tunnel 路由（该入站若用过 Tunnel，请在 Cloudflare 控制台手动删除路由）"
        return 0
    fi
    if [[ -z "${CF_ACCOUNT_ID:-}" ]]; then
        if ! cf_get_account_id; then
            red "获取 Cloudflare Account ID 失败，无法删除 Tunnel 路由"
            return 1
        fi
    fi
    # ── 找本机 Tunnel（与 cf_add_tunnel_route 相同的判定：连接 origin_ip == 本机 IP）──
    ip_address
    tunnel_list=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?per_page=100" \
        2>/dev/null)
    if [[ "$(echo "$tunnel_list" | jq -r '.success // false' 2>/dev/null)" != "true" ]]; then
        red "获取 Cloudflare Tunnel 列表失败，无法删除路由"
        return 1
    fi
    is_local_tunnel=0
    tunnel_id=""
    tunnel_name=""
    while read -r tunnel_id; do
        [[ -z "$tunnel_id" ]] && continue
        tunnel_data=$(cf_call GET \
            "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}" \
            2>/dev/null)
        [[ "$(echo "$tunnel_data" | jq -r '.success // false' 2>/dev/null)" != "true" ]] && continue
        connections_ips=$(echo "$tunnel_data" |
            jq -r '.result.connections[]?.origin_ip // empty' |
            sort -u)
        is_local_tunnel=0
        if [[ -n "$ipv4_address" ]] &&
           echo "$connections_ips" | grep -Fxq "$ipv4_address"; then
            is_local_tunnel=1
        fi
        if [[ -n "$ipv6_address" ]] &&
           echo "$connections_ips" | grep -Fxq "$ipv6_address"; then
            is_local_tunnel=1
        fi
        if [[ "$is_local_tunnel" == "1" ]]; then
            tunnel_name=$(echo "$tunnel_data" |
                jq -r '.result.name // "-"')
            break
        fi
    done < <(
        echo "$tunnel_list" |
            jq -r '.result[]?.id // empty'
    )
    if [[ "$is_local_tunnel" != "1" || -z "$tunnel_id" ]]; then
        yellow "未找到本机 Cloudflare Tunnel，跳过删除 Tunnel 路由"
        return 0
    fi
    config_data=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" \
        2>/dev/null)
    if [[ "$(echo "$config_data" | jq -r '.success // false')" != "true" ]]; then
        red "获取 Tunnel 配置失败，无法删除路由"
        return 1
    fi
    ingress=$(echo "$config_data" | jq -c '.result.config.ingress // []')
    removed_hostnames=$(echo "$ingress" | jq -r \
        --arg p "$port" --arg pa "$path" \
        '[.[]? | select(((.service // "") | test("^https?://127\\.0\\.0\\.1:" + $p + "$")) and ((.path // "/") == $pa)) | .hostname // empty] | unique | .[]')
    if [[ -z "$removed_hostnames" ]]; then
        green "该入站没有 Tunnel 路由，无需删除"
        return 0
    fi
    kept=$(echo "$ingress" | jq -c \
        --arg p "$port" --arg pa "$path" \
        '[.[]? | select((((.service // "") | test("^https?://127\\.0\\.0\\.1:" + $p + "$")) and ((.path // "/") == $pa)) | not)]')
    new_config=$(jq -n --argjson ingress "$kept" \
        '{config: {ingress: (($ingress | map(select(.service != "http_status:404"))) + [{service: "http_status:404"}])}}')
    response=$(cf_call PUT \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/configurations" \
        "$new_config" \
        2>/dev/null)
    if [[ "$(echo "$response" | jq -r '.success // false')" != "true" ]]; then
        red "Tunnel 路由删除失败！"
        echo "$response" | jq -r '.errors[]?.message // empty'
        return 1
    fi
    green "Tunnel 路由已删除：$(echo "$removed_hostnames" | paste -sd ',' -)"
    # ── 主机名无剩余 ingress 才删 DNS CNAME（建路由时建的 CNAME 的反向操作）──
    dns_rc=0
    while read -r hostname; do
        [[ -z "$hostname" ]] && continue
        if echo "$kept" | jq -e --arg h "$hostname" 'any(.[]?; .hostname == $h)' >/dev/null 2>&1; then
            yellow "域名 ${hostname} 仍有其他 Tunnel 路由，保留其 DNS 记录"
            continue
        fi
        zone_id=$(cf_find_zone "$hostname" 2>/dev/null)
        if [[ -z "$zone_id" ]]; then
            yellow "未找到 ${hostname} 对应 Zone，跳过删除其 DNS 记录"
            dns_rc=1
            continue
        fi
        # 只删指向本隧道的 CNAME，已改指别处的记录不动
        local _recs _rid _rrc=0
        _recs=$(cf_call GET "/zones/${zone_id}/dns_records?type=CNAME&name=${hostname}" 2>/dev/null |
            jq -r --arg t "${tunnel_id}.cfargotunnel.com" '.result[]? | select(.type == "CNAME" and ((.content // "") | ascii_downcase) == $t) | .id' 2>/dev/null)
        if [[ -z "$_recs" ]]; then
            yellow "${hostname} 未指向本隧道，保留其 DNS 记录"
            continue
        fi
        while read -r _rid; do
            [[ -z "$_rid" ]] && continue
            cf_call DELETE "/zones/${zone_id}/dns_records/${_rid}" >/dev/null 2>&1 || _rrc=1
        done <<< "$_recs"
        if [[ "$_rrc" -eq 0 ]]; then
            green "${hostname} DNS 解析已删除"
        else
            red "${hostname} DNS 解析删除失败"
            dns_rc=1
        fi
    done <<< "$removed_hostnames"
    return $dns_rc
}

TOKEN_FILE="/etc/sing-box/token"
token_manage() {
    mkdir -p /etc/sing-box
    echo -e "${green}1.${re} 添加 Token"
    echo -e "${green}2.${re} 删除 Token"
    reading "请选择: " choice
    case "$choice" in
        1)
            read -r -p "$(red "请输入 Token: ")" token
            if [ -z "$token" ]; then
                red "Token 不能为空"
                return 1
            fi
            : > "$TOKEN_FILE"
            chmod 600 "$TOKEN_FILE"
            echo "$token" > "$TOKEN_FILE"
            green "Token 添加成功"
            ;;
        2)
            if [ -f "$TOKEN_FILE" ]; then
                rm -f "$TOKEN_FILE"
                green "Token 删除成功"
            else
                yellow "Token 不存在"
            fi
            ;;
        *)
            red "无效选择"
            ;;
    esac
}
# ── 验证 Cloudflare Token ──
# 「管理账户 -> API 令牌」创建的是账户令牌，/user/tokens/verify 对它一律返回无效；
# 所以先试用户令牌接口，不通过再用 /zones 实际调用一次（脚本本来就需要 Zone 读取权限）。
# 不用 cf_call：它带 curl -f，4xx 时拿不到 Cloudflare 的错误信息。
cf_verify_token() {
    CF_VERIFY_ERR=""
    CF_VERIFY_NET_FAIL=0
    local resp
    resp=$(curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer $CF_TOKEN" \
        "https://api.cloudflare.com/client/v4/user/tokens/verify" 2>/dev/null)
    echo "$resp" | jq -e '.success == true' >/dev/null 2>&1 && return 0
    resp=$(curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer $CF_TOKEN" \
        "https://api.cloudflare.com/client/v4/zones?per_page=1" 2>/dev/null)
    echo "$resp" | jq -e '.success == true' >/dev/null 2>&1 && return 0
    CF_VERIFY_ERR=$(echo "$resp" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null)
    if [[ -z "$resp" ]]; then
        CF_VERIFY_NET_FAIL=1
        CF_VERIFY_ERR="无法连接 Cloudflare API"
    fi
    [[ -z "$CF_VERIFY_ERR" ]] && CF_VERIFY_ERR="未知错误"
    return 1
}
# ── 验证 Cloudflare Global API Key（显示 Cloudflare 返回的错误原因）──
cf_verify_global() {
    CF_VERIFY_ERR=""
    local resp
    resp=$(curl -sS --connect-timeout 10 --max-time 30 \
        -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" \
        "https://api.cloudflare.com/client/v4/zones?per_page=1" 2>/dev/null)
    echo "$resp" | jq -e '.success == true' >/dev/null 2>&1 && return 0
    CF_VERIFY_ERR=$(echo "$resp" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null)
    [[ -z "$resp" ]] && CF_VERIFY_ERR="无法连接 Cloudflare API"
    [[ -z "$CF_VERIFY_ERR" ]] && CF_VERIFY_ERR="未知错误"
    return 1
}
# ── 没有凭据时让用户选择认证方式（1 Token / 2 Global API Key）──
cf_ensure_auth() {
    if [[ -n "${CF_TOKEN:-}" || ( -n "${CF_EMAIL:-}" && -n "${CF_KEY:-}" ) ]]; then
        return 0
    fi
    echo
    skyblue "请选择 Cloudflare 验证方式："
    green " 1) Cloudflare API Token"
    green " 2) Cloudflare Global API Key (邮箱 + Key)"
    local _cf_t
    reading "请输入选择 [1-2]（默认 1）: " _cf_t
    [[ -z "$_cf_t" ]] && _cf_t=1
    case "$_cf_t" in
        1) cf_auth_token ;;
        2) cf_auth_global ;;
        *) red "无效选择！"; return 1 ;;
    esac
}
# ── Cloudflare API Token 获取 ──
cf_auth_token() {
    echo ""
    local token_file="/etc/sing-box/token"
    local cf_token
    if [ -f "$token_file" ]; then
        cf_token=$(cat "$token_file" | tr -d '[:space:]')
        if [[ -n "$cf_token" ]]; then
            export CF_TOKEN="$cf_token"
            unset CF_EMAIL CF_KEY
            export CF_AUTH_TYPE="token"
            if cf_verify_token; then
                green "读取本机保存的 Cloudflare Token（已验证有效）"
                return 0
            fi
            if [[ "$CF_VERIFY_NET_FAIL" == "1" ]]; then
                red "无法连接 Cloudflare 验证本机保存的 Token（已保留，未删除），请检查网络后重试"
                unset CF_TOKEN CF_AUTH_TYPE
                return 1
            fi
            red "本机保存的 Cloudflare Token 已失效，已清除，请重新输入"
            [[ -n "$CF_VERIFY_ERR" ]] && red "Cloudflare: $CF_VERIFY_ERR"
            rm -f "$token_file"
            unset CF_TOKEN CF_AUTH_TYPE
        fi
    fi
    green "=== Cloudflare API Token 获取 ==="
    skyblue "请按以下步骤在 Cloudflare 后台操作获取 Token："
    echo -e " 1. 登录 Cloudflare 官网，进入 \033[33m管理账户 -> API 令牌\033[0m"
    echo -e " 2. 点击右侧 \033[33m创建令牌--构建自定义权限策略\033[0m"
    echo -e " 3. 配置权限策略:选择 \033[33m所有域名\033[0m"
    echo -e " -\033[33mDNS & Zones - Zone\033[0m，权限设为 \033[32mRead (读取)\033[0m"
    echo -e " -\033[33mDNS & Zones - DNS\033[0m，权限设为 \033[32mEdit (编辑)\033[0m"
    echo -e " -\033[33mDNS & Zones - Zone Settings\033[0m，权限设为 \033[32mEdit (编辑)\033[0m"
    echo -e " -\033[33mRules & Configuration - Origin\033[0m，权限设为 \033[32mEdit (编辑)\033[0m"
    echo -e " -\033[33mSSL/TLS - SSL and Certificates\033[0m，权限设为 \033[32mEdit (编辑)\033[0m（申请 Origin CA 证书需要）"
    echo -e " 4. 添加策略:选择 \033[33m整个账户\033[0m"
    echo -e " -\033[33mCloudflare One / Zero Trust - Argo Tunnel\033[0m，权限设为 \033[32m(全部选择)\033[0m"
    echo -e " 5. 点击【继续以进行预览】->【创建令牌】并复制生成的字符串"
    skyblue "------------------------------------------"
    read -r -p "$(red "请输入 Cloudflare API Token: ")" cf_token
    cf_token=$(echo "$cf_token" | tr -d '[:space:]')
    [[ -z "$cf_token" ]] && {
        red "Token 不能为空！"
        return 1
    }
    export CF_TOKEN="$cf_token"
    unset CF_EMAIL CF_KEY
    export CF_AUTH_TYPE="token"
    if ! cf_verify_token; then
        red "Token 验证失败，请检查 Token 是否正确、权限是否足够"
        [[ -n "$CF_VERIFY_ERR" ]] && red "Cloudflare: $CF_VERIFY_ERR"
        unset CF_TOKEN CF_AUTH_TYPE
        return 1
    fi
    green "Token 已设置并验证通过"
    return 0
}
# ── Cloudflare Global API Key 验证 ──
cf_auth_global() {
    local cf_email
    local cf_key
    reading "请输入 Cloudflare 登录邮箱: " cf_email
    cf_email=$(echo "$cf_email" | tr -d '[:space:]')
    [[ -z "$cf_email" ]] && {
        red "邮箱不能为空！"
        return 1
    }
    read -r -p "$(red "请输入 Cloudflare Global API Key: ")" cf_key
    cf_key=$(echo "$cf_key" | tr -d '[:space:]')
    [[ -z "$cf_key" ]] && {
        red "API Key 不能为空！"
        return 1
    }
    export CF_EMAIL="$cf_email"
    export CF_KEY="$cf_key"
    unset CF_TOKEN
    export CF_AUTH_TYPE="global"
    if ! cf_verify_global; then
        red "Global API Key 验证失败，请检查邮箱和 Key 是否正确"
        red "Cloudflare: $CF_VERIFY_ERR"
        unset CF_EMAIL CF_KEY CF_AUTH_TYPE
        return 1
    fi
    green "Global API Key 已验证通过"
    return 0
}
# ── 拉取并选择 Cloudflare 域名 ──
cf_select_zone() {
    unset selected_zone_id
    skyblue "正在从 Cloudflare 拉取已托管的域名列表..."
    local response
    if [[ -n "$CF_TOKEN" ]]; then
        response=$(curl -sS --connect-timeout 10 \
            -X GET "https://api.cloudflare.com/client/v4/zones?per_page=50" \
            -H "Authorization: Bearer $CF_TOKEN" \
            -H "Content-Type: application/json")
    elif [[ -n "$CF_EMAIL" && -n "$CF_KEY" ]]; then
        response=$(curl -sS --connect-timeout 10 \
            -X GET "https://api.cloudflare.com/client/v4/zones?per_page=50" \
            -H "X-Auth-Email: $CF_EMAIL" \
            -H "X-Auth-Key: $CF_KEY" \
            -H "Content-Type: application/json")
    else
        red "没有检测到 Cloudflare 认证信息！"
        return 1
    fi
    if [[ -z "$response" ]]; then
        red "Cloudflare API 没有返回任何数据！"
        return 1
    fi
    local success
    success=$(echo "$response" | jq -r '.success // false' 2>/dev/null)
    if [[ "$success" != "true" ]]; then
        red "获取 Cloudflare 域名列表失败！"
        local error_msg
        error_msg=$(echo "$response" | jq -r '.errors[]?.message // empty' 2>/dev/null)
        [[ -n "$error_msg" ]] && \
            red "Cloudflare: $error_msg" || \
            red "请检查 Cloudflare 认证信息和权限。"
        return 1
    fi
    local domains_and_ids
    domains_and_ids=$(echo "$response" | jq -r '.result[]? | "\(.name)|\(.id)"')
    if [[ -z "$domains_and_ids" ]]; then
        red "没有找到 Cloudflare 托管域名。"
        return 1
    fi
    declare -a domain_array
    declare -a zone_id_array
    local i=1
	local zone_name
    local zone_temp_id
    echo
    echo "=========================================="
    skyblue "请选择域名："
    echo "=========================================="
    while IFS='|' read -r zone_name zone_temp_id; do
    [[ -z "$zone_name" || -z "$zone_temp_id" ]] && continue
    echo "  $i) $zone_name"
    domain_array[$i]="$zone_name"
    zone_id_array[$i]="$zone_temp_id"
    ((i++))
    done <<< "$domains_and_ids"
    echo "=========================================="
    local total=$((i - 1))
    [[ "$total" -lt 1 ]] && {
        red "没有可用域名"
        return 1
    }
    local choice
    reading "请输入数字选择 [1-$total]: " choice
    if [[ -z "$choice" ||
          ! "$choice" =~ ^[0-9]+$ ||
          "$choice" -lt 1 ||
          "$choice" -gt "$total" ]]; then

        red "无效选择！"
        return 1
    fi
    zone_domain="${domain_array[$choice]}"
    zone_id="${zone_id_array[$choice]}"
    selected_zone_id="$zone_id"
    export selected_zone_id
    if [[ -z "$zone_domain" || -z "$zone_id" ]]; then
        red "获取 Zone 信息失败！"
        return 1
    fi
    green "已选择域名: $zone_domain"
    green "Zone ID: $zone_id"
    return 0
}
cf_update_dns_proxy() {
    local zone_id="$1"
    local record_id="$2"
    local proxy="$3"
    local response payload
    payload=$(jq -n \
        --argjson p "$proxy" \
        '{proxied:$p}')
    response=$(cf_call PATCH \
        "/zones/${zone_id}/dns_records/${record_id}" \
        "$payload")
    if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        green "小黄云状态修改成功"
        return 0
    else
        red "修改失败"
        echo "$response" | jq -r '.errors[]?.message // empty'
        return 1
    fi
}
cf_update_dns_name() {
    local zone_id="$1"
    local record_id="$2"
    local new_name="$3"
    local response payload
    payload=$(jq -n \
        --arg n "$new_name" \
        '{name:$n}')
    response=$(cf_call PATCH \
        "/zones/${zone_id}/dns_records/${record_id}" \
        "$payload")
    if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        green "域名前缀修改成功"
        return 0
    else
        red "修改失败"
        echo "$response" | jq -r '.errors[]?.message // empty'
        return 1
    fi
}
cf_update_dns_content() {
    local zone_id="$1"
    local record_id="$2"
    local new_ip="$3"
    local response payload
    payload=$(jq -n \
        --arg c "$new_ip" \
        '{content:$c}')
    response=$(cf_call PATCH \
        "/zones/${zone_id}/dns_records/${record_id}" \
        "$payload")
    if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
        green "解析IP修改成功"
        return 0
    else
        red "修改失败"
        echo "$response" | jq -r '.errors[]?.message // empty'
        return 1
    fi
}
#── 拉取 DNS 解析 ──
cf_select_dns_record_menu() {
    local records id type name content proxied i choice color cloud
    while true; do
        clear
        skyblue "=========================================="
        skyblue "${zone_domain} DNS解析记录"
        skyblue "=========================================="
        records=$(cf_call GET "/zones/${zone_id}/dns_records?per_page=500")
        if ! echo "$records" | jq -e '.success == true' >/dev/null 2>&1; then
            red "获取DNS记录失败"
            return 1
        fi
        local count
        count=$(echo "$records" | jq '.result | length')
        unset dns_id_array dns_type_array dns_name_array dns_content_array dns_proxy_array
        declare -a dns_id_array dns_type_array dns_name_array dns_content_array dns_proxy_array
        if (( count == 0 )); then
            yellow "没有DNS解析记录"
            i=1
        else
            i=1
            while IFS=$'\t' read -r id type name content proxied; do
                echo "$i) [$type] $name → $content"
                if [[ "$proxied" == "true" ]]; then
                    green "   🟢 小黄云开启"
                else
                    echo "   ⚪ 小黄云关闭"
                fi
                echo
                dns_id_array[$i]="$id"
                dns_type_array[$i]="$type"
                dns_name_array[$i]="$name"
                dns_content_array[$i]="$content"
                dns_proxy_array[$i]="$proxied"
                ((i++))
            done < <(
                echo "$records" | jq -r '
                .result[] |
                [.id,.type,.name,.content,.proxied] |
                @tsv'
            )
        fi
        red "0) 返回域名列表"
        local total=$((i-1))
        reading "请选择 [0-$total]: " choice
        if [[ "$choice" == "0" ]]; then
            return 0
        fi
        if ! [[ "$choice" =~ ^[0-9]+$ ]] ||
           (( choice < 1 || choice > total )); then
            red "无效选择"
            sleep 1
            continue
        fi
        selected_dns_id="${dns_id_array[$choice]}"
        selected_dns_type="${dns_type_array[$choice]}"
        selected_dns_name="${dns_name_array[$choice]}"
        selected_dns_content="${dns_content_array[$choice]}"
        selected_dns_proxy="${dns_proxy_array[$choice]}"
        while true; do
            clear
            skyblue "=========================================="
            skyblue "DNS解析管理"
            skyblue "=========================================="
            echo "类型: $selected_dns_type"
            echo "名称: $selected_dns_name"
            echo "地址: $selected_dns_content"
            echo "小黄云: $selected_dns_proxy"
            echo
            green "1) 开启小黄云"
            green "2) 关闭小黄云"
            green "3) 修改前缀"
            green "4) 修改解析IP"
            red "5) 删除DNS"
            echo
            red "0) 返回DNS列表"
            echo
            reading "请选择 [0-5]: " dns_action
            case "$dns_action" in
                1)
    cf_update_dns_proxy "$zone_id" "$selected_dns_id" true
    sleep 1
    break
    ;;
                2)
    cf_update_dns_proxy "$zone_id" "$selected_dns_id" false
    sleep 1
    break
    ;;
                3)
    reading "请输入新的域名: " new_name
    [[ -z "$new_name" ]] && continue
    cf_update_dns_name "$zone_id" "$selected_dns_id" "$new_name"
    sleep 1
    break
    ;;
                4)
    reading "请输入新的解析IP: " new_ip
    [[ -z "$new_ip" ]] && continue
    cf_update_dns_content "$zone_id" "$selected_dns_id" "$new_ip"
    sleep 1
    break
    ;;
                5)
                    yellow "准备删除："
                    echo "$selected_dns_name → $selected_dns_content"
                    reading "确认删除？[y/N]: " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        response=$(cf_call DELETE "/zones/${zone_id}/dns_records/${selected_dns_id}")
                        if echo "$response" | jq -e '.success == true' >/dev/null 2>&1; then
                            green "DNS删除成功"
                            break
                        else
                            red "DNS删除失败"
                        fi
                    fi
                    ;;
                0)
                    break
                    ;;
                *)
                    red "无效选择"
                    ;;
            esac
        done
    done
}
# ── 获取 Cloudflare Account ID ──
cf_get_account_id() {
    local zones
    local account_id account_name
    local -a account_ids
    local -a account_names
    local choice i total
    zones=$(cf_call GET "/zones?per_page=50" 2>/dev/null | \
        jq -r '.result[]? | "\(.account.id)|\(.account.name // "")"')
    if [[ -z "$zones" ]]; then
        red "没有找到可用的 Cloudflare Account！"
        return 1
    fi
    i=1
    while IFS='|' read -r account_id account_name; do
        [[ -z "$account_id" ]] && continue
        if [[ -z "${account_ids[*]}" ]] || ! printf '%s\n' "${account_ids[@]}" | grep -qx "$account_id"; then
            account_ids[$i]="$account_id"
            account_names[$i]="$account_name"
            ((i++))
        fi
    done <<< "$zones"
    total=$((i - 1))
    if [[ "$total" -lt 1 ]]; then
        red "没有找到可用的 Cloudflare Account！"
        return 1
    fi
    if [[ "$total" -eq 1 ]]; then
        CF_ACCOUNT_ID="${account_ids[1]}"
        export CF_ACCOUNT_ID
        return 0
    fi
    echo "=========================================="
    skyblue "请选择 Cloudflare Account："
    echo "=========================================="
    for ((i=1; i<=total; i++)); do
        if [[ -n "${account_names[$i]}" ]]; then
            echo "  $i) ${account_names[$i]}"
        else
            echo "  $i) ${account_ids[$i]}"
        fi
    done
    echo "=========================================="
    reading "请输入选择 [1-$total]: " choice
    if [[ -z "$choice" ||
          ! "$choice" =~ ^[0-9]+$ ||
          "$choice" -lt 1 ||
          "$choice" -gt "$total" ]]; then
        red "无效选择！"
        return 1
    fi
    CF_ACCOUNT_ID="${account_ids[$choice]}"
    if [[ -z "$CF_ACCOUNT_ID" ]]; then
        red "获取 Cloudflare Account ID 失败！"
        return 1
    fi
    export CF_ACCOUNT_ID
    return 0
}
# ── 创建 Cloudflare Tunnel ──
cf_create_tunnel() {
    local tunnel_name tunnel_data
    local create_response tunnel_id
    local tunnel_token_response tunnel_token
    local account_response
    local cloudflared_file="/etc/sing-box/conf/cloudflared.json"
    if [[ -z "$CF_TOKEN" &&
          ( -z "$CF_EMAIL" || -z "$CF_KEY" ) ]]; then
        red "未配置 Cloudflare API 信息！"
        return 1
    fi
    if [[ -z "$CF_ACCOUNT_ID" ]]; then
        skyblue "正在获取 Cloudflare Account ID..."
        if ! cf_get_account_id; then
            red "获取 Cloudflare Account ID 失败！"
            return 1
        fi
    fi
    tunnel_name="sing-box-$(date +%Y%m%d%H%M%S)"
    tunnel_data=$(jq -n \
        --arg name "$tunnel_name" \
        '{
            name: $name,
            config_src: "cloudflare"
        }')
    create_response=$(CF_NOFAIL=1 CF_MAX_TIME=90 cf_call POST \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel" \
        "$tunnel_data")
    if [[ -z "$create_response" ]]; then
        # 请求超时不代表没建成：Cloudflare 可能已经创建，按名字查一下，避免重复建
        yellow "创建请求无响应，正在确认 Tunnel 是否已创建..."
        sleep 3
        local _found_id
        _found_id=$(cf_call GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?name=${tunnel_name}&is_deleted=false" 2>/dev/null |
            jq -r '.result[0].id // empty' 2>/dev/null)
        if [[ -n "$_found_id" ]]; then
            green "Tunnel 已在 Cloudflare 创建成功：$tunnel_name"
            create_response=$(jq -n --arg id "$_found_id" '{success: true, result: {id: $id}}')
        else
            red "Cloudflare Tunnel 创建失败：连接 api.cloudflare.com 超时"
            yellow "请检查本机到 Cloudflare API 的网络：curl -m 20 -sS https://api.cloudflare.com/client/v4/ips | head -c 200"
            return 1
        fi
    fi
    if [[ "$(echo "$create_response" | jq -r '.success // false' 2>/dev/null)" != "true" ]]; then
        red "Cloudflare Tunnel 创建失败！"
        local _err
        _err=$(echo "$create_response" | jq -r '.errors[]? | "  [\(.code)] \(.message)"' 2>/dev/null)
        if [[ -n "$_err" ]]; then
            echo "$_err"
            if echo "$_err" | grep -qiE 'auth|permission|10000|9109'; then
                yellow "  Token 需要「账户 → Cloudflare Tunnel → 编辑」权限"
            fi
        else
            echo "  $(echo "$create_response" | head -c 300)"
        fi
        return 1
    fi
    tunnel_id=$(echo "$create_response" | jq -r '.result.id // empty')
    if [[ -z "$tunnel_id" ]]; then
        red "Tunnel ID 获取失败！"
        return 1
    fi
    tunnel_token_response=$(cf_call GET \
        "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${tunnel_id}/token")
    if [[ -z "$tunnel_token_response" ]]; then
        red "Tunnel Token 获取失败！"
        return 1
    fi
    tunnel_token=$(echo "$tunnel_token_response" | jq -r '.result // empty')
    if [[ -z "$tunnel_token" || "$tunnel_token" == "null" ]]; then
        red "Tunnel Token 获取失败！"
        echo "$tunnel_token_response" | jq -r '.errors[]?.message // empty'
        return 1
    fi
    mkdir -p /etc/sing-box/conf
    jq -n \
        --arg token "$tunnel_token" \
        '{
            inbounds: [
                {
                    type: "cloudflared",
                    tag: "cloudflared-in",
                    token: $token,
                    ha_connections: 4,
                    protocol: "quic",			
                    post_quantum: true,
                    edge_ip_version: 0,
                    datagram_version: "v3"
                }
            ]
        }' > "$cloudflared_file"

    if [[ ! -s "$cloudflared_file" ]]; then
        red "cloudflared.json 创建失败！"
        return 1
    fi
    argo_auth="$tunnel_token"
    export argo_auth
    export CF_ACCOUNT_ID
    green "Cloudflare Tunnel 创建成功！"
    green "Tunnel ID: $tunnel_id"
    green "cloudflared 入站文件: $cloudflared_file"
    return 0
}

# 查看已申请证书
view_certs() {
    clear
    skyblue "=== 已申请的证书 ==="
    local found=0
    for base_dir in "/root/cert" "/etc/nginx/cert"; do
        [[ -d "$base_dir" ]] || continue
        for domain_dir in "$base_dir"/*; do
            [[ -d "$domain_dir" ]] || continue
            local domain=$(basename "$domain_dir")
            local cert_file="$domain_dir/fullchain.pem"
            local key_file="$domain_dir/privkey.pem"
            
            if [[ -f "$cert_file" && -f "$key_file" ]]; then
                local exp_raw exp_formatted
                exp_raw=$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null | cut -d= -f2)
                if [[ -n "$exp_raw" ]]; then
                    exp_formatted=$(date -d "$exp_raw" "+%Y.%m.%d %H:%M:%S" 2>/dev/null)
                    [[ -z "$exp_formatted" ]] && exp_formatted="$exp_raw" # 兼容性回退
                else
                    exp_formatted="读取失败"
                fi
                
                green "域名: $domain"
                echo "  证书路径: $cert_file"
                echo "  私钥路径: $key_file"
                if [[ "$exp_formatted" != "读取失败" ]]; then
                    yellow "  到期时间: $exp_formatted"
                else
                    red "  到期时间: 读取失败"
                fi
                echo "----------------------------------------"
                found=1
            fi
        done
    done
    [[ $found -eq 0 ]] && yellow "未在 /root/cert 或 /etc/nginx/cert 中找到任何证书。"
    echo ""
    reading "按任意键返回上级菜单..." dummy_var
}


# 删除证书 
delete_cert() {
    clear
    skyblue "=== 已申请证书列表 ==="
    
    local domains=()
    for base_dir in "/root/cert" "/etc/nginx/cert"; do
        [[ -d "$base_dir" ]] || continue
        for domain_dir in "$base_dir"/*; do
            [[ -d "$domain_dir" ]] || continue
            local domain=$(basename "$domain_dir")
            local cert_file="$domain_dir/fullchain.pem"
            local key_file="$domain_dir/privkey.pem"
            
            if [[ -f "$cert_file" && -f "$key_file" ]]; then
                local already_added=0
                for d in "${domains[@]}"; do
                    [[ "$d" == "$domain" ]] && already_added=1 && break
                done
                [[ $already_added -eq 0 ]] && domains+=("$domain")
            fi
        done
    done

    if [[ ${#domains[@]} -eq 0 ]]; then
        yellow "未找到任何可删除的证书。"
        echo ""
        reading "按任意键返回证书管理菜单..." dummy_var
        return 0
    fi
    for idx in "${!domains[@]}"; do
        echo -e " \033[32m$((idx+1))\033[0m. ${domains[$idx]}"
    done
    echo -e " \033[33m0\033[0m. 取消并返回"
    skyblue "----------------------------------------"

    local choice
    reading "请输入要删除的证书编号 [0-${#domains[@]}]: " choice
    
    [[ "$choice" == "0" || -z "$choice" ]] && return 0
    
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 || "$choice" -gt ${#domains[@]} ]]; then
        red "无效编号！"
        sleep 1
        return 1
    fi

    local del_domain="${domains[$((choice-1))]}"
    # 证书正被入站使用时拒绝删除，否则下次重载 sing-box 会因证书缺失失败。
    if grep -rsh -e "certificate_path" -e "ssl_certificate" /etc/sing-box/conf/ /etc/nginx/ 2>/dev/null | grep -qF "/${del_domain}/"; then
        red "错误：证书 ${del_domain} 正被入站使用，拒绝删除。请先删除或更换相关入站的证书。"
        sleep 1
        return 1
    fi
    local dns_failed=0
    echo ""
    skyblue "准备清理域名: ${del_domain}"
    if [[ -f "$HOME/.acme.sh/acme.sh" ]]; then
        "$HOME/.acme.sh/acme.sh" --remove -d "$del_domain" >/dev/null 2>&1
        green "[1/3] 已从 acme.sh 中取消该域名的续签任务。"
    fi
    local cert_removed=0
    for base_dir in "/root/cert" "/etc/nginx/cert"; do
        if [[ -d "$base_dir/$del_domain" ]]; then
            rm -rf "$base_dir/$del_domain"
            green "[2/3] 已删除本地证书: $base_dir/$del_domain"
            cert_removed=1
        fi
    done
    [[ $cert_removed -eq 0 ]] && yellow "[2/3] 提示：未在指定目录中找到该域名的文件夹。"
    local rm_dns
    reading "是否要从 Cloudflare 中删除该域名的 DNS 解析记录？(y/N，默认跳过): " rm_dns
    if [[ "$rm_dns" =~ ^[yY]$ ]]; then
        skyblue "删除 Cloudflare 上的 DNS 记录需要验证凭证"
        cf_ensure_auth || red "Cloudflare 认证失败，DNS 记录可能无法删除。"
        
        skyblue "正在自动查找 Cloudflare Zone ID..."
        local zone_id
        zone_id=$(cf_find_zone "$del_domain" 2>/dev/null)
        if [[ -n "$zone_id" ]]; then
            local rid
            rid=$(cf_call GET "/zones/$zone_id/dns_records?name=$del_domain" | jq -r '[.result[]? | select(.type=="A" or .type=="AAAA" or .type=="CNAME")][0].id // empty')
            if [[ -n "$rid" && "$rid" != "null" ]]; then
                if cf_delete_dns "$zone_id" "$del_domain"; then
                    green "[3/3] 成功！已从 Cloudflare 删除域名 $del_domain 的 DNS 解析记录。"
                else
                    red "[3/3] 删除 Cloudflare DNS 记录失败。"
                    dns_failed=1
                fi
            else
                yellow "[3/3] 在 Cloudflare 中未找到域名 $del_domain 的 DNS 解析记录。"
            fi
        else
            red "[3/3] 匹配 Zone ID 失败，可能是凭证无效或域名不在当前账户下。"
            dns_failed=1
        fi
    else
        yellow "[3/3] 选择跳过"
    fi
    
    echo ""
    if [ "$dns_failed" -eq 1 ]; then
        yellow "=== 域名 $del_domain 清理完成（但 Cloudflare DNS 记录未删除） ==="
    else
        green "=== 域名 $del_domain 清理完成 ==="
    fi
    echo ""
    reading "按任意键返回证书管理菜单..." dummy_var
}

# 证书管理菜单
cert_manager() {
    while true; do
        clear
        skyblue "================================================="
        skyblue "               证书管理"
        skyblue "================================================="
        echo -e " 1. 查看证书"
        echo -e " 2. 申请证书"
        echo -e " 3. 删除证书"
        echo -e " 0. 返回"
        skyblue "================================================="
        
        local choice
        reading "请输入选择 [0-3]: " choice
        
        case "$choice" in
            1) view_certs ;;
            2) 
                clear
                check_and_issue_ssl ""
                echo ""
                reading "按任意键返回..." dummy_var
                ;;
            3) delete_cert ;;
            0) break ;;
            *) 
                red "无效输入，请重新选择！"
                sleep 1 
                ;;
        esac
    done
}
# IP 证书申请模式
run_ip_ssl_task() {
    domain=""
    cert_file=""
    key_file=""
    manage_packages "install" "curl" "socat" "cron" "psmisc"
    mkdir -p "$HOME/.acme.sh"
    local acme_cmd="$HOME/.acme.sh/acme.sh"
    if [[ ! -f "$acme_cmd" ]]; then
        skyblue "正在安装 acme.sh..."
        _acme_tmp=$(mktemp /tmp/acme.XXXXXX)
        if verified_download "https://get.acme.sh" "$_acme_tmp" "acme.sh"; then
            sh "$_acme_tmp" email="cert_${RANDOM}@gmail.com" >/dev/null 2>&1
        else
            red "acme.sh 下载失败或校验未通过"
        fi
        rm -f "$_acme_tmp"
        if [[ ! -f "$acme_cmd" ]]; then
            manage_packages "install" "git"
            rm -rf "$HOME/acme_git_tmp"
            git clone "https://github.com/acmesh-official/acme.sh.git" "$HOME/acme_git_tmp" >/dev/null 2>&1
            if [[ -d "$HOME/acme_git_tmp" ]]; then
                (
                    cd "$HOME/acme_git_tmp" &&
                    ./acme.sh --install -m "cert_${RANDOM}@gmail.com"
                ) >/dev/null 2>&1
                rm -rf "$HOME/acme_git_tmp"
            fi
        fi
    fi
    if [[ ! -f "$acme_cmd" ]]; then
        red "错误：acme.sh 安装失败！"
        return 1
    fi
    "$acme_cmd" --set-default-ca --server letsencrypt >/dev/null 2>&1
    local release_80="/root/release_80.sh"
    local restore_80="/root/restore_80.sh"
    mkdir -p /root
    cat > "$release_80" <<'FANOUT_RELEASE_80_EOF'
#!/bin/bash
# fanout: 临时释放 80 端口（acme.sh 80 端口 standalone / IP 证书申请与续期）
# 记录原本监听 80 端口的服务、停止它们、清理残留占用，并临时放行防火墙 80/tcp。
# 与 restore_80.sh 配对；状态保存在 ${FANOUT_80_STATE_DIR:-/root}。

STATE_DIR="${FANOUT_80_STATE_DIR:-/root}"
SERVICES_FILE="$STATE_DIR/.fanout-80-services"
FW_FILE="$STATE_DIR/.fanout-80-firewall"
LEGACY_FILE="$STATE_DIR/last_80_occupant.txt"
# 统一用英文输出，方便解析 ufw/firewalld/nft 的状态文字
export LC_ALL=C 2>/dev/null || true
mkdir -p "$STATE_DIR" 2>/dev/null || true

log() { echo "[release_80] $*"; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

collect_pids() {
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
    elif have_cmd lsof; then
        lsof -t -iTCP:80 -sTCP:LISTEN 2>/dev/null | grep -E '^[0-9]+$' | sort -u
    elif have_cmd fuser; then
        fuser 80/tcp 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u
    fi
}

proc_table() {
    # 每行：PID 进程名
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o '"[^"]*",pid=[0-9]*' | sed 's/^"\([^"]*\)",pid=\([0-9]*\)/\2 \1/'
    fi
    for pid in $(collect_pids); do
        name=$(cat "/proc/$pid/comm" 2>/dev/null | tr -d '\n')
        [ -n "$name" ] && echo "$pid $name"
    done
}

systemd_unit_of_pid() {
    cg=$(cat "/proc/$1/cgroup" 2>/dev/null | head -n1)
    echo "$cg" | sed -n 's|.*/\([^/]*\.service\)$|\1|p' | head -n1 | sed 's/\.service$//'
}

service_active() {
    svc="$1"
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

service_known() {
    svc="$1"
    if have_cmd systemctl; then
        systemctl cat "$svc" >/dev/null 2>&1 && return 0
        systemctl is-active "$svc" >/dev/null 2>&1 && return 0
        systemctl is-enabled "$svc" >/dev/null 2>&1 && return 0
    fi
    if have_cmd rc-service; then
        rc-service "$svc" status >/dev/null 2>&1 && return 0
        [ -f "/etc/init.d/$svc" ] && return 0
    fi
    return 1
}

service_ignored() {
    # 跳过 docker.service / containerd.service：docker-proxy 发布 80 端口时进程挂在 docker.service 下，
    # 停掉它会把整机所有容器一起停掉
    case "$1" in
        docker|docker.service|containerd|containerd.service) return 0 ;;
    esac
    return 1
}

service_candidates_for() {
    case "$1" in
        nginx) echo "nginx openresty" ;;
        openresty) echo "openresty nginx" ;;
        apache2) echo "apache2 apache httpd" ;;
        httpd) echo "httpd apache2 apache" ;;
        apache) echo "apache apache2 httpd" ;;
        caddy) echo "caddy" ;;
        haproxy) echo "haproxy" ;;
        sing-box) echo "sing-box" ;;
        traefik) echo "traefik" ;;
        envoy) echo "envoy" ;;
        fanout) echo "fanout" ;;
        nginx*) echo "nginx openresty" ;;
        *) echo "$1" ;;
    esac
}

discover_services() {
    svcs=""
    add_svc() {
        case " $svcs " in
            *" $1 "*) ;;
            *) svcs="${svcs:+$svcs }$1" ;;
        esac
    }
    table=$(proc_table | sort -u)
    for pid in $(collect_pids); do
        unit=$(systemd_unit_of_pid "$pid")
        if [ -n "$unit" ] && ! service_ignored "$unit" && service_known "$unit"; then
            add_svc "$unit"
        fi
        name=$(printf '%s\n' "$table" | awk -v p="$pid" '$1==p {print $2; exit}')
        [ -z "$name" ] && name=$(cat "/proc/$pid/comm" 2>/dev/null)
        if [ -n "$name" ]; then
            cands=$(service_candidates_for "$name")
            exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
            case "$exe" in
                *openresty*) cands="openresty nginx" ;;
            esac
            for cand in $cands; do
                service_ignored "$cand" && continue
                if service_active "$cand"; then
                    add_svc "$cand"
                    break
                fi
            done
        fi
    done
    printf '%s\n' $svcs
}

record_services() {
    existing=""
    [ -f "$SERVICES_FILE" ] && existing=$(cat "$SERVICES_FILE" 2>/dev/null)
    [ -f "$LEGACY_FILE" ] && existing="$existing
$(cat "$LEGACY_FILE" 2>/dev/null)"
    tmp="$STATE_DIR/.fanout-80-services.tmp.$$"
    {
        for s in "$@"; do
            [ -n "$s" ] && printf '%s\n' "$s"
        done
        printf '%s\n' "$existing"
    } | tr -d ' \t\r' | grep -v '^$' | sort -u > "$tmp"
    if [ -s "$tmp" ]; then
        mv -f "$tmp" "$SERVICES_FILE" 2>/dev/null || { cat "$tmp" > "$SERVICES_FILE"; rm -f "$tmp"; }
        first=$(head -n1 "$SERVICES_FILE")
        [ -n "$first" ] && printf '%s\n' "$first" > "$LEGACY_FILE"
    else
        rm -f "$tmp"
    fi
}

stop_service() {
    svc="$1"
    service_ignored "$svc" && return 1
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        systemctl stop "$svc" >/dev/null 2>&1
        log "已停止服务 $svc"
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        rc-service "$svc" stop >/dev/null 2>&1
        log "已停止服务 $svc"
        return 0
    fi
    return 1
}

kill_port80() {
    for pid in $(collect_pids); do
        kill -0 "$pid" 2>/dev/null || continue
        kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 1
    for pid in $(collect_pids); do
        kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    done
    if have_cmd fuser; then
        fuser -k -9 80/tcp >/dev/null 2>&1 || true
    fi
    n=0
    while [ "$n" -lt 10 ]; do
        live=""
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && live="$live $pid"
        done
        [ -z "$live" ] && break
        for pid in $live; do
            kill -KILL "$pid" 2>/dev/null || true
        done
        sleep 0.5 2>/dev/null || sleep 1
        n=$((n + 1))
    done
}

fw_mark() {
    backend="$1"
    [ -f "$FW_FILE" ] || : > "$FW_FILE"
    grep -Fxq "$backend" "$FW_FILE" 2>/dev/null || echo "$backend" >> "$FW_FILE"
    log "已临时放行防火墙 80/tcp（$backend）"
}

open_firewall_80() {
    # 之前已经临时放行过：保留原记录，不再把已加的规则误判成“原本就放行”
    if [ -s "$FW_FILE" ]; then
        return 0
    fi
    if have_cmd ufw; then
        ust=$(ufw status 2>/dev/null)
        if printf '%s\n' "$ust" | grep -q 'Status: active'; then
            if printf '%s\n' "$ust" | grep -Eq '(^|[[:space:]])80(/tcp)?([[:space:]]+\(v6\))?[[:space:]]+ALLOW'; then
                log "ufw 已放行 80 端口，无需改动"
            else
                if ufw allow 80/tcp >/dev/null 2>&1; then
                    fw_mark ufw
                fi
            fi
        fi
    fi
    if have_cmd firewall-cmd; then
        if [ "$(firewall-cmd --state 2>/dev/null)" = "running" ]; then
            if firewall-cmd --query-port=80/tcp >/dev/null 2>&1 || firewall-cmd --query-service=http >/dev/null 2>&1; then
                log "firewalld 已放行 80 端口，无需改动"
            else
                if firewall-cmd --add-port=80/tcp >/dev/null 2>&1; then
                    fw_mark firewalld
                fi
            fi
        fi
    fi
    if have_cmd nft; then
        input=$(nft list chain inet filter input 2>/dev/null)
        chain=$(nft list chain inet filter script_input 2>/dev/null)
        if [ -n "$input" ] || [ -n "$chain" ]; then
            if printf '%s\n%s\n' "$chain" "$input" | grep -Eq 'tcp dport 80([[:space:],;]|$).*accept'; then
                log "nftables 已放行 80 端口，无需改动"
            else
                policy=$(printf '%s\n' "$input" | sed -n 's/.*policy \([a-z]*\).*/\1/p' | head -n1)
                if [ "$policy" = "drop" ] || [ "$policy" = "reject" ] || printf '%s\n' "$chain" | grep -qE 'drop|reject'; then
                    if nft add rule inet filter script_input tcp dport 80 accept comment FanoutTemp80 >/dev/null 2>&1; then
                        fw_mark nft
                    fi
                fi
            fi
        fi
    fi
    if have_cmd iptables; then
        if iptables -C INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
            log "iptables 已放行 80 端口，无需改动"
        else
            rules=$(iptables -S INPUT 2>/dev/null)
            policy=$(printf '%s\n' "$rules" | sed -n 's/^-P INPUT \([A-Z]*\).*/\1/p')
            has_accept=$(printf '%s\n' "$rules" | grep -E -- '-p tcp.*--dport 80([^0-9]|$).*ACCEPT' | head -n1)
            if [ -z "$has_accept" ]; then
                if [ "$policy" = "DROP" ] || printf '%s\n' "$rules" | grep -Eq -- '-j (DROP|REJECT)'; then
                    if iptables -I INPUT 1 -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
                        fw_mark iptables
                    fi
                fi
            fi
        fi
    fi
    if have_cmd ip6tables; then
        if ip6tables -C INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
            :
        else
            rules6=$(ip6tables -S INPUT 2>/dev/null)
            policy6=$(printf '%s\n' "$rules6" | sed -n 's/^-P INPUT \([A-Z]*\).*/\1/p')
            has_accept6=$(printf '%s\n' "$rules6" | grep -E -- '-p tcp.*--dport 80([^0-9]|$).*ACCEPT' | head -n1)
            if [ -z "$has_accept6" ]; then
                if [ "$policy6" = "DROP" ] || printf '%s\n' "$rules6" | grep -Eq -- '-j (DROP|REJECT)'; then
                    if ip6tables -I INPUT 1 -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
                        fw_mark ip6tables
                    fi
                fi
            fi
        fi
    fi
    return 0
}

main_release() {
    svcs=$(discover_services)
    if [ -n "$svcs" ]; then
        record_services $svcs
    fi
    if [ -s "$SERVICES_FILE" ]; then
        while IFS= read -r svc; do
            [ -z "$svc" ] && continue
            stop_service "$svc"
        done < "$SERVICES_FILE"
        sleep 1
    fi
    kill_port80
    open_firewall_80
    return 0
}
main_release
FANOUT_RELEASE_80_EOF
    chmod +x "$release_80"
    cat > "$restore_80" <<'FANOUT_RESTORE_80_EOF'
#!/bin/bash
# fanout: 恢复原本监听 80 端口的服务，并撤回 release_80.sh 临时放行的防火墙 80/tcp 规则。
# 恢复失败会写 stderr 并返回非 0，不静默吞掉。

STATE_DIR="${FANOUT_80_STATE_DIR:-/root}"
SERVICES_FILE="$STATE_DIR/.fanout-80-services"
FW_FILE="$STATE_DIR/.fanout-80-firewall"
LEGACY_FILE="$STATE_DIR/last_80_occupant.txt"
# 统一用英文输出，方便解析 ufw/firewalld/nft 的状态文字
export LC_ALL=C 2>/dev/null || true

log() { echo "[restore_80] $*"; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

collect_pids() {
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
    elif have_cmd lsof; then
        lsof -t -iTCP:80 -sTCP:LISTEN 2>/dev/null | grep -E '^[0-9]+$' | sort -u
    elif have_cmd fuser; then
        fuser 80/tcp 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u
    fi
}

service_active() {
    svc="$1"
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

start_service() {
    svc="$1"
    if service_active "$svc"; then
        return 0
    fi
    if have_cmd systemctl; then
        systemctl start "$svc" >/dev/null 2>&1 || true
        sleep 1
        service_active "$svc" && return 0
    fi
    if have_cmd rc-service; then
        rc-service "$svc" start >/dev/null 2>&1 || true
        sleep 1
        service_active "$svc" && return 0
    fi
    return 1
}

close_firewall_80() {
    [ -f "$FW_FILE" ] || return 0
    while IFS= read -r backend || [ -n "$backend" ]; do
        [ -z "$backend" ] && continue
        case "$backend" in
            ufw)
                ufw delete allow 80/tcp >/dev/null 2>&1 || true
                log "已撤回 ufw 临时放行 80/tcp"
                ;;
            firewalld)
                firewall-cmd --remove-port=80/tcp >/dev/null 2>&1 || true
                log "已撤回 firewalld 临时放行 80/tcp"
                ;;
            nft)
                handles=$(nft -a list chain inet filter script_input 2>/dev/null | grep 'FanoutTemp80' | sed -n 's/.*handle \([0-9]*\).*/\1/p')
                for h in $handles; do
                    nft delete rule inet filter script_input handle "$h" >/dev/null 2>&1 || true
                done
                log "已撤回 nftables 临时放行 80/tcp"
                ;;
            iptables)
                iptables -D INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1 || true
                log "已撤回 iptables 临时放行 80/tcp"
                ;;
            ip6tables)
                ip6tables -D INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1 || true
                log "已撤回 ip6tables 临时放行 80/tcp"
                ;;
        esac
    done < "$FW_FILE"
    rm -f "$FW_FILE"
}

main_restore() {
    had_state=0
    [ -s "$SERVICES_FILE" ] && had_state=1
    [ -s "$LEGACY_FILE" ] && had_state=1
    [ -s "$FW_FILE" ] && had_state=1
    if [ "$had_state" = "0" ]; then
        return 0
    fi
    tmp="$STATE_DIR/.fanout-80-restore.tmp.$$"
    : > "$tmp"
    [ -s "$SERVICES_FILE" ] && cat "$SERVICES_FILE" >> "$tmp" 2>/dev/null
    [ -s "$LEGACY_FILE" ] && cat "$LEGACY_FILE" >> "$tmp" 2>/dev/null
    sed 's/[[:space:]]//g' "$tmp" | grep -v '^$' | sort -u > "$tmp.u"
    mv -f "$tmp.u" "$tmp" 2>/dev/null || true
    if [ -s "$tmp" ]; then
        # 有原服务要恢复：先清掉还可能占着 80 端口的残留进程（例如超时遗留的 acme standalone / socat）
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && kill -TERM "$pid" 2>/dev/null || true
        done
        sleep 1
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
        done
        n=0
        while [ "$n" -lt 10 ]; do
            live=""
            for pid in $(collect_pids); do
                kill -0 "$pid" 2>/dev/null && live="$live $pid"
            done
            [ -z "$live" ] && break
            for pid in $live; do
                kill -KILL "$pid" 2>/dev/null || true
            done
            sleep 0.5 2>/dev/null || sleep 1
            n=$((n + 1))
        done
    fi
    rc=0
    if [ -s "$tmp" ]; then
        while IFS= read -r svc; do
            [ -z "$svc" ] && continue
            if start_service "$svc"; then
                log "已恢复服务 $svc"
            else
                log "服务 $svc 恢复失败"
                echo "[restore_80] 服务 $svc 未能恢复运行" >&2
                rc=1
            fi
        done < "$tmp"
    fi
    close_firewall_80
    if [ "$rc" = "0" ]; then
        rm -f "$SERVICES_FILE" "$LEGACY_FILE" "$tmp"
    else
        # 保留待恢复的服务名单，方便面板兜底或再次执行恢复；防火墙临时规则已撤回
        if [ -s "$tmp" ]; then
            cp -f "$tmp" "$SERVICES_FILE" 2>/dev/null || cat "$tmp" > "$SERVICES_FILE"
        fi
        rm -f "$tmp"
    fi
    return "$rc"
}
main_restore
FANOUT_RESTORE_80_EOF
    chmod +x "$restore_80"
    # 旧版把钩子写在 $HOME/.acme.sh/release_80.sh / restore_80.sh，已签发域名的 acme 配置里记的仍是那个路径；
    # 同步一份过去，旧域名自动续期也能用上新逻辑（状态文件统一在 /root/.fanout-80-*）。
    if [ -d "$HOME/.acme.sh" ]; then
        cp -f "$release_80" "$HOME/.acme.sh/release_80.sh" 2>/dev/null && chmod +x "$HOME/.acme.sh/release_80.sh" 2>/dev/null || true
        cp -f "$restore_80" "$HOME/.acme.sh/restore_80.sh" 2>/dev/null && chmod +x "$HOME/.acme.sh/restore_80.sh" 2>/dev/null || true
    fi
    local -a ip_sources=()
    local local_ipv4
    local local_ipv6
    local_ipv4=$(curl -4 -fsSL --max-time 8 https://icanhazip.com 2>/dev/null | tr -d '[:space:]')
    local_ipv6=$(curl -6 -fsSL --max-time 8 https://icanhazip.com 2>/dev/null | tr -d '[:space:]')
    if [[ -n "$local_ipv4" ]]; then
        ip_sources+=("本机IP|$local_ipv4")
    fi
    if [[ -n "$local_ipv6" ]]; then
        ip_sources+=("本机IP|$local_ipv6")
    fi
    local list_file
    local tunnel_name
    local tunnel_ip
    for list_file in /etc/tunnel64/*.list; do
        [[ -f "$list_file" ]] || continue
        tunnel_name=$(basename "$list_file")
        tunnel_name="${tunnel_name%%-*}"
        while IFS= read -r tunnel_ip || [[ -n "$tunnel_ip" ]]; do
            tunnel_ip=$(echo "$tunnel_ip" | xargs)
            [[ -z "$tunnel_ip" ]] && continue
            [[ "$tunnel_ip" =~ ^# ]] && continue
            ip_sources+=("${tunnel_name} IP|${tunnel_ip}")
        done < "$list_file"
    done
    if [[ ${#ip_sources[@]} -eq 0 ]]; then
        red "没有检测到任何 IP！"
        return 1
    fi
    echo
    skyblue "检测到以下 IP："
    echo
    local i
    local item
    local source
    local ip
    for i in "${!ip_sources[@]}"; do
        item="${ip_sources[$i]}"
        source="${item%%|*}"
        ip="${item#*|}"
        echo " $((i + 1))) ${source}: ${ip}"
    done
    echo
    local ip_choice
    reading "请选择要申请证书的 IP [1-${#ip_sources[@]}]: " ip_choice
    if ! [[ "$ip_choice" =~ ^[0-9]+$ ]]; then
        red "无效选择！"
        return 1
    fi
    if (( ip_choice < 1 || ip_choice > ${#ip_sources[@]} )); then
        red "无效选择！"
        return 1
    fi
    item="${ip_sources[$((ip_choice - 1))]}"
    source="${item%%|*}"
    ip="${item#*|}"
    echo
    skyblue "已选择：${source}: ${ip}"
    local save_path="/root/cert/${ip}"
    mkdir -p "$save_path"
    skyblue "正在为 ${source} ${ip} 申请 IP 证书..."
    trap '"$restore_80" >/dev/null 2>&1; _reset_int_trap; red "已取消，正在恢复 80 端口服务"; exit 130' INT TERM
    if ! "$acme_cmd" \
        --issue \
        -d "$ip" \
        --standalone \
        --httpport 80 \
        -k ec-256 \
        --server letsencrypt \
        --cert-profile shortlived \
        --days 3 \
        --force \
        --pre-hook "$release_80" \
        --post-hook "$restore_80"
    then
        "$restore_80" >/dev/null 2>&1
        _reset_int_trap
        red "${source}: ${ip} 证书申请失败！"
        return 1
    fi
    "$restore_80" >/dev/null 2>&1
    if ! "$acme_cmd" \
        --installcert \
        -d "$ip" \
        --key-file "${save_path}/privkey.pem" \
        --fullchain-file "${save_path}/fullchain.pem" \
        --ecc \
        --pre-hook "$release_80" \
        --post-hook "$restore_80" \
        --reloadcmd "$ACME_RELOAD_CMD"
    then
        "$restore_80" >/dev/null 2>&1
        _reset_int_trap
        red "${source}: ${ip} 证书安装失败！"
        return 1
    fi
    if [[ ! -f "${save_path}/fullchain.pem" || ! -f "${save_path}/privkey.pem" ]]; then
        _reset_int_trap
        red "${source}: ${ip} 证书文件生成失败！"
        return 1
    fi
    chmod 600 "${save_path}/privkey.pem"
    domain="$ip"
    cert_file="${save_path}/fullchain.pem"
    key_file="${save_path}/privkey.pem"
    echo
    green "申请成功！"
    green "${source}: ${domain}"
    green "证书: ${cert_file}"
    green "私钥: ${key_file}"
    "$acme_cmd" --upgrade --auto-upgrade >/dev/null 2>&1
    _reset_int_trap
    return 0
}
# 80 端口申请模式
run_ssl_task() {
    local request_domain="$1"
    [[ -z "$request_domain" ]] && reading "请输入域名: " request_domain
    request_domain=$(echo "$request_domain" | tr -d '[:space:]')
    [[ -z "$request_domain" ]] && {
        red "域名不能为空"
        return 1
    }
    domain=""
    cert_file=""
    key_file=""
    manage_packages "install" "curl" "socat" "cron" "psmisc"
    mkdir -p "$HOME/.acme.sh"
    local release_80="/root/release_80.sh"
    local restore_80="/root/restore_80.sh"
    mkdir -p /root
    cat > "$release_80" <<'FANOUT_RELEASE_80_EOF'
#!/bin/bash
# fanout: 临时释放 80 端口（acme.sh 80 端口 standalone / IP 证书申请与续期）
# 记录原本监听 80 端口的服务、停止它们、清理残留占用，并临时放行防火墙 80/tcp。
# 与 restore_80.sh 配对；状态保存在 ${FANOUT_80_STATE_DIR:-/root}。

STATE_DIR="${FANOUT_80_STATE_DIR:-/root}"
SERVICES_FILE="$STATE_DIR/.fanout-80-services"
FW_FILE="$STATE_DIR/.fanout-80-firewall"
LEGACY_FILE="$STATE_DIR/last_80_occupant.txt"
# 统一用英文输出，方便解析 ufw/firewalld/nft 的状态文字
export LC_ALL=C 2>/dev/null || true
mkdir -p "$STATE_DIR" 2>/dev/null || true

log() { echo "[release_80] $*"; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

collect_pids() {
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
    elif have_cmd lsof; then
        lsof -t -iTCP:80 -sTCP:LISTEN 2>/dev/null | grep -E '^[0-9]+$' | sort -u
    elif have_cmd fuser; then
        fuser 80/tcp 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u
    fi
}

proc_table() {
    # 每行：PID 进程名
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o '"[^"]*",pid=[0-9]*' | sed 's/^"\([^"]*\)",pid=\([0-9]*\)/\2 \1/'
    fi
    for pid in $(collect_pids); do
        name=$(cat "/proc/$pid/comm" 2>/dev/null | tr -d '\n')
        [ -n "$name" ] && echo "$pid $name"
    done
}

systemd_unit_of_pid() {
    cg=$(cat "/proc/$1/cgroup" 2>/dev/null | head -n1)
    echo "$cg" | sed -n 's|.*/\([^/]*\.service\)$|\1|p' | head -n1 | sed 's/\.service$//'
}

service_active() {
    svc="$1"
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

service_known() {
    svc="$1"
    if have_cmd systemctl; then
        systemctl cat "$svc" >/dev/null 2>&1 && return 0
        systemctl is-active "$svc" >/dev/null 2>&1 && return 0
        systemctl is-enabled "$svc" >/dev/null 2>&1 && return 0
    fi
    if have_cmd rc-service; then
        rc-service "$svc" status >/dev/null 2>&1 && return 0
        [ -f "/etc/init.d/$svc" ] && return 0
    fi
    return 1
}

service_ignored() {
    # 跳过 docker.service / containerd.service：docker-proxy 发布 80 端口时进程挂在 docker.service 下，
    # 停掉它会把整机所有容器一起停掉
    case "$1" in
        docker|docker.service|containerd|containerd.service) return 0 ;;
    esac
    return 1
}

service_candidates_for() {
    case "$1" in
        nginx) echo "nginx openresty" ;;
        openresty) echo "openresty nginx" ;;
        apache2) echo "apache2 apache httpd" ;;
        httpd) echo "httpd apache2 apache" ;;
        apache) echo "apache apache2 httpd" ;;
        caddy) echo "caddy" ;;
        haproxy) echo "haproxy" ;;
        sing-box) echo "sing-box" ;;
        traefik) echo "traefik" ;;
        envoy) echo "envoy" ;;
        fanout) echo "fanout" ;;
        nginx*) echo "nginx openresty" ;;
        *) echo "$1" ;;
    esac
}

discover_services() {
    svcs=""
    add_svc() {
        case " $svcs " in
            *" $1 "*) ;;
            *) svcs="${svcs:+$svcs }$1" ;;
        esac
    }
    table=$(proc_table | sort -u)
    for pid in $(collect_pids); do
        unit=$(systemd_unit_of_pid "$pid")
        if [ -n "$unit" ] && ! service_ignored "$unit" && service_known "$unit"; then
            add_svc "$unit"
        fi
        name=$(printf '%s\n' "$table" | awk -v p="$pid" '$1==p {print $2; exit}')
        [ -z "$name" ] && name=$(cat "/proc/$pid/comm" 2>/dev/null)
        if [ -n "$name" ]; then
            cands=$(service_candidates_for "$name")
            exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
            case "$exe" in
                *openresty*) cands="openresty nginx" ;;
            esac
            for cand in $cands; do
                service_ignored "$cand" && continue
                if service_active "$cand"; then
                    add_svc "$cand"
                    break
                fi
            done
        fi
    done
    printf '%s\n' $svcs
}

record_services() {
    existing=""
    [ -f "$SERVICES_FILE" ] && existing=$(cat "$SERVICES_FILE" 2>/dev/null)
    [ -f "$LEGACY_FILE" ] && existing="$existing
$(cat "$LEGACY_FILE" 2>/dev/null)"
    tmp="$STATE_DIR/.fanout-80-services.tmp.$$"
    {
        for s in "$@"; do
            [ -n "$s" ] && printf '%s\n' "$s"
        done
        printf '%s\n' "$existing"
    } | tr -d ' \t\r' | grep -v '^$' | sort -u > "$tmp"
    if [ -s "$tmp" ]; then
        mv -f "$tmp" "$SERVICES_FILE" 2>/dev/null || { cat "$tmp" > "$SERVICES_FILE"; rm -f "$tmp"; }
        first=$(head -n1 "$SERVICES_FILE")
        [ -n "$first" ] && printf '%s\n' "$first" > "$LEGACY_FILE"
    else
        rm -f "$tmp"
    fi
}

stop_service() {
    svc="$1"
    service_ignored "$svc" && return 1
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        systemctl stop "$svc" >/dev/null 2>&1
        log "已停止服务 $svc"
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        rc-service "$svc" stop >/dev/null 2>&1
        log "已停止服务 $svc"
        return 0
    fi
    return 1
}

kill_port80() {
    for pid in $(collect_pids); do
        kill -0 "$pid" 2>/dev/null || continue
        kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 1
    for pid in $(collect_pids); do
        kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    done
    if have_cmd fuser; then
        fuser -k -9 80/tcp >/dev/null 2>&1 || true
    fi
    n=0
    while [ "$n" -lt 10 ]; do
        live=""
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && live="$live $pid"
        done
        [ -z "$live" ] && break
        for pid in $live; do
            kill -KILL "$pid" 2>/dev/null || true
        done
        sleep 0.5 2>/dev/null || sleep 1
        n=$((n + 1))
    done
}

fw_mark() {
    backend="$1"
    [ -f "$FW_FILE" ] || : > "$FW_FILE"
    grep -Fxq "$backend" "$FW_FILE" 2>/dev/null || echo "$backend" >> "$FW_FILE"
    log "已临时放行防火墙 80/tcp（$backend）"
}

open_firewall_80() {
    # 之前已经临时放行过：保留原记录，不再把已加的规则误判成“原本就放行”
    if [ -s "$FW_FILE" ]; then
        return 0
    fi
    if have_cmd ufw; then
        ust=$(ufw status 2>/dev/null)
        if printf '%s\n' "$ust" | grep -q 'Status: active'; then
            if printf '%s\n' "$ust" | grep -Eq '(^|[[:space:]])80(/tcp)?([[:space:]]+\(v6\))?[[:space:]]+ALLOW'; then
                log "ufw 已放行 80 端口，无需改动"
            else
                if ufw allow 80/tcp >/dev/null 2>&1; then
                    fw_mark ufw
                fi
            fi
        fi
    fi
    if have_cmd firewall-cmd; then
        if [ "$(firewall-cmd --state 2>/dev/null)" = "running" ]; then
            if firewall-cmd --query-port=80/tcp >/dev/null 2>&1 || firewall-cmd --query-service=http >/dev/null 2>&1; then
                log "firewalld 已放行 80 端口，无需改动"
            else
                if firewall-cmd --add-port=80/tcp >/dev/null 2>&1; then
                    fw_mark firewalld
                fi
            fi
        fi
    fi
    if have_cmd nft; then
        input=$(nft list chain inet filter input 2>/dev/null)
        chain=$(nft list chain inet filter script_input 2>/dev/null)
        if [ -n "$input" ] || [ -n "$chain" ]; then
            if printf '%s\n%s\n' "$chain" "$input" | grep -Eq 'tcp dport 80([[:space:],;]|$).*accept'; then
                log "nftables 已放行 80 端口，无需改动"
            else
                policy=$(printf '%s\n' "$input" | sed -n 's/.*policy \([a-z]*\).*/\1/p' | head -n1)
                if [ "$policy" = "drop" ] || [ "$policy" = "reject" ] || printf '%s\n' "$chain" | grep -qE 'drop|reject'; then
                    if nft add rule inet filter script_input tcp dport 80 accept comment FanoutTemp80 >/dev/null 2>&1; then
                        fw_mark nft
                    fi
                fi
            fi
        fi
    fi
    if have_cmd iptables; then
        if iptables -C INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
            log "iptables 已放行 80 端口，无需改动"
        else
            rules=$(iptables -S INPUT 2>/dev/null)
            policy=$(printf '%s\n' "$rules" | sed -n 's/^-P INPUT \([A-Z]*\).*/\1/p')
            has_accept=$(printf '%s\n' "$rules" | grep -E -- '-p tcp.*--dport 80([^0-9]|$).*ACCEPT' | head -n1)
            if [ -z "$has_accept" ]; then
                if [ "$policy" = "DROP" ] || printf '%s\n' "$rules" | grep -Eq -- '-j (DROP|REJECT)'; then
                    if iptables -I INPUT 1 -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
                        fw_mark iptables
                    fi
                fi
            fi
        fi
    fi
    if have_cmd ip6tables; then
        if ip6tables -C INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
            :
        else
            rules6=$(ip6tables -S INPUT 2>/dev/null)
            policy6=$(printf '%s\n' "$rules6" | sed -n 's/^-P INPUT \([A-Z]*\).*/\1/p')
            has_accept6=$(printf '%s\n' "$rules6" | grep -E -- '-p tcp.*--dport 80([^0-9]|$).*ACCEPT' | head -n1)
            if [ -z "$has_accept6" ]; then
                if [ "$policy6" = "DROP" ] || printf '%s\n' "$rules6" | grep -Eq -- '-j (DROP|REJECT)'; then
                    if ip6tables -I INPUT 1 -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1; then
                        fw_mark ip6tables
                    fi
                fi
            fi
        fi
    fi
    return 0
}

main_release() {
    svcs=$(discover_services)
    if [ -n "$svcs" ]; then
        record_services $svcs
    fi
    if [ -s "$SERVICES_FILE" ]; then
        while IFS= read -r svc; do
            [ -z "$svc" ] && continue
            stop_service "$svc"
        done < "$SERVICES_FILE"
        sleep 1
    fi
    kill_port80
    open_firewall_80
    return 0
}
main_release
FANOUT_RELEASE_80_EOF
    chmod +x "$release_80"
    cat > "$restore_80" <<'FANOUT_RESTORE_80_EOF'
#!/bin/bash
# fanout: 恢复原本监听 80 端口的服务，并撤回 release_80.sh 临时放行的防火墙 80/tcp 规则。
# 恢复失败会写 stderr 并返回非 0，不静默吞掉。

STATE_DIR="${FANOUT_80_STATE_DIR:-/root}"
SERVICES_FILE="$STATE_DIR/.fanout-80-services"
FW_FILE="$STATE_DIR/.fanout-80-firewall"
LEGACY_FILE="$STATE_DIR/last_80_occupant.txt"
# 统一用英文输出，方便解析 ufw/firewalld/nft 的状态文字
export LC_ALL=C 2>/dev/null || true

log() { echo "[restore_80] $*"; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

collect_pids() {
    if have_cmd ss; then
        ss -tulpn 'sport = :80' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
    elif have_cmd lsof; then
        lsof -t -iTCP:80 -sTCP:LISTEN 2>/dev/null | grep -E '^[0-9]+$' | sort -u
    elif have_cmd fuser; then
        fuser 80/tcp 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u
    fi
}

service_active() {
    svc="$1"
    if have_cmd systemctl && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    if have_cmd rc-service && rc-service "$svc" status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

start_service() {
    svc="$1"
    if service_active "$svc"; then
        return 0
    fi
    if have_cmd systemctl; then
        systemctl start "$svc" >/dev/null 2>&1 || true
        sleep 1
        service_active "$svc" && return 0
    fi
    if have_cmd rc-service; then
        rc-service "$svc" start >/dev/null 2>&1 || true
        sleep 1
        service_active "$svc" && return 0
    fi
    return 1
}

close_firewall_80() {
    [ -f "$FW_FILE" ] || return 0
    while IFS= read -r backend || [ -n "$backend" ]; do
        [ -z "$backend" ] && continue
        case "$backend" in
            ufw)
                ufw delete allow 80/tcp >/dev/null 2>&1 || true
                log "已撤回 ufw 临时放行 80/tcp"
                ;;
            firewalld)
                firewall-cmd --remove-port=80/tcp >/dev/null 2>&1 || true
                log "已撤回 firewalld 临时放行 80/tcp"
                ;;
            nft)
                handles=$(nft -a list chain inet filter script_input 2>/dev/null | grep 'FanoutTemp80' | sed -n 's/.*handle \([0-9]*\).*/\1/p')
                for h in $handles; do
                    nft delete rule inet filter script_input handle "$h" >/dev/null 2>&1 || true
                done
                log "已撤回 nftables 临时放行 80/tcp"
                ;;
            iptables)
                iptables -D INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1 || true
                log "已撤回 iptables 临时放行 80/tcp"
                ;;
            ip6tables)
                ip6tables -D INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1 || true
                log "已撤回 ip6tables 临时放行 80/tcp"
                ;;
        esac
    done < "$FW_FILE"
    rm -f "$FW_FILE"
}

main_restore() {
    had_state=0
    [ -s "$SERVICES_FILE" ] && had_state=1
    [ -s "$LEGACY_FILE" ] && had_state=1
    [ -s "$FW_FILE" ] && had_state=1
    if [ "$had_state" = "0" ]; then
        return 0
    fi
    tmp="$STATE_DIR/.fanout-80-restore.tmp.$$"
    : > "$tmp"
    [ -s "$SERVICES_FILE" ] && cat "$SERVICES_FILE" >> "$tmp" 2>/dev/null
    [ -s "$LEGACY_FILE" ] && cat "$LEGACY_FILE" >> "$tmp" 2>/dev/null
    sed 's/[[:space:]]//g' "$tmp" | grep -v '^$' | sort -u > "$tmp.u"
    mv -f "$tmp.u" "$tmp" 2>/dev/null || true
    if [ -s "$tmp" ]; then
        # 有原服务要恢复：先清掉还可能占着 80 端口的残留进程（例如超时遗留的 acme standalone / socat）
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && kill -TERM "$pid" 2>/dev/null || true
        done
        sleep 1
        for pid in $(collect_pids); do
            kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
        done
        n=0
        while [ "$n" -lt 10 ]; do
            live=""
            for pid in $(collect_pids); do
                kill -0 "$pid" 2>/dev/null && live="$live $pid"
            done
            [ -z "$live" ] && break
            for pid in $live; do
                kill -KILL "$pid" 2>/dev/null || true
            done
            sleep 0.5 2>/dev/null || sleep 1
            n=$((n + 1))
        done
    fi
    rc=0
    if [ -s "$tmp" ]; then
        while IFS= read -r svc; do
            [ -z "$svc" ] && continue
            if start_service "$svc"; then
                log "已恢复服务 $svc"
            else
                log "服务 $svc 恢复失败"
                echo "[restore_80] 服务 $svc 未能恢复运行" >&2
                rc=1
            fi
        done < "$tmp"
    fi
    close_firewall_80
    if [ "$rc" = "0" ]; then
        rm -f "$SERVICES_FILE" "$LEGACY_FILE" "$tmp"
    else
        # 保留待恢复的服务名单，方便面板兜底或再次执行恢复；防火墙临时规则已撤回
        if [ -s "$tmp" ]; then
            cp -f "$tmp" "$SERVICES_FILE" 2>/dev/null || cat "$tmp" > "$SERVICES_FILE"
        fi
        rm -f "$tmp"
    fi
    return "$rc"
}
main_restore
FANOUT_RESTORE_80_EOF
    chmod +x "$restore_80"
    # 旧版把钩子写在 $HOME/.acme.sh/release_80.sh / restore_80.sh，已签发域名的 acme 配置里记的仍是那个路径；
    # 同步一份过去，旧域名自动续期也能用上新逻辑（状态文件统一在 /root/.fanout-80-*）。
    if [ -d "$HOME/.acme.sh" ]; then
        cp -f "$release_80" "$HOME/.acme.sh/release_80.sh" 2>/dev/null && chmod +x "$HOME/.acme.sh/release_80.sh" 2>/dev/null || true
        cp -f "$restore_80" "$HOME/.acme.sh/restore_80.sh" 2>/dev/null && chmod +x "$HOME/.acme.sh/restore_80.sh" 2>/dev/null || true
    fi
    local acme_cmd="$HOME/.acme.sh/acme.sh"
    if [[ ! -f "$acme_cmd" ]]; then
        skyblue "正在安装 acme.sh..."
        _acme_tmp=$(mktemp /tmp/acme.XXXXXX)
        if verified_download "https://get.acme.sh" "$_acme_tmp" "acme.sh"; then
            sh "$_acme_tmp" email="cert_${RANDOM}@gmail.com" >/dev/null 2>&1
        else
            red "acme.sh 下载失败或校验未通过"
        fi
        rm -f "$_acme_tmp"
        if [[ ! -f "$acme_cmd" ]]; then
            manage_packages "install" "git"
            rm -rf "$HOME/acme_git_tmp"
            git clone \
                "https://github.com/acmesh-official/acme.sh.git" \
                "$HOME/acme_git_tmp" >/dev/null 2>&1
            if [[ -d "$HOME/acme_git_tmp" ]]; then
                (
                    cd "$HOME/acme_git_tmp" &&
                    ./acme.sh \
                        --install \
                        -m "cert_${RANDOM}@gmail.com"
                ) >/dev/null 2>&1
                rm -rf "$HOME/acme_git_tmp"
            fi
        fi
    fi
    if [[ ! -f "$acme_cmd" ]]; then
        red "错误：acme.sh 安装失败！"
        return 1
    fi
    "$acme_cmd" \
        --set-default-ca \
        --server letsencrypt >/dev/null 2>&1
    local save_path="/root/cert/${request_domain}"
    mkdir -p "$save_path"
    skyblue "正在为 ${request_domain} 申请证书..."
    trap '"$restore_80" >/dev/null 2>&1; _reset_int_trap; red "已取消，正在恢复 80 端口服务"; exit 130' INT TERM
    if ! "$acme_cmd" \
        --issue \
        -d "$request_domain" \
        --standalone \
        --httpport 80 \
        --force \
        --pre-hook "$release_80" \
        --post-hook "$restore_80"
    then
        # 即使失败，也尝试恢复服务
        "$restore_80" >/dev/null 2>&1
        _reset_int_trap
        red "申请失败，请检查 80 端口或域名解析状态！"
        return 1
    fi
    "$restore_80" >/dev/null 2>&1
    if ! "$acme_cmd" \
        --installcert \
        -d "$request_domain" \
        --key-file "${save_path}/privkey.pem" \
        --fullchain-file "${save_path}/fullchain.pem" \
        --pre-hook "$release_80" \
        --post-hook "$restore_80" \
        --reloadcmd "$ACME_RELOAD_CMD"
    then
        _reset_int_trap
        red "证书安装失败！"
        return 1
    fi
    if [[ ! -f "${save_path}/fullchain.pem" ||
          ! -f "${save_path}/privkey.pem" ]]; then
        _reset_int_trap
        red "证书文件生成失败！"
        return 1
    fi
    chmod 600 "${save_path}/privkey.pem"
    domain="$request_domain"
    cert_file="${save_path}/fullchain.pem"
    key_file="${save_path}/privkey.pem"
    green "申请成功！"
    green "域名: ${domain}"
    green "证书: ${cert_file}"
    green "私钥: ${key_file}"
    "$acme_cmd" \
        --upgrade \
        --auto-upgrade >/dev/null 2>&1
    _reset_int_trap
    return 0
}
#证书申请
issue_cf_dns_cert() {
    case "$CF_AUTH_TYPE" in
        token)
            if [[ -z "$CF_TOKEN" ]]; then
                red "Cloudflare API Token 不存在！"
                return 1
            fi
            ;;
        global)
            if [[ -z "$CF_EMAIL" || -z "$CF_KEY" ]]; then
                red "Cloudflare Global API Key 信息不完整！"
                return 1
            fi
            ;;
        *)
            red "未检测到有效的 Cloudflare 认证方式！"
            return 1
            ;;
    esac
    cf_select_zone || return 1
    echo
    echo "=========================================="
    skyblue "请选择证书域名模式："
    echo "  1) 直接使用 $zone_domain"
    echo "  2) 在 $zone_domain 前添加前缀"
    echo "  3) 申请泛域名证书"
	echo "  4) 申请 Cloudflare Origin CA 15年证书"
    echo "=========================================="
    local mode
    reading "请输入数字 [1-4]: " mode
    local cert_domain
	local origin_ca=0
    case "$mode" in
        1)
            cert_domain="$zone_domain"
            ;;
        2)
            local prefix
            reading "请输入前缀，例如 node: " prefix
            prefix=$(echo "$prefix" | tr -d '[:space:]')
            [[ -z "$prefix" ]] && {
                red "前缀不能为空！"
                return 1
            }
            prefix="${prefix%.}"
            if [[ ! "$prefix" =~ ^[a-zA-Z0-9-]+$ ]]; then
                red "前缀只能是单段, 不能包含点号！"
                return 1
            fi
            cert_domain="${prefix}.${zone_domain}"
            ;;
        3)
            cert_domain="*.${zone_domain}"
            ;;
		4)
    origin_ca=1
    echo
    skyblue "请选择 Origin CA 证书域名："
    echo "  1) $zone_domain  （根域名证书，例如 example.com）"
    echo "  2) 子域名前缀   （例如 node → node.$zone_domain）"
    echo "  3) 泛域名证书   （例如 *.$zone_domain，可匹配所有子域名）"
    echo "=========================================="
    local ca_mode
    reading "请输入数字 [1-3]: " ca_mode
    case "$ca_mode" in
        1)
            cert_domain="$zone_domain"
            ;;
        2)
            local prefix
            reading "请输入前缀，例如 node: " prefix
            prefix=$(echo "$prefix" | tr -d '[:space:]')
            [[ -z "$prefix" ]] && {
                red "前缀不能为空！"
                return 1
            }
            cert_domain="${prefix}.${zone_domain}"
            ;;
        3)
            cert_domain="*.${zone_domain}"
            ;;
        *)
    red "无效选择！"
    return 1
    ;;
    esac
    ;;
        *)
            red "无效选择！"
            return 1
            ;;
    esac
    echo
    green "证书域名: $cert_domain"
    green "Cloudflare Zone: $zone_domain"
    green "Zone ID: $zone_id"
    manage_packages "install" "curl" "socat" "cron" "psmisc"
    local acme_cmd="$HOME/.acme.sh/acme.sh"
    if [[ ! -f "$acme_cmd" ]]; then
        skyblue "正在安装 acme.sh..."
        rm -rf "$HOME/.acme.sh"
        _acme_tmp=$(mktemp /tmp/acme.XXXXXX) || { red "创建临时文件失败"; return 1; }
        if verified_download "https://get.acme.sh" "$_acme_tmp" "acme.sh"; then
            chmod +x "$_acme_tmp"
            bash "$_acme_tmp"
        else
            red "acme.sh 下载失败或校验未通过"
        fi
        rm -f "$_acme_tmp"
        if [[ ! -f "$acme_cmd" ]]; then
            red "acme.sh 安装失败！"
            return 1
        fi
    fi
    # acme.sh 会优先读 account.conf 里上次保存的 SAVED_CF_Token / CF_Account_ID / CF_Zone_ID：
    # 换认证方式或换账号后旧值会覆盖这次输入的，先清掉，再按本次选择导出
    local acme_conf="$HOME/.acme.sh/account.conf"
    [[ -f "$acme_conf" ]] && sed -i '/^SAVED_CF_Token=/d;/^SAVED_CF_Account_ID=/d;/^SAVED_CF_Zone_ID=/d;/^SAVED_CF_Key=/d;/^SAVED_CF_Email=/d' "$acme_conf"
    unset CF_Token CF_Account_ID CF_Zone_ID CF_Key CF_Email
    if [[ "$CF_AUTH_TYPE" == "token" ]]; then
        export CF_Token="$CF_TOKEN"
        skyblue "当前使用 Cloudflare API Token"
    elif [[ "$CF_AUTH_TYPE" == "global" ]]; then
        export CF_Email="$CF_EMAIL"
        export CF_Key="$CF_KEY"
        skyblue "当前使用 Cloudflare Global API Key"
    fi
    "$acme_cmd" \
        --set-default-ca \
        --server letsencrypt >/dev/null 2>&1
    local save_path="/root/cert/${cert_domain}"
    mkdir -p "$save_path"
    skyblue "正在申请证书..."
    skyblue "证书域名: $cert_domain"
	if [[ "$origin_ca" == "1" ]]; then
    issue_cf_origin_ca "$cert_domain" || return 1
    return 0
    fi
    if "$acme_cmd" \
        --issue \
        --dns dns_cf \
        -d "$cert_domain" \
        --keylength ec-256 \
        --force
    then
        if "$acme_cmd" \
            --installcert \
            -d "$cert_domain" \
            --ecc \
            --key-file "${save_path}/privkey.pem" \
            --fullchain-file "${save_path}/fullchain.pem" \
            --reloadcmd "$ACME_RELOAD_CMD"
        then
            if [[ ! -f "${save_path}/fullchain.pem" ||
                  ! -f "${save_path}/privkey.pem" ]]; then
                red "证书文件生成失败！"
                return 1
            fi
            chmod 600 "${save_path}/privkey.pem"
            domain="$cert_domain"
            cert_file="${save_path}/fullchain.pem"
            key_file="${save_path}/privkey.pem"
            # 只在该域名还没有任何 DNS 记录时才自动添加，避免覆盖已有解析（主站、灰云节点等）
            raw_ip=$(get_realip)
            if [[ -n "$raw_ip" && "$cert_domain" != \** ]]; then
                local _dns_n
                _dns_n=$(cf_call GET "/zones/${zone_id}/dns_records?name=${cert_domain}" 2>/dev/null | jq -r '.result | length' 2>/dev/null)
                if [[ "$_dns_n" == "0" ]]; then
                    cf_upsert_dns "$zone_id" "$cert_domain" "$raw_ip"
                elif [[ -n "$_dns_n" ]]; then
                    yellow "已存在 ${cert_domain} 的 DNS 记录，未改动"
                fi
            fi
            green "=========================================="
            green "证书申请成功！"
            green "=========================================="
            green "域名: $cert_domain"
            green "证书: ${save_path}/fullchain.pem"
            green "私钥: ${save_path}/privkey.pem"
            green "=========================================="
            "$acme_cmd" \
                --upgrade \
                --auto-upgrade >/dev/null 2>&1
            return 0
        else
            red "证书安装失败！"
            return 1
        fi
    else
        red "证书申请失败！"
        red "请检查 Cloudflare 权限或 acme.sh 日志。"
        return 1
    fi
}
#Cloudflare 15年证书
issue_cf_origin_ca() {
    local ca_domain="$1"
    local save_path="/root/cert/${ca_domain}"
    mkdir -p "$save_path"
    skyblue "正在生成 Origin CA 私钥..."
    openssl ecparam \
        -genkey \
        -name prime256v1 \
        -out "${save_path}/privkey.pem.new" || { red "生成 Origin CA 私钥失败"; return 1; }
    skyblue "正在生成 CSR..."
    openssl req \
        -new \
        -key "${save_path}/privkey.pem.new" \
        -subj "/CN=${ca_domain}" \
        -out "${save_path}/request.csr" || { red "生成 CSR 失败"; return 1; }
    local csr
    csr=$(cat "${save_path}/request.csr")
    skyblue "正在申请 Cloudflare Origin CA 证书..."
    local result
    if [[ "$CF_AUTH_TYPE" == "token" ]]; then

    result=$(curl -sS \
    -X POST \
    "https://api.cloudflare.com/client/v4/certificates" \
    -H "Authorization: Bearer $CF_TOKEN" \
    -H "Content-Type: application/json" \
    --data "$(jq -n --arg d "$ca_domain" --arg csr "$csr" '{hostnames: [$d], requested_validity: 5475, request_type: "origin-ecc", csr: $csr}')")
    elif [[ "$CF_AUTH_TYPE" == "global" ]]; then
    result=$(curl -sS \
    -X POST \
    "https://api.cloudflare.com/client/v4/certificates" \
    -H "X-Auth-Email: $CF_EMAIL" \
    -H "X-Auth-Key: $CF_KEY" \
    -H "Content-Type: application/json" \
    --data "$(jq -n --arg d "$ca_domain" --arg csr "$csr" '{hostnames: [$d], requested_validity: 5475, request_type: "origin-ecc", csr: $csr}')")
else
    red "Cloudflare 认证方式错误"
    return 1
fi
    local cert
    cert=$(echo "$result" | jq -r '.result.certificate')
    if [[ "$cert" == "null" || -z "$cert" ]]; then
        rm -f "${save_path}/privkey.pem.new" "${save_path}/request.csr"
        red "Origin CA 申请失败"
        echo "$result"
        return 1
    fi
    echo "$cert" > "${save_path}/fullchain.pem"
    mv -f "${save_path}/privkey.pem.new" "${save_path}/privkey.pem"
    rm -f "${save_path}/request.csr"
    chmod 600 "${save_path}/privkey.pem"
    cert_file="${save_path}/fullchain.pem"
    key_file="${save_path}/privkey.pem"
	domain="$ca_domain"
    green "=========================================="
    green "Cloudflare Origin CA 证书申请成功"
    green "域名: $domain"
    green "证书: ${save_path}/fullchain.pem"
    green "私钥: ${save_path}/privkey.pem"
    green "=========================================="
	return 0
}

# 域名走 Cloudflare 代理（小黄云）时，只有这些 HTTPS 端口能通
cf_port_warn() {
    local d="$1" p="$2" ip
    case " 443 2053 2083 2087 2096 8443 " in *" $p "*) return 0 ;; esac
    ip=$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}')
    [ -z "$ip" ] && return 0
    if curl -s --max-time 5 https://www.cloudflare.com/ips-v4 2>/dev/null | grep -q . ; then
        if python3 -c "import ipaddress,sys,urllib.request;ip=ipaddress.ip_address(sys.argv[1]);r=urllib.request.urlopen('https://www.cloudflare.com/ips-v4',timeout=5).read().decode().split();sys.exit(0 if any(ip in ipaddress.ip_network(n) for n in r) else 1)" "$ip" 2>/dev/null; then
            yellow "注意：${d} 开着 Cloudflare 代理，端口 ${p} 不通。改用 443/2053/2083/2087/2096/8443，或在 Cloudflare 关掉小黄云。"
        fi
    fi
    return 0
}
# 清掉 sites-enabled 里指向已删除文件的断链，否则 nginx -t 直接失败
nginx_prune_dangling() {
    local f
    for f in /etc/nginx/sites-enabled/*; do
        [ -L "$f" ] && [ ! -e "$f" ] && rm -f "$f"
    done
    return 0
}
# 综合证书检查与申请 调用check_and_issue_ssl [域名] || return 1
# 证书是否已被 nginx 使用：某个 nginx 配置引用了该证书目录，或 server_name 里有这个域名/IP
cert_used_by_nginx() {
    local d="$1" path="$2" f files=()
    # 只读真实存在的文件：sites-enabled 里可能有指向已删除配置的断链
    for f in /etc/nginx/nginx.conf /etc/nginx/conf.d/*.conf /etc/nginx/sites-enabled/*; do
        [ -f "$f" ] && [ -r "$f" ] && files+=("$f")
    done
    [ ${#files[@]} -eq 0 ] && return 1
    grep -qsF "${path}/" "${files[@]}" && return 0
    awk -v d="$d" '
        { sub(/#.*/, "") }
        {
            for (i = 1; i <= NF; i++) {
                if ($i == "server_name") { on = 1; continue }
                if (!on) continue
                n = $i; e = (n ~ /;/); sub(/;.*$/, "", n)
                if (n == d || n == "[" d "]") f = 1
                if (e) on = 0
            }
        }
        END { exit !f }
    ' "${files[@]}" 2>/dev/null
}
check_and_issue_ssl() {
    local input_domain="$1"

    domain=""
    cert_file=""
    key_file=""

    if [[ -z "$input_domain" ]]; then
        local cert_domains=()
        local cert_paths=()
        local dir
        local d_name

        shopt -s nullglob

        for dir in /root/cert/* /etc/nginx/cert/*; do
            if [[ -d "$dir" &&
                  -f "$dir/fullchain.pem" &&
                  -f "$dir/privkey.pem" ]]; then
                d_name=$(basename "$dir")
                if [[ ! " ${cert_domains[*]} " =~ " ${d_name} " ]]; then
                    cert_domains+=("$d_name")
                    cert_paths+=("$dir")
                fi
            fi
        done
        shopt -u nullglob
        echo
        skyblue "============== 本地已有证书列表 =============="

        local i=2
        if [[ ${#cert_domains[@]} -eq 0 ]]; then
            echo "  (未检测到任何本地证书)"
        else
            local idx
            for idx in "${!cert_domains[@]}"; do
            local cert_mark=""
            local cert_file_tmp="${cert_paths[$idx]}/fullchain.pem"
            if openssl x509 -in "$cert_file_tmp" -noout -issuer 2>/dev/null | grep -qi "CloudFlare Origin SSL"; then
            cert_mark=" ${red}【15年证书】${re}"
            fi
            if cert_used_by_nginx "${cert_domains[$idx]}" "${cert_paths[$idx]}"; then
            cert_mark="${cert_mark} ${yellow}【nginx已使用】${re}"
            fi
            echo -e " ${i}) ${cert_domains[$idx]}${cert_mark}  (路径: ${cert_paths[$idx]})"
            ((i++))
        done
        fi
        skyblue "=============================================="
        echo " 1) 申请新证书"
        echo " 0) 退出"
        echo
        local menu_choice
        reading "请选择操作 [0-1 或已有证书序号]: " menu_choice
        if [[ "$menu_choice" == "0" ]]; then
            red "已取消操作。"
            return 1
        fi
        if [[ "$menu_choice" =~ ^[0-9]+$ ]] &&
           [[ "$menu_choice" -ge 2 ]] &&
           [[ "$menu_choice" -lt "$i" ]]; then
            local sel_idx=$((menu_choice - 2))
            domain="${cert_domains[$sel_idx]}"
            cert_file="${cert_paths[$sel_idx]}/fullchain.pem"
            key_file="${cert_paths[$sel_idx]}/privkey.pem"
            green "已选择并使用域名 ${domain} 的现有证书。"
    local check_dns
    if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$domain" == *:* ]]; then
       check_dns="n"
    else
       reading "是否检查 DNS 解析记录？(y/回车跳过): " check_dns
    fi
    if [[ "$check_dns" == "y" || "$check_dns" == "Y" ]]; then
    echo
    skyblue "请选择 Cloudflare 认证方式："
    echo " 1) API Token（推荐）"
    echo " 2) Global API Key"
    echo
    local cf_choice
    reading "请输入选择 [1-2] (默认 1): " cf_choice
	[[ -z "$cf_choice" ]] && cf_choice=1
    case "$cf_choice" in
        1)
            if ! cf_auth_token; then
                red "Cloudflare Token 认证失败"
                return 1
            fi
            ;;
        2)
            if ! cf_auth_global; then
                red "Cloudflare Global API Key 认证失败"
                return 1
            fi
            ;;
        *)
            red "无效选择"
            return 1
            ;;
    esac
	selected_zone_id=""
if ! cf_get_zone_id_by_domain "$domain"; then
    red "获取 Cloudflare Zone 失败"
    return 1
fi
    server_ip=$(get_realip)
    if [[ -z "$server_ip" ]]; then
        red "无法获取服务器公网 IP"
        return 1
    fi
    local dns_count
    dns_count=$(cf_call GET \
        "/zones/${selected_zone_id}/dns_records?name=${domain}" \
        | jq -r '.result | length')
    if [[ "$dns_count" == "0" ]]; then
        yellow "未检测到 ${domain} DNS 记录，正在添加..."
        if cf_upsert_dns \
            "$selected_zone_id" \
            "$domain" \
            "$server_ip"; then
            green "DNS 添加成功（已开启小黄云）"
        else
            red "DNS 添加失败"
        fi
    else
        green "检测到 ${domain} 已存在 DNS 记录"
    fi
fi
            return 0
        fi
        if [[ "$menu_choice" != "1" ]]; then
            red "无效的选择！"
            return 1
        fi
    fi
    if [[ -n "$input_domain" ]]; then
        domain="$input_domain"
        domain=$(echo "$domain" | tr -d '[:space:]')
        [[ -z "$domain" ]] && {
            red "域名不能为空！"
            return 1
        }
    fi
    if [[ -n "$domain" ]]; then
        local existing_path=""
        if [[ -f "/root/cert/${domain}/fullchain.pem" &&
              -f "/root/cert/${domain}/privkey.pem" ]]; then
            existing_path="/root/cert/${domain}"
        elif [[ -f "/etc/nginx/cert/${domain}/fullchain.pem" &&
                -f "/etc/nginx/cert/${domain}/privkey.pem" ]]; then
            existing_path="/etc/nginx/cert/${domain}"
        fi
        if [[ -n "$existing_path" ]]; then
            cert_file="${existing_path}/fullchain.pem"
            key_file="${existing_path}/privkey.pem"
            if ! openssl x509 -in "$cert_file" -noout -checkend 0 >/dev/null 2>&1; then
                yellow "检测到域名 ${domain} 的证书已过期，将重新申请。"
            else
                if ! openssl x509 -in "$cert_file" -noout -checkend 604800 >/dev/null 2>&1; then
                    yellow "警告：域名 ${domain} 的证书将在 7 天内过期，仍继续使用，请及时续期。"
                fi
                skyblue "检测到域名 ${domain} 的证书已存在，直接使用。"
                return 0
            fi
        fi
    fi
    if [[ -n "$domain" && "$domain" == *.*.* ]]; then
        local parent_domain
        parent_domain="${domain#*.}"
        local wildcard_cert=""
        local wildcard_key=""
        local wdir
        shopt -s nullglob
        for wdir in \
            "/root/cert/*.${parent_domain}" \
            "/etc/nginx/cert/*.${parent_domain}"; do
            if [[ -f "$wdir/fullchain.pem" &&
                  -f "$wdir/privkey.pem" ]]; then
                wildcard_cert="$wdir/fullchain.pem"
                wildcard_key="$wdir/privkey.pem"
                break
            fi
        done
        shopt -u nullglob
        if [[ -n "$wildcard_cert" ]]; then
            yellow "检测到可用泛域名证书 (*.${parent_domain})。"
            local use_wildcard
            reading \
                "是否直接使用该泛域名证书保护 ${domain}？(y/n): " \
                use_wildcard
            if [[ "$use_wildcard" == "y" ||
                  "$use_wildcard" == "Y" ]]; then
                cert_file="$wildcard_cert"
                key_file="$wildcard_key"
                green "已选择使用泛域名证书。"
                return 0
            fi
        fi
        local parent_cert=""
        local parent_key=""
        if [[ -f "/root/cert/${parent_domain}/fullchain.pem" &&
              -f "/root/cert/${parent_domain}/privkey.pem" ]]; then
            parent_cert="/root/cert/${parent_domain}/fullchain.pem"
            parent_key="/root/cert/${parent_domain}/privkey.pem"
        elif [[ -f "/etc/nginx/cert/${parent_domain}/fullchain.pem" &&
                -f "/etc/nginx/cert/${parent_domain}/privkey.pem" ]]; then
            parent_cert="/etc/nginx/cert/${parent_domain}/fullchain.pem"
            parent_key="/etc/nginx/cert/${parent_domain}/privkey.pem"
        fi
        if [[ -n "$parent_cert" ]]; then
            # 父域名普通证书默认不含子域名：先查 SAN 是否覆盖，否则不要提供这个选项。
            local _san_ok=0
            if openssl x509 -in "$parent_cert" -noout -ext subjectAltName 2>/dev/null | grep -qF "DNS:${domain}"; then
                _san_ok=1
            elif openssl x509 -in "$parent_cert" -noout -ext subjectAltName 2>/dev/null | grep -qF "DNS:*.${parent_domain}"; then
                _san_ok=1
            fi
            if [[ "$_san_ok" -eq 1 ]]; then
                yellow "当前域名无证书，但检测到父域名 ${parent_domain} 已有普通证书。"
                local use_parent
                reading \
                    "是否尝试使用父域名证书？(y/n): " \
                    use_parent
                if [[ "$use_parent" == "y" ||
                      "$use_parent" == "Y" ]]; then
                    cert_file="$parent_cert"
                    key_file="$parent_key"
                    green "已选择使用 ${parent_domain} 的证书。"
                    return 0
                fi
            else
                yellow "父域名 ${parent_domain} 的证书 SAN 未覆盖 ${domain}，无法使用该证书。"
            fi
        fi
    fi
    echo
    skyblue "=============================================="
    echo "请选择证书申请方式："
    echo
    echo " 1) 80 端口申请"
    echo " 2) Cloudflare Global API Key"
    echo -e " ${red}3) Cloudflare API Token(推荐)${re}"
	echo " 4) 申请ip证书"
    skyblue "=============================================="
    local ssl_choice
    reading "请输入选择 [1-4]（默认 3）: " ssl_choice
	[[ -z "$ssl_choice" ]] && ssl_choice=3
    case "$ssl_choice" in
    1)
        if [[ -z "$domain" ]]; then
            reading "请输入要申请证书的域名: " domain
            domain=$(echo "$domain" | tr -d '[:space:]')
            [[ -z "$domain" ]] && {
                red "域名不能为空！"
                return 1
            }
        fi
        if ! run_ssl_task "$domain"; then
            red "80 端口方式申请证书失败。"
            return 1
        fi
        ;;
    2)
        if ! cf_auth_global; then
            red "Cloudflare Global API Key 认证失败！"
            return 1
        fi
        if ! issue_cf_dns_cert; then
            red "Cloudflare Global API Key 方式申请证书失败。"
            return 1
        fi
        ;;
    3)
        if ! cf_auth_token; then
            red "Cloudflare API Token 认证失败！"
            return 1
        fi
        if ! issue_cf_dns_cert; then
            red "Cloudflare API Token 方式申请证书失败。"
            return 1
        fi
        ;;
	4)
        if ! run_ip_ssl_task; then
            red "IP 证书申请失败。"
            return 1
        fi
        ;;
    *)
        red "无效选择！"
        return 1
        ;;
    esac
    if [[ -z "$domain" ]]; then
        red "证书申请成功，但未返回证书域名。"
        return 1
    fi
    if [[ -z "$cert_file" ]]; then
        red "证书申请成功，但未返回证书路径。"
        return 1
    fi
    if [[ -z "$key_file" ]]; then
        red "证书申请成功，但未返回私钥路径。"
        return 1
    fi
    if [[ ! -f "$cert_file" ]]; then
        red "证书文件不存在："
        red "$cert_file"
        return 1
    fi
    if [[ ! -f "$key_file" ]]; then
        red "私钥文件不存在："
        red "$key_file"
        return 1
    fi
    green "=============================================="
    green "证书已经准备完成！"
    green "域名: $domain"
    green "证书: $cert_file"
    green "私钥: $key_file"
    green "=============================================="
	local check_dns
    reading "是否添加 DNS 解析记录？(y/回车跳过): " check_dns
    if [[ "$check_dns" == "y" || "$check_dns" == "Y" ]]; then
    if ! cf_ensure_auth; then
        red "Cloudflare 认证失败"
        return 1
    fi
    selected_zone_id=""
    if ! cf_get_zone_id_by_domain "$domain"; then
        red "获取 Cloudflare Zone 失败"
        return 1
    fi
    local server_ip
    server_ip=$(get_realip)
    if [[ -z "$server_ip" ]]; then
        red "无法获取服务器公网 IP"
        return 1
    fi
    local dns_count
    dns_count=$(cf_call GET \
        "/zones/${selected_zone_id}/dns_records?name=${domain}" \
        | jq -r '.result | length')
    if [[ "$dns_count" == "0" ]]; then
        yellow "未检测到 ${domain} DNS 记录，正在添加..."
        if cf_upsert_dns \
            "$selected_zone_id" \
            "$domain" \
            "$server_ip"; then
            green "DNS 添加成功（已开启小黄云）"
        else
            red "DNS 添加失败"
        fi
    else
        green "检测到 ${domain} 已存在 DNS 记录"
    fi
fi
    return 0
} 

# 处理防火墙
allow_port() {
    # 只用 nftables。默认策略为 accept（不拦截）；拦截只由 iptables_ssl() 选项 3 开启。
    if ! command_exists nft; then
        red "错误：未找到 nft 命令，无法放行端口"
        return 1
    fi
    # 基础环境（lo/state/icmp/blocked/script_input 顺序）由 ensure_nft_env 按正确顺序建立，
    # 不在这里用 nft insert 插 jump（前插会把 jump 顶到 lo/state 之前，破坏顺序）。
    ensure_nft_env
    if ! nft list chain inet filter forward &>/dev/null; then
        nft add chain inet filter forward '{ type filter hook forward priority 0; policy accept; }'
    fi
    if ! nft list chain inet filter output &>/dev/null; then
        nft add chain inet filter output '{ type filter hook output priority 0; policy accept; }'
    fi
    for rule in "$@"; do
        local port=${rule%/*}
        local proto=${rule#*/}
        [ "$port" == "$proto" ] && proto="tcp"
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -le 0 ] || [ "$port" -gt 65535 ]; then
            red "错误：无效端口 $port"
            return 1
        fi
        case "$proto" in
            tcp|udp) ;;
            *) red "错误：无效协议 $proto"; return 1 ;;
        esac
        # 之前在防火墙菜单里删过这个端口，会在 script_blocked 留一条 drop（优先于放行），先清掉
        while read -r h; do
            [ -n "$h" ] && nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
        done < <(nft -a list chain inet filter script_blocked 2>/dev/null |
            awk -v pr="$proto" -v p="$port" '$0 ~ "(^|[[:space:]])" pr " dport " p "[[:space:]].*drop" { for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1) }')
        # nft list 输出是 Tab 缩进的，(^| ) 匹配不到 Tab，必须用 [[:space:]]
        if ! nft list chain inet filter script_input 2>/dev/null | grep -Eq "(^|[[:space:]])$proto dport $port([[:space:],;]|$)"; then
            nft add rule inet filter script_input $proto dport $port accept comment "ScriptManaged" 2>/dev/null
        fi
    done
    save_nft_rules 2>/dev/null || true
}

# 批量关闭端口 (完全适配原生 nftables)
close_port() {
    # 放行规则在 script_input 链（allow_port/add_safe_rule 写入处），不是 input 链；
    # 两条链都查，且用词界匹配，避免删 80 时误删 8080/18080。
    if ! command_exists nft; then
        red "错误：未找到 nft 命令，无法关闭端口"
        return 1
    fi
    for rule in "$@"; do
        local port=${rule%/*}
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -le 0 ] || [ "$port" -gt 65535 ]; then
            red "错误：无效端口 $port"
            continue
        fi
        purge_port_rules "$port"
    done
    save_nft_rules 2>/dev/null || true
}

# 下载并安装 sing-box,cloudflared
# 带 VLESS 加密补丁的构建才能通过的探针：官方版不认 vless 入站的
# decryption 字段，check 会失败。里面的密钥是固定探测值，不是真密钥。
_singbox_supports_vless_enc() {
    local bin="$1" probe rc
    probe=$(mktemp -d) || return 1
    cat > "$probe/config.json" <<'EOF'
{"log":{"level":"error"},"inbounds":[{"type":"vless","tag":"enc-probe","listen":"127.0.0.1","listen_port":10099,"decryption":"mlkem768x25519plus.native.0s.k56IYsyrNpCVyp8vNMadR3Kl5O6eZbjhqVys2lwiSc0uHMxuMegNerfO4yoLakKHtdfLKPm_7d1f4Y8No3uF0w","users":[{"name":"probe","uuid":"00000000-0000-0000-0000-000000000000"}]}]}
EOF
    "$bin" check -C "$probe" >/dev/null 2>&1
    rc=$?
    rm -rf "$probe"
    return $rc
}

# 列出正在跑的旧 sing-box 进程 pid：按“二进制路径 + run”匹配命令行，
# 避免误伤同名脚本。有 pgrep 就用 pgrep，否则扫 /proc/cmdline。
_sb_running_singbox_pids() {
    local _d _pid _cmd
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f "${work_dir}/sing-box run" 2>/dev/null || true
        return 0
    fi
    for _d in /proc/[0-9]*; do
        _pid=${_d#/proc/}
        [ "$_pid" = "$$" ] && continue
        [ -r "$_d/cmdline" ] || continue
        _cmd=$(tr '\0' ' ' < "$_d/cmdline" 2>/dev/null) || continue
        case "$_cmd" in
            *"${work_dir}/sing-box run"*) printf '%s\n' "$_pid" ;;
        esac
    done
}

# 重装覆盖二进制前停掉正在跑的旧 sing-box：先走服务管理器 stop（单元
# 齐全时），再按二进制路径杀残留进程（单元缺失时 stop 是空操作，旧进程
# 可能仍在跑——这正是 check_singbox 返回 2 但旧进程仍在跑的边缘）。
# 停不掉就返回非零，调用方中止安装，不让新旧进程混跑；无旧进程时
# 直接返回 0。
_stop_singbox_before_replace() {
    local _pid _w
    stop_singbox >/dev/null 2>&1 || true
    for _pid in $(_sb_running_singbox_pids); do
        kill "$_pid" >/dev/null 2>&1 || true
    done
    _w=0
    while [ "$_w" -lt 5 ] && [ -n "$(_sb_running_singbox_pids)" ]; do
        sleep 1
        _w=$((_w + 1))
    done
    if [ -n "$(_sb_running_singbox_pids)" ]; then
        for _pid in $(_sb_running_singbox_pids); do
            kill -9 "$_pid" >/dev/null 2>&1 || true
        done
        sleep 1
        if [ -n "$(_sb_running_singbox_pids)" ]; then
            red "旧 sing-box 进程无法停止，安装中止（避免新旧进程混跑）"
            return 1
        fi
    fi
    return 0
}

install_singbox() {
    clear
    purple "正在安装sing-box中，请稍后..."
    check_and_install_nftables
    if ! command -v nft &>/dev/null; then red "错误：nftables 未安装，无法继续安装"; return 1; fi
    # 判断系统架构
    ARCH_RAW=$(uname -m)
    case "${ARCH_RAW}" in
        'x86_64') ARCH='amd64' ;;
        'x86' | 'i686' | 'i386') ARCH='386' ;;
        'aarch64' | 'arm64') ARCH='arm64' ;;
        'armv7l') ARCH='armv7' ;;
        's390x') ARCH='s390x' ;;
        *) red "不支持的架构: ${ARCH_RAW}"; return 1 ;;
    esac
    mkdir -p "${work_dir}" "${conf_dir}"
    chmod 755 "${work_dir}"
    # 下载sing-box,cloudflared
    latest_tag=$(curl -fsSL --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/hyp3699/sssssssssssiiii/releases" |
    jq -r '[.[] |
        select(.prerelease==false) |
        select(.draft==false) |
        select(.tag_name | endswith("-xhttp-limiter"))
    ][0].tag_name // empty')

[ -n "$latest_tag" ] || {
    red "获取 sing-box 最新版本失败"
    return 1
}

TAR="sing-box-linux-${ARCH}.tar.gz"
URL="https://github.com/hyp3699/sssssssssssiiii/releases/download/${latest_tag}/${TAR}"
# 先解压到临时目录校验，通过后再停旧进程、备份旧二进制、替换；任一步失败旧二进制不动。
local _sb_tmp _sb_new _sb_ver _sb_expect _f
_sb_tmp=$(mktemp -d "${work_dir}/.sbnew.XXXXXX") || { red "创建临时目录失败"; return 1; }
if ! { curl -fSL --connect-timeout 15 --max-time 600 -o "${_sb_tmp}/${TAR}" "$URL" && tar -xzf "${_sb_tmp}/${TAR}" -C "${_sb_tmp}"; }; then
    rm -rf "$_sb_tmp"
    red "sing-box 下载或解压失败"
    return 1
fi
_sb_new=""
for _f in "${_sb_tmp}/sing-box" "${_sb_tmp}/sing-box-linux-${ARCH}"; do
    [ -f "$_f" ] && { _sb_new="$_f"; break; }
done
[ -z "$_sb_new" ] && _sb_new=$(find "$_sb_tmp" -type f \( -name sing-box -o -name "sing-box-linux-${ARCH}" \) 2>/dev/null | head -n1)
if [ -z "$_sb_new" ]; then
    rm -rf "$_sb_tmp"
    red "sing-box 二进制下载或解压失败，安装中止"
    return 1
fi
chmod +x "$_sb_new"
# 版本必须与本次取到的最新 tag 一致，且必须带 VLESS 加密补丁（-xhttp-limiter）。
_sb_ver=$("$_sb_new" version 2>/dev/null | head -n 1)
[ -n "$_sb_ver" ] || { rm -rf "$_sb_tmp"; red "sing-box version 无法运行，安装中止"; return 1; }
_sb_expect="${latest_tag#v}"
_sb_expect="${_sb_expect%%-*}"
case "$_sb_ver" in
    *"$_sb_expect"*) ;;
    *) rm -rf "$_sb_tmp"; red "sing-box 版本不符：期望 ${_sb_expect}（${latest_tag}），实际 ${_sb_ver}，安装中止"; return 1 ;;
esac
if ! _singbox_supports_vless_enc "$_sb_new"; then
    rm -rf "$_sb_tmp"
    red "该 sing-box 构建不支持 VLESS 加密（decryption 探针未通过），不是仓库的 -xhttp-limiter 编译版，安装中止"
    return 1
fi
green "sing-box 版本校验通过：${_sb_ver}"
if [ -f "${work_dir}/sing-box" ]; then
    cp -pf "${work_dir}/sing-box" "${work_dir}/sing-box.bak" || { rm -rf "$_sb_tmp"; red "备份旧 sing-box 失败，安装中止"; return 1; }
fi
_stop_singbox_before_replace || { rm -rf "$_sb_tmp"; red "停止旧 sing-box 进程失败，安装中止"; return 1; }
if ! mv -f "$_sb_new" "${work_dir}/sing-box"; then
    [ -f "${work_dir}/sing-box.bak" ] && cp -pf "${work_dir}/sing-box.bak" "${work_dir}/sing-box"
    rm -rf "$_sb_tmp"
    red "sing-box 二进制替换失败，已恢复旧版本"
    return 1
fi
rm -rf "$_sb_tmp"
chmod +x "${work_dir}/sing-box"

    chown root:root ${work_dir} && chmod +x ${work_dir}/${server_name}

    # 放行端口（先确保 nginx_port 已设定，否则这里放行的是空端口）
    ensure_nginx_port
    allow_port $nginx_port/tcp > /dev/null 2>&1
    # 已有证书/私钥成对存在时保留：重装不再轮换 Reality 证书，否则已建
    # 的 Reality 节点全部失效。缺失才生成，openssl 任一步失败即中止，
    # 不留半成品继续安装。
    if [ -f "${work_dir}/private.key" ] && [ -f "${work_dir}/cert.pem" ]; then
        yellow "已存在 Reality 证书，保留不再重新生成"
    else
        rm -f "${work_dir}/private.key" "${work_dir}/cert.pem"
        if ! openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key"; then
            red "生成 Reality 私钥失败，安装中止"
            rm -f "${work_dir}/private.key" "${work_dir}/cert.pem"
            return 1
        fi
        if ! openssl req -new -x509 -days 3650 -key "${work_dir}/private.key" -out "${work_dir}/cert.pem" -subj "/CN=bing.com"; then
            red "生成 Reality 证书失败，安装中止"
            rm -f "${work_dir}/private.key" "${work_dir}/cert.pem"
            return 1
        fi
    fi
    if ! fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g'); then
        red "读取 Reality 证书指纹失败，安装中止"
        return 1
    fi
    [ -n "$fingerprint" ] || { red "读取 Reality 证书指纹失败，安装中止"; return 1; }

    dns_strategy=$(ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1 && echo "prefer_ipv4" || \
        (ping -c 1 -W 3 2001:4860:4860::8888 >/dev/null 2>&1 && echo "prefer_ipv6" || echo "prefer_ipv4"))
    
   # 生成配置文件：已有文件一律保留（重装不再重写，人工修改不丢失），
   # 只在文件缺失时才生成全新安装的默认配置。
if [ ! -f "${config_dir}" ]; then
cat > "${config_dir}" << EOF
{
   "http_clients": [
  {
    "tag": "direct",
    "connect_timeout": "5s"
   }
  ],
  "log": {
    "disabled": false,
    "level": "error",
    "output": "$work_dir/sb.log",
    "timestamp": true
  },
  "dns": {
     "servers": [
       {
         "tag": "local",
         "type": "local"
       }
      ],
      "strategy": "$dns_strategy",
      "final": "local",
      "cache_capacity": 8192,
      "optimistic": {
        "enabled": true,
        "timeout": "3d"
          }
   },
   "services": [
    {
      "type": "api",
      "listen": "127.0.0.1",
      "listen_port": 9093,
      "secret": "$password",
      "dashboard": {
        "enabled": true
      }
    }
  ],
   "ntp": {
        "enabled": true,
        "server": "time.apple.com",
        "server_port": 123,
        "interval": "60m"
   },
    "experimental": {
    "v2ray_api": {
      "listen": "127.0.0.1:9094",
      "stats": {
        "enabled": true,
        "users": [
          
        ]
      }
    }
  }
}
EOF
else
    yellow "已存在 ${config_dir}，保留不再重写"
fi
if [ ! -f "${conf_dir}/outbounds.json" ]; then
cat > "${conf_dir}/outbounds.json" << EOF
{
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    },
	{
      "type": "socks",
      "tag": "warp-40000",
      "server": "127.0.0.1",
      "server_port": 40000
    },
	{
      "type": "direct",
      "tag": "优先IPv4",
      "domain_resolver": { "server": "local", "strategy": "prefer_ipv4" }
    },
    {
      "type": "direct",
      "tag": "优先IPv6",
      "domain_resolver": { "server": "local", "strategy": "prefer_ipv6" }
    },
    {
      "type": "direct",
      "tag": "仅IPv4",
      "domain_resolver": { "server": "local", "strategy": "ipv4_only" }
    },
    {
      "type": "direct",
      "tag": "仅IPv6",
      "domain_resolver": { "server": "local", "strategy": "ipv6_only" }
    }
  ]
}
EOF
else
    yellow "已存在 ${conf_dir}/outbounds.json，保留不再重写"
fi
if [ ! -f "${conf_dir}/endpoints.json" ]; then
    cat > "${conf_dir}/endpoints.json" << EOF
{
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wireguard-out",
      "mtu": 1280,
      "address": [
        "172.16.0.2/32",
        "2606:4700:110:8dfe:d141:69bb:6b80:925/128"
      ],
      "private_key": "YFYOAdbw1bKTHlNNi+aEjBM3BO7unuFC5rOkMRAz9XY=",
      "peers": [
        {
          "address": "engage.cloudflareclient.com",
          "port": 2408,
          "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
          "allowed_ips": ["0.0.0.0/0", "::/0"],
          "reserved": [78, 135, 76]
        }
      ]
    }
  ]
}
EOF
else
    yellow "已存在 ${conf_dir}/endpoints.json，保留不再重写"
fi
if [ ! -f "${conf_dir}/route.json" ]; then
    cat > "${conf_dir}/route.json" << EOF
{
  "route": {
    "default_http_client": "direct",
    "rule_set": [
      {"tag":"gemini","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/gemini.srs"},
      {"tag":"openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/openai.srs"},
      {"tag":"google","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/google.srs"},
      {"tag":"telegram","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/telegram.srs"},
      {"tag":"youtube","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/youtube.srs"}
    ],
    "rules": [],
    "final": "direct"
  }
}
EOF
else
    yellow "已存在 ${conf_dir}/route.json，保留不再重写"
fi
    # 生成的配置必须先校验通过，否则不要继续启动服务。
    if ! "${work_dir}/sing-box" check -C "${conf_dir}" >/dev/null 2>&1; then
        red "生成的 sing-box 配置校验失败，安装中止"
        return 1
    fi
    # 全新安装没有任何入站：明确告诉用户，不要报一个“成功”了事。
    local _inbound_files=0 _f
    shopt -s nullglob
    for _f in "${conf_dir}"/*.json; do
        case "$(basename "$_f")" in
            config.json|outbounds.json|endpoints.json|route.json) ;;
            *) _inbound_files=$((_inbound_files + 1)) ;;
        esac
    done
    shopt -u nullglob
    if [ "$_inbound_files" -eq 0 ]; then
        yellow "提示：本次安装未创建任何入站，订阅目前为空；请在主菜单添加入站后再使用。"
    fi
}
# debian/ubuntu/centos 守护进程
main_systemd_services() {
    cat > /etc/systemd/system/sing-box.service << EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=root
WorkingDirectory=/etc/sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=/etc/sing-box/sing-box run -C /etc/sing-box/conf/
ExecStartPre=/etc/sing-box/sing-box check -C /etc/sing-box/conf
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=5
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    if [ -f /etc/centos-release ]; then
        yum install -y chrony
        systemctl start chronyd
        systemctl enable chronyd
        chronyc -a makestep
        yum update -y ca-certificates
        mkdir -p /etc/sysctl.d
        printf 'net.ipv4.ping_group_range = 0 2147483647\n' > /etc/sysctl.d/99-sing-box-ping.conf
        sysctl -w net.ipv4.ping_group_range="0 2147483647" >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload
    if ! systemctl enable sing-box; then
        red "sing-box 服务 enable 失败"
        return 1
    fi
    if ! systemctl start sing-box; then
        red "sing-box 服务启动失败"
        return 1
    fi
    if ! systemctl is-active --quiet sing-box; then
        red "sing-box 服务未能进入运行状态，请检查配置"
        return 1
    fi
}

# 创建快捷指令（自动下载脚本到本地保存）
create_shortcut() {
    local remote_url="https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/refs/heads/main/scripts/sing-box-08.sh"
    local local_file="$work_dir/sb.sh"
    if [ ! -s "$local_file" ]; then
        mkdir -p "$work_dir"
        if ! verified_download "$remote_url" "$local_file" "install_singbox"; then
            red "\n快捷指令下载失败或校验未通过，请检查网络后重新运行\n"
            rm -f "$local_file"
            return 1
        fi
    fi
    if [ -s "$local_file" ]; then
        chmod +x "$local_file"
        ln -sf "$local_file" /usr/bin/sb
		ln -sf "$local_file" /usr/bin/b
        if [ -x /usr/bin/sb ]; then
            green "\n快捷指令 sb 已创建\n"
        fi
		if [ -x /usr/bin/b ]; then
            green "\n快捷指令 b 已创建\n"
        fi
    else
        red "\n本地化保存失败，请检查网络后重新运行\n"
        rm -f "$local_file" 
    fi
}

# 适配alpine 守护进程
alpine_openrc_services() {
    cat > /etc/init.d/sing-box << 'EOF'
#!/sbin/openrc-run

description="sing-box service"
command="/etc/sing-box/sing-box"
command_args="run -C /etc/sing-box/conf"
command_background=true
pidfile="/var/run/sing-box.pid"

depend() {
    need net
}
EOF

    chmod +x /etc/init.d/sing-box
    rc-update add sing-box default > /dev/null 2>&1
}


# 确保订阅端口已设定：安装流程里 nginx_port 从未被赋值，add_nginx_conf
# 会生成 "listen ;" 的无效配置。未设或非法时随机选一个未被占用的端口。
ensure_nginx_port() {
    # 新会话里 nginx_port 为空：先沿用现有订阅配置里的端口，避免每次换端口导致订阅地址失效
    if [[ -z "${nginx_port:-}" && -f /etc/nginx/conf.d/sing-box.conf ]]; then
        nginx_port=$(awk '$1=="listen" && $2 ~ /^[0-9]+;$/ {sub(";","",$2); print $2; exit}' /etc/nginx/conf.d/sing-box.conf)
    fi
    if [[ "${nginx_port:-}" =~ ^[0-9]+$ ]] && [ "$nginx_port" -ge 1 ] && [ "$nginx_port" -le 65535 ]; then
        return 0
    fi
    local tries=0
    while [ "$tries" -lt 20 ]; do
        nginx_port=$(shuf -i 1000-65000 -n 1)
        if command -v ss >/dev/null 2>&1; then
            ss -tln 2>/dev/null | grep -q ":$nginx_port " || return 0
        else
            return 0
        fi
        tries=$((tries + 1))
    done
    return 0
}

# nginx订阅配置
add_nginx_conf() {
    if ! command_exists nginx; then
        red "nginx未安装,无法配置订阅服务"
        return 1
    fi
    ensure_nginx_port
    local sub_token
    sub_token=$(get_sub_token) || return 1
    # 只用 systemctl stop，不要 pkill nginx：pkill 会绕过 systemd 直接
    # 杀掉主进程，守护没生效时 systemd 不会拉起来；守护生效时 systemd
    # 又会在写配置期间立刻把它拉起来抢端口。stop 后等进程退出即可，
    # 只有 pid 文件还在、systemctl 又停不掉时才杀主进程。
    manage_service "nginx" "stop" > /dev/null 2>&1
    local _w=0
    while [ "$_w" -lt 10 ] && [ -f /run/nginx.pid ] && kill -0 "$(cat /run/nginx.pid 2>/dev/null)" 2>/dev/null; do
        sleep 1
        _w=$((_w + 1))
    done
    if [ -f /run/nginx.pid ] && kill -0 "$(cat /run/nginx.pid 2>/dev/null)" 2>/dev/null; then
        kill "$(cat /run/nginx.pid 2>/dev/null)" 2>/dev/null || true
        sleep 1
    fi

    mkdir -p /etc/nginx/conf.d

    [[ -f "/etc/nginx/conf.d/sing-box.conf" ]] && cp /etc/nginx/conf.d/sing-box.conf /etc/nginx/conf.d/sing-box.conf.bak.sb

    cat > /etc/nginx/conf.d/sing-box.conf << EOF
# sing-box 订阅配置
server {
    listen $nginx_port;
    listen [::]:$nginx_port;
    server_name _;

    # 安全设置
    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";

    location = /$sub_token {
        alias /etc/sing-box/sub.txt;
        default_type 'text/plain; charset=utf-8';
        add_header Cache-Control "no-cache, no-store, must-revalidate";
        add_header Pragma "no-cache";
        add_header Expires "0";
    }

    location / {
        return 404;
    }

    # 禁止访问隐藏文件
    location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
EOF

    # 检查主配置文件是否存在
    if [ -f "/etc/nginx/nginx.conf" ]; then
        cp /etc/nginx/nginx.conf /etc/nginx/nginx.conf.bak.sb > /dev/null 2>&1
        # 不要用写死行号的 sed 删 include：Debian 的 nginx.conf 第 15 行是
        # 注释、第 18 行是空行，删不到东西；换个发行版行号一变还可能删错行。
        # include 已存在时什么都不用做，缺失时才补一行。
        # 检查是否已包含配置目录
        if ! grep -q "include.*conf.d" /etc/nginx/nginx.conf; then
            http_end_line=$(grep -n "^}" /etc/nginx/nginx.conf | tail -1 | cut -d: -f1)
            if [ -n "$http_end_line" ]; then
                sed -i "${http_end_line}i \    include /etc/nginx/conf.d/*.conf;" /etc/nginx/nginx.conf > /dev/null 2>&1
            fi
        fi
    else
        # 备用主配置的运行用户要按系统来：Debian/Ubuntu 用 www-data，
        # RHEL/Alpine 用 nginx。写死 user nginx 在 Debian 上会报
        # getpwnam("nginx") failed，nginx 起不来。
        local _nginx_user="nginx"
        if id www-data >/dev/null 2>&1; then
            _nginx_user="www-data"
        elif ! id nginx >/dev/null 2>&1; then
            _nginx_user="www-data"
        fi
        {
            printf 'user %s;\n' "$_nginx_user"
            cat << 'EOF'
worker_processes auto;
error_log /var/log/nginx/error.log;
pid /run/nginx.pid;

events {
    worker_connections 1024;
}

http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;
    
    log_format  main  '$remote_addr - $remote_user [$time_local] "$request" '
                      '$status $body_bytes_sent "$http_referer" '
                      '"$http_user_agent" "$http_x_forwarded_for"';
    
    access_log  /var/log/nginx/access.log  main;
    sendfile        on;
    keepalive_timeout  65;
    
    include /etc/nginx/conf.d/*.conf;
}
EOF
        } > /etc/nginx/nginx.conf
    fi

    # 检查nginx配置语法
    if nginx -t > /dev/null 2>&1; then
        # 刚停掉 nginx 又 pkill 过，reload 一定失败：按运行状态决定
        # reload 还是 start，start 失败要明确报错，不能静默过去。
        if svc_is_active nginx || [ -f /run/nginx.pid ]; then
            if nginx -s reload > /dev/null 2>&1; then
                green "nginx订阅配置已加载"
            elif start_nginx > /dev/null 2>&1; then
                green "nginx订阅配置已加载"
            else
                red "nginx 启动失败，请检查配置"
                return 1
            fi
        elif start_nginx > /dev/null 2>&1; then
            green "nginx订阅配置已加载"
        else
            red "nginx 启动失败，请检查配置"
            return 1
        fi
        # 订阅配置每次更新都重新确认守护在位，不要只在安装时设一次，
        # 否则守护丢了之后 nginx 意外停止就只能手动启动。
        ensure_nginx_autostart > /dev/null 2>&1 || yellow "警告：nginx 自动重启设置失败，意外停止后可能需要手动启动"
    else
        yellow "nginx配置失败,订阅不可用,但不影响节点使用, issues反馈: https://github.com/eooce/Sing-box/issues"
        # 失败时要同时恢复两个文件：只恢复 nginx.conf 不够，坏的
        # sing-box.conf 留在原地，nginx 还是起不来。
        if [[ -f "/etc/nginx/conf.d/sing-box.conf.bak.sb" ]]; then
            cp "/etc/nginx/conf.d/sing-box.conf.bak.sb" "/etc/nginx/conf.d/sing-box.conf" > /dev/null 2>&1
        else
            rm -f "/etc/nginx/conf.d/sing-box.conf"
        fi
        [[ -f "/etc/nginx/nginx.conf.bak.sb" ]] && cp "/etc/nginx/nginx.conf.bak.sb" /etc/nginx/nginx.conf > /dev/null 2>&1
        restart_nginx > /dev/null 2>&1
        if nginx -t > /dev/null 2>&1; then
            green "nginx 已恢复旧配置并生效"
        else
            red "nginx 恢复旧配置后仍失败，请手动检查配置"
            return 1
        fi
    fi
}

# nginx 开机自启 + 异常退出自动重启
# 之前的问题：这个函数只在安装时调一次，写完 override 就静默返回，
# 不验证 Restart 是不是真的生效、nginx 是不是真的起来了。Debian 自带
# 的 nginx.service 是 Restart=no，守护没生效时，nginx 一旦意外退出
# （或被 pkill 杀掉），systemd 不会拉起来，只能手动启动；重启后配置
# 一坏（比如 listen ;），ExecStartPre 的 nginx -t 失败，也只能手动修。
ensure_nginx_autostart() {
    command -v nginx >/dev/null 2>&1 || { red "nginx未安装，无法设置自启"; return 1; }
    if command -v systemctl >/dev/null 2>&1; then
        mkdir -p /etc/systemd/system/nginx.service.d
        cat > /etc/systemd/system/nginx.service.d/override.conf << 'EOF'
[Unit]
StartLimitIntervalSec=0

[Service]
Restart=always
RestartSec=5
EOF
        systemctl daemon-reload || { red "systemctl daemon-reload 失败"; return 1; }
        systemctl enable nginx >/dev/null 2>&1 || { red "systemctl enable nginx 失败"; return 1; }
        # 验证守护真的生效了，不要只写文件就当成功
        if ! systemctl show nginx -p Restart 2>/dev/null | grep -q "Restart=always"; then
            red "nginx 自动重启未生效：Restart 不是 always，请检查 override.conf"
            return 1
        fi
        if ! systemctl is-enabled --quiet nginx 2>/dev/null; then
            red "nginx 开机自启未生效"
            return 1
        fi
        systemctl restart nginx >/dev/null 2>&1
        # 等一下再确认，刚 restart 完立刻查可能还是 activating
        local _i=0
        while [ "$_i" -lt 10 ]; do
            systemctl is-active --quiet nginx 2>/dev/null && return 0
            sleep 1
            _i=$((_i + 1))
        done
        red "nginx 设置自启后仍未运行，请先用 nginx -t 检查配置"
        nginx -t 2>&1 | head -5
        return 1
    elif command -v rc-update >/dev/null 2>&1; then
        rc-update add nginx default >/dev/null 2>&1
        mkdir -p /etc/conf.d
        grep -q '^supervisor=' /etc/conf.d/nginx 2>/dev/null || cat >> /etc/conf.d/nginx << 'EOF'
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
EOF
        rc-service nginx restart >/dev/null 2>&1
        rc-service nginx status >/dev/null 2>&1 || { red "nginx 设置自启后仍未运行"; return 1; }
    else
        red "未找到 systemctl 或 rc-update，无法设置 nginx 自启"
        return 1
    fi
    return 0
}

# 通用服务管理函数
manage_service() {
    local service_name="$1"
    local action="$2"

    if [ -z "$service_name" ] || [ -z "$action" ]; then
        red "缺少服务名或操作参数\n"
        return 1
    fi
    
    # check_service 输出带 ANSI 颜色码，捕获的文本永远比不上裸字符串；
    # 直接用它的退出码：0=运行中，1=未运行，2=未安装。
    # 必须把单元文件路径传进去，否则单元缺失时 check_service 永远
    # 返回不了 2，“尚未安装”分支就是死代码。
    local service_file=""
    if [ -f "/etc/systemd/system/${service_name}.service" ]; then
        service_file="/etc/systemd/system/${service_name}.service"
    elif [ -f "/lib/systemd/system/${service_name}.service" ]; then
        service_file="/lib/systemd/system/${service_name}.service"
    elif [ -f "/usr/lib/systemd/system/${service_name}.service" ]; then
        service_file="/usr/lib/systemd/system/${service_name}.service"
    elif [ -f "/etc/init.d/${service_name}" ]; then
        service_file="/etc/init.d/${service_name}"
    elif command_exists systemctl; then
        service_file="/etc/systemd/system/${service_name}.service"
    elif command_exists rc-service; then
        service_file="/etc/init.d/${service_name}"
    fi
    check_service "$service_name" "$service_file" >/dev/null 2>&1
    local svc_status=$?
    local rc=1

    case "$action" in
        "start")
            if [ "$svc_status" -eq 0 ]; then
                yellow "${service_name} 正在运行\n"
                return 0
            elif [ "$svc_status" -eq 2 ]; then
                yellow "${service_name} 尚未安装!\n"
                return 1
            else
                yellow "正在启动 ${service_name} 服务\n"
                if command_exists rc-service; then
                    rc-service "$service_name" start; rc=$?
                elif command_exists systemctl; then
                    systemctl daemon-reload
                    systemctl start "$service_name"; rc=$?
                else
                    red "未找到服务管理器，无法启动 ${service_name}\n"
                    return 1
                fi

                if [ "$rc" -eq 0 ]; then
                    # systemctl 返回 0 不等于已在运行，再做一次 is-active 复核。
                    if command_exists systemctl; then
                        systemctl is-active --quiet "$service_name" || { red "${service_name} 服务启动后未能进入运行状态\n"; return 1; }
                    elif command_exists rc-service; then
                        rc-service "$service_name" status 2>&1 | grep -qE "started|running" || { red "${service_name} 服务启动后未能进入运行状态\n"; return 1; }
                    fi
                    green "${service_name} 服务已成功启动\n"
                    return 0
                else
                    red "${service_name} 服务启动失败\n"
                    return 1
                fi
            fi
            ;;

        "stop")
            if [ "$svc_status" -eq 2 ]; then
                yellow "${service_name} 尚未安装！\n"
                return 2
            elif [ "$svc_status" -eq 1 ]; then
                yellow "${service_name} 未运行（已是停止状态）\n"
                return 0
            else
                yellow "正在停止 ${service_name} 服务\n"
                if command_exists rc-service; then
                    rc-service "$service_name" stop; rc=$?
                elif command_exists systemctl; then
                    systemctl stop "$service_name"; rc=$?
                else
                    red "未找到服务管理器，无法停止 ${service_name}\n"
                    return 1
                fi

                if [ "$rc" -eq 0 ]; then
                    green "${service_name} 服务已成功停止\n"
                    return 0
                else
                    red "${service_name} 服务停止失败\n"
                    return 1
                fi
            fi
            ;;

        "restart")
            if [ "$svc_status" -eq 2 ]; then
                yellow "${service_name} 尚未安装！\n"
                return 1
            else
                # 重启前先做配置预检：配置已损坏时不重启，避免把运行中的
                # 服务停掉后起不来。
                if [ "$service_name" = "sing-box" ] && [ -x "${work_dir}/sing-box" ] && [ -d "$conf_dir" ]; then
                    if ! "${work_dir}/sing-box" check -C "$conf_dir" >/dev/null 2>&1; then
                        red "sing-box 配置预检失败，取消重启（服务保持原状）\n"
                        return 1
                    fi
                fi
                yellow "正在重启 ${service_name} 服务\n"
                if command_exists rc-service; then
                    rc-service "$service_name" restart; rc=$?
                elif command_exists systemctl; then
                    systemctl daemon-reload
                    systemctl restart "$service_name"; rc=$?
                else
                    red "未找到服务管理器，无法重启 ${service_name}\n"
                    return 1
                fi

                if [ "$rc" -eq 0 ]; then
                    if command_exists systemctl; then
                        systemctl is-active --quiet "$service_name" || { red "${service_name} 服务重启后未能进入运行状态\n"; return 1; }
                    elif command_exists rc-service; then
                        rc-service "$service_name" status 2>&1 | grep -qE "started|running" || { red "${service_name} 服务重启后未能进入运行状态\n"; return 1; }
                    fi
                    green "${service_name} 服务已成功重启\n"
                    return 0
                else
                    red "${service_name} 服务重启失败\n"
                    return 1
                fi
            fi
            ;;
            
        *)
            red "无效的操作: $action\n"
            red "可用操作: start, stop, restart\n"
            return 1
            ;;
    esac
}

# 启动 sing-box
start_singbox() {
    manage_service "sing-box" "start"
}

# 停止 sing-box
stop_singbox() {
    manage_service "sing-box" "stop"
}

# 重启 sing-box
restart_singbox() {
    manage_service "sing-box" "restart"
}

# 启动 nginx
start_nginx() {
    manage_service "nginx" "start"
}

# 停止 nginx
stop_nginx() {
    manage_service "nginx" "stop"
}

# 重启 nginx
restart_nginx() {
    # 守护配置丢了就先补上再重启，否则这次重启完还是没有自动恢复。
    # ensure_nginx_autostart 自己会 restart，成功了就不用再 restart 一次。
    if command -v systemctl >/dev/null 2>&1 && [ ! -f /etc/systemd/system/nginx.service.d/override.conf ]; then
        ensure_nginx_autostart > /dev/null 2>&1 && return 0
    fi
    manage_service "nginx" "restart"
}

# 卸载 sing-box
uninstall_singbox() {
   reading "确定要卸载 sing-box 吗? (y/n): " choice
   case "${choice}" in
       y|Y)
           yellow "正在卸载 sing-box"
           local _sb_fw_ports="" _sb_p _sb_ssh _sb_cf
           _sb_fw_ports=$(
               { for _sb_cf in "${conf_dir}"/*.json; do
                     [ -f "$_sb_cf" ] && jq -r '.inbounds[]?.listen_port // empty' "$_sb_cf" 2>/dev/null
                 done
                 for _sb_cf in /etc/nginx/conf.d/sing-box.conf "$FANOUT_NGX"; do
                     [ -f "$_sb_cf" ] && awk '$1=="listen" {x=$2; sub(/;$/,"",x); sub(/^.*:/,"",x); print x}' "$_sb_cf"
                 done
               } | grep -E '^[0-9]+$' | sort -n -u | tr '\n' ' ')
           _sb_ssh=" $(get_ssh_ports) "
           if command_exists rc-service; then
                if ! rc-service sing-box stop; then
                    if rc-service sing-box status >/dev/null 2>&1; then
                        red "停止 sing-box 服务失败，服务仍在运行，已中止卸载（避免留下孤儿进程）"
                        return 1
                    fi
                    yellow "停止 sing-box 服务时报错，但服务已不在运行，继续卸载"
                fi
                rm /etc/init.d/sing-box
                rc-update del sing-box default
           else
                
                if ! systemctl stop "${server_name}"; then
                    if systemctl is-active --quiet "${server_name}" 2>/dev/null; then
                        red "停止 sing-box 服务失败，服务仍在运行，已中止卸载（避免留下孤儿进程）"
                        return 1
                    fi
                    yellow "停止 sing-box 服务时报错，但服务已不在运行，继续卸载"
                fi
                systemctl disable "${server_name}"
                
                systemctl stop singbox-traffic.service 2>/dev/null || true
                # 清理 CF 官方临时隧道及守护
                for _qt in /etc/systemd/system/cf-quick-*.service /etc/systemd/system/cf-quick-watchdog.timer; do
                    [ -f "$_qt" ] || continue
                    systemctl disable --now "$(basename "$_qt")" 2>/dev/null || true
                    rm -f "$_qt"
                done
                systemctl disable singbox-traffic.service 2>/dev/null || true
                rm -f /etc/systemd/system/singbox-traffic.service
                # 流量统计一并清掉，否则卸载后它还在跑。
                systemctl stop vps-traffic-stat.timer 2>/dev/null || true
                systemctl disable vps-traffic-stat.timer 2>/dev/null || true
                systemctl stop vps-traffic-stat.service 2>/dev/null || true
                systemctl disable vps-traffic-stat.service 2>/dev/null || true
                rm -f /etc/systemd/system/vps-traffic-stat.service /etc/systemd/system/vps-traffic-stat.timer
                rm -f /usr/local/bin/vps-traffic-stat
                rm -rf /var/lib/vps-traffic
                (crontab -l 2>/dev/null | grep -v 'vps-traffic-stat') | crontab - 2>/dev/null || true
                systemctl daemon-reload || true
            fi
           # fanout 面板一起卸干净（P2-6）：只清面板自身（服务/二进制/数据/旧菜单/反代 conf/日志），不动 Go 与隧道网络
           if fanout_installed || [ -d "$FANOUT_WORK_DIR" ] || [ -f "$(fanout_unit_file)" ]; then
               yellow "正在卸载网页面板 fanout..."
               if fanout_running; then
                   fanout_svc_stop || yellow "停止 fanout 服务时报错，下面确认进程是否已退出"
                   sleep 1
                   if fanout_running; then
                       red "警告：fanout 面板进程仍在运行，继续卸载，请稍后手动结束"
                   fi
               fi
               rm -f "$(fanout_unit_file)" "${FANOUT_UNIT_DIR}/${FANOUT_UNIT}.service" "${FANOUT_INITD_DIR}/${FANOUT_UNIT}"
               fanout_svc_daemon_reload
               if fanout_agent_installed; then
                   # 被控模式（fanout-agent）依赖本机 sing-box：sing-box 要卸载了，一并停掉并清理服务与单元，
                   # 否则它会在后台一直运行并报错，成为孤儿进程
                   yellow "检测到已安装被控模式 fanout-agent，一并停止并清理..."
                   local _fa_port=""
                   _fa_port=$(fanout_agent_port 2>/dev/null || true)
                   fanout_agent_svc stop >/dev/null 2>&1 || true
                   sleep 1
                   if fanout_agent_running; then
                       systemctl kill "$FANOUT_AGENT_UNIT" >/dev/null 2>&1 || true
                       sleep 1
                   fi
                   rm -f "$(fanout_agent_unit_file)" "${FANOUT_UNIT_DIR}/${FANOUT_AGENT_UNIT}.service" "${FANOUT_INITD_DIR}/${FANOUT_AGENT_UNIT}"
                   fanout_svc_daemon_reload
                   [ -n "$_fa_port" ] && fanout_agent_fw_remove "$_fa_port" >/dev/null 2>&1 || true
                   rm -f "$FANOUT_AGENT_PORT_FILE"
                   rm -f "$FANOUT_BIN" "$FANOUT_BIN.bak"
               else
                   rm -f "$FANOUT_BIN"
               fi
               rm -f "$FANOUT_OLD_MENU"
               fanout_rm_workdir
               rm -f "$FANOUT_NGX" "$FANOUT_LOG_FILE"
           fi
           rm -rf "${work_dir}" || true
           rm -rf /etc/systemd/system/sing-box.service > /dev/null 2>&1
           rm -rf /etc/systemd/system/singbox-traffic.service > /dev/null 2>&1
           rm -rf /etc/nginx/conf.d/sing-box.conf > /dev/null 2>&1
           rm -f /etc/nginx/conf.d/sing-box1.conf
           rm -f /etc/nginx/conf.d/sing-box.conf.bak*
           rm -rf /etc/nginx/conf.d/singbox_users
           rm -f /etc/systemd/system/nginx.service.d/override.conf
           rmdir /etc/systemd/system/nginx.service.d 2>/dev/null || true
           systemctl daemon-reload 2>/dev/null || true
           if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
               svc_reload_nginx 2>/dev/null || true
           fi
           rm -f /etc/sing-box/sing-box-name.sh
           rm -rf /etc/sing-box/user_manager
           # 订阅服务、CDN IP 更新、Hy2 端口跳跃、快捷命令一并清理，避免卸载后仍在运行/监听
           if command -v systemctl >/dev/null 2>&1; then
               systemctl disable --now sing-box-subscription.service cdn-ip-update.timer cdn-ip-update.service >/dev/null 2>&1 || true
               rm -f /etc/systemd/system/sing-box-subscription.service /etc/systemd/system/cdn-ip-update.service /etc/systemd/system/cdn-ip-update.timer
               systemctl daemon-reload 2>/dev/null || true
           fi
           rm -f /usr/local/bin/sing-box-subscription.py
           if [ -f /etc/nginx/conf.d/singbox_sub.conf ]; then
               rm -f /etc/nginx/conf.d/singbox_sub.conf
               command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1 && svc_reload_nginx 2>/dev/null
           fi
           if command -v nft >/dev/null 2>&1; then
               nft delete table ip hysteria_nat 2>/dev/null
               nft delete table ip6 hysteria_nat 2>/dev/null
               save_nft_rules >/dev/null 2>&1 || true
           fi
           # 只删入站端口/nginx 端口的 ScriptManaged 放行；SSH、80、443 与手动放行的端口不动。
           if command -v nft >/dev/null 2>&1 && [ -n "${_sb_fw_ports// }" ]; then
               local _sb_h _sb_ch
               for _sb_p in $_sb_fw_ports; do
                   case "$_sb_ssh" in *" $_sb_p "*) continue ;; esac
                   case "$_sb_p" in 80|443) continue ;; esac
                   for _sb_ch in script_input input; do
                       for _sb_h in $(nft -a list chain inet filter "$_sb_ch" 2>/dev/null | awk -v p="$_sb_p" '/comment "ScriptManaged"/ && $0 ~ ("dport " p "[[:space:]]") { for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1) }'); do
                           nft delete rule inet filter "$_sb_ch" handle "$_sb_h" 2>/dev/null || true
                       done
                   done
               done
               save_nft_rules >/dev/null 2>&1 || true
           fi
           rm -f /etc/sysctl.d/99-sing-box-ping.conf
           local _sb_hb
           for _sb_hb in /etc/hosts.bak.*; do
               [[ "$(basename "$_sb_hb")" =~ ^hosts\.bak\.[0-9]{14}$ ]] && rm -f "$_sb_hb"
           done
           [ -L /usr/bin/sb ] && rm -f /usr/bin/sb
           [ -L /usr/bin/b ] && rm -f /usr/bin/b
           reading "\n是否卸载 Nginx？${green}(卸载请输入 ${yellow}y${re} ${green}回车将跳过卸载Nginx) (y/n): ${re}" choice
            case "${choice}" in
                y|Y)
                    stop_nginx
                    if command_exists apt; then
                        local _ngx_pkgs
                        _ngx_pkgs=$(dpkg-query -W -f='${Package} ${db:Status-Abbrev}\n' 'nginx*' 'libnginx-mod*' 2>/dev/null | awk '$2 ~ /^(ii|rc|iU|iF)/ {print $1}' | tr '\n' ' ')
                        if [ -n "${_ngx_pkgs// }" ]; then
                            # shellcheck disable=SC2086
                            DEBIAN_FRONTEND=noninteractive apt purge -y $_ngx_pkgs && apt autoremove -y || red "卸载 nginx 失败"
                        fi
                    else
                        manage_packages uninstall nginx
                    fi
                    # 只删本脚本生成的文件，证书与其他站点保留
                    rm -f /etc/nginx/nginx.conf.bak.sb /etc/nginx/conf.d/sing-box*.conf /etc/nginx/conf.d/singbox_* "$FANOUT_NGX"
                    rm -rf /etc/nginx/conf.d/singbox_users
                    find /etc/nginx -depth -type d -empty -delete 2>/dev/null || true
                    ;;
                 *)
                    yellow "取消卸载Nginx\n\n"
                    ;;
            esac
            green "\nsing-box 卸载成功\n\n" && return 0
           ;;
       *)
           purple "已取消卸载操作\n\n"
           ;;
   esac
}

# 适配alpine运行argo报错用户组和dns的问题
change_hosts() {
    cp -f /etc/hosts "/etc/hosts.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null
    # ping_group_range "0 0" 只允许 root ping；正确值是 0 2147483647，
    # 且要持久化到 /etc/sysctl.d，否则重启后丢失。
    if [ -w /proc/sys/net/ipv4/ping_group_range ]; then
        echo "0 2147483647" > /proc/sys/net/ipv4/ping_group_range 2>/dev/null || true
        mkdir -p /etc/sysctl.d
        printf 'net.ipv4.ping_group_range = 0 2147483647\n' > /etc/sysctl.d/99-sing-box-ping.conf
        sysctl -w net.ipv4.ping_group_range="0 2147483647" >/dev/null 2>&1 || true
    fi
    # 只在缺失时插入，绝不改写已有行。
    grep -q '^127\.0\.0\.1[[:space:]]' /etc/hosts || sed -i '1i 127.0.0.1   localhost' /etc/hosts
    grep -q '^::1[[:space:]]' /etc/hosts || sed -i '2i ::1         localhost' /etc/hosts
}
# 修改sing-box节点uuid
# 把其他入站里 用户名=$2 且 uuid/password=$3 的凭证改成 $4，并同步其链接文件；check 不过整体回滚
sync_user_cred_other_inbounds() {
    local cur="$1" user="$2" old="$3" new="$4" bak rc
    [ -n "$user" ] && [ -n "$old" ] && [ -n "$new" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 1
    bak=$(mktemp -d) || return 1
    python3 - "$cur" "$user" "$old" "$new" "${CONF_DIR:-${conf_dir}}" "${URL_DIR:-${work_dir}/url}" "$bak" <<'PY'
import base64, json, os, shutil, sys
cur, user, old, new, conf_dir, url_dir, bak = sys.argv[1:8]
changed = []
for fn in sorted(os.listdir(conf_dir)):
    if not fn.endswith(".json"):
        continue
    path = os.path.join(conf_dir, fn)
    if os.path.realpath(path) == os.path.realpath(cur):
        continue
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        continue
    hit = False
    for ib in data.get("inbounds") or []:
        for u in ib.get("users") or []:
            if not isinstance(u, dict) or (u.get("name") or u.get("username")) != user:
                continue
            if u.get("uuid") == old:
                u["uuid"] = new; hit = True
            elif u.get("password") == old:
                u["password"] = new; hit = True
    if not hit:
        continue
    shutil.copy2(path, os.path.join(bak, fn))
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2); f.write("\n")
    changed.append(fn)
    uf = os.path.join(url_dir, fn[:-5] + ".txt")
    if not os.path.isfile(uf):
        continue
    shutil.copy2(uf, os.path.join(bak, fn[:-5] + ".txt.url"))
    out = []
    with open(uf, encoding="utf-8", errors="ignore") as f:
        for line in f.read().splitlines():
            if line.startswith("vmess://"):
                body, _, frag = line[8:].partition("#")
                try:
                    obj = json.loads(base64.b64decode(body + "=" * (-len(body) % 4)).decode())
                    if obj.get("id") == old:
                        obj["id"] = new
                        line = "vmess://" + base64.b64encode(json.dumps(obj, ensure_ascii=False, separators=(", ", ": ")).encode()).decode() + ("#" + frag if frag else "")
                except Exception:
                    pass
            else:
                line = line.replace(old, new)
            out.append(line)
    with open(uf, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + ("\n" if out else ""))
with open(os.path.join(bak, ".list"), "w") as f:
    f.write("\n".join(changed))
PY
    rc=$?
    if [ "$rc" -eq 0 ] && [ -s "$bak/.list" ] && [ -x "${work_dir}/sing-box" ] && ! "${work_dir}/sing-box" check -C "${CONF_DIR:-${conf_dir}}" >/dev/null 2>&1; then
        rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        local _b
        for _b in "$bak"/*.json; do [ -f "$_b" ] && cp -pf "$_b" "${CONF_DIR:-${conf_dir}}/"; done
        for _b in "$bak"/*.txt.url; do [ -f "$_b" ] && cp -pf "$_b" "${URL_DIR:-${work_dir}/url}/$(basename "$_b" .url)"; done
    fi
    rm -rf "$bak"
    return "$rc"
}
modify_inbound_uuid() {
    local config_file="$1"
    local inbound_type="$3"
    local inbound_number="$4"
    local username="$5"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local protocol=""
    local old_value=""
    local new_uuid=""
    local auth_type=""
    local url_updated=0
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    if [ -z "$username" ]; then
        red "未获取到指定用户名"
        sleep 1
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        red "未安装 jq，无法修改 UUID"
        sleep 1
        return 1
    fi
    protocol=$(jq -r '.inbounds[0].type // empty' "$config_file" 2>/dev/null)
    if [ -z "$protocol" ]; then
        red "无法读取入站类型"
        sleep 1
        return 1
    fi
    auth_type=$(jq -r --arg username "$username" '
        .inbounds[0].users[]? |
        select((.name // .username) == $username) |
        if (.uuid != null and .uuid != "") then
            "uuid"
        elif (.password != null and .password != "") then
            "password"
        else
            ""
        end
    ' "$config_file" 2>/dev/null | head -n 1)
    if [ -z "$auth_type" ]; then
        red "指定用户名不存在，或该用户没有 UUID / password"
        sleep 1
        return 1
    fi
    old_value=$(jq -r --arg username "$username" --arg auth_type "$auth_type" '
        .inbounds[0].users[]? |
        select((.name // .username) == $username) |
        if $auth_type == "uuid" then
            .uuid
        else
            .password
        end
    ' "$config_file" 2>/dev/null | head -n 1)
    if [ -z "$old_value" ] || [ "$old_value" = "null" ]; then
        red "当前用户没有可修改的 UUID"
        sleep 1
        return 1
    fi
    new_uuid=$(cat /proc/sys/kernel/random/uuid)
    jq --arg username "$username" --arg uuid "$new_uuid" --arg auth_type "$auth_type" '
        if (.inbounds[0].users? | type) == "array" then
            .inbounds[0].users |= map(
                if (.name // .username) == $username then
                    if $auth_type == "uuid" then
                        .uuid = $uuid
                    else
                        .password = $uuid
                    end
                else
                    .
                end
            )
        else
            .
        end
    ' "$config_file" > "$config_file.tmp" && mv "$config_file.tmp" "$config_file"
    if [ $? -ne 0 ]; then
        red "UUID 修改失败"
        rm -f "$config_file.tmp"
        sleep 1
        return 1
    fi
    # P0-1：同步更新 per-user 的 -uuid 文件第 2 行，否则随后
    # refresh_user_subscriptions() 会用旧 UUID 覆盖该用户的订阅凭证。
    local _uuid_file="$URL_DIR/${username}/${username}-uuid"
    if [ -f "$_uuid_file" ]; then
        awk -v uuid="$new_uuid" 'NR==1{print; next} NR==2{print uuid; seen=1; next} {print} END{if(!seen) print uuid}' "$_uuid_file" > "$_uuid_file.tmp" && mv "$_uuid_file.tmp" "$_uuid_file"
        # 订阅用户的新 UUID 会写进其所有入站链接：其他入站里同名、同凭证的用户一起改
        if ! sync_user_cred_other_inbounds "$config_file" "$username" "$old_value" "$new_uuid"; then
            yellow "警告：其他入站同步 UUID 失败，已保留原配置"
        fi
    fi
    if [ ! -f "$url_file" ]; then
        red "链接文件不存在：$url_file"
        svc_reload_singbox
        sleep 1
        return 1
    fi
    case "$protocol" in
        tuic)
            if grep -Fq "tuic://${old_value}:" "$url_file"; then
                sed -i "s#tuic://${old_value}:#tuic://${new_uuid}:#g" "$url_file"
                url_updated=1
            fi
            ;;
        vmess)
            while IFS= read -r line; do
                case "$line" in
                    vmess://*)
                        vmess_b64="${line#vmess://}"
                        vmess_json=$(printf '%s' "$vmess_b64" | base64 -d 2>/dev/null)
                        [ -z "$vmess_json" ] && continue
                        vmess_id=$(printf '%s' "$vmess_json" | jq -r '.id // empty' 2>/dev/null)
                        [ "$vmess_id" = "$old_value" ] || continue
                        new_vmess_json=$(printf '%s' "$vmess_json" | jq --arg uuid "$new_uuid" '.id = $uuid' 2>/dev/null)
                        [ -z "$new_vmess_json" ] && continue
                        new_vmess_b64=$(printf '%s' "$new_vmess_json" | base64 -w0)
                        # 只替换这一行（CDN / Tunnel 的 vmess 行各自匹配、各自替换）
                        sed -i "s#^vmess://${vmess_b64}\$#vmess://${new_vmess_b64}#" "$url_file"
                        url_updated=1
                        ;;
                esac
            done < "$url_file"
            ;;
        *)
            for scheme in vless hysteria2 anytls trojan; do
                if grep -Fq "${scheme}://${old_value}@" "$url_file"; then
                    sed -i "s#${scheme}://${old_value}@#${scheme}://${new_uuid}@#g" "$url_file"
                    url_updated=1
                    break
                fi
            done
            # socks / naive 的链接里凭证是 username:password 形式，通用循环匹配不到
            if [ "$url_updated" -eq 0 ]; then
                local _url_user=""
                _url_user=$(jq -r --arg username "$username" '.inbounds[0].users[]? | select((.name // .username) == $username) | .username // empty' "$config_file" 2>/dev/null | head -n 1)
                if [ -n "$_url_user" ]; then
                    if grep -Fq "socks://${_url_user}:${old_value}@" "$url_file"; then
                        sed -i "s#socks://${_url_user}:${old_value}@#socks://${_url_user}:${new_uuid}@#g" "$url_file"
                        url_updated=1
                    elif grep -Fq "naive+https://${_url_user}:${old_value}@" "$url_file"; then
                        sed -i "s#naive+https://${_url_user}:${old_value}@#naive+https://${_url_user}:${new_uuid}@#g" "$url_file"
                        url_updated=1
                    elif grep -Fq "naive+quic://${_url_user}:${old_value}@" "$url_file"; then
                        sed -i "s#naive+quic://${_url_user}:${old_value}@#naive+quic://${_url_user}:${new_uuid}@#g" "$url_file"
                        url_updated=1
                    fi
                fi
            fi
            ;;
    esac
    update_sub_file
    refresh_user_subscriptions
    if [ "$url_updated" -eq 0 ]; then
        yellow "警告：链接文件中未找到用户 ${username}，订阅链接未更新；配置中的 UUID 已修改。"
        echo
        svc_reload_singbox
        sleep 2
        read -n 1 -s -r -p "按任意键返回..."
        echo
        return 0
    fi
    green "==============================================="
    green " UUID 修改完成"
    green "用户名：${username}"
    green "入站：${inbound_type}-${inbound_number}"
    green "新 UUID：${new_uuid}"
    green "==============================================="
    echo
    svc_reload_singbox
    sleep 2
    read -n 1 -s -r -p "按任意键返回..."
    echo
    return 0
}

#修改reality  sni
modify_reality_domain() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local new_sni
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    if ! jq -e '.inbounds[0].tls.enabled == true and .inbounds[0].tls.reality.enabled == true' "$config_file" >/dev/null 2>&1; then
        red "当前入站不是 Reality 配置"
        sleep 1
        return 1
    fi
    clear
    green "================ 修改 Reality 域名 ================"
    echo
    green "1. www.joom.com"
    green "2. www.stengg.com"
    green "3. www.wedgehr.com"
    green "4. www.cerebrium.ai"
    green "5. www.nazhumi.com"
    green "6. addons.mozilla.org"
    green "7. www.iij.ad.jp"
    green "8. 自定义域名"
    echo
    reading "请输入新的Reality伪装域名序号(回车使用默认1): " new_sni
    case "$new_sni" in
        1|"") new_sni="www.joom.com" ;;
        2) new_sni="www.stengg.com" ;;
        3) new_sni="www.wedgehr.com" ;;
        4) new_sni="www.cerebrium.ai" ;;
        5) new_sni="www.nazhumi.com" ;;
        6) new_sni="addons.mozilla.org" ;;
        7) new_sni="www.iij.ad.jp" ;;
        8)
            reading "请输入自定义的伪装域名(例如 www.example.com): " new_sni
            [ -z "$new_sni" ] && new_sni="www.joom.com"
            if ! [[ "$new_sni" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
                red "域名格式无效：只能包含字母、数字、点和横线"
                sleep 1
                return 1
            fi
            ;;
        *)
            red "无效选项"
            sleep 1
            return 1
            ;;
    esac
    jq --arg sni "$new_sni" '
        .inbounds[0].tls.server_name = $sni |
        .inbounds[0].tls.reality.handshake.server = $sni
    ' "$config_file" > "${config_file}.tmp" && mv "${config_file}.tmp" "$config_file"
    if [ $? -ne 0 ]; then
        red "Reality 域名修改失败"
        rm -f "${config_file}.tmp"
        sleep 1
        return 1
    fi
    if [ -f "$url_file" ]; then
        sed -i "s/sni=[^&]*/sni=$new_sni/g" "$url_file"
        update_sub_file
        refresh_user_subscriptions
    else
        red "错误：对应链接文件不存在：$url_file，链接/订阅未更新（配置已修改）"
        svc_reload_singbox
        sleep 1
        return 1
    fi
    svc_reload_singbox
    echo
    green "==============================================="
    green " Reality SNI 已修改"
    green "入站：${inbound_type}-${inbound_number}"
    green "新域名：${new_sni}"
    green "==============================================="
    echo
    sleep 1
    return 0
}
hy2_port_hopping() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local listen_port=""
    local min_port=""
    local max_port=""
    local ip=""
    local uuid=""
    local key_path=""
    local custom_sni=""
    local url_param=""
    local obfs_param=""
    local old_url=""
    local old_obfs=""
    local node_remark=""
    local hy2_link=""
    local hop_comment="Hysteria2_Hop_${inbound_number}"
    local check_cmds=("nft" "curl" "shuf" "python3")
    local install_pkgs=("nftables" "curl" "coreutils" "python3")
    local i
    if [ "$engine" != "sing-box" ] || [ "$inbound_type" != "hysteria2" ]; then
        red "当前入站不是 Hysteria2"
        sleep 1
        return 1
    fi
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        red "未安装 jq，无法读取 Hysteria2 配置"
        sleep 1
        return 1
    fi
    listen_port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
    if [ -z "$listen_port" ] || [ "$listen_port" = "null" ]; then
        red "无法获取 Hysteria2 监听端口"
        sleep 1
        return 1
    fi
    if [ -f "$url_file" ]; then
        old_url=$(cat "$url_file")
        old_obfs=$(hy2_obfs_link_param "$old_url")
    fi
    [ -z "$old_obfs" ] && old_obfs=$(hy2_obfs_param_from_config "$config_file")
    local old_obfs_type=""
    [ -n "$old_obfs" ] && old_obfs_type=$(hy2_obfs_label "$(printf '%s' "$old_obfs" | grep -oP '^obfs=\K[^&#]+')")
    clear
    green "================ Hysteria2 端口跳跃 ================"
    echo
    green "入站：${inbound_type}-${inbound_number}"
    green "配置：${config_file}"
    green "监听端口：${listen_port}"
    if [ -n "$old_obfs" ]; then
        green "混淆：${old_obfs_type}"
    else
        yellow "混淆：未开启"
    fi
    echo
    purple "端口跳跃需确保跳跃区间的端口没有被占用，NAT机请注意可用端口范围。"
    echo
    for i in "${!check_cmds[@]}"; do
        if ! command -v "${check_cmds[$i]}" >/dev/null 2>&1; then
            yellow "检测到缺少依赖 ${install_pkgs[$i]}，正在安装..."
            if [ -f /etc/debian_version ]; then
                apt-get update && apt-get install -y "${install_pkgs[$i]}"
            elif [ -f /etc/redhat-release ]; then
                yum install -y "${install_pkgs[$i]}"
            elif [ -f /etc/alpine-release ]; then
                apk add --no-cache "${install_pkgs[$i]}"
            fi
        fi
    done
    for i in "${!check_cmds[@]}"; do
        if ! command -v "${check_cmds[$i]}" >/dev/null 2>&1; then
            red "缺少依赖：${check_cmds[$i]}"
            sleep 1
            return 1
        fi
    done
    reading "请输入跳跃起始端口: " min_port
    while [ -z "$min_port" ]; do
        red "不能为空，请重新输入: "
        read -r min_port
    done
    if ! [[ "$min_port" =~ ^[0-9]+$ ]] || [ "$min_port" -lt 1 ] || [ "$min_port" -gt 65535 ]; then
        red "起始端口无效"
        sleep 1
        return 1
    fi
    yellow "起始端口为：$min_port"
    reading "请输入跳跃结束端口 (需大于起始端口，回车默认+100): " max_port
    [ -z "$max_port" ] && max_port=$((min_port + 100))
    if ! [[ "$max_port" =~ ^[0-9]+$ ]] || [ "$max_port" -gt 65535 ] || [ "$max_port" -le "$min_port" ]; then
        red "结束端口无效，必须大于起始端口且不能超过 65535"
        sleep 1
        return 1
    fi
    yellow "结束端口为：$max_port"
    echo
    purple "正在设置 ${inbound_type}-${inbound_number} 端口跳跃规则..."
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
    [ -f /proc/sys/net/ipv6/conf/all/forwarding ] && sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1
    nft add table ip hysteria_nat 2>/dev/null
    nft 'add chain ip hysteria_nat prerouting { type nat hook prerouting priority -100; policy accept; }' 2>/dev/null
    if nft list chain ip hysteria_nat prerouting >/dev/null 2>&1; then
        for handle in $(nft -a list chain ip hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"$hop_comment\"" 'index($0, c) {print $NF}'); do
            nft delete rule ip hysteria_nat prerouting handle "$handle" 2>/dev/null
        done
    fi
    nft add rule ip hysteria_nat prerouting udp dport "$min_port"-"$max_port" dnat to :"$listen_port" comment "$hop_comment" 2>/dev/null
    if [ -f /proc/net/if_inet6 ]; then
        nft add table ip6 hysteria_nat 2>/dev/null
        nft 'add chain ip6 hysteria_nat prerouting { type nat hook prerouting priority -100; policy accept; }' 2>/dev/null
        if nft list chain ip6 hysteria_nat prerouting >/dev/null 2>&1; then
            for handle in $(nft -a list chain ip6 hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"$hop_comment\"" 'index($0, c) {print $NF}'); do
                nft delete rule ip6 hysteria_nat prerouting handle "$handle" 2>/dev/null
            done
        fi
        nft add rule ip6 hysteria_nat prerouting udp dport "$min_port"-"$max_port" dnat to :"$listen_port" comment "$hop_comment" 2>/dev/null
    fi
    save_nft_rules 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable nftables >/dev/null 2>&1
        systemctl start nftables >/dev/null 2>&1
    elif command -v rc-service >/dev/null 2>&1; then
        rc-update add nftables default 2>/dev/null
    fi
    if [ -f "$url_file" ]; then
        uuid=$(grep -oP 'hysteria2://\K[^@]+' "$url_file" | head -n1)
    fi
    if [ -z "$uuid" ]; then
        uuid=$(jq -r '.inbounds[0].users[0].password // .inbounds[0].users[0].uuid // empty' "$config_file" 2>/dev/null)
    fi
    if [ -z "$uuid" ]; then
        red "无法获取 Hysteria2 UUID/密码"
        sleep 1
        return 1
    fi
    ip=$(get_realip)
    # 保留原链接的 insecure / pinSHA256（自签证书用 insecure=1+pinSHA256，
    # 硬编码 insecure=0 会让自签证书的链接握手失败）。
    local _old_query="" _old_insecure="" _old_pin=""
    if [ -f "$url_file" ]; then
        _old_query=$(sed -n 's/^hysteria2:\/\/[^?]*?//p' "$url_file" | head -n 1)
        _old_query="${_old_query%%#*}"
    fi
    [[ "$_old_query" =~ insecure=([^&]*) ]] && _old_insecure="${BASH_REMATCH[1]}"
    [[ "$_old_query" =~ pinSHA256=([^&]*) ]] && _old_pin="${BASH_REMATCH[1]}"
    key_path=$(jq -r '.inbounds[0].tls.key_path // empty' "$config_file" 2>/dev/null)
    if [[ "$key_path" =~ /root/cert/([^/]+)/ ]]; then
        custom_sni="${BASH_REMATCH[1]}"
    else
        custom_sni="www.bing.com"
    fi
    url_param="sni=${custom_sni}"
    if [ -n "$_old_insecure" ]; then
        url_param="insecure=${_old_insecure}&${url_param}"
    elif [[ "$key_path" =~ /root/cert/ ]]; then
        url_param="insecure=0&${url_param}"
    else
        url_param="insecure=1&${url_param}"
    fi
    [ -n "$_old_pin" ] && url_param="${url_param}&pinSHA256=${_old_pin}"
    node_remark="${inbound_type}-${inbound_number}"
    if [ -n "$old_obfs" ]; then
        obfs_param="$old_obfs"
    fi
    if [ -n "$obfs_param" ]; then
        echo "hysteria2://${uuid}@${ip}:${listen_port}?${url_param}&alpn=h3&${obfs_param}&mport=${listen_port},${min_port}-${max_port}#${node_remark}" > "$url_file"
    else
        echo "hysteria2://${uuid}@${ip}:${listen_port}?${url_param}&alpn=h3&mport=${listen_port},${min_port}-${max_port}#${node_remark}" > "$url_file"
    fi
    update_sub_file
    declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
    svc_reload_singbox
    hy2_link=$(cat "$url_file")
    echo
    green "Hysteria2-${inbound_number} 端口跳跃已开启"
    if [ -n "$obfs_param" ]; then
        green "已保留 ${old_obfs_type} 混淆"
    fi
    green "$hy2_link"
    green "=================================================="
    purple "跳跃区间：$min_port-$max_port"
    echo
    sleep 1
    return 0
}
disable_hy2_port_hopping() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local hop_comment="Hysteria2_Hop_${inbound_number}"
    local hy2_link=""
    if [ "$engine" != "sing-box" ] || [ "$inbound_type" != "hysteria2" ]; then
        red "当前入站不是 Hysteria2"
        sleep 1
        return 1
    fi
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    clear
    green "================ 关闭端口跳跃 ================"
    echo
    green "入站：${inbound_type}-${inbound_number}"
    echo
    purple "正在清理 ${inbound_type}-${inbound_number} 端口跳跃规则..."
    if nft list chain ip hysteria_nat prerouting &>/dev/null; then
        for handle in $(nft -a list chain ip hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"$hop_comment\"" 'index($0, c) {print $NF}'); do
            nft delete rule ip hysteria_nat prerouting handle "$handle" 2>/dev/null
        done
    fi
    if [ -f /proc/net/if_inet6 ] && nft list chain ip6 hysteria_nat prerouting &>/dev/null; then
        for handle in $(nft -a list chain ip6 hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"$hop_comment\"" 'index($0, c) {print $NF}'); do
            nft delete rule ip6 hysteria_nat prerouting handle "$handle" 2>/dev/null
        done
    fi
    save_nft_rules 2>/dev/null || true
    if [ -f "$url_file" ]; then
        sed -i -E 's/&mport=[^#&]*//g;s/[?&]mport=[^#&]*//g' "$url_file"
        update_sub_file
        declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
        hy2_link=$(cat "$url_file")
    fi
    svc_reload_singbox
    echo
    green "[✔] ${inbound_type}-${inbound_number} 端口跳跃已关闭"
    if [ -n "$hy2_link" ]; then
        green "$hy2_link"
    fi
    echo
    sleep 1
}
modify_hy2_obfs() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local obfs_type="${5:-gecko}"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local obfs_pwd=""
    local old_url=""
    local mport_param=""
    local hy2_link=""
    local obfs_name=""
    case "$obfs_type" in
        gecko|salamander) ;;
        *) red "无效混淆类型"; sleep 1; return 1 ;;
    esac
    obfs_name=$(hy2_obfs_label "$obfs_type")
    if [ "$engine" != "sing-box" ] || [ "$inbound_type" != "hysteria2" ]; then
        red "当前入站不是 Hysteria2"
        sleep 1
        return 1
    fi
    if [ ! -f "$config_file" ] || [ ! -f "$url_file" ]; then
        red "当前 Hysteria2 配置或链接文件不存在"
        sleep 1
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        yellow "检测到缺少依赖 python3，正在安装..."
        if [ -f /etc/debian_version ]; then
            apt-get update && apt-get install -y python3
        elif [ -f /etc/redhat-release ]; then
            yum install -y python3
        elif [ -f /etc/alpine-release ]; then
            apk add --no-cache python3
        fi
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        red "python3 安装失败"
        sleep 1
        return 1
    fi
    old_url=$(cat "$url_file")
    mport_param=$(printf '%s' "$old_url" | grep -oP 'mport=[^#&]+' | head -n1)
    obfs_pwd=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 20)
    if ! python3 - "$config_file" "$obfs_pwd" "$obfs_type" <<'PY'
import json
import sys
path = sys.argv[1]
obfs_pwd = sys.argv[2]
obfs_type = sys.argv[3]
try:
    with open(path, 'r', encoding='utf-8') as f:
        data = json.load(f)
    if not isinstance(data, dict) or not isinstance(data.get('inbounds'), list):
        sys.exit(1)
    found = False
    for ib in data['inbounds']:
        if isinstance(ib, dict) and ib.get('type') == 'hysteria2':
            if obfs_type == 'salamander':
                ib['obfs'] = {
                    'type': 'salamander',
                    'password': obfs_pwd
                }
            else:
                ib['obfs'] = {
                    'type': 'gecko',
                    'password': obfs_pwd,
                    'min_packet_size': 512,
                    'max_packet_size': 1200
                }
            found = True
    if not found:
        sys.exit(1)
    import os as _os
    import tempfile as _tempfile
    _fd, _tmp = _tempfile.mkstemp(prefix=".hy2-obfs-", dir=_os.path.dirname(path))
    try:
        with _os.fdopen(_fd, 'w', encoding='utf-8') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
        _os.replace(_tmp, path)
    except Exception:
        try:
            _os.unlink(_tmp)
        except Exception:
            pass
        raise
except Exception:
    sys.exit(1)
PY
    then
        red "Hysteria2 ${obfs_name} 混淆配置失败"
        sleep 1
        return 1
    fi
    local obfs_link_param=""
    if [ "$obfs_type" = "salamander" ]; then
        obfs_link_param="obfs=salamander&obfs-password=${obfs_pwd}"
    else
        obfs_link_param="obfs=gecko&obfs-password=${obfs_pwd}&obfs-min=512&obfs-max=1200"
    fi
    if ! hy2_link_set_obfs "$url_file" "$obfs_link_param" "$mport_param"; then
        red "链接更新失败"
        sleep 1
        return 1
    fi
    update_sub_file
    declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
    svc_reload_singbox
    hy2_link=$(cat "$url_file")
    echo
    green "=================================================="
    green "${inbound_type}-${inbound_number} Hysteria2 ${obfs_name} 混淆已开启"
    green "=================================================="
    green "$hy2_link"
    green "=================================================="
    echo
    sleep 1
}
disable_hy2_obfs() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local hy2_link=""
    if [ "$engine" != "sing-box" ] || [ "$inbound_type" != "hysteria2" ]; then
        red "当前入站不是 Hysteria2"
        sleep 1
        return 1
    fi
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        red "未安装 python3，无法修改配置"
        sleep 1
        return 1
    fi
    python3 - "$config_file" <<'PY'
import json
import sys
path = sys.argv[1]
try:
    with open(path, 'r', encoding='utf-8') as f:
        data = json.load(f)
    if not isinstance(data, dict) or not isinstance(data.get('inbounds'), list):
        sys.exit(1)
    found = False
    for ib in data['inbounds']:
        if isinstance(ib, dict) and ib.get('type') == 'hysteria2':
            ib.pop('obfs', None)
            found = True
    if not found:
        sys.exit(1)
    import os as _os
    import tempfile as _tempfile
    _fd, _tmp = _tempfile.mkstemp(prefix=".hy2-obfs-", dir=_os.path.dirname(path))
    try:
        with _os.fdopen(_fd, 'w', encoding='utf-8') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
        _os.replace(_tmp, path)
    except Exception:
        try:
            _os.unlink(_tmp)
        except Exception:
            pass
        raise
except Exception:
    sys.exit(1)
PY
    if [ $? -ne 0 ]; then
        red "关闭混淆失败"
        sleep 1
        return 1
    fi
    if [ -f "$url_file" ]; then
        hy2_link_set_obfs "$url_file" "" ""
        update_sub_file
        declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
        hy2_link=$(cat "$url_file")
    fi
    svc_reload_singbox
    echo
    green "=================================================="
    green "${inbound_type}-${inbound_number} Hysteria2 混淆已关闭"
    green "=================================================="
    if [ -n "$hy2_link" ]; then
        green "$hy2_link"
    fi
    green "=================================================="
    echo
    sleep 1
}
# 优化并设置 DNS 
optimize_dns() {
    local cloudflare_ipv4="1.1.1.1"
    local google_ipv4="8.8.8.8"
    local cloudflare_ipv6="2606:4700:4700::1111"
    local google_ipv6="2001:4860:4860::8888"

    local ipv6_available=0
    if command -v ip >/dev/null 2>&1; then
        ip -6 addr show scope global 2>/dev/null | grep -q inet6 && ipv6_available=1
    elif [ -r /proc/net/if_inet6 ]; then
        awk '$4=="00"{f=1} END{exit !f}' /proc/net/if_inet6 && ipv6_available=1
    fi

    # systemd-resolved 的 stub 文件是符号链接，直接覆盖会丢掉本地解析；
    # 备份后再补缺，不截断原文件（保留 search/options 行）。
    cp -f /etc/resolv.conf "/etc/resolv.conf.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null
    if [ -L /etc/resolv.conf ]; then
        yellow "警告：/etc/resolv.conf 是 systemd-resolved 的符号链接，已跳过改写"
        return 1
    fi
    local _ns
    for _ns in "$cloudflare_ipv4" "$google_ipv4"; do
        grep -q "^nameserver[[:space:]]*${_ns}[[:space:]]*$" /etc/resolv.conf 2>/dev/null || echo "nameserver $_ns" >> /etc/resolv.conf
    done
    if [[ $ipv6_available -eq 1 ]]; then
        for _ns in "$cloudflare_ipv6" "$google_ipv6"; do
            grep -q "^nameserver[[:space:]]*${_ns}[[:space:]]*$" /etc/resolv.conf 2>/dev/null || echo "nameserver $_ns" >> /etc/resolv.conf
        done
    fi
}

disable_open_sub() {
    while true; do
    local nginx_status=$(check_nginx 2>/dev/null)
    
    clear
    echo ""
    green "=== 节点订阅管理 ===\n"
    printf "${purple}--Nginx 状态: %s${re}\n" "$(to_chinese "$nginx_status")"
    skyblue "------------"
    green "1. 启动nginx"
    skyblue "------------"
	green "2. 停止nginx"
    skyblue "------------"
	green "3. 重启nginx"
    skyblue "------------"
	green "4. nginx配置"
    skyblue "------------"
    green "5. 关闭节点订阅"
    skyblue "------------"
    green "6. 开启重置订阅"
    skyblue "------------"
	green "7. 启用域名订阅"
    skyblue "------------"
	green "8. 删除域名订阅"
    skyblue "------------"
	green "9. nginx更新"
    skyblue "------------"
	green "10. nginx 反向代理"
    skyblue "------------"
	green "11. 域名证书管理"
    skyblue "------------"
    purple "0. 返回主菜单"
    skyblue "------------"
	local choice
    reading "请输入选择: " choice
    case "${choice}" in
	    1)
            if start_nginx; then green "Nginx 服务已启动"; else red "Nginx 启动失败"; fi
			sleep 1
            ;;
        2)
            if stop_nginx; then yellow "Nginx 服务已停止"; else red "Nginx 停止失败"; fi
			sleep 1
            ;;
        3)
            if restart_nginx; then green "Nginx 服务已重启"; else red "Nginx 重启失败"; fi
			sleep 1
            ;;
		4)
            while true; do
                clear
                green "=== Nginx配置管理 ==="
                skyblue "------------"
                avail_dir="/etc/nginx/sites-available"
                enabled_dir="/etc/nginx/sites-enabled"                        
                
                # 防止目录不存在导致报错
                mkdir -p "$avail_dir" "$enabled_dir"

                mapfile -t all_conf < <(ls "$avail_dir" 2>/dev/null | grep '\.conf$')
				disabled_list=()
                enabled_list=()
                for conf in "${all_conf[@]}"; do
                    if [ -L "$enabled_dir/$conf" ]; then
                        enabled_list+=("$conf")
                    else
                        disabled_list+=("$conf")
                    fi
                done
                local idx=1
                local mapping=()

                # --- 上部分：显示未启用 (不在 sites-enabled 中) ---
                green "未启用配置:"
                if [ ${#disabled_list[@]} -eq 0 ]; then
                    echo " (暂无)"
                else
                    for conf in "${disabled_list[@]}"; do
                        domain=$(nginx_get_domain "$avail_dir/$conf")
echo -e " $idx. \033[33m$conf\033[0m \033[36m[$domain]\033[0m"
                        mapping[$idx]="$conf:enable"
                        ((idx++))
                    done
                fi
                skyblue "------------"
                # --- 下部分：显示已启用 (已链接到 sites-enabled) ---
                green "已启用配置:"
                if [ ${#enabled_list[@]} -eq 0 ]; then
                    echo " (暂无)"
                else
                    for conf in "${enabled_list[@]}"; do
                        domain=$(nginx_get_domain "$avail_dir/$conf")
[ -z "$domain" ] && domain="无域名"
echo -e " $idx. \033[33m$conf\033[0m \033[36m[$domain]\033[0m"
                        mapping[$idx]="$conf:disable"
                        ((idx++))
                    done
                fi

                skyblue "------------"
                purple "0. 返回上级菜单"
                skyblue "------------"
                echo -e "操作指南: 输入 \033[33m纯数字\033[0m 切换启用/停用状态"
                echo -e "          输入 \033[31md+数字\033[0m 彻底删除对应配置 (例如 d1)"
                echo -n "请选择操作: "
                read sub_choice

                [ "$sub_choice" == "0" ] && break

                if [[ "$sub_choice" =~ ^[dD]([0-9]+)$ ]]; then
                    del_idx="${BASH_REMATCH[1]}"
                    target_info=${mapping[$del_idx]}
                    if [ -z "$target_info" ]; then
                        yellow "选择无效，请重新输入"
                        sleep 1
                        continue
                    fi
                    filename=${target_info%:*}
                    
                    echo ""
                    read -p "⚠️ : 确定要彻底删除配置 [$filename] 吗？(y/n): " confirm_del
                    if [[ "$confirm_del" == [yY]* ]]; then
                        rm -f "$avail_dir/$filename"
                        rm -f "$enabled_dir/$filename"
                        green "已彻底删除配置文件: $filename"
                        
                        echo -e "\033[1;33m正在验证并重载 Nginx 配置...\033[0m"
                        if nginx -t > /dev/null 2>&1; then
                            svc_reload_nginx
                            green "Nginx 已自动重载！"
                        else
                            red "错误：Nginx 配置检查失败，请手动排查！"
                        fi
                        sleep 2
                    fi
                    continue
                fi

                target_info=${mapping[$sub_choice]}
                if [ -z "$target_info" ]; then
                    yellow "选择无效，请重新输入"
                    sleep 1
                    continue
                fi
                filename=${target_info%:*}
                action=${target_info#*:}
                if [ "$action" == "enable" ]; then
                    ln -sf "$avail_dir/$filename" "$enabled_dir/$filename"
                    green "已创建软链接: $filename"
                else
                    rm -f "$enabled_dir/$filename"
                    yellow "已断开软链接: $filename"
                fi

                echo -e "\033[1;33m正在验证 Nginx 配置...\033[0m"
                if nginx -t > /dev/null 2>&1; then
                    svc_reload_nginx
                    green "Nginx 配置正常，已自动重载！"
                else
                    red "错误：Nginx 配置语法检查失败，请手动排查！"
                    
                    if [ "$action" == "enable" ]; then
                        yellow "已撤销刚才启用的软链接，以保证Nginx正常运行。"
                        rm -f "$enabled_dir/$filename"
                    fi
                fi
                sleep 2
            done
			sleep 1
            ;;
        5)
           rm -f /etc/nginx/conf.d/sing-box.conf
		   if restart_nginx; then green "节点订阅已删除"; else red "节点订阅已删除，但 nginx 重启失败"; fi
		   sleep 1
		   ;;
        6)
		   # 只轮换订阅 token，不动全局 $password（节点密钥）；配置走
		   # add_nginx_conf，保证端口、nginx -t、重启检查和链接一致。
		   local _old_tok
		   _old_tok=$(get_sub_token)
		   rotate_sub_token >/dev/null
		   if add_nginx_conf; then
		       server_ip=$(get_realip)
		       sub_token=$(get_sub_token)
		       sync_domain_sub_token "$_old_tok" "$sub_token"
		       allow_port $nginx_port/tcp > /dev/null 2>&1
		       green "新的订阅链接为：http://$server_ip:$nginx_port/$sub_token"
		   else
		       [ -n "$_old_tok" ] && printf '%s' "$_old_tok" > "$SUB_TOKEN_FILE"
		       red "订阅重置失败：nginx 配置未生效，旧订阅仍有效"
		   fi
		   sleep 1
		    ;;

		7)
                clear
                skyblue "=== 配置域名 ==="
                local domain
                reading "请输入你的订阅域名: " domain
                [[ -z "$domain" ]] && { red "错误：域名不能为空！"; sleep 1; continue; }
                if [[ ! "$domain" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ || "$domain" == *".."* ]]; then
                    red "错误：域名格式无效！"
                    sleep 1; continue
                fi
                
                stop_nginx
                check_and_issue_ssl "$domain"
                local cert_file="" key_file=""
                for base_dir in "/root/cert" "/etc/nginx/cert"; do
                    if [[ -f "$base_dir/$domain/fullchain.pem" && -f "$base_dir/$domain/privkey.pem" ]]; then
                        cert_file="$base_dir/$domain/fullchain.pem"
                        key_file="$base_dir/$domain/privkey.pem"
                        break
                    fi
                done
                if [[ -z "$cert_file" ]]; then
                    red "错误：未能获取到域名 $domain 的有效 SSL 证书（申请可能已失败），配置终止！"
                    restart_nginx
                    sleep 1
                    continue
                fi
                
                stop_nginx
                nginx2_port=$(get_available_port)
                # 不轮换 token：IP 订阅（sing-box.conf）还在用当前 token，轮换会让它 404
                sub_token=$(get_sub_token)
                
                cat > /etc/nginx/conf.d/sing-box1.conf << EOF
server {
    listen $nginx2_port ssl;
    listen [::]:$nginx2_port ssl;
    server_name $domain;

    ssl_certificate $cert_file;
    ssl_certificate_key $key_file;

    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";

    location = /$sub_token {
        alias /etc/sing-box/sub.txt;
        default_type 'text/plain; charset=utf-8';
        add_header Cache-Control "no-cache, no-store, must-revalidate";
        add_header Pragma "no-cache";
        add_header Expires "0";
    }

    location / {
        return 404;
    }
	location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
EOF
                allow_port $nginx2_port/tcp > /dev/null 2>&1
                if restart_nginx; then
                    green "域名订阅链接为：https://$domain:$nginx2_port/$sub_token"
                else
                    red "域名订阅配置已写入，但 nginx 重启失败"
                fi
                sleep 1
                ;;
		8)
		   rm -f /etc/nginx/conf.d/sing-box1.conf
		   if restart_nginx; then green "域名订阅已删除"; else red "域名订阅已删除，但 nginx 重启失败"; fi
		   sleep 1
		   ;;
	    9)
            if ! command -v apt >/dev/null 2>&1 || ! command -v lsb_release >/dev/null 2>&1; then
                red "nginx 更新仅支持 Debian/Ubuntu（需要 apt 与 lsb_release）"
                sleep 1
                continue
            fi
            clear
            skyblue "=============================="
            green "       Nginx 版本检查与更新       "
            skyblue "=============================="
            
            echo -e "正在检测最新版本..."
            
            if [ -f /etc/os-release ]; then
                . /etc/os-release
                OS=$ID
            else
                OS="debian"
            fi
            
            apt install -y curl gnupg2 ca-certificates lsb-release debian-archive-keyring >/dev/null 2>&1
            curl -s https://nginx.org/keys/nginx_signing.key | gpg --dearmor | tee /usr/share/keyrings/nginx-archive-keyring.gpg >/dev/null 2>&1
            CODENAME=$(lsb_release -cs)
            echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/mainline/$OS $CODENAME nginx" > /etc/apt/sources.list.d/nginx.list
            
            apt-get update >/dev/null 2>&1
            
            CURRENT_VERSION=$(nginx -v 2>&1 | awk -F'/' '{print $2}')
            LATEST_VERSION=$(apt-cache policy nginx | grep Candidate | awk '{print $2}')
            
            echo -e "当前安装版本: ${CURRENT_VERSION:-未知}"
            echo -e "官方最新版本: ${LATEST_VERSION:-未知}"
            echo ""
            
            read -p "是否确认更新/升级 Nginx 到最新版？[y/N]: " choice_update
            if [[ "${choice_update}" =~ ^[Yy]$ ]]; then
                echo ""
                green "[+] 开始 Nginx 升级..."
                apt install -y --only-upgrade nginx || apt install -y nginx
                if [ -f /etc/nginx/nginx.conf ] && ! grep -q "sites-enabled" /etc/nginx/nginx.conf; then
                    if grep -q "conf.d/\*.conf;" /etc/nginx/nginx.conf; then
                        sed -i '/include \/etc\/nginx\/conf.d\/\*.conf;/a \    include /etc/nginx/sites-enabled/*;' /etc/nginx/nginx.conf
                    fi
                fi
                
                # 测试并重载
                if nginx -t; then
                    if command -v systemctl >/dev/null 2>&1; then
                        systemctl enable --now nginx
                        systemctl reload nginx
                    else
                        nginx -s reload
                    fi
                    green "[✔] Nginx 升级成功并已重载服务！"
                else
                    yellow "[!] Nginx 配置文件测试未通过，请检查配置。"
                fi
            else
                yellow "已取消更新。"
            fi
            echo ""
            read -p "按回车键继续..."
			sleep 1
            ;;
       10)
    clear
    green "=== 添加 Nginx 反向代理 ==="
    skyblue "------------"
    
    echo -e "请输入目标反代地址"
    echo -e "(例如 \033[33mhttp://127.0.0.1:8899\033[0m 或 \033[33mhttp://127.0.0.1:8899/aGnZvKr7AL/\033[0m): "
    read -p "反代地址 : " proxy_target
    if [ -z "$proxy_target" ]; then
        red "错误：反代地址不能为空！"
        sleep 1.5; continue
    fi
    if [[ ! "$proxy_target" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$ ]]; then
        red "错误：反代地址格式无效（应为 http(s)://host[:port][/path]）！"
        sleep 1.5; continue
    fi

    echo -e "\n请输入要绑定的域名: "
    read -p "域名 : " proxy_domain
    if [ -z "$proxy_domain" ]; then
        red "错误：域名不能为空！"
        sleep 1.5; continue
    fi
    if [[ ! "$proxy_domain" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ || "$proxy_domain" == *".."* ]]; then
        red "错误：域名格式无效！"
        sleep 1.5; continue
    fi

    echo -e "\n\033[1;33m正在检查并处理 SSL 证书...\033[0m"
    check_and_issue_ssl "$proxy_domain"
    if [ $? -ne 0 ]; then
        red "证书获取失败，无法继续配置反代！"
        sleep 2; continue
    fi
    final_cert="$cert_file"
    final_key="$key_file"

    echo -e "\n请输入 Nginx 配置文件名称 (直接回车则自动生成随机名称): "
    read -p "配置名 : " custom_conf_name
    
    if [ -z "$custom_conf_name" ]; then
        rand_str=$(cat /dev/urandom | tr -dc 'a-zA-Z0-9' | fold -w 6 | head -n 1)
        conf_name="${proxy_domain}_${rand_str}"
    else
        if [[ ! "$custom_conf_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            red "错误：配置文件名只能包含字母、数字、点、下划线和连字符！"
            sleep 1.5; continue
        fi
        conf_name="${custom_conf_name%.conf}"
    fi
    rm -f /etc/nginx/sites-enabled/default
    avail_file="/etc/nginx/sites-available/${conf_name}.conf"
    enabled_file="/etc/nginx/sites-enabled/${conf_name}.conf"

    cat > "$avail_file" <<EOF
server {
    listen 80;
    server_name ${proxy_domain};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name ${proxy_domain};

    ssl_certificate ${final_cert};
    ssl_certificate_key ${final_key};

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;

    location / {
        proxy_pass ${proxy_target};
        
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
    ln -sf "$avail_file" "$enabled_file"
    echo -e "\n\033[1;33m正在验证并加载 Nginx 配置...\033[0m"
    if nginx -t >/dev/null 2>&1; then
        if command_exists rc-service 2>/dev/null; then
            rc-service nginx reload
        elif type restart_nginx >/dev/null 2>&1; then
            restart_nginx
        else 
            systemctl restart nginx
        fi
        
        green "配置生成成功！"
        skyblue "配置文件: $avail_file"
        skyblue "访问地址: https://${proxy_domain}"
    else
        red "Nginx 配置语法检查失败！已自动撤销此配置。"
        rm -f "$enabled_file"
    fi
    
    echo ""
    read -n 1 -s -r -p "按任意键返回上级菜单..."
    sleep 1
    ;;
       11) cert_manager
		   ;;
        0) 
        break
        ;; 
        *)  
        red "无效的选项！"
        sleep 1 
        ;;
    esac
  done
}

# 入站改动后刷新所有用户的订阅：按用户现有链接逐条匹配当前入站链接
# （先按含端口的完整特征匹配，再按去端口/去 SNI 的宽松特征匹配），用新
# 链接替换、删除已不存在的入站链接，并重建用户的 -sub 文件。只动用户已
# 有的节点，不会把未选的入站塞进用户订阅。
refresh_user_subscriptions() {
    local _url_dir="${URL_DIR:-${work_dir}/url}"
    [ -d "$_url_dir" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$_url_dir" <<'PY'
import base64
import json
import os
import re
import sys
import urllib.parse

url_dir = sys.argv[1]

def split_url(line):
    line = line.strip()
    if not line:
        return None
    if line.startswith("vmess://"):
        rest = line[len("vmess://"):]
        frag = ""
        if "#" in rest:
            rest, frag = rest.split("#", 1)
        try:
            # P2-16：URL-safe base64（-/_）与无填充形式：先换回标准字符再补填充
            b64 = rest.translate(str.maketrans("-_", "+/"))
            raw = base64.b64decode(b64 + "=" * (-len(b64) % 4))
            obj = json.loads(raw.decode("utf-8"))
        except Exception:
            return None
        return ("vmess", obj, frag)
    m = re.match(r"^([a-z0-9+.-]+)://(.*)$", line)
    if not m:
        return None
    scheme, rest = m.group(1), m.group(2)
    frag = ""
    if "#" in rest:
        rest, frag = rest.split("#", 1)
    if "@" in rest:
        userinfo, hostpart = rest.rsplit("@", 1)
    else:
        userinfo, hostpart = "", rest
    try:
        parsed = urllib.parse.urlsplit(line)
        host = parsed.hostname or ""
        port = parsed.port
        path = parsed.path or ""
        query = urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
    except Exception:
        host, port, path, query = "", None, "", []
    return (scheme, userinfo, host, port, path, tuple(sorted(query)), frag)

def _disc(parsed):
    # fuzzy 多候选时的二次确认字段：(port, path, frag, sni)
    if parsed is None:
        return (None, None, None, None)
    if parsed[0] == "vmess":
        obj, frag = parsed[1], parsed[2]
        return (str(obj.get("port")), obj.get("path"), frag, obj.get("sni"))
    scheme, userinfo, host, port, path, query, frag = parsed
    qd = dict(query)
    # 区分入站的 path：vless/vmess 类链接的 WS/XHTTP 路径在 path 查询参数里
    # （URL path 为空），其余协议用 URL path。
    return (port, qd.get("path", path), frag, qd.get("sni"))

def keys(parsed):
    if parsed is None:
        return (None, None, None)
    if parsed[0] == "vmess":
        _, obj, frag = parsed
        exact = ("vmess", obj.get("add"), str(obj.get("port")),
                 obj.get("net"), obj.get("path"), obj.get("host"),
                 obj.get("tls"), obj.get("sni"), obj.get("ps"))
        loose = ("vmess", obj.get("add"), obj.get("net"), obj.get("path"),
                 obj.get("host"), obj.get("tls"), obj.get("ps"))
        # vmess 的 loose 已含 path/ps，不受同 host 串行影响，fuzzy 保持 None 不动它。
        return (exact, loose, None)
    scheme, userinfo, host, port, path, query, frag = parsed
    exact = (scheme, host, port, path, tuple(sorted(query)), frag)
    # P1-1：loose 键忽略 encryption、sni、frag（备注），只留 scheme/host/port/path
    # + 其余 query 参数；主链接改了这三项后，已有用户订阅里的对应行仍能匹配上
    # 并更新，而不是被丢弃。
    # Issue 2：旧版 loose 不含 port/path，同 host 下只差 path/port 的两个入站
    # 会串行——现把 port/path 加回 loose；改路径/改端口的兜底交给下面的 fuzzy 层。
    # 注意 vless/vmess 类链接的 WS/XHTTP 路径在 path 查询参数里（URL path 为空），
    # 所以这里的 path 取查询参数 path（无则取 URL path）。
    loose_q = tuple(sorted((k, v) for k, v in query if k not in ("sni", "encryption", "path", "obfs", "obfs-password", "obfs-min", "obfs-max", "mport")))
    qpath = dict(query).get("path", path)
    loose = (scheme, host, port, qpath, loose_q)
    # fuzzy：旧版 loose（scheme/host + 其余 query），只在 loose 命中不到时用，
    # 且多候选时必须按 port/path/frag/sni 决出唯一胜出者，平局不认。
    fuzzy = (scheme, host, loose_q)
    return (exact, loose, fuzzy)

def qt_key(parsed):
    # 临时隧道链接：域名会变，按 协议+备注 匹配
    if parsed is None:
        return None
    if parsed[0] == "vmess":
        ps = str(parsed[1].get("ps", ""))
        return ("qt", ps) if ("临时隧道" in ps or "QuickTunnel-" in ps) else None
    frag = urllib.parse.unquote(parsed[-1] or "")
    # 不含协议：临时隧道切换 VMess/VLESS 后，用户订阅仍能按备注对上
    return ("qt", frag) if ("临时隧道" in frag or "QuickTunnel-" in frag) else None

def with_user_cred(src_line, user_line, user_uuid):
    sp = split_url(src_line)
    up = split_url(user_line)
    if sp is None or up is None:
        return src_line
    if sp[0] == "vmess":
        _, obj, frag = sp
        obj["id"] = user_uuid
        enc = base64.b64encode(json.dumps(
            obj, ensure_ascii=False, separators=(", ", ": ")).encode("utf-8")).decode("ascii")
        return "vmess://" + enc + ("#" + frag if frag else "")
    scheme = sp[0]
    if scheme == "tuic":
        upw = up[1].split(":", 1)[1] if ":" in up[1] else ""
        return re.sub(r"^tuic://[^:@]+:[^@]+@",
                      "tuic://" + user_uuid + ":" + upw + "@", src_line, count=1)
    if scheme in ("vless", "trojan", "hysteria2", "hy2", "anytls"):
        return re.sub(r"^" + re.escape(scheme) + r"://[^@]+@",
                      scheme + "://" + user_uuid + "@", src_line, count=1)
    if scheme in ("socks", "naive+https", "naive+quic"):
        uinfo = up[1]
        return re.sub(r"^[a-z0-9+.-]+://[^@]+@",
                      scheme + "://" + uinfo + "@", src_line, count=1)
    return src_line

def load_sources():
    entries = []
    for name in sorted(os.listdir(url_dir)):
        if not name.endswith(".txt"):
            continue
        p = os.path.join(url_dir, name)
        if not os.path.isfile(p):
            continue
        with open(p, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                parsed = split_url(line)
                if parsed is None:
                    continue
                ex, lo, fz = keys(parsed)
                entries.append({"exact": ex, "loose": lo, "fuzzy": fz,
                                "qt": qt_key(parsed), "scheme": parsed[0], "line": line,
                                "disc": _disc(parsed)})
    return entries

def traffic_line_for(username):
    state_file = "/etc/sing-box/user_manager/traffic/state.json"
    limit_dir = "/etc/sing-box/user_manager/limits"
    used = 0
    limit_bytes = 0
    enabled = False
    try:
        with open(state_file, "r", encoding="utf-8") as f:
            state = json.load(f)
            used = int(state.get("users", {}).get(username, {}).get("period_total", 0) or 0)
    except Exception:
        pass
    try:
        with open(os.path.join(limit_dir, username + ".json"), "r", encoding="utf-8") as f:
            ld = json.load(f)
            enabled = bool(ld.get("enabled", False))
            limit_bytes = int(ld.get("limit_bytes", 0) or 0)
    except Exception:
        pass
    def fmt(val):
        val = float(val)
        if val >= 1024**3:
            return f"{val/1024**3:.2f} GB"
        if val >= 1024**2:
            return f"{val/1024**2:.2f} MB"
        if val >= 1024:
            return f"{val/1024:.2f} KB"
        return f"{int(val)} B"
    if enabled and limit_bytes > 0:
        rem = max(limit_bytes - used, 0)
        remark = f"📊 剩余流量: {fmt(rem)} | 已用: {fmt(used)}"
    else:
        remark = f"📊 剩余流量: 无限制 | 已用: {fmt(used)}"
    safe = urllib.parse.quote(remark)
    return f"vless://00000000-0000-0000-0000-000000000000@127.0.0.1:10000?encryption=none&security=none&type=tcp#{safe}"

def qt_live_identities(url_dir):
    # P2-13b：QT 入站是否还存在。专用入站看 quick/*.dedicated 标记，
    # 非专用入站看 /etc/systemd/system/cf-quick-*.service 单元文件；
    # 两者都在 qt_remove（删入站）时删掉，qt_stop（停隧道）时都保留。
    # SB_QT_UNIT_DIR 仅供隔离测试覆盖单元目录，生产默认 /etc/systemd/system。
    live = set()
    work_dir = os.path.dirname(url_dir.rstrip("/"))
    try:
        for name in os.listdir(os.path.join(work_dir, "quick")):
            if name.endswith(".dedicated"):
                base = name[:-len(".dedicated")]
                if "-" in base:
                    t, n = base.rsplit("-", 1)
                    if n.isdigit():
                        live.add((t, n))
    except Exception:
        pass
    try:
        for name in os.listdir(os.environ.get("SB_QT_UNIT_DIR", "/etc/systemd/system")):
            if name.startswith("cf-quick-") and name.endswith(".service") \
                    and name != "cf-quick-watchdog.service":
                base = name[len("cf-quick-"):-len(".service")]
                if "-" in base:
                    t, n = base.rsplit("-", 1)
                    if n.isdigit():
                        live.add((t, n))
    except Exception:
        pass
    return live

def qt_line_may_return(oq, live):
    # 备注带入站编号的非专用隧道行：只认该入站还存在；
    # 不带编号的专用隧道行（或旧版备注）：任一 QT 入站存在即可。
    frag = oq[1] or ""
    m = re.search(r"临时隧道-(.+)-(\d+)\s*$", frag) \
        or re.search(r"QuickTunnel-(.+)-(\d+)\s*$", frag)
    if m:
        return (m.group(1), m.group(2)) in live
    return len(live) > 0

sources = load_sources()
qt_live = qt_live_identities(url_dir)
for user_dir_name in sorted(os.listdir(url_dir)):
    user_dir = os.path.join(url_dir, user_dir_name)
    if not os.path.isdir(user_dir):
        continue
    uuid_file = os.path.join(user_dir, user_dir_name + "-uuid")
    links_file = os.path.join(user_dir, user_dir_name)
    if not os.path.isfile(uuid_file) or not os.path.isfile(links_file):
        continue
    try:
        with open(uuid_file, "r", encoding="utf-8") as f:
            parts = f.read().splitlines()
        user_uuid = parts[1].strip() if len(parts) > 1 else ""
    except Exception:
        continue
    if not user_uuid:
        continue
    with open(links_file, "r", encoding="utf-8", errors="ignore") as f:
        old_lines = [ln.strip() for ln in f if ln.strip()]
    # 隧道停止时暂存的临时隧道链接，隧道恢复后自动放回订阅
    pending_file = os.path.join(user_dir, user_dir_name + "-qtpending")
    if os.path.isfile(pending_file):
        with open(pending_file, "r", encoding="utf-8", errors="ignore") as f:
            old_lines += [ln.strip() for ln in f if ln.strip()]
    pending = []
    used_idx = set()
    new_lines = []
    dropped = 0
    bad_schemes = []
    qt_gone = 0
    for old in old_lines:
        parsed = split_url(old)
        if parsed is None:
            bad_schemes.append(old.split("://", 1)[0] if "://" in old else "?")
            continue
        ex, lo, fz = keys(parsed)
        hit = None
        for i, e in enumerate(sources):
            if i in used_idx:
                continue
            if e["exact"] == ex:
                hit = i
                break
        if hit is None:
            for i, e in enumerate(sources):
                if i in used_idx:
                    continue
                if e["loose"] == lo:
                    hit = i
                    break
        if hit is None and fz is not None:
            # fuzzy 兜底（P1-1：单站改路径/改端口后节点不消失）：只认唯一候选；
            # 多候选时按 port/path/frag/sni 计分，唯一最高分才认，平局不认，
            # 宁可丢弃告警也不串到别的入站。
            cands = [i for i, e in enumerate(sources)
                     if i not in used_idx and e["fuzzy"] == fz]
            oport, opath, _of, _os = _disc(parsed)
            if len(cands) == 1:
                d = sources[cands[0]]["disc"]
                if d[0] == oport or d[1] == opath:
                    hit = cands[0]
            elif len(cands) > 1:
                ofrag, osni = _of, _os
                best = None
                best_score = -1
                tie = False
                for i in cands:
                    d = sources[i]["disc"]
                    score = (1 if d[0] == oport else 0) \
                          + (1 if d[1] == opath else 0) \
                          + (1 if d[2] == ofrag else 0) \
                          + (1 if d[3] == osni else 0)
                    if score > best_score:
                        best, best_score, tie = i, score, False
                    elif score == best_score:
                        tie = True
                if not tie and best is not None:
                    hit = best
        oq = qt_key(parsed)
        if hit is None and oq is not None:
            for i, e in enumerate(sources):
                if i in used_idx:
                    continue
                if e["qt"] == oq:
                    hit = i
                    break
        if hit is None and oq is not None and "QuickTunnel-" in oq[1]:
            # 兼容旧版备注
            for i, e in enumerate(sources):
                if i not in used_idx and e["qt"] is not None and e["scheme"] == parsed[0]:
                    hit = i
                    break
        if hit is None:
            if oq is not None and qt_line_may_return(oq, qt_live):
                pending.append(old)
                continue
            if oq is not None:
                # P2-13b：QT 入站已删，旧隧道行不再暂存，避免按备注复活。
                qt_gone += 1
                continue
            dropped += 1
            continue
        used_idx.add(hit)
        new_lines.append(with_user_cred(sources[hit]["line"], old, user_uuid))
    with open(links_file, "w", encoding="utf-8") as f:
        for ln in new_lines:
            f.write(ln + "\n")
    if pending:
        with open(pending_file, "w", encoding="utf-8") as f:
            for ln in pending:
                f.write(ln + "\n")
    elif os.path.isfile(pending_file):
        os.remove(pending_file)
    if bad_schemes:
        print(f"警告：用户 {user_dir_name} 的订阅有 {len(bad_schemes)} 条无法解析的链接（{','.join(sorted(set(bad_schemes)))}），已跳过")
    if qt_gone:
        print(f"警告：用户 {user_dir_name} 的订阅移除了 {qt_gone} 条已删除临时隧道的节点链接")
    if dropped:
        print(f"警告：用户 {user_dir_name} 的订阅移除了 {dropped} 条已不存在的节点链接")
    sub_file = os.path.join(user_dir, user_dir_name + "-sub")
    if os.path.isfile(sub_file):
        content = traffic_line_for(user_dir_name) + "\n" + "\n".join(new_lines)
        with open(sub_file, "wb") as f:
            f.write(base64.b64encode(content.encode("utf-8")))
PY
}

# 更新链接文件里的端口（改端口后调用）：vless/trojan/tuic/hy2/anytls/socks/
# naive 换 host:port 部分；vmess 解码 JSON 改 port 再编码。
# P1-7：判断一行链接是否为 CDN / argo(Tunnel) / 临时隧道(QT) 变体行。
# 变体行的 host 端口恒为 443，改入站端口时必须跳过。识别依据与脚本内既有
# 约定一致：CDN 备注以 _cdn 结尾（get_inbound_cdn_domain 同款判断），
# argo 备注含 Tunnel-，QT 备注含「临时隧道」或 QuickTunnel-（qt_key 同款判断）；
# 中文备注在链接里是 @uri 编码形式，两种都认。
_sb_is_variant_link() {
    local line="$1" frag ps rest json
    case "$line" in
        vmess://*)
            rest="${line#vmess://}"
            rest="${rest%%#*}"
            json=$(printf '%s' "$rest" | base64 -d 2>/dev/null)
            [ -n "$json" ] || return 1
            ps=$(printf '%s' "$json" | jq -r '.ps // empty' 2>/dev/null)
            case "$ps" in
                *_cdn|*Tunnel-*|*临时隧道*) return 0 ;;
            esac
            return 1
            ;;
    esac
    case "$line" in
        *'#'*) frag="${line##*#}" ;;
        *) return 1 ;;
    esac
    case "$frag" in
        *_cdn|*Tunnel-*|*临时隧道*|*%E4%B8%B4%E6%97%B6%E9%9A%A7%E9%81%93*) return 0 ;;
    esac
    return 1
}

update_url_file_port() {
    local url_file="$1" old_port="$2" new_port="$3"
    local tmp
    [ -f "$url_file" ] || return 1
    tmp=$(mktemp /tmp/sb-port.XXXXXX) || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        # P1-7：CDN / argo / QT 变体行的 host 端口恒为 443，跳过不改
        if _sb_is_variant_link "$line"; then
            printf '%s\n' "$line" >> "$tmp"
            continue
        fi
        case "$line" in
            vmess://*)
                local rest="${line#vmess://}" frag="" json new_json cur_port
                case "$rest" in
                    *'#'*) frag="#${rest##*#}"; rest="${rest%%#*}" ;;
                esac
                json=$(printf '%s' "$rest" | base64 -d 2>/dev/null)
                if [ -n "$json" ]; then
                    cur_port=$(printf '%s' "$json" | jq -r '.port // empty' 2>/dev/null)
                    # 只改直连行：当前 port 等于旧端口才换
                    if [ "$cur_port" = "$old_port" ]; then
                        new_json=$(printf '%s' "$json" | jq --argjson p "$new_port" '.port = ($p | tostring)' 2>/dev/null)
                        if [ -n "$new_json" ]; then
                            printf 'vmess://%s%s\n' "$(printf '%s' "$new_json" | base64 -w0)" "$frag" >> "$tmp"
                            continue
                        fi
                    fi
                fi
                printf '%s\n' "$line" >> "$tmp"
                ;;
            *)
                printf '%s\n' "$line" | sed -E "s#(:)${old_port}([/?#]|\$)#\1${new_port}\2#g; s#mport=${old_port},#mport=${new_port},#g" >> "$tmp"
                ;;
        esac
    done < "$url_file"
    mv -f "$tmp" "$url_file"
}
update_sub_file() {
    local url_file
    local tmp_file
    URL_DIR="${URL_DIR:-${work_dir}/url}"
    SUB_FILE="${SUB_FILE:-${work_dir}/sub.txt}"
    tmp_file=$(mktemp /tmp/sing-box-sub.XXXXXX) || return 1
    mkdir -p "$URL_DIR"
    : > "$tmp_file"
    shopt -s nullglob
    for url_file in "$URL_DIR"/*.txt; do
        [ -f "$url_file" ] || continue
        cat "$url_file" >> "$tmp_file"
        echo >> "$tmp_file"
    done
    shopt -u nullglob
    base64 -w0 "$tmp_file" > "${SUB_FILE}.tmp" 2>/dev/null && mv -f "${SUB_FILE}.tmp" "$SUB_FILE"
    rm -f "$tmp_file"
}
add_v2ray_api_user() {
    local username="$1"
    local config="/etc/sing-box/conf/config.json"
    local tmp="${config}.tmp"
    jq --arg username "$username" '.experimental.v2ray_api.stats.users += [$username] | .experimental.v2ray_api.stats.users |= unique' "$config" > "$tmp" && mv -f "$tmp" "$config"
}
delete_v2ray_api_user() {
    local username="$1"
    local config="/etc/sing-box/conf/config.json"
    local tmp="${config}.tmp"
    [ -n "$username" ] || return 0
    [ -f "$config" ] || return 0
    # P2-17：stats.users 为 null 时无事可做，返回成功；真正的 jq 失败仍返回非零。
    jq --arg username "$username" '.experimental.v2ray_api.stats.users |= (. // [] | map(select(. != $username)))' "$config" > "$tmp" || {
        rm -f "$tmp"
        return 1
    }
    mv -f "$tmp" "$config"
}
# VLESS 加密客户端串：conf/<type>-<n>.enc（单行，mlkem768x25519plus.<mode>.<1rtt|0rtt>.<公钥>），
# 由开启加密的一方（面板/脚本）写入；入站无 decryption 时一律 none，绝不输出 decryption。
vless_client_enc() {
    local config_file="$1" dec enc_file base url_file cand line
    dec=$(jq -r '.inbounds[0].decryption // empty' "$config_file" 2>/dev/null)
    [ -z "$dec" ] && { echo none; return 0; }
    enc_file="${config_file%.json}.enc"
    _vless_enc_ok() {
        local v="$1" sec
        [[ "$v" == mlkem768x25519plus.* ]] || return 1
        [ "$v" = "$dec" ] && return 1
        sec=$(printf '%s' "$v" | cut -d. -f3)
        [[ "$sec" == 1rtt || "$sec" == 0rtt ]]
    }
    if [ -s "$enc_file" ]; then
        cand=$(head -n1 "$enc_file" | tr -d '[:space:]')
        _vless_enc_ok "$cand" && { echo "$cand"; return 0; }
    fi
    base=$(basename "$config_file" .json)
    url_file="${URL_DIR:-${work_dir}/url}/${base}.txt"
    if [ -f "$url_file" ]; then
        while IFS= read -r line; do
            [[ "$line" == vless://* ]] || continue
            cand=$(printf '%s' "$line" | sed -n 's/.*[?&]encryption=\([^&#]*\).*/\1/p')
            if _vless_enc_ok "$cand"; then
                printf '%s\n' "$cand" > "$enc_file" 2>/dev/null
                echo "$cand"
                return 0
            fi
        done < "$url_file"
    fi
    yellow "警告：$(basename "$config_file") 已开 VLESS 加密但缺少客户端密钥（${base}.enc），链接用 encryption=none" >&2
    echo none
}
enable_ws_cdn() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local uuid=""
    local password=""
    local enc="none"
    local ws_path=""
    local origin_port=""
    local domain=""
    local zone_id=""
    local cf_ssl_mode="flexible"
    local cdn_url=""
    local node_remark_cdn=""
    local node_remark_enc=""
    local url_file=""
    if [ ! -f "$config_file" ]; then
        red "入站配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
	generate_vars
    if ! server_ip=$(get_realip); then
    red "无法获取服务器公网 IP，请检查网络后重试"
    sleep 2
    return 1
    fi
    uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$config_file" 2>/dev/null)
    password=$(jq -r '.inbounds[0].users[0].password // empty' "$config_file" 2>/dev/null)
    ws_path=$(jq -r '.inbounds[0].transport.path // empty' "$config_file" 2>/dev/null)
    origin_port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
    enc=$(vless_client_enc "$config_file")
    case "$inbound_type" in
        vless-ws|vmess-ws|vless-xhttp|xhttp-udp-tls)
            if [ -z "$uuid" ]; then
                red "无法读取 UUID"
                sleep 1
                return 1
            fi
            ;;
    esac
    if [ -z "$ws_path" ]; then
        red "无法读取 WebSocket Path"
        sleep 1
        return 1
    fi
    if [ -z "$origin_port" ]; then
        red "无法读取入站端口"
        sleep 1
        return 1
    fi
    if [[ -z "${CF_TOKEN:-}" && ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) ]]; then
    skyblue "请选择 Cloudflare 验证方式："
    green " 1) Cloudflare API Token"
    green " 2) Cloudflare Global API Key"
    local cf_auth_type
    reading "请输入选择 [1-2]（默认 1）: " cf_auth_type
    [[ -z "$cf_auth_type" ]] && cf_auth_type=1
    case "$cf_auth_type" in
        1)
            cf_auth_token || return 1
            ;;
        2)
            cf_auth_global || return 1
            ;;
        *)
            red "无效选择！"
            return 1
            ;;
    esac
fi
if [[ -z "${CF_TOKEN:-}" && ( -z "${CF_EMAIL:-}" || -z "${CF_KEY:-}" ) ]]; then
    yellow "未获得有效的 Cloudflare API 凭据"
    return 1
fi
cf_select_zone || return 1
reading "请输入域名前缀（留空使用 ${zone_domain}）: " prefix
prefix=$(echo "$prefix" | tr -d '[:space:]')
prefix="${prefix#.}"
prefix="${prefix%.}"
if [[ -n "$prefix" && ! "$prefix" =~ ^[a-zA-Z0-9.-]+$ ]]; then
    red "域名前缀格式无效！"
    return 1
fi
if [[ -n "$prefix" ]]; then
    domain="${prefix}.${zone_domain}"
else
    domain="$zone_domain"
fi
if [ -z "$domain" ] || [ -z "$selected_zone_id" ]; then
    red "未获取到 Cloudflare 域名或 Zone ID"
    sleep 1
    return 1
fi
zone_id="$selected_zone_id"
green "Cloudflare 域名：$domain"
green "Cloudflare Zone：$zone_id"
local cdn_ok=1
if cf_upsert_dns "$zone_id" "$domain" "$server_ip"; then
    green "Cloudflare DNS 配置成功"
else
    yellow "警告：Cloudflare DNS 配置失败"
    cdn_ok=0
fi
if jq -e '.inbounds[0].tls.enabled == true' "$config_file" >/dev/null 2>&1; then
    cf_ssl_mode="full"
else
    cf_ssl_mode="flexible"
fi
if cf_set_ssl "$zone_id" "$cf_ssl_mode"; then
    green "Cloudflare SSL 模式已设置为：$cf_ssl_mode"
else
    yellow "警告：Cloudflare SSL 模式设置失败"
    cdn_ok=0
fi
if set_domain_origin_port "$zone_id" "$domain" "$origin_port"; then
    green "Cloudflare CDN 回源规则配置成功"
    green "回源端口：$origin_port"
else
    yellow "警告：Cloudflare CDN 回源规则配置失败"
    cdn_ok=0
fi
    node_remark_cdn="${isp}_${inbound_type}_cdn"
    node_remark_enc=$(printf '%s' "$node_remark_cdn" | jq -sRr @uri)
    case "$inbound_type" in
        vless-ws)
            cdn_url="vless://${uuid}@${CFIP}:443?ed=2048&eh=Sec-WebSocket-Protocol&encryption=${enc}&security=tls&sni=${domain}&type=ws&host=${domain}&path=${ws_path}?ed=2048#${node_remark_enc}"
            ;;
        vmess-ws)
            local vmess_json=""
            vmess_json="{ \"v\": \"2\", \"ps\": \"${node_remark_cdn}\", \"add\": \"${CFIP}\", \"port\": \"443\", \"id\": \"${uuid}\", \"aid\": \"0\", \"encryption\": \"auto\", \"net\": \"ws\", \"type\": \"auto\", \"host\": \"${domain}\", \"path\": \"${ws_path}?ed=2048\", \"tls\": \"tls\", \"sni\": \"${domain}\", \"alpn\": \"\", \"fp\": \"firefox\", \"allowInsecure\": false }"
            cdn_url="vmess://$(printf '%s' "$vmess_json" | base64 -w0)"
            ;;
		vless-xhttp|xhttp-udp-tls)
            cdn_url="vless://${uuid}@${CFIP}:443?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&host=${domain}&path=${ws_path}#${node_remark_enc}"
            ;;
        *)
            red "当前入站类型不支持 CDN：$inbound_type"
            return 1
            ;;
    esac
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    mkdir -p "$URL_DIR"
    if [ -f "$url_file" ]; then
        sed -i "/#${node_remark_enc}$/d" "$url_file"
    fi
    echo "$cdn_url" >> "$url_file"
    # P2-13c：把 CDN 域名记到入站配置旁的 .cdn 记录文件，供删除时按配置查找，
    # 不再只靠链接备注匹配（备注改了也能找到；删入站时随配置文件一起删）。
    printf '%s\n' "$domain" > "$(dirname "$config_file")/${inbound_type}-${inbound_number}.cdn"
    update_sub_file
    if [ "$cdn_ok" -eq 0 ]; then
        red "CDN 配置未完成：DNS、SSL 或回源规则有步骤失败，订阅链接已更新但 CDN 可能不可用"
        return 1
    fi
    green "============================================"
    green "CDN 配置完成"
    green "域名：${domain}"
    green "Cloudflare IP：${CFIP}"
    green "回源端口：${origin_port}"
    green "SSL 模式：${cf_ssl_mode}"
    green "CDN 节点链接："
	echo
    red "$cdn_url"
    echo
    green "============================================"
    read -rp "按回车返回..." _
}
enable_ws_argo() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local uuid password ws_path origin_port domain
    local enc="none"
    local node_remark node_remark_enc
    local argo_url url_file
	generate_vars
    uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$config_file" 2>/dev/null)
    password=$(jq -r '.inbounds[0].users[0].password // empty' "$config_file" 2>/dev/null)
    ws_path=$(jq -r '.inbounds[0].transport.path // empty' "$config_file" 2>/dev/null)
    origin_port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
    enc=$(vless_client_enc "$config_file")
    if [ -z "$origin_port" ] || [ "$origin_port" = "null" ]; then
        red "未获取到入站端口！"
        read -rp "按回车返回..." _
        return 1
    fi
    if [ -z "$ws_path" ] || [ "$ws_path" = "null" ]; then
        ws_path="/"
    fi
    [[ "$ws_path" != /* ]] && ws_path="/$ws_path"
    # P1-17：先校验 UUID 非空再建 Tunnel 路由（与 enable_ws_cdn 的顺序一致），
    # 校验失败直接返回，不留下孤儿隧道路由；不支持的类型也在建路由前拒绝。
    case "$inbound_type" in
        vless-ws|vmess-ws|vless-xhttp|xhttp-udp-tls)
            if [ -z "$uuid" ]; then
                red "未获取到 UUID！"
                read -rp "按回车返回..." _
                return 1
            fi
            ;;
        *)
            red "当前入站类型不支持 Tunnel：${inbound_type}"
            read -rp "按回车返回..." _
            return 1
            ;;
    esac
    skyblue "正在添加 Cloudflare Tunnel..."
    green "当前入站：${inbound_type}-${inbound_number}"
    green "本地端口：${origin_port}"
    green "WS Path：${ws_path}"
    echo
    # 入站自带 TLS（如 xhttp-udp-tls）时隧道用 https 回源并跳过证书校验
    local tunnel_scheme="http"
    jq -e '.inbounds[0].tls.enabled == true' "$config_file" >/dev/null 2>&1 && tunnel_scheme="https"
    if ! CF_TUNNEL_ORIGIN_SCHEME="$tunnel_scheme" cf_add_tunnel_route "$origin_port" "$ws_path"; then
        red "Cloudflare Tunnel 路由添加失败！"
        read -rp "按回车返回..." _
        return 1
    fi
    domain="${ArgoDomain:-}"
    if [ -z "$domain" ]; then
        red "未获取到 Tunnel 域名！"
        read -rp "按回车返回..." _
        return 1
    fi
    case "$inbound_type" in
        vless-ws)
            node_remark="${isp}Tunnel-vless-ws"
            node_remark_enc=$(echo -n "$node_remark" | jq -sRr @uri)
            argo_url="vless://${uuid}@${CFIP}:443?ed=2048&eh=Sec-WebSocket-Protocol&encryption=${enc}&security=tls&sni=${domain}&type=ws&host=${domain}&path=${ws_path}?ed=2048#${node_remark_enc}"
            ;;
        vmess-ws)
            node_remark="${isp}Tunnel-vmess-ws"
            VMESS="{ \"v\": \"2\", \"ps\": \"${node_remark}\", \"add\": \"${CFIP}\", \"port\": \"443\", \"id\": \"${uuid}\", \"aid\": \"0\", \"encryption\": \"auto\", \"net\": \"ws\", \"type\": \"auto\", \"host\": \"${domain}\", \"path\": \"${ws_path}?ed=2048\", \"tls\": \"tls\", \"sni\": \"${domain}\", \"alpn\": \"\", \"fp\": \"firefox\", \"allowInsecure\": false }"
            argo_url="vmess://$(echo -n "$VMESS" | base64 -w0)"
            ;;
	  vless-xhttp|xhttp-udp-tls)
            node_remark="${isp}Tunnel-vless-xhttp"
            node_remark_enc=$(echo -n "$node_remark" | jq -sRr @uri)
            argo_url="vless://${uuid}@${CFIP}:443?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&alpn=h3&host=${domain}&path=${ws_path}#${node_remark_enc}"
            ;;
        *)
            red "当前入站类型不支持 Tunnel：${inbound_type}"
            read -rp "按回车返回..." _
            return 1
            ;;
    esac
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    mkdir -p "$URL_DIR"
    if [ -f "$url_file" ]; then
        sed -i '/Tunnel-vless-ws\|Tunnel-vmess-ws\|Tunnel-vless-xhttp/d' "$url_file"
    fi
    echo "$argo_url" >> "$url_file"
    update_sub_file
	svc_reload_singbox
    green "============================================"
    green "Cloudflare Tunnel 添加成功！"
    green "入站：${inbound_type}-${inbound_number}"
    green "域名：${domain}"
    green "路径：${ws_path}"
    green "本地端口：127.0.0.1:${origin_port}"
    echo
    green "Tunnel 节点链接："
    echo "$argo_url"
    green "============================================"
    read -rp "按回车返回..." _
}
# ══════════════ Cloudflare 官方临时隧道 (trycloudflare) ══════════════
# 节点地址使用与 CDN 节点相同的优选域名 ${CFIP}:443
QT_DIR="${work_dir}/quick"
QT_BIN="${work_dir}/cloudflared"
QT_WATCHDOG="${QT_DIR}/watchdog.sh"
qt_install_cloudflared() {
    if [ -x "$QT_BIN" ] && "$QT_BIN" --version >/dev/null 2>&1; then
        return 0
    fi
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armv7) arch="arm" ;;
        i386|i686) arch="386" ;;
        *) red "不支持的架构: $(uname -m)"; return 1 ;;
    esac
    yellow "正在下载 Cloudflare 官方 cloudflared (${arch})..."
    if ! curl -fSL --connect-timeout 10 --max-time 180 -o "${QT_BIN}.tmp" \
        "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"; then
        rm -f "${QT_BIN}.tmp"
        red "cloudflared 下载失败"
        return 1
    fi
    chmod +x "${QT_BIN}.tmp" && mv -f "${QT_BIN}.tmp" "$QT_BIN"
    "$QT_BIN" --version >/dev/null 2>&1 || { red "cloudflared 无法运行"; return 1; }
    green "cloudflared 安装完成: $("$QT_BIN" --version 2>/dev/null | head -n1)"
}
qt_name() { echo "cf-quick-${1}-${2}"; }   # $1 inbound_type  $2 inbound_number
qt_exists() { [ -f "/etc/systemd/system/$(qt_name "$1" "$2").service" ]; }
# 是否为"添加临时隧道"(添加入站 15)创建的专用入站：有标记文件，或仅监听本机且带隧道服务
qt_is_dedicated() {
    local inbound_type="$1" inbound_number="$2" cfg
    [ -f "${QT_DIR}/${inbound_type}-${inbound_number}.dedicated" ] && return 0
    cfg="${CONF_DIR:-${work_dir}/conf}/${inbound_type}-${inbound_number}.json"
    qt_exists "$inbound_type" "$inbound_number" &&
        [ "$(jq -r '.inbounds[0].listen // empty' "$cfg" 2>/dev/null)" = "127.0.0.1" ]
}
qt_status_text() {
    if systemctl is-active --quiet "$(qt_name "$1" "$2")" 2>/dev/null; then
        echo "🟢 运行中"
    else
        echo "⚪ 已停止"
    fi
}
qt_get_domain() {
    local log="${QT_DIR}/$(qt_name "$1" "$2").log"
    [ -f "$log" ] || return 1
    grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$log" | tail -n1 | sed 's#https://##'
}
# 从链接文件中删除临时隧道链接（按备注识别：含「临时隧道」或旧版 QuickTunnel-）
qt_strip_url() {
    local url_file="$1"
    [ -f "$url_file" ] || return 0
    python3 - "$url_file" <<'PY'
import base64, json, sys, urllib.parse
p = sys.argv[1]
def is_qt(line):
    line = line.strip()
    if line.startswith("vmess://"):
        b = line[8:].split("#", 1)[0]
        try:
            ps = json.loads(base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8")).get("ps", "")
        except Exception:
            return False
    else:
        ps = urllib.parse.unquote(line.split("#", 1)[1]) if "#" in line else ""
    return "临时隧道" in ps or "QuickTunnel-" in ps
with open(p, encoding="utf-8", errors="ignore") as f:
    lines = [l.rstrip("\n") for l in f]
with open(p, "w", encoding="utf-8") as f:
    for l in lines:
        if l.strip() and not is_qt(l):
            f.write(l + "\n")
PY
}
# 按当前临时域名重写节点链接（隧道每次启动都会由 systemd ExecStartPost 自动调用）
qt_refresh_url() {
    local config_file="$1" inbound_type="$2" inbound_number="$3"
    local domain="" i uuid password ws_path node_remark node_remark_enc qt_url url_file
    local enc="none"
    for i in $(seq 1 40); do
        domain=$(qt_get_domain "$inbound_type" "$inbound_number")
        [ -n "$domain" ] && break
        sleep 1
    done
    [ -z "$domain" ] && { red "40 秒内未获取到临时隧道域名"; return 1; }
    [ -z "${isp:-}" ] && isp="🌐"
    uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$config_file" 2>/dev/null)
    password=$(jq -r '.inbounds[0].users[0].password // empty' "$config_file" 2>/dev/null)
    ws_path=$(jq -r '.inbounds[0].transport.path // empty' "$config_file" 2>/dev/null)
    { [ -z "$ws_path" ] || [ "$ws_path" = "null" ]; } && ws_path="/"
    [[ "$ws_path" != /* ]] && ws_path="/$ws_path"
    enc=$(vless_client_enc "$config_file")
    # P1-5：先校验凭证再拼链接。vless-ws/vmess-ws/vless-xhttp/xhttp-udp-tls 的凭证都是
    # users[0].uuid（vmess 同样用 uuid 作 id；password 只属于 trojan/shadowsocks/tuic）；
    # UUID 为空说明配置损坏或字段缺失，直接失败，不生成 vless://@… 坏链接、不写订阅。
    if [ -z "$uuid" ]; then
        red "未获取到 UUID，入站配置损坏或字段缺失，不生成临时隧道链接"
        return 1
    fi
    if qt_is_dedicated "$inbound_type" "$inbound_number"; then
        node_remark="${isp}临时隧道"
    else
        node_remark="${isp}临时隧道-${inbound_type}-${inbound_number}"
    fi
    node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
    case "$inbound_type" in
        vless-ws)
            qt_url="vless://${uuid}@${CFIP}:443?ed=2048&eh=Sec-WebSocket-Protocol&encryption=${enc}&security=tls&sni=${domain}&type=ws&host=${domain}&path=${ws_path}?ed=2048#${node_remark_enc}" ;;
        vmess-ws)
            local vm="{ \"v\": \"2\", \"ps\": \"${node_remark}\", \"add\": \"${CFIP}\", \"port\": \"443\", \"id\": \"${uuid}\", \"aid\": \"0\", \"encryption\": \"auto\", \"net\": \"ws\", \"type\": \"auto\", \"host\": \"${domain}\", \"path\": \"${ws_path}?ed=2048\", \"tls\": \"tls\", \"sni\": \"${domain}\", \"alpn\": \"\", \"fp\": \"firefox\", \"allowInsecure\": false }"
            qt_url="vmess://$(printf '%s' "$vm" | base64 -w0)" ;;
        vless-xhttp)
            qt_url="vless://${uuid}@${CFIP}:443?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&host=${domain}&path=${ws_path}#${node_remark_enc}" ;;
        xhttp-udp-tls)
            # 与 Argo 分支同格式：xhttp-udp-tls 入站 TLS 要求 alpn h3；隧道回源走 https（qt_write_unit 已处理）。
            # 注意：trycloudflare 会缓冲 HTTP 流式响应，XHTTP 下行可能收不到数据——与已有的 vless-xhttp 分支同限。
            qt_url="vless://${uuid}@${CFIP}:443?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&alpn=h3&host=${domain}&path=${ws_path}#${node_remark_enc}" ;;
        *) red "不支持的入站类型: ${inbound_type}"; return 1 ;;
    esac
    URL_DIR="${URL_DIR:-${work_dir}/url}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    mkdir -p "$URL_DIR"
    qt_strip_url "$url_file"
    echo "$qt_url" >> "$url_file"
    update_sub_file
    declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
    QT_LAST_URL="$qt_url"
}
# ── 守护程序：每 2 分钟检查一次，进程挂了 / 域名失效就自动重启隧道（重启后链接自动更新）──
qt_install_watchdog() {
    mkdir -p "$QT_DIR"
    cat > "$QT_WATCHDOG" <<'WD'
#!/bin/bash
# CF 临时隧道守护：只检查"已启用"的隧道，手动停止的不会被拉起
QT_DIR="/etc/sing-box/quick"
for unit in /etc/systemd/system/cf-quick-*.service; do
    [ -f "$unit" ] || continue
    name=$(basename "$unit" .service)
    [ "$name" = "cf-quick-watchdog" ] && continue
    systemctl is-enabled --quiet "$name" 2>/dev/null || continue
    fail_file="${QT_DIR}/${name}.fail"
    if ! systemctl is-active --quiet "$name"; then
        echo "$(date '+%F %T') ${name} 未运行，重启" >> "${QT_DIR}/watchdog.log"
        systemctl restart --no-block "$name"; rm -f "$fail_file"; continue
    fi
    domain=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "${QT_DIR}/${name}.log" 2>/dev/null | tail -n1 | sed 's#https://##')
    if [ -z "$domain" ]; then
        since=$(systemctl show -p ActiveEnterTimestamp --value "$name")
        start_ts=$(date -d "$since" +%s 2>/dev/null || echo 0)
        if [ $(( $(date +%s) - start_ts )) -gt 90 ]; then
            echo "$(date '+%F %T') ${name} 无域名，重启" >> "${QT_DIR}/watchdog.log"
            systemctl restart --no-block "$name"; rm -f "$fail_file"
        fi
        continue
    fi
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "https://${domain}/" 2>/dev/null)
    case "$code" in
        000|502|530|1033)
            n=$(( $(cat "$fail_file" 2>/dev/null || echo 0) + 1 ))
            echo "$n" > "$fail_file"
            if [ "$n" -ge 2 ]; then
                echo "$(date '+%F %T') ${name} 域名 ${domain} 失效(${code})，重启" >> "${QT_DIR}/watchdog.log"
                systemctl restart --no-block "$name"; rm -f "$fail_file"
            fi ;;
        *) rm -f "$fail_file" ;;
    esac
done
# 日志只保留最后 200 行
[ -f "${QT_DIR}/watchdog.log" ] && tail -n 200 "${QT_DIR}/watchdog.log" > "${QT_DIR}/watchdog.log.tmp" && mv -f "${QT_DIR}/watchdog.log.tmp" "${QT_DIR}/watchdog.log"
WD
    sed -i "s#^QT_DIR=.*#QT_DIR=\"${QT_DIR}\"#" "$QT_WATCHDOG"
    chmod +x "$QT_WATCHDOG"
    cat > /etc/systemd/system/cf-quick-watchdog.service <<UNIT
[Unit]
Description=Cloudflare Quick Tunnel Watchdog

[Service]
Type=oneshot
ExecStart=${QT_WATCHDOG}
UNIT
    cat > /etc/systemd/system/cf-quick-watchdog.timer <<UNIT
[Unit]
Description=Cloudflare Quick Tunnel Watchdog Timer

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
}
# 有启用中的隧道才开守护定时器，全部停止时自动关闭，不占资源
qt_sync_watchdog() {
    local unit any=0
    for unit in /etc/systemd/system/cf-quick-*-[0-9]*.service; do
        [ -f "$unit" ] || continue
        systemctl is-enabled --quiet "$(basename "$unit" .service)" 2>/dev/null && { any=1; break; }
    done
    if [ "$any" = "1" ]; then
        [ -f /etc/systemd/system/cf-quick-watchdog.timer ] || qt_install_watchdog
        systemctl enable --now cf-quick-watchdog.timer >/dev/null 2>&1
    else
        systemctl disable --now cf-quick-watchdog.timer >/dev/null 2>&1
    fi
}
qt_write_unit() {
    local config_file="$1" inbound_type="$2" inbound_number="$3"
    local name port scheme extra=""
    port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
    [ -z "$port" ] && { red "未获取到入站端口！"; return 1; }
    if [ "$(jq -r '.inbounds[0].tls.enabled // false' "$config_file" 2>/dev/null)" = "true" ]; then
        scheme="https"; extra="--no-tls-verify"
    else
        scheme="http"
    fi
    mkdir -p "$QT_DIR"
    name=$(qt_name "$inbound_type" "$inbound_number")
    cat > "/etc/systemd/system/${name}.service" <<UNIT
[Unit]
Description=Cloudflare Quick Tunnel for ${inbound_type}-${inbound_number}
After=network-online.target sing-box.service
Wants=network-online.target

[Service]
Type=simple
Environment=HOME=${QT_DIR}
ExecStartPre=/bin/sh -c ': > ${QT_DIR}/${name}.log'
ExecStart=${QT_BIN} tunnel --no-autoupdate --edge-ip-version auto --protocol http2 --logfile ${QT_DIR}/${name}.log --url ${scheme}://localhost:${port} ${extra}
ExecStartPost=-/bin/bash -c 'SB_LOAD_ONLY=1 . ${work_dir}/sb.sh >/dev/null 2>&1; qt_refresh_url "${config_file}" "${inbound_type}" "${inbound_number}" >/dev/null 2>&1'
TimeoutStartSec=90
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
}
# 启动（或重启 = 重置隧道域名），并设为开机自启
qt_start() {
    local config_file="$1" inbound_type="$2" inbound_number="$3" name
    command_exists systemctl || { red "临时隧道目前只支持 systemd 系统"; return 1; }
    qt_install_cloudflared || return 1
    qt_write_unit "$config_file" "$inbound_type" "$inbound_number" || return 1
    name=$(qt_name "$inbound_type" "$inbound_number")
    systemctl enable "$name" >/dev/null 2>&1
    yellow "正在启动临时隧道，等待 Cloudflare 分配域名..."
    systemctl restart "$name"
    qt_sync_watchdog
    generate_vars
    if qt_refresh_url "$config_file" "$inbound_type" "$inbound_number"; then
        green "============================================"
        green "临时隧道运行中（守护已开启）"
        green "域名：$(qt_get_domain "$inbound_type" "$inbound_number")"
        green "优选地址：${CFIP}:443"
        yellow "服务器或隧道重启后域名会变，节点链接和订阅会自动更新"
        echo
        green "临时隧道节点链接："
        echo "$QT_LAST_URL"
        green "============================================"
    else
        red "临时隧道启动失败，日志：${QT_DIR}/${name}.log"
        tail -n 20 "${QT_DIR}/${name}.log" 2>/dev/null
        return 1
    fi
}
# 停止：进程退出、取消开机自启、守护不再拉起，节点链接从订阅移除
qt_stop() {
    local config_file="$1" inbound_type="$2" inbound_number="$3" name
    name=$(qt_name "$inbound_type" "$inbound_number")
    systemctl disable --now "$name" >/dev/null 2>&1
    rm -f "${QT_DIR}/${name}.fail"
    URL_DIR="${URL_DIR:-${work_dir}/url}"
    qt_strip_url "$URL_DIR/${inbound_type}-${inbound_number}.txt"
    update_sub_file
    declare -F refresh_user_subscriptions >/dev/null && refresh_user_subscriptions >/dev/null 2>&1
    qt_sync_watchdog
    green "临时隧道已停止，cloudflared 进程已退出，不再占用内存"
}
# 彻底删除隧道服务（删除入站 / 卸载时调用）
qt_remove() {
    local config_file="$1" inbound_type="$2" inbound_number="$3" name
    name=$(qt_name "$inbound_type" "$inbound_number")
    qt_stop "$config_file" "$inbound_type" "$inbound_number" >/dev/null 2>&1
    rm -f "/etc/systemd/system/${name}.service" "${QT_DIR}/${name}.log" "${QT_DIR}/${name}.fail" "${QT_DIR}/${inbound_type}-${inbound_number}.dedicated"
    systemctl daemon-reload
}
# 删除 QT 入站时清理各用户订阅目录下的 -qtpending 暂存文件（P2-13b）：
# 暂存行是隧道停止时 refresh 为“隧道恢复后放回”留的；入站删了就不会再恢复，
# 不清掉的话，之后新建 QT 入站会在 refresh 时按备注把旧行复活。
# 只清属于被删入站的行：带编号的非专用行按“临时隧道-<类型>-<编号>”认；
# 不带编号的专用行（备注就是“<isp>临时隧道”）只有被删的是专用入站时才清，
# 其他入站的暂存行必须留着（隧道停止时还要靠它恢复）。
clear_qtpending_files() {
    local inbound_type="$1" inbound_number="$2" is_dedicated="${3:-0}"
    local _url_dir="${URL_DIR:-${work_dir}/url}"
    [ -d "$_url_dir" ] || return 0
    python3 - "$_url_dir" "$inbound_type" "$inbound_number" "$is_dedicated" <<'PY'
import base64, json, os, re, sys, urllib.parse
url_dir, itype, inum, is_ded = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
def remark(line):
    line = line.strip()
    if line.startswith("vmess://"):
        b = line[8:].split("#", 1)[0]
        try:
            return json.loads(base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8")).get("ps", "")
        except Exception:
            return ""
    return urllib.parse.unquote(line.split("#", 1)[1]) if "#" in line else ""
def belongs_to_deleted(ps):
    if "临时隧道" not in ps and "QuickTunnel-" not in ps:
        return False
    m = re.search(r"临时隧道-(.+)-(\d+)\s*$", ps) or re.search(r"QuickTunnel-(.+)-(\d+)\s*$", ps)
    if m:
        return m.group(1) == itype and m.group(2) == inum
    return is_ded
for name in sorted(os.listdir(url_dir)):
    ud = os.path.join(url_dir, name)
    if not os.path.isdir(ud):
        continue
    for fn in sorted(os.listdir(ud)):
        if not fn.endswith("-qtpending"):
            continue
        p = os.path.join(ud, fn)
        with open(p, encoding="utf-8", errors="ignore") as f:
            lines = [ln.rstrip("\n") for ln in f]
        kept = [ln for ln in lines if ln.strip() and not belongs_to_deleted(remark(ln))]
        if kept:
            with open(p, "w", encoding="utf-8") as f:
                for ln in kept:
                    f.write(ln + "\n")
        else:
            os.remove(p)
PY
}
# 重置 UUID 和 WS 路径
qt_reset_credentials() {
    local config_file="$1" inbound_type="$2" inbound_number="$3" new_uuid new_path name
    new_uuid=$(cat /proc/sys/kernel/random/uuid)
    if [ "$inbound_type" = "vless-xhttp" ]; then new_path="/$(openssl rand -hex 6)-xhttp"; else new_path="/$(openssl rand -hex 6)-ws"; fi
    jq --arg u "$new_uuid" --arg p "$new_path" \
        '.inbounds[0].users[0].uuid = $u | .inbounds[0].transport.path = $p' \
        "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file" || {
        red "重置失败"; rm -f "${config_file}.tmp"; return 1; }
    svc_reload_singbox 2>/dev/null || svc_restart_singbox
    green "新 UUID：${new_uuid}"
    green "新路径：${new_path}"
    name=$(qt_name "$inbound_type" "$inbound_number")
    if systemctl is-active --quiet "$name"; then
        generate_vars
        qt_refresh_url "$config_file" "$inbound_type" "$inbound_number" && {
            green "节点链接已更新："; echo "$QT_LAST_URL"; }
    else
        yellow "隧道未运行，启动后自动生成新链接"
    fi
}
qt_menu() {
    local config_file="$1" engine="$2" inbound_type="$3" inbound_number="$4"
    local name state domain c uuid path
    name=$(qt_name "$inbound_type" "$inbound_number")
    while true; do
        clear
        green "========== CF 官方临时隧道 =========="
        echo
        if systemctl is-active --quiet "$name" 2>/dev/null; then
            state="🟢 运行中"; domain=$(qt_get_domain "$inbound_type" "$inbound_number")
        else
            state="⚪ 已停止"; domain="-"
        fi
        uuid=$(jq -r '.inbounds[0].users[0].uuid // .inbounds[0].users[0].password // "-"' "$config_file" 2>/dev/null)
        path=$(jq -r '.inbounds[0].transport.path // "-"' "$config_file" 2>/dev/null)
        green "入站：${inbound_type}-${inbound_number}"
        green "端口：$(jq -r '.inbounds[0].listen_port' "$config_file" 2>/dev/null)"
        green "状态：${state}"
        green "隧道域名：${domain:--}"
        green "优选地址：${CFIP}:443"
        green "UUID：${uuid}"
        green "路径：${path}"
        if systemctl is-active --quiet cf-quick-watchdog.timer 2>/dev/null; then
            green "守护：🟢 已开启（每 2 分钟检查）"
        else
            yellow "守护：⚪ 未开启"
        fi
        echo
        green "1. 启动隧道"
        green "2. 停止隧道（进程退出，不占内存）"
        green "3. 重置隧道域名"
        green "4. 重置 UUID 和路径"
        green "5. 查看节点链接"
        green "6. 查看隧道日志"
        green "7. 查看守护日志"
        green "0. 返回"
        echo
        read -rp "请选择: " c
        case "$c" in
            1|3) qt_start "$config_file" "$inbound_type" "$inbound_number" ;;
            2) qt_stop "$config_file" "$inbound_type" "$inbound_number" ;;
            4) qt_reset_credentials "$config_file" "$inbound_type" "$inbound_number" ;;
            5) grep -h . "${URL_DIR:-${work_dir}/url}/${inbound_type}-${inbound_number}.txt" 2>/dev/null || yellow "暂无链接（隧道未运行）" ;;
            6) tail -n 40 "${QT_DIR}/${name}.log" 2>/dev/null || yellow "暂无日志" ;;
            7) tail -n 40 "${QT_DIR}/watchdog.log" 2>/dev/null || yellow "暂无守护日志" ;;
            0) return ;;
            *) red "无效选项"; sleep 1; continue ;;
        esac
        read -rp "按回车返回..." _
    done
}
# 临时隧道专用入站：VMess WS / VLESS WS 互相切换（旧的 XHTTP 可切回 WS）
# 保留端口、UUID、路径和入站里所有用户（名字不变，流量统计/限额/限速不受影响），
# 已添加的用户订阅里的临时隧道节点按备注自动换成新协议。
qt_switch_protocol() {
    local config_file="$1" inbound_type="$2" inbound_number="$3"
    local new_type new_proto new_number new_config was_active=0 old_name tmp
    local opts=() t i sel
    case "$inbound_type" in
        vmess-ws|vless-ws|vless-xhttp) ;;
        *) red "只有 VMess WS / VLESS WS / VLESS XHTTP 临时隧道可以切换"; return 1 ;;
    esac
    qt_is_dedicated "$inbound_type" "$inbound_number" || { red "不是临时隧道专用入站"; return 1; }
    echo
    green "当前协议：${inbound_type}"
    i=0
    # CF 临时隧道(trycloudflare)会缓冲 HTTP 流式响应，XHTTP 下行收不到数据，只能用 WebSocket；
    # 之前切成 XHTTP 的可以切回 WS
    for t in vmess-ws vless-ws; do
        [ "$t" = "$inbound_type" ] && continue
        i=$((i + 1)); opts+=("$t")
        case "$t" in
            vmess-ws) green "${i}. 切换为 VMess WS" ;;
            vless-ws) green "${i}. 切换为 VLESS WS" ;;
        esac
    done
    green "0. 返回"
    read -rp "请选择: " sel
    [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "$i" ] || return 1
    new_type="${opts[$((sel - 1))]}"
    case "$new_type" in
        vmess-ws) new_proto="vmess" ;;
        *) new_proto="vless" ;;
    esac
    URL_DIR="${URL_DIR:-${work_dir}/url}"
    CONF_DIR="${CONF_DIR:-${work_dir}/conf}"
    new_number=$(get_next_inbound_number "$new_type")
    new_config=$(get_inbound_config_file "$new_type" "$new_number" "sing-box")
    tmp=$(mktemp /tmp/sb-qtswitch.XXXXXX) || return 1
    if ! jq --arg t "$new_proto" --arg tag "${new_type}-${new_number}" \
        '.inbounds[0].type = $t | .inbounds[0].tag = $tag
         | .inbounds[0].users = [.inbounds[0].users[]? | {name, uuid}]
         | (.inbounds[0].transport.path // "/") as $p
         | .inbounds[0].transport = (if ($tag | startswith("vless-xhttp"))
               then {"type": "xhttp", "path": $p}
               else {"type": "ws", "path": $p, "max_early_data": 2048, "early_data_header_name": "Sec-WebSocket-Protocol"} end)' \
        "$config_file" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; red "生成新配置失败"; return 1
    fi
    old_name=$(qt_name "$inbound_type" "$inbound_number")
    systemctl is-active --quiet "$old_name" 2>/dev/null && was_active=1
    systemctl is-enabled --quiet "$old_name" 2>/dev/null && was_active=1
    # 先停旧隧道：链接从订阅移除，用户的隧道节点暂存，新隧道起来后自动放回
    qt_remove "$config_file" "$inbound_type" "$inbound_number"
    mv -f "$config_file" "${config_file}.bak"
    mv -f "$tmp" "$new_config"
    chmod 600 "$new_config" 2>/dev/null
    if [ -x "${work_dir}/sing-box" ] && ! "${work_dir}/sing-box" check -C "$CONF_DIR" >/dev/null 2>&1; then
        red "新配置校验失败，已还原"
        rm -f "$new_config"
        mv -f "${config_file}.bak" "$config_file"
        mkdir -p "$QT_DIR" && : > "${QT_DIR}/${inbound_type}-${inbound_number}.dedicated"
        [ "$was_active" = "1" ] && qt_start "$config_file" "$inbound_type" "$inbound_number"
        return 1
    fi
    rm -f "${config_file}.bak" "$URL_DIR/${inbound_type}-${inbound_number}.txt"
    mkdir -p "$QT_DIR" && : > "${QT_DIR}/${new_type}-${new_number}.dedicated"
    : > "$URL_DIR/${new_type}-${new_number}.txt"
    update_sub_file
    refresh_user_subscriptions >/dev/null 2>&1
    svc_reload_singbox 2>/dev/null || svc_restart_singbox
    sleep 1
    green "已切换为 ${new_type}（端口、UUID、路径、用户不变）"
    QT_SWITCH_CONFIG="$new_config"; QT_SWITCH_TYPE="$new_type"; QT_SWITCH_NUMBER="$new_number"
    if [ "$was_active" = "1" ]; then
        qt_start "$new_config" "$new_type" "$new_number"
    else
        yellow "隧道原本是停止状态，启动后自动生成新链接"
    fi
    return 0
}
# ── 一键添加：VMess WS(127.0.0.1:8101) + CF 官方临时隧道 ──
add_quick_tunnel_inbound() {
    local qt_port=8101
    local inbound_type="vmess-ws"
    local inbound_number config_file qt_uuid qt_path
    command_exists systemctl || { red "临时隧道目前只支持 systemd 系统"; return 1; }
    if port_is_used "$qt_port" tcp; then
        red "端口 ${qt_port} 已被占用，无法添加临时隧道"
        return 1
    fi
    URL_DIR="${URL_DIR:-${work_dir}/url}"
    CONF_DIR="${CONF_DIR:-${work_dir}/conf}"
    mkdir -p "$URL_DIR" "$CONF_DIR"
    qt_uuid=$(cat /proc/sys/kernel/random/uuid)
    qt_path="/$(openssl rand -hex 6)-ws"
    inbound_number=$(get_next_inbound_number "$inbound_type")
    config_file=$(get_inbound_config_file "$inbound_type" "$inbound_number" "sing-box")
    green "================ 添加临时隧道 ================"
    green "入站：${inbound_type}-${inbound_number}"
    green "端口：127.0.0.1:${qt_port}（仅隧道可访问）"
    green "路径：${qt_path}"
    echo
    cat > "$config_file" << EOF2
{
  "inbounds": [
    {
      "type": "vmess",
      "tag": "vmess-ws-${inbound_number}",
      "listen": "127.0.0.1",
      "listen_port": ${qt_port},
      "users": [
        {
          "name": "vmess-ws-user${inbound_number}",
          "uuid": "${qt_uuid}"
        },
        {
          "name": "tttttt",
          "uuid": "$(cat /proc/sys/kernel/random/uuid)"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "${qt_path}",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    }
  ]
}
EOF2
    if [ -x "${work_dir}/sing-box" ] && ! "${work_dir}/sing-box" check -C "$CONF_DIR" >/dev/null 2>&1; then
        red "生成的入站配置校验失败，已撤销"
        rm -f "$config_file"
        return 1
    fi
    add_v2ray_api_user "vmess-ws-user${inbound_number}"
    mkdir -p "$QT_DIR" && : > "${QT_DIR}/${inbound_type}-${inbound_number}.dedicated"
    : > "$URL_DIR/${inbound_type}-${inbound_number}.txt"
    svc_reload_singbox 2>/dev/null || svc_restart_singbox
    sleep 2
    qt_start "$config_file" "$inbound_type" "$inbound_number"
    green "之后可在 9.添加删除节点 → 临时隧道 → 7.临时隧道管理 中启停/重置，6 可切换 VMess / VLESS"
}
get_inbound_cdn_domain() {
    local inbound_type="$1"
    local inbound_number="$2"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local cdn_domain=""
    local line=""
    local decoded=""
    local _sni=""
    # P2-13c：优先读入站配置旁的 CDN 域名记录（enable_ws_cdn 建 CDN 时写入的
    # .cdn 文件）；无记录时才回退到备注匹配（兼容此次修复前已建的 CDN 入站）。
    local _cdn_file="${CONF_DIR:-${work_dir}/conf}/${inbound_type}-${inbound_number}.cdn"
    if [ -f "$_cdn_file" ]; then
        cdn_domain=$(head -n1 "$_cdn_file" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$cdn_domain" ]; then
            printf '%s\n' "$cdn_domain"
            return 0
        fi
    fi
    [ -f "$url_file" ] || return 1
    case "$inbound_type" in
        vless-ws|vless-xhttp|xhttp-udp-tls)
            # 只认 CDN 链接（备注以 _cdn 结尾）。直接链接的 sni 是证书域名、
            # Tunnel 链接的 sni 是隧道域名，都不能当 CDN 域名去删 DNS。
            line=$(grep -E '_cdn$' "$url_file" | tail -n 1)
            if [ -n "$line" ]; then
                cdn_domain=$(echo "$line" | sed -n 's/.*sni=\([^&]*\).*/\1/p')
            fi
            ;;
        vmess-ws)
            while IFS= read -r line; do
                [[ "$line" == vmess://* ]] || continue
                decoded=$(printf '%s' "${line#vmess://}" | base64 -d 2>/dev/null) || continue
                [[ "$(echo "$decoded" | jq -r '.ps // empty' 2>/dev/null)" == *_cdn ]] || continue
                _sni=$(echo "$decoded" | jq -r '.sni // empty' 2>/dev/null)
                [ -n "$_sni" ] && cdn_domain="$_sni"
            done < "$url_file"
            ;;
    esac
    [ -n "$cdn_domain" ] || return 1
    printf '%s\n' "$cdn_domain"
}
modify_inbound_port() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    local old_port=""
    local new_port=""
    if [ ! -f "$config_file" ]; then
        red "配置文件不存在：$config_file"
        sleep 1
        return 1
    fi
    old_port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
    if [ -z "$old_port" ]; then
        red "无法读取当前端口"
        sleep 1
        return 1
    fi
    echo
    green "当前端口：$old_port"
    reading "请输入新端口（直接回车随机生成）： " new_port
    if [ -z "$new_port" ]; then
        local _proto="tcp"
        case "$inbound_type" in
            hysteria2|tuic) _proto="udp" ;;
        esac
        new_port=$(get_available_port "$_proto")
        if [ -z "$new_port" ]; then
            red "无法获取可用端口"
            sleep 1
            return 1
        fi
        green "已随机选择可用端口：$new_port"
    else
        if [[ ! "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then
            red "端口无效，请输入 1-65535"
            sleep 1
            return 1
        fi
        if [ "$new_port" = "$old_port" ]; then
            yellow "新端口与当前端口相同"
            sleep 1
            return 0
        fi
        if ss -lntup 2>/dev/null | grep -Eq ":${new_port}([[:space:]]|$)"; then
            red "端口 ${new_port} 已被占用"
            sleep 1
            return 1
        fi
    fi
    if [ "$new_port" = "$old_port" ]; then
        yellow "新端口与当前端口相同"
        sleep 1
        return 0
    fi
    jq --argjson port "$new_port" '.inbounds[0].listen_port = $port' "$config_file" > "${config_file}.tmp" || {
        rm -f "${config_file}.tmp"
        red "修改端口失败"
        sleep 1
        return 1
    }
    mv -f "${config_file}.tmp" "$config_file"
    if ! /etc/sing-box/sing-box check -C /etc/sing-box/conf >/dev/null 2>&1; then
        red "配置检查失败，正在恢复原端口"
        jq --argjson port "$old_port" '.inbounds[0].listen_port = $port' "$config_file" > "${config_file}.tmp" &&
        mv -f "${config_file}.tmp" "$config_file"
        sleep 1
        return 1
    fi
    # 无 TLS 的 vless/vmess/trojan（CDN/隧道回源）不放行，其余放行
    if ! jq -e '.inbounds[0] | ((.tls.enabled // false) != true) and (.type == "vless" or .type == "vmess" or .type == "trojan")' "$config_file" >/dev/null 2>&1; then
        allow_port "$new_port/tcp" >/dev/null 2>&1
        allow_port "$new_port/udp" >/dev/null 2>&1
    fi
    if [ -n "$old_port" ] && [ "$old_port" != "443" ]; then
        purge_port_rules "$old_port" >/dev/null 2>&1 || true
        save_nft_rules 2>/dev/null || true
    fi
    if ! update_url_file_port "$URL_DIR/${inbound_type}-${inbound_number}.txt" "$old_port" "$new_port"; then
        red "错误：链接文件不存在或更新失败，链接/订阅未更新（端口配置已修改）"
        if ! svc_reload_singbox; then
            red "端口已修改，但 sing-box 重载失败，请检查配置"
        fi
        sleep 1
        return 1
    fi
    update_sub_file
    refresh_user_subscriptions
    if ! svc_reload_singbox; then
        red "端口已修改，但 sing-box 重载失败，请检查配置"
        sleep 1
        return 1
    fi
    green "新端口：${new_port}"
    sleep 3
}



manage_nodes_menu() {
    if systemctl is-active --quiet singbox-traffic.service; then
        :
    else
        systemctl start singbox-traffic.service >/dev/null 2>&1 || true
    fi
    CONF_DIR="/etc/sing-box/conf"
    URL_DIR="/etc/sing-box/url"
    SUB_FILE="/etc/sing-box/sub.txt"
	mkdir -p "$CONF_DIR" "$URL_DIR"
    while true; do
        clear
        green "================= 入站管理 ================="
        echo
        green "a. 添加入站"
        green "b. 添加用户"
        echo
        green "---------------- 已添加用户 ----------------"
local user_entries=()
local user_index=1
local user_dir
local user_name
shopt -s nullglob
for user_dir in "$URL_DIR"/*; do
    [ -d "$user_dir" ] || continue
    user_name=$(basename "$user_dir")
    [ -f "$user_dir/$user_name-uuid" ] || continue
    [ -f "$user_dir/$user_name" ] || continue
    [ -f "$user_dir/$user_name-sub" ] || continue
    user_entries+=("$user_name")
    if [ -d "/etc/sing-box/user_manager/disabled_users/$user_name" ] && ! grep -qs "\"$user_name\"" "$CONF_DIR"/*.json; then
        red "y${user_index}. ${user_name}  已停用"
    else
        green "y${user_index}. ${user_name}"
    fi
    user_index=$((user_index + 1))
done
shopt -u nullglob
if [ ${#user_entries[@]} -eq 0 ]; then
    yellow "暂无已添加用户"
fi
echo
        green "---------------- 已添加入站 ----------------"
local entries=()
local index=1
local file
local filename
local inbound_type
local inbound_number
local inbound_port
local port_text
local port_status
shopt -s nullglob
for file in "$CONF_DIR"/*.json; do
    [ -f "$file" ] || continue
    filename=$(basename "$file")
    if [[ "$filename" =~ ^(.+)-([0-9]+)\.json$ ]]; then
        inbound_type="${BASH_REMATCH[1]}"
        inbound_number="${BASH_REMATCH[2]}"
        entries+=("$file|$inbound_type|$inbound_number")
        inbound_port=$(jq -r '.inbounds[0].listen_port // empty' "$file" 2>/dev/null)
        case "$inbound_type" in
            hysteria2|tuic)
                port_text="UDP端口未放行"
                port_status="red"
                if [ -n "$inbound_port" ] && command -v nft >/dev/null 2>&1; then
                    if nft list chain inet filter script_input 2>/dev/null |
                        grep -Eq "udp dport ${inbound_port} .*accept"; then
                        port_text="UDP端口已放行"
                        port_status="green"
                    fi
                fi
                ;;
            xhttp-udp-tls)
                port_text="TCP/UDP端口未放行"
                port_status="red"
                if [ -n "$inbound_port" ] && command -v nft >/dev/null 2>&1; then
                    if nft list chain inet filter script_input 2>/dev/null |
                        grep -Eq "tcp dport ${inbound_port} .*accept" &&
                       nft list chain inet filter script_input 2>/dev/null |
                        grep -Eq "udp dport ${inbound_port} .*accept"; then
                        port_text="TCP/UDP端口已放行"
                        port_status="green"
                    fi
                fi
                ;;
            *)
                port_text="TCP端口未放行"
                port_status="red"
                if [ -n "$inbound_port" ] && command -v nft >/dev/null 2>&1; then
                    if nft list chain inet filter script_input 2>/dev/null |
                        grep -Eq "tcp dport ${inbound_port} .*accept"; then
                        port_text="TCP端口已放行"
                        port_status="green"
                    fi
                fi
                ;;
        esac
        if qt_is_dedicated "$inbound_type" "$inbound_number"; then
            # bash printf 按字节补齐，中文 4 字=12 字节但只占 8 列，这里手动补到 30 列和其他入站对齐
            printf "%s. %s%22s " "$index" "临时隧道" ""
            if systemctl is-active --quiet "$(qt_name "$inbound_type" "$inbound_number")" 2>/dev/null; then
                green "🟢 运行中"
            else
                yellow "⚪ 已停止"
            fi
            index=$((index + 1))
            continue
        fi
		printf "%s. %-30s " "$index" "${inbound_type}-${inbound_number}"
        if [ "$port_status" = "green" ]; then
            green "$port_text"
        else
            red "$port_text"
        fi
        index=$((index + 1))
    fi
done
firewall_policy=$(nft list chain inet filter input 2>/dev/null |
    awk '/policy/ {print $NF}' |
    tr -d ';')
if [ "$firewall_policy" = "drop" ]; then
    green "--------------- 防火墙已开启 ---------------"
else
    red "--------------- 防火墙未开启 ---------------"
fi
shopt -u nullglob
if [ ${#entries[@]} -eq 0 ]; then
    yellow "暂无已添加入站"
fi
echo
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            a|A)
                add_inbound_menu
                ;;
            b|B)
                add_user_menu
                ;;
            0)
                return
                ;;
            '')
                continue
                ;;
            *)
    if [[ "$choice" =~ ^y([0-9]+)$ ]]; then
        local user_num="${BASH_REMATCH[1]}"
        local user_pos=$((user_num - 1))
        if [ "$user_pos" -ge 0 ] && [ "$user_pos" -lt "${#user_entries[@]}" ]; then
            manage_single_user "${user_entries[$user_pos]}"
        else
            red "无效用户编号"
            sleep 1
        fi
    elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#entries[@]}" ]; then
        manage_single_inbound "${entries[$((choice - 1))]}"
    else
        red "无效选项"
        sleep 1
    fi
    ;;
        esac
    done
}
get_next_inbound_number() {
    local inbound_type="$1"
    local number=1
    while [ -f "$CONF_DIR/${inbound_type}-${number}.json" ]; do
        number=$((number + 1))
    done
    echo "$number"
}
get_inbound_config_file() {
    local inbound_type="$1"
    local number="$2"
    echo "$CONF_DIR/${inbound_type}-${number}.json"
}

add_user_menu() {
local CONF_DIR="/etc/sing-box/conf"
local URL_DIR="/etc/sing-box/url"
local MAIN_CONFIG="/etc/sing-box/conf/config.json"
local NGINX_CONF_DIR="/etc/nginx/conf.d"
local NGINX_USER_CONF_DIR="/etc/nginx/conf.d/singbox_users"
local NGINX_MAIN_CONF="/etc/nginx/conf.d/singbox_sub.conf"
local input_username="${1:-}"
local input_uuid="${2:-}"
local input_path="${3:-}"
local central_mode="${4:-}"
local preset_selected="${5:-}"

local username
local uuid
local SUB_SERVICE="/usr/local/bin/sing-box-subscription.py"
local SUB_SERVICE_UNIT="/etc/systemd/system/sing-box-subscription.service"
local TRAFFIC_STATE="/etc/sing-box/user_manager/traffic/state.json"
local LIMIT_DIR="/etc/sing-box/user_manager/limits"

if [[ -n "$input_path" ]]; then
    # 注意：[[ =~ ]] 里写 [^[:space:}] 会把 } 当字面量要求出现在末尾，导致合法路径也被拒；
    # 改为正则（无空格）+ 单独判断 }。
    if [[ ! "$input_path" =~ ^/[^[:space:]]*$ || "$input_path" == *"}"* ]]; then
        red "订阅路径格式无效：必须以 / 开头，且不能包含空格或 }"
        sleep 1
        return 1
    fi
fi

mkdir -p "$URL_DIR" "$NGINX_CONF_DIR" "$NGINX_USER_CONF_DIR" "$LIMIT_DIR"

if [[ -z "$central_mode" ]]; then
local need_ssl_init=1
if [[ -f "$NGINX_MAIN_CONF" ]]; then
    local existing_domain
    existing_domain=$(grep -iE '^\s*server_name\s+' "$NGINX_MAIN_CONF" | head -n 1 | awk '{print $2}' | tr -d ';')
    if [[ -n "$existing_domain" && "$existing_domain" != "_" ]]; then
        need_ssl_init=0
    fi
fi

if [[ "$need_ssl_init" -eq 1 ]]; then
    if ! check_and_issue_ssl ""; then
        red "证书准备失败，无法继续添加用户。"
        sleep 2
        return 1
    fi
    if [[ -z "$domain" || -z "$cert_file" || -z "$key_file" ]]; then
        red "未获取到有效的域名/IP或证书路径，取消添加用户。"
        sleep 2
        return 1
    fi

    echo
    skyblue "============== 请选择订阅监听端口 =============="
    echo " 1) 443 (默认)"
    echo " 2) 2053"
    echo " 3) 2083"
    echo " 4) 2087"
    echo " 5) 2096"
    echo " 6) 8443"
    skyblue "================================================"
    local sub_port_choice sub_port=443
    read -rp "请输入选择 [1-6]（默认 1）: " sub_port_choice
    case "$sub_port_choice" in
        2) sub_port=2053 ;;
        3) sub_port=2083 ;;
        4) sub_port=2087 ;;
        5) sub_port=2096 ;;
        6) sub_port=8443 ;;
        *) sub_port=443 ;;
    esac

    cat > "$NGINX_MAIN_CONF" <<NGINX_EOF
server {
	listen ${sub_port} ssl http2;
    listen [::]:${sub_port} ssl http2;
    server_name ${domain};

    ssl_certificate ${cert_file};
    ssl_certificate_key ${key_file};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    include /etc/nginx/conf.d/singbox_users/*.conf;

    location / {
        return 404;
    }
    location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
NGINX_EOF

    if ! nginx -t >/dev/null 2>&1; then
        rm -f "$NGINX_MAIN_CONF"
        red "Nginx 主配置文件生成失败，语法检查未通过！"
        sleep 2
        return 1
    fi
    svc_restart_nginx >/dev/null 2>&1
fi
# ==========================================================
cat > "$SUB_SERVICE" <<'PY_EOF'
import base64
import json
import os
import re
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TRAFFIC_STATE = "/etc/sing-box/user_manager/traffic/state.json"
LIMIT_DIR = "/etc/sing-box/user_manager/limits"
URL_DIR = "/etc/sing-box/url"

def format_bytes(value):
    try:
        value = float(value)
    except Exception:
        value = 0
    if value >= 1024**3:
        return f"{value/1024**3:.2f} GB"
    if value >= 1024**2:
        return f"{value/1024**2:.2f} MB"
    if value >= 1024:
        return f"{value/1024:.2f} KB"
    return f"{int(value)} B"

import time
def load_json(path, retries=3, delay=0.05):
    for _ in range(retries):
        try:
            with open(path, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            time.sleep(delay)
    return {}

def make_subscription(username):
    if not re.fullmatch(r"[A-Za-z0-9._-]+", username):
        return None
    links_file = os.path.join(URL_DIR, username, username)
    if not os.path.isfile(links_file):
        return None
    try:
        with open(links_file, "r", encoding="utf-8") as f:
            links = f.read().strip()
    except Exception:
        return None

    state = load_json(TRAFFIC_STATE)
    user_data = state.get("users", {}).get(username, {})
    used = int(user_data.get("period_total", 0) or 0)
    
    limit_file = os.path.join(LIMIT_DIR, f"{username}.json")
    limit_data = load_json(limit_file)
    enabled = bool(limit_data.get("enabled", False))
    limit_bytes = int(limit_data.get("limit_bytes", 0) or 0)
    
    if enabled and limit_bytes > 0:
        remaining = max(limit_bytes - used, 0)
        remark = f"📊 剩余流量: {format_bytes(remaining)} | 已用: {format_bytes(used)}"
    else:
        remark = f"📊 剩余流量: 无限制 | 已用: {format_bytes(used)}"
    
    # 加入 URL 编码，防止特殊字符导致客户端排序混乱或不显示
    safe_remark = urllib.parse.quote(remark)
    traffic_line = f"vless://00000000-0000-0000-0000-000000000000@127.0.0.1:10000?encryption=none&security=none&type=tcp#{safe_remark}"
    
    # 物理上强制拼接在第一行
    content = traffic_line + "\n" + links
    return base64.b64encode(content.encode("utf-8")).decode("ascii") + "\n"

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        match = re.fullmatch(r"/sub/([A-Za-z0-9._-]+)", self.path)
        if not match:
            self.send_response(404)
            self.end_headers()
            return
        content = make_subscription(match.group(1))
        if content is None:
            self.send_response(404)
            self.end_headers()
            return
        data = content.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Pragma", "no-cache")
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, format, *args):
        return

ThreadingHTTPServer(("127.0.0.1", 18080), Handler).serve_forever()
PY_EOF
chmod 755 "$SUB_SERVICE"
cat > "$SUB_SERVICE_UNIT" <<'EOF'
[Unit]
Description=Sing-box Dynamic Subscription Service
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/sing-box-subscription.py
Restart=always
RestartSec=2
User=root

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$SUB_SERVICE_UNIT"
systemctl daemon-reload
systemctl enable --now sing-box-subscription.service >/dev/null 2>&1
systemctl restart sing-box-subscription.service >/dev/null 2>&1
fi
# ==========================================================
local max_num=0
local f n
shopt -s nullglob
for f in "$URL_DIR"/test-user-*; do
[ -d "$f" ] || continue
n=$(basename "$f" | sed -n 's/^test-user-\([0-9]\+\)$/\1/p')
if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt "$max_num" ]; then
max_num="$n"
fi
done
shopt -u nullglob
if [[ -n "$input_username" ]]; then
    username="$input_username"
else
    username="test-user-$((max_num + 1))"
fi
if [[ -n "$input_uuid" ]]; then
    uuid="$input_uuid"
else
    uuid=$(cat /proc/sys/kernel/random/uuid)
fi
while true; do
clear
green "================ 添加用户 ================"
echo
green "用户名：$username"
green "UUID：$uuid"
echo
green "---------------- 选择入站 ----------------"
local entries=()
local index=1
local file
shopt -s nullglob
for file in "$CONF_DIR"/*.json; do
    [ -f "$file" ] || continue
    case "$(basename "$file")" in
        config.json|cloudflared.json)
            continue
            ;;
    esac
    while IFS=$'\t' read -r inbound_type inbound_tag; do
        [ -n "$inbound_type" ] || continue
        [ -n "$inbound_tag" ] || continue
        entries+=("$file|$inbound_type|$inbound_tag")
        if [[ "$(basename "$file" .json)" =~ ^(.+)-([0-9]+)$ ]] && qt_is_dedicated "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; then
            green "${index}. 临时隧道"
        else
            green "${index}. ${inbound_tag}"
        fi
        index=$((index + 1))
    done < <(python3 - "$file" <<'PY'
import json
import sys
path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    for inbound in data.get("inbounds", []):
        if not isinstance(inbound, dict):
            continue
        inbound_type = str(inbound.get("type", "")).strip()
        inbound_tag = str(inbound.get("tag", "")).strip()
        if inbound_type and inbound_tag:
            print(f"{inbound_type}\t{inbound_tag}")
except Exception:
    pass
PY
)
done
shopt -u nullglob
if [ ${#entries[@]} -eq 0 ]; then
    yellow "暂无可用入站"
    sleep 1
    return 1
fi
local selected=()
if [[ -n "$preset_selected" ]]; then
    # P2-15：重新添加协议时默认恢复原协议集合，不让用户重新手选而漏选；
    # 只保留仍存在的入站，全部失效时报错，由调用方恢复原用户。
    local _pe _e _matched=0 _total=0
    while IFS= read -r _pe; do
        [ -n "$_pe" ] || continue
        _total=$((_total + 1))
        for _e in "${entries[@]}"; do
            if [ "$_e" = "$_pe" ]; then
                selected+=("$_e")
                _matched=$((_matched + 1))
                break
            fi
        done
    done <<< "$preset_selected"
    if [ "${#selected[@]}" -eq 0 ]; then
        red "预设的协议入站已不存在，无法恢复原协议集合"
        sleep 1
        return 1
    fi
    if [ "$_matched" -ne "$_total" ]; then
        yellow "警告：原协议集合中有 $((_total - _matched)) 个入站已不存在，仅恢复剩余协议"
    fi
elif [[ -n "$central_mode" ]]; then
    selected=("${entries[@]}")
else
    echo
    green "请输入要添加的入站编号，可多选，例如：1 2 3"
    green "输入 0 返回"
    echo
    read -rp "请选择: " choice
    [ "$choice" = "0" ] && return 1
    [ -z "$choice" ] && continue
    local invalid=0
    for n in $choice; do
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#entries[@]}" ]; then
            selected+=("${entries[$((n - 1))]}")
        else
            invalid=1
        fi
    done
    if [ "$invalid" -eq 1 ] || [ "${#selected[@]}" -eq 0 ]; then
        red "存在无效入站编号"
        sleep 1
        continue
    fi
fi

local selected_data=""
for f in "${selected[@]}"; do
if [ -n "$selected_data" ]; then
selected_data+=$'\n'
fi
selected_data+="$f"
done
local force_overwrite=0
if [[ -n "$input_username" ]]; then
    force_overwrite=1
fi
SELECTED_DATA="$selected_data" \
USERNAME="$username" \
USER_UUID="$uuid" \
MAIN_CONFIG="$MAIN_CONFIG" \
URL_DIR="$URL_DIR" \
NGINX_USER_CONF_DIR="$NGINX_USER_CONF_DIR" \
FORCE_OVERWRITE="$force_overwrite" \
INPUT_PATH="$input_path" \
CENTRAL_MODE="$central_mode" \
python3 - <<'PY'
import os
import json
import base64
import re
import tempfile
import secrets
import string
import subprocess
import copy
import shutil
import urllib.parse
import ipaddress

username = os.environ["USERNAME"]
user_uuid = os.environ["USER_UUID"]
user_password = None
main_config = os.environ["MAIN_CONFIG"]
url_dir = os.environ["URL_DIR"]
nginx_user_conf_dir = os.environ["NGINX_USER_CONF_DIR"]
force_overwrite = os.environ.get("FORCE_OVERWRITE", "0") == "1"
central_mode = os.environ.get("CENTRAL_MODE", "").strip() != ""
input_path = os.environ.get("INPUT_PATH", "").strip()
# P1-11：调用方传入的 input_path 也要查重（与 generate_sub_path 同一规则），
# 冲突时直接报错退出，不直接使用。
if input_path:
    _taken = False
    if os.path.isdir(nginx_user_conf_dir):
        for _name in os.listdir(nginx_user_conf_dir):
            if not _name.endswith(".conf"):
                continue
            _p = os.path.join(nginx_user_conf_dir, _name)
            if not os.path.isfile(_p):
                continue
            try:
                with open(_p, "r", encoding="utf-8", errors="ignore") as _f:
                    if f"location = {input_path}" in _f.read():
                        _taken = True
                        break
            except Exception:
                continue
    if _taken:
        raise RuntimeError(f"订阅路径已被占用: {input_path}")
user_dir = os.path.join(url_dir, username)
if force_overwrite and os.path.isdir(user_dir):
    import shutil
    shutil.rmtree(user_dir)
os.makedirs(user_dir, exist_ok=True)
os.chmod(user_dir, 0o755)

uuid_file = os.path.join(user_dir, f"{username}-uuid")
links_file = os.path.join(user_dir, username)
sub_file = os.path.join(user_dir, f"{username}-sub")

# P1-11：快照用户文件（写 uuid 文件之前），nginx -t / reload 失败时回滚用。
_pre_files = {}
for _pf in (uuid_file, links_file, sub_file, os.path.join(user_dir, f"{username}-path"),
            os.path.join(nginx_user_conf_dir, f"{username}.conf")):
    try:
        with open(_pf, "rb") as _f:
            _pre_files[_pf] = _f.read()
    except Exception:
        _pre_files[_pf] = None

with open(uuid_file, "w", encoding="utf-8") as f:
    f.write(f"{username}\n{user_uuid}\n")
os.chmod(uuid_file, 0o644)

selected_data = os.environ["SELECTED_DATA"]
selected = [x for x in selected_data.splitlines() if x.strip()]

def find_inbound(data, tag):
    if not isinstance(data, dict):
        return None
    inbounds = data.get("inbounds")
    if not isinstance(inbounds, list):
        return None
    for inbound in inbounds:
        if not isinstance(inbound, dict):
            continue
        if str(inbound.get("tag", "")).strip() == tag:
            return inbound
    return None

def add_user_to_config(path, tag):
    global user_password
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    inbound = find_inbound(data, tag)
    if inbound is None:
        raise RuntimeError(f"未找到入站: {tag}")
    users = inbound.get("users")
    if not isinstance(users, list):
        raise RuntimeError(f"入站没有 users 数组: {tag}")
    
    # socks/naive/http 的 users 只认 username/password，不能写 name
    auth_only = inbound.get("type") in ("socks", "naive", "http")
    existing_user = None
    for u in users:
        if isinstance(u, dict) and (u.get("name") or u.get("username")) == username:
            existing_user = u
            break

    if existing_user is not None:
        if "uuid" in existing_user:
            existing_user["uuid"] = user_uuid
        elif "password" in existing_user:
            existing_user["password"] = user_uuid
        if inbound.get("type") == "tuic" and "password" in existing_user:
            user_password = existing_user["password"]
    else:
        template = None
        for u in users:
            if isinstance(u, dict):
                template = u
                break
        
        if template is not None:
            new_user = copy.deepcopy(template)
            if auth_only:
                new_user.pop("name", None)
            else:
                new_user["name"] = username
            if "username" in new_user or auth_only:
                new_user["username"] = username
            if "uuid" in new_user:
                new_user["uuid"] = user_uuid
            elif "password" in new_user:
                new_user["password"] = user_uuid
            # TUIC 用户同时有 uuid 和 password：不要共用主用户的密码
            if inbound.get("type") == "tuic" and "uuid" in new_user and "password" in new_user:
                new_user["password"] = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(24))
            if inbound.get("type") == "tuic" and "password" in new_user:
                user_password = new_user["password"]
        else:
            new_user = {"name": username}
            if inbound.get("type") in ("tuic", "hysteria2", "hy2", "anytls"):
                new_user["password"] = user_uuid
            if inbound.get("type") in ("tuic", "vless", "vmess", "trojan"):
                new_user["uuid"] = user_uuid
            if inbound.get("type") == "tuic":
                new_user["password"] = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(24))
                user_password = new_user["password"]
            if auth_only:
                new_user = {"username": username, "password": user_uuid}
            if len(new_user) == 1:
                # P2-11：无法确定凭证字段时报错不写，不生成没有任何凭证字段的用户。
                raise RuntimeError(f"无法为入站类型 {inbound.get('type')} 确定凭证字段，拒绝写入空凭证用户")
        users.append(new_user)
    # ==============================================================================

    fd, tmp = tempfile.mkstemp(prefix=".singbox-user-", dir=os.path.dirname(path))
    os.close(fd)
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

def replace_link(line, protocol):
    line = line.rstrip("\n")
    if not line.strip():
        return line
    if protocol == "tuic":
        if user_password:
            return re.sub(r'^(tuic://)[^:@]+:[^@]+@', r'\g<1>' + user_uuid + ':' + user_password + '@', line, count=1)
        return re.sub(r'^(tuic://)[^:@]+:', r'\g<1>' + user_uuid + ':', line, count=1)
    if protocol in ("vless", "trojan"):
        return re.sub(r'^(vless://|trojan://)[^@]+@', lambda m: m.group(1) + user_uuid + '@', line, count=1)
    if protocol in ("socks", "socks5", "naive", "naiveproxy"):
        return re.sub(r'^((?:socks5?|naive\+https|naive\+quic|https)://)[^@]+@', lambda m: m.group(1) + username + ':' + user_uuid + '@', line, count=1)
    if protocol in ("hysteria2", "hy2"):
        return re.sub(r'^(hysteria2://|hy2://)[^@]+@', lambda m: m.group(1) + user_uuid + "@", line, count=1)
    if protocol == "anytls":
        return re.sub(r'^(anytls://)[^@]+@', r'\g<1>' + user_uuid + '@', line, count=1)
    if protocol == "vmess":
        m = re.match(r'^(vmess://)([^#\s]+)(.*)$', line)
        if not m:
            return line
        try:
            raw = base64.b64decode(m.group(2) + "===")
            obj = json.loads(raw.decode("utf-8"))
            obj["id"] = user_uuid
            encoded = base64.b64encode(json.dumps(obj, ensure_ascii=False, separators=(", ", ": ")).encode("utf-8")).decode("ascii")
            return m.group(1) + encoded + m.group(3)
        except Exception:
            return line
    return line
def has_ip_address(host):
    try:
        import ipaddress
        ipaddress.ip_address(host.strip("[]"))
        return True
    except Exception:
        return False
def is_valid_connection(line, inbound_type):
    line = line.strip()
    if not line:
        return False
    protocol = inbound_type.lower()
    if protocol == "vmess":
        try:
            m = re.match(r'^vmess://([^#\s]+)', line)
            if not m:
                return False
            encoded = m.group(1)
            encoded += "=" * (-len(encoded) % 4)
            try:
                raw = base64.urlsafe_b64decode(encoded)
            except Exception:
                raw = base64.b64decode(encoded)
            obj = json.loads(raw.decode("utf-8"))
            # P2-10：纯 IP 无 SNI 的链接也允许进入新用户订阅（直连 IP 明文/自签 TLS 节点），不再静默丢弃。
            return True
        except Exception:
            return False
    if protocol in ("vless", "trojan"):
        try:
            parsed = urllib.parse.urlsplit(line)
            # P2-10：同上，纯 IP 无 SNI 也放行；Reality 链接带 sni，不受影响。
            return True
        except Exception:
            return False
    return True
def copy_links(inbound_type, inbound_tag):
    src_candidates = [
        os.path.join(url_dir, f"{inbound_tag}.txt"),
        os.path.join(url_dir, f"{inbound_type}.txt")
    ]
    src = None
    for candidate in src_candidates:
        if os.path.isfile(candidate):
            src = candidate
            break
    if src is None:
        return 0
    count = 0
    protocol = inbound_type.lower()
    with open(src, "r", encoding="utf-8", errors="ignore") as f:
        lines = f.readlines()
    need_check = protocol in ("vless", "vmess", "trojan")
    filtered_lines = []
    dropped_lines = []
    for line in lines:
        if not line.strip():
            continue
        if need_check and not is_valid_connection(line, protocol):
            dropped_lines.append(line.strip())
            continue
        filtered_lines.append(line)
    if dropped_lines:
        print(f"警告：节点 {inbound_tag} 有 {len(dropped_lines)} 条链接因纯 IP 无 TLS 被过滤，未加入用户订阅")
    if not filtered_lines:
        return 0
    mode = "a" if os.path.exists(links_file) and os.path.getsize(links_file) > 0 else "w"
    with open(links_file, mode, encoding="utf-8") as out:
        if mode == "a":
            out.write("\n")
        for line in filtered_lines:
            out.write(replace_link(line, protocol) + "\n")
            count += 1
    return count

# P1-11：快照本次将改动的入站/主配置文件，nginx -t / reload 失败时回滚，避免半建成用户。
# （用户文件快照 _pre_files 已在写 uuid 文件之前完成。）
_pre_configs = {}
for _item in selected:
    _pp = _item.split("|", 2)[0]
    if _pp not in _pre_configs:
        try:
            with open(_pp, "rb") as _f:
                _pre_configs[_pp] = _f.read()
        except Exception:
            _pre_configs[_pp] = None
try:
    with open(main_config, "rb") as _f:
        _pre_configs[main_config] = _f.read()
except Exception:
    _pre_configs[main_config] = None
def rollback_user():
    for _pp, _data in _pre_configs.items():
        try:
            if _data is None:
                if os.path.exists(_pp):
                    os.unlink(_pp)
            else:
                with open(_pp, "wb") as _f:
                    _f.write(_data)
        except Exception:
            pass
    for _pf, _data in _pre_files.items():
        try:
            if _data is None:
                if os.path.exists(_pf):
                    os.unlink(_pf)
            else:
                with open(_pf, "wb") as _f:
                    _f.write(_data)
        except Exception:
            pass
    try:
        # 用户目录若是本次新建且已清空，顺手删掉，恢复到加用户之前的状态；
        # 目录非空时 rmdir 失败即保留，不动既有文件。
        if os.path.isdir(user_dir):
            os.rmdir(user_dir)
    except Exception:
        pass

for item in selected:
    parts = item.split("|", 2)
    if len(parts) != 3:
        raise RuntimeError("入站数据格式错误")
    path, inbound_type, inbound_tag = parts
    add_user_to_config(path, inbound_tag)

try:
    with open(main_config, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {}
experimental = data.setdefault("experimental", {})
v2ray_api = experimental.setdefault("v2ray_api", {})
v2ray_api.setdefault("listen", "127.0.0.1:9094")
stats = v2ray_api.setdefault("stats", {})
stats.setdefault("enabled", True)
users = stats.setdefault("users", [])
if username not in users:
    users.append(username)
fd, tmp = tempfile.mkstemp(prefix=".singbox-config-", dir=os.path.dirname(main_config))
os.close(fd)
try:
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.chmod(tmp, os.stat(main_config).st_mode & 0o777)
    os.replace(tmp, main_config)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)

total_links = 0
for item in selected:
    _, inbound_type, inbound_tag = item.split("|", 2)
    total_links += copy_links(inbound_type, inbound_tag)

if not central_mode:
    if os.path.isfile(links_file):
        with open(links_file, "r", encoding="utf-8") as f:
            links_text = f.read().strip()

        import urllib.parse
        traffic_state = "/etc/sing-box/user_manager/traffic/state.json"
        limit_dir = "/etc/sing-box/user_manager/limits"
        used = 0
        limit_bytes = 0
        enabled = False
        try:
            with open(traffic_state, "r", encoding="utf-8") as f:
                state = json.load(f)
                used = int(state.get("users", {}).get(username, {}).get("period_total", 0) or 0)
        except Exception:
            pass
        try:
            with open(os.path.join(limit_dir, f"{username}.json"), "r", encoding="utf-8") as f:
                limit_data = json.load(f)
                enabled = bool(limit_data.get("enabled", False))
                limit_bytes = int(limit_data.get("limit_bytes", 0) or 0)
        except Exception:
            pass

        def format_b(val):
            try:
                val = float(val)
            except Exception:
                val = 0
            if val >= 1024**3: return f"{val/1024**3:.2f} GB"
            if val >= 1024**2: return f"{val/1024**2:.2f} MB"
            if val >= 1024: return f"{val/1024:.2f} KB"
            return f"{int(val)} B"

        if enabled and limit_bytes > 0:
            rem = max(limit_bytes - used, 0)
            remark = f"📊 剩余流量: {format_b(rem)} | 已用: {format_b(used)}"
        else:
            remark = f"📊 剩余流量: 无限制 | 已用: {format_b(used)}"

        safe_remark = urllib.parse.quote(remark)
        traffic_line = f"vless://00000000-0000-0000-0000-000000000000@127.0.0.1:10000?encryption=none&security=none&type=tcp#{safe_remark}"

        final_text = traffic_line + "\n" + links_text
        with open(sub_file, "wb") as f:
            f.write(base64.b64encode(final_text.encode("utf-8")))
        os.chmod(sub_file, 0o644)
# ==========================================================
if not central_mode:
    def generate_sub_path():
        while True:
            token = secrets.token_urlsafe(18)
            token = re.sub(r'[^A-Za-z0-9-]', '', token)
            if len(token) < 16:
                continue
            location = "/" + token
            duplicated = False
            if os.path.isdir(nginx_user_conf_dir):
                for name in os.listdir(nginx_user_conf_dir):
                    if not name.endswith(".conf"):
                        continue
                    path = os.path.join(nginx_user_conf_dir, name)
                    if not os.path.isfile(path):
                        continue
                    try:
                        with open(path, "r", encoding="utf-8", errors="ignore") as f:
                            if f"location = {location}" in f.read():
                                duplicated = True
                                break
                    except Exception:
                        continue
            if not duplicated:
                return location

    if input_path:
        sub_path = input_path
    else:
        sub_path = generate_sub_path()

    path_file = os.path.join(user_dir, f"{username}-path")
    with open(path_file, "w", encoding="utf-8") as f:
        f.write(sub_path)

    nginx_conf = os.path.join(nginx_user_conf_dir, f"{username}.conf")

    nginx_content = f"""location = {sub_path} {{
proxy_pass http://127.0.0.1:18080/sub/{username};
proxy_http_version 1.1;
proxy_set_header Host $host;
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_no_cache 1;
proxy_cache_bypass 1;
}}"""

    with open(nginx_conf, "w", encoding="utf-8") as f:
        f.write(nginx_content)

    os.chmod(nginx_conf, 0o644)

    result = subprocess.run(
        ["nginx", "-t"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL
    )

    if result.returncode != 0:
        rollback_user()
        raise RuntimeError("Nginx 配置语法检查失败，已回滚本次添加")

if not central_mode:
    # systemd / OpenRC 自动分流：Alpine 没有 systemctl，硬编码会直接抛 FileNotFoundError
    _nginx_cmds = []
    if shutil.which("systemctl"):
        _nginx_cmds.append(["systemctl", "reload-or-restart", "nginx"])
    if shutil.which("rc-service"):
        _nginx_cmds.append(["rc-service", "nginx", "reload"])
        _nginx_cmds.append(["rc-service", "nginx", "restart"])
    _result = None
    for _cmd in _nginx_cmds:
        _result = subprocess.run(
            _cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL
        )
        if _result.returncode == 0:
            break
    if _result is None or _result.returncode != 0:
        rollback_user()
        raise RuntimeError("Nginx reload 失败，已回滚本次添加")
PY
local result=$?
if [ "$result" -eq 0 ]; then
    if [[ -n "$central_mode" ]]; then
    if svc_is_active sing-box; then
        svc_reload_singbox > /dev/null 2>&1 || true
    fi
    echo "CENTRAL_USER_OK"
    echo "NODE_BEGIN"
    if [ -f "$URL_DIR/$username/$username" ]; then
        cat "$URL_DIR/$username/$username"
    fi
    echo "NODE_END"
    return 0
fi
local sub_path_val=""
if [ -f "$URL_DIR/$username/$username-path" ]; then
    sub_path_val=$(cat "$URL_DIR/$username/$username-path")
fi
local current_domain current_port
current_domain=$(grep -iE '^\s*server_name\s+' "$NGINX_MAIN_CONF" 2>/dev/null | head -n 1 | awk '{print $2}' | tr -d ';')
current_port=$(grep -iE '^\s*listen\s+' "$NGINX_MAIN_CONF" 2>/dev/null | head -n 1 | awk '{print $2}' | tr -d ';')

# P2-11：先重载，失败则报错返回，不报“用户创建成功”。
if svc_is_active sing-box; then
    if ! svc_reload_singbox >/dev/null 2>&1; then
        red "用户创建失败：sing-box 重载失败，配置未生效"
        sleep 2
        return 1
    fi
fi
green "用户创建成功"
echo
green "用户名：$username"
green "UUID：$uuid"
if [[ -n "$current_domain" && -n "$sub_path_val" ]]; then
    if [[ -n "$current_port" && "$current_port" != "443" ]]; then
        green "订阅链接：https://${current_domain}:${current_port}${sub_path_val}"
    else
        green "订阅链接：https://${current_domain}${sub_path_val}"
    fi
fi
green "用户目录：$URL_DIR/$username"
green "订阅文件：$URL_DIR/$username/$username-sub"
echo
read -rp "按回车返回..." _
return
else
red "用户创建失败"
sleep 2
return 1
fi
done
}



add_inbound_menu() {
    while true; do
        clear
        green "================ 添加入站 ================"
        echo
        green "1. VLESS Reality"
        green "2. Hysteria2"
        green "3. TUIC"
        green "4. HTTP Reality"
        green "5. gRPC Reality"
        green "6. AnyTLS"
        green "7. SOCKS5"
        green "8. XHTTP Reality"
        green "9. VLESS XHTTP"
        green "10. XHTTP UDP TLS"
        green "11. VLESS TCP TLS"
        green "12. Naiveproxy"
        green "13. VMess WS"
        green "14. VLESS WS"
        green "15. 添加临时隧道（CF官方 VMess 8101）"
        echo
        green "--------------------------------------------"
        green "0. 返回"
        echo
        read -rp "请选择入站类型: " choice
        case "$choice" in
            1) add_inbound "vless-reality" ;;
            2) add_inbound "hysteria2" ;;
            3) add_inbound "tuic" ;;
            4) add_inbound "http-reality" ;;
            5) add_inbound "grpc-reality" ;;
            6) add_inbound "anytls" ;;
            7) add_inbound "socks5" ;;
            8) add_inbound "xhttp-reality" ;;
            9) add_inbound "vless-xhttp" ;;
            10) add_inbound "xhttp-udp-tls" ;;
            11) add_inbound "vless-tcp-tls" ;;
            12) add_inbound "naiveproxy" ;;
            13) add_inbound "vmess-ws" ;;
            14) add_inbound "vless-ws" ;;
            15) add_quick_tunnel_inbound; read -rp "按回车返回..." _ ;;
            0) return ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}
add_inbound() {
    local inbound_type="$1"
    local engine="$2"
    local inbound_number
    local config_file
    local enc="none"
	uuid=$(cat /proc/sys/kernel/random/uuid)
    uuid99=$(cat /proc/sys/kernel/random/uuid)
    tuic_port=$(get_available_port udp)
    socks_port=$(get_available_port)	
    anytls_port=$(get_available_port)
    xtls_reality=$(get_available_port)
    vless_tcp_tls=$(get_available_port)
    anytls_reality=$(get_available_port)
    naive_port=$(get_available_port)
    h2_reality=$(get_available_port)
    hy2_port=$(get_available_port udp)
    grpc_reality=$(get_available_port)
    xhttp_port=$(get_available_port)
	xhttp_udptls_port=$(get_available_port)
    xray_xhttp_reality=$(get_available_port)
    vless_ws_port=$(get_available_port)
    vmess_ws_port=$(get_available_port)
    tuic_pass2=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
    # 同一次调用内 15 个端口在命令替换子 shell 里分配，used_ports 数组
    # 不会跨调用持久化；这里做一次批内去重，避免两个入站拿到同一端口。
    local _seen_ports="" _pn _pv
    for _pn in tuic_port socks_port anytls_port xtls_reality vless_tcp_tls anytls_reality naive_port h2_reality hy2_port grpc_reality xhttp_port xhttp_udptls_port xray_xhttp_reality vless_ws_port vmess_ws_port; do
        _pv="${!_pn}"
        while [[ " $_seen_ports " == *" $_pv "* ]] || port_is_used "$_pv" tcp || port_is_used "$_pv" udp; do
            _pv=$(get_available_port)
            printf -v "$_pn" '%s' "$_pv"
        done
        _seen_ports+=" $_pv"
    done
    # 每个 Reality 入站单独生成密钥对和 short_id，不再全服共用一对；
    # 非 Reality 入站不需要密钥对，不调用 sing-box 二进制。
    case "$inbound_type" in
        vless-reality|http-reality|grpc-reality|xhttp-reality)
            output=$(${work_dir}/sing-box generate reality-keypair)
            private_key=$(echo "${output}" | awk '/PrivateKey:/ {print $2}')
            public_key=$(echo "${output}" | awk '/PublicKey:/ {print $2}')
            short_id=$(openssl rand -hex 6)
            ;;
        *) private_key=""; public_key=""; short_id="" ;;
    esac
    username=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 15)
    password=$(< /dev/urandom tr -dc 'A-Za-z0-9' | head -c 24)
    inbound_number=$(get_next_inbound_number "$inbound_type")
    config_file=$(get_inbound_config_file "$inbound_type" "$inbound_number" "$engine")
    green "================ 添加入站 ================"
    echo
    green "入站类型：${inbound_type}"
    green "自动编号：${inbound_number}"
    green "配置文件：${config_file}"
    green "核心：${engine}"
    echo
    case "$inbound_type" in
        vless-reality)
	generate_vars
    server_ip=$(get_realip)
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality-${inbound_number}",
      "listen": "::",
      "listen_port": $xtls_reality,
      "users": [
        {
          "name": "vless-reality-user${inbound_number}",
          "uuid": "$uuid",
          "flow": "xtls-rprx-vision"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "$private_key",
          "short_id": ["$short_id"]
        }
      }
    }
  ]
}
EOF
    allow_port "$xtls_reality/tcp" >/dev/null 2>&1
	node_remark="${isp}vless_tcp_reality"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "vless-reality-user${inbound_number}"
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${server_ip}:${xtls_reality}?encryption=${enc}&flow=xtls-rprx-vision&security=reality&sni=www.iij.ad.jp&fp=firefox&pbk=${public_key}&sid=${short_id}&type=tcp&headerType=none#${node_remark_enc}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
	   hysteria2)
	generate_vars
    server_ip=$(get_realip)
	fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g')
	echo -e "\n请选择 TLS 证书类型:"
    echo -e " 1) \e[32m使用自签名证书\e[0m"
    echo -e " 2) \e[32m使用真实域名证书\e[0m"
    read -rp "请输入数字 [1-2] (默认 1): " cert_type
    [ -z "$cert_type" ] && cert_type=1
    if [ "$cert_type" = "2" ]; then
        if check_and_issue_ssl; then
            cert_path="$cert_file"
            key_path="$key_file"
            url_param="sni=${domain}"
        else
            return 1
        fi
    else
        cert_path="$work_dir/cert.pem"
        key_path="$work_dir/private.key"
        url_param="insecure=1&sni=www.bing.com&pinSHA256=${fingerprint}"
    fi
	cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hysteria2-${inbound_number}",
      "listen": "::",
      "listen_port": $hy2_port,
	  "bbr_profile": "standard",
      "users": [
        {
		  "name": "hysteria2-user${inbound_number}",
          "password": "$uuid"
        },
		{
		  "name": "tttttt",
          "password": "$uuid99"
        }
      ],
      "ignore_client_bandwidth": false,
      "masquerade": "https://bing.com",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "min_version": "1.3",
        "max_version": "1.3",
        "certificate_path": "$cert_path",
        "key_path": "$key_path"
      }
    }
  ]
}
EOF
    allow_port "$hy2_port/udp" >/dev/null 2>&1
    node_remark="${isp}hysteria2"
    node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "hysteria2-user${inbound_number}"
    url="hysteria2://${uuid}@${server_ip}:${hy2_port}/?${url_param}&alpn=h3#${node_remark_enc}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
	;;
        tuic)
	generate_vars
    server_ip=$(get_realip)
    echo -e "\n请选择 TLS 证书类型:"
    echo -e " 1) \e[32m使用自签名证书\e[0m"
    echo -e " 2) \e[32m使用真实域名证书\e[0m"
    read -rp "请输入数字 [1-2] (默认 1): " cert_type
    [ -z "$cert_type" ] && cert_type=1
    if [ "$cert_type" = "2" ]; then
        if check_and_issue_ssl; then
            cert_path="$cert_file"
            key_path="$key_file"
            url_param="sni=${domain}"
        else
            return 1
        fi
    else
        cert_path="$work_dir/cert.pem"
        key_path="$work_dir/private.key"
        url_param="insecure=1&sni=www.bing.com"
    fi
	cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "tuic",
      "tag": "tuic-${inbound_number}",
      "listen": "::",
      "listen_port": $tuic_port,
      "users": [
        {
		  "name": "tuic-user${inbound_number}",
          "uuid": "$uuid",
          "password": "$password"
        },
		{
		  "name": "tttttt",
          "uuid": "$uuid99",
          "password": "$tuic_pass2"
        }
      ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "$cert_path",
        "key_path": "$key_path"
      }
    }
  ]
}
EOF
    allow_port "$tuic_port/udp" >/dev/null 2>&1
    node_remark="${isp}tuic"
    node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "tuic-user${inbound_number}"
    url="tuic://${uuid}:${password}@${server_ip}:${tuic_port}/?${url_param}&congestion_control=bbr&udp_relay_mode=native&alpn=h3#${node_remark_enc}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
	;;
        http-reality)
	generate_vars
    server_ip=$(get_realip)
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "http-reality-${inbound_number}",
      "listen": "::",
      "listen_port": $h2_reality,
      "users": [
        {
		  "name": "http-reality-user${inbound_number}",
          "uuid": "$uuid"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "$private_key",
          "short_id": ["$short_id"]
        }
      },
      "transport": {
        "type": "http"
      },
      "multiplex": {
        "enabled": true,
        "padding": true,
        "brutal": {
          "enabled": true,
          "up_mbps": 1000,
          "down_mbps": 1000
        }
      }
    }
  ]
}
EOF
    allow_port "$h2_reality/tcp" >/dev/null 2>&1
	node_remark="${isp}http_reality"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "http-reality-user${inbound_number}"
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${server_ip}:${h2_reality}?encryption=${enc}&security=reality&sni=www.iij.ad.jp&fp=firefox&pbk=${public_key}&sid=${short_id}&type=http#${node_remark_enc}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        grpc-reality)
	generate_vars
    server_ip=$(get_realip)
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "grpc-reality-${inbound_number}",
      "listen": "::",
      "listen_port": $grpc_reality,
      "users": [
        {
		  "name": "grpc-reality-user${inbound_number}",
          "uuid": "$uuid"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "$private_key",
          "short_id": ["$short_id"]
        }
      },
      "transport": {
        "type": "grpc",
        "service_name": "grpc"
      },
      "multiplex": {
        "enabled": true,
        "padding": true,
        "brutal": {
          "enabled": true,
          "up_mbps": 200,
          "down_mbps": 200
        }
      }
    }
  ]
}
EOF
    allow_port "$grpc_reality/tcp" >/dev/null 2>&1
	node_remark="${isp}grpc_reality"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "grpc-reality-user${inbound_number}"
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${server_ip}:${grpc_reality}?encryption=${enc}&security=reality&sni=www.iij.ad.jp&fp=firefox&pbk=${public_key}&sid=${short_id}&type=grpc&serviceName=grpc#${node_remark_enc}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        anytls)
    generate_vars
    server_ip=$(get_realip)
	fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g')
    echo -e "\n请选择 TLS 证书类型:"
    echo -e " 1) \e[32m使用自签名证书\e[0m"
    echo -e " 2) \e[32m使用真实域名证书\e[0m"
    read -rp "请输入数字 [1-2] (默认 1): " cert_type
    [ -z "$cert_type" ] && cert_type=1
    if [ "$cert_type" = "2" ]; then
        if check_and_issue_ssl; then
            cert_path="$cert_file"
            key_path="$key_file"
            url_param="sni=${domain}"
        else
            return 1
        fi
    else
        cert_path="$work_dir/cert.pem"
        key_path="$work_dir/private.key"
        url_param="insecure=1&sni=www.bing.com&pinSHA256=${fingerprint}"
    fi
    cat > "$config_file" << EOF
{
    "inbounds":[
        {
            "type":"anytls",
            "tag":"anytls-${inbound_number}",
            "listen":"::",
            "listen_port":$anytls_port,
            "users":[
                {
				    "name": "anytls-user${inbound_number}",
                    "password":"$password"
                },
				{
                    "name": "tttttt",
                    "password": "$uuid99"
                }
            ],
            "padding_scheme":[
                "stop=6",
                "0=30-50",
                "1=80-400",
                "2=400-500,c,500-1000,c,500-1000",
                "3=9-9,500-1000",
                "4=500-1000",
                "5=500-1000"
            ],
            "tls":{
                "enabled":true,
                "certificate_path":"$cert_path",
                "key_path":"$key_path"
            }
        }
    ]
}
EOF
	allow_port "$anytls_port/tcp" >/dev/null 2>&1
	node_remark="${isp}anytls"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "anytls-user${inbound_number}"
    url="anytls://${password}@${server_ip}:${anytls_port}?${url_param}#${node_remark_enc}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        anytls-reality) red "AnyTLS Reality 暂未实现"; return 1 ;;
        socks5)
    generate_vars
    server_ip=$(get_realip)
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "socks",
      "tag": "socks-${inbound_number}",
      "listen": "::",
      "listen_port": $socks_port,
      "users": [
        {
          "username": "socks${inbound_number}",
          "password": "$password"
        },
        {
          "username": "tttttt",
          "password": "$(openssl rand -hex 12)"
        }
      ]
    }
  ]
}
EOF
    # 无 TLS 节点不放行端口，socks5 例外
    allow_port "$socks_port/tcp" >/dev/null 2>&1
	node_remark="${isp}socks_port"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "socks${inbound_number}"
    url="socks://socks${inbound_number}:${password}@${server_ip}:${socks_port}#${node_remark_enc}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        xhttp-reality)
    generate_vars
    server_ip=$(get_realip)
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "xhttp-reality-${inbound_number}",
      "listen": "::",
      "listen_port": $xray_xhttp_reality,
      "users": [
        {
          "name": "xhttp-reality-user${inbound_number}",
          "uuid": "$uuid"
        },
        {
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "tls": {
        "enabled": true,
		"server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "$private_key",
          "short_id": [
            "$short_id"
          ]
        }
      },
      "transport": {
        "type": "xhttp",
        "mode": "auto",
        "path": "/sssisuiu-xhttp"
      }
    }
  ]
}

EOF
    allow_port "$xray_xhttp_reality/tcp" >/dev/null 2>&1
	node_remark="${isp}vless_xhttp_reality"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "xhttp-reality-user${inbound_number}"
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${server_ip}:${xray_xhttp_reality}?encryption=${enc}&flow=&security=reality&sni=www.iij.ad.jp&fp=firefox&pbk=${public_key}&sid=${short_id}&type=xhttp&path=/sssisuiu-xhttp&mode=auto#${node_remark_enc}"	
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
    vless-xhttp)
    generate_vars
    server_ip=$(get_realip)
    xhttp_path="/$(openssl rand -hex 6)-xhttp"
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-xhttp-${inbound_number}",
      "listen": "::",
      "listen_port": $xhttp_port,
      "users": [
        {
          "name": "vless-xhttp-user${inbound_number}",
          "uuid": "$uuid"
        },
        {
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "transport": {
        "type": "xhttp",
        "path": "$xhttp_path"
      }
    }
  ]
}
EOF
    local add_cert
    local xhttp_tls="false"
    reading "是否为此入站添加 TLS 证书？(y/回车跳过): " add_cert
    if [[ "$add_cert" =~ ^[Yy]$ ]]; then
        check_and_issue_ssl "" || { rm -f "$config_file"; return 1; }
        jq --arg domain "$domain" --arg cert "$cert_file" --arg key "$key_file" \
            '.inbounds[0].tls = {"enabled":true,"server_name":$domain,"certificate_path":$cert,"key_path":$key}' \
            "$config_file" > "${config_file}.tmp" &&
        mv -f "${config_file}.tmp" "$config_file"
        xhttp_tls="true"
    fi
    node_remark="${isp}xhttp"
    node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
    enc=$(vless_client_enc "$config_file")
    if [[ "$xhttp_tls" == "true" ]]; then
        url="vless://${uuid}@${server_ip}:${xhttp_port}?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&path=${xhttp_path}#${node_remark_enc}"
    else
        url="vless://${uuid}@${server_ip}:${xhttp_port}?encryption=${enc}&security=none&type=xhttp&path=${xhttp_path}#${node_remark_enc}"
    fi
    [[ "$xhttp_tls" == "true" ]] && allow_port "$xhttp_port/tcp" >/dev/null 2>&1
    add_v2ray_api_user "vless-xhttp-user${inbound_number}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
    update_sub_file
    svc_reload_singbox
    green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        xhttp-udp-tls)
    generate_vars
    server_ip=$(get_realip)
	check_and_issue_ssl "" || return 1
    xhttp_path="/$(openssl rand -hex 6)-xhttp"
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-xhttp-udptls-${inbound_number}",
      "listen": "::",
      "listen_port": $xhttp_udptls_port,
      "users": [
        {
          "name": "vless-xhttp-udptls-user${inbound_number}",
          "uuid": "$uuid"
        },
        {
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
	  "tls": {
        "enabled": true,
        "certificate_path": "$cert_file",
        "key_path": "$key_file",
		"alpn": [
          "h3"
         ]
	  },
      "transport": {
        "type": "xhttp",
        "path": "$xhttp_path"
      }
    }
  ]
}
EOF
    allow_port "$xhttp_udptls_port/tcp" >/dev/null 2>&1
	allow_port "$xhttp_udptls_port/udp" >/dev/null 2>&1
    node_remark="${isp}xhttp-udptsl"
    node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${server_ip}:${xhttp_udptls_port}?encryption=${enc}&security=tls&sni=${domain}&type=xhttp&alpn=h3&path=${xhttp_path}#${node_remark_enc}"
    add_v2ray_api_user "vless-xhttp-udptls-user${inbound_number}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
    update_sub_file
    svc_reload_singbox
    green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        vless-tcp-tls)
	generate_vars
    server_ip=$(get_realip)
    check_and_issue_ssl || return 1
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-tcp-tls-${inbound_number}",
      "listen": "::",
      "listen_port": $vless_tcp_tls,
      "users": [
        {
		  "name": "vless-tcp-tls-user${inbound_number}",
          "uuid": "$uuid"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${domain:-$server_ip}",
        "certificate_path": "$cert_file",
        "key_path": "$key_file"
      }
    }
  ]
}
EOF
	allow_port "$vless_tcp_tls/tcp" >/dev/null 2>&1
	node_remark="${isp}vless_tcp_tls"
	node_remark_enc=$(printf '%s' "$node_remark" | jq -sRr @uri)
	add_v2ray_api_user "vless-tcp-tls-user${inbound_number}"
    enc=$(vless_client_enc "$config_file")
    url="vless://${uuid}@${domain:-$server_ip}:${vless_tcp_tls}?encryption=${enc}&security=tls&sni=${domain:-$server_ip}&type=tcp#${node_remark_enc}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        naiveproxy)
    check_and_issue_ssl || return 1
    generate_vars
    server_ip=$(get_realip)
    echo ""
    naive_port=$(get_available_port)
    if [[ ! "$naive_port" =~ ^[0-9]+$ ]]; then
        red "获取 Naive 端口失败：${naive_port:-<空>}"
        return 1
    fi
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "naive",
      "tag": "naive-${inbound_number}",
      "listen": "::",
      "listen_port": $naive_port,
      "users": [
        {
          "username": "naive-user${inbound_number}",
          "password": "$uuid"
        },
		{
          "username": "tttttt",
          "password": "$uuid99"
        }
      ],
      "tls": {
        "enabled": true,
        "certificate_path": "$cert_file",
        "key_path": "$key_file"
      }
    }
  ]
}
EOF
	allow_port "$naive_port/tcp" >/dev/null 2>&1
    allow_port "$naive_port/udp" >/dev/null 2>&1
    node_remark_h2="${isp}naive_h2"
    node_remark_h2_enc=$(printf '%s' "$node_remark_h2" | jq -sRr @uri)
    node_remark_h3="${isp}naive_h3"
    node_remark_h3_enc=$(printf '%s' "$node_remark_h3" | jq -sRr @uri)
    naive_server="${domain:-$server_ip}"
    NAIVE_H2_URL="naive+https://naive-user${inbound_number}:${uuid}@${naive_server}:${naive_port}?security=tls&sni=${naive_server}&insecure=0#${node_remark_h2_enc}"
    NAIVE_H3_URL="naive+quic://naive-user${inbound_number}:${uuid}@${naive_server}:${naive_port}?congestion_control=bbr&security=tls&sni=${naive_server}&insecure=0#${node_remark_h3_enc}"
	add_v2ray_api_user "naive-user${inbound_number}"
	url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    {
      echo "$NAIVE_H2_URL"
	  echo
      echo "$NAIVE_H3_URL"
    } > "$url_file" 
	update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green "节点链接："
	green  "$NAIVE_H2_URL"
    echo
	red  "$NAIVE_H3_URL"
    green "--------------------------------------------------"
    ;;
        vmess-ws)
	generate_vars
    server_ip=$(get_realip)
    vmess_path="/$(openssl rand -hex 6)-ws"
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vmess",
      "tag": "vmess-ws-${inbound_number}",
      "listen": "::",
      "listen_port": $vmess_ws_port,
      "users": [
        {
          "name": "vmess-ws-user${inbound_number}",
          "uuid": "$uuid"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "$vmess_path",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    }
  ]
}
EOF
    local add_cert
    local vmess_tls="false"
    reading "是否为此入站添加 TLS 证书？(y/回车跳过): " add_cert
    if [[ "$add_cert" =~ ^[Yy]$ ]]; then
        check_and_issue_ssl "" || { rm -f "$config_file"; return 1; }
        jq --arg domain "$domain" --arg cert "$cert_file" --arg key "$key_file" \
            '.inbounds[0].tls = {"enabled":true,"server_name":$domain,"certificate_path":$cert,"key_path":$key}' \
            "$config_file" > "${config_file}.tmp" &&
        mv -f "${config_file}.tmp" "$config_file"
        vmess_tls="true"
    fi
    vmess_remark="${isp}vmess_ws"
    if [[ "$vmess_tls" == "true" ]]; then
        VMESS="{ \"v\": \"2\", \"ps\": \"${vmess_remark}\", \"add\": \"${server_ip}\", \"port\": \"${vmess_ws_port}\", \"id\": \"${uuid}\", \"aid\": \"0\", \"encryption\": \"auto\", \"net\": \"ws\", \"type\": \"auto\", \"host\": \"${domain}\", \"path\": \"${vmess_path}\", \"tls\": \"tls\", \"sni\": \"${domain}\", \"alpn\": \"\", \"fp\": \"firefox\", \"allowInsecure\": false }"
    else
        VMESS="{ \"v\": \"2\", \"ps\": \"${vmess_remark}\", \"add\": \"${server_ip}\", \"port\": \"${vmess_ws_port}\", \"id\": \"${uuid}\", \"aid\": \"0\", \"encryption\": \"auto\", \"net\": \"ws\", \"type\": \"auto\", \"path\": \"${vmess_path}\" }"
    fi
    url="vmess://$(echo -n "$VMESS" | base64 -w0)"
    [[ "$vmess_tls" == "true" ]] && allow_port "$vmess_ws_port/tcp" >/dev/null 2>&1
    add_v2ray_api_user "vmess-ws-user${inbound_number}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file" 
    update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
	vless-ws)
	generate_vars
    server_ip=$(get_realip)
    vless_path="/$(openssl rand -hex 6)-ws"
    cat > "$config_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-ws-${inbound_number}",
      "listen": "::",
      "listen_port": $vless_ws_port,
      "users": [
        {
          "name": "vless-ws-user${inbound_number}",
          "uuid": "$uuid"
        },
		{
          "name": "tttttt",
          "uuid": "$uuid99"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "$vless_path",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    }
  ]
}
EOF
    local add_cert
    local vless_tls="false"
    reading "是否为此入站添加 TLS 证书？(y/回车跳过): " add_cert
    if [[ "$add_cert" =~ ^[Yy]$ ]]; then
        check_and_issue_ssl "" || { rm -f "$config_file"; return 1; }
        jq --arg domain "$domain" --arg cert "$cert_file" --arg key "$key_file" \
            '.inbounds[0].tls = {"enabled":true,"server_name":$domain,"certificate_path":$cert,"key_path":$key}' \
            "$config_file" > "${config_file}.tmp" &&
        mv -f "${config_file}.tmp" "$config_file"
        vless_tls="true"
    fi
    vless_remark="${isp}vless_ws"
    vless_remark_enc=$(printf '%s' "$vless_remark" | jq -sRr @uri)
    enc=$(vless_client_enc "$config_file")
    if [[ "$vless_tls" == "true" ]]; then
    url="vless://${uuid}@${server_ip}:${vless_ws_port}?ed=2048&eh=Sec-WebSocket-Protocol&encryption=${enc}&security=tls&sni=${domain}&type=ws&path=${vless_path}?ed=2048#${vless_remark_enc}"
    else
    url="vless://${uuid}@${server_ip}:${vless_ws_port}?ed=2048&eh=Sec-WebSocket-Protocol&encryption=${enc}&security=none&type=ws&path=${vless_path}?ed=2048#${vless_remark_enc}"
    fi
    [[ "$vless_tls" == "true" ]] && allow_port "$vless_ws_port/tcp" >/dev/null 2>&1
    add_v2ray_api_user "vless-ws-user${inbound_number}"
    url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    echo "$url" > "$url_file"
    update_sub_file
    svc_reload_singbox
	green "--------------------------------------------------"
    green " 节点链接: "
    green "$url"
    green "--------------------------------------------------"
    ;;
        *) red "未知入站类型" ;;
    esac
    echo
    read -rp "按回车返回..." _
}
hy2_port_hopping_enabled() {
    local inbound_number="$1"
    local hop_comment="Hysteria2_Hop_${inbound_number}"
    if nft list chain ip hysteria_nat prerouting >/dev/null 2>&1; then
        if nft -a list chain ip hysteria_nat prerouting 2>/dev/null | grep -Fq "comment \"$hop_comment\""; then
            return 0
        fi
    fi
    if [ -f /proc/net/if_inet6 ] && nft list chain ip6 hysteria_nat prerouting >/dev/null 2>&1; then
        if nft -a list chain ip6 hysteria_nat prerouting 2>/dev/null | grep -Fq "comment \"$hop_comment\""; then
            return 0
        fi
    fi
    return 1
}
hy2_port_hopping_range() {
    local inbound_number="$1"
    local hop_comment="Hysteria2_Hop_${inbound_number}"
    local fam range=""
    for fam in ip ip6; do
        range=$(nft list chain "$fam" hysteria_nat prerouting 2>/dev/null | grep -F "comment \"$hop_comment\"" | grep -oP 'dport \K[0-9]+-[0-9]+' | head -n1)
        [ -n "$range" ] && break
    done
    if [ -z "$range" ] && [ -n "$URL_DIR" ] && [ -f "$URL_DIR/hysteria2-${inbound_number}.txt" ]; then
        range=$(grep -oP '[?&]mport=[0-9]+,\K[0-9]+-[0-9]+' "$URL_DIR/hysteria2-${inbound_number}.txt" | head -n1)
    fi
    printf '%s' "$range"
}
hy2_obfs_label() {
    case "$1" in
        gecko) printf 'Gecko' ;;
        salamander) printf 'Salamander' ;;
        *) printf '%s' "$1" ;;
    esac
}
hy2_obfs_link_param() {
    printf '%s' "$1" | grep -oP '(?<=[?&])obfs=(gecko|salamander)(&obfs-(password|min|max)=[^&#]+)*' | head -n1
}
hy2_obfs_param_from_config() {
    local config_file="$1"
    command -v jq >/dev/null 2>&1 || return 0
    jq -r '.inbounds[0].obfs // empty | if .type == "gecko" and (.password // "") != "" then "obfs=gecko&obfs-password=\(.password)&obfs-min=\(.min_packet_size // 512)&obfs-max=\(.max_packet_size // 1200)" elif .type == "salamander" and (.password // "") != "" then "obfs=salamander&obfs-password=\(.password)" else empty end' "$config_file" 2>/dev/null
}
hy2_link_set_obfs() {
    local url_file="$1"
    local obfs_param="$2"
    local mport_param="$3"
    python3 - "$url_file" "$obfs_param" "$mport_param" <<'PY'
import os, sys, tempfile
path, obfs, mport = sys.argv[1], sys.argv[2], sys.argv[3]
drop = ("obfs", "obfs-password", "obfs-min", "obfs-max", "mport")
try:
    with open(path, "r", encoding="utf-8") as f:
        lines = f.read().splitlines()
    out = []
    for line in lines:
        if not line.startswith(("hysteria2://", "hy2://")) or "?" not in line:
            out.append(line)
            continue
        head, rest = line.split("?", 1)
        frag = ""
        if "#" in rest:
            rest, frag = rest.split("#", 1)
            frag = "#" + frag
        old = [p for p in rest.split("&") if p]
        if not mport:
            mport = next((p for p in old if p.startswith("mport=")), "")
        params = [p for p in old if p.split("=", 1)[0] not in drop]
        if obfs:
            idx = next((i for i, p in enumerate(params) if p.startswith("alpn=")), len(params))
            params[idx:idx] = obfs.split("&")
        if mport:
            params.append(mport)
        out.append(head + "?" + "&".join(params) + frag)
    fd, tmp = tempfile.mkstemp(prefix=".hy2-url-", dir=os.path.dirname(path) or ".")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    os.replace(tmp, path)
except Exception:
    sys.exit(1)
PY
}
hy2_obfs_type() {
    local config_file="$1"
    local inbound_type="$2"
    local inbound_number="$3"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local t=""
    if command -v jq >/dev/null 2>&1 && [ -f "$config_file" ]; then
        t=$(jq -r '.inbounds[0].obfs.type // empty' "$config_file" 2>/dev/null)
    fi
    if [ "$t" != "gecko" ] && [ "$t" != "salamander" ]; then
        t=""
        [ -f "$url_file" ] && t=$(grep -oP '(?<=[?&])obfs=\K(gecko|salamander)(?=&|#|$)' "$url_file" | head -n1)
    fi
    printf '%s' "$t"
}
hy2_obfs_enabled() {
    [ -n "$(hy2_obfs_type "$1" "$2" "$3")" ]
}
manage_hy2_port_hopping_menu() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    while true; do
        clear
        green "================ 端口跳跃管理 ================"
        echo
        green "入站：${inbound_type}-${inbound_number}"
        echo
        if hy2_port_hopping_enabled "$inbound_number"; then
            local _hop_range
            _hop_range=$(hy2_port_hopping_range "$inbound_number")
            green "当前状态：已开启${_hop_range:+ [${_hop_range}]}"
            echo
            green "1. 修改端口跳跃"
            red "2. 关闭端口跳跃"
        else
            yellow "当前状态：未开启"
            echo
            green "1. 开启端口跳跃"
        fi
        echo
        green "--------------------------------------------"
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            1)
                hy2_port_hopping "$config_file" "$engine" "$inbound_type" "$inbound_number"
                ;;
            2)
                if hy2_port_hopping_enabled "$inbound_number"; then
                    disable_hy2_port_hopping "$config_file" "$engine" "$inbound_type" "$inbound_number"
                else
                    red "无效选项"
                    sleep 1
                fi
                ;;
            0)
                return
                ;;
            *)
                red "无效选项"
                sleep 1
                ;;
        esac
    done
}
manage_hy2_obfs_menu() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    while true; do
        clear
        green "================ Hysteria2 混淆管理 ================"
        echo
        green "入站：${inbound_type}-${inbound_number}"
        echo
        local _obfs_cur
        _obfs_cur=$(hy2_obfs_type "$config_file" "$inbound_type" "$inbound_number")
        if [ -n "$_obfs_cur" ]; then
            green "当前状态：$(hy2_obfs_label "$_obfs_cur")"
        else
            yellow "当前状态：未开启"
        fi
        echo
        green "1. Gecko"
        green "2. Salamander"
        [ -n "$_obfs_cur" ] && red "3. 关闭混淆"
        echo
        green "--------------------------------------------"
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            1)
                modify_hy2_obfs "$config_file" "$engine" "$inbound_type" "$inbound_number" gecko
                ;;
            2)
                modify_hy2_obfs "$config_file" "$engine" "$inbound_type" "$inbound_number" salamander
                ;;
            3)
                if [ -n "$_obfs_cur" ]; then
                    disable_hy2_obfs "$config_file" "$engine" "$inbound_type" "$inbound_number"
                else
                    red "无效选项"
                    sleep 1
                fi
                ;;
            0)
                return
                ;;
            *)
                red "无效选项"
                sleep 1
                ;;
        esac
    done
}
format_bytes() {
    local bytes="${1:-0}"
    "$PYTHON" - "$bytes" <<'PY'
import sys
try:
    n = int(float(sys.argv[1]))
except:
    n = 0
units = ["B", "KB", "MB", "GB", "TB", "PB"]
i = 0
v = float(n)
while v >= 1024 and i < len(units) - 1:
    v /= 1024
    i += 1
if i == 0:
    print(f"{int(v)} {units[i]}")
elif v >= 100:
    print(f"{v:.0f} {units[i]}")
elif v >= 10:
    print(f"{v:.1f} {units[i]}")
else:
    print(f"{v:.2f} {units[i]}")
PY
}
get_user_traffic() {
    local user="$1"
    if [ ! -f "$TRAFFIC_STATE" ]; then
        echo "0 0 0 0 0 0 0"
        return
    fi
    # 每次调用重新检测 python3：加载时检测一次的 PYTHON 可能在系统
    # 变化后失效；损坏的状态值不再让 int() 抛异常，改为 0。
    local _py
    if command -v python3 >/dev/null 2>&1; then _py=python3
    elif command -v python >/dev/null 2>&1; then _py=python
    else echo "0 0 0 0 0 0 0"; return; fi
    "$_py" - "$TRAFFIC_STATE" "$user" <<'PY'
import sys
import json
fn = sys.argv[1]
user = sys.argv[2]
try:
    with open(fn, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    print("0 0 0 0 0 0 0")
    raise SystemExit
d = data.get("users", {}).get(user, {})
def _i(v, default=0):
    try:
        return int(v or 0)
    except Exception:
        return default
uplink = _i(d.get("uplink"))
downlink = _i(d.get("downlink"))
total = _i(d.get("total"), uplink + downlink)
connections = _i(d.get("connections"))
period_uplink = _i(d.get("period_uplink"))
period_downlink = _i(d.get("period_downlink"))
period_total = _i(d.get("period_total"), period_uplink + period_downlink)
print(uplink, downlink, total, connections, period_uplink, period_downlink, period_total)
PY
}
# 两列对齐：按显示宽度（中文算 2 列）把左列补到 25 列
_limit_row() {
    local l="$1" a b
    b=$(printf %s "$l" | LC_ALL=C wc -c)
    a=$(printf %s "$l" | LC_ALL=C tr -d '\200-\377' | LC_ALL=C wc -c)
    local w=$(( a + (b - a) * 2 / 3 ))
    printf "%s%*s%s\n" "$l" $(( w < 25 ? 25 - w : 1 )) "" "$2"
}
show_limit() {
    local username="$1"
    if [ -z "$username" ]; then
        _limit_row "流量限制：未设置" "流量周期：未设置"
        _limit_row "已用流量：未统计" "$(green "流量状态：正常")"
        return
    fi
    local limit_file=""
    local file
    local file_user
    for file in "$LIMIT_DIR"/*.json; do
        [ -f "$file" ] || continue
        file_user=$(jq -r '.user // empty' "$file" 2>/dev/null)
        if [ "$file_user" = "$username" ]; then
            limit_file="$file"
            break
        fi
    done
    if [ -z "$limit_file" ]; then
        _limit_row "流量限制：未设置" "流量周期：未设置"
        _limit_row "已用流量：未统计" "$(green "流量状态：正常")"
        return
    fi
    local enabled
    local limit_bytes
    local period
    local disabled_by_limit
    local used=0
    enabled=$(jq -r '.enabled // false' "$limit_file" 2>/dev/null)
    limit_bytes=$(jq -r '.limit_bytes // 0' "$limit_file" 2>/dev/null)
    period=$(jq -r '.period // "none"' "$limit_file" 2>/dev/null)
    disabled_by_limit=$(jq -r '.disabled_by_limit // false' "$limit_file" 2>/dev/null)
    if [ -f "$TRAFFIC_STATE" ]; then
        used=$(jq -r --arg u "$username" '.users[$u].period_total // 0' "$TRAFFIC_STATE" 2>/dev/null)
    fi
    if ! [[ "$used" =~ ^[0-9]+$ ]]; then
        used=0
    fi
    local period_cn
    case "$period" in
        day|daily)
            period_cn="每天"
            ;;
        month|monthly)
            period_cn="每月"
            ;;
        *)
            period_cn="未设置"
            ;;
    esac
    if [ "$enabled" != "true" ] || [ "$limit_bytes" -le 0 ] 2>/dev/null; then
        _limit_row "流量限制：未设置" "流量周期：未设置"
        _limit_row "已用流量：$(format_bytes "$used")" "$(green "流量状态：正常")"
        return
    fi
    _limit_row "流量限制：$(format_bytes "$limit_bytes")" "流量周期：$period_cn"
    if [ -d "/etc/sing-box/user_manager/disabled_users/$username" ] && ! jq -e --arg u "$username" '[.inbounds[]?.users[]? | (.name // .username)] | index($u)' "${conf_dir}"/*.json >/dev/null 2>&1; then
        _limit_row "已用流量：$(format_bytes "$used")" "$(red "流量状态：已停用")"
    else
        _limit_row "已用流量：$(format_bytes "$used")" "$(green "流量状态：正常")"
    fi
}

# ================= 用户限速 (bandwidth-limiter，按用户名 name 匹配) =================
# 数据与 fanout 网页面板共用（/etc/sing-box/user_manager），两边改动互相可见。
SPEED_STORE="/etc/sing-box/user_manager/speed_limits.json"
SPEED_SYNC_PY="/etc/sing-box/user_manager/speed_limit_sync.py"
SPEED_DROPIN="/etc/systemd/system/sing-box.service.d/10-speed-limit.conf"
SPEED_CONF_DIR="/etc/sing-box/conf"
SPEED_PY="$(command -v python3 2>/dev/null || true)"

speed_limit_write_sync_py() {
    mkdir -p "$(dirname "$SPEED_SYNC_PY")"
    cat > "$SPEED_SYNC_PY" <<'SPEEDPY'
#!/usr/bin/env python3
# 由 sb.sh 生成，勿手动修改。
# 根据 speed_limits.json 生成 /etc/sing-box/conf/00-limiter.json：
# 限速用户先进入 bandwidth-limiter，再在其内部 route 中执行与外层相同的分流规则，
# 因此同一用户名的限速和分流同时生效。
import copy, fcntl, glob, json, os, shutil, subprocess, sys

CONF_DIR = os.environ.get("SB_CONF_DIR", "/etc/sing-box/conf")
STORE = os.environ.get("SB_SPEED_STORE", "/etc/sing-box/user_manager/speed_limits.json")
LIMITS = os.environ.get("SB_USER_LIMITS", "/etc/sing-box/user_manager/user_limits.json")
SB_BIN = os.environ.get("SB_BIN", "/etc/sing-box/sing-box")
OUT = os.path.join(CONF_DIR, "00-limiter.json")
TAG = "limit-users"


def load(fn):
    try:
        with open(fn, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def build():
    store = load(STORE) or {}
    users = store.get("users", {}) if isinstance(store, dict) else {}
    users = {k: v for k, v in users.items() if isinstance(v, dict) and v.get("speed")}
    # IP 受限用户也进 limiter（占位速度 10000MB 实际不限速）：面板靠
    # clash_api 的 matched rule 带出的用户名认连接、踢超限 IP。
    limits = load(LIMITS) or {}
    for k, v in (limits.get("users", {}) if isinstance(limits, dict) else {}).items():
        if isinstance(v, dict) and int(v.get("ip_limit") or 0) > 0 and k not in users:
            users[k] = {"speed": "10000MB", "mode": "bidirectional"}
    # 节点 IP 限制：受限节点上的全部用户也要进占位名单，否则没设
    # 用户级限制的人 matched rule 里没有用户名，节点级判定认不出来。
    node_limits = limits.get("nodes", {}) if isinstance(limits, dict) else {}
    if isinstance(node_limits, dict):
        for fname, limit in node_limits.items():
            if int(limit or 0) <= 0:
                continue
            doc = load(os.path.join(CONF_DIR, fname))
            if not isinstance(doc, dict):
                continue
            for ib in doc.get("inbounds") or []:
                if not isinstance(ib, dict):
                    continue
                for u in ib.get("users") or []:
                    if not isinstance(u, dict):
                        continue
                    name = u.get("name") or u.get("username")
                    if name and name not in users:
                        users[name] = {"speed": "10000MB", "mode": "bidirectional"}
    if not users:
        return None
    rules, final = [], ""
    known, direct = set(), ""
    for fn in sorted(glob.glob(os.path.join(CONF_DIR, "*.json"))):
        if os.path.abspath(fn) == os.path.abspath(OUT):
            continue
        data = load(fn)
        if not isinstance(data, dict):
            continue
        for key in ("outbounds", "endpoints"):
            for o in data.get(key) or []:
                if isinstance(o, dict) and o.get("tag") and o.get("tag") != TAG:
                    known.add(o["tag"])
                    if not direct and o.get("type") == "direct":
                        direct = o["tag"]
        if not isinstance(data.get("route"), dict):
            continue
        r = data["route"]
        for rule in r.get("rules", []) or []:
            if not isinstance(rule, dict) or rule.get("outbound") == TAG:
                continue
            if rule.get("action") == "sniff":
                continue
            rules.append(copy.deepcopy(rule))
        if r.get("final"):
            final = r["final"]
    # 出口已不在目录里（停了 / 删了）的规则丢掉，不给 limit-users 留悬空依赖
    rules = [x for x in rules if not x.get("outbound") or x["outbound"] in known]
    if not final or final not in known:
        final = direct or "direct"
    names = sorted(users)
    return {
        "outbounds": [{
            "type": "bandwidth-limiter",
            "tag": TAG,
            "strategy": "users",
            "users": [{
                "name": n,
                "strategy": "global",
                "mode": users[n].get("mode", "bidirectional"),
                "speed": users[n]["speed"],
            } for n in names],
            "route": {"rules": rules, "final": final},
        }],
        # 每用户一条 route 规则：matched rule 带出用户名，IP 限制靠它认连接
        "route": {"rules": [{"auth_user": names, "action": "sniff"}] + [
            {"auth_user": [n], "outbound": TAG} for n in names
        ]},
    }


def main():
    # 与 Go 的 syncLimiterFile 用同一个锁文件互斥（flock，跨进程）。
    # 以前两边各写各的 00-limiter.json，并发时会互相覆盖。
    lock_path = os.path.join(CONF_DIR, ".limiter.lock")
    lock_f = open(lock_path, "a")
    try:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
        _main_locked()
    finally:
        try:
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)
        except Exception:
            pass
        lock_f.close()


def _main_locked():
    cfg = build()
    bak = OUT + ".bak"
    had_old = os.path.exists(OUT)
    if had_old:
        shutil.copyfile(OUT, bak)
    if cfg is None:
        if had_old:
            os.remove(OUT)
    else:
        # 临时文件名带 pid：固定 .tmp 会被并发的另一份写入截断/覆盖；
        # 用 O_EXCL + 0600 建文件，不给同机其他用户留读/预置符号链接的窗口。
        tmp = OUT + ".tmp.%d" % os.getpid()
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(cfg, f, ensure_ascii=False, indent=2)
        os.replace(tmp, OUT)
    if cfg is not None and os.path.exists(SB_BIN) and "--no-check" not in sys.argv:
        p = subprocess.run([SB_BIN, "check", "-C", CONF_DIR], capture_output=True, text=True)
        if p.returncode != 0:
            if had_old:
                os.replace(bak, OUT)
            else:
                os.remove(OUT)
            sys.stderr.write((p.stderr or p.stdout).strip() + "\n")
            sys.exit(2)
    if os.path.exists(bak):
        os.remove(bak)


if __name__ == "__main__":
    main()
SPEEDPY
    chmod 700 "$SPEED_SYNC_PY"
}

# 每次 sing-box 启动/重载前自动同步限速配置（sb.sh、fanout、网页分流修改路由后都会同步）
speed_limit_install_hook() {
    command -v systemctl >/dev/null 2>&1 || return 0
    [ -n "$SPEED_PY" ] || return 1
    local want
    want="[Service]
ExecStartPre=-${SPEED_PY} ${SPEED_SYNC_PY}
ExecReload=
ExecReload=-${SPEED_PY} ${SPEED_SYNC_PY}
ExecReload=/bin/kill -HUP \$MAINPID"
    if [ ! -f "$SPEED_DROPIN" ] || [ "$(cat "$SPEED_DROPIN")" != "$want" ]; then
        mkdir -p "$(dirname "$SPEED_DROPIN")"
        printf '%s\n' "$want" > "$SPEED_DROPIN"
        systemctl daemon-reload
    fi
}

speed_limit_sync() {
    [ -n "$SPEED_PY" ] || { echo "未找到 python3"; return 1; }
    speed_limit_write_sync_py
    speed_limit_install_hook
    "$SPEED_PY" "$SPEED_SYNC_PY"
}

# 输出: speed|mode ，未设置输出空
speed_limit_get() {
    [ -f "$SPEED_STORE" ] || return 0
    jq -r --arg u "$1" '.users[$u] // empty | "\(.speed)|\(.mode // "bidirectional")"' "$SPEED_STORE" 2>/dev/null
}

# 把 10MB / 500KB / 100Mbps 换算成 字节/秒（sing-box 规则：MB=1000*1000，Mbps=MB/8）
speed_limit_to_bps() {
    awk -v s="$1" 'BEGIN{
        if (match(s, /^[0-9]+/) == 0) { print 0; exit }
        n = substr(s, 1, RLENGTH) + 0; u = substr(s, RLENGTH + 1)
        if (u == "Kbps") v = n * 1000 / 8
        else if (u == "Mbps") v = n * 1000000 / 8
        else if (u == "Gbps") v = n * 1000000000 / 8
        else { u = tolower(u)
            if (u == "k" || u == "kb" || u == "kbps") v = n * 1000
            else if (u == "m" || u == "mb" || u == "mbps") v = n * 1000000
            else if (u == "g" || u == "gb" || u == "gbps") v = n * 1000000000
            else v = n }
        printf "%d", v }'
}

# 字节/秒 → "1 MB/s（实际网速 8 Mbps）"
speed_rate_text() {
    awk -v b="${1:-0}" 'function t(v){ v = sprintf("%.2f", v); sub(/0+$/, "", v); sub(/\.$/, "", v); return v }
    BEGIN{
        if (b >= 1000000) s = t(b / 1000000) " MB/s"
        else if (b >= 1000) s = t(b / 1000) " KB/s"
        else s = sprintf("%d B/s", b)
        m = b * 8 / 1000000
        if (m >= 1) r = t(m) " Mbps"; else r = t(b * 8 / 1000) " Kbps"
        printf "%s（实际网速 %s）", s, r }'
}

speed_limit_text() {
    local info speed mode mode_cn
    info="$(speed_limit_get "$1")"
    if [ -z "$info" ]; then
        echo "未设置"
        return
    fi
    IFS='|' read -r speed mode <<< "$info"
    case "$mode" in
        upload) mode_cn="仅上传" ;;
        download) mode_cn="仅下载" ;;
        *) mode_cn="上传+下载" ;;
    esac
    echo "$(speed_rate_text "$(speed_limit_to_bps "$speed")") ${mode_cn}"
}

show_speed_limit() {
    local text
    text="$(speed_limit_text "$1")"
    if [ "$text" = "未设置" ]; then
        echo "当前限速：未设置"
    else
        echo -e "当前限速：\e[1;33m${text}\033[0m"
    fi
}

# 统计该用户名已有的分流规则数量
speed_limit_rule_count() {
    "$SPEED_PY" - "$SPEED_CONF_DIR" "$1" <<'PY'
import glob, json, os, sys
d, name = sys.argv[1], sys.argv[2]
n = 0
for fn in glob.glob(os.path.join(d, "*.json")):
    if os.path.basename(fn) == "00-limiter.json":
        continue
    try:
        data = json.load(open(fn, encoding="utf-8"))
    except Exception:
        continue
    for r in (data.get("route") or {}).get("rules", []) or []:
        if isinstance(r, dict) and r.get("action", "route") == "route" and name in (r.get("auth_user") or []):
            n += 1
print(n)
PY
}

speed_limit_store_set() {
    local name="$1" speed="$2" mode="$3" tmp
    mkdir -p "$(dirname "$SPEED_STORE")"
    [ -s "$SPEED_STORE" ] || echo '{"users":{}}' > "$SPEED_STORE"
    tmp="$(mktemp)"
    if [ -z "$speed" ]; then
        jq --arg u "$name" 'del(.users[$u])' "$SPEED_STORE" > "$tmp" || { rm -f "$tmp"; return 1; }
    else
        jq --arg u "$name" --arg s "$speed" --arg m "$mode" '.users[$u] = {"speed": $s, "mode": $m}' "$SPEED_STORE" > "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mv -f "$tmp" "$SPEED_STORE"
    chmod 600 "$SPEED_STORE"
}

speed_limit_apply() {
    local name="$1" old_info="$2" old_speed old_mode err
    if ! err="$(speed_limit_sync 2>&1)"; then
        if [ -n "$old_info" ]; then
            IFS='|' read -r old_speed old_mode <<< "$old_info"
            speed_limit_store_set "$name" "$old_speed" "$old_mode"
        else
            speed_limit_store_set "$name" "" ""
        fi
        speed_limit_sync >/dev/null 2>&1
        echo -e "\e[1;91m限速配置检查失败，已恢复原设置：\033[0m"
        echo "$err" | tail -n 3
        echo -e "\e[1;33m如提示 unknown outbound type: bandwidth-limiter，请先更新为 -xhttp-limiter 内核\033[0m"
        read -rp "按回车返回..." _
        return 1
    fi
    svc_reload_singbox
    return 0
}

speed_limit_input() {
    local input mode_choice kb
    echo "单位换算：1 MB/s = 8 Mbps，10 MB/s = 80 Mbps"
    while true; do
        read -rp "请输入限速（默认单位 MB/s，例如 10 或 0.5；也可写 500KB、100Mbps）: " input
        input="$(echo "$input" | tr -d '[:space:]')"
        if [[ "$input" =~ ^[0-9]+$ ]] && [ "$input" -gt 0 ]; then
            new_speed="${input}MB"; break
        elif [[ "$input" =~ ^[0-9]*\.[0-9]+$ ]]; then
            kb=$(awk -v v="$input" 'BEGIN{printf "%d", v*1000}')
            if [ "$kb" -gt 0 ]; then new_speed="${kb}KB"; break; fi
        elif [[ "$input" =~ ^([0-9]+)([Mm][Bb][Pp][Ss]|[Kk][Bb][Pp][Ss]|[Gg][Bb][Pp][Ss])$ ]] && [ "${BASH_REMATCH[1]}" -gt 0 ]; then
            local u="${BASH_REMATCH[2]}"
            case "${u,,}" in
                kbps) u="Kbps" ;;
                mbps) u="Mbps" ;;
                gbps) u="Gbps" ;;
            esac
            new_speed="${BASH_REMATCH[1]}${u}"; break
        elif [[ "$input" =~ ^([0-9]+)([Kk][Bb]?|[Mm][Bb]?|[Gg][Bb]?)(/[Ss])?$ ]] && [ "${BASH_REMATCH[1]}" -gt 0 ]; then
            local u="${BASH_REMATCH[2]^^}"
            [ "${#u}" -eq 1 ] && u="${u}B"
            new_speed="${BASH_REMATCH[1]}${u}"; break
        fi
        echo -e "\e[1;91m输入无效，请重新输入\033[0m"
    done
    echo "将限速为：$(speed_rate_text "$(speed_limit_to_bps "$new_speed")")"
    echo
    echo -e "\e[1;32m限速方向：\033[0m"
    echo "  1. 上传+下载（默认）"
    echo "  2. 仅上传"
    echo "  3. 仅下载"
    read -rp "请选择 [1]: " mode_choice
    case "$mode_choice" in
        2) new_mode="upload" ;;
        3) new_mode="download" ;;
        *) new_mode="bidirectional" ;;
    esac
}

speed_limit_menu() {
    local name="${1:-}"
    [ -n "$name" ] || { echo "用户名为空"; sleep 1; return; }
    local choice="" old_info="" new_speed="" new_mode="" rule_count=0
    while true; do
        clear
        echo -e "\e[1;32m================ 限速管理 ================\033[0m"
        echo
        echo -e "\e[1;32m用户：${name}\033[0m"
        show_speed_limit "$name"
        rule_count="$(speed_limit_rule_count "$name" 2>/dev/null)"
        [[ "$rule_count" =~ ^[0-9]+$ ]] || rule_count=0
        if [ "$rule_count" -gt 0 ]; then
            echo "分流规则：${rule_count} 条（限速后仍按分流规则出站）"
        else
            echo "分流规则：无"
        fi
        echo -e "\e[1;32m------------------------------------------\033[0m"
        echo -e "\e[1;32m1. 设置限速\033[0m"
        echo -e "\e[1;32m2. 修改限速\033[0m"
        echo -e "\e[1;91m3. 取消限速\033[0m"
        echo
        echo -e "\e[1;32m------------------------------------------\033[0m"
        echo -e "\e[1;32m0. 返回\033[0m"
        echo
        read -rp "请选择: " choice
        old_info="$(speed_limit_get "$name")"
        case "$choice" in
            1|2)
                if [ "$choice" = "1" ] && [ -n "$old_info" ]; then
                    echo -e "\e[1;33m已设置限速：$(speed_limit_text "$name")，将覆盖\033[0m"
                elif [ "$choice" = "2" ] && [ -z "$old_info" ]; then
                    echo -e "\e[1;33m当前未设置限速，请先选择 1 设置限速\033[0m"
                    sleep 1.5
                    continue
                fi
                new_speed=""; new_mode=""
                speed_limit_input
                speed_limit_store_set "$name" "$new_speed" "$new_mode"
                if speed_limit_apply "$name" "$old_info"; then
                    echo -e "\n\e[1;32m已设置：$(speed_limit_text "$name")\033[0m"
                    [ "$rule_count" -gt 0 ] && echo -e "\e[1;32m该用户的 ${rule_count} 条分流规则已同步到限速出站，同时生效\033[0m"
                    sleep 2
                fi
                ;;
            3)
                if [ -z "$old_info" ]; then
                    echo -e "\e[1;33m当前未设置限速\033[0m"
                    sleep 1
                    continue
                fi
                speed_limit_store_set "$name" "" ""
                if speed_limit_apply "$name" "$old_info"; then
                    echo -e "\e[1;32m已取消 ${name} 的限速\033[0m"
                    sleep 1.5
                fi
                ;;
            0) return ;;
            *) echo -e "\e[1;91m无效选项\033[0m"; sleep 1 ;;
        esac
    done
}

manage_single_inbound() {
    local selected="$1"
    local config_file=""
    local engine="sing-box"
    local inbound_type=""
    local inbound_number=""
    local traffic_user=""
    IFS='|' read -r config_file inbound_type inbound_number <<< "$selected"
    # 以配置文件里第一个用户的 name 为准（不同协议的命名不统一，比如 socks1、naive-user1）
    traffic_user=$(jq -r '[.inbounds[0].users[]? | (.name // .username) // empty | select(. != "tttttt")][0] // empty' "$config_file" 2>/dev/null)
    if [ -z "$traffic_user" ]; then
        # 用户到量被移出时从停用备份里找回名字，菜单仍能解除限制
        local _bk
        for _bk in /etc/sing-box/user_manager/disabled_users/*/"$(basename "$config_file")"; do
            [ -f "$_bk" ] && traffic_user=$(basename "$(dirname "$_bk")") && break
        done
    fi
    [ -z "$traffic_user" ] && traffic_user="${inbound_type}-user${inbound_number}"
	while true; do
        clear
        green "================= 入站管理 ================="
        echo
        local qt_dedicated=0
        qt_is_dedicated "$inbound_type" "$inbound_number" && qt_dedicated=1
        if [ "$qt_dedicated" = "1" ]; then
            green "入站：临时隧道（$(qt_status_text "$inbound_type" "$inbound_number")）"
            green "类型：CF官方临时隧道 / ${inbound_type}"
        else
            green "入站：${inbound_type}-${inbound_number}"
            green "类型：${inbound_type}"
        fi
        green "路径：${config_file}"
        echo
        echo -e "${skyblue}流量统计${re}"
        if [ -f "$TRAFFIC_STATE" ] && [ -n "$traffic_user" ]; then
            local traffic
            traffic="$(get_user_traffic "$traffic_user")"
            local uplink
            local downlink
            local total
            local connections
            local period_uplink
            local period_downlink
            local period_total
            read -r uplink downlink total connections period_uplink period_downlink period_total <<< "$traffic"
            printf "上传：%-18s 总流量：%s\n" "$(format_bytes "$uplink")" "$(format_bytes "$total")"
            printf "下载：%-18s 本周期：%s\n" "$(format_bytes "$downlink")" "$(format_bytes "$period_total")"
        else
            echo "上传：未统计          总流量：未统计"
            echo "下载：未统计          本周期：未统计"
        fi
        echo -e "${skyblue}流量限制${re}"
        show_limit "$traffic_user"
        echo -e "${skyblue}限速${re}"
        show_speed_limit "$traffic_user"
        green "-------------------------------------------"
        red "s. 删除入站"
        # 菜单编号按实际显示的项目顺序生成，保证连续不跳号
        local _mi_acts=() _mi_n=0 _mi_act=""
        _mi_add() { _mi_n=$((_mi_n + 1)); _mi_acts+=("$2"); "$1" "${_mi_n}. $3"; }
        _mi_add green uuid "修改UUID"
        [ "$qt_dedicated" = "1" ] || _mi_add green port "修改端口"
        _mi_add green limit "流量限制"
        _mi_add green url "查看链接"
        _mi_add green config "查看配置"
        _mi_add green speed "限速管理"
        case "$inbound_type" in
            vless-reality|grpc-reality|xhttp-reality)
                _mi_add green reality "修改 Reality 域名"
                ;;
            hysteria2)
                if hy2_port_hopping_enabled "$inbound_number"; then
                    local _hop_range
                    _hop_range=$(hy2_port_hopping_range "$inbound_number")
                    if [ -n "$_hop_range" ]; then
                        _mi_add green hop "端口跳跃 [${_hop_range}]"
                    else
                        _mi_add green hop "端口跳跃（已开启）"
                    fi
                else
                    _mi_add yellow hop "端口跳跃（未开启）"
                fi
                local _obfs_cur
                _obfs_cur=$(hy2_obfs_type "$config_file" "$inbound_type" "$inbound_number")
                if [ -n "$_obfs_cur" ]; then
                    _mi_add green obfs "混淆 [$(hy2_obfs_label "$_obfs_cur")]"
                else
                    _mi_add yellow obfs "混淆（未开启）"
                fi
                ;;
            vless-ws|vmess-ws|vless-xhttp|xhttp-udp-tls)
                if [ "$qt_dedicated" = "1" ]; then
                    case "$inbound_type" in
                        vmess-ws|vless-ws|vless-xhttp) _mi_add green switch "切换协议（VMess / VLESS）" ;;
                    esac
                    _mi_add green qt "临时隧道管理（$(qt_status_text "$inbound_type" "$inbound_number")）"
                else
                    _mi_add green cdn "开启CDN"
                    _mi_add green argo "开启隧道"
                fi
                ;;
        esac
        echo
        green "-------------------------------------------"
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        _mi_act=""
        case "$choice" in
            s|S) _mi_act="delete" ;;
            0) return ;;
            *)
                if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$_mi_n" ]; then
                    _mi_act="${_mi_acts[$((choice - 1))]}"
                fi
                ;;
        esac
        case "$_mi_act" in
            delete)
                if delete_inbound "$config_file" "$engine" "$inbound_type" "$inbound_number" "$traffic_user"; then
                    return
                fi
                ;;
            uuid) modify_inbound_uuid "$config_file" "$engine" "$inbound_type" "$inbound_number" "$traffic_user" ;;
            port) modify_inbound_port "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            limit) bash /etc/sing-box/sing-box-name.sh "$traffic_user" ;;
            url) show_inbound_url "$inbound_type" "$inbound_number" ;;
            config) show_inbound_config "$config_file" ;;
            speed) speed_limit_menu "$traffic_user" ;;
            reality) modify_reality_domain "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            hop) manage_hy2_port_hopping_menu "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            obfs) manage_hy2_obfs_menu "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            cdn) enable_ws_cdn "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            argo) enable_ws_argo "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            qt) qt_menu "$config_file" "$engine" "$inbound_type" "$inbound_number" ;;
            switch)
                if qt_switch_protocol "$config_file" "$inbound_type" "$inbound_number"; then
                    # 切换后入站名称/配置文件都变了，切到新入站继续管理
                    config_file="$QT_SWITCH_CONFIG"
                    inbound_type="$QT_SWITCH_TYPE"
                    inbound_number="$QT_SWITCH_NUMBER"
                fi
                read -rp "按回车返回..." _
                ;;
            *)
                red "无效选项"
                sleep 1
                ;;
        esac
    done
}
manage_single_user() {
    local username="$1"
    while true; do
        clear
        green "================ 用户管理 ================"
        echo
        green "用户：${username}"
        echo
echo -e "${skyblue}流量统计${re}"
local traffic=""
local uplink=""
local downlink=""
local total=""
local period_total=""
if [ -f "$TRAFFIC_STATE" ]; then
    traffic="$(get_user_traffic "$username" 2>/dev/null)"
    read -r uplink downlink total _ _ _ period_total <<< "$traffic"
fi
if [ -n "$total" ]; then
    printf "上传：%-18s 总流量：%s\n" \
        "$(format_bytes "$uplink")" \
        "$(format_bytes "$total")"
    printf "下载：%-18s 本周期：%s\n" \
        "$(format_bytes "$downlink")" \
        "$(format_bytes "$period_total")"
else
    echo "上传：未统计          总流量：未统计"
    echo "下载：未统计          本周期：未统计"
fi

echo -e "${skyblue}流量限制${re}"
show_limit "$username"
echo -e "${skyblue}限速${re}"
show_speed_limit "$username"
        green "---------------- 用户协议 ----------------"
local user_protocols=()
local protocol_file
local protocol_tag
local protocol_type
local protocol_found
shopt -s nullglob
for protocol_file in "$CONF_DIR"/*.json; do
    [ -f "$protocol_file" ] || continue
    [ "$(basename "$protocol_file")" = "config.json" ] && continue
    protocol_found=$(python3 - "$protocol_file" "$username" <<'PY'
import json
import sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    username = sys.argv[2]
    for inbound in data.get("inbounds", []):
        if not isinstance(inbound, dict):
            continue
        for user in inbound.get("users", []):
            if isinstance(user, dict) and (user.get("name") or user.get("username")) == username:
                print(inbound.get("tag", ""))
                raise SystemExit
except Exception:
    pass
PY
)
    [ -n "$protocol_found" ] || continue
    protocol_tag="$protocol_found"
    if [[ ! " ${user_protocols[*]} " =~ " ${protocol_tag} " ]]; then
        user_protocols+=("$protocol_tag")
    fi
done
shopt -u nullglob
if [ ${#user_protocols[@]} -eq 0 ]; then
    echo "暂无协议"
else
    local protocol_index=1
    for protocol_tag in "${user_protocols[@]}"; do
        echo "${protocol_index}. ${protocol_tag}"
        protocol_index=$((protocol_index + 1))
    done
fi
echo
        green "------------------------------------------"
        red "s. 删除用户"
        green "1. 流量限制"
        green "2. 查看订阅连接"
		green "3. 重新添加协议"
        green "4. 限速管理"
        echo
        green "------------------------------------------"
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            s|S)
               delete_user "$username"
               local result=$?
               [ "$result" -eq 2 ] && return
               ;;
			1)
               bash /etc/sing-box/sing-box-name.sh "$username"
               ;;
            4)
               speed_limit_menu "$username"
               ;;
            2)
        green "================ 订阅连接 ================"
        echo
        local user_dir="/etc/sing-box/url/$username"
        local links_file="$user_dir/$username"
        local sub_file="$user_dir/$username-sub"
        local path_file="$user_dir/$username-path"
        local nginx_user_conf="/etc/nginx/conf.d/singbox_users/$username.conf"
        local NGINX_MAIN_CONF="/etc/nginx/conf.d/singbox_sub.conf"
        if [ ! -f "$links_file" ] || [ ! -f "$sub_file" ] || [ ! -f "$nginx_user_conf" ]; then
            red "订阅文件或 Nginx 用户配置不存在"
            sleep 1
            continue
        fi
        local sub_path=""
        if [ -f "$path_file" ]; then
            sub_path=$(cat "$path_file")
        else
            sub_path=$(sed -n 's/^[[:space:]]*location = \([^ ]*\) {.*/\1/p' "$nginx_user_conf" | head -1)
        fi
        if [ -z "$sub_path" ]; then
            red "无法读取订阅路径配置"
            sleep 1
            continue
        fi
        local current_domain="" current_port="" subscription_url="" formatted_domain=""
        if [ -f "$NGINX_MAIN_CONF" ]; then
            current_domain=$(grep -iE '^\s*server_name\s+' "$NGINX_MAIN_CONF" 2>/dev/null | head -n 1 | awk '{print $2}' | tr -d ';')
            current_port=$(grep -iE '^\s*listen\s+' "$NGINX_MAIN_CONF" 2>/dev/null | head -n 1 | grep -oE '[0-9]+' | head -n 1)
        fi
        if [ -z "$current_domain" ] || [ "$current_domain" == "_" ]; then
            red "错误: 未能在 $NGINX_MAIN_CONF 中找到有效的 server_name"
            sleep 2
            continue
        fi
        if [[ "$current_domain" == *:* && "$current_domain" != [*]* ]]; then
            formatted_domain="[${current_domain}]"
        else
            formatted_domain="$current_domain"
        fi
        current_port=${current_port:-443}
        if [[ "$current_port" != "443" ]]; then
            subscription_url="https://${formatted_domain}:${current_port}${sub_path}"
        else
            subscription_url="https://${formatted_domain}${sub_path}"
        fi
        green "节点连接："
        echo
        cat "$links_file"
        echo
		green "订阅地址："
        echo
        green "$subscription_url"
        echo
        read -rp "按回车返回..."
        ;;
		3)
    local user_dir="/etc/sing-box/url/$username"
    local uuid_file="$user_dir/${username}-uuid"
    local path_file="$user_dir/${username}-path"
    if [ ! -f "$uuid_file" ]; then
        red "用户 UUID 文件不存在"
        sleep 1
        continue
    fi
    if [ ! -f "$path_file" ]; then
        red "用户订阅路径文件不存在"
        sleep 1
        continue
    fi
    local old_username
    local old_uuid
    local old_path
    old_username=$(sed -n '1p' "$uuid_file" | tr -d '[:space:]')
    old_uuid=$(sed -n '2p' "$uuid_file" | tr -d '[:space:]')
    old_path=$(cat "$path_file" | tr -d '[:space:]')
    if [ -z "$old_username" ] || [ -z "$old_uuid" ] || [ -z "$old_path" ]; then
        red "无法完整读取用户信息"
        sleep 1
        continue
    fi
    # P2-15：重加前备份用户协议归属与相关文件；默认恢复原协议集合；
    # 重加失败时恢复原用户。
    if ! [[ "$old_username" =~ ^[A-Za-z0-9._-]+$ ]]; then
        red "用户名格式无效，无法重新添加协议"
        sleep 1
        continue
    fi
    local readd_backup
    readd_backup=$(mktemp -d /tmp/sb-readd.XXXXXX) || { red "创建临时目录失败"; sleep 1; continue; }
    local readd_preset=""
    mkdir -p "$readd_backup/conf"
    cp -a "$CONF_DIR"/*.json "$readd_backup/conf/" 2>/dev/null
    if [ -d "/etc/sing-box/url/$old_username" ]; then
        cp -a "/etc/sing-box/url/$old_username" "$readd_backup/userdir" 2>/dev/null
    fi
    if [ -f "/etc/nginx/conf.d/singbox_users/$old_username.conf" ]; then
        cp -a "/etc/nginx/conf.d/singbox_users/$old_username.conf" "$readd_backup/" 2>/dev/null
    fi
    readd_preset=$(python3 - "$CONF_DIR" "$old_username" <<'PY'
import json
import sys
from pathlib import Path
conf_dir = Path(sys.argv[1])
username = sys.argv[2]
for fn in sorted(conf_dir.glob("*.json")):
    if fn.name in ("config.json", "cloudflared.json"):
        continue
    try:
        data = json.loads(fn.read_text(encoding="utf-8"))
    except Exception:
        continue
    for inbound in data.get("inbounds", []):
        if not isinstance(inbound, dict):
            continue
        for user in inbound.get("users", []):
            if isinstance(user, dict) and (user.get("name") or user.get("username")) == username:
                print(f"{fn}|{inbound.get('type', '')}|{inbound.get('tag', '')}")
                break
PY
)
    if ! delete_user "$old_username" 1 1; then
        red "删除旧用户失败，未重新添加，已保留原用户"
        rm -rf "$readd_backup"
        sleep 1
        continue
    fi
    if add_user_menu "$old_username" "$old_uuid" "$old_path" "" "$readd_preset"; then
        rm -rf "$readd_backup"
        green "协议已按原集合恢复"
    else
        red "重新添加协议失败，正在恢复原用户..."
        cp -a "$readd_backup/conf/"*.json "$CONF_DIR/" 2>/dev/null
        if [ -d "$readd_backup/userdir" ]; then
            rm -rf "/etc/sing-box/url/$old_username"
            cp -a "$readd_backup/userdir" "/etc/sing-box/url/$old_username" 2>/dev/null
        fi
        if [ -f "$readd_backup/$old_username.conf" ]; then
            cp -a "$readd_backup/$old_username.conf" "/etc/nginx/conf.d/singbox_users/" 2>/dev/null
        fi
        svc_reload_singbox >/dev/null 2>&1 || red "警告：恢复后 sing-box 重载失败，请手动检查"
        if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
            svc_reload_nginx >/dev/null 2>&1 || red "警告：恢复后 nginx 重载失败，请手动检查"
        fi
        rm -rf "$readd_backup"
        red "已恢复原用户（原协议集合），请检查后重试"
        sleep 1
    fi
    ;;
        0)
        return
        ;;
            *)
                red "无效选项"
                sleep 1
                ;;
        esac
    done
}
show_inbound_config() {
    local config_file="$1"
    local config_content=""
    clear
    green "================ 入站配置 ================"
    echo
    if [ -f "$config_file" ]; then
        if command -v jq >/dev/null 2>&1; then
            config_content=$(jq . "$config_file")
        else
            config_content=$(cat "$config_file")
        fi
        echo
        purple "$config_content"
        echo
    else
        red "配置文件不存在"
    fi
    echo
    read -rp "按回车返回..." _
}
show_inbound_url() {
    local inbound_type="$1"
    local inbound_number="$2"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local nginx_conf="/etc/nginx/conf.d/sing-box.conf"
    local domain_conf="/etc/nginx/conf.d/sing-box1.conf"
    local found_any=false
    local line=""
    local sub_domain=""
    local sub_port=""
    local sub_path=""
    local domain_url=""
    local server_ip=""
    local lujing=""
    local base64_url=""
    green "================ 节点连接 ================"
    echo
    green "入站：${inbound_type}-${inbound_number}"
    echo	
	if [ -f "$url_file" ]; then
    echo
    purple "$(cat "$url_file")"
    echo
    else
    red "对应链接文件不存在"
    fi
    green "================ 订阅链接 ================"
    echo
    if [ -f "$domain_conf" ]; then
        sub_domain=$(sed -n 's/^\s*server_name\s\+\([^;]\+\);.*/\1/p' "$domain_conf" | tr -d ' ')
        sub_port=$(sed -n 's/^\s*listen\s\+\([0-9]\+\).*/\1/p' "$domain_conf" | head -n 1)
        sub_path=$(sed -n 's|.*location = /\([^ {]*\).*|\1|p' "$domain_conf")
        if [ -n "$sub_domain" ] && [ "$sub_domain" != "_" ] && [ -n "$sub_port" ] && [ -n "$sub_path" ]; then
            domain_url="https://${sub_domain}:${sub_port}/${sub_path}"
            green "订阅链接: ${purple}${domain_url}${re}"
            found_any=true
        fi
    fi
    if [ -f "$nginx_conf" ]; then
        server_ip=$(get_realip)
        lujing=$(sed -n 's|.*location = /\([^ ]*\).*|\1|p' "$nginx_conf")
        sub_port=$(sed -n 's/^\s*listen\s\+\([0-9]\+\).*/\1/p' "$nginx_conf" | head -n 1)
        if [ -n "$server_ip" ] && [ -n "$sub_port" ] && [ -n "$lujing" ]; then
            base64_url="http://${server_ip}:${sub_port}/${lujing}"
            green "订阅链接: ${purple}${base64_url}${re}"
            found_any=true
        fi
    fi
    if [ "$found_any" = false ]; then
        red "订阅服务未配置或订阅已关闭"
    fi
    echo
    read -rp "按回车返回..." _
}
edit_inbound() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
    clear
    green "================ 修改入站 ================"
    echo
    green "入站：${inbound_type}-${inbound_number}"
    green "核心：${engine}"
    green "配置：${config_file}"
    echo
    red "修改入站功能暂未实现"
    echo
    read -rp "按回车返回..." _
    return 1
}

delete_user_traffic_data() {
    local username="$1"
    [ -n "$username" ] || return 0
    if ! [[ "$username" =~ ^[A-Za-z0-9._-]+$ ]]; then
        red "错误：用户名格式无效，拒绝清理流量数据"
        return 1
    fi
    local delete_dir="/etc/sing-box/user_manager/traffic/delete_requests"
    local limit_file="/etc/sing-box/user_manager/limits/${username}.json"
    mkdir -p "$delete_dir"
    chmod 700 "$delete_dir"
    touch "$delete_dir/$username"
    rm -f "$limit_file"
    if [ -n "$(speed_limit_get "$username")" ]; then
        speed_limit_store_set "$username" "" ""
        speed_limit_sync >/dev/null 2>&1
    fi
    return 0
}
reset_v2ray_api_user_stats() {
    local username="$1"
    [ -n "$username" ] || return 0
    [ -x "/etc/sing-box/user_manager/traffic/grpcurl" ] || return 0
    [ -f "/etc/sing-box/user_manager/traffic/stats.proto" ] || return 0
    local request
    request=$(jq -n \
        --arg pattern "user>>>${username}>>>traffic>>>.*" \
        '{
            pattern: $pattern,
            reset: true,
            regexp: true
        }'
    )
    /etc/sing-box/user_manager/traffic/grpcurl \
        -plaintext \
        -import-path /etc/sing-box/user_manager/traffic \
        -proto /etc/sing-box/user_manager/traffic/stats.proto \
        -d "$request" \
        127.0.0.1:9094 \
        v2ray.core.app.stats.command.StatsService/QueryStats \
        >/dev/null 2>&1
}
delete_inbound() {
    local config_file="$1"
    local engine="$2"
    local inbound_type="$3"
    local inbound_number="$4"
	local traffic_user="$5"
    local url_file="$URL_DIR/${inbound_type}-${inbound_number}.txt"
    local inbound_port=""
    local v2ray_api_user=""
	local cdn_domain=""

    echo
    red "确定删除 ${inbound_type}-${inbound_number}？"
    green "配置文件：${config_file}"
    green "链接文件：${url_file}"
    echo
    read -rp "输入 y 确认删除: " confirm
    [ "$confirm" = "y" ] || return 1
    # P2-13b：删 QT 入站时清理属于该入站的 -qtpending 暂存行（见 clear_qtpending_files），
    # 否则 refresh 会把已删入站的旧隧道行一直暂存，建新隧道后按备注复活。
    # 注意只在真正删入站时清：qt_switch_protocol 也调 qt_remove，但那是换协议不是删除，
    # 暂存行要留着等新隧道起来后放回，所以清理只做在这里，不放进 qt_remove。
    local _is_qt_dedicated=0
    if qt_exists "$inbound_type" "$inbound_number" || qt_is_dedicated "$inbound_type" "$inbound_number"; then
        qt_is_dedicated "$inbound_type" "$inbound_number" && _is_qt_dedicated=1
        qt_exists "$inbound_type" "$inbound_number" && qt_remove "$config_file" "$inbound_type" "$inbound_number"
        clear_qtpending_files "$inbound_type" "$inbound_number" "$_is_qt_dedicated"
    fi
    if [ ! -f "$config_file" ]; then
        red "错误：配置文件不存在，删除取消。"
        sleep 1
        return 1
    fi
	case "$inbound_type" in
    vless-ws|vmess-ws|vless-xhttp|xhttp-udp-tls)
        cdn_domain=$(get_inbound_cdn_domain "$inbound_type" "$inbound_number")
        if [[ -n "$cdn_domain" ]]; then
            reading "检测到此入站存在 CDN：${cdn_domain}，是否同时删除 CDN 回源规则和 DNS 记录？(y/N): " delete_cdn
            if [[ "$delete_cdn" =~ ^[Yy]$ ]]; then
                # P2-13c：检查返回值，失败要报错，不要静默成功。
                if ! cf_remove_cdn_rules "$cdn_domain"; then
                    red "警告：CDN 回源规则/DNS 删除失败（${cdn_domain}），请在 Cloudflare 控制台手动检查清理"
                fi
            fi
        fi
        # P2-13a：删除属于该入站的 Argo Tunnel 路由（按监听端口+路径反查，
        # 无路由时直接跳过；失败只告警，不阻塞入站删除）。
        local _argo_port="" _argo_path=""
        _argo_port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file" 2>/dev/null)
        _argo_path=$(jq -r '.inbounds[0].transport.path // "/"' "$config_file" 2>/dev/null)
        if [[ -n "$_argo_port" && "$_argo_port" != "null" ]]; then
            if ! cf_remove_tunnel_route "$_argo_port" "$_argo_path"; then
                red "警告：Argo Tunnel 路由删除失败（端口 ${_argo_port}），请在 Cloudflare 控制台手动检查清理"
            fi
        fi
        ;;
    esac
    v2ray_api_user="$traffic_user"
    if command -v jq >/dev/null 2>&1; then
        inbound_port=$(jq -r '.. | objects | select(has("listen_port")) | .listen_port' "$config_file" 2>/dev/null | head -n1)
    fi
    if [ -z "$inbound_port" ] || [ "$inbound_port" = "null" ]; then
        inbound_port=$(grep -m1 '"listen_port"' "$config_file" 2>/dev/null | tr -cd '0-9')
    fi
    if [ "$inbound_type" = "hysteria2" ]; then
        if nft list chain ip hysteria_nat prerouting &>/dev/null; then
            for handle in $(nft -a list chain ip hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"Hysteria2_Hop_${inbound_number}\"" 'index($0, c) {print $NF}'); do
                nft delete rule ip hysteria_nat prerouting handle "$handle" 2>/dev/null
            done
        fi
        if [ -f /proc/net/if_inet6 ] && nft list chain ip6 hysteria_nat prerouting &>/dev/null; then
            for handle in $(nft -a list chain ip6 hysteria_nat prerouting 2>/dev/null | awk -v c="comment \"Hysteria2_Hop_${inbound_number}\"" 'index($0, c) {print $NF}'); do
                nft delete rule ip6 hysteria_nat prerouting handle "$handle" 2>/dev/null
            done
        fi
    fi
    if [ -n "$inbound_port" ] && [ "$inbound_port" != "443" ]; then
        # 放行规则在 script_input 链；purge_port_rules 同时查 script_input+input，用词界匹配
        purge_port_rules "$inbound_port"
        save_nft_rules 2>/dev/null || true
    fi
    # P1-10：清理入站内全部用户的流量/限速/v2ray 数据，不只首用户。
    local _inbound_users=""
    if command -v jq >/dev/null 2>&1; then
        _inbound_users=$(jq -r '.inbounds[]?.users[]? | select(type == "object") | (.name // .username) // empty' "$config_file" 2>/dev/null | sort -u | tr '\n' ' ')
    fi
    if [ -z "${_inbound_users// }" ] && [ -n "$v2ray_api_user" ]; then
        _inbound_users="$v2ray_api_user"
    fi
    local _u _of _shared
    for _u in $_inbound_users; do
        [ "$_u" = "tttttt" ] && continue
        _shared=0
        for _of in "$(dirname "$config_file")"/*.json; do
            [ -f "$_of" ] || continue
            [ "$_of" -ef "$config_file" ] && continue
            if jq -e --arg u "$_u" 'any(.inbounds[]?.users[]?; type == "object" and ((.name // .username) == $u))' "$_of" >/dev/null 2>&1; then
                _shared=1
                break
            fi
        done
        [ "$_shared" -eq 1 ] && continue
        reset_v2ray_api_user_stats "$_u"
        if ! delete_v2ray_api_user "$_u"; then
            red "警告：${_u} 的 v2ray 统计名单清理失败"
        fi
        if ! delete_user_traffic_data "$_u"; then
            red "警告：${_u} 的流量数据清理失败"
        fi
    done
	rm -f "$config_file"
    rm -f "$(dirname "$config_file")/${inbound_type}-${inbound_number}.cdn" "${config_file%.json}.enc"
    rm -f "$url_file"
    update_sub_file
    refresh_user_subscriptions
    svc_reload_singbox
    green "==============================================="
    green " 入站已移除：${inbound_type}-${inbound_number}"
    green "==============================================="
    echo
    sleep 1
    return 0
}

delete_user() {
    local username="$1"
	local force_delete="${2:-0}"
    local preserve_data="${3:-0}"
	local CONF_DIR="/etc/sing-box/conf"
    local TRAFFIC_STATE="/etc/sing-box/user_manager/traffic/state.json"
    local LIMIT_DIR="/etc/sing-box/user_manager/limits"
    local URL_DIR="/etc/sing-box/url"
    if [ -z "$username" ]; then
        red "错误：用户名不能为空"
        sleep 1
        return 1
    fi
    if [[ "$force_delete" != "1" ]]; then
    echo
    red "确定删除用户：${username}？"
    yellow "会从所有入站中删除该用户。"
    echo
    read -rp "输入 y 确认删除: " confirm
    [[ "$confirm" == "y" || "$confirm" == "Y" ]] || return 1
    fi
    if ! [[ "$username" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        red "错误：用户名格式无效"
        sleep 1
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        red "错误：系统没有 python3"
        sleep 1
        return 1
    fi
 
   python3 - "$CONF_DIR" "$TRAFFIC_STATE" "$LIMIT_DIR" "$URL_DIR" "$username" "$preserve_data" <<'PY'
import json
import sys
import shutil
from pathlib import Path
conf_dir = Path(sys.argv[1])
traffic_state = Path(sys.argv[2])
limit_dir = Path(sys.argv[3])
url_dir = Path(sys.argv[4])
username = sys.argv[5]
preserve_data = sys.argv[6] == "1"
def atomic_write(path, data):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8"
    )
    tmp.chmod(0o600)
    tmp.replace(path)
deleted_from_inbounds = 0
write_failures = []
# P2-9：快照本次将改动的文件与用户目录，写失败时回滚，避免半删状态。
_backup = {}
def _snap(p):
    try:
        _backup[str(p)] = Path(p).read_bytes()
    except Exception:
        _backup[str(p)] = None
for _fn in sorted(conf_dir.glob("*.json")):
    _snap(_fn)
_snap(traffic_state)
_snap(limit_dir / f"{username}.json")
_nginx_conf = Path("/etc/nginx/conf.d/singbox_users") / f"{username}.conf"
_snap(_nginx_conf)
_user_backup = None
_user_dir = url_dir / username
if _user_dir.exists() and _user_dir.is_dir():
    import tempfile
    _user_backup = Path(tempfile.mkdtemp(prefix="sb-deluser-")) / username
    shutil.copytree(_user_dir, _user_backup)
def _rollback():
    for _p, _data in _backup.items():
        try:
            _pp = Path(_p)
            if _data is None:
                if _pp.exists():
                    _pp.unlink()
            else:
                _pp.write_bytes(_data)
        except Exception:
            pass
    try:
        if _user_backup is not None and _user_backup.exists():
            if _user_dir.exists():
                shutil.rmtree(_user_dir)
            shutil.copytree(_user_backup, _user_dir)
    except Exception:
        pass
for fn in sorted(conf_dir.glob("*.json")):
    if fn.name == "config.json":
        continue
    try:
        cfg = json.loads(fn.read_text(encoding="utf-8"))
    except Exception:
        continue
    if not isinstance(cfg, dict):
        continue
    changed = False
    removed_here = 0
    for inbound in cfg.get("inbounds", []):
        if not isinstance(inbound, dict):
            continue
        users = inbound.get("users")
        if not isinstance(users, list):
            continue
        new_users = []
        for user in users:
            if isinstance(user, dict) and (user.get("name") or user.get("username")) == username:
                removed_here += 1
                changed = True
            else:
                new_users.append(user)
        if changed:
            inbound["users"] = new_users
    if changed:
        try:
            atomic_write(fn, cfg)
            deleted_from_inbounds += removed_here
        except Exception:
            write_failures.append(str(fn))
config_file = conf_dir / "config.json"
if config_file.exists():
    try:
        cfg = json.loads(config_file.read_text(encoding="utf-8"))
        changed = False
        experimental = cfg.get("experimental")
        if isinstance(experimental, dict):
            v2ray_api = experimental.get("v2ray_api")
            if isinstance(v2ray_api, dict):
                stats = v2ray_api.get("stats")
                if isinstance(stats, dict):
                    users = stats.get("users")
                    if isinstance(users, list):
                        new_users = [u for u in users if u != username]
                        if new_users != users:
                            stats["users"] = new_users
                            changed = True
        if changed:
            try:
                atomic_write(config_file, cfg)
            except Exception:
                write_failures.append(str(config_file))
    except Exception:
        pass
if not preserve_data and traffic_state.exists():
    try:
        state = json.loads(traffic_state.read_text(encoding="utf-8"))
        if isinstance(state, dict):
            changed = False
            users = state.get("users")
            if isinstance(users, dict) and username in users:
                del users[username]
                changed = True

            counters = state.get("stats_counters")
            if isinstance(counters, dict) and username in counters:
                del counters[username]
                changed = True

            if changed:
                try:
                    atomic_write(traffic_state, state)
                except Exception:
                    write_failures.append(str(traffic_state))
    except Exception:
        pass
if not preserve_data:
    limit_file = limit_dir / f"{username}.json"
    try:
        if limit_file.exists():
            limit_file.unlink()
    except Exception:
        write_failures.append(str(limit_file))
user_dir = url_dir / username
try:
    if user_dir.exists() and user_dir.is_dir():
        shutil.rmtree(user_dir)
except Exception:
    write_failures.append(str(user_dir))
nginx_conf = Path("/etc/nginx/conf.d/singbox_users") / f"{username}.conf"
try:
    if nginx_conf.exists():
        nginx_conf.unlink()
except Exception:
    write_failures.append(str(nginx_conf))
if write_failures:
    print("写入失败: " + ", ".join(write_failures), file=sys.stderr)
    _rollback()
    if _user_backup is not None:
        print(f"已回滚本次删除；用户目录备份在 {_user_backup}，若仍有残留请手动检查配置与用户目录", file=sys.stderr)
    else:
        print("已回滚本次删除；若仍有残留请手动检查配置与用户目录", file=sys.stderr)
else:
    if _user_backup is not None:
        shutil.rmtree(_user_backup.parent, ignore_errors=True)
print(deleted_from_inbounds)
sys.exit(1 if write_failures else 0)
PY
    local result=$?
    if [ "$result" -ne 0 ]; then
        red "删除用户失败（已尝试回滚；若仍有残留请手动检查配置与用户目录）"
        # P2-9：失败后也要重载，让运行态与文件一致。
        svc_reload_singbox >/dev/null 2>&1 || red "警告：sing-box 重载失败，请手动检查"
        if command -v nginx >/dev/null 2>&1; then
            if nginx -t >/dev/null 2>&1; then
                svc_reload_nginx >/dev/null 2>&1 || red "警告：nginx 重载失败，请手动检查"
            else
                red "警告：nginx 配置检查失败，未重载 nginx，请手动检查"
            fi
        fi
        sleep 1
        return 1
    fi
    # P2-9：删用户时同时清理限速、重置 v2ray 内存统计、清停用备份。
    # preserve_data=1（重新添加协议）时保留，以备恢复。
    if [[ "$preserve_data" != "1" ]]; then
        delete_user_traffic_data "$username" || red "警告：${username} 的限速数据清理失败"
        reset_v2ray_api_user_stats "$username"
        rm -rf "/etc/sing-box/user_manager/disabled_users/$username"
    fi
    svc_reload_singbox >/dev/null 2>&1
    if command -v nginx >/dev/null 2>&1; then
        if nginx -t >/dev/null 2>&1; then
            svc_reload_nginx >/dev/null 2>&1
        fi
    fi
	if [[ "${SB_LOAD_ONLY:-0}" != "1" ]]; then
        update_sub_file
    fi
    if [[ "$force_delete" != "1" ]]; then
    green "==============================================="
    green " 用户已删除：${username}"
    green "==============================================="
    echo
    sleep 1
	return 2
    fi
	return 0
}


#更新脚本
# 脚本下载地址：默认 sssssssssssiiii；面板「常用命令 → 更新脚本」可改，update-all --url 传进来后
# 记在 ${work_dir}/sb_url，菜单里的「更新脚本」也用它。流量统计等同目录脚本跟着同一目录走。
SB_DEFAULT_URL="https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/refs/heads/main/scripts/sing-box-08.sh"
SB_DEFAULT_DIR="https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/refs/heads/main/scripts"
SB_URL_FILE="${SB_URL_FILE:-${work_dir}/sb_url}"

# 只收一行 https 地址，不含空白、引号、$ ; & | < > ( ) ` \ 等 shell 字符
sb_url_valid() {
    local re='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/+=,@:-]*)?(\?[A-Za-z0-9._~%/+=,@:-]*)?$'
    [ "${#1}" -le 500 ] && [[ "$1" =~ $re ]]
}

sb_url_is_default() {
    case "$1" in
        ""|"$SB_DEFAULT_URL"|"https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/sing-box-08.sh") return 0 ;;
    esac
    return 1
}

sb_script_url() {
    local u=""
    [ -f "$SB_URL_FILE" ] && u=$(head -n 1 "$SB_URL_FILE" 2>/dev/null | tr -d '[:space:]')
    if [ -n "$u" ] && sb_url_valid "$u"; then echo "$u"; else echo "$SB_DEFAULT_URL"; fi
}

# 同目录下的另一个脚本：主脚本地址以 /sing-box-08.sh 结尾才跟着走，否则用默认目录
sb_sibling_url() {
    local u="$1" name="$2" b
    b="${u%%\?*}"
    if [ "${b##*/}" = "sing-box-08.sh" ] && ! sb_url_is_default "$u"; then
        echo "${b%/*}/${name}"
    else
        echo "${SB_DEFAULT_DIR}/${name}"
    fi
}

# 流量统计脚本：先备份、下载到 .tmp、bash -n 校验，变了才换并 --init；--init 失败恢复旧版。
# $1 下载地址  $2=1 时没装就不装。返回 0 已更新 / 2 已是最新 / 1 失败（旧版保留）/ 3 未安装
sb_update_traffic_script() {
    local url="$1" only_installed="${2:-0}" f="/etc/sing-box/sing-box-name.sh"
    local bak="${f}.bak" had_old=0
    if [ "$only_installed" = 1 ] && [ ! -f "$f" ]; then
        return 3
    fi
    if [ -f "$f" ]; then
        had_old=1
        cp -f "$f" "$bak" 2>/dev/null
    else
        rm -f "$bak"
    fi
    if ! verified_download "$url" "${f}.tmp" ""; then
        rm -f "${f}.tmp"
        SB_TRAFFIC_ERR="下载失败"
        return 1
    fi
    if ! bash -n "${f}.tmp"; then
        rm -f "${f}.tmp"
        SB_TRAFFIC_ERR="语法校验未通过"
        return 1
    fi
    if [ -f "$f" ] && cmp -s "${f}.tmp" "$f"; then
        rm -f "${f}.tmp"
        return 2
    fi
    mv -f "${f}.tmp" "$f"
    chmod 700 "$f"
    # 同步更新流量统计服务本身（singbox_traffic.py），否则修复不会生效
    if bash "$f" --init >/dev/null 2>&1 </dev/null; then
        return 0
    fi
    if [ "$had_old" = 1 ] && [ -f "$bak" ]; then
        mv -f "$bak" "$f"
        chmod 700 "$f" 2>/dev/null
        SB_TRAFFIC_ERR="--init 失败，已恢复旧版本"
    else
        # 首次下载（没有旧版可回滚）：删掉 --init 失败的坏文件，不再误报“已恢复旧版本”
        rm -f "$f" "$bak"
        SB_TRAFFIC_ERR="--init 失败，已删除新文件"
    fi
    return 1
}

update_script() {
    local remote_url
    remote_url=$(sb_script_url)
    local local_file="$work_dir/sb.sh"
    local traffic_url
    traffic_url=$(sb_sibling_url "$remote_url" "sing-box-name.sh")
    local new_file="${local_file}.new"
    if [ -f "$local_file" ]; then
        cp -f "$local_file" "${local_file}.bak" 2>/dev/null
    fi
    # 新版先下到 .new，不直接覆盖旧版：任何一步失败旧版都还在；
    # .bak 只在已覆盖旧版后的失败路径上才真正用于回滚。
    if ! verified_download "$remote_url" "$new_file" "install_singbox"; then
        red "\n更新失败：下载失败或校验未通过（旧版本已保留）"
        rm -f "$new_file"
        return 1
    fi
    # 语法校验：不过就丢弃新版、保留旧版，绝不 exec。
    if ! bash -n "$new_file"; then
        red "\n更新失败：新版脚本语法校验未通过（旧版本已保留）"
        rm -f "$new_file"
        return 1
    fi
    # 内容相同视为已是最新，不重复 exec
    if [ -f "$local_file" ] && cmp -s "$new_file" "$local_file"; then
        green "\n脚本已是最新版本，无需更新"
        rm -f "$new_file"
        return 0
    fi
    if ! mv -f "$new_file" "$local_file"; then
        red "\n更新失败：新版落盘失败（旧版本已保留）"
        rm -f "$new_file"
        return 1
    fi
    if ! chmod +x "$local_file" || ! ln -sf "$local_file" /usr/bin/sb; then
        red "\n更新失败：新版启用失败，从备份恢复旧版本"
        [ -f "${local_file}.bak" ] && cp -f "${local_file}.bak" "$local_file"
        chmod +x "$local_file" 2>/dev/null
        return 1
    fi
    sb_update_traffic_script "$traffic_url" 0
    case $? in
        0) green "流量统计脚本已更新" ;;
        2) yellow "流量统计脚本已是最新版本" ;;
        *) case "$SB_TRAFFIC_ERR" in
               下载失败) yellow "流量统计脚本更新失败，保留旧版本" ;;
               语法*) yellow "流量统计脚本语法校验未通过，保留旧版本" ;;
               *) red "流量统计脚本 ${SB_TRAFFIC_ERR:-更新失败}" ;;
           esac ;;
    esac
    green "\n脚本已更新！"
    sleep 1
    exec bash "$local_file"
}

# ══════════════ 一键更新全部（sb update-all [--url 地址]） ══════════════
# 面板网页终端「常用命令 → 更新脚本」用：不问任何问题。先下新主脚本，再 exec 新脚本做其余各项
#（新逻辑生效）：流量统计脚本、内嵌的辅助脚本（订阅服务、CDN、限速同步、隧道守护、VPS 流量）、
# 网页分流、fanout 面板 / 被控。不升级 sing-box 内核。
# 面板 / 被控只换二进制（原子替换），最后统一重启一次：在面板 / 被控自己的网页终端里 3 秒后
# 在服务外重启（终端会自动重连），SSH 里直接重启并确认就绪。
_sb_ua_line() { echo -e "  $*"; }

# 从脚本文件里取一段 <<'TERM' 引号 here-doc 的原文：$1 文件 $2 开始行（整行，去首尾空白后比较）$3 结束标记
_sb_ua_heredoc() {
    awk -v s="$2" -v t="$3" '
        f && $0 == t { exit }
        f { print; next }
        { l = $0; gsub(/^[ \t]+|[ \t]+$/, "", l); if (l == s) f = 1 }
    ' "$1"
}

# 内嵌辅助脚本：装了（目标文件在）才刷新，内容变了才换。$1 名称 $2 目标 $3 新内容文件 $4 权限 $5 变了要重启的服务
_sb_ua_refresh() {
    local name="$1" dest="$2" src="$3" mode="$4" unit="${5:-}"
    [ -f "$dest" ] || return 0
    [ -s "$src" ] || { SB_UA_HELP_FAIL+="${name} "; return 0; }
    cmp -s "$src" "$dest" && return 0
    if install -m "$mode" "$src" "${dest}.ua.$$" && mv -f "${dest}.ua.$$" "$dest"; then
        SB_UA_HELP_OK+="${name} "
        if [ -n "$unit" ] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$unit" 2>/dev/null; then
            systemctl restart "$unit" >/dev/null 2>&1 || SB_UA_HELP_FAIL+="${name}重启 "
        fi
    else
        rm -f "${dest}.ua.$$"
        SB_UA_HELP_FAIL+="${name} "
    fi
}

_sb_ua_helpers() {
    local self="$1" t
    t=$(mktemp -d) || return 0
    SB_UA_HELP_OK="" SB_UA_HELP_FAIL=""
    _sb_ua_heredoc "$self" 'cat > "$SUB_SERVICE" <<'"'"'PY_EOF'"'" 'PY_EOF' > "$t/sub"
    _sb_ua_refresh "订阅服务" /usr/local/bin/sing-box-subscription.py "$t/sub" 755 sing-box-subscription
    _sb_ua_heredoc "$self" 'cat > "$CDN_UPDATE_SCRIPT" <<'"'"'EOF'"'" 'EOF' > "$t/cdn"
    _sb_ua_refresh "CDN更新" "$CDN_UPDATE_SCRIPT" "$t/cdn" 755
    _sb_ua_heredoc "$self" 'cat > "$SPEED_SYNC_PY" <<'"'"'SPEEDPY'"'" 'SPEEDPY' > "$t/speed"
    _sb_ua_refresh "限速同步" "$SPEED_SYNC_PY" "$t/speed" 700
    _sb_ua_heredoc "$self" 'cat > "$QT_WATCHDOG" <<'"'"'WD'"'" 'WD' > "$t/wd"
    [ -s "$t/wd" ] && sed -i "s#^QT_DIR=.*#QT_DIR=\"${QT_DIR}\"#" "$t/wd"
    _sb_ua_refresh "隧道守护" "$QT_WATCHDOG" "$t/wd" 755
    _sb_ua_heredoc "$self" 'cat > /usr/local/bin/vps-traffic-stat <<'"'"'EOF'"'" 'EOF' > "$t/vps"
    _sb_ua_refresh "VPS流量" /usr/local/bin/vps-traffic-stat "$t/vps" 700
    rm -rf "$t"
    if [ -n "$SB_UA_HELP_FAIL" ]; then
        _sb_ua_line "辅助脚本 ✗ ${SB_UA_HELP_FAIL% }${SB_UA_HELP_OK:+（已更新 ${SB_UA_HELP_OK% }）}"
    elif [ -n "$SB_UA_HELP_OK" ]; then
        _sb_ua_line "辅助脚本 ✓ ${SB_UA_HELP_OK% }"
    else
        _sb_ua_line "辅助脚本 已是最新"
    fi
}

# 网页分流（singbox_web.py，nohup 起的进程）：装了才更新，变了且在跑就重启它
_sb_ua_web() {
    local f="/etc/sing-box/singbox_web.py" url p pids="" c
    if [ ! -f "$f" ]; then
        _sb_ua_line "网页分流 未安装"
        return 0
    fi
    url=$(sb_sibling_url "$1" "singbox_web.py")
    if ! verified_download "$url" "${f}.ua" "import"; then
        rm -f "${f}.ua"
        _sb_ua_line "网页分流 ✗ 下载失败"
        return 0
    fi
    if cmp -s "${f}.ua" "$f"; then
        rm -f "${f}.ua"
        _sb_ua_line "网页分流 已是最新"
        return 0
    fi
    mv -f "${f}.ua" "$f"
    for p in /proc/[0-9]*; do
        c=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
        case "$c" in
            *python*" $f"*) pids+=" ${p#/proc/}" ;;
        esac
    done
    if [ -n "$pids" ]; then
        kill $pids 2>/dev/null
        sleep 1
        nohup python3 "$f" >/dev/null 2>&1 </dev/null &
        _sb_ua_line "网页分流 ✓ 已重启"
    else
        _sb_ua_line "网页分流 ✓"
    fi
}

# fanout 面板 / 被控：同一个二进制，只换文件不重启，记下要重启的服务
_sb_ua_fanout() {
    local has_panel=0 has_agent=0 goarch tag tagv cur new tmp out unit unit_port
    SB_UA_RS_PANEL="" SB_UA_RS_AGENT=""
    [ -x "$FANOUT_BIN" ] && [ -f "$(fanout_unit_file)" ] && has_panel=1
    [ -x "$FANOUT_BIN" ] && fanout_agent_installed && has_agent=1
    if [ "$has_panel" = 0 ] && [ "$has_agent" = 0 ]; then
        _sb_ua_line "面板 未安装"
        _sb_ua_line "被控 未安装"
        return 0
    fi
    _sb_ua_fanout_line() {
        [ "$has_panel" = 1 ] && _sb_ua_line "面板 $1" || _sb_ua_line "面板 未安装"
        [ "$has_agent" = 1 ] && _sb_ua_line "被控 $1" || _sb_ua_line "被控 未安装"
    }
    goarch=$(_fanout_goarch 2>/dev/null) || { _sb_ua_fanout_line "✗ 不支持的架构"; return 0; }
    cur=$(fanout_version)
    tag=$(_fanout_latest_tag)
    if [ -z "$tag" ]; then
        _sb_ua_fanout_line "✗ 获取最新版本失败（仍是 ${cur}）"
        return 0
    fi
    tagv=$(_fanout_tag_version "$tag")
    if [ "${cur#v}" = "${tagv#v}" ]; then
        _sb_ua_fanout_line "${cur} 已是最新"
        return 0
    fi
    tmp=$(mktemp -d) || return 0
    if ! out=$(_fanout_fetch_pkg "$tag" "$goarch" "$tmp" 2>&1); then
        rm -rf "$tmp"
        _sb_ua_fanout_line "✗ $(echo "$out" | sed 's/\x1b\[[0-9;]*m//g' | tail -n 1)（仍是 ${cur}）"
        return 0
    fi
    cp -f "$FANOUT_BIN" "$FANOUT_BIN.bak" 2>/dev/null
    # 跑着的时候原子替换：mv 换掉目录项，在跑的进程不受影响，重启后才用新版
    if ! install -m 755 "$tmp/fanout" "$FANOUT_BIN.new" || ! mv -f "$FANOUT_BIN.new" "$FANOUT_BIN"; then
        rm -f "$FANOUT_BIN.new"
        rm -rf "$tmp"
        _sb_ua_fanout_line "✗ 安装新二进制失败（仍是 ${cur}）"
        return 0
    fi
    rm -rf "$tmp"
    if [ "$has_panel" = 1 ]; then
        # 老版本把端口写在 unit 的 -web 里，搬进 settings.json 再摘掉
        unit=$(fanout_unit_file)
        unit_port=$(grep -oE '\-web [0-9]+' "$unit" 2>/dev/null | grep -oE '[0-9]+' | head -1)
        if [ -n "$unit_port" ]; then
            if fanout_set_settings_port "$unit_port" >/dev/null 2>&1 && sed -i "s/-web ${unit_port} //" "$unit" 2>/dev/null; then
                fanout_svc_daemon_reload
            else
                install -m 755 "$FANOUT_BIN.bak" "$FANOUT_BIN.new" && mv -f "$FANOUT_BIN.new" "$FANOUT_BIN"
                _sb_ua_fanout_line "✗ 端口迁移失败，已恢复 ${cur}"
                return 0
            fi
        fi
        rm -f "$FANOUT_OLD_MENU"
    fi
    hash -r 2>/dev/null || true
    new=$(fanout_version)
    if [ "$has_panel" = 1 ]; then
        if fanout_running; then SB_UA_RS_PANEL=1; _sb_ua_line "面板 ${new} ✓"
        else _sb_ua_line "面板 ${new} ✓（未运行，不重启）"; fi
    else
        _sb_ua_line "面板 未安装"
    fi
    if [ "$has_agent" = 1 ]; then
        if fanout_agent_running; then SB_UA_RS_AGENT=1; _sb_ua_line "被控 ${new} ✓"
        else _sb_ua_line "被控 ${new} ✓（未运行，不重启）"; fi
    else
        _sb_ua_line "被控 未安装"
    fi
}

# 当前 shell 是不是在面板 / 被控的网页终端里（sudo 会丢环境变量，再按 cgroup 认一遍）
_sb_ua_in_term() {
    fanout_in_term "$FANOUT_UNIT" && return 0
    fanout_in_term "$FANOUT_AGENT_UNIT" && return 0
    grep -qE "/(${FANOUT_UNIT}|${FANOUT_AGENT_UNIT})\.service(/|$)" "/proc/$$/cgroup" 2>/dev/null
}

# 最后统一重启一次面板 / 被控
_sb_ua_restart() {
    [ -n "$SB_UA_RS_PANEL$SB_UA_RS_AGENT" ] || return 0
    local c="" r="" what
    if [ -n "$SB_UA_RS_PANEL" ] && [ -n "$SB_UA_RS_AGENT" ]; then what="面板和被控"
    elif [ -n "$SB_UA_RS_PANEL" ]; then what="面板"
    else what="被控"; fi
    if _sb_ua_in_term; then
        if [ -n "$SB_UA_RS_PANEL" ]; then
            c="systemctl restart $FANOUT_UNIT"; r="rc-service $FANOUT_UNIT restart"
        fi
        if [ -n "$SB_UA_RS_AGENT" ]; then
            c="${c:+$c; }systemctl restart $FANOUT_AGENT_UNIT"; r="${r:+$r; }rc-service $FANOUT_AGENT_UNIT restart"
        fi
        if fanout_defer_cmd "$c" "$r"; then
            FANOUT_SVC_DEFERRED=1
            echo
            yellow "3 秒后重启${what}，终端会自动重连"
            return 0
        fi
        red "安排重启失败，请手动重启 ${what}"
        return 1
    fi
    if [ -n "$SB_UA_RS_PANEL" ]; then
        if fanout_svc_restart >/dev/null 2>&1 && fanout_wait_ready; then
            _sb_ua_line "面板 已重启"
        else
            _sb_ua_line "面板 ✗ 新版未就绪，恢复旧版本"
            FANOUT_AGENT_SKIP_RESTART=1 _fanout_rollback_to_backup >/dev/null 2>&1 &&
                _sb_ua_line "面板 已恢复 $(fanout_version)" || _sb_ua_line "面板 ✗ 恢复失败，手动从 ${FANOUT_BIN}.bak 恢复"
        fi
    fi
    if [ -n "$SB_UA_RS_AGENT" ]; then
        if fanout_agent_svc restart >/dev/null 2>&1 && fanout_agent_wait_running >/dev/null 2>&1; then
            _sb_ua_line "被控 已重启"
        else
            _sb_ua_line "被控 ✗ 重启后未运行（journalctl -u ${FANOUT_AGENT_UNIT}）"
        fi
    fi
}

sb_update_all() {
    local url="" self="${SB_UA_SELF:-$0}" new_file stage="${SB_UA_STAGE:-1}" main_line="" main_installed=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --url) url="${2:-}"; shift 2 || shift ;;
            --url=*) url="${1#--url=}"; shift ;;
            *) shift ;;
        esac
    done
    [ -n "$url" ] || url=$(sb_script_url)
    if ! sb_url_valid "$url"; then
        red "脚本地址不对（只能是一行 https:// 地址）：${url}"
        return 1
    fi
    [ -f "$work_dir/sb.sh" ] && main_installed=1

    if [ "$stage" = 1 ]; then
        green "== 更新脚本 =="
        sb_url_is_default "$url" || echo "  地址 ${url}"
        new_file=$(mktemp /tmp/sb-update.XXXXXX.sh) || return 1
        if ! verified_download "$url" "$new_file" "install_singbox" || ! bash -n "$new_file" ||
            ! grep -q 'sb_update_all' "$new_file"; then
            rm -f "$new_file"
            main_line="主脚本 ✗ 下载失败或校验未通过（旧版本保留）"
            new_file=""
            SB_UA_NOHELP=1
        elif [ "$main_installed" = 1 ]; then
            # 记住地址（菜单里的「更新脚本」也用它）；默认地址就删掉记录
            if sb_url_is_default "$url"; then rm -f "$SB_URL_FILE"; else echo "$url" > "$SB_URL_FILE"; fi
            if cmp -s "$new_file" "$work_dir/sb.sh"; then
                main_line="主脚本 已是最新"
                rm -f "$new_file"; new_file=""
            else
                cp -f "$work_dir/sb.sh" "$work_dir/sb.sh.bak" 2>/dev/null
                if install -m 755 "$new_file" "$work_dir/sb.sh.new" && mv -f "$work_dir/sb.sh.new" "$work_dir/sb.sh"; then
                    ln -sf "$work_dir/sb.sh" /usr/bin/sb
                    [ -L /usr/bin/b ] && ln -sf "$work_dir/sb.sh" /usr/bin/b
                    main_line="主脚本 ✓"
                    rm -f "$new_file"; new_file="$work_dir/sb.sh"
                else
                    rm -f "$work_dir/sb.sh.new" "$new_file"; new_file=""
                    main_line="主脚本 ✗ 落盘失败（旧版本保留）"
                fi
            fi
        else
            main_line="主脚本 未安装"
        fi
        if [ -n "$new_file" ]; then
            # 其余各项交给新脚本做（新逻辑生效）
            SB_UA_STAGE=2 SB_UA_MAIN="$main_line" SB_UA_SELF="$new_file" \
                SB_UA_TMP=$([ "$new_file" != "$work_dir/sb.sh" ] && echo "$new_file") \
                exec bash "$new_file" update-all --url "$url"
        fi
        _sb_ua_line "$main_line"
    else
        _sb_ua_line "${SB_UA_MAIN:-主脚本 ✓}"
    fi

    sb_update_traffic_script "$(sb_sibling_url "$url" "sing-box-name.sh")" 1
    case $? in
        0) _sb_ua_line "流量统计 ✓" ;;
        2) _sb_ua_line "流量统计 已是最新" ;;
        3) _sb_ua_line "流量统计 未安装" ;;
        *) _sb_ua_line "流量统计 ✗ ${SB_TRAFFIC_ERR}（旧版本保留）" ;;
    esac
    [ -z "${SB_UA_NOHELP:-}" ] && [ -f "$self" ] && _sb_ua_helpers "$self"
    _sb_ua_web "$url"
    _sb_ua_fanout
    [ -n "${SB_UA_TMP:-}" ] && rm -f "$SB_UA_TMP"
    _sb_ua_restart
    return 0
}

bbr_menu() {
    local bbr_status=$(sysctl -n net.ipv4.tcp_congestion_control)
    green "=== BBR ===\n"
    green "当前拥塞控制算法: $bbr_status\n"
    green "1. 开启 BBR"
    skyblue "------------"
    green "2. 关闭 BBR"
    skyblue "------------"
    green "0. 返回主菜单"
    skyblue "------------"
    read -rp "请选择操作 [0-2]: " choice
    case "$choice" in
        0)
            return
            ;;
        1)
            enable_bbr
            bbr_menu
            ;;
        2)
            disable_bbr
            bbr_menu
            ;;
        *)
            echo -e "${red}无效的选项，请重新选择。${plain}\n"
            bbr_menu
            ;;
    esac
}

disable_bbr() {
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control) != "bbr" ]]; then
        echo -e "${yellow}BBR 当前未处于开启状态。${plain}"
        return
    fi

    if [ -f "/etc/sysctl.d/99-bbr-x-ui.conf" ]; then
        rm -f /etc/sysctl.d/99-bbr-x-ui.conf
    fi
    rm -f /etc/modules-load.d/bbr.conf

    if [ -f "/etc/sysctl.conf" ]; then
        sed -i 's/net\.core\.default_qdisc[[:space:]]*=[[:space:]]*fq/net.core.default_qdisc=pfifo_fast/' /etc/sysctl.conf
        sed -i 's/net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr/net.ipv4.tcp_congestion_control=cubic/' /etc/sysctl.conf
    fi

    sysctl -w net.core.default_qdisc=pfifo_fast > /dev/null 2>&1
    sysctl -w net.ipv4.tcp_congestion_control=cubic > /dev/null 2>&1

    if [[ $(sysctl -n net.ipv4.tcp_congestion_control) != "bbr" ]]; then
        echo -e "${green}BBR 已成功替换为 CUBIC。${plain}"
    else
        echo -e "${red}未能将 BBR 替换为 CUBIC，请检查系统配置。${plain}"
    fi
}

enable_bbr() {
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control) == "bbr" ]] && [[ $(sysctl -n net.core.default_qdisc) =~ ^(fq|cake)$ ]]; then
        echo -e "${green}BBR 已经处于开启状态！${plain}"
		return
    fi

    # tcp_available_congestion_control 只列出已加载的算法，BBR 编成模块时要先 modprobe 才会出现
    modprobe tcp_bbr 2>/dev/null
    modprobe sch_fq 2>/dev/null
    if ! grep -qw 'bbr' /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        red "内核 $(uname -r) 无法加载 BBR（需要 4.9 以上内核；OpenVZ/LXC 容器也无法开启）"
        return 1
    fi
    if [ -d /etc/modules-load.d ]; then
        echo "tcp_bbr" > /etc/modules-load.d/bbr.conf
    fi

    if [ -d "/etc/sysctl.d/" ]; then
        {
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        } > "/etc/sysctl.d/99-bbr-x-ui.conf"
        
        if [ -f "/etc/sysctl.conf" ]; then
            sed -i 's/^net.core.default_qdisc/# &/' /etc/sysctl.conf
            sed -i 's/^net.ipv4.tcp_congestion_control/# &/' /etc/sysctl.conf
        fi
        
        sysctl -p /etc/sysctl.d/99-bbr-x-ui.conf
    else
        sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf
        sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
        echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
        echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
        sysctl -p
    fi

    if [[ $(sysctl -n net.ipv4.tcp_congestion_control) == "bbr" ]]; then
        echo -e "${green}BBR 已成功开启。${plain}"
    else
        echo -e "${red}开启 BBR 失败，请检查系统配置。${plain}"
        rm -f /etc/sysctl.d/99-bbr-x-ui.conf /etc/modules-load.d/bbr.conf
        return 1
    fi
}

fail2ban_manage() {
    while true; do
        clear
        echo "========== Fail2ban 管理 =========="
        if ! command -v fail2ban-client >/dev/null 2>&1; then
            red "Fail2ban 未安装"
            read -r -p "是否安装 Fail2ban? [Y/n]: " yn
            yn=${yn:-Y}
            if [[ "$yn" =~ ^[Yy]$ ]]; then
                if command -v apt-get >/dev/null 2>&1; then
                    apt-get update && apt-get install -y fail2ban nftables
                elif command -v dnf >/dev/null 2>&1; then
                    dnf install -y fail2ban nftables
                elif command -v yum >/dev/null 2>&1; then
                    yum install -y epel-release 2>/dev/null || true
                    yum install -y fail2ban nftables
                elif command -v apk >/dev/null 2>&1; then
                    apk add fail2ban nftables
                else
                    red "不支持的系统"
                    return
                fi
                if ! command -v fail2ban-client >/dev/null 2>&1; then
                    red "Fail2ban 安装失败"
                    read -r -p "按回车继续..."
                    continue
                fi
                green "Fail2ban 安装完成"
            else
                return
            fi
        fi
        echo ""
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet fail2ban; then
            green "Fail2ban 状态: 运行中"
        elif command -v rc-service >/dev/null 2>&1 && rc-service fail2ban status >/dev/null 2>&1; then
            green "Fail2ban 状态: 运行中"
        else
            red "Fail2ban 状态: 未运行"
        fi
        echo ""
        echo "1. 查看状态"
        echo "2. 查看封禁IP"
        echo "3. 启动/配置Fail2ban"
        echo "4. 停止Fail2ban"
        echo "0. 返回"
        reading "请选择: " fb_choice
        case "$fb_choice" in
        1)
            echo "----------------------------------------"
            jail_count=$(fail2ban-client status 2>/dev/null | awk -F': ' '/Number of jail/{print $2; exit}')
            jail_list=$(fail2ban-client status 2>/dev/null | awk -F': ' '/Jail list/{print $2; exit}')
            echo "|- 监控项数量：${jail_count:-0}"
            echo "\`- 监控列表：${jail_list:-无}"
            echo "----------------------------------------"
            read -r -p "按回车继续..."
            ;;
        2)
            read -r -p "请输入要查看的监控项名称（默认 sshd）： " jail_name
            jail_name=${jail_name:-sshd}
            echo "----------------------------------------"
            fail2ban-client status "$jail_name" 2>/dev/null | sed \
                -e "s/Status for the jail/监控项状态/g" \
                -e "s/|- Filter/|- 过滤器/g" \
                -e "s/|- Actions/|- 动作/g" \
                -e "s/\`- Banned IP list/\`- 已封禁 IP 列表/g"
            echo "----------------------------------------"
            read -r -p "按回车继续..."
            ;;
        3)
            echo "----------------------------------------"
            if ! command -v nft >/dev/null 2>&1; then
                if command -v apt-get >/dev/null 2>&1; then
                    apt-get update && apt-get install -y nftables
                elif command -v dnf >/dev/null 2>&1; then
                    dnf install -y nftables
                elif command -v yum >/dev/null 2>&1; then
                    yum install -y nftables
                elif command -v apk >/dev/null 2>&1; then
                    apk add nftables
                fi
            fi
            if ! command -v nft >/dev/null 2>&1; then
                red "未找到 nft 命令，无法配置 Fail2ban nftables 防护"
                read -r -p "按回车继续..."
                continue
            fi
            sshd_bin=$(command -v sshd 2>/dev/null)
            if [ -z "$sshd_bin" ]; then
                red "未找到 sshd，无法准确检测 SSH 端口"
                read -r -p "按回车继续..."
                continue
            fi
            ssh_cfg_ports=$("$sshd_bin" -T 2>/dev/null | awk '$1=="port" && $2 ~ /^[0-9]+$/ {print $2}' | sort -n -u | paste -sd, -)
            ssh_listen_ports=$(ss -lntpH 2>/dev/null | awk '/sshd/ {x=$4; sub(/^.*:/,"",x); if (x ~ /^[0-9]+$/) print x}' | sort -n -u | paste -sd, -)
            if [ -n "$ssh_listen_ports" ]; then
                ssh_port=$(printf '%s\n' "$ssh_listen_ports" | tr ',' '\n' | while read -r p; do
                    case ",${ssh_cfg_ports}," in
                        *",${p},"*) echo "$p" ;;
                    esac
                done | sort -n -u | paste -sd, -)
            else
                ssh_port="$ssh_cfg_ports"
            fi
            [ -z "$ssh_port" ] && ssh_port="$ssh_listen_ports"
            [ -z "$ssh_port" ] && ssh_port=22
            ssh_cfg_display=${ssh_cfg_ports:-未知}
            ssh_listen_display=${ssh_listen_ports:-未检测到}
            if command -v journalctl >/dev/null 2>&1; then
                if ! python3 -c 'import systemd.journal' >/dev/null 2>&1; then
                    if command -v apt-get >/dev/null 2>&1; then
                        apt-get install -y python3-systemd >/dev/null 2>&1 || true
                    elif command -v dnf >/dev/null 2>&1; then
                        dnf install -y python3-systemd >/dev/null 2>&1 || true
                    elif command -v yum >/dev/null 2>&1; then
                        yum install -y python3-systemd >/dev/null 2>&1 || true
                    fi
                fi
            fi
            backend="auto"
            f2b_logpath=""
            if command -v journalctl >/dev/null 2>&1 && python3 -c 'import systemd.journal' >/dev/null 2>&1; then
                backend="systemd"
            else
                for f in /var/log/auth.log /var/log/secure /var/log/messages; do
                    [ -s "$f" ] && { f2b_logpath="$f"; break; }
                done
                if [ -z "$f2b_logpath" ]; then
                    if command -v apk >/dev/null 2>&1; then
                        rc-update add syslog boot >/dev/null 2>&1 || true
                        rc-service syslog start >/dev/null 2>&1 || true
                    else
                        if command -v apt-get >/dev/null 2>&1; then
                            apt-get install -y rsyslog >/dev/null 2>&1 || true
                        elif command -v dnf >/dev/null 2>&1; then
                            dnf install -y rsyslog >/dev/null 2>&1 || true
                        elif command -v yum >/dev/null 2>&1; then
                            yum install -y rsyslog >/dev/null 2>&1 || true
                        fi
                        command -v systemctl >/dev/null 2>&1 && systemctl enable --now rsyslog >/dev/null 2>&1 || true
                    fi
                    sleep 1
                    for f in /var/log/auth.log /var/log/secure /var/log/messages; do
                        [ -e "$f" ] && { f2b_logpath="$f"; break; }
                    done
                fi
                if [ -z "$f2b_logpath" ]; then
                    red "未找到 SSH 日志（journald/auth.log/secure/messages），无法配置"
                    read -r -p "按回车继续..."
                    continue
                fi
            fi
            current_findtime=$(grep -hE '^[[:space:]]*findtime[[:space:]]*=' /etc/fail2ban/jail.d/99-script-sshd-nftables.local 2>/dev/null | tail -1 | sed -E 's/.*=[[:space:]]*//' | tr -d ' ')
            current_maxretry=$(grep -hE '^[[:space:]]*maxretry[[:space:]]*=' /etc/fail2ban/jail.d/99-script-sshd-nftables.local 2>/dev/null | tail -1 | sed -E 's/.*=[[:space:]]*//' | tr -d ' ')
            current_bantime=$(grep -hE '^[[:space:]]*bantime[[:space:]]*=' /etc/fail2ban/jail.d/99-script-sshd-nftables.local 2>/dev/null | tail -1 | sed -E 's/.*=[[:space:]]*//' | tr -d ' ')
            current_findtime=${current_findtime:-10m}
            current_maxretry=${current_maxretry:-3}
            current_bantime=${current_bantime:-60m}
            current_findtime_num=$(printf '%s' "$current_findtime" | sed -E 's/[^0-9].*//')
            current_bantime_num=$(printf '%s' "$current_bantime" | sed -E 's/[^0-9].*//')
            current_findtime_num=${current_findtime_num:-10}
            current_bantime_num=${current_bantime_num:-10}
            while true; do
                read -r -p "统计时间（分钟，当前 ${current_findtime_num}）： " findtime_input
                findtime_input=${findtime_input:-$current_findtime_num}
                if [[ "$findtime_input" =~ ^[1-9][0-9]*$ ]]; then
                    break
                fi
                red "请输入大于 0 的整数"
            done
            while true; do
                read -r -p "失败次数（当前 ${current_maxretry}）： " maxretry_input
                maxretry_input=${maxretry_input:-$current_maxretry}
                if [[ "$maxretry_input" =~ ^[1-9][0-9]*$ ]]; then
                    break
                fi
                red "请输入大于 0 的整数"
            done
            while true; do
                read -r -p "封禁时间（分钟，当前 ${current_bantime_num}）： " bantime_input
                bantime_input=${bantime_input:-$current_bantime_num}
                if [[ "$bantime_input" =~ ^[1-9][0-9]*$ ]]; then
                    break
                fi
                red "请输入大于 0 的整数"
            done
            findtime="${findtime_input}m"
            bantime="${bantime_input}m"
            mkdir -p /etc/fail2ban/jail.d
            cat > /etc/fail2ban/jail.d/99-script-sshd-nftables.local <<EOF2
[sshd]
enabled = true
port = $ssh_port
filter = sshd
backend = $backend
findtime = $findtime
maxretry = $maxretry_input
bantime = $bantime
action = nftables-multiport[name=sshd, port="%(port)s", protocol="%(protocol)s", blocktype=drop]
EOF2
            if [ -n "$f2b_logpath" ]; then
                echo "logpath = $f2b_logpath" >> /etc/fail2ban/jail.d/99-script-sshd-nftables.local
            fi
            if [ "$backend" = "systemd" ]; then
                echo 'journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session' >> /etc/fail2ban/jail.d/99-script-sshd-nftables.local
            fi
            cat >> /etc/fail2ban/jail.d/99-script-sshd-nftables.local <<'EOF2'
bantime.increment = true
bantime.maxtime = 1w
EOF2
            mkdir -p /etc/fail2ban/filter.d
            cat > /etc/fail2ban/filter.d/sshd.local <<'EOF2'
[DEFAULT]
_daemon = sshd(?:-session)?

[Definition]
_daemon = sshd(?:-session)?
EOF2
            if ! fail2ban-client -t >/dev/null 2>&1; then
                red "Fail2ban 配置检查失败，未重启服务"
                fail2ban-client -t 2>&1
                echo "----------------------------------------"
                read -r -p "按回车继续..."
                continue
            fi
            if command -v systemctl >/dev/null 2>&1; then
                systemctl enable fail2ban >/dev/null 2>&1 || true
                if ! systemctl restart fail2ban; then
                    red "Fail2ban 启动失败"
                    journalctl -u fail2ban -n 30 --no-pager 2>/dev/null
                    read -r -p "按回车继续..."
                    continue
                fi
            elif command -v rc-update >/dev/null 2>&1; then
                rc-update add fail2ban default >/dev/null 2>&1 || true
                if ! rc-service fail2ban restart; then
                    red "Fail2ban 启动失败"
                    rc-service fail2ban status 2>&1
                    read -r -p "按回车继续..."
                    continue
                fi
            else
                red "未找到 systemctl/rc-service，无法管理 Fail2ban 服务"
                read -r -p "按回车继续..."
                continue
            fi
            sleep 2
            if (command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet fail2ban) || (command -v rc-service >/dev/null 2>&1 && rc-service fail2ban status >/dev/null 2>&1); then
                green "Fail2ban 已启动"
                green "SSH 防护端口: $ssh_port"
                green "sshd 配置端口: $ssh_cfg_display"
                green "sshd 实际监听端口: $ssh_listen_display"
                green "后端: $backend"
                green "规则: ${findtime_input}分钟失败${maxretry_input}次，封禁${bantime_input}分钟"
                green "封禁方式: nftables / drop"
                echo ""
                echo "Fail2ban nftables 状态:"
                nft list table inet f2b-table 2>/dev/null || true
            else
                red "Fail2ban 启动失败"
                journalctl -u fail2ban -n 30 --no-pager 2>/dev/null || true
            fi
            echo "----------------------------------------"
            read -r -p "按回车继续..."
            ;;
        4)
            if command -v systemctl >/dev/null 2>&1; then
                systemctl stop fail2ban 2>/dev/null || true
            elif command -v rc-service >/dev/null 2>&1; then
                rc-service fail2ban stop 2>/dev/null || true
            fi
            red "Fail2ban 已停止"
            read -r -p "按回车继续..."
            ;;
        0)
            break
            ;;
        *)
            red "输入错误"
            sleep 1
            ;;
        esac
    done
}
# 校验 IPv4/IPv6 地址或 CIDR（仅允许数字、点、冒号、斜杠和前缀长度）
validate_ip_or_cidr() {
    local v="$1" addr="$1" prefix=""
    if [[ "$v" == */* ]]; then
        addr="${v%%/*}"
        prefix="${v##*/}"
        [[ "$prefix" =~ ^[0-9]+$ ]] || return 1
    fi
    if [[ "$addr" == *:* ]]; then
        [[ "$addr" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
        [ -z "$prefix" ] || [ "$prefix" -le 128 ] || return 1
        return 0
    fi
    if [[ "$addr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local o
        for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
            [ "$o" -le 255 ] || return 1
        done
        [ -z "$prefix" ] || [ "$prefix" -le 32 ] || return 1
        return 0
    fi
    return 1
}

purge_port_rules() {
    local target_p="$1"
    [ -z "$target_p" ] && return

    for chain in "script_input" "input"; do
        local handles=$(nft -a list chain inet filter "$chain" 2>/dev/null | grep -E "\bdport $target_p\b|\bsport $target_p\b" | awk '{print $NF}')
        for h in $handles; do
            nft delete rule inet filter "$chain" handle "$h" 2>/dev/null
        done
    done
}

# 辅助函数：初始化 nftables 基础环境
# 顺序固定为 lo -> established -> icmp/icmpv6 -> jump script_blocked -> jump script_input，
# 用 nft add rule（追加）按此顺序添加，不用 nft insert（前插会把顺序颠倒）。
# 默认策略保持 accept（不拦截）；拦截只由 iptables_ssl() 选项 3 改为 drop。
ensure_nft_env() {
    nft add table inet filter 2>/dev/null
    if ! nft list chain inet filter input &>/dev/null; then
        nft add chain inet filter input '{ type filter hook input priority 0; policy accept; }' 2>/dev/null
    fi
    nft add chain inet filter script_blocked 2>/dev/null
    nft add chain inet filter script_input 2>/dev/null
    # 注意：不能把 script_input 链里的全部 ScriptManaged 规则删掉——
    # add_safe_rule()/选项3/选项4/ensure_he_protocol41 每次都会调 ensure_nft_env，
    # 全删会把之前已放行的 sing-box 端口全部清掉（开启拦截时尤其致命）。
    # 只做两件安全的事：(1) 删 input 链里放错位置的 ScriptManaged 规则（历史遗留）；
    # (2) 在 script_input 里去重，同一条规则只保留第一份。
    local dirty_handles=""
    dirty_handles=$(nft -a list chain inet filter input 2>/dev/null | awk '
        /comment "ScriptManaged"/ {
            for (i=1;i<=NF;i++)
                if ($i=="handle") print $(i+1)
        }
    ')
    for h in $dirty_handles; do
        nft delete rule inet filter input handle "$h" 2>/dev/null
    done
    declare -A _seen_rules=()
    while IFS= read -r _line; do
        [ -z "$_line" ] && continue
        local _h=$(echo "$_line" | grep -oE 'handle [0-9]+' | awk '{print $2}')
        [ -z "$_h" ] && continue
        local _key=$(echo "$_line" | sed -E 's/# handle [0-9]+//; s/[[:space:]]+/ /g')
        if [[ -n "${_seen_rules[$_key]:-}" ]]; then
            nft delete rule inet filter script_input handle "$_h" 2>/dev/null
        else
            _seen_rules[$_key]=1
        fi
    done < <(nft -a list chain inet filter script_input 2>/dev/null | grep 'comment "ScriptManaged"' || true)
    # 按正确顺序追加，缺失才加，避免重复。
    # 基础规则加不上时不能静默成功：返回 1，选项 3 会因此中止、不改 drop，
    # 否则一个缺了 System-State 的防火墙会被误认为已就绪。
    # （ct state 需要内核 nf_conntrack，极少数精简内核没有，届时这里会明确报错。）
    local _env_fail=0
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-lo"'; then
        nft add rule inet filter input iif "lo" accept comment "System-lo" 2>/dev/null || { red "错误：添加 lo 放行规则失败"; _env_fail=1; }
    fi
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-State"'; then
        nft add rule inet filter input ct state established,related accept comment "System-State" 2>/dev/null || { red "错误：添加 established/related 放行规则失败（内核可能不支持 conntrack）"; _env_fail=1; }
    fi
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-ICMPv4"'; then
        nft add rule inet filter input ip protocol icmp accept comment "System-ICMPv4" 2>/dev/null || { red "错误：添加 ICMPv4 放行规则失败"; _env_fail=1; }
    fi
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-ICMPv6"'; then
        nft add rule inet filter input ip6 nexthdr icmpv6 icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, echo-request } accept comment "System-ICMPv6" 2>/dev/null || { red "错误：添加 ICMPv6 放行规则失败"; _env_fail=1; }
    fi
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_blocked'; then
        nft add rule inet filter input jump script_blocked comment "Jump-to-Blocked" 2>/dev/null || { red "错误：添加 jump script_blocked 失败"; _env_fail=1; }
    fi
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_input'; then
        nft add rule inet filter input jump script_input comment "Jump-to-Script" 2>/dev/null || { red "错误：添加 jump script_input 失败"; _env_fail=1; }
    fi
    # 旧版用 nft insert 把 jump script_blocked 插到 input 链最前面，排在 lo 放行之前：
    # 在防火墙里关掉某端口后，本机 nginx → 127.0.0.1:该端口 也会被 drop（反代一直加载）。
    # 把它挪到最后一条 System-* 规则后面。
    local _lo_line _bj_line _anchor _bh
    _lo_line=$(nft list chain inet filter input 2>/dev/null | grep -n 'comment "System-lo"' | head -1 | cut -d: -f1)
    _bj_line=$(nft list chain inet filter input 2>/dev/null | grep -n 'jump script_blocked' | head -1 | cut -d: -f1)
    if [ -n "$_lo_line" ] && [ -n "$_bj_line" ] && [ "$_bj_line" -lt "$_lo_line" ]; then
        _anchor=$(nft -a list chain inet filter input 2>/dev/null | awk '/comment "System-(lo|State|ICMPv4|ICMPv6)"/ { for (i=1;i<=NF;i++) if ($i=="handle") h=$(i+1) } END { print h }')
        for _bh in $(nft -a list chain inet filter input 2>/dev/null | awk '/jump script_blocked/ { for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1) }'); do
            nft delete rule inet filter input handle "$_bh" 2>/dev/null
        done
        nft add rule inet filter input position "$_anchor" jump script_blocked comment "Jump-to-Blocked" 2>/dev/null ||
            nft add rule inet filter input jump script_blocked comment "Jump-to-Blocked" 2>/dev/null || _env_fail=1
    fi
    # 修复历史遗留顺序：旧脚本用 nft insert 把 jump script_input 插到了 input 链最前面，
    # 导致 jump script_blocked 在它后面，拦截规则永远晚于放行规则（被拦截的 IP/端口
    # 只要也在放行列表里就会先放行）。如果 jump script_input 在 jump script_blocked
    # 之前，删掉它并在末尾重加，恢复 lo -> state -> icmp -> blocked -> script_input。
    # 只移动这一条 jump，不动其他规则；策略为 drop 时不重排（避免瞬时缺规则）。
    if ! nft list chain inet filter input 2>/dev/null | grep -q 'policy drop'; then
        local _si_line _bl_line
        _si_line=$(nft list chain inet filter input 2>/dev/null | grep -n 'jump script_input' | head -1 | cut -d: -f1)
        _bl_line=$(nft list chain inet filter input 2>/dev/null | grep -n 'jump script_blocked' | head -1 | cut -d: -f1)
        if [ -n "$_si_line" ] && [ -n "$_bl_line" ] && [ "$_si_line" -lt "$_bl_line" ]; then
            local _si_handles
            _si_handles=$(nft -a list chain inet filter input 2>/dev/null | awk '/jump script_input/ { for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1) }')
            for h in $_si_handles; do
                nft delete rule inet filter input handle "$h" 2>/dev/null
            done
            nft add rule inet filter input jump script_input comment "Jump-to-Script" 2>/dev/null || { red "错误：重排 jump script_input 失败"; _env_fail=1; }
        fi
    fi
    return $_env_fail
}

# 辅助函数：自动安装 conntrack 
ensure_conntrack_tool() {
    if command -v conntrack >/dev/null 2>&1; then return 0; fi
    yellow "检测到未安装 conntrack，正在自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1 && apt-get install -y conntrack >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y conntrack-tools >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y conntrack-tools >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
        apk add conntrack-tools >/dev/null 2>&1
    else
        red "无法自动安装 conntrack：未识别的包管理器，跳过连接清理阶段。"
        return 1
    fi
    if command -v conntrack >/dev/null 2>&1; then
        green "conntrack 安装成功。"
        return 0
    else
        red "conntrack 安装失败，请检查网络或软件源！"
        return 1
    fi
}
# 辅助函数：确保 6in4 的 IPv4 Protocol 41 入站规则存在
ensure_he_protocol41() {
    ensure_nft_env
    if nft list chain inet filter input 2>/dev/null | grep -Eq 'ip protocol (41|ipv6) accept'; then
        return 0
    fi
    if nft list chain inet filter script_input 2>/dev/null | grep -Eq 'ip protocol (41|ipv6) accept'; then
        return 0
    fi
    if nft add rule inet filter script_input ip protocol 41 accept comment "HE-6in4" 2>/dev/null; then
        return 0
    fi
    return 1
}

flush_port_conntrack() {
    local target_p="$1"
    [ -z "$target_p" ] && return
    if ensure_conntrack_tool; then
        conntrack -D -p tcp --dport "$target_p" &>/dev/null
        conntrack -D -p udp --dport "$target_p" &>/dev/null
        conntrack -D -p tcp --sport "$target_p" &>/dev/null
        conntrack -D -p udp --sport "$target_p" &>/dev/null
    fi
}

# 添加规则
add_safe_rule() {
    local rule_spec="$1"
    [ -z "$rule_spec" ] && return 1
    ensure_nft_env
    # 不限来源的放行：清掉之前删规则时留在 script_blocked 里的同端口 drop
    if [[ "$rule_spec" =~ ^(tcp|udp)\ dport\ ([0-9]+)\ accept$ ]]; then
        local _pr="${BASH_REMATCH[1]}" _p="${BASH_REMATCH[2]}" _h
        while read -r _h; do
            [ -n "$_h" ] && nft delete rule inet filter script_blocked handle "$_h" 2>/dev/null
        done < <(nft -a list chain inet filter script_blocked 2>/dev/null |
            awk -v pr="$_pr" -v p="$_p" '$0 ~ "(^|[[:space:]])" pr " dport " p "[[:space:]].*drop" { for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1) }')
    fi
    # 全部存入 script_input 链，保持主链干净
    if ! nft insert rule inet filter script_input $rule_spec comment "ScriptManaged"; then
        red "添加 nft 规则失败，请检查语法或系统状态: $rule_spec"
        return 1
    fi
    return 0
}

check_rule_files() {
    local conf="/etc/nftables.conf"
    if ! command -v nft &> /dev/null; then return; fi
    if ! nft list table inet filter &>/dev/null; then
        # 不写 flush ruleset：加载时清空全部表会误删 Docker/fail2ban/port_manager 的表
        cat > "$conf" << EOF
table inet filter {
    chain script_blocked {
    }
    chain script_input {
    }
    chain input {
        type filter hook input priority 0; policy accept;
        iif "lo" accept comment "System-lo"
        ct state established,related accept comment "System-State"
        ip protocol icmp accept comment "System-ICMPv4"
        ip6 nexthdr icmpv6 icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, echo-request } accept comment "System-ICMPv6"
        jump script_blocked comment "Jump-to-Blocked"
        jump script_input comment "Jump-to-Script"
    }
    chain forward {
        type filter hook forward priority 0; policy accept;
    }
    chain output {
        type filter hook output priority 0; policy accept;
    }
}
EOF
        if ! nft -f "$conf" 2>/dev/null; then
            red "警告：加载 $conf 失败（可能是内核不支持 ct state），请检查 nftables"
        fi
    elif [ ! -f "$conf" ] || ! grep -q 'table inet filter' "$conf" 2>/dev/null; then
        # 表已存在但配置文件缺失/损坏：不要用 flush 重建，直接把当前规则集保存下来
        save_nft_rules 2>/dev/null || true
    fi
}

save_nft_rules() {
    local conf="/etc/nftables.conf"
    local tmp_conf="/etc/nftables.conf.tmp"
    local rules_content
    # nft list ruleset 输出的表头是 "table inet f2b-table {"（带 {），
    # /^table inet f2b-table$/ 永远匹配不到，f2b 表会一直被写进持久化文件。
    rules_content=$(nft list ruleset 2>/dev/null | awk '
        BEGIN { skip=0 }
        /^table inet f2b-table[[:space:]]*\{?$/ { skip=1; next }
        /^table / { skip=0 }
        !skip { print }
    ')
    if [ -z "$rules_content" ]; then
        return 1
    fi
    echo "flush ruleset" > "$tmp_conf"
    echo "$rules_content" >> "$tmp_conf"
    if nft -c -f "$tmp_conf" &>/dev/null; then
        # 不用 mv：/etc/nftables.conf 被 bind-mount 或设了不可变位时 mv 会失败，
        # cat 覆盖则能正常写入，也保留原文件的权限/属主。
        if cat "$tmp_conf" > "$conf" 2>/dev/null; then
            rm -f "$tmp_conf"
        else
            rm -f "$tmp_conf"
            return 1
        fi
    else
        rm -f "$tmp_conf"
        return 1
    fi
}

# ============================================================
# CDN IP 管理
# Cloudflare / Gcore / AWS CloudFront Origin Facing
# ============================================================
CDN_DIR="/etc/sing-box"
CDN_UPDATE_SCRIPT="$CDN_DIR/cdn-ip-update"
CDN_AUTO_FILE="$CDN_DIR/cdn-ip-auto"
CDN_SYSTEMD_SERVICE="/etc/systemd/system/cdn-ip-update.service"
CDN_SYSTEMD_TIMER="/etc/systemd/system/cdn-ip-update.timer"
ensure_cdn_sets() {
    ensure_nft_env
    nft list set inet filter cf_ipv4 >/dev/null 2>&1 || \
        nft add set inet filter cf_ipv4 '{ type ipv4_addr; flags interval; }' 2>/dev/null
    nft list set inet filter cf_ipv6 >/dev/null 2>&1 || \
        nft add set inet filter cf_ipv6 '{ type ipv6_addr; flags interval; }' 2>/dev/null
    nft list set inet filter gcore_ipv4 >/dev/null 2>&1 || \
        nft add set inet filter gcore_ipv4 '{ type ipv4_addr; flags interval; }' 2>/dev/null
    nft list set inet filter gcore_ipv6 >/dev/null 2>&1 || \
        nft add set inet filter gcore_ipv6 '{ type ipv6_addr; flags interval; }' 2>/dev/null
    nft list set inet filter aws_ipv4 >/dev/null 2>&1 || \
        nft add set inet filter aws_ipv4 '{ type ipv4_addr; flags interval; }' 2>/dev/null
    nft list set inet filter aws_ipv6 >/dev/null 2>&1 || \
        nft add set inet filter aws_ipv6 '{ type ipv6_addr; flags interval; }' 2>/dev/null
}
install_cdn_update_script() {
    mkdir -p "$CDN_DIR"
    cat > "$CDN_UPDATE_SCRIPT" <<'EOF'
#!/bin/bash
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
NFT_FAMILY="inet"
NFT_TABLE="filter"
TMP_DIR=""
cleanup() {
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT
log() {
    echo "[CDN] $*"
}
error() {
    echo "[CDN] ERROR: $*" >&2
}
command -v nft >/dev/null 2>&1 || {
    error "未找到 nft"
    exit 1
}
command -v curl >/dev/null 2>&1 || {
    error "未找到 curl"
    exit 1
}
command -v python3 >/dev/null 2>&1 || {
    error "未找到 python3"
    exit 1
}
ensure_set() {
    local name="$1"
    local type="$2"
    nft list set "$NFT_FAMILY" "$NFT_TABLE" "$name" >/dev/null 2>&1 && return 0
    nft add set "$NFT_FAMILY" "$NFT_TABLE" "$name" \
        "{ type $type; flags interval; }" >/dev/null 2>&1
}
ensure_sets() {
    ensure_set "cf_ipv4" "ipv4_addr" || return 1
    ensure_set "cf_ipv6" "ipv6_addr" || return 1
    ensure_set "gcore_ipv4" "ipv4_addr" || return 1
    ensure_set "gcore_ipv6" "ipv6_addr" || return 1
    ensure_set "aws_ipv4" "ipv4_addr" || return 1
    ensure_set "aws_ipv6" "ipv6_addr" || return 1
}
TMP_DIR=$(mktemp -d /tmp/cdn-ip-update.XXXXXX) || exit 1
mkdir -p "$TMP_DIR"
log "下载 Cloudflare IPv4..."
curl -4 -fsSL \
    --connect-timeout 15 \
    --max-time 60 \
    "https://www.cloudflare.com/ips-v4" \
    -o "$TMP_DIR/cf_ipv4" || {
        error "Cloudflare IPv4 下载失败"
        exit 1
    }
log "下载 Cloudflare IPv6..."
curl -fsSL \
    --connect-timeout 15 \
    --max-time 60 \
    "https://www.cloudflare.com/ips-v6" \
    -o "$TMP_DIR/cf_ipv6" || {
        error "Cloudflare IPv6 下载失败"
        exit 1
    }
log "下载 Gcore CDN IP..."
curl -fsSL \
    --connect-timeout 15 \
    --max-time 60 \
    "https://api.gcore.com/cdn/public-ip-list" \
    -o "$TMP_DIR/gcore.json" || {
        error "Gcore CDN IP 下载失败"
        exit 1
    }
python3 - "$TMP_DIR/gcore.json" "$TMP_DIR/gcore_ipv4" "$TMP_DIR/gcore_ipv6" <<'PY'
import json
import sys
import ipaddress
src = sys.argv[1]
out4 = sys.argv[2]
out6 = sys.argv[3]
with open(src, "r", encoding="utf-8") as f:
    data = json.load(f)
ipv4 = []
ipv6 = []
for value in data.get("addresses", []):
    try:
        net = ipaddress.ip_network(value, strict=False)
        if net.version == 4:
            ipv4.append(str(net))
    except Exception:
        pass
for value in data.get("addresses_v6", []):
    try:
        net = ipaddress.ip_network(value, strict=False)
        if net.version == 6:
            ipv6.append(str(net))
    except Exception:
        pass
ipv4 = sorted(set(ipv4), key=lambda x: (int(ipaddress.ip_network(x).network_address), ipaddress.ip_network(x).prefixlen))
ipv6 = sorted(set(ipv6), key=lambda x: (int(ipaddress.ip_network(x).network_address), ipaddress.ip_network(x).prefixlen))
with open(out4, "w", encoding="utf-8") as f:
    f.write("\n".join(ipv4))
    if ipv4:
        f.write("\n")
with open(out6, "w", encoding="utf-8") as f:
    f.write("\n".join(ipv6))
    if ipv6:
        f.write("\n")
if not ipv4:
    sys.exit(2)
if not ipv6:
    sys.exit(3)
PY
[ $? -ne 0 ] && {
    error "Gcore CDN IP 数据解析失败"
    exit 1
}
log "下载 AWS IP ranges..."
curl -fsSL \
    --connect-timeout 15 \
    --max-time 120 \
    "https://ip-ranges.amazonaws.com/ip-ranges.json" \
    -o "$TMP_DIR/aws.json" || {
        error "AWS IP ranges 下载失败"
        exit 1
    }
python3 - "$TMP_DIR/aws.json" "$TMP_DIR/aws_ipv4" "$TMP_DIR/aws_ipv6" <<'PY'
import json
import sys
import ipaddress
src = sys.argv[1]
out4 = sys.argv[2]
out6 = sys.argv[3]
with open(src, "r", encoding="utf-8") as f:
    data = json.load(f)
ipv4 = []
ipv6 = []
for item in data.get("prefixes", []):
    if item.get("service") != "CLOUDFRONT_ORIGIN_FACING":
        continue
    value = item.get("ip_prefix")
    if value:
        try:
            net = ipaddress.ip_network(value, strict=False)
            if net.version == 4:
                ipv4.append(str(net))
        except Exception:
            pass
for item in data.get("ipv6_prefixes", []):
    if item.get("service") != "CLOUDFRONT_ORIGIN_FACING":
        continue
    value = item.get("ipv6_prefix")
    if value:
        try:
            net = ipaddress.ip_network(value, strict=False)
            if net.version == 6:
                ipv6.append(str(net))
        except Exception:
            pass
ipv4 = sorted(set(ipv4), key=lambda x: (int(ipaddress.ip_network(x).network_address), ipaddress.ip_network(x).prefixlen))
ipv6 = sorted(set(ipv6), key=lambda x: (int(ipaddress.ip_network(x).network_address), ipaddress.ip_network(x).prefixlen))
with open(out4, "w", encoding="utf-8") as f:
    f.write("\n".join(ipv4))
    if ipv4:
        f.write("\n")
with open(out6, "w", encoding="utf-8") as f:
    f.write("\n".join(ipv6))
    if ipv6:
        f.write("\n")
if not ipv4:
    sys.exit(2)
if not ipv6:
    sys.exit(3)
PY
[ $? -ne 0 ] && {
    error "AWS CloudFront Origin Facing IP 数据解析失败"
    exit 1
}
validate_file() {
    local file="$1"
    local family="$2"
    [ -s "$file" ] || return 1
    if [ "$family" = "ipv4" ]; then
        grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$file" || return 1
    else
        grep -Eq '^[0-9A-Fa-f:]+/[0-9]+$' "$file" || return 1
    fi
    return 0
}
validate_file "$TMP_DIR/cf_ipv4" ipv4 || {
    error "Cloudflare IPv4 数据验证失败"
    exit 1
}
validate_file "$TMP_DIR/cf_ipv6" ipv6 || {
    error "Cloudflare IPv6 数据验证失败"
    exit 1
}
validate_file "$TMP_DIR/gcore_ipv4" ipv4 || {
    error "Gcore IPv4 数据验证失败"
    exit 1
}
validate_file "$TMP_DIR/gcore_ipv6" ipv6 || {
    error "Gcore IPv6 数据验证失败"
    exit 1
}
validate_file "$TMP_DIR/aws_ipv4" ipv4 || {
    error "AWS CloudFront IPv4 数据验证失败"
    exit 1
}
validate_file "$TMP_DIR/aws_ipv6" ipv6 || {
    error "AWS CloudFront IPv6 数据验证失败"
    exit 1
}
ensure_sets || {
    error "创建 nftables CDN set 失败"
    exit 1
}
CF4=$(wc -l < "$TMP_DIR/cf_ipv4")
CF6=$(wc -l < "$TMP_DIR/cf_ipv6")
GC4=$(wc -l < "$TMP_DIR/gcore_ipv4")
GC6=$(wc -l < "$TMP_DIR/gcore_ipv6")
AWS4=$(wc -l < "$TMP_DIR/aws_ipv4")
AWS6=$(wc -l < "$TMP_DIR/aws_ipv6")
log "Cloudflare IPv4: $CF4"
log "Cloudflare IPv6: $CF6"
log "Gcore IPv4:      $GC4"
log "Gcore IPv6:      $GC6"
log "AWS CloudFront v4: $AWS4"
log "AWS CloudFront v6: $AWS6"
NFT_FILE="$TMP_DIR/update.nft"
cat > "$NFT_FILE" <<NFT_EOF
flush set inet filter cf_ipv4
add element inet filter cf_ipv4 { $(paste -sd, "$TMP_DIR/cf_ipv4") }
flush set inet filter cf_ipv6
add element inet filter cf_ipv6 { $(paste -sd, "$TMP_DIR/cf_ipv6") }
flush set inet filter gcore_ipv4
add element inet filter gcore_ipv4 { $(paste -sd, "$TMP_DIR/gcore_ipv4") }
flush set inet filter gcore_ipv6
add element inet filter gcore_ipv6 { $(paste -sd, "$TMP_DIR/gcore_ipv6") }
flush set inet filter aws_ipv4
add element inet filter aws_ipv4 { $(paste -sd, "$TMP_DIR/aws_ipv4") }
flush set inet filter aws_ipv6
add element inet filter aws_ipv6 { $(paste -sd, "$TMP_DIR/aws_ipv6") }
NFT_EOF
log "更新 nftables CDN IP..."
nft -f "$NFT_FILE" || {
    error "nftables 更新失败"
    error "原有 CDN IP 未被主动清空"
    exit 1
}
printf 'CF4=%s\nCF6=%s\nGC4=%s\nGC6=%s\nAWS4=%s\nAWS6=%s\n' \
    "$CF4" "$CF6" "$GC4" "$GC6" "$AWS4" "$AWS6" \
    > /etc/sing-box/cdn-ip-counts
date '+%Y-%m-%d %H:%M:%S' > "/etc/sing-box/cdn-ip-last-update"
log "CDN IP 更新成功"
EOF
    chmod +x "$CDN_UPDATE_SCRIPT"
}
install_cdn_auto_update() {
    mkdir -p /etc/sing-box
    cat > /etc/systemd/system/cdn-ip-update.service <<'EOF'
[Unit]
Description=CDN IP whitelist update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/etc/sing-box/cdn-ip-update
EOF

    cat > /etc/systemd/system/cdn-ip-update.timer <<'EOF'
[Unit]
Description=Automatic CDN IP whitelist update

[Timer]
OnBootSec=5min
OnUnitActiveSec=24h
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
}
cdn_auto_update_enable() {
    mkdir -p /etc/sing-box

    install_cdn_auto_update

    echo "1" > /etc/sing-box/cdn-ip-auto

    systemctl enable --now cdn-ip-update.timer >/dev/null 2>&1

    green "CDN IP 自动更新已开启"
    echo "更新周期：每 24 小时"
}
cdn_auto_update_disable() {
    echo "0" > /etc/sing-box/cdn-ip-auto

    systemctl disable --now cdn-ip-update.timer >/dev/null 2>&1

    yellow "CDN IP 自动更新已关闭"
}
cdn_auto_update_toggle() {
    if [ -f /etc/sing-box/cdn-ip-auto ] &&
       [ "$(cat /etc/sing-box/cdn-ip-auto 2>/dev/null)" = "1" ]; then
        cdn_auto_update_disable
    else
        cdn_auto_update_enable
    fi
}
cdn_ip_status() {
    echo ""
    echo "========================================"
    echo "           CDN IP 当前状态"
    echo "========================================"
    echo ""
    local CF4=0 CF6=0 GC4=0 GC6=0 AWS4=0 AWS6=0
    local count_file="/etc/sing-box/cdn-ip-counts"

    if [ -f "$count_file" ]; then
        while IFS='=' read -r key value; do
            case "$key" in
                CF4) CF4="$value" ;;
                CF6) CF6="$value" ;;
                GC4) GC4="$value" ;;
                GC6) GC6="$value" ;;
                AWS4) AWS4="$value" ;;
                AWS6) AWS6="$value" ;;
            esac
        done < "$count_file"
    fi

    echo "Cloudflare IPv4       : $CF4"
    echo "Cloudflare IPv6       : $CF6"
    echo "Gcore IPv4            : $GC4"
    echo "Gcore IPv6            : $GC6"
    echo "AWS CloudFront IPv4   : $AWS4"
    echo "AWS CloudFront IPv6   : $AWS6"

    echo ""
    if [ -f /etc/sing-box/cdn-ip-auto ] &&
       [ "$(cat /etc/sing-box/cdn-ip-auto 2>/dev/null)" = "1" ]; then
        green "自动更新：已开启"
    else
        yellow "自动更新：已关闭"
    fi

    if [ -f /etc/sing-box/cdn-ip-last-update ]; then
        echo "最后更新：$(cat /etc/sing-box/cdn-ip-last-update)"
    else
        echo "最后更新：从未更新"
    fi

    echo ""
}

cdn_ip_manager() {
    mkdir -p /etc/sing-box
    ensure_cdn_sets
    if [ ! -x "$CDN_UPDATE_SCRIPT" ]; then
        install_cdn_update_script
    fi
    while true; do
        clear
        echo "========================================"
        echo "             CDN IP 管理"
        echo "========================================"
        echo ""
        if [ -f /etc/sing-box/cdn-ip-auto ] &&
           [ "$(cat /etc/sing-box/cdn-ip-auto 2>/dev/null)" = "1" ]; then
            echo "自动更新：已开启"
        else
            echo "自动更新：已关闭"
        fi
        echo ""
        if [ -f /etc/sing-box/cdn-ip-last-update ]; then
            echo "最后更新：$(cat /etc/sing-box/cdn-ip-last-update)"
        else
            echo "最后更新：从未更新"
        fi

        echo ""
        echo " 1. 手动更新 CDN IP"
        echo " 2. 开启/关闭自动更新"
        echo " 3. 查看 CDN IP 数量"
        echo " 0. 返回"
        echo ""

        reading "请选择: " cdn_menu

        case "$cdn_menu" in
            1)
    clear
    if [ ! -x "$CDN_UPDATE_SCRIPT" ]; then
        echo "正在初始化 CDN IP 更新程序..."
        install_cdn_update_script || {
            red "CDN IP 更新程序创建失败"
            echo ""
            read -r -p "按 Enter 返回..."
            continue
        }
    fi
    "$CDN_UPDATE_SCRIPT"
    echo ""
    read -r -p "按 Enter 返回..."
    ;;
            2)
                cdn_auto_update_toggle
                echo ""
                read -r -p "按 Enter 返回..."
                ;;
            3)
                clear
                cdn_ip_status
                read -r -p "按 Enter 返回..."
                ;;
            0)
                return
                ;;
            *)
                red "无效选择"
                sleep 1
                ;;
        esac
    done
}
#vps秘钥登录
setup_ssh_key_only() {
    clear
    echo "========================================"
    echo "       VPS SSH 密钥登录一键重置"
    echo "========================================"
    echo ""
    if [ "$(id -u)" != "0" ]; then
        echo "错误：必须使用 root 执行"
        return 1
    fi
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "正在安装 ssh-keygen..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq && apt-get install -y openssh-client >/dev/null 2>&1 || {
                echo "错误：ssh-keygen 安装失败"
                return 1
            }
        else
            echo "错误：仅支持 Debian / Ubuntu"
            return 1
        fi
    fi
    local ssh_dir="/root/.ssh"
    local key_file="$ssh_dir/id_ed25519"
    local pub_file="$key_file.pub"
    local auth_file="$ssh_dir/authorized_keys"
    local config_dir="/etc/ssh/sshd_config.d"
    local config_file="$config_dir/99-key-only.conf"
    local backup_dir="/root/ssh-config-backup"
    local timestamp
    timestamp="$(date +%Y%m%d_%H%M%S)"
    if sshd -T 2>/dev/null | grep -qE '^permitrootlogin no$'; then
        echo "错误：当前 SSH 设置为 PermitRootLogin no，root 密钥无法登录，关闭密码后会失联，已中止"
        return 1
    fi
    mkdir -p "$ssh_dir" "$config_dir" "$backup_dir"
    chmod 700 "$ssh_dir"
    [ -f "$auth_file" ] && cp -a "$auth_file" "$backup_dir/authorized_keys.$timestamp"
    # 第 5 步之后任何失败都整体回滚，避免“密码已关、新密钥没给出”导致失联
    _key_rollback() {
        echo "正在回滚 SSH 配置..."
        [ -f "$backup_dir/sshd_config.$timestamp" ] && cp -a "$backup_dir/sshd_config.$timestamp" /etc/ssh/sshd_config
        local bf
        for bf in "$backup_dir"/*.conf."$timestamp"; do
            [ -f "$bf" ] || continue
            cp -a "$bf" "/etc/ssh/sshd_config.d/$(basename "$bf" ".$timestamp")"
        done
        rm -f "$config_file"
        if [ -f "$backup_dir/authorized_keys.$timestamp" ]; then
            cp -a "$backup_dir/authorized_keys.$timestamp" "$auth_file"
        fi
        [ -f "$key_file.bak.$timestamp" ] && mv -f "$key_file.bak.$timestamp" "$key_file"
        [ -f "$pub_file.bak.$timestamp" ] && mv -f "$pub_file.bak.$timestamp" "$pub_file"
        systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || rc-service sshd reload 2>/dev/null
        echo "已恢复原 SSH 配置和原 authorized_keys"
    }
    echo "[1/8] 生成全新 ED25519 密钥..."
    [ -f "$key_file" ] && mv -f "$key_file" "$key_file.bak.$timestamp"
    [ -f "$pub_file" ] && mv -f "$pub_file" "$pub_file.bak.$timestamp"
    if ! ssh-keygen -t ed25519 -f "$key_file" -N "" -C "root@$(hostname)-$timestamp" >/dev/null 2>&1; then
        echo "错误：密钥生成失败"
        return 1
    fi
    chmod 600 "$key_file"
    chmod 644 "$pub_file"
    echo "[2/8] 安装新公钥..."
    cat "$pub_file" > "$auth_file"
    chmod 600 "$auth_file"
    if ! grep -qxF "$(cat "$pub_file")" "$auth_file"; then
        echo "错误：公钥写入失败"
        return 1
    fi
    echo "[3/8] 备份全部 SSH 配置..."
    cp -a /etc/ssh/sshd_config "$backup_dir/sshd_config.$timestamp"
    for f in /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$f" ] || continue
        cp -a "$f" "$backup_dir/$(basename "$f").$timestamp"
    done
    echo "[4/8] 扫描所有 SSH 配置..."
    grep -RniE '^[[:space:]]*(PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication)[[:space:]]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null || true
    echo ""
    echo "[5/8] 关闭所有密码/交互式认证..."
    find /etc/ssh/sshd_config.d -type f -name '*.conf' -print0 2>/dev/null | while IFS= read -r -d '' f; do
        sed -i -E 's/^[[:space:]]*PasswordAuthentication[[:space:]]+.*/PasswordAuthentication no/' "$f"
        sed -i -E 's/^[[:space:]]*KbdInteractiveAuthentication[[:space:]]+.*/KbdInteractiveAuthentication no/' "$f"
        sed -i -E 's/^[[:space:]]*ChallengeResponseAuthentication[[:space:]]+.*/ChallengeResponseAuthentication no/' "$f"
    done
    sed -i -E 's/^[[:space:]]*PasswordAuthentication[[:space:]]+.*/PasswordAuthentication no/' /etc/ssh/sshd_config
    sed -i -E 's/^[[:space:]]*KbdInteractiveAuthentication[[:space:]]+.*/KbdInteractiveAuthentication no/' /etc/ssh/sshd_config
    sed -i -E 's/^[[:space:]]*ChallengeResponseAuthentication[[:space:]]+.*/ChallengeResponseAuthentication no/' /etc/ssh/sshd_config
    cat > "$config_file" <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
EOF
    echo "[6/8] 检查 SSH 配置..."
    if ! sshd -t 2>/dev/null; then
        echo "错误：SSH 配置检查失败"
        _key_rollback; return 1
    fi
    echo ""
    echo "最终生效配置："
    sshd -T | grep -Ei 'pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|authenticationmethods'
    echo ""
    if sshd -T | grep -q '^passwordauthentication yes'; then
        echo "错误：密码登录仍然开启"
        _key_rollback; return 1
    fi
    if sshd -T | grep -q '^kbdinteractiveauthentication yes'; then
        echo "错误：键盘交互登录仍然开启"
        _key_rollback; return 1
    fi
    echo "[7/8] 重新加载 SSH..."
    local ssh_service=""
    if systemctl list-unit-files 2>/dev/null | grep -q '^ssh.service'; then
        ssh_service="ssh"
    elif systemctl list-unit-files 2>/dev/null | grep -q '^sshd.service'; then
        ssh_service="sshd"
    fi
    if [ -n "$ssh_service" ]; then
        if ! systemctl reload "$ssh_service" 2>/dev/null; then
            systemctl restart "$ssh_service" || {
                echo "错误：SSH 服务重启失败"
                _key_rollback; return 1
            }
        fi
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service sshd reload || {
            echo "错误：SSH reload 失败"
            _key_rollback; return 1
        }
    else
        echo "错误：无法找到 SSH 服务"
        _key_rollback; return 1
    fi
    echo "[8/8] 再次验证..."
    local final_config
    final_config="$(sshd -T 2>/dev/null)"
    echo "$final_config" | grep -Ei 'pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|authenticationmethods'
    if ! echo "$final_config" | grep -q '^pubkeyauthentication yes$' || ! echo "$final_config" | grep -q '^passwordauthentication no$' || ! echo "$final_config" | grep -q '^kbdinteractiveauthentication no$'; then
        echo ""
        echo "错误：SSH 最终配置验证失败"
        _key_rollback; return 1
    fi
    echo ""
    echo "========================================"
    echo "       SSH 密钥重置成功"
    echo "========================================"
    echo ""
    echo "========================================"
    echo "        ★★★ 请复制下面的私钥 ★★★"
    echo "========================================"
    echo ""
    cat "$key_file"
    echo ""
    echo "========================================"
    echo "        ★★★ 私钥复制结束 ★★★"
    echo "========================================"
    echo ""
    echo "密码登录：已关闭"
    echo "键盘交互登录：已关闭"
    echo "密钥登录：已开启"
    echo ""
    echo "每次执行此函数 = 重新生成全新密钥"
    echo ""
}

# Iptables简单管理
ipt_msg() { echo -e "${1}${2}\033[0m"; }
iptables_ssl() {
    check_and_install_nftables
    clear
    check_rule_files
    local tag="ScriptManaged"
    
    local status_text=""
    local mode_text=""
    local svc_status=$(systemctl is-active nftables 2>/dev/null)
    local pm_status=$(systemctl is-active port_manager 2>/dev/null)
    
    local policy=$(nft list chain inet filter input 2>/dev/null | awk '/policy/ {print $NF}' | tr -d ';')
    local rule_count=$(nft list ruleset 2>/dev/null | grep -vE "^table|^chain|^}" | wc -l)

    if ! command -v nft &> /dev/null; then
        status_text="\033[0;31m未安装\033[0m"
        mode_text="\033[0;37m未知\033[0m"
    elif [ "$rule_count" -gt 0 ] || [ "$svc_status" == "active" ]; then
        status_text="\033[0;32m运行中\033[0m"
        if [ "$policy" == "drop" ]; then
            mode_text="\033[0;32m开启\033[0m"
        else
            mode_text="\033[0;31m关闭\033[0m"
        fi
    else
        status_text="\033[0;31m已停止\033[0m"
        mode_text="\033[0;37m未拦截\033[0m"
    fi
	
	local ssh_p=""
    if command -v sshd &>/dev/null; then
    ssh_p=$(sshd -T 2>/dev/null | awk '$1=="port" && $2 ~ /^[0-9]+$/ {print $2}')
    fi
    if [ -z "$ssh_p" ]; then
    ssh_p=$(grep -iE "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '$2 ~ /^[0-9]+$/ {print $2}')
    fi
    [ -z "$ssh_p" ] && ssh_p="22"

    local nat_rules=$(nft list ruleset 2>/dev/null | awk '/dnat to/ {
        port=""; to="";
        for(i=1;i<=NF;i++){
            if($i=="dport") port=$(i+1);
            if($i=="to") to=$(i+1);
        }
        if(port != "") { print " 端口:" port " -> 转发至:" to }
    }')
    [ -z "$nat_rules" ] && nat_rules="  暂无转发规则"
	
    echo ""
    green "=== 防火墙与流量管理面板 ==="
    echo -e "防火墙状态: $status_text"
    echo -e "拦截模式: $mode_text"
    
    # 联动显示选项 8 流量管控服务状态
    if [ "$pm_status" == "active" ]; then
        local pm_cnt=$(ls -1 /etc/port_manager/*.conf 2>/dev/null | wc -l)
        echo -e "流量管控: \033[0;32m运行中\033[0m (已设置 $pm_cnt 个端口)"
    else
        echo -e "流量管控: \033[0;37m未启用\033[0m"
    fi
    
    ipt_msg "\033[0;36m" "系统当前 SSH 端口: ${ssh_p}"
    echo -e "\033[0;33m$nat_rules\033[0m"
    skyblue "---------------------------"

    ipt_msg "\033[0;33m" "已在防火墙放行的端口:"
    printf "%-13s %-19s %-15s\n" "端口号" "所属服务" "说明"   

        local allowed_ports=""
    if command -v nft &> /dev/null; then
        allowed_ports=$(nft list chain inet filter script_input 2>/dev/null | awk '/dport.*accept/ {
            for(i=1;i<=NF;i++) if($i=="dport") { print $(i+1); break; }
        }' | tr -d '{};' | tr ',' '\n' | grep -E "^[0-9]+$" | sort -un)
        
        for port in $allowed_ports; do
            local is_script=$(nft list chain inet filter script_input 2>/dev/null | grep -E "dport.*$port.*$tag")
            local note="系统/手动"
            [ -n "$is_script" ] && note="脚本放行"
            
            if [ -f "/etc/port_manager/${port}.conf" ]; then
                note="${note}[限速中]"
            fi
            
            local name="未运行"
            local ss_line=$(ss -tunlp | grep ":$port " | head -n1)
            if [[ "$ss_line" =~ \"([^\"]+)\" ]]; then
                name="${BASH_REMATCH[1]}"
            fi
            printf "\033[0;32m%-10s %-15s %-10s\033[0m\n" "$port" "$name" "$note"
        done
    fi
    
    echo -e "\033[0;36m---------------------------\033[0m"
    ipt_msg "\033[0;35m" "检测到正在运行但【未放行】的端口"
    printf "%-13s %-19s %-15s\n" "端口号"    "所属服务"    "监听IP/状态"    
    ss -tunlp | awk 'NR>1 {
        addr = $5; n = split(addr, a, ":"); port = a[n];
        ip = ""; for(i=1; i<n; i++) ip = (ip == "" ? a[i] : ip ":" a[i]);
        if (ip ~ /:/ || ip ~ /\[/) next;
        if (ip == "" || ip == "*") ip = "0.0.0.0";
        name = "未知服务"; if ($NF ~ /"/) { split($NF, s, "\""); name = s[2] }
        if (port ~ /^[0-9]+$/ && port > 0) print port, name, ip}' | sort -un | sort -n -k1,1 | while read -r p_port p_name p_ip; do
        if ! echo "$allowed_ports" | grep -qw "$p_port"; then
            local warn_extra=""
            if [ -f "/etc/port_manager/${p_port}.conf" ]; then
                warn_extra=" (已限速但未放行!)"
            fi
            printf "\033[0;31m%-10s %-15s %-10s\033[0m\n" "$p_port" "$p_name" "${p_ip}${warn_extra}"
        fi
    done
    skyblue "---------------------------"
    green "1. 开启端口"
    green "2. 管理端口"
    green "3. 开启拦截"
    green "4. 关闭拦截"
    green "5. 安装更新"
    green "6. 停止运行"
    green "7. 程序重启"
    red   "8. 端口流量网速设置"
    green "9. 清理未运行端口"
	green "10. 修改SSH连接端口"	
	green "11. VPS开启秘钥登录"	
	green "12. fail2ban"	
    purple "0. 回主菜单"
    skyblue "------------"
    reading "\n请输入选择: " ipt_choice
    case "${ipt_choice}" in
                  1)
            read -p "请输入要开放的端口号: " o_port
            if [ -z "$o_port" ]; then
                yellow "未输入端口号，操作已取消。"
            elif ! [[ "$o_port" =~ ^[0-9]+$ ]] || [ "$o_port" -le 0 ] || [ "$o_port" -gt 65535 ]; then
                red "错误：请输入有效的端口号 (1-65535)"
            else
                echo -e "\n请选择放行协议:"
                echo -e " 1. TCP"
                echo -e " 2. UDP"
                echo -e " 3. TCP + UDP (默认)"
                read -p "请输入选择 [1-3] (默认 3): " proto_choice
                local proto_list=()
                case "${proto_choice}" in
                    1) proto_list=("tcp") ;;
                    2) proto_list=("udp") ;;
                    *) proto_list=("tcp" "udp") ;;
                esac
                echo -e "\n请选择允许访问的 IP 模式:"
                echo -e " 1. 特定 IP 访问 (支持输入多个，空格分隔)"
                echo -e " 2. 仅允许所有 IPv4 访问"
                echo -e " 3. 仅允许所有 IPv6 访问"
                read -p "请输入选择 [1-3] (默认不限制 IP): " ip_choice
                local custom_ips=""
                if [ "${ip_choice}" == "1" ]; then
                    read -p "请输入允许连接的 IP (多个 IP 请用空格分隔): " custom_ips
                fi
                # 先校验自定义 IP，校验失败直接中止，不要删旧规则（否则端口会被关掉）
                if [ "${ip_choice}" == "1" ] && [ -n "$custom_ips" ]; then
                    for ip in $custom_ips; do
                        if ! validate_ip_or_cidr "$ip"; then
                            red "错误：IP/CIDR 无效：$ip，操作已取消，旧规则未动。"
                            sleep 1
                            iptables_ssl
                            return
                        fi
                    done
                fi
                nft add chain inet filter script_blocked 2>/dev/null
                if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_blocked'; then
                    ensure_nft_env >/dev/null 2>&1
                fi
                for proto in "${proto_list[@]}"; do
                    while read -r h; do
                        [ -z "$h" ] && continue
                        nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
                    done < <(
                        nft -a list chain inet filter script_blocked 2>/dev/null |
                        awk -v proto="$proto" -v port="$o_port" '
                            $0 ~ proto " dport " port "([ ;,]|$)" && $0 ~ / drop/ {
                                for (i=1;i<=NF;i++)
                                    if ($i=="handle") print $(i+1)
                            }
                        '
                    )
                done
                purge_port_rules "$o_port"
                local add_failed=0
                case "${ip_choice}" in
                    1)
                        if [ -z "$custom_ips" ]; then
                            for proto in "${proto_list[@]}"; do
                                add_safe_rule "$proto dport $o_port accept" || add_failed=1
                            done
                        else
                            for proto in "${proto_list[@]}"; do
                                for ip in $custom_ips; do
                                    if [[ "$ip" == *:* ]]; then
                                        add_safe_rule "ip6 saddr $ip $proto dport $o_port accept" || add_failed=1
                                    else
                                        add_safe_rule "ip saddr $ip $proto dport $o_port accept" || add_failed=1
                                    fi
                                done
                            done
                        fi
                        ;;
                    2)
                        for proto in "${proto_list[@]}"; do
                            add_safe_rule "meta nfproto ipv4 $proto dport $o_port accept" || add_failed=1
                        done
                        ;;
                    3)
                        for proto in "${proto_list[@]}"; do
                            add_safe_rule "meta nfproto ipv6 $proto dport $o_port accept" || add_failed=1
                        done
                        ;;
                    *)
                        for proto in "${proto_list[@]}"; do
                            add_safe_rule "$proto dport $o_port accept" || add_failed=1
                        done
                        ;;
                esac
                if [ "$add_failed" -eq 0 ]; then
                    save_nft_rules
                    flush_port_conntrack "$o_port"
                    green "成功：端口 $o_port 已重新放行 (${proto_list[*]})"
                else
                    red "错误：放行端口失败！请检查 IP 格式或 nftables 语法。"
                fi
            fi
            sleep 1 && iptables_ssl ;;
                        2)
            clear
            local raw_rules=$(nft -a list chain inet filter script_input 2>/dev/null | grep 'dport')
            if [ -z "$raw_rules" ]; then
                green "=== 当前防火墙端口规则列表 ==="
                yellow "当前没有检测到任何已放行的端口规则。"
                echo ""
                reading "按回车键返回主菜单..." dummy_var
            else
                green "=== 当前防火墙端口规则列表 ==="
                printf "${green}%-8s %-12s %-12s %-25s${re}\n" "序号" "端口号" "协议" "允许的 IP"
                skyblue "------------------------------------------------------------"
                local rule_handles=()
                local rule_port=()
                local rule_proto=()
                local rule_ip=()
                local rule_count=0
                while read -r line; do
                    [ -z "$line" ] && continue
                    local h=$(echo "$line" | grep -oE 'handle [0-9]+' | awk '{print $2}')
                    local p=$(echo "$line" | grep -oE 'dport [0-9]+' | awk '{print $2}')
                    [ -z "$h" ] || [ -z "$p" ] && continue
                    local proto="tcp"
                    if echo "$line" | grep -qw "udp"; then
                        proto="udp"
                    fi
                    local ip_limit="所有 IP"
                    if echo "$line" | grep -q "saddr @gcore_ipv4"; then
                    ip_limit="Gcore IPv4"
                    elif echo "$line" | grep -q "saddr @gcore_ipv6"; then
                    ip_limit="Gcore IPv6"
                    elif echo "$line" | grep -q "saddr @aws_ipv4"; then
                    ip_limit="CloudFront IPv4"
                    elif echo "$line" | grep -q "saddr @aws_ipv6"; then
                    ip_limit="CloudFront IPv6"
                    elif echo "$line" | grep -q "saddr @cf_ipv4"; then
                    ip_limit="Cloudflare IPv4"
                    elif echo "$line" | grep -q "saddr @cf_ipv6"; then
                    ip_limit="Cloudflare IPv6"
                    elif echo "$line" | grep -q "meta nfproto ipv4" || echo "$line" | grep -q "saddr 0.0.0.0/0"; then
                    ip_limit="仅 IPv4"
                    elif echo "$line" | grep -q "meta nfproto ipv6" || echo "$line" | grep -q "saddr ::/0"; then
                    ip_limit="仅 IPv6"
                    elif echo "$line" | grep -q "saddr"; then
                    ip_limit=$(echo "$line" | grep -oE 'saddr [0-9a-fA-F:./]+' | awk '{print $2}')
                    fi
                    ((rule_count++))
                    rule_handles[$rule_count]="$h"
                    rule_port[$rule_count]="$p"
                    rule_proto[$rule_count]="$proto"
                    rule_ip[$rule_count]="$ip_limit"
                done <<< "$raw_rules"
                for ((i=1; i<=rule_count; i++)); do
                    printf "${green}%-8s %-12s %-12s %-25s${re}\n" "[$i]" "${rule_port[$i]}" "${rule_proto[$i]}" "${rule_ip[$i]}"
                done
                skyblue "------------------------------------------------------------"
                green " [0] 返回主菜单"
                echo -e "操作提示：输入${green}数字${re}(修改规则) | 输入 ${red}d+数字${re}(删除规则, 如 ${red}d1${re}) | 输入 ${green}0${re}(返回)"
                reading "请输入指令: " input_cmd
                input_cmd=$(echo "$input_cmd" | xargs)
                if [ -z "$input_cmd" ] || [ "$input_cmd" == "0" ]; then
                    :
                elif [[ "$input_cmd" =~ ^[dD]\ *([0-9]+)$ ]]; then
                    local sel_idx="${BASH_REMATCH[1]}"
                    if [ "$sel_idx" -ge 1 ] && [ "$sel_idx" -le "$rule_count" ]; then
                        local target_port="${rule_port[$sel_idx]}"
                        local target_proto="${rule_proto[$sel_idx]}"
                        local target_handle="${rule_handles[$sel_idx]}"
                        nft add chain inet filter script_blocked 2>/dev/null
                        if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_blocked'; then
                            ensure_nft_env >/dev/null 2>&1
                        fi
                        if [ -n "$target_handle" ]; then
                            nft delete rule inet filter script_input handle "$target_handle" 2>/dev/null
                        fi
                        while read -r h; do
                            [ -z "$h" ] && continue
                            nft delete rule inet filter input handle "$h" 2>/dev/null
                        done < <(
                            nft -a list chain inet filter input 2>/dev/null |
                            awk -v proto="$target_proto" -v port="$target_port" '
                                $0 ~ proto " dport " port " accept" && $0 ~ /comment "ScriptManaged"/ {
                                    for (i=1;i<=NF;i++)
                                        if ($i=="handle") print $(i+1)
                                }
                            '
                        )
                        local remain_rule=0
                        if nft list chain inet filter script_input 2>/dev/null |
                            grep -qE '(^|[[:space:]])'"$target_proto"' dport '"$target_port"' .*accept.*comment "ScriptManaged"'; then
                            remain_rule=1
                        fi
                        while read -r h; do
                            [ -z "$h" ] && continue
                            nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
                        done < <(
                            nft -a list chain inet filter script_blocked 2>/dev/null |
                            awk -v proto="$target_proto" -v port="$target_port" '
                                $0 ~ proto " dport " port " drop" {
                                    for (i=1;i<=NF;i++)
                                        if ($i=="handle") print $(i+1)
                                }
                            '
                        )
                        # SSH 端口绝不加 drop，避免把自己锁在外面
                        if [ "$target_proto" = "tcp" ]; then
                            case " $(get_ssh_ports) " in *" $target_port "*) remain_rule=1; yellow "提示：$target_port 是 SSH 端口，未添加拦截规则" ;; esac
                        fi
                        if [ "$remain_rule" -eq 0 ]; then
                            nft add rule inet filter script_blocked "$target_proto" dport "$target_port" drop 2>/dev/null
                        fi
                        flush_port_conntrack "$target_port"
                        save_nft_rules
                        green "成功：已删除 $target_proto/$target_port 这条规则"
                    else
                        red "错误：找不到序号为 [$sel_idx] 的规则！"
                    fi
                elif [[ "$input_cmd" =~ ^[0-9]+$ ]]; then
                    local sel_idx="$input_cmd"
                    if [ "$sel_idx" -ge 1 ] && [ "$sel_idx" -le "$rule_count" ]; then
                        local curr_port="${rule_port[$sel_idx]}"
                        local curr_proto="${rule_proto[$sel_idx]}"
                        green "\n正在修改序号 [$sel_idx] 的规则 (当前: 端口 $curr_port / $curr_proto):"
                        echo ""
                        echo "请选择放行协议:"
                        echo " 1. TCP"
                        echo " 2. UDP"
                        echo " 3. TCP + UDP (默认)"
                        reading "请输入选择 [1-3] (默认 3): " proto_choice
                        local proto_list=()
                        case "${proto_choice}" in
                            1) proto_list=("tcp") ;;
                            2) proto_list=("udp") ;;
                            *) proto_list=("tcp" "udp") ;;
                        esac
                        echo ""
                        echo " 1. 特定 IP 访问 (支持输入多个，空格分隔)"
                        echo " 2. 仅允许所有 IPv4 访问"
                        echo " 3. 仅允许所有 IPv6 访问"
                        echo " 4. 仅允许 CDN IP 访问"
                        reading "请输入选择 [1-4] (默认不限制 IP): " ip_choice
local custom_ips=""
if [ -z "$ip_choice" ]; then
    ip_choice="0"
fi
if [[ ! "$ip_choice" =~ ^[0-4]$ ]]; then
    red "错误：IP 类型选择无效，请输入 1-4"
    sleep 1
    iptables_ssl
    return
fi
if [ "${ip_choice}" == "1" ]; then
    reading "请输入允许连接的 IP (多个 IP 请用空格分隔): " custom_ips
fi
# 先校验自定义 IP，校验失败直接中止，不要删旧规则
if [ "${ip_choice}" == "1" ] && [ -n "$custom_ips" ]; then
    for ip in $custom_ips; do
        if ! validate_ip_or_cidr "$ip"; then
            red "错误：IP/CIDR 无效：$ip，操作已取消，旧规则未动。"
            sleep 1
            iptables_ssl
            return
        fi
    done
fi
local cdn_choice=""
if [ "${ip_choice}" == "4" ]; then
    local cdn_set_count=0
    for cdn_set in cf_ipv4 cf_ipv6 gcore_ipv4 gcore_ipv6 aws_ipv4 aws_ipv6; do
        local set_count=0
        set_count=$(nft list set inet filter "$cdn_set" 2>/dev/null |
            awk '/elements = \{/{flag=1; sub(/.*elements = \{/,"")} flag{gsub(/[{},;]/,""); for(i=1;i<=NF;i++) if($i!="") count++} END{print count+0}')
        cdn_set_count=$((cdn_set_count + set_count))
    done
    if [ "$cdn_set_count" -eq 0 ]; then
        yellow "检测到 CDN IP 尚未同步，正在打开 CDN IP 管理..."
        sleep 1
        cdn_ip_manager
        cdn_set_count=0
        for cdn_set in cf_ipv4 cf_ipv6 gcore_ipv4 gcore_ipv6 aws_ipv4 aws_ipv6; do
            local set_count=0
            set_count=$(nft list set inet filter "$cdn_set" 2>/dev/null |
                awk '/elements = \{/{flag=1; sub(/.*elements = \{/,"")} flag{gsub(/[{},;]/,""); for(i=1;i<=NF;i++) if($i!="") count++} END{print count+0}')
            cdn_set_count=$((cdn_set_count + set_count))
        done
        if [ "$cdn_set_count" -eq 0 ]; then
            red "CDN IP 尚未同步，已取消本次 CDN 规则修改。"
            sleep 1
            iptables_ssl
            return
        fi
    fi
    echo ""
    echo "请选择 CDN 来源（可多选）："
    echo ""
    echo " 1. Cloudflare"
    echo " 2. Gcore"
    echo " 3. AWS"
    echo ""
    reading "请输入选择（可输入多个数字，例如 13，直接回车默认全部）: " cdn_choice
    cdn_choice=$(echo "$cdn_choice" | tr -d '[:space:]')
    [ -z "$cdn_choice" ] && cdn_choice="123"
    if [[ ! "$cdn_choice" =~ ^[123]+$ ]]; then
        red "错误：CDN 选择无效，只能输入 1、2、3，例如 13 或 123"
        sleep 1
        iptables_ssl
        return
    fi
fi
nft add chain inet filter script_blocked 2>/dev/null
if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_blocked'; then
    ensure_nft_env >/dev/null 2>&1
fi
while read -r h; do
    [ -z "$h" ] && continue
    nft delete rule inet filter script_input handle "$h" 2>/dev/null
done < <(
    nft -a list chain inet filter script_input 2>/dev/null |
    awk -v port="$curr_port" '
        $0 ~ /dport/ && $0 ~ ("dport " port " ") {
            for (i=1;i<=NF;i++)
                if ($i=="handle") print $(i+1)
        }
    '
)
while read -r h; do
    [ -z "$h" ] && continue
    nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
done < <(
    nft -a list chain inet filter script_blocked 2>/dev/null |
    awk -v port="$curr_port" '
        ($0 ~ ("tcp dport " port " drop")) ||
        ($0 ~ ("udp dport " port " drop")) {
            for (i=1;i<=NF;i++)
                if ($i=="handle") print $(i+1)
        }
    '
)
local add_failed=0
                        case "${ip_choice}" in
						    0)
                                for proto in "${proto_list[@]}"; do
                                add_safe_rule "$proto dport $curr_port accept" || add_failed=1
                                done
                                ;;
                            1)
                                if [ -z "$custom_ips" ]; then
                                    for proto in "${proto_list[@]}"; do
                                        add_safe_rule "$proto dport $curr_port accept" || add_failed=1
                                    done
                                else
                                    for proto in "${proto_list[@]}"; do
                                        for ip in $custom_ips; do
                                            if [[ "$ip" == *:* ]]; then
                                                add_safe_rule "ip6 saddr $ip $proto dport $curr_port accept" || add_failed=1
                                            else
                                                add_safe_rule "ip saddr $ip $proto dport $curr_port accept" || add_failed=1
                                            fi
                                        done
                                    done
                                fi
                                ;;
                            2)
                                for proto in "${proto_list[@]}"; do
                                    add_safe_rule "meta nfproto ipv4 $proto dport $curr_port accept" || add_failed=1
                                done
                                ;;
                            3)
                                for proto in "${proto_list[@]}"; do
                                    add_safe_rule "meta nfproto ipv6 $proto dport $curr_port accept" || add_failed=1
                                done
                                ;;
						    4)
    for proto in "${proto_list[@]}"; do
        for cdn in $(echo "$cdn_choice" | grep -o .); do
            case "$cdn" in
                1)
                    add_safe_rule "ip saddr @cf_ipv4 $proto dport $curr_port accept" || add_failed=1
                    add_safe_rule "ip6 saddr @cf_ipv6 $proto dport $curr_port accept" || add_failed=1
                    ;;
                2)
                    add_safe_rule "ip saddr @gcore_ipv4 $proto dport $curr_port accept" || add_failed=1
                    add_safe_rule "ip6 saddr @gcore_ipv6 $proto dport $curr_port accept" || add_failed=1
                    ;;
                3)
                    add_safe_rule "ip saddr @aws_ipv4 $proto dport $curr_port accept" || add_failed=1
                    add_safe_rule "ip6 saddr @aws_ipv6 $proto dport $curr_port accept" || add_failed=1
                    ;;
            esac
        done
    done
    ;;
                        esac
                        if [ "$add_failed" -eq 0 ]; then
                            local has_tcp=0
                            local has_udp=0
                            for proto in "${proto_list[@]}"; do
                                [ "$proto" = "tcp" ] && has_tcp=1
                                [ "$proto" = "udp" ] && has_udp=1
                            done
                            if [ "$has_tcp" -eq 0 ]; then
                                case " $(get_ssh_ports) " in
                                    *" $curr_port "*) yellow "提示：$curr_port 是 SSH 端口，未拦截 TCP" ;;
                                    *) nft add rule inet filter script_blocked tcp dport "$curr_port" drop 2>/dev/null ;;
                                esac
                            fi
                            if [ "$has_udp" -eq 0 ]; then
                                nft add rule inet filter script_blocked udp dport "$curr_port" drop 2>/dev/null
                            fi
                            save_nft_rules
                            flush_port_conntrack "$curr_port"
							local verify_rule
                            verify_rule=$(nft list chain inet filter script_input 2>/dev/null |
                            grep -E "dport $curr_port .* accept")
                            green "成功：已重新配置端口 $curr_port (${proto_list[*]})"
                        else
                            red "错误：添加新规则失败！请检查 IP 格式或 nftables 语法。"
                        fi
                    else
                        red "错误：找不到序号为 [$sel_idx] 的规则！"
                    fi
                else
                    red "错误：指令无效，请输入数字(修改) | ${red}d+数字${re}(删除) | 0(返回)"
                fi
            fi
            sleep 1 && iptables_ssl ;;
                3)
            yellow "正在开启拦截模式..."
            if ! ensure_nft_env; then red "错误：初始化 nftables 环境失败，取消开启拦截。"; sleep 1; iptables_ssl; return; fi
		    ensure_he_protocol41
            nft add chain inet filter script_blocked 2>/dev/null
            if ! nft list chain inet filter input 2>/dev/null | grep -q 'jump script_blocked'; then
                ensure_nft_env >/dev/null 2>&1
            fi
            local ssh_ports=""
            if command -v sshd &>/dev/null; then
                ssh_ports=$(sshd -T 2>/dev/null | awk '$1=="port" && $2 ~ /^[0-9]+$/ {print $2}')
            fi
            if [ -z "$ssh_ports" ]; then
                ssh_ports=$(grep -iE "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}' | grep -E '^[0-9]+$')
            fi
            [ -z "$ssh_ports" ] && ssh_ports="22"
            local old_auto_rules=$(nft -a list chain inet filter script_input 2>/dev/null | grep -E 'comment "(SSH_Port|PortManager)"')
            while read -r line; do
                [ -z "$line" ] && continue
                local h=$(echo "$line" | grep -oE 'handle [0-9]+' | awk '{print $2}')
                [ -n "$h" ] && nft delete rule inet filter script_input handle "$h" 2>/dev/null
            done <<< "$old_auto_rules"
            for port in $ssh_ports; do
                while read -r h; do
                    [ -z "$h" ] && continue
                    nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
                done < <(
                    nft -a list chain inet filter script_blocked 2>/dev/null |
                    awk -v port="$port" '
                        $0 ~ "tcp dport " port " drop" {
                            for (i=1;i<=NF;i++)
                                if ($i=="handle") print $(i+1)
                        }
                    '
                )
                nft insert rule inet filter script_input tcp dport "$port" accept comment "SSH_Port" 2>/dev/null
            done
            for conf in /etc/port_manager/*.conf; do
                [ -e "$conf" ] || continue
                local pm_p=$(basename "$conf" .conf)
                if [ -n "$pm_p" ] && [ "$pm_p" -gt 0 ] 2>/dev/null; then
                    nft insert rule inet filter script_input tcp dport $pm_p accept comment "PortManager" 2>/dev/null
                    nft insert rule inet filter script_input udp dport $pm_p accept comment "PortManager" 2>/dev/null
                fi
            done
            # 改为 drop 之前的校验：任何一项失败都中止，绝不在 SSH 未放行时改 drop
            local intercept_abort=0
            if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-lo"'; then
                red "错误：缺少 lo 放行规则，取消开启拦截。"
                intercept_abort=1
            fi
            if ! nft list chain inet filter input 2>/dev/null | grep -q 'comment "System-State"'; then
                red "错误：缺少 established/related 放行规则，取消开启拦截。"
                intercept_abort=1
            fi
            for port in $ssh_ports; do
                if ! nft list chain inet filter script_input 2>/dev/null | grep -Eq "tcp dport $port([ ;,]|$).*accept"; then
                    red "错误：SSH 端口 $port 未放行，取消开启拦截（未改策略）。"
                    intercept_abort=1
                fi
                if nft -a list chain inet filter script_blocked 2>/dev/null | grep -Eq "tcp dport $port([ ;,]|$).*drop"; then
                    red "错误：SSH 端口 $port 在 script_blocked 中被 drop，取消开启拦截。"
                    intercept_abort=1
                fi
            done
            if [ "$intercept_abort" -eq 1 ]; then
                red "开启拦截已中止：防火墙策略未变，SSH 未受影响。"
                sleep 1
                iptables_ssl
            else
                nft chain inet filter input '{ policy drop; }' 2>/dev/null
                ensure_he_protocol41
                save_nft_rules
                green "开启拦截成功！(已自动放行 SSH[端口: $ssh_ports])" && sleep 1
                iptables_ssl
            fi ;;
        4)
            yellow "正在关闭拦截模式..."
            ensure_nft_env

            # 切换默认策略为 accept
            nft chain inet filter input '{ policy accept; }' 2>/dev/null
            save_nft_rules

            green "已关闭拦截 (默认放行所有入站流量)" && sleep 1
            iptables_ssl ;;

        5)
            yellow "正在配置环境..."
            [[ $EUID -ne 0 ]] && red "请使用 root 用户运行此脚本！" && exit 1      
            if [ -f /etc/debian_version ]; then
                apt-get update -y
                apt-get install -y nftables
            elif [ -f /etc/redhat-release ]; then
                yum install -y nftables
            fi
            systemctl enable nftables 2>/dev/null
            systemctl start nftables 2>/dev/null
            check_rule_files
            save_nft_rules
            green "环境配置完成。" 
            sleep 1 && iptables_ssl ;;
            
        6)
            yellow "正在停止防火墙并清空本脚本规则（不影响其他表）..."
            # 只把 input 策略改回 accept（默认不拦截），只清空本脚本的两条链；
            # 不 flush ruleset、不停 nftables，避免误删 Docker/fail2ban 等其他表
            nft chain inet filter input '{ policy accept; }' 2>/dev/null
            nft flush chain inet filter script_input 2>/dev/null
            nft flush chain inet filter script_blocked 2>/dev/null
            save_nft_rules 2>/dev/null || true
            systemctl stop port_manager 2>/dev/null
            green "防火墙已停止拦截，本脚本规则已清空（其他表的规则不受影响）。"
            sleep 1 && iptables_ssl ;;
            
        7)
            yellow "正在重载并激活防火墙与流量限制规则..."  
			systemctl enable nftables >/dev/null 2>&1
            systemctl start nftables >/dev/null 2>&1
            if [ -f "/etc/nftables.conf" ]; then
               nft -f /etc/nftables.conf && green " (/etc/nftables.conf) 防火墙规则已重载。"
            fi
            if ensure_he_protocol41; then
               save_nft_rules
            else
            red "警告：HE Protocol 41 放行规则添加失败！"
            fi
            if [ -f "/usr/local/bin/port_menu.sh" ]; then
              systemctl restart port_manager >/dev/null 2>&1 && green " (port_manager) 流量限制服务已同步重启。"
            fi
            green "重载操作执行完毕。"
            sleep 1 && iptables_ssl ;;
            
        8)  
            clear
            yellow "正在初始化"
            if ! command -v tc &> /dev/null; then
                yellow "检测到系统缺少 tc 工具，正在自动安装"
                if [ -f /etc/debian_version ]; then
                    apt-get update -y && apt-get install -y iproute2
                elif [ -f /etc/redhat-release ]; then
                    yum install -y iproute 2>/dev/null || dnf install -y iproute
                fi
            fi

            cat << 'EOF' > /usr/local/bin/port_menu.sh
#!/bin/bash
re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
skyblue="\e[1;36m"

red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue() { echo -e "\e[1;36m$1\033[0m"; }
reading() { read -p "$(red "$1")" "$2"; }
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

CONF_DIR="/etc/port_manager"
TARGET_PATH="/usr/local/bin/port_menu.sh"

if [ "$EUID" -ne 0 ]; then
    echo -e "\033[31m[-] 错误: 请使用 root 权限运行此脚本\033[0m"
    exit 1
fi

mkdir -p "$CONF_DIR"

get_interface() {
    local dev
    dev=$(ip route show default | awk '/default/ {print $5}' | head -n1)
    if [ -z "$dev" ]; then
        dev=$(ip -o link show | awk -F': ' '{print $2}' | grep -v 'lo' | head -n1)
    fi
    echo "$dev"
}
INTERFACE=$(get_interface)

get_bj_time() {
    TZ='Asia/Shanghai' date "+%Y %m %d %H %M"
}

init_nft_table() {
    nft add table inet port_manager 2>/dev/null || true
    nft 'add chain inet port_manager prerouting { type filter hook prerouting priority 0; policy accept; }' 2>/dev/null || true
    nft 'add chain inet port_manager postrouting { type filter hook postrouting priority 0; policy accept; }' 2>/dev/null || true
    nft 'add chain inet port_manager output { type filter hook output priority 0; policy accept; }' 2>/dev/null || true
    nft 'add chain inet port_manager input { type filter hook input priority 0; policy accept; }' 2>/dev/null || true
}

check_and_block() {
    init_nft_table
    read -r BJ_YEAR BJ_MONTH BJ_DAY BJ_HOUR BJ_MINUTE <<< "$(get_bj_time)"
    local CURRENT_MONTH_STR="${BJ_YEAR}${BJ_MONTH}"
    
    for conf in "$CONF_DIR"/*.conf; do
        [ -e "$conf" ] || continue
        local PORT=$(basename "$conf" .conf)
        source "$conf"
        
        local CHAIN_NAME="LIMIT_P_${PORT}"
        
        [ -z "$STORED_TOTAL" ] && STORED_TOTAL=0
        [ -z "$LAST_IPT_BYTES" ] && LAST_IPT_BYTES=0
        [ -z "$RATE" ] && RATE="UNLIMITED"
        [ -z "$LAST_RESET_MONTH" ] && LAST_RESET_MONTH=""
        
        if [ "$RESET_MODE" == "MONTHLY" ]; then
            local should_reset=0
            if [ "$CURRENT_MONTH_STR" != "$LAST_RESET_MONTH" ]; then
                if [ "$BJ_DAY" -gt 1 ]; then
                    should_reset=1
                elif [ "$BJ_DAY" -eq 1 ]; then
                    if [ "$BJ_HOUR" -gt 0 ] || { [ "$BJ_HOUR" -eq 0 ] && [ "$BJ_MINUTE" -ge 1 ]; }; then
                        should_reset=1
                    fi
                fi
            fi
            
            if [ "$should_reset" -eq 1 ]; then
                nft flush chain inet port_manager "$CHAIN_NAME" 2>/dev/null
                nft add rule inet port_manager "$CHAIN_NAME" counter accept 2>/dev/null
                STORED_TOTAL=0
                LAST_IPT_BYTES=0
                sed -i "s/LAST_RESET_MONTH=.*/LAST_RESET_MONTH=\"$CURRENT_MONTH_STR\"/" "$conf"
                sed -i "s/STORED_TOTAL=.*/STORED_TOTAL=\"0\"/" "$conf"
                sed -i "s/LAST_IPT_BYTES=.*/LAST_IPT_BYTES=\"0\"/" "$conf"
                continue
            fi
        fi
        
        local NFT_BYTES
        NFT_BYTES=$(nft list chain inet port_manager "$CHAIN_NAME" 2>/dev/null | awk '/bytes/ {for(i=1;i<=NF;i++) if($i=="bytes") {print $(i+1); exit}}')
        [ -z "$NFT_BYTES" ] && NFT_BYTES=0
        
        local DIFF=0
        if [ "$NFT_BYTES" -ge "$LAST_IPT_BYTES" ]; then
            DIFF=$(( NFT_BYTES - LAST_IPT_BYTES ))
        else
            DIFF="$NFT_BYTES"
        fi
        
        STORED_TOTAL=$(( STORED_TOTAL + DIFF ))
        LAST_IPT_BYTES="$NFT_BYTES"
        
        sed -i "s/STORED_TOTAL=.*/STORED_TOTAL=\"$STORED_TOTAL\"/" "$conf"
        sed -i "s/LAST_IPT_BYTES=.*/LAST_IPT_BYTES=\"$LAST_IPT_BYTES\"/" "$conf"

        if [ "$QUOTA" == "UNLIMITED" ]; then
            continue
        fi
        
        local LIMIT_BYTES=$(( QUOTA * 1048576 ))
        if [ "$STORED_TOTAL" -ge "$LIMIT_BYTES" ]; then
            if ! nft list chain inet port_manager "$CHAIN_NAME" 2>/dev/null | grep -q "drop"; then
                nft insert rule inet port_manager "$CHAIN_NAME" index 0 drop 2>/dev/null || true
            fi
        fi
    done
}

rebuild_tc_filters() {
    tc filter del dev "$INTERFACE" parent 1:0 prio 1 2>/dev/null
    for conf in "$CONF_DIR"/*.conf; do
        [ -e "$conf" ] || continue
        local p=$(basename "$conf" .conf)
        unset RATE QUOTA RESET_MODE LAST_RESET_MONTH STORED_TOTAL LAST_IPT_BYTES
        source "$conf"
        
        if [ "$RATE" != "UNLIMITED" ]; then
            local HEX=$(printf "%x" "$p")
            tc filter add dev "$INTERFACE" protocol ip parent 1:0 prio 1 u32 match ip sport "$p" 0xffff flowid 1:$HEX 2>/dev/null
        fi
    done
}

restore_rules_func() {
    modprobe nf_tables 2>/dev/null || true
    
    while [ -z "$INTERFACE" ]; do
        sleep 2
        INTERFACE=$(get_interface)
    done

    tc qdisc add dev "$INTERFACE" root handle 1: htb default 30 2>/dev/null
    tc class add dev "$INTERFACE" parent 1: classid 1:1 htb rate 1000mbit 2>/dev/null
    tc class add dev "$INTERFACE" parent 1:1 classid 1:30 htb rate 1000mbit ceil 1000mbit 2>/dev/null

    init_nft_table

    for conf in "$CONF_DIR"/*.conf; do
        [ -e "$conf" ] || continue
        local p=$(basename "$conf" .conf)
        source "$conf"
        local HEX=$(printf "%x" "$p")
        local CHAIN_NAME="LIMIT_P_${p}"

        if [ "$RATE" != "UNLIMITED" ]; then
            tc class add dev "$INTERFACE" parent 1:1 classid 1:$HEX htb rate "$RATE" ceil "$RATE" 2>/dev/null || true
        fi

        nft add chain inet port_manager "$CHAIN_NAME" 2>/dev/null || true
        nft flush chain inet port_manager "$CHAIN_NAME"
        nft add rule inet port_manager "$CHAIN_NAME" counter accept

        nft add rule inet port_manager input tcp dport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
        nft add rule inet port_manager input udp dport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
        nft add rule inet port_manager output tcp sport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
        nft add rule inet port_manager output udp sport "$p" jump "$CHAIN_NAME" 2>/dev/null || true

        if [ "$QUOTA" != "UNLIMITED" ]; then
            local LIMIT_BYTES=$(( QUOTA * 1048576 ))
            if [ "$STORED_TOTAL" -ge "$LIMIT_BYTES" ]; then
                nft insert rule inet port_manager "$CHAIN_NAME" index 0 drop 2>/dev/null || true
            fi
        fi
    done
    rebuild_tc_filters
}

if [ "$1" == "daemon" ]; then
    restore_rules_func
    while true; do
        if ! nft list table inet port_manager &>/dev/null; then
            restore_rules_func
        fi
        check_and_block
        sleep 3
    done
    exit 0
fi

apply_limit() {
    local p=$1
    local r=$2
    local q=$3
    local rm=$4
    read -r lm_y lm_m _ _ _ <<< "$(get_bj_time)"
    local lm="${lm_y}${lm_m}"
    local HEX=$(printf "%x" "$p")
    local CHAIN_NAME="LIMIT_P_${p}"

    echo -e "RATE=\"$r\"\nQUOTA=\"$q\"\nRESET_MODE=\"$rm\"\nLAST_RESET_MONTH=\"$lm\"\nSTORED_TOTAL=\"0\"\nLAST_IPT_BYTES=\"0\"" > "$CONF_DIR/${p}.conf"

    tc class del dev "$INTERFACE" classid 1:$HEX 2>/dev/null
    if [ "$r" != "UNLIMITED" ]; then
        if ! tc qdisc show dev "$INTERFACE" | grep -q "htb"; then
            tc qdisc add dev "$INTERFACE" root handle 1: htb default 30
            tc class add dev "$INTERFACE" parent 1: classid 1:1 htb rate 1000mbit
            tc class add dev "$INTERFACE" parent 1:1 classid 1:30 htb rate 1000mbit ceil 1000mbit
        fi
        tc class add dev "$INTERFACE" parent 1:1 classid 1:$HEX htb rate "$r" ceil "$r"
    fi
    rebuild_tc_filters

    init_nft_table
    nft add chain inet port_manager "$CHAIN_NAME" 2>/dev/null || true
    nft flush chain inet port_manager "$CHAIN_NAME"
    nft add rule inet port_manager "$CHAIN_NAME" counter accept

    nft add rule inet port_manager input tcp dport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
    nft add rule inet port_manager input udp dport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
    nft add rule inet port_manager output tcp sport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
    nft add rule inet port_manager output udp sport "$p" jump "$CHAIN_NAME" 2>/dev/null || true
}

remove_limit() {
    local p=$1
    local HEX=$(printf "%x" "$p")
    local CHAIN_NAME="LIMIT_P_${p}"

    tc class del dev "$INTERFACE" classid 1:$HEX 2>/dev/null
    rm -f "$CONF_DIR/${p}.conf"
    rebuild_tc_filters

    nft flush chain inet port_manager "$CHAIN_NAME" 2>/dev/null || true
    # 先删 input/output 里跳到该链的规则，否则链被引用删不掉，跳转规则还会越积越多
    local c h
    for c in input output; do
        for h in $(nft -a list chain inet port_manager "$c" 2>/dev/null | awk -v ch="$CHAIN_NAME" '$0 ~ ("jump " ch "([[:space:]]|$)") {print $NF}'); do
            nft delete rule inet port_manager "$c" handle "$h" 2>/dev/null
        done
    done
    nft delete chain inet port_manager "$CHAIN_NAME" 2>/dev/null || true
}

show_ports() {
    check_and_block
    echo -e "\033[36m当前网卡: $INTERFACE \033[0m"
    echo "---------------------------------------------"
    printf " %-6s | %-8s | %-8s | %-8s | %-8s | %b\n" "端口" "流量上限" "网速上限" "已用流量" "周期" "状态"
    echo "---------------------------------------------"
    
    local count=0
    for conf in "$CONF_DIR"/*.conf; do
        [ -e "$conf" ] || continue
        count=$((count+1))
        local PORT=$(basename "$conf" .conf)
        source "$conf"
        
        local CHAIN_NAME="LIMIT_P_${PORT}"
        local COLOR_STATUS="\033[32m正常\033[0m"
        
        [ -z "$STORED_TOTAL" ] && STORED_TOTAL=0
        
        if [ "$STORED_TOTAL" -eq 0 ]; then
            local LIVE_BYTES
            LIVE_BYTES=$(nft list chain inet port_manager "$CHAIN_NAME" 2>/dev/null | awk '/bytes/ {for(i=1;i<=NF;i++) if($i=="bytes") {print $(i+1); exit}}')
            [ -n "$LIVE_BYTES" ] && [ "$LIVE_BYTES" -gt 0 ] && STORED_TOTAL="$LIVE_BYTES"
        fi
        
        local USED_MB=$(awk "BEGIN {printf \"%.2f\", $STORED_TOTAL / 1048576}")
        
        local is_dropped=0
        if nft list chain inet port_manager "$CHAIN_NAME" 2>/dev/null | grep -q "drop"; then
            is_dropped=1
        elif [ "$QUOTA" != "UNLIMITED" ]; then
            local LIMIT_BYTES=$(( QUOTA * 1048576 ))
            [ "$STORED_TOTAL" -ge "$LIMIT_BYTES" ] && is_dropped=1
        fi

        if [ "$is_dropped" -eq 1 ]; then
            COLOR_STATUS="\033[31m阻断\033[0m"
            if ! nft list chain inet port_manager "$CHAIN_NAME" 2>/dev/null | grep -q "drop"; then
                nft insert rule inet port_manager "$CHAIN_NAME" index 0 drop 2>/dev/null || true
            fi
        fi
        
        local Q_DISP="无限制"
        [ "$QUOTA" != "UNLIMITED" ] && Q_DISP="${QUOTA}MB"
        
        local R_DISP="无限制"
        [ "$RATE" != "UNLIMITED" ] && R_DISP="${RATE/mbit/Mbps}"

        local M_DISP="一次性"
        [ "$RESET_MODE" == "MONTHLY" ] && M_DISP="每月(1日00:01)"
        
		printf " \033[31m%-6s\033[0m | %-8s | %-8s | %-8s | %-8s | %b\n" "$PORT" "$Q_DISP" "$R_DISP" "${USED_MB}MB" "$M_DISP" "$COLOR_STATUS"
    done
    
    if [ "$count" -eq 0 ]; then
        echo -e "                   \033[33m当前暂未设置任何端口限制\033[0m"
    fi
    echo "---------------------------------------------"
}

while true; do
    clear
    echo "============================================="
    echo "     端口网速与流量限制"
    echo "============================================="
    green "  1. 新增 端口限制"
    green "  2. 修改 端口限制 (会清零当前已用流量)"
    green "  3. 删除 端口限制"
    green "  4. 刷新 流量状态"
    green "  0. 返回 上级菜单"
    echo "============================================="
    echo -e "已设置的端口:\n"
    show_ports
    
	reading "请输入选项 [0-4]: " choice
    case $choice in
        1|2)
            if [ "$choice" == "2" ]; then
                read -p "请输入要【修改】的端口号: " port
                if [ ! -f "$CONF_DIR/${port}.conf" ]; then
                    echo -e "\033[31m[-] 未找到该端口的配置！\033[0m"
                    read -p "按回车键继续..."
                    continue
                fi
                remove_limit "$port"
            else
                read -p "请输入要【限制】的端口号 (如 443): " port
            fi
            
            if [ -z "$port" ]; then
                echo -e "\033[31m[-] 端口号不能为空！\033[0m"
                read -p "按回车键继续..."
                continue
            fi
            if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
                echo -e "\033[31m[-] 端口号无效（1-65535）！\033[0m"
                read -p "按回车键继续..."
                continue
            fi

            echo -e "\n\033[36m>>> 直接按回车跳过流量限制 <<<\033[0m"
            read -p "请输入流量上限(MB): " quota
            if [ -z "$quota" ]; then
                quota="UNLIMITED"
                echo -e " -> \033[33m已设为: 不限制流量\033[0m"
            elif ! [[ "$quota" =~ ^[0-9]+$ ]]; then
                echo -e "\033[31m[-] 流量上限必须是整数（单位 MB）！\033[0m"
                read -p "按回车键继续..."
                continue
            fi

            echo -e "\n\033[36m>>> 直接输入数字即可 (默认单位 Mbps)，直接按回车跳过网速限制 <<<\033[0m"
            read -p "请输入网速上限(如输入 5 代表 5Mbps): " rate_num
            if [ -n "$rate_num" ] && ! [[ "$rate_num" =~ ^[0-9]+$ ]]; then
                echo -e "\033[31m[-] 网速上限必须是整数（单位 Mbps）！\033[0m"
                read -p "按回车键继续..."
                continue
            fi
            if [ -z "$rate_num" ]; then
                rate="UNLIMITED"
                echo -e " -> \033[33m已设为: 不限制网速\033[0m"
            else
                rate="${rate_num}mbit"
                echo -e " -> \033[32m已设为: ${rate_num} Mbps\033[0m"
            fi

            echo -e "\n\033[36m>>> 直接按回车默认为一次性限制 <<<\033[0m"
            read -p "是否按月自动重置流量？(输入 y 开启，每月北京时间1日00:01重置): " is_monthly
            if [[ "$is_monthly" == "y" || "$is_monthly" == "Y" ]]; then
                reset_mode="MONTHLY"
                echo -e " -> \033[32m已设为: 每月重置 (北京时间1日00:01)\033[0m"
            else
                reset_mode="ONCE"
                echo -e " -> \033[33m已设为: 一次性限制 (用完即永久阻断)\033[0m"
            fi
            
            apply_limit "$port" "$rate" "$quota" "$reset_mode"
            echo -e "\n\033[32m[+] 端口 $port 限制配置成功！\033[0m"
            read -p "按回车键继续..."
            ;;
        3)
            read -p "请输入要删除限制的端口号: " port
            if [ -f "$CONF_DIR/${port}.conf" ]; then
                remove_limit "$port"
                echo -e "\033[32m[+] 端口 $port 限制已彻底移除！\033[0m"
            else
                echo -e "\033[31m[-] 未找到该端口的配置！\033[0m"
            fi
            read -p "按回车键继续..."
            ;;
		4)
            echo -e "\n\033[36m[+] 正在刷新端口流量统计与拦截状态...\033[0m"
            check_and_block
            restore_rules_func
            echo -e "\n\033[32m[+] 刷新完成！当前数据已更新。\033[0m"
            sleep 1
            ;;
        0)
            echo -e "\033[32m返回防火墙。\033[0m"
            break
            ;;
        *)
            red "无效选项，请重新输入。"
            sleep 1
            ;;
    esac
done
EOF

            chmod +x /usr/local/bin/port_menu.sh
            cat << 'SRVEOF' > /etc/systemd/system/port_manager.service
[Unit]
Description=Port Traffic Manager Background Service (nftables)
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/bin/bash /usr/local/bin/port_menu.sh daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SRVEOF

            systemctl daemon-reload >/dev/null 2>&1
            systemctl enable port_manager.service >/dev/null 2>&1
            systemctl restart port_manager.service >/dev/null 2>&1
            systemctl stop restore_iptables.service >/dev/null 2>&1
            systemctl disable restore_iptables.service >/dev/null 2>&1
            rm -f /etc/systemd/system/restore_iptables.service
            bash /usr/local/bin/port_menu.sh menu
            sleep 1 && iptables_ssl
            ;;                  
9)
        yellow "正在扫描所有 nftables 端口规则..."
    local cleaned=0
    listening_ports=$(ss -H -lntu 2>/dev/null | awk '{
    proto=$1
    addr=$5
    sub(/.*:/, "", addr)
    if (proto == "tcp6") proto="tcp"
    if (proto == "udp6") proto="udp"
    if (proto ~ /^(tcp|udp)$/ && addr ~ /^[0-9]+$/) {
        print proto ":" addr
    }
    }' | sort -u)
    local family table chain type port handle
    while read -r family table chain type port handle; do
    # 只清理本脚本自己的放行链；不碰端口转发(DNAT)、Docker、fail2ban、端口限流等其他表
    [[ "$family $table $chain" == "inet filter script_input" ]] || continue
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        [[ "$handle" =~ ^[0-9]+$ ]] || continue
        if [[ "$table" == "hysteria_nat" ]]; then
            yellow "跳过 Hy2 端口跳跃规则: $family $table $chain $type $port"
            continue
        fi
        if ! grep -q -x "${type}:${port}" <<< "$listening_ports"; then
            if nft delete rule "$family" "$table" "$chain" handle "$handle" 2>/dev/null; then
                green "已清理未运行规则: $family $table $chain $type $port (handle $handle)"
                cleaned=1
            fi
        fi
    done < <(
        nft -a -nn list ruleset 2>/dev/null |
        awk '
		
            /^[ \t]*table (ip|ip6|inet) / {
                family=$2
                table=$3
                gsub(/[{}]/, "", table)
                chain=""
                next
            }

            /^[ \t]*chain / {
                sub(/^[ \t]*chain[ \t]+/, "")
                chain=$1
                gsub(/[{}]/, "", chain)
                next
            }

            /^[ \t]*(.*[ \t])?(tcp|udp)[ \t]+dport[ \t]+/ {
                type=""
                port=""
                handle=""

                for (i=1; i<=NF; i++) {
                    if ($i == "tcp" || $i == "udp") {
                        if ($(i+1) == "dport") {
                            type=$i
                            port=$(i+2)
                        }
                    }
                    if ($i == "handle") {
                        handle=$(i+1)
                    }
                }

                gsub(/[{},;]/, "", port)

                if (type != "" && port ~ /^[0-9]+$/ && handle ~ /^[0-9]+$/)
                    print family, table, chain, type, port, handle
            }
        '
    )
    if [[ "$cleaned" -eq 0 ]]; then
        green "没有发现需要清理的未运行端口规则。"
    fi
    save_nft_rules
    green "未运行端口规则清理完成！"
    sleep 1 && iptables_ssl
	;;
        10)
    clear
    current_port=$(grep -RniE '^\s*Port\s+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null | awk '{print $2}' | head -n 1)
    [ -z "$current_port" ] && current_port=$(grep -E '^#\s*Port\s+[0-9]+' /etc/ssh/sshd_config | awk '{print $2}' | head -n 1)
    [ -z "$current_port" ] && current_port=22
    ipt_msg "\033[0;36m" "当前的 SSH 端口号是: $current_port"
    skyblue "---------------------------"
    read -p $'\033[1;35m请输入新的 SSH 端口号 (1-65535): \033[0m' new_port
    if [ -z "$new_port" ]; then
        yellow "未输入端口号，操作取消"
        sleep 1 && iptables_ssl
    elif ! [[ "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -le 0 ] || [ "$new_port" -gt 65535 ]; then
        red "错误：请输入 1-65535 之间的有效端口号！"
        sleep 1 && iptables_ssl
    elif [ "$new_port" -eq "$current_port" ]; then
        yellow "新端口与当前端口相同，无需修改。"
        sleep 1 && iptables_ssl
    elif ss -tln 2>/dev/null | grep -qE "[:.]${new_port}[[:space:]]"; then
        red "错误：端口 $new_port 已被其他程序占用，请换一个端口！"
        sleep 2 && iptables_ssl
    else
        # 备份 sshd_config 和 sshd_config.d（端口可能写在 drop-in 里），回滚时整体恢复
        local ssh_bak="/etc/ssh/sshd_port_backup.tgz"
        cp -f /etc/ssh/sshd_config /etc/ssh/sshd_config.bak
        tar czf "$ssh_bak" -C / etc/ssh/sshd_config $( [ -d /etc/ssh/sshd_config.d ] && echo etc/ssh/sshd_config.d ) 2>/dev/null
        _ssh_restore() {
            if [ -s "$ssh_bak" ]; then
                tar xzf "$ssh_bak" -C / 2>/dev/null
            else
                cp -f /etc/ssh/sshd_config.bak /etc/ssh/sshd_config
            fi
            systemctl restart ssh.service 2>/dev/null || systemctl restart sshd.service 2>/dev/null || service sshd restart 2>/dev/null || service ssh restart 2>/dev/null
        }
        sed -i '/^\s*#\?\s*Port\s\+[0-9]\+/d' /etc/ssh/sshd_config
        if [ -d /etc/ssh/sshd_config.d ]; then
            find /etc/ssh/sshd_config.d/ -type f -name "*.conf" -exec sed -i '/^\s*Port\s\+/d' {} +
        fi
        echo "Port $new_port" >> /etc/ssh/sshd_config
        if command -v getenforce &>/dev/null && [ "$(getenforce)" = "Enforcing" ]; then
            if command -v semanage &>/dev/null; then
                semanage port -a -t ssh_port_t -p tcp "$new_port" 2>/dev/null || semanage port -m -t ssh_port_t -p tcp "$new_port" 2>/dev/null
            else
                yellow "SELinux 处于开启状态且没有 semanage，设为 Permissive 模式以确保新 SSH 端口可用（已写入 /etc/selinux/config）..."
                setenforce 0
                sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
            fi
        fi
        if ! sshd -t 2>/dev/null; then
            red "错误：SSH 配置检查失败，正在恢复原配置..."
            _ssh_restore
            sleep 2
            iptables_ssl
            return
        fi
        yellow "正在放行新端口 $new_port 防火墙规则（仅 nftables）..."
        ensure_nft_env
        # 先删掉 script_blocked 里针对新端口的 drop，否则它优先于放行规则
        while read -r h; do
            [ -n "$h" ] && nft delete rule inet filter script_blocked handle "$h" 2>/dev/null
        done < <(nft -a list chain inet filter script_blocked 2>/dev/null | awk -v p="$new_port" '$0 ~ "dport " p " drop" {for (i=1;i<=NF;i++) if ($i=="handle") print $(i+1)}')
        if ! add_safe_rule "tcp dport $new_port accept"; then
            red "错误：放行新 SSH 端口失败，为防止失联已恢复原配置"
            _ssh_restore
            sleep 2
            iptables_ssl
            return
        fi
        save_nft_rules 2>/dev/null || true
        local ssh_restart_ok=1
        if command -v systemctl &>/dev/null; then
            systemctl daemon-reload
            if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
                systemctl stop ssh.socket 2>/dev/null
                systemctl disable ssh.socket 2>/dev/null
            fi
            systemctl enable ssh.service 2>/dev/null
            systemctl restart ssh.service 2>/dev/null || \
            systemctl restart sshd.service 2>/dev/null || \
            systemctl restart ssh 2>/dev/null || ssh_restart_ok=0
        else
            service sshd restart 2>/dev/null || service ssh restart 2>/dev/null || ssh_restart_ok=0
        fi
        if [ "$ssh_restart_ok" -eq 0 ]; then
            red "SSH 服务重启失败！已恢复原端口。"
            _ssh_restore
            sleep 2
            iptables_ssl
            return
        fi
        sleep 1
        if ss -tlnp 2>/dev/null | grep -E "[:.]${new_port}[[:space:]]" | grep -q sshd; then
            green "成功：SSH 当前正在监听端口 $new_port"
            yellow "请先新开一个终端用新端口测试登录，确认成功后再关闭当前连接。"
        else
            red "错误：SSH 未监听端口 $new_port"
            yellow "当前 SSH 监听情况："
            ss -tlnp 2>/dev/null | grep ssh
            yellow "正在回退到旧配置..."
            _ssh_restore
        fi
        sleep 3 && iptables_ssl
    fi
    ;;
	    11) setup_ssh_key_only ;;
		12) fail2ban_manage ;;
        0) return ;;
        *) iptables_ssl ;;
    esac
}
setup_vps_traffic_stats() {
    cat > /usr/local/bin/vps-traffic-stat <<'EOF'
#!/bin/bash
STATE_DIR="/var/lib/vps-traffic"
STATE_FILE="$STATE_DIR/state"
mkdir -p "$STATE_DIR" /run/lock
exec 9>/run/lock/vps-traffic.lock
flock -n 9 || exit 0
current=$(awk -F': *' '
NR > 2 {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
    if ($1 != "lo" && $1 != "") {
        n = split($2, a, /[[:space:]]+/)
        rx += a[1]
        tx += a[9]
    }
}
END {
    printf "%.0f %.0f\n", rx, tx
}' /proc/net/dev)
read -r curr_rx curr_tx <<< "$current"
cur_month=$(date -u "+%Y-%m")
last_month=""
last_rx=""
last_tx=""
month_rx=0
month_tx=0
if [ -f "$STATE_FILE" ]; then
    source "$STATE_FILE" 2>/dev/null
fi
if ! [[ "$last_rx" =~ ^[0-9]+$ ]] || ! [[ "$last_tx" =~ ^[0-9]+$ ]]; then
    last_month="$cur_month"
    month_rx=0
    month_tx=0
    last_rx="$curr_rx"
    last_tx="$curr_tx"
elif [ "$last_month" = "$cur_month" ]; then
    delta_rx=$((curr_rx - last_rx))
    delta_tx=$((curr_tx - last_tx))
    [ "$delta_rx" -lt 0 ] && delta_rx=0
    [ "$delta_tx" -lt 0 ] && delta_tx=0
    month_rx=$((month_rx + delta_rx))
    month_tx=$((month_tx + delta_tx))
    last_rx="$curr_rx"
    last_tx="$curr_tx"
else
    delta_rx=$((curr_rx - last_rx))
    delta_tx=$((curr_tx - last_tx))
    [ "$delta_rx" -lt 0 ] && delta_rx=0
    [ "$delta_tx" -lt 0 ] && delta_tx=0
    last_month="$cur_month"
    month_rx="$delta_rx"
    month_tx="$delta_tx"
    last_rx="$curr_rx"
    last_tx="$curr_tx"
fi
tmp_file="${STATE_FILE}.tmp.$$"
cat > "$tmp_file" <<EOT
last_month="$last_month"
last_rx="$last_rx"
last_tx="$last_tx"
month_rx="$month_rx"
month_tx="$month_tx"
last_update="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
EOT
chmod 600 "$tmp_file"
mv -f "$tmp_file" "$STATE_FILE"
EOF

    chmod 700 /usr/local/bin/vps-traffic-stat
    cat > /etc/systemd/system/vps-traffic-stat.service <<'EOF'
[Unit]
Description=VPS Traffic Statistics
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/vps-traffic-stat
EOF

    cat > /etc/systemd/system/vps-traffic-stat.timer <<'EOF'
[Unit]
Description=VPS Traffic Statistics Timer

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
Persistent=true

[Install]
WantedBy=timers.target
EOF

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload || { red "vps-traffic-stat: daemon-reload 失败"; return 1; }
        systemctl enable --now vps-traffic-stat.timer || { red "vps-traffic-stat: timer 启用失败"; return 1; }
        systemctl start vps-traffic-stat.service || { red "vps-traffic-stat: 首次运行失败"; return 1; }
    elif command -v rc-update >/dev/null 2>&1; then
        # OpenRC：没有 systemd timer，用 cron 每分钟跑一次。
        if ! command -v crontab >/dev/null 2>&1; then
            red "vps-traffic-stat: OpenRC 系统需要 cron，未找到 crontab"
            return 1
        fi
        (crontab -l 2>/dev/null | grep -v 'vps-traffic-stat'; echo "* * * * * /usr/local/bin/vps-traffic-stat") | crontab -             || { red "vps-traffic-stat: 写入 cron 失败"; return 1; }
    else
        red "vps-traffic-stat: 不支持的 init 系统，流量统计未启用"
        return 1
    fi
}

vps_s() {
    ip_address    
    if [ "$(uname -m)" == "x86_64" ]; then
      cpu_info=$(cat /proc/cpuinfo | grep 'model name' | uniq | sed -e 's/model name[[:space:]]*: //')
    else
      cpu_info=$(lscpu | grep 'Model name' | sed -e 's/Model name[[:space:]]*: //')
    fi
    cpu_usage_percent=$(awk '/cpu /{u=$2+$4; d=$2+$4+$5; if(NR==2) {printf "%.2f%%", (u-lu)/(d-ld)*100} lu=u; ld=d}' <(grep 'cpu ' /proc/stat; sleep 0.2; grep 'cpu ' /proc/stat))
    
    cpu_cores=$(nproc)
    mem_info=$(free -b | awk 'NR==2{printf "%.2f/%.2f MB (%.2f%%)", $3/1024/1024, $2/1024/1024, $3*100/$2}')
    disk_info=$(df -h | awk '$NF=="/"{printf "%s/%s (%s)", $3,$2,$5}')
    
    ip_api_res=$(curl -s --max-time 5 http://ip-api.com/json/?fields=status,country,city,isp)
    if echo "$ip_api_res" | grep -q '"success"'; then
        country=$(echo "$ip_api_res" | awk -F'"country":"' '{print $2}' | awk -F'"' '{print $1}')
        city=$(echo "$ip_api_res" | awk -F'"city":"' '{print $2}' | awk -F'"' '{print $1}')
        isp_info=$(echo "$ip_api_res" | awk -F'"isp":"' '{print $2}' | awk -F'"' '{print $1}')
    else
        country="未知"
        city="未知"
        isp_info="获取失败 (限流)"
    fi
    
    cpu_arch=$(uname -m)
    hostname=$(hostname)
    kernel_version=$(uname -r)
    congestion_algorithm=$(sysctl -n net.ipv4.tcp_congestion_control)
    queue_algorithm=$(sysctl -n net.core.default_qdisc)
    
    os_info=$(lsb_release -ds 2>/dev/null)
    if [ -z "$os_info" ]; then
      if [ -f "/etc/os-release" ]; then
        os_info=$(source /etc/os-release && echo "$PRETTY_NAME")
      elif [ -f "/etc/debian_version" ]; then
        os_info="Debian $(cat /etc/debian_version)"
      elif [ -f "/etc/redhat-release" ]; then
        os_info=$(cat /etc/redhat-release)
      else
        os_info="Unknown"
      fi
    fi
    clear 
	systemctl start vps-traffic-stat.service >/dev/null 2>&1
traffic_file="/var/lib/vps-traffic/state"
monthly_rx=0
monthly_tx=0
if [ -f "$traffic_file" ]; then
    source "$traffic_file" 2>/dev/null
    monthly_rx="${month_rx:-0}"
    monthly_tx="${month_tx:-0}"
else
    yellow "警告：流量统计数据不存在（vps-traffic-stat 未运行或未安装），以下流量显示为 0"
fi
    monthly_output=$(awk -v rx="$monthly_rx" -v tx="$monthly_tx" '
        BEGIN {
            rx_units = "Bytes"; tx_units = "Bytes";
            if (rx > 1024) { rx /= 1024; rx_units = "KB"; }
            if (rx > 1024) { rx /= 1024; rx_units = "MB"; }
            if (rx > 1024) { rx /= 1024; rx_units = "GB"; }
            if (tx > 1024) { tx /= 1024; tx_units = "KB"; }
            if (tx > 1024) { tx /= 1024; tx_units = "MB"; }
            if (tx > 1024) { tx /= 1024; tx_units = "GB"; }
            printf("本月入站: %.2f %s\n本月出站: %.2f %s", rx, rx_units, tx, tx_units);
        }')

    current_time=$(date "+%Y-%m-%d %I:%M %p")
    swap_used=$(free -m | awk 'NR==3{print $3}')
    swap_total=$(free -m | awk 'NR==3{print $2}')

    if [ -z "$swap_total" ] || [ "$swap_total" -eq 0 ]; then
        swap_percentage=0
    else
        swap_percentage=$((swap_used * 100 / swap_total))
    fi
    swap_info="${swap_used:-0}MB/${swap_total:-0}MB (${swap_percentage}%)"
    runtime=$(cat /proc/uptime | awk -F. '{run_days=int($1 / 86400);run_hours=int(($1 % 86400) / 3600);run_minutes=int(($1 % 3600) / 60); if (run_days > 0) printf("%d天 ", run_days); if (run_hours > 0) printf("%d时 ", run_hours); printf("%d分\n", run_minutes)}')
    
    echo ""
    echo -e "${white}系统信息详情${re}"
    echo "------------------------"
    echo -e "${white}主机名: ${purple}${hostname}${re}"
    echo -e "${white}运营商: ${purple}${isp_info}${re}"
    echo "------------------------"
    echo -e "${white}系统版本: ${purple}${os_info}${re}"
    echo -e "${white}Linux版本: ${purple}${kernel_version}${re}"
    echo "------------------------"
    echo -e "${white}CPU架构: ${purple}${cpu_arch}${re}"
    echo -e "${white}CPU型号: ${purple}${cpu_info}${re}"
    echo -e "${white}CPU核心数: ${purple}${cpu_cores}${re}"
    echo "------------------------"
    echo -e "${white}CPU占用: ${purple}${cpu_usage_percent}${re}"
    echo -e "${white}物理内存: ${purple}${mem_info}${re}"
    echo -e "${white}虚拟内存: ${purple}${swap_info}${re}"
    echo -e "${white}硬盘占用: ${purple}${disk_info}${re}"
    echo "------------------------"
    echo -e "${purple}$monthly_output${re}"
    echo "------------------------"
    echo -e "${white}网络拥堵算法: ${purple}${congestion_algorithm} ${queue_algorithm}${re}"
    echo "------------------------"
    echo -e "${white}公网IPv4地址: ${purple}${ipv4_address}${re}"
    echo -e "${white}公网IPv6地址: ${purple}${ipv6_address}${re}"
    echo "------------------------"
    echo -e "${white}地理位置: ${purple}${country} $city${re}"
    echo -e "${white}系统时间: ${purple}${current_time}${re}"
    echo "------------------------"
    echo -e "${white}系统运行时长: ${purple}${runtime}${re}"
    echo
}

# singbox 管理
# 改隧道连接 IP（三项同构）：先备份原 cloudflared.json，jq 写到 mktemp
# 临时文件再落盘，sing-box check 预检通过才 reload；预检或 reload
# 失败都从备份回滚，不留“新配置落盘、旧配置运行”的不一致状态。
_set_cloudflared_edge_ip() {
    local edge_ip="$1" label="$2"
    local cf_file="/etc/sing-box/conf/cloudflared.json"
    local tmp bak
    [ -f "$cf_file" ] || { red "cloudflared.json 不存在，无法切换隧道连接 IP"; return 1; }
    tmp=$(mktemp /tmp/cloudflared.json.XXXXXX) || return 1
    bak=$(mktemp /tmp/cloudflared.json.bak.XXXXXX) || { rm -f "$tmp"; return 1; }
    cp -f "$cf_file" "$bak" || { red "备份 cloudflared.json 失败"; rm -f "$tmp" "$bak"; return 1; }
    if ! jq ".inbounds[] |= if .type == \"cloudflared\" then .edge_ip_version = $edge_ip else . end" "$cf_file" > "$tmp"; then
        red "隧道连接 IP 切换失败（配置生成失败，原配置未动）"
        rm -f "$tmp" "$bak"
        return 1
    fi
    mv -f "$tmp" "$cf_file"
    if [ -x /etc/sing-box/sing-box ] && ! /etc/sing-box/sing-box check -C /etc/sing-box/conf >/dev/null 2>&1; then
        red "隧道连接 IP 切换失败（新配置预检未通过，已回滚）"
        mv -f "$bak" "$cf_file"
        rm -f "$tmp"
        return 1
    fi
    # 重载与 manage_singbox 菜单“重载”项同款分流：先 systemctl，失败
    # 再试 rc-service；只有两者都不可用/都失败时才回滚。原来只走
    # systemctl，OpenRC 系统上切换 Tunnel 连接 IP 必然失败回滚。
    local _reloaded=0
    if svc_reload_singbox; then
        _reloaded=1
    fi
    if [ "$_reloaded" = 1 ]; then
        green "隧道连接 IP 已切换为：${label}"
        rm -f "$bak"
        return 0
    fi
    red "隧道连接 IP 切换失败（重载失败，已回滚原配置）"
    mv -f "$bak" "$cf_file"
    # 回滚后把运行中的服务重载回旧配置（systemd / OpenRC 自动分流）。
    svc_reload_singbox >/dev/null 2>&1 || true
    rm -f "$tmp"
    return 1
}

manage_singbox() {
    # 检查sing-box状态
    local singbox_status=$(check_singbox 2>/dev/null)
    local singbox_installed=$?
    
    clear
    echo ""
    green "=== sing-box 管理 ===\n"
    printf "${purple}singbox 状态: %s${re}\n\n" "$(to_chinese "$singbox_status")"
    green "1. 启动sing-box服务"
    skyblue "-------------------"
    green "2. 停止sing-box服务"
    skyblue "-------------------"
    green "3. 重载sing-box服务"
    skyblue "-------------------"
	red "s. 重启sing-box服务"
    skyblue "-------------------"
    green "4. Tunnel 隧道连接 IP：自动"
    green "5. Tunnel 隧道连接 IP：仅IPv4"
    green "6. Tunnel 隧道连接 IP：仅IPv6"
	green "7. CDN IP同步管理"
	green "8. 检查sing-box"
    skyblue "-------------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    reading "\n请输入选择: " choice
    case "${choice}" in
        1) start_singbox ;;  
        2) stop_singbox ;;
		3) if ! command_exists systemctl && ! command -v rc-service >/dev/null 2>&1; then
		       red "没有 systemd / OpenRC，无法重载 sing-box"
		   elif [ -x /etc/sing-box/sing-box ] && ! /etc/sing-box/sing-box check -C /etc/sing-box/conf >/dev/null 2>&1; then
		       red "配置校验失败，未重载 sing-box"
		   elif ! svc_reload_singbox; then
		       red "重载 sing-box 失败（systemctl/rc-service reload 返回非零）"
		   elif ! svc_is_active sing-box; then
		       red "重载后 sing-box 未处于运行状态"
		   else
		       green "重载完成"
		   fi
			;;
        s|S) read -rp "确定要重启 sing-box 服务吗？输入 y 确认: " confirm
             if [[ "$confirm" =~ ^[Yy]$ ]]; then
             restart_singbox
             else
             green "已取消重启"
             sleep 1
             fi
              ;;
		4) _set_cloudflared_edge_ip 0 "自动" ;;
		5) _set_cloudflared_edge_ip 4 "仅IPv4" ;;
		6) _set_cloudflared_edge_ip 6 "仅IPv6" ;;
7)
    cdn_ip_manager
    ;;
8) 
    clear
    _sb_remote_tmp=$(mktemp /tmp/sb-remote.XXXXXX.sh)
           if verified_download "https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/sing-boxjc.sh" "$_sb_remote_tmp" ""; then bash "$_sb_remote_tmp"; else red "远程脚本下载失败或校验未通过，已取消执行"; sleep 1; fi
           rm -f "$_sb_remote_tmp"
    ;;
        0) return ;;
        *) red "无效的选项！" && sleep 1 && manage_singbox;;
    esac
}            

# cf 管理
manage_cf() {
clear
skyblue "请选择 Cloudflare 验证方式："
echo -e " ${green}1)${re} Cloudflare API Token"
echo -e " ${green}2)${re} Cloudflare Global API Key"
local auth_choice
reading "请输入选择 [1-2]（默认 1）: " auth_choice
[[ -z "$auth_choice" ]] && auth_choice=1
case "$auth_choice" in
    1)
        cf_auth_token || return 1
        ;;
    2)
        cf_auth_global || return 1
        ;;
    *)
        red "无效选择！"
        return 1
        ;;
esac
while true; do
    echo -e "${skyblue}==========================================${re}"
    echo -e "${skyblue}        Cloudflare ${re}"
    echo -e "${skyblue}==========================================${re}"
    green "1. 查看隧道"
    green "2. 添加隧道路由"
    green "3. 添加dns解析"
    green "4. 删除dns解析"
    green "5. 新建回源规则"
    green "6. 删除回源规则"
    echo -e "  ${red}0)${re} 返回"
    echo -e "${skyblue}==========================================${re}"
    local cf_tunnel_choice
    reading "请输入选择 [0-6]: " cf_tunnel_choice
    case "$cf_tunnel_choice" in
        1)
            clear
            if ! cf_get_account_id; then
                red "获取 Cloudflare Account ID 失败！"
            else
                cf_list_tunnels
            fi
            echo
            reading "按回车返回..." _
            clear
            ;;
        2)
            cf_add_tunnel_route
            ;;
        3)
            cf_ensure_auth || return 1
            cf_select_zone || return 1
            local subdomain domain raw_ip server_ip
            server_ip=$(get_realip)
            echo
            green "检测到本机公网 IP: $server_ip"
            reading "请输入主机记录（例如 www，直接回车表示根域名）: " subdomain
            reading "请输入 IP 地址（直接回车使用本机 IP）: " raw_ip
            [[ -z "$raw_ip" ]] && raw_ip="$server_ip"
            if [[ -z "$subdomain" || "$subdomain" == "@" ]]; then
                domain="$zone_domain"
            else
                domain="${subdomain}.${zone_domain}"
            fi
            if cf_upsert_dns "$zone_id" "$domain" "$raw_ip"; then
                green "DNS 解析添加成功"
                green "$domain → $raw_ip"
            else
                red "DNS 解析添加失败"
            fi
            ;;
        4)
            while true; do
                cf_select_zone || break
                cf_select_dns_record_menu
            done
            ;;
        5)
            clear
            cf_add_origin_rule_menu
            echo
            reading "按回车返回..." _
            clear
            ;;
        6)
            clear
            cf_delete_origin_rule_menu
            echo
            reading "按回车返回..." _
            clear
            ;;
        0)
            break
            ;;
        *)
            red "无效的选项！"
            ;;
    esac
done
}

# 查看节点信息和订阅链接
check_nodes() {
    local sub_file="${work_dir}/sub.txt"
    if [ -f "$sub_file" ]; then
        green "================ 节点链接 ================"
        echo
        # sub.txt 是给客户端订阅用的 base64（保持不变）；这里解码后一行一个节点显示
        local _links _ln _n=0
        _links=$(base64 -d "$sub_file" 2>/dev/null | tr -d '\r')
        [ -n "$_links" ] || _links=$(cat "$URL_DIR"/*.txt 2>/dev/null)
        while IFS= read -r _ln; do
            [ -n "$_ln" ] || continue
            _n=$((_n + 1))
            green "[${_n}]"
            purple "$_ln"
            echo
        done <<< "$_links"
        [ "$_n" -gt 0 ] || red "暂无节点"
        green "=========================================="
    else
        red "sub.txt 文件不存在：$sub_file"
    fi
    local nginx_conf="/etc/nginx/conf.d/sing-box.conf"
    local domain_conf="/etc/nginx/conf.d/sing-box1.conf"
    local found_any=false
    if [ -f "$domain_conf" ]; then
        local sub_domain=$(sed -n 's/^\s*server_name\s\+\([^;]\+\);.*/\1/p' "$domain_conf" | tr -d ' ')
        local sub_port=$(sed -n 's/^\s*listen\s\+\([0-9]\+\).*/\1/p' "$domain_conf" | head -n 1)
        local sub_path=$(sed -n 's|.*location = /\([^ {]*\).*|\1|p' "$domain_conf")
        if [ -n "$sub_domain" ] && [ "$sub_domain" != "_" ]; then
            local domain_url="https://${sub_domain}:${sub_port}/${sub_path}"
            green "订阅链接: ${purple}${domain_url}${re}"
            found_any=true
        fi
    fi
    if [ -f "$nginx_conf" ]; then
        server_ip=$(get_realip)
        lujing=$(sed -n 's|.*location = /\([^ ]*\).*|\1|p' "$nginx_conf")
        sub_port=$(sed -n 's/^\s*listen\s\+\([0-9]\+\).*/\1/p' "$nginx_conf" | head -n 1)
        base64_url="http://${server_ip}:${sub_port}/${lujing}"
        green "订阅链接: ${purple}${base64_url}${re}"
        found_any=true
    fi
    if [ "$found_any" = false ]; then
        red "订阅服务未配置或订阅已关闭"
    fi
    echo
    if svc_is_active sing-box; then
        green "sing-box 服务：运行中"
    else
        red "sing-box 服务：未运行"
    fi
    if svc_is_active nginx; then
        green "nginx 服务：运行中"
    else
        red "nginx 服务：未运行"
    fi
    local _lp
    for _lp in $(jq -r '.inbounds[0].listen_port // empty' /etc/sing-box/conf/*.json 2>/dev/null | sort -u); do
        if ss -lntu 2>/dev/null | grep -qE "[:.]${_lp}([[:space:]]|$)"; then
            green "监听端口 ${_lp}：正常"
        else
            red "监听端口 ${_lp}：未监听"
        fi
    done
}

# WARP 分流管理
warp_manage() {
    check_singbox &>/dev/null
    if [ $? -eq 2 ]; then
        yellow "sing-box 尚未安装！"; sleep 1; return
    fi
    clear  
    route_file="${conf_dir}/route.json"  
    outbound_file="${conf_dir}/outbounds.json"  
    echo ""  
    green "=== WARP / 节点分流管理 ===\n"  
    local current_final  
    current_final=$(jq -r '.route.final // empty' "$route_file" 2>/dev/null)  
    if [ -z "$current_final" ] || [ "$current_final" == "direct" ] || [ "$current_final" == "null" ]; then  
        echo -e "当前全局默认出站: ${skyblue}direct (服务器原IP直连)${re}\n"  
    else  
        echo -e "当前全局默认出站: ${purple}${current_final} ${yellow}[全局代理已开启]${re}\n"  
    fi  
    green "当前已启用的分流规则 (输入对应字母可快捷切换出站):"  
    local has_rules=0  
    local rule_letters=("a" "b" "c" "d" "e" "f" "g" "h" "i" "j" "k" "l" "m" "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "x" "y" "z")  
    local rule_indices=()  
    local rule_count=0  
    while IFS='|' read -r p1 p2 p3 r_idx; do  
        [ -z "$p1" ] && continue  
        local current_letter="${rule_letters[$rule_count]}"  
        echo -e "  - ${yellow}[${current_letter}]${re} ${skyblue}${p1}${re} - ${green}${p2}${re} - ${purple}出站: ${p3}${re}"  
        rule_indices[$rule_count]="$r_idx"  
        rule_count=$((rule_count + 1))  
        has_rules=1  
    done < <(jq -r '  
        {"vmess-ws": "vmess-argo", "vless-reality": "xtls-reality", "hysteria2": "hysteria2", "tuic": "tuic"} as $inMap  
        | (.route.rules // []) | to_entries[]  
        | .key as $idx  
        | .value as $r  
        | (
            if $r.rule_set then "[预设规则] \($r.rule_set | join(", "))" 
            elif $r.domain_suffix then "[域名后缀] \($r.domain_suffix | join(", "))" 
            elif $r.domain_keyword then "[域名关键字] \($r.domain_keyword | join(", "))" 
            elif $r.domain then "[全域名] \($r.domain | join(", "))" 
            elif $r.geosite then "[GeoSite] \($r.geosite | join(", "))" 
            elif $r.geoip then "[GeoIP] \($r.geoip | join(", "))" 
            elif $r.ip_cidr then "[IP/CIDR] \($r.ip_cidr | join(", "))" 
            else "[所有流量]" end
          ) as $p1  
        | (
            if $r.auth_user and ($r.auth_user | length > 0) then
               "用户: " + ($r.auth_user | join(","))
            elif $r.inbound and ($r.inbound | length > 0) then
               "入站: " + ($inMap[$r.inbound[0]] // $r.inbound[0])
            else "全部用户" end
          ) as $p2  
        | $r.outbound as $p3  
        | "\($p1)|\($p2)|\($p3)|\($idx)"  
    ' "$route_file" 2>/dev/null)  
    [ $has_rules -eq 0 ] && echo "    无"  
    echo ""  
    green "已添加的 Socks/HTTP 代理出站:"
    jq -r '.outbounds[]? | select(.tag != "direct" and .tag != "wireguard-out") | "  - \(.tag) [\(.type)]"' "$outbound_file" 2>/dev/null || echo "    无"
    echo ""
    green "1. 设置分流服务"
    skyblue "----------------------"
    red "2. 删除分流规则"
    skyblue "--------------"
    green "3. 添加 Socks5/HTTP 出站"
    skyblue "----------------------"
    red "4. 管理 Socks5/HTTP 出站"
    skyblue "----------------------"
	green "5. 添加 warp 出站"
    skyblue "----------------------"
	green "6. 优化DNS地址"
	skyblue "----------------------"
	green "7. 网页面板（fanout）"
    skyblue "----------------------"
	green "8. 网页版分流"
    skyblue "----------------------"
    purple "0. 返回主菜单"
    skyblue "------------"
    purple "00. 退出脚本"
    skyblue "------------"
    reading "请输入选择: " choice
	local target_rule_idx=-1
    for i in "${!rule_letters[@]}"; do
        if [ "$choice" == "${rule_letters[$i]}" ]; then
            if [ $i -lt ${#rule_indices[@]} ]; then
                target_rule_idx="${rule_indices[$i]}"
            fi
            break
        fi
    done
    if [ "$target_rule_idx" -ne -1 ]; then
        local selected_out=""
        if select_outbound_target; then
            if jq --argjson r_idx "$target_rule_idx" --arg new_out "$selected_out" \
                '.route.rules[$r_idx].outbound = $new_out' \
                "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file" &&
               svc_reload_singbox; then
                green "\n成功将该规则的出站修改为：${purple}${selected_out}${re}"
            else
                red "切换出站失败（配置写入或重载失败）"
            fi
            sleep 1
        else
            red "操作已取消"; sleep 1
        fi
        warp_manage
        return
    fi
    case "${choice}" in
        1)  add_rule_menu ;;
        2)  delete_rule_menu ;;
        3)  add_socks5_proxy ;;
        4)  delete_socks5_proxy ;;
		5)  _warp_tmp=$(mktemp /tmp/warp-menu.XXXXXX.sh)
            if verified_download "https://gitlab.com/fscarmen/warp/-/raw/main/menu.sh" "$_warp_tmp" ""; then bash "$_warp_tmp"; else red "WARP 菜单下载失败或校验未通过"; sleep 1; fi
            rm -f "$_warp_tmp" ;;
		6)  
            clear
            echo "当前DNS地址"
            echo "------------------------"
            cat /etc/resolv.conf
            echo "------------------------"
            echo ""
            # 询问用户是否要优化DNS设置
            read -p $'\033[1;35m是否要设置为Cloudflare和Google的DNS地址？(y/n): \033[0m' choice

            if [ "$choice" == "y" ]; then
                echo "设置DNS为Cloudflare和Google"
                optimize_dns
                echo "DNS地址已更新"
                echo "------------------------"
                cat /etc/resolv.conf
                echo "------------------------"
            else
                echo "DNS设置未更改"
            fi
			sleep 1; warp_manage
              ;;
	    7)  extract_fanout_socks ;;
	    8)
        clear
        green "=== 网页版分流 ==="
        skyblue "------------------------"
        green "1. 开启"
        red "2. 卸载"
        skyblue "------------------------"
        purple "0. 返回上级菜单"
        skyblue "------------------------"
        read -p "请输入选择: " web_choice
        case "$web_choice" in
            1)
                echo "正在启动..."
                local WEB_SCRIPT_URL="https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/singbox_web.py"
                
                mkdir -p /etc/sing-box
                if ! verified_download "$WEB_SCRIPT_URL" "/etc/sing-box/singbox_web.py" "import"; then
                    red "下载失败或校验未通过，请检查远程链接是否正确！"
                    sleep 2
                    warp_manage
                    return
                fi
                
                # 停止旧进程
                pkill -f singbox_web.py
                # 后台运行
                nohup python3 /etc/sing-box/singbox_web.py > /dev/null 2>&1 &
                sleep 1
                
                if [ -f "/etc/sing-box/web_config.json" ]; then
                    local web_port=$(grep -o '"port": *[0-9]*' /etc/sing-box/web_config.json | grep -o '[0-9]*')
                    local web_pwd=$(grep -o '"password": *"[^"]*"' /etc/sing-box/web_config.json | cut -d'"' -f4)
                    local server_ip=$(curl -s https://api.ipify.org || hostname -I | awk '{print $1}')
                    
                    echo
                    echo -e "  ${G}成功启动${N}"
                    echo
                    echo -e "  ${B}管理地址  http://${server_ip}:${web_port}/${N}"
                    echo -e "  ${B}访问口令  ${web_pwd}${N}"
                    echo
                else
                    red "面板启动异常，请检查 Python 环境或依赖。"
                fi
                echo ""
                read -p "按回车键继续..."
                ;;
            2)
                echo "正在卸载..."
                pkill -f singbox_web.py
                rm -f /etc/sing-box/singbox_web.py
                rm -f /etc/sing-box/web_config.json
                green "已卸载"
                sleep 1
                ;;
			0)
                warp_manage
                return
                ;;
            *)
                red "无效选项"
                sleep 1
                ;;
        esac
        warp_manage
        ;;
        0)  return ;;
        00) exit 0 ;;
        *)  red "无效选项"; sleep 1; warp_manage ;;
    esac
}

#fanout socks
# 旧入口保留：WARP 分流菜单第 7 项原来装完 fanout 再调 f 快捷命令，
# 现在菜单全在网页面板里，直接进来即可（不再检测 command -v f）。
extract_fanout_socks() {
    fanout_menu
}

# ══════════════════ 网页面板（fanout） ══════════════════
# 网页版就是 fanout：它读写同一套 /etc/sing-box 配置，专门管入站、订阅用户、
# Nginx、证书和分流。这里把原来 f 快捷命令的全部管理功能搬进来：
# 开关、地址口令、端口/路径/口令、开机自启、隧道列表、日志、更新、IPv6、
# 面板域名反代、彻底卸载（含数据与 Go）。装了 fanout 之后不再需要 /usr/local/bin/f。
#
# 路径都用可覆盖的变量：测试里指到临时目录，真机上就是系统路径。
FANOUT_WORK_DIR="${FANOUT_WORK_DIR:-/var/lib/fanout}"
FANOUT_UNIT="${FANOUT_UNIT:-fanout}"
FANOUT_BIN="${FANOUT_BIN:-/usr/local/bin/fanout}"
FANOUT_NGX="${FANOUT_NGX:-/etc/nginx/conf.d/fanout-panel.conf}"
FANOUT_SINGBOX_DIR="${FANOUT_SINGBOX_DIR:-/etc/sing-box}"
FANOUT_SINGBOX_CONF="${FANOUT_SINGBOX_CONF:-${FANOUT_SINGBOX_DIR}/conf}"
FANOUT_SYSCTL_DIR="${FANOUT_SYSCTL_DIR:-/etc/sysctl.d}"
FANOUT_NETNS_DIR="${FANOUT_NETNS_DIR:-/var/run/netns}"
FANOUT_OLD_MENU="${FANOUT_OLD_MENU:-/usr/local/bin/f}"
FANOUT_UNIT_DIR="${FANOUT_UNIT_DIR:-/etc/systemd/system}"
FANOUT_INITD_DIR="${FANOUT_INITD_DIR:-/etc/init.d}"
FANOUT_LOG_FILE="${FANOUT_LOG_FILE:-/var/log/${FANOUT_UNIT}.log}"
FANOUT_INSTALL_URL="${FANOUT_INSTALL_URL:-https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/fanout/install.sh}"
FANOUT_GO_DIR="${FANOUT_GO_DIR:-/usr/local/go}"
FANOUT_GOPATH="${FANOUT_GOPATH:-$HOME/go}"
FANOUT_GO_CACHE="${FANOUT_GO_CACHE:-/root/.cache/go-build}"
FANOUT_GO_CONFIG="${FANOUT_GO_CONFIG:-/root/.config/go}"
FANOUT_ROOT_GOPATH="${FANOUT_ROOT_GOPATH:-/root/go}"
# 需要清理 go 环境变量的 shell 配置；单独列成变量，测试里指到临时文件
FANOUT_PROFILE_FILES="${FANOUT_PROFILE_FILES:-/etc/profile /etc/profile.d/*go* $HOME/.bashrc $HOME/.bash_profile $HOME/.zshrc $HOME/.profile /root/.bashrc /root/.bash_profile /root/.zshrc /root/.profile}"
# 等就绪的轮询次数（每次 1 秒）；测试里调小
FANOUT_WAIT_TRIES="${FANOUT_WAIT_TRIES:-15}"

# 装了没：只有二进制可执行才算（只剩数据目录不算已安装，否则会跳过安装直接拉起不存在的服务）
fanout_installed() {
    [ -x "$FANOUT_BIN" ] || return 1
    [ -f "$(fanout_unit_file)" ] || ! fanout_agent_installed
}

# systemd 与 OpenRC 两套：能 systemctl 且确实由 systemd 引导才算 systemd
fanout_is_systemd() {
    # 测试里强制走某一条分支（容器通常没有 /run/systemd/system）
    case "${FANOUT_FORCE_INIT:-}" in
        systemd) return 0 ;;
        openrc)  return 1 ;;
    esac
    command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]
}

fanout_unit_file() {
    if fanout_is_systemd; then
        echo "${FANOUT_UNIT_DIR}/${FANOUT_UNIT}.service"
    else
        echo "${FANOUT_INITD_DIR}/${FANOUT_UNIT}"
    fi
}

# 服务在跑没
fanout_running() {
    if fanout_is_systemd; then
        systemctl is-active --quiet "$FANOUT_UNIT" 2>/dev/null && return 0
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service "$FANOUT_UNIT" status >/dev/null 2>&1 && return 0
    fi
    return 1
}

# 开机自启开没开
fanout_autostart_enabled() {
    if fanout_is_systemd; then
        systemctl is-enabled --quiet "$FANOUT_UNIT" 2>/dev/null && return 0
        return 1
    fi
    rc-update show default 2>/dev/null | grep -qE "^[[:space:]]*${FANOUT_UNIT}[[:space:]]"
}

fanout_autostart_text() {
    fanout_autostart_enabled && echo "enabled" || echo "disabled"
}

# 主菜单状态栏用：运行中 / 已关闭 / 未安装
fanout_status_text() {
    if ! fanout_installed; then
        echo "未安装"
        return
    fi
    if fanout_running; then
        echo "运行中"
    elif fanout_is_systemd && [ "$(systemctl is-active "$FANOUT_UNIT" 2>/dev/null)" = "activating" ]; then
        # Restart=on-failure 的等待重启期：程序在反复崩溃，不是被关掉
        echo "启动失败，反复重启中（看日志）"
    else
        echo "已关闭"
    fi
}

fanout_version() {
    local v=""
    [ -x "$FANOUT_BIN" ] && v=$("$FANOUT_BIN" -version 2>/dev/null | sed -E 's/.*[[:space:]]//')
    echo "${v:--}"
}

# 监听端口以 settings.json 为准；老安装没有它时退回服务文件里的 -web
fanout_port() {
    local p=""
    p=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' \
        "$FANOUT_WORK_DIR/settings.json" 2>/dev/null | head -1)
    if [ -z "$p" ]; then
        p=$(grep -oE '\-web [0-9]+' "$(fanout_unit_file)" 2>/dev/null |
            grep -oE '[0-9]+' | head -1)
    fi
    [ -n "$p" ] || p=8899
    echo "$p"
}

# 访问路径去掉首尾斜杠；没有就返回空
fanout_basepath() {
    local b=""
    b=$(cat "$FANOUT_WORK_DIR/basepath" 2>/dev/null | tr -d '[:space:]')
    b="${b#/}"
    b="${b%/}"
    echo "$b"
}

fanout_password() {
    cat "$FANOUT_WORK_DIR/password" 2>/dev/null | tr -d '[:space:]'
}

# 网页登录用户名（v1.4.0 起有账号；老版本没有这个文件时默认 admin）
fanout_username() {
    local u
    u=$(cat "$FANOUT_WORK_DIR/username" 2>/dev/null | tr -d '[:space:]')
    echo "${u:-admin}"
}

fanout_ip() {
    local ip=""
    ip=$(curl -4 -s --connect-timeout 5 --max-time 6 https://api.ipify.org 2>/dev/null)
    if ! [[ "$ip" =~ ^[0-9.]+$ ]]; then
        ip=$(curl -4 -s --connect-timeout 5 --max-time 6 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    fi
    if ! [[ "$ip" =~ ^[0-9.]+$ ]]; then
        ip=$(hostname -I 2>/dev/null | cut -d' ' -f1)
    fi
    echo "${ip:-<本机IP>}"
}

# 当前绑定的面板域名（从 nginx 反代配置反推，不另存状态文件）
fanout_domain() {
    [ -f "$FANOUT_NGX" ] || return 1
    sed -n 's/^[[:space:]]*server_name[[:space:]]\{1,\}\([^;]*\);.*/\1/p' "$FANOUT_NGX" | head -1
}

fanout_https_port() {
    [ -f "$FANOUT_NGX" ] || return 1
    sed -n 's/^[[:space:]]*listen[[:space:]]\{1,\}\([0-9]\{1,\}\)[[:space:]].*/\1/p' "$FANOUT_NGX" 2>/dev/null | head -1
}

# 完整访问地址：https://域名(:端口)/路径/；面板只监听 127.0.0.1，没绑域名就没有外部地址
fanout_url() {
    local d hp bp port
    bp=$(fanout_basepath)
    d=$(fanout_domain)
    if [ -n "$d" ]; then
        hp=$(fanout_https_port)
        hp=${hp:-443}
        if [ "$hp" = "443" ]; then
            echo "https://${d}/${bp:+$bp/}"
        else
            echo "https://${d}:${hp}/${bp:+$bp/}"
        fi
        return
    fi
    echo "未绑定域名（面板只走 HTTPS，先用「域名设置」绑定域名或 IP）"
}

# 运行中的隧道数（netns 名 fo*）
fanout_tunnel_count() {
    local n=0
    if [ -d "$FANOUT_NETNS_DIR" ]; then
        n=$(ls -d "$FANOUT_NETNS_DIR"/fo* 2>/dev/null | wc -l | tr -d ' ')
    fi
    echo "${n:-0}"
}

fanout_show_logs() {
    local n="${1:-25}"
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u "$FANOUT_UNIT" -n "$n" --no-pager 2>/dev/null && return 0
    fi
    if [ -f "$FANOUT_LOG_FILE" ]; then
        tail -n "$n" "$FANOUT_LOG_FILE" 2>/dev/null && return 0
    fi
    yellow "  暂无日志"
}

# 打印完整访问地址与口令（域名优先，可直接复制）
fanout_show_addr() {
    local port bp pw
    port=$(fanout_port)
    bp=$(fanout_basepath)
    pw=$(fanout_password)
    echo
    echo -e "  状态      $(fanout_status_text)"
    echo -e "  版本      $(fanout_version)"
    echo -e "  开机自启  $(fanout_autostart_text)"
    echo
    # 整行同一种样式、值前后不插颜色码：手机 SSH 客户端长按就能选中复制
    printf '  \033[1m管理地址  %s\033[0m\n' "$(fanout_url)"
    printf '  \033[1m用户名    %s\033[0m\n' "$(fanout_username)"
    printf '  \033[1m访问口令  %s\033[0m\n' "${pw:-<未生成，首次启动会写入 ${FANOUT_WORK_DIR}/password>}"
    echo
    if [ -z "$pw" ]; then
        yellow "  （第一次启动后才有口令，见日志 journalctl -u ${FANOUT_UNIT} -n 30）"
    fi
    echo -e "  运行隧道  $(fanout_tunnel_count) 条"
    echo
}

# 在网页终端里重启终端所在的服务会把 shell 一起杀掉：判断当前是不是在 $1 的终端里
fanout_in_term() {
    [ -n "${FANOUT_TERM:-}" ] || return 1
    if [ -n "${FANOUT_TERM_UNIT:-}" ]; then
        [ "$FANOUT_TERM_UNIT" = "$1" ]
        return
    fi
    grep -qE "/$1\.service(/|$)" "/proc/$$/cgroup" 2>/dev/null
}

# 3 秒后在服务外执行：$1 systemd 下的 sh 命令，$2 OpenRC 下的 sh 命令
fanout_defer_cmd() {
    local c
    if fanout_is_systemd; then
        c="$1"
        if command -v systemd-run >/dev/null 2>&1 &&
            systemd-run --quiet --unit "fanout-restart-$$-${RANDOM}" --on-active=3 /bin/sh -c "$c" >/dev/null 2>&1; then
            return 0
        fi
        c="sleep 3; ${c//systemctl /systemctl --no-block }"
    elif command -v rc-service >/dev/null 2>&1; then
        c="sleep 3; $2"
    else
        return 1
    fi
    if command -v setsid >/dev/null 2>&1; then
        setsid nohup sh -c "$c" >/dev/null 2>&1 </dev/null &
    else
        nohup sh -c "$c" >/dev/null 2>&1 </dev/null &
    fi
    return 0
}

# 服务控制：systemd / OpenRC 各一套
# 失败时保留服务管理器的错误信息（不再全重定向到 /dev/null），调用方检查返回值。
fanout_svc_start() {
    local out rc
    if fanout_is_systemd; then
        out=$(systemctl enable --now "$FANOUT_UNIT" 2>&1) || out=$(systemctl start "$FANOUT_UNIT" 2>&1)
        rc=$?
        [ "$rc" -ne 0 ] && red "启动网页面板失败：${out}"
        return "$rc"
    elif command -v rc-service >/dev/null 2>&1; then
        rc-update add "$FANOUT_UNIT" default >/dev/null 2>&1
        out=$(rc-service "$FANOUT_UNIT" start 2>&1)
        rc=$?
        [ "$rc" -ne 0 ] && red "启动网页面板失败：${out}"
        return "$rc"
    else
        red "没有 systemd / OpenRC，无法托管网页面板"
        return 1
    fi
}

fanout_svc_stop() {
    local out rc
    if fanout_is_systemd; then
        out=$(systemctl disable --now "$FANOUT_UNIT" 2>&1)
        rc=$?
        [ "$rc" -ne 0 ] && red "停止网页面板失败：${out}"
        return "$rc"
    elif command -v rc-service >/dev/null 2>&1; then
        out=$(rc-service "$FANOUT_UNIT" stop 2>&1)
        rc=$?
        rc-update del "$FANOUT_UNIT" default >/dev/null 2>&1
        [ "$rc" -ne 0 ] && red "停止网页面板失败：${out}"
        return "$rc"
    fi
    return 0
}

fanout_svc_restart() {
    local out rc
    if fanout_in_term "$FANOUT_UNIT" && fanout_running &&
        fanout_defer_cmd "systemctl restart $FANOUT_UNIT" "rc-service $FANOUT_UNIT restart"; then
        FANOUT_SVC_DEFERRED=1
        yellow "3 秒后重启面板，终端会断开后自动重连"
        return 0
    fi
    if fanout_is_systemd; then
        out=$(systemctl restart "$FANOUT_UNIT" 2>&1)
        rc=$?
    elif command -v rc-service >/dev/null 2>&1; then
        out=$(rc-service "$FANOUT_UNIT" restart 2>&1)
        rc=$?
    else
        red "没有 systemd / OpenRC，无法托管网页面板"
        return 1
    fi
    [ "$rc" -ne 0 ] && red "重启网页面板失败：${out}"
    return "$rc"
}

fanout_svc_daemon_reload() {
    fanout_is_systemd && systemctl daemon-reload >/dev/null 2>&1
    return 0
}

# 端口真的在监听（ss 优先，没有 ss 用 curl 打一下本机）
fanout_port_listening() {
    local port
    port=$(fanout_port)
    [ -n "$port" ] || return 1
    if command -v ss >/dev/null 2>&1; then
        [ -n "$(ss -tlnH "sport = :${port}" 2>/dev/null)" ]
        return
    fi
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}/" 2>/dev/null)
    [ -n "$code" ] && [ "$code" != "000" ]
}

# 等面板真的可用：最多 15 秒，直到服务在跑、password / basepath 已写出、端口在监听，
# 并且 2 秒后进程还活着。只看 systemd 的 active 不够：Type=simple 一 fork 就算 active，
# 程序刚写完口令就崩溃（崩溃重启循环）时会被误报成「已开启」。超时由调用方摊日志。
fanout_wait_ready() {
    local i pw bp
    [ -n "${FANOUT_SVC_DEFERRED:-}" ] && return 0
    for i in $(seq 1 "$FANOUT_WAIT_TRIES"); do
        if fanout_running; then
            pw=$(fanout_password)
            bp=$(fanout_basepath)
            if [ -n "$pw" ] && [ -n "$bp" ] && fanout_port_listening; then
                sleep 2
                fanout_running && fanout_port_listening && return 0
            fi
        fi
        sleep 1
    done
    return 1
}

# 一键开启：没装就先装（沿用脚本的校验下载），装了就直接拉起
fanout_enable() {
    local tmp pw bp
    if ! fanout_installed; then
        yellow "检测到网页面板还没安装，正在自动安装 fanout..."
        tmp=$(mktemp /tmp/sb-fanout-install.XXXXXX.sh) || return 1
        if ! verified_download "$FANOUT_INSTALL_URL" "$tmp" "fanout-"; then
            rm -f "$tmp"
            red "下载安装脚本失败或校验未通过，已取消（不执行不完整的脚本）"
            return 1
        fi
        if ! bash "$tmp"; then
            rm -f "$tmp"
            red "安装失败，详情见上面的输出"
            return 1
        fi
        rm -f "$tmp"
        hash -r 2>/dev/null || true
        if ! fanout_installed; then
            red "安装脚本跑完了，但还是没找到 $FANOUT_BIN"
            return 1
        fi
        fanout_agent_restart_if_installed
    fi

    # 旧版本留下的 f 快捷命令已经没人维护，顺手清掉
    rm -f "$FANOUT_OLD_MENU"

    green "正在启动网页面板..."
    if ! fanout_svc_start; then
        return 1
    fi

    if ! fanout_wait_ready; then
        # 服务在跑但访问路径是空的，多半是用户自己把路径去掉了，不算故障
        pw=$(fanout_password)
        bp=$(fanout_basepath)
        if fanout_running && fanout_port_listening && [ -n "$pw" ] && [ -z "$bp" ]; then
            yellow "访问路径为空（已被去掉前缀），按无前缀访问"
        else
            red "网页面板 15 秒内没准备好（进程退出、端口没监听或口令/路径未写出），最近的日志："
            fanout_show_logs 25
            return 1
        fi
    fi

    green "网页面板已开启。"
    fanout_show_addr
    return 0
}

# 一键关闭：停服务、取消自启，数据全部保留
fanout_disable() {
    if ! fanout_installed; then
        yellow "网页面板还没安装。"
        return 0
    fi
    local confirm
    read -rp "确定关闭网页面板？(y/N，数据会保留): " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { yellow "已取消"; return 1; }
    if ! fanout_svc_stop; then
        yellow "停止服务命令报错，下面确认进程是否已退出"
    fi
    sleep 1
    if fanout_running; then
        red "没能停掉，看看日志："
        fanout_show_logs 25
        return 1
    fi
    green "网页面板已关闭（端口已释放，${FANOUT_WORK_DIR} 里的数据、口令、节点配置都保留）"
    return 0
}

# 改口令：留空则随机生成
fanout_change_password() {
    if ! fanout_installed; then
        red "网页面板还没安装"
        return 1
    fi
    local pw
    read -rp "新口令（至少 8 位，留空随机生成）: " pw
    if [ -n "$pw" ] && [ ${#pw} -lt 8 ]; then
        red "口令至少 8 位"
        return 1
    fi
    if [ -z "$pw" ]; then
        pw=$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')
    fi
    mkdir -p "$FANOUT_WORK_DIR"
    umask 077
    printf '%s\n' "$pw" > "$FANOUT_WORK_DIR/password"
    fanout_svc_restart || { red "重启网页面板失败"; return 1; }
    fanout_wait_ready || { red "重启后 15 秒内没就绪，日志："; fanout_show_logs 25; return 1; }
    green "新口令：$pw"
    fanout_show_addr
}

# 改访问路径：留空则删掉文件让 fanout 重新随机生成
fanout_change_basepath() {
    if ! fanout_installed; then
        red "网页面板还没安装"
        return 1
    fi
    local bp
    read -rp "新访问路径（留空随机生成）: " bp
    bp="${bp#/}"
    bp="${bp%/}"
    if [ -z "$bp" ]; then
        rm -f "$FANOUT_WORK_DIR/basepath"
    else
        if ! [[ "$bp" =~ ^[A-Za-z0-9_-]+$ ]]; then
            red "访问路径只能用字母、数字、- 和 _"
            return 1
        fi
        mkdir -p "$FANOUT_WORK_DIR"
        umask 077
        printf '%s\n' "$bp" > "$FANOUT_WORK_DIR/basepath"
    fi
    fanout_svc_restart || { red "重启网页面板失败"; return 1; }
    fanout_wait_ready || { red "重启后 15 秒内没就绪，日志："; fanout_show_logs 25; return 1; }
    green "新路径：/$(fanout_basepath)/"
    fanout_show_addr
}

# 改端口：settings.json 是权威来源；老 unit 里的 -web 与 nginx 的 proxy_pass 一起同步
fanout_set_settings_port() {
    local new="$1"
    mkdir -p "$FANOUT_WORK_DIR" || return 1
    if [ -f "$FANOUT_WORK_DIR/settings.json" ]; then
        if grep -q '"port"' "$FANOUT_WORK_DIR/settings.json"; then
            sed -i -E "s/\"port\"[[:space:]]*:[[:space:]]*[0-9]+/\"port\": ${new}/" \
                "$FANOUT_WORK_DIR/settings.json" || return 1
        else
            sed -i -E "1s/\{/\{\n  \"port\": ${new},/" "$FANOUT_WORK_DIR/settings.json" || return 1
        fi
    else
        printf '{\n  "port": %s,\n  "listen_addr": ""\n}\n' "$new" > "$FANOUT_WORK_DIR/settings.json" || return 1
        chmod 600 "$FANOUT_WORK_DIR/settings.json" || return 1
    fi
}

fanout_change_port() {
    if ! fanout_installed; then
        red "网页面板还没安装"
        return 1
    fi
    local cur new
    cur=$(fanout_port)
    read -rp "新端口 (当前 ${cur}): " new
    [ -z "$new" ] && { yellow "未修改"; return 0; }
    if ! [[ "$new" =~ ^[0-9]+$ ]] || [ "$new" -lt 1 ] || [ "$new" -gt 65535 ]; then
        red "端口不合法"
        return 1
    fi
    if [ "$new" = "$cur" ]; then
        yellow "端口未变"
        return 0
    fi
    if command -v ss >/dev/null 2>&1 && [ -n "$(ss -tlnH "sport = :${new}" 2>/dev/null)" ]; then
        red "端口 ${new} 已被占用"
        return 1
    fi

    fanout_set_settings_port "$new"
    # 老安装把端口写死在 unit 里，一并改掉，免得重启后被旧值拽回去
    local unit
    unit=$(fanout_unit_file)
    [ -f "$unit" ] && sed -i "s/-web ${cur}/-web ${new}/" "$unit" 2>/dev/null
    fanout_svc_daemon_reload

    # 配了域名反代时，后端端口跟着改，否则等于把面板指到空气上
    if [ -f "$FANOUT_NGX" ]; then
        sed -i -E "s#proxy_pass http://127\.0\.0\.1:[0-9]+;#proxy_pass http://127.0.0.1:${new};#" "$FANOUT_NGX"
        if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
            fanout_nginx_reload
        fi
    fi

    fanout_svc_restart || { red "重启网页面板失败"; return 1; }
    fanout_wait_ready || { red "改完端口后 15 秒内没就绪，日志："; fanout_show_logs 25; return 1; }
    green "已改为 ${new} 并重启"
    fanout_show_addr
}

fanout_nginx_reload() {
    if fanout_is_systemd; then
        if systemctl is-active --quiet nginx 2>/dev/null; then
            systemctl reload nginx >/dev/null 2>&1
        else
            systemctl enable --now nginx >/dev/null 2>&1
        fi
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service nginx reload >/dev/null 2>&1 || rc-service nginx start >/dev/null 2>&1
    fi
}

# 开机自启开关
fanout_toggle_autostart() {
    if ! fanout_installed; then
        red "网页面板还没安装"
        return 1
    fi
    if fanout_autostart_enabled; then
        if fanout_is_systemd; then
            systemctl disable "$FANOUT_UNIT" >/dev/null 2>&1
        else
            rc-update del "$FANOUT_UNIT" default >/dev/null 2>&1
        fi
        yellow "已关闭开机自启（当前这次运行不受影响）"
    else
        if fanout_is_systemd; then
            systemctl enable "$FANOUT_UNIT" >/dev/null 2>&1
        else
            rc-update add "$FANOUT_UNIT" default >/dev/null 2>&1
        fi
        green "已开启开机自启"
    fi
    echo "  开机自启：$(fanout_autostart_text)"
}

# 隧道列表：直连本机接口读 /api/tunnels（f 菜单同款做法）
fanout_list_tunnels() {
    if ! fanout_running; then
        yellow "网页面板没在运行，先开启再看隧道"
        return 1
    fi
    local port bp pw ck lt
    port=$(fanout_port)
    bp=$(fanout_basepath)
    pw=$(fanout_password)
    ck=$(mktemp)
    lt=$(cat "$FANOUT_WORK_DIR/localtoken" 2>/dev/null | tr -d '[:space:]')
    echo
    if [ -n "$lt" ]; then
        # 新版：本机令牌直连，不受两步验证影响
        curl -s --max-time 10 -H "X-Fanout-Local: ${lt}" \
            "http://127.0.0.1:${port}/${bp:+$bp/}api/tunnels" > "${ck}.json" 2>/dev/null
    else
        curl -s --max-time 10 -c "$ck" -X POST -d "username=$(fanout_username)&password=${pw}" \
            "http://127.0.0.1:${port}/${bp:+$bp/}login" -o /dev/null 2>/dev/null
        curl -s --max-time 10 -b "$ck" "http://127.0.0.1:${port}/${bp:+$bp/}api/tunnels" \
            > "${ck}.json" 2>/dev/null
    fi
    rm -f "$ck"

    # 用 sed 解析而不是 python3/jq：Alpine 最小安装两者都没有
    if [ ! -s "${ck}.json" ] || ! grep -q '"port"' "${ck}.json" 2>/dev/null; then
        echo "  还没有隧道（入口：网页「出口隧道」页新建）"
    else
        printf "  %-10s%-11s%-18s%s\n" "端口" "状态" "出口 IP" "节点"
        sed 's/{"slot"/\n{"slot"/g' "${ck}.json" | while IFS= read -r line; do
            case "$line" in *'"slot"'*) ;; *) continue ;; esac
            local p st ip hn
            p=$(echo "$line"  | sed -n 's/.*"port":\([0-9]*\).*/\1/p')
            st=$(echo "$line" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')
            ip=$(echo "$line" | sed -n 's/.*"exit_ip":"\([^"]*\)".*/\1/p')
            hn=$(echo "$line" | sed -n 's/.*"hostname":"\([^"]*\)".*/\1/p')
            [ -z "$p" ] && continue
            printf "  %-10s%-11s%-18s%s\n" "$p" "${st:--}" "${ip:--}" "${hn:--}"
        done
    fi
    rm -f "${ck}.json"
    # 顺带报一下 netns 数量，和列表对不上时说明有残留
    echo "  运行中的隧道网络: $(fanout_tunnel_count) 个"
}

# IPv6 防漏：母机有全局 IPv6 时，没走隧道的流量可能从 IPv6 出去暴露真实地址
fanout_ipv6_state() {
    local a d=""
    a=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
    d=$(sysctl -n net.ipv6.conf.default.disable_ipv6 2>/dev/null || echo 0)
    if [ "$a" = "1" ] && [ "$d" = "1" ]; then echo disabled; else echo enabled; fi
}

fanout_toggle_ipv6() {
    local conf="${FANOUT_SYSCTL_DIR}/99-fanout-ipv6.conf"
    echo
    if [ "$(fanout_ipv6_state)" = "disabled" ]; then
        read -rp "  当前已禁用 IPv6，要重新启用吗？[y/N]: " yes
        [[ "${yes,,}" == y ]] || { echo "  已取消"; return 0; }
        rm -f "$conf"
        sysctl -qw net.ipv6.conf.all.disable_ipv6=0 2>/dev/null
        sysctl -qw net.ipv6.conf.default.disable_ipv6=0 2>/dev/null
        sysctl -qw net.ipv6.conf.lo.disable_ipv6=0 2>/dev/null
        green "已重新启用 IPv6"
        return 0
    fi

    echo -e "  ${yellow}母机有全局 IPv6 时，没走隧道的流量可能从 IPv6 出去，暴露真实地址。${re}"
    read -rp "  确认禁用整机 IPv6？[y/N]: " yes
    [[ "${yes,,}" == y ]] || { echo "  已取消"; return 0; }

    mkdir -p "$FANOUT_SYSCTL_DIR"
    cat > "$conf" <<IPV6EOF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
IPV6EOF
    sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null
    sysctl -qw net.ipv6.conf.default.disable_ipv6=1 2>/dev/null
    sysctl -qw net.ipv6.conf.lo.disable_ipv6=1 2>/dev/null
    fanout_svc_restart || { red "重启网页面板失败，IPv6 设置可能未生效"; return 1; }
    green "已禁用 IPv6（重启后依然生效）"
}

# 把 settings.json 的 listen_addr 切成指定值（"" = 所有网卡，127.0.0.1 = 只给 nginx 反代）
fanout_set_listen_addr() {
    local addr="$1" f="$FANOUT_WORK_DIR/settings.json"
    mkdir -p "$FANOUT_WORK_DIR"
    if [ ! -f "$f" ]; then
        printf '{\n  "port": %s,\n  "listen_addr": "%s"\n}\n' "$(fanout_port)" "$addr" > "$f"
        chmod 600 "$f"
        return 0
    fi
    if grep -q '"listen_addr"' "$f"; then
        sed -i -E "s/\"listen_addr\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"listen_addr\": \"${addr}\"/" "$f"
    else
        # 没有这个字段就补一个（port 后面插入，JSON 仍合法）
        sed -i -E "s/\"port\"[[:space:]]*:[[:space:]]*([0-9]+)/\"port\": \1,\n  \"listen_addr\": \"${addr}\"/" "$f"
    fi
}

# ── 面板域名设置：添加 / 更换 / 移除 ──────────────────────
# 证书直接复用本脚本的 check_and_issue_ssl（列出 /root/cert、/etc/nginx/cert 里
# 已有的证书随便选，也能现场申请），Nginx 反代写 fanout-panel.conf。
fanout_set_domain() {
    if ! fanout_installed; then
        red "网页面板还没安装，先开启一次再配域名"
        return 1
    fi
    local old_domain new_domain hp port sub occ
    old_domain=$(fanout_domain)
    [ -n "$old_domain" ] && yellow "当前域名: ${old_domain}"

    # 与 Forgejo / 证书管理同一条路：已有证书直接选，选 1 现场申请
    if ! check_and_issue_ssl "" || [ -z "${domain:-}" ] || [ -z "${cert_file:-}" ] || [ -z "${key_file:-}" ]; then
        _reset_int_trap 2>/dev/null
        red "未选择证书，域名未修改"
        return 1
    fi
    _reset_int_trap 2>/dev/null
    new_domain="$domain"
    # 泛域名证书要再问一个前缀，拼成具体子域名
    if [[ "$new_domain" == \*.* ]]; then
        reading "这是泛域名证书 ${new_domain}，请输入要用的前缀（如 panel）: " sub
        sub=$(echo "$sub" | tr -d '[:space:]')
        [[ "$sub" =~ ^[A-Za-z0-9-]+$ ]] || { red "前缀无效"; return 1; }
        new_domain="${sub}.${new_domain#\*.}"
    fi
    # IPv6 在 nginx / URL 里要带方括号
    [[ "$new_domain" == *:* && "$new_domain" != \[* ]] && new_domain="[${new_domain}]"

    hp=$(fanout_https_port); hp=${hp:-443}
    reading "请输入 HTTPS 端口（回车默认 ${hp}）: " port
    hp=${port:-$hp}
    if ! [[ "$hp" =~ ^[0-9]+$ ]] || [ "$hp" -lt 1 ] || [ "$hp" -gt 65535 ]; then
        red "端口无效"
        return 1
    fi
    # 被 nginx 以外的程序占着（比如 sing-box 的 443 入站）就不能用
    if command -v ss >/dev/null 2>&1; then
        occ=$(ss -tlnpH "sport = :${hp}" 2>/dev/null)
        if [ -n "$occ" ] && ! echo "$occ" | grep -q 'nginx'; then
            red "端口 ${hp} 已被其他程序占用，请换一个端口"
            return 1
        fi
    fi

    if ! command -v nginx >/dev/null 2>&1; then
        yellow "未安装 nginx，正在尝试安装..."
        manage_packages install nginx >/dev/null 2>&1 || true
    fi
    command -v nginx >/dev/null 2>&1 || { red "nginx 安装失败，无法配置域名"; return 1; }

    port=$(fanout_port)
    mkdir -p "$(dirname "$FANOUT_NGX")" /etc/nginx/conf.d/singbox_users
    [ -f "$FANOUT_NGX" ] && cp -f "$FANOUT_NGX" "${FANOUT_NGX}.bak"
    cat > "$FANOUT_NGX" <<FANOUTNGX
# fanout 网页面板反向代理（由 sing-box-08.sh 生成）
server {
    listen ${hp} ssl;
    listen [::]:${hp} ssl;
    http2 on;
    server_name ${new_domain};

    ssl_certificate ${cert_file};
    ssl_certificate_key ${key_file};
    ssl_protocols TLSv1.2 TLSv1.3;

    # 订阅和面板同域同端口时，订阅路径也要在这里生效
    include /etc/nginx/conf.d/singbox_users/*.conf;

    client_max_body_size 128M;
    access_log off;

    location / {
        proxy_pass http://127.0.0.1:${port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$http_connection;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
FANOUTNGX
    nginx_prune_dangling
    # 老版本 nginx 不认 "http2 on;"，改用 listen ... ssl http2
    if ! nginx -t >/dev/null 2>&1; then
        sed -i -E '/^[[:space:]]*http2 on;/d; s/^([[:space:]]*listen [^;]*) ssl;/\1 ssl http2;/' "$FANOUT_NGX"
    fi
    if ! nginx -t >/dev/null 2>&1; then
        red "nginx 配置检测失败，已还原："
        nginx -t 2>&1 | tail -n 3
        if [ -f "${FANOUT_NGX}.bak" ]; then mv -f "${FANOUT_NGX}.bak" "$FANOUT_NGX"; else rm -f "$FANOUT_NGX"; fi
        return 1
    fi
    rm -f "${FANOUT_NGX}.bak"
    fanout_nginx_reload
    allow_port "${hp}/tcp" >/dev/null 2>&1
    cf_port_warn "$new_domain" "$hp"
    type ensure_nginx_autostart >/dev/null 2>&1 && ensure_nginx_autostart >/dev/null 2>&1

    # 只让 nginx 访问后端：外面只能走 HTTPS 域名
    fanout_set_listen_addr "127.0.0.1"
    fanout_svc_restart || { red "重启网页面板失败"; return 1; }
    fanout_wait_ready || { red "切换域名后 15 秒内没就绪，日志："; fanout_show_logs 25; return 1; }
    green "域名已设置：现在只能通过 HTTPS 域名访问（IP:端口 已关闭）"
    fanout_show_addr
}

fanout_remove_domain() {
    if [ ! -f "$FANOUT_NGX" ]; then
        yellow "未配置域名"
        return 0
    fi
    local yn d
    d=$(fanout_domain)
    read -rp "确定移除域名 ${d}，恢复 IP:端口 访问？(y/N): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    rm -f "$FANOUT_NGX"
    if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
        fanout_nginx_reload
    fi
    fanout_set_listen_addr ""
    fanout_svc_restart || { red "重启网页面板失败"; return 1; }
    fanout_wait_ready || { red "恢复后 15 秒内没就绪，日志："; fanout_show_logs 25; return 1; }
    green "已移除面板域名（证书保留在证书管理里），恢复 IP:端口 访问"
    fanout_show_addr
}

fanout_domain_menu() {
    local c d
    while true; do
        d=$(fanout_domain 2>/dev/null)
        echo
        green "=========== 面板域名设置 ==========="
        echo -e "  当前域名：${purple}${d:-未配置}${re}"
        echo "  1. 添加 / 更换域名（选已有证书或现场申请）"
        echo "  2. 移除域名（恢复 IP:端口 访问）"
        echo "  0. 返回"
        read -rp "请选择: " c
        case "$c" in
            1) fanout_set_domain; read -rp "按回车返回..." _ ;;
            2) fanout_remove_domain; read -rp "按回车返回..." _ ;;
            0) return 0 ;;
            '') continue ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}

# 更新失败时恢复备份的旧二进制并拉起旧版（P1-14）；返回拉起后的运行状态
_fanout_rollback_to_backup() {
    if [ -f "$FANOUT_BIN.bak" ]; then
        install -m 755 "$FANOUT_BIN.bak" "$FANOUT_BIN" 2>/dev/null ||
            cp -f "$FANOUT_BIN.bak" "$FANOUT_BIN" 2>/dev/null
        chmod 755 "$FANOUT_BIN" 2>/dev/null || true
    fi
    # 先停掉可能还在跑（或崩溃重启循环里）的新版进程，再拉起旧版
    fanout_svc_stop || true
    sleep 1
    if ! fanout_svc_start; then
        red "旧版本拉起失败"
        return 1
    fi
    sleep 1
    if fanout_running; then
        green "已恢复旧版本 $(fanout_version) 并拉起"
        fanout_agent_restart_if_installed
        return 0
    fi
    red "旧版本拉起后进程未在运行"
    return 1
}

# ── 下载 release 包（面板更新与被控安装共用） ─────────
_fanout_goarch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) red "不支持的架构 ${arch}" >&2; return 1 ;;
    esac
}

# fanout 面板的 Release 用 fanout-v* tag，和 sing-box 的 -xhttp-limiter Release 同在该仓库，
# 所以不能直接查 /releases/latest（会拿到别的项目的 Release）。从列表里筛出
# 非 draft/prerelease、tag_name 以 fanout-v 开头的最新一条，返回完整 tag（如 fanout-v1.7.68）。
_fanout_latest_tag() {
    curl -fsSL --max-time 15 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/hyp3699/sssssssssssiiii/releases?per_page=30" 2>/dev/null |
        python3 -c 'import json, sys
try:
    rels = json.load(sys.stdin)
except Exception:
    rels = []
for r in rels if isinstance(rels, list) else []:
    if not isinstance(r, dict) or r.get("draft") or r.get("prerelease"):
        continue
    t = str(r.get("tag_name") or "")
    if t.startswith("fanout-v"):
        print(t)
        break' 2>/dev/null | head -1
}

# 把 fanout-v1.7.68 规整成 v1.7.68（没有 fanout- 前缀的原样返回），用于显示版本与比较。
_fanout_tag_version() {
    local t="$1"
    echo "${t#fanout-}"
}

# $1=tag（如 fanout-v1.7.68，必填） $2=goarch $3=临时目录；成功后 $3/fanout 可用
_fanout_fetch_pkg() {
    local tag="$1" goarch="$2" tmp="$3" url checksums_url
    if [ -z "$tag" ]; then
        red "缺少 Release tag"
        return 1
    fi
    url="https://github.com/hyp3699/sssssssssssiiii/releases/download/${tag}/fanout-linux-${goarch}.tar.gz"
    checksums_url="https://github.com/hyp3699/sssssssssssiiii/releases/download/${tag}/checksums.txt"
    if ! curl -fsSL --max-time 120 "$url" -o "$tmp/f.tar.gz"; then
        red "下载失败"
        return 1
    fi
    # release 里有 checksums.txt 就校验 sha256，校验失败不安装（P2-3）
    if curl -fsSL --max-time 30 "$checksums_url" -o "$tmp/checksums.txt" 2>/dev/null; then
        local expected actual
        expected=$(awk -v f="fanout-linux-${goarch}.tar.gz" '{ gsub(/^\*/, "", $2); if ($2 == f) print $1 }' "$tmp/checksums.txt")
        if [ -n "$expected" ]; then
            actual=$(sha256sum "$tmp/f.tar.gz" | awk '{print $1}')
            if [ "$expected" != "$actual" ]; then
                red "下载包 sha256 校验失败（期望 ${expected}，实际 ${actual}），已取消安装"
                return 1
            fi
        else
            yellow "checksums.txt 里没有 fanout-linux-${goarch}.tar.gz 的记录，跳过校验"
        fi
    else
        yellow "未下载到 checksums.txt，跳过校验"
    fi
    if ! tar xzf "$tmp/f.tar.gz" -C "$tmp" || [ ! -s "$tmp/fanout" ]; then
        red "解压失败"
        return 1
    fi
    if ! "$tmp/fanout" -version >/dev/null 2>&1; then
        red "下载的程序无法运行，已取消"
        return 1
    fi
    return 0
}

# ── 更新面板 ──────────────────────────────────────────
# 沿用 f 菜单的做法：先问 GitHub API 拿 tag，再按 tag 下载对应架构的包，
# 校验新二进制能跑（-version），停服务替换，数据目录不动，最后清掉旧 f。
fanout_update() {
    if ! fanout_installed; then
        red "网页面板还没安装"
        return 1
    fi
    local goarch tmp tag tagv cur
    goarch=$(_fanout_goarch) || return 1

    cur=$(fanout_version)
    echo -e "\n  当前 ${cur:--}"
    tag=$(_fanout_latest_tag)
    if [ -z "$tag" ]; then
        red "获取最新版本号失败"
        return 1
    fi
    tagv=$(_fanout_tag_version "$tag")
    echo "  最新 ${tagv}"
    # 版本相同直接跳过，不停服、不重装（P2-3）
    if [ "${cur#v}" = "${tagv#v}" ]; then
        green "已是最新版本 ${tagv}，无需更新"
        return 0
    fi
    tmp=$(mktemp -d)
    echo "  正在下载..."
    if ! _fanout_fetch_pkg "$tag" "$goarch" "$tmp"; then
        rm -rf "$tmp"
        return 1
    fi

    # 更新前备份旧二进制，失败可回滚（P1-14）
    if ! cp -f "$FANOUT_BIN" "$FANOUT_BIN.bak"; then
        red "备份旧面板二进制失败，已取消更新"
        rm -rf "$tmp"
        return 1
    fi
    # 在面板自己的网页终端里：停服务会把这个 shell 一起杀掉、面板就停在半路。
    # 改为在跑着的时候原子替换二进制，迁完端口再 3 秒后重启面板（和被控）
    if fanout_in_term "$FANOUT_UNIT" && fanout_running; then
        _fanout_update_in_term "$tmp"
        return
    fi
    # 停旧进程并确认已退出，再覆盖二进制（P1-14）
    fanout_svc_stop || yellow "停止旧面板服务时报错，下面确认进程是否已退出"
    local _i
    for _i in $(seq 1 10); do
        fanout_running || break
        sleep 1
    done
    if fanout_running; then
        if fanout_is_systemd; then
            systemctl kill "$FANOUT_UNIT" >/dev/null 2>&1
            sleep 2
        fi
    fi
    if fanout_running; then
        red "旧面板进程仍在运行，取消更新（未覆盖二进制）"
        rm -rf "$tmp"
        return 1
    fi
    if ! install -m 755 "$tmp/fanout" "$FANOUT_BIN"; then
        red "安装新二进制失败，正在恢复旧版本..."
        _fanout_rollback_to_backup || red "旧版本恢复失败，请手动从 ${FANOUT_BIN}.bak 恢复"
        rm -rf "$tmp"
        return 1
    fi
    # 老版本把端口写在 unit 的 -web 里，更新时搬进 settings.json 再摘掉
    local unit unit_port
    unit=$(fanout_unit_file)
    unit_port=$(grep -oE '\-web [0-9]+' "$unit" 2>/dev/null | grep -oE '[0-9]+' | head -1)
    if [ -n "$unit_port" ]; then
        # settings.json 已存在但无 port 字段也要写入（P1-15）
        if ! fanout_set_settings_port "$unit_port"; then
            red "端口 ${unit_port} 写入 settings.json 失败，正在恢复旧版本..."
            _fanout_rollback_to_backup || red "旧版本恢复失败，请手动从 ${FANOUT_BIN}.bak 恢复"
            rm -rf "$tmp"
            return 1
        fi
        if ! sed -i "s/-web ${unit_port} //" "$unit" 2>/dev/null; then
            red "从服务文件移除 -web ${unit_port} 失败，正在恢复旧版本..."
            _fanout_rollback_to_backup || red "旧版本恢复失败，请手动从 ${FANOUT_BIN}.bak 恢复"
            rm -rf "$tmp"
            return 1
        fi
        fanout_svc_daemon_reload
        echo "  已把端口 ${unit_port} 迁移到 settings.json"
    fi
    rm -f "$FANOUT_OLD_MENU"
    if ! fanout_svc_start; then
        red "启动新版面板失败，正在恢复旧版本..."
        _fanout_rollback_to_backup || red "旧版本恢复失败，请手动从 ${FANOUT_BIN}.bak 恢复"
        rm -rf "$tmp"
        return 1
    fi
    rm -rf "$tmp"
    if ! fanout_wait_ready; then
        # 访问路径为空时，运行中+端口通+有口令即算就绪（与 fanout_enable 的豁免一致，P2-4）
        local _pw _bp
        _pw=$(fanout_password)
        _bp=$(fanout_basepath)
        if fanout_running && fanout_port_listening && [ -n "$_pw" ] && [ -z "$_bp" ]; then
            yellow "访问路径为空（已被去掉前缀），按无前缀访问"
        else
            red "更新后 15 秒内没就绪，日志："
            fanout_show_logs 25
            red "新版本未就绪，正在恢复旧版本..."
            _fanout_rollback_to_backup || red "旧版本恢复失败，请手动从 ${FANOUT_BIN}.bak 恢复"
            return 1
        fi
    fi
    green "已更新到 $(fanout_version)"
    fanout_agent_restart_if_installed
    fanout_show_addr
}

_fanout_update_in_term() {
    local tmp="$1" unit unit_port c r
    if ! install -m 755 "$tmp/fanout" "$FANOUT_BIN.new" || ! mv -f "$FANOUT_BIN.new" "$FANOUT_BIN"; then
        rm -f "$FANOUT_BIN.new"
        rm -rf "$tmp"
        red "安装新二进制失败，未改动"
        return 1
    fi
    rm -rf "$tmp"
    unit=$(fanout_unit_file)
    unit_port=$(grep -oE '\-web [0-9]+' "$unit" 2>/dev/null | grep -oE '[0-9]+' | head -1)
    if [ -n "$unit_port" ]; then
        if fanout_set_settings_port "$unit_port" && sed -i "s/-web ${unit_port} //" "$unit" 2>/dev/null; then
            fanout_svc_daemon_reload
            echo "  已把端口 ${unit_port} 迁移到 settings.json"
        else
            red "端口迁移失败，正在恢复旧版本..."
            install -m 755 "$FANOUT_BIN.bak" "$FANOUT_BIN.new" && mv -f "$FANOUT_BIN.new" "$FANOUT_BIN"
            return 1
        fi
    fi
    rm -f "$FANOUT_OLD_MENU"
    green "已更新到 $(fanout_version)"
    # 被控菜单里顺带更新：等菜单这一项跑完再重启面板
    if [ -n "${FANOUT_AGENT_SKIP_RESTART:-}" ]; then
        FANOUT_PANEL_PENDING=1
        return 0
    fi
    c="systemctl restart $FANOUT_UNIT"
    r="rc-service $FANOUT_UNIT restart"
    if fanout_agent_installed && fanout_agent_running; then
        c="$c; systemctl try-restart $FANOUT_AGENT_UNIT"
        r="$r; rc-service $FANOUT_AGENT_UNIT restart"
    fi
    if ! fanout_defer_cmd "$c" "$r"; then
        red "安排重启失败，手动重启 ${FANOUT_UNIT}"
        return 1
    fi
    FANOUT_SVC_DEFERRED=1
    yellow "3 秒后重启面板，终端会断开后自动重连"
}

# ── 彻底卸载：程序、数据、Go 全删 ──────────────────────
fanout_clean_netns() {
    local ns l
    for ns in $(ip netns list 2>/dev/null | cut -d' ' -f1 | grep '^fo'); do
        ip netns del "$ns" 2>/dev/null
    done
    for l in $(ip -o link show 2>/dev/null | cut -d: -f2 | cut -d@ -f1 | tr -d ' ' | grep '^fov'); do
        ip link del "$l" 2>/dev/null
    done
    rm -f "${FANOUT_SYSCTL_DIR}"/99-fanout*.conf
}

fanout_clean_singbox_conf() {
    local removed=0 f sb="${FANOUT_SINGBOX_DIR}/sing-box"
    for f in "${FANOUT_SINGBOX_CONF}/fanout-outbounds.json" "${FANOUT_SINGBOX_CONF}/fanout-route.json"; do
        [ -f "$f" ] && { rm -f "$f"; removed=1; }
    done
    [ "$removed" = 1 ] || return 0
    [ -x "$sb" ] || return 0
    if "$sb" check -C "$FANOUT_SINGBOX_CONF" >/dev/null 2>&1; then
        if fanout_is_systemd && systemctl is-active --quiet sing-box 2>/dev/null; then
            svc_reload_singbox >/dev/null 2>&1
        elif command -v rc-service >/dev/null 2>&1 && rc-service sing-box status >/dev/null 2>&1; then
            rc-service sing-box reload >/dev/null 2>&1
        fi
    else
        yellow "  sing-box check 未通过，跳过重载（下次启动会重新读配置）"
    fi
}

fanout_clean_nginx() {
    [ -f "$FANOUT_NGX" ] || return 0
    rm -f "$FANOUT_NGX"
    command -v nginx >/dev/null 2>&1 || return 0
    nginx -t >/dev/null 2>&1 || return 0
    # 卸载只重载已经在跑的 nginx，不要顺手把用户没开的 nginx 拉起来
    if fanout_is_systemd; then
        systemctl is-active --quiet nginx 2>/dev/null && systemctl reload nginx >/dev/null 2>&1
    elif command -v rc-service >/dev/null 2>&1 && rc-service nginx status >/dev/null 2>&1; then
        rc-service nginx reload >/dev/null 2>&1
    fi
    return 0
}

# 删掉安装时弄进来的 Go：目录、缓存、shell 配置行，以及包管理器装的 golang
fanout_clean_go() {
    local f p
    for p in "$FANOUT_GO_DIR" "$FANOUT_GOPATH" "$FANOUT_ROOT_GOPATH" "$FANOUT_GO_CACHE" "$FANOUT_GO_CONFIG"; do
        [ -n "$p" ] && rm -rf "$p"
    done

    # shell 配置里指到 /usr/local/go/bin 或设了 GOPATH 的行一起清掉
    for f in $FANOUT_PROFILE_FILES; do
        [ -f "$f" ] || continue
        sed -i -E '/\/usr\/local\/go\/bin/d; /^[[:space:]]*(export[[:space:]]+)?GOPATH=/d' "$f" 2>/dev/null || true
    done

    if command -v dpkg >/dev/null 2>&1; then
        for p in golang-go golang; do
            if dpkg -s "$p" >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive apt-get purge -y "$p" >/dev/null 2>&1 || true
            fi
        done
    elif command -v rpm >/dev/null 2>&1; then
        if rpm -q golang >/dev/null 2>&1; then
            dnf remove -y golang >/dev/null 2>&1 || yum remove -y golang >/dev/null 2>&1 || true
        fi
    elif command -v apk >/dev/null 2>&1; then
        apk info -e go >/dev/null 2>&1 && apk del go >/dev/null 2>&1
        apk info -e go-tools >/dev/null 2>&1 && apk del go-tools >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Q go >/dev/null 2>&1 && pacman -Rns --noconfirm go >/dev/null 2>&1
    fi
    hash -r 2>/dev/null || true
}

fanout_uninstall() {
    if ! fanout_installed; then
        yellow "网页面板还没安装。"
        return 0
    fi
    local yn unit
    unit=$(fanout_unit_file)
    echo
    red "================ 彻底卸载网页面板 ================"
    echo "  将执行（全部不可恢复）："
    echo "   1) 停止并禁用 ${FANOUT_UNIT}"
    echo "   2) 清理残留隧道网络 fo* / fov*，删 ${FANOUT_SYSCTL_DIR}/99-fanout*.conf"
    echo "   3) 删 ${FANOUT_SINGBOX_CONF}/fanout-outbounds.json、fanout-route.json 并重载 sing-box"
    echo "   4) 删 ${FANOUT_NGX} 并重载 nginx（/root/cert 证书与其他站点保留）"
    echo "   5) 删 ${unit}、${FANOUT_BIN}、${FANOUT_OLD_MENU}"
    echo "   6) 删数据目录 ${FANOUT_WORK_DIR}（口令、路径、配置、规则状态全清）"
    echo "   7) 删安装的 Go：${FANOUT_GO_DIR}、${FANOUT_GOPATH}、go 缓存、shell 配置里的 go 行、包管理器 golang"
    echo
    read -rp "确认全部删除？输入 yes 继续: " yn
    [ "$yn" = "yes" ] || { yellow "已取消"; return 0; }

    echo
    yellow "[1/7] 停止并禁用服务..."
    fanout_svc_stop
    sleep 1
    if fanout_running; then
        systemctl kill "$FANOUT_UNIT" >/dev/null 2>&1
        sleep 1
    fi

    yellow "[2/7] 清理隧道网络..."
    fanout_clean_netns

    yellow "[3/7] 清理 sing-box 里的 fanout 配置..."
    fanout_clean_singbox_conf

    yellow "[4/7] 清理 nginx 反代配置..."
    fanout_clean_nginx

    yellow "[5/7] 删除服务与程序..."
    rm -f "$unit" "$FANOUT_OLD_MENU"
    fanout_agent_installed || rm -f "$FANOUT_BIN"
    rm -f "${FANOUT_UNIT_DIR}/${FANOUT_UNIT}.service" "${FANOUT_INITD_DIR}/${FANOUT_UNIT}"
    fanout_svc_daemon_reload

    yellow "[6/7] 删除全部数据 ${FANOUT_WORK_DIR}..."
    fanout_rm_workdir

    yellow "[7/7] 删除安装的 Go..."
    fanout_clean_go

    echo
    green "网页面板已彻底卸载（程序、数据、Go 都已清理）。"
    green "sing-box 与 nginx 本身、证书目录都保留。"
}

# ══════════════════ 被控模式（fanout agent） ══════════════════
FANOUT_AGENT_UNIT="${FANOUT_AGENT_UNIT:-fanout-agent}"
FANOUT_AGENT_PORT_FILE="${FANOUT_AGENT_PORT_FILE:-/etc/fanout-agent.port}"
FANOUT_AGENT_LOG_FILE="${FANOUT_AGENT_LOG_FILE:-/var/log/${FANOUT_AGENT_UNIT}.log}"

fanout_agent_unit_file() {
    if fanout_is_systemd; then
        echo "${FANOUT_UNIT_DIR}/${FANOUT_AGENT_UNIT}.service"
    else
        echo "${FANOUT_INITD_DIR}/${FANOUT_AGENT_UNIT}"
    fi
}

fanout_rm_workdir() {
    if fanout_agent_installed && [ -d "$FANOUT_WORK_DIR/agent" ]; then
        find "$FANOUT_WORK_DIR" -mindepth 1 -maxdepth 1 ! -name agent -exec rm -rf {} +
    else
        rm -rf "$FANOUT_WORK_DIR"
    fi
}

fanout_agent_installed() {
    [ -f "$(fanout_agent_unit_file)" ]
}

fanout_agent_running() {
    if fanout_is_systemd; then
        systemctl is-active --quiet "$FANOUT_AGENT_UNIT" 2>/dev/null
    else
        rc-service "$FANOUT_AGENT_UNIT" status >/dev/null 2>&1
    fi
}

# $1 = start | stop | restart
fanout_agent_svc() {
    local out rc=0
    if fanout_is_systemd; then
        case "$1" in
            start)   out=$(systemctl enable --now "$FANOUT_AGENT_UNIT" 2>&1) || rc=$? ;;
            stop)    out=$(systemctl disable --now "$FANOUT_AGENT_UNIT" 2>&1) || rc=$? ;;
            restart)
                if fanout_in_term "$FANOUT_AGENT_UNIT" && fanout_agent_running &&
                    fanout_defer_cmd "systemctl restart $FANOUT_AGENT_UNIT" ""; then
                    yellow "3 秒后重启被控，终端会断开后自动重连"
                    return 0
                fi
                out=$(systemctl restart "$FANOUT_AGENT_UNIT" 2>&1) || rc=$? ;;
        esac
    elif command -v rc-service >/dev/null 2>&1; then
        case "$1" in
            start)
                rc-update add "$FANOUT_AGENT_UNIT" default >/dev/null 2>&1
                out=$(rc-service "$FANOUT_AGENT_UNIT" start 2>&1) || rc=$? ;;
            stop)
                out=$(rc-service "$FANOUT_AGENT_UNIT" stop 2>&1) || rc=$?
                rc-update del "$FANOUT_AGENT_UNIT" default >/dev/null 2>&1 ;;
            restart)
                if fanout_in_term "$FANOUT_AGENT_UNIT" && fanout_agent_running &&
                    fanout_defer_cmd "" "rc-service $FANOUT_AGENT_UNIT restart"; then
                    yellow "3 秒后重启被控，终端会断开后自动重连"
                    return 0
                fi
                out=$(rc-service "$FANOUT_AGENT_UNIT" restart 2>&1) || rc=$? ;;
        esac
    else
        red "没有 systemd / OpenRC"
        return 1
    fi
    [ "$rc" -ne 0 ] && red "${out}"
    return "$rc"
}

fanout_agent_logs() {
    if fanout_is_systemd; then
        journalctl -u "$FANOUT_AGENT_UNIT" -n "${1:-20}" --no-pager 2>/dev/null
    else
        tail -n "${1:-20}" "$FANOUT_AGENT_LOG_FILE" 2>/dev/null
    fi
}

fanout_agent_status_raw() {
    [ -x "$FANOUT_BIN" ] && "$FANOUT_BIN" agent status 2>/dev/null
}

fanout_agent_port() {
    local p=""
    if [ -x "$FANOUT_BIN" ]; then
        p=$(fanout_agent_status_raw | grep -ioE '(端口|port)[^0-9]{0,8}[0-9]{1,5}' | grep -oE '[0-9]+$' | head -1)
        [ -z "$p" ] && p=$("$FANOUT_BIN" agent info 2>/dev/null | grep -oE '@[^#[:space:]]+:[0-9]+' | grep -oE '[0-9]+$' | head -1)
    fi
    [ -z "$p" ] && p=$(tr -dc '0-9' < "$FANOUT_AGENT_PORT_FILE" 2>/dev/null)
    echo "$p"
}

fanout_agent_paired() {
    local s
    s=$(fanout_agent_status_raw)
    case "$s" in
        *未配对*) return 1 ;;
        *已配对*) return 0 ;;
    esac
    [ -x "$FANOUT_BIN" ] && "$FANOUT_BIN" agent info 2>/dev/null | grep -q '已配对'
}

fanout_agent_terminal_text() {
    local l
    l=$(fanout_agent_status_raw | grep -iE '终端|terminal' | head -1)
    if printf '%s' "$l" | grep -qiE '\boff\b|关|禁用|false|disabled'; then
        echo "关"
    elif printf '%s' "$l" | grep -qiE '\bon\b|开|启用|true|enabled'; then
        echo "开"
    else
        echo "-"
    fi
}

fanout_agent_status_line() {
    if ! fanout_agent_installed; then
        echo "状态：未安装"
        return
    fi
    local st pr rv
    fanout_agent_running && st="运行中" || st="未运行"
    fanout_agent_paired && pr="已配对" || pr="未配对"
    rv=$(fanout_agent_status_raw | grep -E '^反向' | head -1 | awk '{print $2}')
    echo "状态：${st}    端口：$(fanout_agent_port)    ${pr}${rv:+    反向：${rv}}"
}

fanout_agent_rand_port() {
    local p ssh
    ssh=" $(get_ssh_ports 2>/dev/null) "
    while true; do
        p=$(shuf -i 20000-60000 -n 1)
        case "$ssh" in *" $p "*) continue ;; esac
        port_is_used "$p" tcp && continue
        echo "$p"
        return
    done
}

# $1 = 默认端口  $2 = 当前端口（可空）；结果写 FANOUT_AGENT_NEWPORT
fanout_agent_ask_port() {
    local def="$1" cur="$2" p
    while true; do
        read -rp "端口 [${def}]: " p
        p=${p:-$def}
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
            red "端口无效"
            continue
        fi
        if [ "$p" != "$cur" ] && port_is_used "$p" tcp; then
            red "端口 ${p} 已被占用"
            continue
        fi
        FANOUT_AGENT_NEWPORT="$p"
        return 0
    done
}

fanout_agent_fw_allow() {
    [ -n "$1" ] || return 0
    allow_port "$1/tcp" >/dev/null 2>&1 || yellow "放行端口 $1 失败"
}

fanout_agent_fw_remove() {
    local p="$1"
    [ -n "$p" ] && [ "$p" != "443" ] || return 0
    case " $(get_ssh_ports 2>/dev/null) " in *" $p "*) return 0 ;; esac
    command_exists nft || return 0
    purge_port_rules "$p" >/dev/null 2>&1 || true
    save_nft_rules 2>/dev/null || true
}

fanout_agent_write_unit() {
    local f
    f=$(fanout_agent_unit_file)
    mkdir -p "$(dirname "$f")"
    if fanout_is_systemd; then
        cat > "$f" <<UNITEOF
[Unit]
Description=fanout agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${FANOUT_BIN} agent run
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNITEOF
        systemctl daemon-reload >/dev/null 2>&1
    else
        cat > "$f" <<INITEOF
#!/sbin/openrc-run
name="${FANOUT_AGENT_UNIT}"
command="${FANOUT_BIN}"
command_args="agent run"
command_background=true
pidfile="/run/${FANOUT_AGENT_UNIT}.pid"
output_log="${FANOUT_AGENT_LOG_FILE}"
error_log="${FANOUT_AGENT_LOG_FILE}"
respawn_delay=3
respawn_max=0
supervisor=supervise-daemon
depend() { need net; after firewall; }
INITEOF
        chmod +x "$f"
    fi
}

# 面板更新/重装换了二进制后，在跑的被控进程一起重启
fanout_agent_restart_if_installed() {
    # 被控菜单里装 / 更新：最后统一重启，这里不提前重启
    [ -n "${FANOUT_AGENT_SKIP_RESTART:-}" ] && return 0
    fanout_agent_installed && fanout_agent_running || return 0
    if fanout_in_term "$FANOUT_AGENT_UNIT"; then
        fanout_agent_svc restart
        return 0
    fi
    fanout_agent_svc restart >/dev/null && green "被控服务已重启"
}

# 二进制拉到最新：面板装着就走面板更新，否则只装二进制
fanout_agent_ensure_bin() {
    local goarch tag tagv cur tmp
    goarch=$(_fanout_goarch) || return 1
    tag=$(_fanout_latest_tag)
    if [ -z "$tag" ]; then
        if [ -x "$FANOUT_BIN" ]; then
            cur=$(fanout_version)
            yellow "获取最新版本号失败，沿用 ${cur}"
            return 0
        fi
        red "获取最新版本号失败"
        return 1
    fi
    tagv=$(_fanout_tag_version "$tag")
    if [ -x "$FANOUT_BIN" ]; then
        cur=$(fanout_version)
        if [ "${cur#v}" = "${tagv#v}" ]; then
            green "已是最新 ${tagv}"
            return 0
        fi
        if [ -f "$(fanout_unit_file)" ]; then
            FANOUT_AGENT_SKIP_RESTART=1 fanout_update
            return
        fi
    fi
    tmp=$(mktemp -d) || return 1
    echo "  正在下载 ${tagv}..."
    if ! _fanout_fetch_pkg "$tag" "$goarch" "$tmp"; then
        rm -rf "$tmp"
        return 1
    fi
    mkdir -p "$(dirname "$FANOUT_BIN")"
    if ! install -m 755 "$tmp/fanout" "$FANOUT_BIN"; then
        red "安装 ${FANOUT_BIN} 失败"
        rm -rf "$tmp"
        return 1
    fi
    rm -rf "$tmp"
    hash -r 2>/dev/null || true
    green "fanout $(fanout_version)"
}

# 被控菜单一项跑完后补上推迟的面板重启（面板网页终端里更新了二进制）
fanout_panel_pending_flush() {
    [ -n "${FANOUT_PANEL_PENDING:-}" ] || return 0
    FANOUT_PANEL_PENDING=
    if fanout_defer_cmd "systemctl restart $FANOUT_UNIT" "rc-service $FANOUT_UNIT restart"; then
        FANOUT_SVC_DEFERRED=1
        yellow "3 秒后重启面板，终端会断开后自动重连"
    else
        red "安排重启失败，手动重启 ${FANOUT_UNIT}"
    fi
}

fanout_agent_show_info() {
    if ! fanout_agent_installed; then
        yellow "被控模式未安装"
        return 1
    fi
    local s
    s=$("$FANOUT_BIN" agent info 2>&1)
    echo
    printf '  \033[1m%s\033[0m\n' "$s"
    echo
}

fanout_agent_wait_running() {
    local i
    for i in 1 2 3; do
        sleep 1
        fanout_agent_running && return 0
    done
    red "被控服务未运行，日志："
    fanout_agent_logs 20
    return 1
}

fanout_agent_install() {
    local cur="" port out
    fanout_agent_ensure_bin || return 1
    fanout_agent_installed && cur=$(fanout_agent_port)
    fanout_agent_ask_port "${cur:-$(fanout_agent_rand_port)}" "$cur"
    port="$FANOUT_AGENT_NEWPORT"
    if ! out=$("$FANOUT_BIN" agent init --port "$port" 2>&1); then
        red "初始化失败：${out}"
        if [ ! -f "$(fanout_unit_file)" ] && ! fanout_agent_installed; then
            rm -f "$FANOUT_BIN"
        fi
        return 1
    fi
    if [ "$(fanout_agent_port)" != "$port" ]; then
        if ! out=$(FANOUT_AGENT_NORESTART=1 "$FANOUT_BIN" agent set-port "$port" 2>&1); then
            red "设置端口失败：${out}"
            return 1
        fi
    fi
    echo "$port" > "$FANOUT_AGENT_PORT_FILE" 2>/dev/null
    fanout_agent_fw_allow "$port"
    [ -n "$cur" ] && [ "$cur" != "$port" ] && fanout_agent_fw_remove "$cur"
    fanout_agent_write_unit
    if fanout_agent_running; then
        fanout_agent_svc restart || return 1
    else
        fanout_agent_svc start || return 1
    fi
    fanout_agent_wait_running || return 1
    green "被控模式已开启"
    fanout_agent_show_info
}

fanout_agent_change_port() {
    fanout_agent_installed || { yellow "被控模式未安装"; return 1; }
    local old port out
    old=$(fanout_agent_port)
    echo "  当前端口：${old:--}"
    fanout_agent_ask_port "$(fanout_agent_rand_port)" "$old"
    port="$FANOUT_AGENT_NEWPORT"
    [ "$port" = "$old" ] && { yellow "端口未变"; return 0; }
    if ! out=$(FANOUT_AGENT_NORESTART=1 "$FANOUT_BIN" agent set-port "$port" 2>&1); then
        red "修改失败：${out}"
        return 1
    fi
    echo "$port" > "$FANOUT_AGENT_PORT_FILE" 2>/dev/null
    fanout_agent_fw_allow "$port"
    fanout_agent_fw_remove "$old"
    if fanout_agent_running; then
        fanout_agent_svc restart || return 1
        fanout_agent_wait_running || return 1
    fi
    green "端口已改为 ${port}"
    fanout_agent_show_info
}

fanout_agent_reset() {
    fanout_agent_installed || { yellow "被控模式未安装"; return 1; }
    local yn out
    read -rp "确定重置配对？(y/N): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    if ! out=$("$FANOUT_BIN" agent reset 2>&1); then
        red "重置失败：${out}"
        return 1
    fi
    if fanout_agent_running; then
        fanout_agent_svc restart || return 1
    else
        fanout_agent_svc start || return 1
    fi
    fanout_agent_wait_running || return 1
    green "已重置"
    fanout_agent_show_info
}

fanout_agent_toggle_terminal() {
    fanout_agent_installed || { yellow "被控模式未安装"; return 1; }
    local cur to yn out
    cur=$(fanout_agent_terminal_text)
    [ "$cur" = "开" ] && to=off || to=on
    echo "  网页终端：${cur}"
    read -rp "$( [ "$to" = on ] && echo "开启" || echo "关闭" )？(y/N): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    if ! out=$("$FANOUT_BIN" agent terminal "$to" 2>&1); then
        red "设置失败：${out}"
        return 1
    fi
    if fanout_agent_running; then
        fanout_agent_svc restart || return 1
        fanout_agent_wait_running || return 1
    fi
    green "网页终端：$(fanout_agent_terminal_text)"
}

# 反向连接：粘贴主面板「添加 VPS → 反向」生成的整条命令（或其中的加入串）
fanout_agent_join() {
    local s j out port
    read -rp "粘贴命令: " s
    j=$(printf '%s' "$s" | grep -oE 'fanout-join:[A-Za-z0-9_-]+' | head -1)
    [ -n "$j" ] || { red "没有加入串"; return 1; }
    fanout_agent_ensure_bin || return 1
    if ! fanout_agent_installed; then
        port=$(fanout_agent_rand_port)
        if ! out=$("$FANOUT_BIN" agent init --port "$port" 2>&1); then
            red "初始化失败：${out}"
            return 1
        fi
        echo "$port" > "$FANOUT_AGENT_PORT_FILE" 2>/dev/null
        fanout_agent_write_unit
    fi
    if ! fanout_agent_running; then
        fanout_agent_svc start || return 1
        fanout_agent_wait_running || return 1
    fi
    if ! out=$("$FANOUT_BIN" agent join "$j" 2>&1); then
        red "加入失败：${out}"
        return 1
    fi
    case "$out" in
        *已连接*) green "$out" ;;
        *) yellow "$out" ;;
    esac
}

fanout_agent_toggle_run() {
    fanout_agent_installed || { yellow "被控模式未安装"; return 1; }
    if fanout_agent_running; then
        fanout_agent_svc stop || return 1
        sleep 1
        fanout_agent_running && { red "停止失败"; return 1; }
        green "已停止"
    else
        fanout_agent_svc start || return 1
        fanout_agent_wait_running || return 1
        green "已启动"
    fi
}

fanout_agent_uninstall() {
    fanout_agent_installed || { yellow "被控模式未安装"; return 0; }
    local yn port
    read -rp "确定卸载被控？(y/N): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    port=$(fanout_agent_port)
    fanout_agent_svc stop >/dev/null 2>&1
    rm -f "$(fanout_agent_unit_file)" "${FANOUT_UNIT_DIR}/${FANOUT_AGENT_UNIT}.service" "${FANOUT_INITD_DIR}/${FANOUT_AGENT_UNIT}"
    fanout_svc_daemon_reload
    fanout_agent_fw_remove "$port"
    rm -f "$FANOUT_AGENT_PORT_FILE"
    if [ ! -f "$(fanout_unit_file)" ]; then
        rm -f "$FANOUT_BIN" "$FANOUT_BIN.bak"
    fi
    green "被控已卸载"
}

fanout_agent_menu() {
    local choice
    while true; do
        clear
        green "================ 被控模式 ================"
        echo
        echo -e "  $(fanout_agent_status_line)"
        echo
        green   "1. 安装/更新并开启"
        skyblue "2. 查看连接串"
        skyblue "3. 修改端口"
        skyblue "4. 重置配对"
        skyblue "5. 网页终端 开/关"
        skyblue "6. 反向连接（粘贴命令）"
        skyblue "7. 停止/启动"
        red     "8. 卸载被控"
        echo
        green "0. 返回"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            1) fanout_agent_install; fanout_panel_pending_flush; read -rp "按回车返回..." _ ;;
            2) fanout_agent_show_info; read -rp "按回车返回..." _ ;;
            3) fanout_agent_change_port; read -rp "按回车返回..." _ ;;
            4) fanout_agent_reset; read -rp "按回车返回..." _ ;;
            5) fanout_agent_toggle_terminal; read -rp "按回车返回..." _ ;;
            6) fanout_agent_join; fanout_panel_pending_flush; read -rp "按回车返回..." _ ;;
            7) fanout_agent_toggle_run; read -rp "按回车返回..." _ ;;
            8) fanout_agent_uninstall; read -rp "按回车返回..." _ ;;
            0) return ;;
            '') continue ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}

# 网页面板菜单：原来 f 快捷命令的全部功能都在这里
fanout_menu() {
    local choice
    while true; do
        clear
        green "================ 网页面板（fanout） ================"
        echo
        echo -e "  状态：$(fanout_status_text)    版本：$(fanout_version)"
        echo -e "  开机自启：$(fanout_autostart_text)"
        if fanout_installed; then
            echo -e "  端口：$(fanout_port)    运行隧道：$(fanout_tunnel_count) 条"
        fi
        echo
        green   "1. 一键开启（没装会自动安装）"
        red     "2. 一键关闭（数据保留）"
        skyblue "3. 查看访问地址和账号密码"
        skyblue "4. 修改监听端口"
        skyblue "5. 修改/重置访问路径"
        skyblue "6. 修改/重置访问口令"
        skyblue "7. 开机自启开关"
        skyblue "8. 隧道列表"
        skyblue "9. 重启面板"
        skyblue "10. 查看近期日志"
        skyblue "11. 更新面板到最新版"
        skyblue "12. IPv6 防漏开关"
        purple  "13. 域名设置（添加/更换/移除）"
        purple  "14. 被控模式"
        red     "15. 彻底卸载面板（含数据与 Go）"
        echo
        green "0. 返回主菜单"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            1) fanout_enable; read -rp "按回车返回..." _ ;;
            2) fanout_disable; read -rp "按回车返回..." _ ;;
            3) fanout_show_addr; read -rp "按回车返回..." _ ;;
            4) fanout_change_port; read -rp "按回车返回..." _ ;;
            5) fanout_change_basepath; read -rp "按回车返回..." _ ;;
            6) fanout_change_password; read -rp "按回车返回..." _ ;;
            7) fanout_toggle_autostart; read -rp "按回车返回..." _ ;;
            8) fanout_list_tunnels; read -rp "按回车返回..." _ ;;
            9)
                if fanout_installed; then
                    if ! fanout_svc_restart; then
                        red "重启面板失败"
                    elif fanout_wait_ready; then
                        green "已重启"
                        fanout_show_addr
                    else
                        red "重启后 15 秒内没就绪，日志："
                        fanout_show_logs 25
                    fi
                else
                    red "还没安装"
                fi
                read -rp "按回车返回..." _ ;;
            10) fanout_show_logs 40; read -rp "按回车返回..." _ ;;
            11) fanout_update; read -rp "按回车返回..." _ ;;
            12) fanout_toggle_ipv6; read -rp "按回车返回..." _ ;;
            13) fanout_domain_menu ;;
            14) fanout_agent_menu ;;
            15) fanout_uninstall; read -rp "按回车返回..." _ ;;
            0) return ;;
            '') continue ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}

# 选择目标出站时的通用函数 (自动测速 5 秒超时 + 实时显示延迟)
select_outbound_target() {
    echo ""
    green "正在检测已添加出站的连通性及延迟，请稍候 (最长5秒)..."
    local out_tags=("wireguard-out")
    local display_lines=()
    display_lines+=("  ${green}1.${re} ${skyblue}wireguard-out${re} (脚本 WARP 出站)")
    local custom_tags=()
    mapfile -t custom_tags < <(jq -r '.outbounds[]? | select(.tag != "direct" and .tag != "wireguard-out") | .tag' "$outbound_file" 2>/dev/null)
    local tmp_dir=$(mktemp -d)
    local i=2
    for tag in "${custom_tags[@]}"; do
        (
            local proxy_json=$(jq -r --arg t "$tag" '.outbounds[] | select(.tag == $t)' "$outbound_file" 2>/dev/null)
            local type=$(echo "$proxy_json" | jq -r '.type // ""')
            local server=$(echo "$proxy_json" | jq -r '.server // ""')
            local port=$(echo "$proxy_json" | jq -r '.server_port // ""')
            local user=$(echo "$proxy_json" | jq -r '.username // ""')
            local pass=$(echo "$proxy_json" | jq -r '.password // ""')
            
            local status_str=""
            if [[ "$type" == "socks" || "$type" == "http" ]] && [[ -n "$server" && -n "$port" ]]; then
                local scheme="socks5h"
                [ "$type" == "http" ] && scheme="http"
                local proxy_url="${scheme}://${server}:${port}"
                local proxy_user_arg=()
                [ -n "$user" ] && [ -n "$pass" ] && proxy_user_arg=(--proxy-user "${user}:${pass}")

                local curl_out=$(curl -m 5 -s -o /dev/null -w "%{http_code}|%{time_total}" -x "$proxy_url" "${proxy_user_arg[@]}" "https://www.gstatic.com/generate_204" 2>/dev/null)
                local http_code=$(echo "$curl_out" | cut -d'|' -f1)
                local time_total=$(echo "$curl_out" | cut -d'|' -f2)
                
                if [ "$http_code" == "204" ] || [ "$http_code" == "200" ]; then
                    local ms_delay=$(awk -v t="$time_total" 'BEGIN{printf "%.0f", t * 1000}')
                    status_str="${green}[延迟: ${ms_delay} ms]${re}"
                else
                    status_str="${red}[连接超时/不通]${re}"
                fi
            else
                status_str="${yellow}[${type}]${re}"
            fi
            echo "$status_str" > "$tmp_dir/$i.res"
        ) &
        ((i++))
    done
    wait
    i=2
    for tag in "${custom_tags[@]}"; do
        local status_str=""
        if [ -f "$tmp_dir/$i.res" ]; then
            status_str=$(cat "$tmp_dir/$i.res")
        fi
        
        display_lines+=("  ${green}${i}.${re} ${skyblue}${tag}${re} ${status_str}")
        out_tags+=("$tag")
        ((i++))
    done
    rm -rf "$tmp_dir"
    display_lines+=("  ${green}${i}.${re} ${skyblue}direct${re} (服务器 IP 直连)")
    out_tags+=("direct")
    ((i++))
    display_lines+=("  ${green}${i}.${re} ${red}reject${re} (🚫UDP流量从VPS到网站强制使用TCP )")
    out_tags+=("reject")
    echo ""
    green "请选择分流流量要走的出站线路或动作:"
    for line in "${display_lines[@]}"; do
        echo -e "$line"
    done
    echo ""    
    reading "请输入编号: " out_choice    
    if [[ ! "$out_choice" =~ ^[0-9]+$ ]] || [ "$out_choice" -lt 1 ] || [ "$out_choice" -gt "${#out_tags[@]}" ]; then
        red "无效选择"
        return 1
    fi    
    selected_out="${out_tags[$((out_choice-1))]}"
    return 0
}

# 选择规则生效的用户（按入站里的用户名 name 匹配，规则字段 auth_user）
select_inbound_target() {
    echo ""
    green "第一步：请选择该规则要生效的用户（按用户名 name 匹配）"
    local idx=1
    in_tags=()
    local name tags speed_txt
    local user_lines
    user_lines=$(python3 - /etc/sing-box/conf <<'PY'
import glob, json, os, sys
order, where = [], {}
for fn in sorted(glob.glob(os.path.join(sys.argv[1], "*.json"))):
    try:
        data = json.load(open(fn, encoding="utf-8"))
    except Exception:
        continue
    for inb in data.get("inbounds", []) or []:
        if not isinstance(inb, dict):
            continue
        tag = inb.get("tag", "")
        for u in inb.get("users", []) or []:
            if not isinstance(u, dict):
                continue
            n = u.get("name") or u.get("username")
            if not n:
                continue
            if n not in where:
                where[n] = []
                order.append(n)
            if tag and tag not in where[n]:
                where[n].append(tag)
for n in order:
    print(n + "|" + ",".join(where[n]))
PY
)
    if [ -z "$user_lines" ]; then
        red "未在 /etc/sing-box/conf/ 的入站中找到任何用户！"
        return 1
    fi
    while IFS='|' read -r name tags; do
        [ -n "$name" ] || continue
        speed_txt=""
        [ -n "$(speed_limit_get "$name")" ] && speed_txt=" \e[1;33m限速 $(speed_limit_text "$name")${re}"
        echo -e "  ${green}${idx}.${re} ${skyblue}${name}${re}  (入站: ${tags})${speed_txt}"
        in_tags+=("$name")
        ((idx++))
    done <<< "$user_lines"
    echo -e "  ${green}0.${re} 全部用户"
    echo ""
    while true; do
        reading "请输入用户编号: " in_choice
        if [ "$in_choice" = "0" ]; then
            selected_inbound=""
            selected_inbound_name="全部用户"
            break
        elif [[ "$in_choice" =~ ^[0-9]+$ ]] && [ "$in_choice" -ge 1 ] && [ "$in_choice" -le "${#in_tags[@]}" ]; then
            selected_inbound="${in_tags[$((in_choice-1))]}"
            selected_inbound_name="${selected_inbound}"
            break
        else
            red "输入无效，请重新输入正确的用户编号！"
        fi
    done
    return 0
}

add_rule_menu() {
    clear
    green "选择要分流的服务或设置自定义域名:\n"
    green "1.  OpenAI"
    green "2.  Gemini"
    green "3.  Google"
    green "4.  YouTube"
    green "5.  Telegram"
    skyblue "-----------------------------"
    green "6. ➕ 自定义分流"
    skyblue "-----------------------------"
    green "7. 设置全局代理出站 (所有流量走指定代理)"
    green "8. 恢复服务器原IP出站 (所有流量走服务器IP)"
    skyblue "-----------------------------"
    purple "0.  返回上级菜单"
    skyblue "-----------------------------"
    reading "请输入选择: " add_choice
    case "$add_choice" in
        1)  rule_tag="openai"   ;;
        2)  rule_tag="gemini"   ;;
        3)  rule_tag="google"   ;;     
        4)  rule_tag="youtube"  ;;      
        5)  rule_tag="telegram" ;;
        6) add_custom_domain_rule; return ;;
        7) set_global_outbound; return ;;
        8) restore_direct_outbound; return ;;
        0)  warp_manage; return ;;
        *)  red "无效选项"; sleep 1; add_rule_menu; return ;;
    esac
    
    if ! select_inbound_target; then sleep 1; warp_manage; return; fi
    
    if jq -e --arg tag "$rule_tag" --arg inb "$selected_inbound" '
        .route.rules[]? | select(.rule_set != null) | 
        select( ( ($inb == "" and (has("auth_user") | not)) or ($inb != "" and .auth_user == [$inb]) ) ) | 
        .rule_set[]? | select(. == $tag)
    ' "$route_file" > /dev/null 2>&1; then
        yellow "规则集 '${rule_tag}' 已在 [${selected_inbound_name}] 运行中。"; sleep 1.5; warp_manage; return
    fi

    green "\n第二步："
    if ! select_outbound_target; then
        sleep 1; add_rule_menu; return
    fi
    if [ "$selected_out" == "reject" ]; then
        # 选中了 reject 动作，写入 action: reject 规则，并自动置顶
        jq --arg tag "$rule_tag" --arg inb "$selected_inbound" '
            .route.rules //= [] |
            (
                if $inb == "" then
                    {"rule_set": [$tag], "network": ["udp"], "action": "reject"}
                else
                    {"auth_user": [$inb], "rule_set": [$tag], "network": ["udp"], "action": "reject"}
                end
            ) as $new_r |
            .route.rules = [$new_r] + (.route.rules | map(select(. != $new_r)))
        ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"

        svc_reload_singbox
        green "\n✅ 规则 '${rule_tag}' 已成功设置为：[ 🚫 拦截 UDP 强制 TCP ]！"
        sleep 2; warp_manage
        return
    fi
    # 选中常规出站线路 (wireguard-out / direct / socks5 等)
    jq --arg tag "$rule_tag" --arg out "$selected_out" --arg inb "$selected_inbound" '
        .route.rules //= [] |
        if $inb == "" then
            .route.rules += [{"rule_set": [$tag], "outbound": $out}]
        else
            .route.rules += [{"auth_user": [$inb], "rule_set": [$tag], "outbound": $out}]
        end
    ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
    svc_reload_singbox
    green "\n预设规则 '${rule_tag}' 已添加！\n生效用户: [ ${selected_inbound_name} ]\n出站线路: [ ${selected_out} ]"
    sleep 2; warp_manage
}
add_custom_domain_rule() {
    echo ""
    green "=== 添加自定义域名分流 ==="
    echo -e "提示: 输入要匹配的域名（后缀匹配，如输入 ${skyblue}baidu.com${re}）多个域名用英文逗号隔开"
    echo -e "      ${purple}直接回车 默认所有域名 ！${re}"
    reading "请输入域名: " custom_input
    if ! select_inbound_target; then sleep 1; warp_manage; return; fi
    green "\n第二步："
    if ! select_outbound_target; then
        sleep 1; add_rule_menu; return
    fi
    if [ "$selected_out" == "reject" ]; then
        if [ -z "$custom_input" ]; then
            jq --arg inb "$selected_inbound" '
                .route.rules //= [] |
                (
                    if $inb == "" then
                        {"network": ["udp"], "action": "reject"}
                    else
                        {"auth_user": [$inb], "network": ["udp"], "action": "reject"}
                    end
                ) as $new_r |
                .route.rules = [$new_r] + (.route.rules | map(select(. != $new_r)))
            ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
            custom_input="所有流量 (全局)"
        else
            local dom_json=$(echo "$custom_input" | tr ',' ' ' | jq -R 'split(" ") | map(select(length > 0))')
            jq --argjson doms "$dom_json" --arg inb "$selected_inbound" '
                .route.rules //= [] |
                (
                    if $inb == "" then
                        {"domain_suffix": $doms, "network": ["udp"], "action": "reject"}
                    else
                        {"auth_user": [$inb], "domain_suffix": $doms, "network": ["udp"], "action": "reject"}
                    end
                ) as $new_r |
                .route.rules = [$new_r] + (.route.rules | map(select(. != $new_r)))
            ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
        fi
        svc_reload_singbox
        green "\n✅ 规则 [ $custom_input ] 已成功设置为：[ 🚫 拦截 UDP 强制 TCP ]！"
        echo -e "   - 生效用户: [ ${skyblue}${selected_inbound_name}${re} ]"
        sleep 2
        warp_manage
        return
    fi
    if [ -z "$custom_input" ]; then
        jq --arg out "$selected_out" --arg inb "$selected_inbound" '
            .route.rules //= [] |
            if $inb == "" then
                .route.rules += [{"outbound": $out}]
            else
                .route.rules += [{"auth_user": [$inb], "outbound": $out}]
            end
        ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"       
        custom_input="所有流量 (全局)"
    else
        local dom_json=$(echo "$custom_input" | tr ',' ' ' | jq -R 'split(" ") | map(select(length > 0))')       
        jq --argjson doms "$dom_json" --arg out "$selected_out" --arg inb "$selected_inbound" '
            .route.rules //= [] |
            if any(.route.rules[]; .outbound == $out and .domain_suffix != null and (($inb == "" and (has("auth_user") | not)) or ($inb != "" and .auth_user == [$inb]))) then
                .route.rules |= map(
                    if .outbound == $out and .domain_suffix != null and (($inb == "" and (has("auth_user") | not)) or ($inb != "" and .auth_user == [$inb])) then
                        .domain_suffix = (.domain_suffix + $doms | unique)
                    else . end
                )
            else
                if $inb == "" then
                    .route.rules += [{"domain_suffix": $doms, "outbound": $out}]
                else
                    .route.rules += [{"auth_user": [$inb], "domain_suffix": $doms, "outbound": $out}]
                end
            end
        ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
    fi
    svc_reload_singbox
    green "\n✅ 规则 [ $custom_input ] 已成功添加！"
    echo -e "   - 生效用户: [ ${skyblue}${selected_inbound_name}${re} ]"
    echo -e "   - 出站线路: [ ${purple}${selected_out}${re} ]"
    sleep 2
    warp_manage
}

# 设置全局代理出站
set_global_outbound() {
    local proxy_tags
    mapfile -t proxy_tags < <(jq -r '.outbounds[]? | select(.tag != "direct" and .tag != "wireguard-out") | .tag' \
        "$outbound_file" 2>/dev/null)

    if [ ${#proxy_tags[@]} -eq 0 ]; then
        yellow "\n当前没有可用的 socks5/http 代理出站。"
        yellow "请先返回 → 设置分流服务 → 添加代理出站，再设置全局代理。\n"
        sleep 3; add_rule_menu; return
    fi
    echo ""
    green "请选择全局代理出站:"
    for i in "${!proxy_tags[@]}"; do
        echo -e "  ${green}$((i+1)). ${skyblue}${proxy_tags[$i]}${re}"
    done
    echo ""
    reading "请输入编号: " out_choice
    if [[ ! "$out_choice" =~ ^[0-9]+$ ]] || \
       [ "$out_choice" -lt 1 ] || \
       [ "$out_choice" -gt "${#proxy_tags[@]}" ]; then
        red "无效选择"; sleep 1; add_rule_menu; return
    fi
    local selected_out="${proxy_tags[$((out_choice-1))]}"
    # 保留 rule_set 定义（之后添加分流规则还要用），只改 final 和 rules
    if [ -s "$route_file" ] && jq -e . "$route_file" >/dev/null 2>&1; then
        jq --arg o "$selected_out" '.route.final = $o | .route.rules = [{"ip_is_private": true, "outbound": "direct"}]' \
            "$route_file" > "${route_file}.tmp" && mv -f "${route_file}.tmp" "$route_file"
    else
        jq -n --arg o "$selected_out" '{route: {final: $o, rules: [{"ip_is_private": true, "outbound": "direct"}]}}' > "$route_file"
    fi
    svc_reload_singbox
    green "\n已安全设置全局代理出站：${purple}${selected_out}${re}"
    yellow "✅ 所有外网流量将通过 ${selected_out} 转发。"
    yellow "✅ 局域网及 SSH 连接已自动绕过代理 (直连)，防止断网。"
    yellow "如需恢复，请选择「恢复服务器原IP出站」\n"
    
    echo ""
    read -n 1 -s -r -p "按任意键返回菜单..."
    warp_manage
}

# 恢复服务器原IP出站（恢复默认 route.json）
restore_direct_outbound() {
    yellow "\n正在恢复默认路由配置...\n"

    # 恢复 outbounds.json 中的 direct 出站（不存在则插入到数组最前面）
    if ! jq -e '.outbounds[] | select(.tag == "direct")' "$outbound_file" > /dev/null 2>&1; then
        jq '.outbounds = [{"type": "direct", "tag": "direct"}] + .outbounds' \
            "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
    fi

    # 恢复默认 route.json
    cat > "${route_file}" << 'EOF'
{
  "route": {
    "rule_set": [
      {"tag":"gemini","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/gemini.srs","download_detour":"direct"},
      {"tag":"claude","type":"remote","format":"binary","url":"https://main.ssss.nyc.mn/claude.srs","download_detour":"direct"},
      {"tag":"openai","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/openai.srs","download_detour":"direct"},
      {"tag":"tiktok","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/tiktok.srs","download_detour":"direct"},
      {"tag":"twitter","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/twitter.srs","download_detour":"direct"},
      {"tag":"google","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/google.srs","download_detour":"direct"},
      {"tag":"telegram","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/telegram.srs","download_detour":"direct"},
      {"tag":"youtube","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/youtube.srs","download_detour":"direct"},
      {"tag":"netflix","type":"remote","format":"binary","url":"https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo-lite/geosite/netflix.srs","download_detour":"direct"}
    ],
    "rules": [],
    "final": "direct"
  }
}
EOF

    # 恢复默认 endpoints.json
    cat > "${conf_dir}/endpoints.json" << EOF
{
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wireguard-out",
      "mtu": 1280,
      "address": [
        "172.16.0.2/32",
        "2606:4700:110:8dfe:d141:69bb:6b80:925/128"
      ],
      "private_key": "YFYOAdbw1bKTHlNNi+aEjBM3BO7unuFC5rOkMRAz9XY=",
      "peers": [
        {
          "address": "engage.cloudflareclient.com",
          "port": 2408,
          "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
          "allowed_ips": ["0.0.0.0/0", "::/0"],
          "reserved": [78, 135, 76]
        }
      ]
    }
  ]
}
EOF
    svc_reload_singbox
    green "\n已恢复服务器原IP出站，所有流量走 direct。\n"
    sleep 2; warp_manage
}

add_socks5_proxy() {
    clear
    green "=== 添加 Socks5/HTTP 代理出站 ==="
    reading "请输入代理URL (支持 socks://, socks5://, http:// 以及包含 #别名 的链接): " proxy_url
    [ -z "$proxy_url" ] && {
        red "输入为空！"
        sleep 1
        warp_manage
        return
    }
    proto=$(echo "$proxy_url" | grep -oP '^[a-zA-Z0-9]+(?=://)')
    [[ ! "$proto" =~ ^(socks5|socks|http)$ ]] && {
        red "不支持的协议！仅支持 socks5/socks/http"
        sleep 2
        warp_manage
        return
    }
    case "$proto" in
        socks|socks5)
            outbound_type="socks"
            ;;
        http)
            outbound_type="http"
            ;;
    esac
    after_proto="${proxy_url#*://}"
    if [[ "$after_proto" == *"#"* ]]; then
        tag_from_url="${after_proto##*#}"
        tag_from_url=$(echo -e "$(echo "$tag_from_url" | sed 's/+/ /g;s/%/\\x/g')")
        after_proto="${after_proto%%#*}"
    else
        tag_from_url=""
    fi
    if [[ "$after_proto" == *"@"* ]]; then
        user_pass="${after_proto%%@*}"
        host_port="${after_proto##*@}"
    else
        user_pass=""
        host_port="$after_proto"
    fi
    user=""
    password=""

    if [ -n "$user_pass" ]; then
        decoded=$(echo "$user_pass" | base64 -d 2>/dev/null)

        if [ -n "$decoded" ] &&
           [[ "$decoded" != "$user_pass" ]] &&
           [[ "$decoded" == *":"* ]]; then

            user="${decoded%%:*}"
            password="${decoded#*:}"

        elif [[ "$user_pass" == *":"* ]]; then

            user="${user_pass%%:*}"
            password="${user_pass#*:}"

        else
            user="$user_pass"
        fi
    fi
    server="${host_port%%:*}"
    port="${host_port##*:}"

    [ -z "$server" ] || [ -z "$port" ] && {
        red "格式错误：缺少 IP 或端口！"
        sleep 2
        warp_manage
        return
    }
    # socks / socks5 统一为 socks5
    [[ "$proto" == "socks" || "$proto" == "socks5" ]] && \
        check_proto="socks5" || \
        check_proto="$proto"
    local proxy_auth=""
    if [ -n "$user" ] && [ -n "$password" ]; then
        proxy_auth="${user}:${password}@"
    elif [ -n "$user" ]; then
        proxy_auth="${user}@"
    fi
    local scheme="socks5h"
    [ "$outbound_type" == "http" ] && scheme="http"
    local proxy_url_test="${scheme}://${proxy_auth}${server}:${port}"
    yellow "正在测试代理 ${check_proto}://${server}:${port} ..."
    local curl_out
    local http_code
    local time_total
    curl_out=$(curl -m 5 -s -o /dev/null \
        -w "%{http_code}|%{time_total}" \
        -x "$proxy_url_test" \
        "https://www.gstatic.com/generate_204" 2>/dev/null)
    http_code=$(echo "$curl_out" | cut -d'|' -f1)
    time_total=$(echo "$curl_out" | cut -d'|' -f2)
    if [ "$http_code" == "204" ] || [ "$http_code" == "200" ]; then
        local ms_delay
        ms_delay=$(awk -v t="$time_total" 'BEGIN{printf "%.0f", t * 1000}')
        green "代理验证成功！"
        green "延迟: ${ms_delay} ms"

    else
        yellow "代理测试失败！"
        reading "是否仍然强制添加此代理？(y/n): " force_add
        [[ ! "$force_add" =~ ^[yY]$ ]] && {
            yellow "已取消添加。"
            sleep 1
            warp_manage
            return
        }
    fi
    tag="${check_proto}-${server}"
    local base_tag="$tag"
    local count=1
    while jq -e --arg t "$tag" \
        '.outbounds[] | select(.tag == $t)' \
        "$outbound_file" >/dev/null 2>&1; do
        tag="${base_tag}_${count}"
        ((count++))
    done
    if [ "$tag" != "$base_tag" ]; then
        yellow "注意：标签 '${base_tag}' 已存在，自动重命名为 '${tag}'"
    fi
    if [ -n "$user" ] && [ -n "$password" ]; then
        jq --arg type "$outbound_type" \
           --arg tag "$tag" \
           --arg server "$server" \
           --arg port "$port" \
           --arg user "$user" \
           --arg password "$password" \
           '.outbounds += [{
               "type": $type,
               "tag": $tag,
               "server": $server,
               "server_port": ($port | tonumber),
               "username": $user,
               "password": $password
           }]' \
           "$outbound_file" > "${outbound_file}.tmp" && \
           mv "${outbound_file}.tmp" "$outbound_file"
    else
        jq --arg type "$outbound_type" \
           --arg tag "$tag" \
           --arg server "$server" \
           --arg port "$port" \
           '.outbounds += [{
               "type": $type,
               "tag": $tag,
               "server": $server,
               "server_port": ($port | tonumber)
           }]' \
           "$outbound_file" > "${outbound_file}.tmp" && \
           mv "${outbound_file}.tmp" "$outbound_file"

    fi
    svc_reload_singbox
    green "\n代理出站 '${tag}' 已成功添加！"
    sleep 1.5
    warp_manage
}

delete_socks5_proxy() {
    clear
    green "=== 出站代理管理 (删除) ==="
    
    local tags=()
    mapfile -t tags < <(jq -r '.outbounds[] | select(.tag != "direct" and .tag != "wireguard-out") | .tag' "$outbound_file" 2>/dev/null)
    
    if [ ${#tags[@]} -eq 0 ]; then
        yellow "当前没有可管理的自定义出站。"
        sleep 2
        warp_manage
        return
    fi
    
    green "正在检测所有出站的连通性及延迟，请稍候 (最长5秒)..."
    echo ""
    local tmp_dir=$(mktemp -d)
    local i=1
    for tag in "${tags[@]}"; do
        (
            local proxy_json=$(jq -r --arg t "$tag" '.outbounds[] | select(.tag == $t)' "$outbound_file")
            local type=$(echo "$proxy_json" | jq -r '.type // ""')
            local server=$(echo "$proxy_json" | jq -r '.server // ""')
            local port=$(echo "$proxy_json" | jq -r '.server_port // ""')
            local user=$(echo "$proxy_json" | jq -r '.username // ""')
            local pass=$(echo "$proxy_json" | jq -r '.password // ""')
            
            local status_str=""
            if [[ "$type" == "socks" || "$type" == "http" ]] && [[ -n "$server" && -n "$port" ]]; then
                local auth=""
                [ -n "$user" ] && [ -n "$pass" ] && auth="${user}:${pass}@"
                
                local scheme="socks5h"
                [ "$type" == "http" ] && scheme="http"
                
                local proxy_url="${scheme}://${auth}${server}:${port}"
                
                local curl_out=$(curl -m 5 -s -o /dev/null -w "%{http_code}|%{time_total}" -x "$proxy_url" "https://www.gstatic.com/generate_204")
                local http_code=$(echo "$curl_out" | cut -d'|' -f1)
                local time_total=$(echo "$curl_out" | cut -d'|' -f2)
                
                if [ "$http_code" == "204" ] || [ "$http_code" == "200" ]; then
                    local ms_delay=$(awk -v t="$time_total" 'BEGIN{printf "%.0f", t * 1000}')
                    status_str="${green}[延迟: ${ms_delay} ms]${re}"
                else
                    status_str="${red}[连接超时/不通]${re}"
                fi
            else
                status_str="${yellow}[${type}]${re}"
            fi
            
            echo "$status_str" > "$tmp_dir/$i.res"
        ) &  # 这个 & 符号代表放入后台并发执行
        ((i++))
    done
    
    wait
    
    local display_lines=()
    i=1
    for tag in "${tags[@]}"; do
        local status_str=""
        if [ -f "$tmp_dir/$i.res" ]; then
            status_str=$(cat "$tmp_dir/$i.res")
        fi
        display_lines+=("  [${green}${i}${re}] . ${skyblue}${tag}${re} ${status_str}")
        ((i++))
    done
    
    rm -rf "$tmp_dir"
    
    green "当前可用出站列表:"
    for line in "${display_lines[@]}"; do
        echo -e "$line"
    done
    
    echo ""
    purple "0. 返回上级菜单"
    echo -e "---------------------------------"
    echo -e "提示: 请直接输入 ${red}对应数字${re} 删除无效或不需要的出站"
    reading "请输入你要删除的编号: " input
    
    if [ "$input" == "0" ]; then
        warp_manage
        return
    fi
    
    if [[ "$input" =~ ^[0-9]+$ ]]; then
        if [ "$input" -lt 1 ] || [ "$input" -gt "${#tags[@]}" ]; then
            red "输入的数字编号无效！"
            sleep 1; delete_socks5_proxy; return
        fi
        
        local tag="${tags[$((input-1))]}"
        
        if [[ "$tag" == "wireguard-out" || "$tag" == "direct" ]]; then
            red "脚本内置出站，不可删除！"
            sleep 2; delete_socks5_proxy; return
        fi

        jq --arg tag "$tag" 'del(.outbounds[] | select(.tag == $tag))' "$outbound_file" > "${outbound_file}.tmp" && mv "${outbound_file}.tmp" "$outbound_file"
        jq --arg tag "$tag" '
            (if .route.final == $tag then .route.final = "direct" else . end) |
            if .route.rules then
                del(.route.rules[] | select(.outbound == $tag or .outbound_tag == $tag))
            else
                .
            end
        ' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"

        svc_reload_singbox
        green "\n✅ 代理出站 '${tag}' 及其绑定的分流规则已彻底删除！"
        sleep 1.5
        delete_socks5_proxy
        return
    else
        red "输入格式有误，请输入列表内对应的数字！"
        sleep 1; delete_socks5_proxy; return
    fi
}        

delete_rule_menu() {
    clear
    green "=== 删除分流规则 ==="
    local rule_count=$(jq '.route.rules | length' "$route_file" 2>/dev/null || echo 0)

    if [ "$rule_count" -eq 0 ]; then
        yellow "当前没有任何启用的分流规则！"; sleep 2; warp_manage; return
    fi

    echo ""
    green "当前已启用的分流规则列表:"
    
    jq -r '
        {"vmess-ws": "vmess-argo", "vless-reality": "xtls-reality", "hysteria2": "hysteria2", "tuic": "tuic"} as $inMap
        | .route.rules | to_entries[] | 
        (if .value.rule_set then "[预设规则] \(.value.rule_set | join(", "))" 
         elif .value.domain_suffix then "[域名] \(.value.domain_suffix | join(", "))" 
         else "[所有流量]" end) as $p1
        | (if .value.auth_user and (.value.auth_user | length > 0) then "用户: " + (.value.auth_user | join(",")) elif .value.inbound and (.value.inbound | length > 0) then "入站: " + ($inMap[.value.inbound[0]] // .value.inbound[0]) else "全部用户" end) as $p2
        | "\(.key + 1)|\($p1)|\($p2)|\(.value.outbound)"
    ' "$route_file" 2>/dev/null | while IFS='|' read -r idx p1 p2 p3; do
        [ -z "$idx" ] && continue
        # 完美对齐并上色，显示格式： 1. [预设规则] openai - tuic - 出站: 🌐_socks5
        echo -e "  ${green}${idx}.${re} ${skyblue}${p1}${re} - ${green}${p2}${re} - ${purple}出站: ${p3}${re}"
    done

    echo ""
    purple "0. 返回上级菜单"
    skyblue "---------------------------------"
    reading "请输入要删除的规则序号: " del_input
    
    if [ "$del_input" == "0" ]; then
        warp_manage; return
    fi
    
    if [[ ! "$del_input" =~ ^[0-9]+$ ]] || [ "$del_input" -lt 1 ] || [ "$del_input" -gt "$rule_count" ]; then
        red "序号无效，请输入列表中对应的数字！"; sleep 1; delete_rule_menu; return
    fi
    
    local index=$((del_input - 1))
    jq --argjson idx "$index" 'del(.route.rules[$idx])' "$route_file" > "${route_file}.tmp" && mv "${route_file}.tmp" "$route_file"
    
    svc_reload_singbox
    green "第 ${del_input} 条分流规则已成功删除！"
    sleep 1.5
    warp_manage
}

ensure_micro() {
    if command -v micro >/dev/null 2>&1; then
        return 0
    fi
    green "未检测到 Micro，正在自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1
        apt-get install -y micro >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y micro >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y micro >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache micro >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm micro >/dev/null 2>&1
    else
        red "无法自动安装 Micro"
        return 1
    fi
    if ! command -v micro >/dev/null 2>&1; then
        red "Micro 安装失败"
        return 1
    fi
    green "Micro 安装完成"
    return 0
}
edit_singbox_files() {
    local current_dir="/etc/sing-box"
	
	local shortcut_a="/etc/sing-box"
    local shortcut_b="/etc/nginx"
    local shortcut_c="/root"
    local choice=""
    local selected=""
    local items=()
    local file=""
    local i=1
    local type=""
    local rest=""
    local name=""
    local selected_type=""
    local selected_rest=""
    local selected_path=""
    local confirm=""
    while true; do
        clear
        green "================ 文件管理 ================"
		green "快捷目录："
        echo "a. $shortcut_a"
        echo "b. $shortcut_b"
        echo "c. $shortcut_c"
        red "====== "当前目录：$current_dir" ======="
        items=()
        i=1
        while IFS= read -r file; do
            items+=("$file")
        done < <(find "$current_dir" -mindepth 1 -maxdepth 1 \( -type d -o -type f \) -printf '%y|%f|%p\n' 2>/dev/null | sort -t'|' -k1,1 -k2,2)
        if [ "${#items[@]}" -eq 0 ]; then
            green "当前目录为空"
        else
            for file in "${items[@]}"; do
                type="${file%%|*}"
                rest="${file#*|}"
                name="${rest%%|*}"
                if [ "$type" = "d" ]; then
                    red "${i}. [目录] $name"
                else
                    green "${i}. [文件] $name"
                fi
                ((i++))
            done
        fi
        echo
        green "z. 返回上一级"
		green "x. 新建文件"
        green "0. 退出文件管理"
        echo
        read -rp "请选择: " choice
        case "$choice" in
		    x|X)
    read -rp "请输入文件名: " name
    if [ -z "$name" ]; then
        green "文件名不能为空"
        sleep 1
        continue
    fi
    selected_path="$current_dir/$name"
    if [ -e "$selected_path" ]; then
        green "文件已存在：$selected_path"
        sleep 1
        continue
    fi
    local temp_file
    temp_file=$(mktemp /tmp/singbox_new_file.XXXXXX) || { green "创建临时文件失败"; sleep 1; continue; }
    clear
    green "================ 新建文件 ================"
    echo
    echo "文件：$selected_path"
    echo
    green "请粘贴文件内容："
    echo "--------------------------------"
    green "粘贴完成后按 Ctrl + D 结束输入"
    echo
    cat > "$temp_file"
    while true; do
        clear
        green "================ 新建文件 ================"
        echo
        echo "文件：$selected_path"
        echo
        green "文件内容："
        echo "--------------------------------"
        cat "$temp_file"
        echo "--------------------------------"
        echo
        green "s. 保存文件"
        green "q. 保存并退出"
        green "0. 不保存退出"
        echo
        read -rp "请选择: " choice
        case "$choice" in
            s|S)
                cp -f "$temp_file" "$selected_path"
                green "文件保存成功"
                sleep 1
                ;;
            q|Q)
                cp -f "$temp_file" "$selected_path"
                rm -f "$temp_file"
                green "文件保存成功"
                sleep 1
                break
                ;;
            0)
                rm -f "$temp_file"
                green "已取消，新建文件未保存"
                sleep 1
                break
                ;;
            *)
                green "无效选择"
                sleep 1
                ;;
        esac
    done
    continue
    ;;
            a|A)
    if [ -d "$shortcut_a" ]; then
        current_dir="$shortcut_a"
    else
        green "目录不存在：$shortcut_a"
        sleep 1
    fi
    continue
    ;;
b|B)
    if [ -d "$shortcut_b" ]; then
        current_dir="$shortcut_b"
    else
        green "目录不存在：$shortcut_b"
        sleep 1
    fi
    continue
    ;;
c|C)
    if [ -d "$shortcut_c" ]; then
        current_dir="$shortcut_c"
    else
        green "目录不存在：$shortcut_c"
        sleep 1
    fi
    continue
    ;;
            z|Z)
                current_dir=$(dirname "$current_dir")
                continue
                ;;
            0)
                return
                ;;
        esac
        if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#items[@]}" ]; then
            green "无效选择"
            sleep 1
            continue
        fi
        selected="${items[$((choice-1))]}"
        selected_type="${selected%%|*}"
        selected_rest="${selected#*|}"
        selected_path="${selected_rest#*|}"
        if [ "$selected_type" = "d" ]; then
            current_dir="$selected_path"
            continue
        fi
        while true; do
            clear
            green "================ 文件内容 ================"
            echo
            green "文件路径：$selected_path"
            echo
            if [ -f "$selected_path" ]; then
                cat "$selected_path"
            else
                green "文件不存在"
            fi
            echo
			green "m. Micro编辑  保存：Ctrl + S   退出：Ctrl + Q"
            green "e. nano编辑   保存：Ctrl + O，然后回车  退出：Ctrl + X"
            green "s. 删除"
            green "0. 返回文件列表"
            echo
            read -rp "请选择: " choice
            case "$choice" in
			    m|M)
    if [ -f "$selected_path" ]; then
        if ensure_micro; then
            micro "$selected_path"
        else
            sleep 1
        fi
    else
        green "文件不存在"
        sleep 1
    fi
    ;;
				e|E)
    if [ -f "$selected_path" ]; then
        export LANG="${LANG:-C.UTF-8}"
        export LC_ALL="${LC_ALL:-C.UTF-8}"
        nano "$selected_path"
    else
        green "文件不存在"
        sleep 1
    fi
    ;;
                s|S)
                    if [ ! -e "$selected_path" ]; then
                        green "文件不存在"
                        sleep 1
                        continue
                    fi
                    echo
                    green "即将删除："
                    echo "$selected_path"
                    echo
                    read -rp "确定删除？输入 y 确认，其他任意键取消: " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        if rm -f -- "$selected_path"; then
                            green "删除成功"
                            sleep 1
                            break
                        else
                            green "删除失败"
                            sleep 1
                        fi
                    else
                        green "已取消删除"
                        sleep 1
                    fi
                    ;;
                0)
                    break
                    ;;
                *)
                    green "无效选择"
                    sleep 1
                    ;;
            esac
        done
    done
}
# 主菜单
# ── Forgejo 管理（官方二进制 + systemd，https://forgejo.org/download/）──
FJ_BIN="/usr/local/bin/forgejo"
FJ_CONF="/etc/forgejo/app.ini"
FJ_DATA="/var/lib/forgejo"
FJ_UNIT="/etc/systemd/system/forgejo.service"

fj_port() {
    local p
    p=$(grep -E '^[[:space:]]*HTTP_PORT[[:space:]]*=' "$FJ_CONF" 2>/dev/null | head -n1 | sed 's/.*=[[:space:]]*//; s/[[:space:]]*$//')
    echo "${p:-3000}"
}

fj_status_text() {
    if [ ! -x "$FJ_BIN" ]; then echo "未安装"; return; fi
    if systemctl is-active --quiet forgejo 2>/dev/null; then echo "🟢运行中"; else echo "⚪已停止"; fi
}

# 日志限制：Forgejo 只记 Warn 以上，关闭路由/访问日志，只输出到 journald；
# journald 限速 + 总大小上限。每次启动前由 ExecStartPre 重新写入，
# 防止安装向导把日志级别改回 Info。
fj_write_log_limit() {
    cat > /usr/local/bin/forgejo-log-limit <<'FJEOF'
#!/bin/sh
CONF=/etc/forgejo/app.ini
[ -f "$CONF" ] || exit 0
tmp=$(mktemp) || exit 0
awk '
BEGIN {
    n = split("MODE|console;LEVEL|Warn;logger.router.MODE|;logger.access.MODE|;logger.xorm.MODE|", kv, ";")
    for (i = 1; i <= n; i++) { split(kv[i], p, "|"); key[i] = p[1]; val[p[1]] = p[2] }
}
function flush(   i) { for (i = 1; i <= n; i++) if (!seen[key[i]]) print key[i] " = " val[key[i]]; done = 1 }
/^[[:space:]]*\[/ { if (inlog) flush(); inlog = ($0 ~ /^[[:space:]]*\[log\][[:space:]]*$/) }
inlog && /=/ {
    k = $0; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k)
    if (k in val) { if (!seen[k]) print k " = " val[k]; seen[k] = 1; next }
}
{ print }
END { if (inlog) flush(); else if (!done) { print ""; print "[log]"; flush() } }
' "$CONF" > "$tmp" && cat "$tmp" > "$CONF"
rm -f "$tmp"
exit 0
FJEOF
    chmod 755 /usr/local/bin/forgejo-log-limit
    # Forgejo 用独立的 journald 命名空间（LogNamespace=forgejo，systemd ≥ 245），
    # 单独限制 20M，不影响 sing-box 等其他服务的日志。
    # 撤销旧版本脚本写的全局 20M 限制
    if grep -qs '^SystemMaxUse=20M' /etc/systemd/journald.conf.d/99-size-limit.conf; then
        rm -f /etc/systemd/journald.conf.d/99-size-limit.conf
        systemctl restart systemd-journald 2>/dev/null
    fi
    printf '[Journal]\nSystemMaxUse=20M\nRuntimeMaxUse=20M\nMaxRetentionSec=7day\n' > /etc/systemd/journald@forgejo.conf
}

fj_has_ns() {
    local v
    v=$(systemctl --version 2>/dev/null | awk 'NR==1{print $2}' | grep -oE '^[0-9]+')
    [ -n "$v" ] && [ "$v" -ge 245 ]
}

fj_logs() {
    if grep -q '^LogNamespace=forgejo' "$FJ_UNIT" 2>/dev/null; then
        journalctl --namespace=forgejo -n "${1:-50}" --no-pager 2>/dev/null
    else
        journalctl -u forgejo -n "${1:-50}" --no-pager 2>/dev/null
    fi
}

# 给 forgejo.service 补上日志限制相关设置（新装和老安装都走这里）
fj_patch_unit() {
    [ -f "$FJ_UNIT" ] || return 0
    local changed=0
    if ! grep -q 'forgejo-log-limit' "$FJ_UNIT"; then
        sed -i -E 's#^(ExecStart=/usr/local/bin/forgejo web.*)$#ExecStartPre=+/usr/local/bin/forgejo-log-limit\n\1#' "$FJ_UNIT"; changed=1
    fi
    if ! grep -q '^LogRateLimitIntervalSec=' "$FJ_UNIT"; then
        sed -i -E 's#^(ExecStart=/usr/local/bin/forgejo web.*)$#\1\nLogRateLimitIntervalSec=30s\nLogRateLimitBurst=300#' "$FJ_UNIT"; changed=1
    fi
    if fj_has_ns && ! grep -q '^LogNamespace=forgejo' "$FJ_UNIT"; then
        sed -i -E 's#^(ExecStart=/usr/local/bin/forgejo web.*)$#\1\nLogNamespace=forgejo#' "$FJ_UNIT"; changed=1
    fi
    [ "$changed" = 1 ] && systemctl daemon-reload
    return $((1 - changed))
}

fj_install() {
    if ! command -v systemctl >/dev/null 2>&1; then
        red "Forgejo 安装仅支持 systemd 系统"; return 1
    fi
    local arch ver url tmp port
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) red "不支持的架构: $(uname -m)"; return 1 ;;
    esac
    yellow "正在获取 Forgejo 最新版本..."
    ver=$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://codeberg.org/api/v1/repos/forgejo/forgejo/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' | sed 's/^v//')
    if [ -z "$ver" ]; then red "获取版本失败，请检查网络"; return 1; fi

    if [ -x "$FJ_BIN" ]; then
        local cur
        cur=$("$FJ_BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
        if [ "$cur" = "$ver" ]; then
            green "已是最新版本 v${ver}"
            fj_write_log_limit
            # 老安装补上日志限制
            if fj_patch_unit; then
                systemctl restart forgejo
                green "已开启 Forgejo 独立日志限制（20M）"
            fi
            return 0
        fi
        yellow "当前 v${cur:-未知}，将更新到 v${ver}（数据保留）"
    else
        port=""
        reading "请输入 Forgejo 访问端口（回车默认 3000）: " port
        port=${port:-3000}
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
            red "端口无效"; return 1
        fi
        if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
            red "端口 ${port} 已被占用"; return 1
        fi
    fi

    command -v git >/dev/null 2>&1 || manage_packages install git
    command -v git >/dev/null 2>&1 || { red "git 安装失败"; return 1; }

    url="https://codeberg.org/forgejo/forgejo/releases/download/v${ver}/forgejo-${ver}-linux-${arch}"
    tmp=$(mktemp /tmp/forgejo.XXXXXX) || return 1
    yellow "正在下载 Forgejo v${ver} (${arch})..."
    if ! curl -fL --connect-timeout 10 --max-time 600 "$url" -o "$tmp" || \
       ! curl -fsSL --connect-timeout 10 --max-time 30 "${url}.sha256" -o "${tmp}.sha256"; then
        rm -f "$tmp" "${tmp}.sha256"; red "下载失败"; return 1
    fi
    if [ "$(awk '{print $1}' "${tmp}.sha256")" != "$(sha256sum "$tmp" | awk '{print $1}')" ]; then
        rm -f "$tmp" "${tmp}.sha256"; red "SHA256 校验失败，已取消"; return 1
    fi
    rm -f "${tmp}.sha256"

    systemctl stop forgejo 2>/dev/null
    install -m 755 "$tmp" "$FJ_BIN" && rm -f "$tmp"

    if ! id git >/dev/null 2>&1; then
        useradd --system --shell /bin/bash --comment 'Git Version Control' \
            --create-home --home-dir /home/git git || { red "创建 git 用户失败"; return 1; }
    fi
    mkdir -p "$FJ_DATA" /etc/forgejo
    chown git:git "$FJ_DATA" && chmod 750 "$FJ_DATA"
    if [ ! -f "$FJ_CONF" ]; then
        cat > "$FJ_CONF" <<FJEOF
[server]
HTTP_PORT = ${port}

[database]
DB_TYPE = sqlite3
FJEOF
        chown root:git /etc/forgejo "$FJ_CONF"
        chmod 770 /etc/forgejo; chmod 660 "$FJ_CONF"
    fi

    fj_write_log_limit
    cat > "$FJ_UNIT" <<'FJEOF'
[Unit]
Description=Forgejo (Beyond coding. We forge.)
After=syslog.target network.target

[Service]
RestartSec=2s
Type=simple
User=git
Group=git
WorkingDirectory=/var/lib/forgejo/
ExecStartPre=+/usr/local/bin/forgejo-log-limit
ExecStart=/usr/local/bin/forgejo web --config /etc/forgejo/app.ini
LogRateLimitIntervalSec=30s
LogRateLimitBurst=300
Restart=always
Environment=USER=git HOME=/home/git FORGEJO_WORK_DIR=/var/lib/forgejo

[Install]
WantedBy=multi-user.target
FJEOF
    fj_patch_unit
    systemctl daemon-reload
    systemctl enable --now forgejo >/dev/null 2>&1
    sleep 2
    if systemctl is-active --quiet forgejo; then
        green "Forgejo v${ver} 已启动"
        fj_show_addr
    else
        red "Forgejo 启动失败，查看日志: Forgejo 菜单 9"
    fi
}

fj_show_addr() {
    local ip port
    port=$(fj_port)
    local d hp
    d=$(fj_domain)
    if [ -n "$d" ]; then
        hp=$(fj_https_port)
        if [ "${hp:-443}" = "443" ]; then green "访问地址: ${purple}https://${d}${re}"; else green "访问地址: ${purple}https://${d}:${hp}${re}"; fi
        port="${hp:-443}"
    else
        ip=$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null)
        [ -z "$ip" ] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
        green "访问地址: ${purple}http://${ip}:${port}${re}"
    fi
    if ! grep -q 'INSTALL_LOCK *= *true' "$FJ_CONF" 2>/dev/null; then
        yellow "首次访问会进入安装向导：数据库保持 SQLite3，填写站点地址后在底部创建管理员账号"
    fi
    yellow "如开了防火墙，请放行 TCP ${port}（主菜单 12 nftables防火墙）"
}

FJ_NGX="/etc/nginx/conf.d/forgejo.conf"

# 在 app.ini 的指定段里设置 key = value（没有该段就追加）
fj_ini_set() {
    local sec="$1" key="$2" val="$3" tmp
    tmp=$(mktemp) || return 1
    awk -v sec="[$sec]" -v key="$key" -v val="$val" '
        function out() { print key " = " val; done=1 }
        /^[[:space:]]*\[/ { if (insec && !done) out(); insec = ($0 == sec) }
        insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { if (!done) out(); next }
        { print }
        END { if (!done) { if (!insec) print "\n" sec; out() } }
    ' "$FJ_CONF" > "$tmp" && cat "$tmp" > "$FJ_CONF"
    rm -f "$tmp"
}

fj_ini_del() {
    local sec="$1" key="$2" tmp
    tmp=$(mktemp) || return 1
    awk -v sec="[$sec]" -v key="$key" '
        /^[[:space:]]*\[/ { insec = ($0 == sec) }
        insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { next }
        { print }
    ' "$FJ_CONF" > "$tmp" && cat "$tmp" > "$FJ_CONF"
    rm -f "$tmp"
}

fj_domain() {
    [ -f "$FJ_NGX" ] || return 1
    awk '$1=="server_name" {sub(";","",$2); print $2; exit}' "$FJ_NGX"
}

fj_https_port() {
    awk '$1=="listen" && $2 ~ /^[0-9]+$/ {print $2; exit}' "$FJ_NGX" 2>/dev/null
}

fj_set_domain() {
    [ -x "$FJ_BIN" ] || { red "未安装 Forgejo"; return 1; }
    local new_domain old_domain hp port url
    old_domain=$(fj_domain)
    [ -n "$old_domain" ] && yellow "当前域名: ${old_domain}"

    # 和脚本其他地方一样：列出已有证书（域名或 IP）直接选，或选 1 申请新证书
    if ! check_and_issue_ssl "" || [ -z "$domain" ] || [ -z "$cert_file" ] || [ -z "$key_file" ]; then
        _reset_int_trap 2>/dev/null
        red "未选择证书，域名未修改"; return 1
    fi
    _reset_int_trap 2>/dev/null
    new_domain="$domain"
    # 选的是泛域名证书时，需要再输入具体子域名
    if [[ "$new_domain" == \*.* ]]; then
        local sub
        reading "这是泛域名证书 ${new_domain}，请输入要用的前缀（如 git）: " sub
        sub=$(echo "$sub" | tr -d '[:space:]')
        [[ "$sub" =~ ^[A-Za-z0-9-]+$ ]] || { red "前缀无效"; return 1; }
        new_domain="${sub}.${new_domain#\*.}"
    fi
    # IPv6 证书在 nginx / URL 里要加方括号
    [[ "$new_domain" == *:* && "$new_domain" != \[* ]] && new_domain="[${new_domain}]"

    hp=$(fj_https_port); hp=${hp:-443}
    reading "请输入 HTTPS 端口（回车默认 ${hp}）: " port
    hp=${port:-$hp}
    if ! [[ "$hp" =~ ^[0-9]+$ ]] || [ "$hp" -lt 1 ] || [ "$hp" -gt 65535 ]; then
        red "端口无效"; return 1
    fi
    # 被 nginx 以外的程序占用（比如 sing-box 的 443 入站）就不能用
    local occ
    occ=$(ss -tlnpH "sport = :${hp}" 2>/dev/null)
    if [ -n "$occ" ] && ! echo "$occ" | grep -q '"nginx"'; then
        red "端口 ${hp} 已被其他程序占用，请换一个端口"; return 1
    fi

    command -v nginx >/dev/null 2>&1 || manage_packages install nginx
    command -v nginx >/dev/null 2>&1 || { red "nginx 安装失败"; return 1; }

    port=$(fj_port)
    mkdir -p /etc/nginx/conf.d
    [ -f "$FJ_NGX" ] && cp -f "$FJ_NGX" "${FJ_NGX}.bak"
    cat > "$FJ_NGX" <<FJEOF
# Forgejo 反向代理（由 sing-box 脚本生成）
server {
    listen ${hp} ssl;
    listen [::]:${hp} ssl;
    http2 on;
    server_name ${new_domain};

    ssl_certificate ${cert_file};
    ssl_certificate_key ${key_file};
    ssl_protocols TLSv1.2 TLSv1.3;

    client_max_body_size 512M;
    access_log off;

    location / {
        proxy_pass http://127.0.0.1:${port};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection \$http_connection;
        proxy_set_header Upgrade \$http_upgrade;
    }
}
FJEOF
    nginx_prune_dangling
    # 老版本 nginx 不认识 "http2 on;"，改用 listen ... ssl http2
    if ! nginx -t >/dev/null 2>&1; then
        sed -i -E '/^[[:space:]]*http2 on;/d; s/^([[:space:]]*listen [^;]*) ssl;/\1 ssl http2;/' "$FJ_NGX"
    fi
    if ! nginx -t >/dev/null 2>&1; then
        red "nginx 配置检测失败，已还原："
        nginx -t 2>&1 | tail -n 3
        if [ -f "${FJ_NGX}.bak" ]; then mv -f "${FJ_NGX}.bak" "$FJ_NGX"; else rm -f "$FJ_NGX"; fi
        return 1
    fi
    allow_port "${hp}/tcp" >/dev/null 2>&1
    cf_port_warn "$new_domain" "$hp"
    rm -f "${FJ_NGX}.bak"
    if svc_is_active nginx; then
        svc_reload_nginx
    else
        systemctl enable --now nginx >/dev/null 2>&1
    fi
    type ensure_nginx_autostart >/dev/null 2>&1 && ensure_nginx_autostart >/dev/null 2>&1

    url="https://${new_domain}/"
    [ "$hp" != "443" ] && url="https://${new_domain}:${hp}/"
    fj_ini_set server DOMAIN "$new_domain"
    fj_ini_set server SSH_DOMAIN "$new_domain"
    fj_ini_set server ROOT_URL "$url"
    fj_ini_set server HTTP_ADDR "127.0.0.1"
    systemctl restart forgejo
    sleep 2
    if systemctl is-active --quiet forgejo; then
        green "域名已设置为 ${new_domain}，现在只能通过域名访问（IP:端口 已关闭）"
    else
        red "Forgejo 重启失败，查看日志: Forgejo 菜单 9"
    fi
    fj_show_addr
}

fj_remove_domain() {
    [ -f "$FJ_NGX" ] || { yellow "未配置域名"; return 0; }
    local yn
    reading "确定移除域名 $(fj_domain)，恢复 IP:端口 访问？(y/n): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    rm -f "$FJ_NGX"
    nginx -t >/dev/null 2>&1 && svc_reload_nginx 2>/dev/null
    fj_ini_del server HTTP_ADDR
    fj_ini_del server DOMAIN
    fj_ini_del server SSH_DOMAIN
    fj_ini_del server ROOT_URL
    systemctl restart forgejo
    green "已移除域名（证书保留在证书管理里）"
    fj_show_addr
}

fj_change_port() {
    [ -f "$FJ_CONF" ] || { red "未安装 Forgejo"; return 1; }
    local port old
    old=$(fj_port)
    reading "当前端口 ${old}，请输入新端口: " port
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        red "端口无效"; return 1
    fi
    [ "$port" = "$old" ] && { yellow "端口未变"; return 0; }
    if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
        red "端口 ${port} 已被占用"; return 1
    fi
    if grep -qE '^[[:space:]]*HTTP_PORT[[:space:]]*=' "$FJ_CONF"; then
        sed -i -E "s/^[[:space:]]*HTTP_PORT[[:space:]]*=.*/HTTP_PORT = ${port}/" "$FJ_CONF"
    elif grep -q '^\[server\]' "$FJ_CONF"; then
        sed -i "/^\[server\]/a HTTP_PORT = ${port}" "$FJ_CONF"
    else
        printf '\n[server]\nHTTP_PORT = %s\n' "$port" >> "$FJ_CONF"
    fi
    # 安装向导写入的 ROOT_URL 带旧端口时一并更新
    sed -i -E "s#^([[:space:]]*ROOT_URL[[:space:]]*=[[:space:]]*https?://[^/:]+):${old}/#\1:${port}/#" "$FJ_CONF"
    if [ -f "$FJ_NGX" ]; then
        sed -i -E "s#proxy_pass http://127\.0\.0\.1:[0-9]+;#proxy_pass http://127.0.0.1:${port};#" "$FJ_NGX"
        nginx -t >/dev/null 2>&1 && svc_reload_nginx 2>/dev/null
    fi
    systemctl restart forgejo
    green "端口已改为 ${port}"
    fj_show_addr
}

fj_uninstall() {
    [ -x "$FJ_BIN" ] || [ -f "$FJ_UNIT" ] || { yellow "未安装 Forgejo"; return 0; }
    local yn keep
    reading "确定卸载 Forgejo？(y/n): " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { yellow "已取消"; return 0; }
    reading "是否同时删除仓库数据和配置？(y/n，默认 n 保留): " keep
    systemctl disable --now forgejo >/dev/null 2>&1
    rm -f "$FJ_UNIT" "$FJ_BIN" /usr/local/bin/forgejo-log-limit /etc/systemd/journald@forgejo.conf
    systemctl daemon-reload
    if [ -f "$FJ_NGX" ]; then
        rm -f "$FJ_NGX"
        nginx -t >/dev/null 2>&1 && svc_reload_nginx 2>/dev/null
    fi
    if [[ "$keep" =~ ^[Yy]$ ]]; then
        rm -rf "$FJ_DATA" /etc/forgejo
        userdel -r git >/dev/null 2>&1
        green "Forgejo 及数据已全部删除"
    else
        green "Forgejo 已卸载，数据保留在 ${FJ_DATA} 和 /etc/forgejo"
    fi
}

forgejo_manage() {
    while true; do
        clear
        echo ""
        purple "=== Forgejo 管理 ==="
        local st ver=""
        st=$(fj_status_text)
        [ -x "$FJ_BIN" ] && ver=" v$("$FJ_BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
        echo -e "${purple}状态: ${st}${ver}${re}"
        [ -x "$FJ_BIN" ] && echo -e "${purple}端口: $(fj_port)${re}"
        local fjd dom_label="配置域名"
        fjd=$(fj_domain)
        if [ -n "$fjd" ]; then
            dom_label="更换域名"
            echo -e "${purple}域名: ${fjd}${re}"
        fi
        echo ""
        green "1. 安装 / 更新 Forgejo"
        green "2. 启动"
        green "3. 停止"
        green "4. 重启"
        green "5. 查看访问地址"
        green "6. ${dom_label}"
        green "7. 移除域名"
        green "8. 修改端口"
        green "9. 查看日志"
        green "10. 卸载 Forgejo"
        purple "0. 返回主菜单"
        local c
        reading "请输入选择: " c || return 0
        case "$c" in
            1) fj_install ;;
            2) [ -x "$FJ_BIN" ] && { systemctl enable --now forgejo && green "已启动"; } || red "未安装 Forgejo" ;;
            3) [ -x "$FJ_BIN" ] && { systemctl disable --now forgejo >/dev/null 2>&1; green "已停止"; } || red "未安装 Forgejo" ;;
            4) [ -x "$FJ_BIN" ] && { systemctl restart forgejo && green "已重启"; } || red "未安装 Forgejo" ;;
            5) [ -x "$FJ_BIN" ] && fj_show_addr || red "未安装 Forgejo" ;;
            6) fj_set_domain ;;
            7) fj_remove_domain ;;
            8) fj_change_port ;;
            9) fj_logs 50 ;;
            10) fj_uninstall ;;
            0) return 0 ;;
            *) red "无效的选项" ;;
        esac
        echo ""
        read -r -p "按回车继续..." _ || return 0
    done
}

menu() {
   singbox_status=$(check_singbox 2>/dev/null)
   nginx_status=$(check_nginx 2>/dev/null)
   
   clear
   echo ""
   green "Telegram群组: ${purple}https://t.me/eooceu${re}"
   green "Github地址: ${purple}https://github.com/eooce/sing-box${re}\n"
   green "${purple}快捷命令sb或者b${re}  清屏 clear"
   purple "=== 老王sing-box四合一安装脚本 1.0===\n"
   printf "${purple}--Nginx 状态: %s${re}\n" "$(to_chinese "$nginx_status")"
   singbox_start_time=$(systemctl show -p ExecMainStartTimestamp --value sing-box 2>/dev/null)
   singbox_start_ts=""
   if [ -n "$singbox_start_time" ] && [ "$singbox_start_time" != "n/a" ] && systemctl is-active --quiet sing-box 2>/dev/null; then
    singbox_start_ts=$(date -d "$singbox_start_time" +%s 2>/dev/null)
   fi
   if [ -n "$singbox_start_ts" ]; then
    singbox_now_ts=$(date +%s)
    singbox_uptime=$((singbox_now_ts - singbox_start_ts))
    singbox_uptime_text="$(printf '%d天 %02d小时 %02d分钟 %02d秒' $((singbox_uptime/86400)) $(((singbox_uptime%86400)/3600)) $(((singbox_uptime%3600)/60)) $((singbox_uptime%60)))"
    else
    singbox_uptime_text="未运行"
   fi
   printf "${purple}singbox 状态: %s${re}\n" "$(to_chinese "$singbox_status")"
   printf "${purple}singbox 运行: %s${re}\n" "$singbox_uptime_text"
   printf "${purple}网页面板: %s${re}\n\n" "$(fanout_status_text)"
   printf "%b%-28s%b%s%b\n" "$green" "1. 安装sing-box" "$red" "10. 开启BBR" "$re"
   printf "%b%-28s%b%s%b\n" "$green" "2. 卸载sing-box" "$red" "11. 更新脚本" "$re"
   printf "%b%-28s%b%s%b\n" "$green" "3. sing-box管理" "$red" "12. nftables防火墙" "$re"
   printf "%b%-28s%b%s%b\n" "$green" "4. cf管理" "$red" "13. 快捷指令" "$re"
   printf "%b%-32s%b%s%b\n" "$green" "5. 查看节点信息" "$red" "14. 本机信息" "$re"
   printf "%b%-32s%b%s%b\n" "$green" "6. 配置文件查看" "$red" "15. WARP分流管理" "$re"
   printf "%b%-32s%b%s%b\n" "$green" "7. 管理节点订阅" "$red" "16. Forgejo" "$re"
   printf "%b%-28s%b%s%b\n" "$green" "8. 更新sing-box" "$red" "17. token" "$re"
   printf "%b%-32s%b%s%b\n" "$green" "9. 添加删除节点" "$red" "18. 网页面板" "$re"
   echo
   printf "%b%-32s%b%s%b\n" "$green" "99. 查看错误信息" "$red" "0. 退出脚本" "$re"
   reading "请输入数字选择: " choice || return 1
   echo ""
}
# 老安装的 sing-box.service 是 Restart=on-failure（正常退出/被 kill 不拉起），
# nginx 没走过 ensure_nginx_autostart 时是 Restart=no。每次进脚本补一个 drop-in，只改守护策略。
ensure_service_guards() {
    command -v systemctl >/dev/null 2>&1 || return 0
    local svc changed=0 d
    for svc in sing-box nginx; do
        systemctl cat "$svc" >/dev/null 2>&1 || continue
        d="/etc/systemd/system/${svc}.service.d"
        [ "$svc" = nginx ] && [ -f "$d/override.conf" ] && grep -q '^Restart=always' "$d/override.conf" && continue
        [ -f "$d/restart.conf" ] && continue
        mkdir -p "$d"
        printf '[Unit]\nStartLimitIntervalSec=0\n\n[Service]\nRestart=always\nRestartSec=5\n' > "$d/restart.conf"
        changed=1
    done
    [ "$changed" = 1 ] && systemctl daemon-reload >/dev/null 2>&1
    # 流量统计被 stop 过就不会自己起来，到量停用也就失效了
    if systemctl cat singbox-traffic >/dev/null 2>&1 && ! systemctl is-active --quiet singbox-traffic; then
        systemctl enable --now singbox-traffic >/dev/null 2>&1 || true
    fi
    ensure_placeholder_users
    scrub_vless_dec_links
    return 0
}
# 链接里若出现入站 decryption（服务端私钥），换成客户端串或 none，并刷新订阅
scrub_vless_dec_links() {
    command -v jq >/dev/null 2>&1 || return 0
    local f dec uf enc changed=0
    for f in "${conf_dir}"/*.json; do
        [ -f "$f" ] || continue
        dec=$(jq -r '.inbounds[0].decryption // empty' "$f" 2>/dev/null)
        [ -n "$dec" ] || continue
        uf="${URL_DIR:-${work_dir}/url}/$(basename "$f" .json).txt"
        [ -f "$uf" ] && grep -Fq "encryption=${dec}" "$uf" || continue
        enc=$(vless_client_enc "$f" 2>/dev/null)
        DEC="encryption=${dec}" ENC="encryption=${enc}" python3 -c 'import os,sys
p=sys.argv[1]; s=open(p,encoding="utf-8").read()
open(p,"w",encoding="utf-8").write(s.replace(os.environ["DEC"],os.environ["ENC"]))' "$uf" && changed=1
    done
    if [ "$changed" = 1 ]; then
        update_sub_file >/dev/null 2>&1
        refresh_user_subscriptions >/dev/null 2>&1
    fi
    return 0
}
# 每个入站都放一个占位用户 tttttt：真实用户到量被停用后入站不会变成空用户，
# 取消限制时才能原样恢复。老入站缺的在这里补上，校验不过就还原。
ensure_placeholder_users() {
    [ -x "${work_dir}/sing-box" ] && command -v jq >/dev/null 2>&1 || return 0
    local f t changed=0 _au
    # socks/naive/http 的 users 不认 name 字段：去掉 name，占位用户改为 username=tttttt，统计按 username
    for f in "${conf_dir}"/*.json; do
        [ -f "$f" ] || continue
        jq -e 'any((.inbounds // [])[]; (.type == "socks" or .type == "naive" or .type == "http") and any((.users // [])[]; type == "object" and has("name")))' "$f" >/dev/null 2>&1 || continue
        t="$(mktemp)"
        if jq '.inbounds |= map(if (.type == "socks" or .type == "naive" or .type == "http") and ((.users|type) == "array")
              then .users |= map(if type == "object" and has("name") then (if .name == "tttttt" then .username = "tttttt" else . end) | del(.name) else . end)
              else . end)' "$f" > "$t"; then
            cp -p "$f" "${f}.phbak"
            cat "$t" > "$f"
            if "${work_dir}/sing-box" check -C "${conf_dir}" >/dev/null 2>&1; then
                changed=1; rm -f "${f}.phbak"
                for _au in $(jq -r '.inbounds[]? | select(.type == "socks" or .type == "naive" or .type == "http") | .users[]? | .username // empty' "$f" 2>/dev/null); do
                    [ "$_au" = "tttttt" ] || add_v2ray_api_user "$_au"
                done
            else
                mv -f "${f}.phbak" "$f"
            fi
        fi
        rm -f "$t"
    done
    for f in "${conf_dir}"/*.json; do
        [ -f "$f" ] || continue
        jq -e '(.inbounds // [])[] | select((.users|type)=="array" and (.users|length)>0 and .type!="shadowsocks" and ([.users[] | (.name // .username)]|index("tttttt")|not))' "$f" >/dev/null 2>&1 || continue
        t="$(mktemp)"
        if jq --arg u "$(cat /proc/sys/kernel/random/uuid)" --arg p "$(openssl rand -hex 12)" --arg n "t$(openssl rand -hex 4)" '
            .inbounds |= map(if (.users|type)=="array" and (.users|length)>0 and .type!="shadowsocks" and ([.users[] | (.name // .username)]|index("tttttt")|not)
              then .users += [ .users[0] | has("name") as $hn | with_entries(
                  if .key=="name" then .value="tttttt"
                  elif .key=="uuid" then .value=$u
                  elif .key=="password" then .value=$p
                  elif .key=="username" then .value=(if $hn then $n else "tttttt" end)
                  else . end) ]
              else . end)' "$f" > "$t"; then
            cp -p "$f" "${f}.phbak"
            cat "$t" > "$f"
            if "${work_dir}/sing-box" check -C "${conf_dir}" >/dev/null 2>&1; then
                changed=1; rm -f "${f}.phbak"
            else
                mv -f "${f}.phbak" "$f"
            fi
        fi
        rm -f "$t"
    done
    [ "$changed" = 1 ] && svc_reload_singbox >/dev/null 2>&1
    return 0
}
# 命令行入口：sb update-all [--url 地址]（面板「常用命令 → 更新脚本」用，不问任何问题）
if [[ "${SB_LOAD_ONLY:-0}" != "1" && "${1:-}" == "update-all" ]]; then
    shift
    sb_update_all "$@"
    exit $?
fi
if [[ "${SB_LOAD_ONLY:-0}" != "1" ]]; then
ensure_service_guards
# 捕获 Ctrl+C 退出信号
trap 'red "已取消操作"; exit' INT

# 主循环
while true; do
   menu || break
   case "${choice}" in
        1)  
            check_singbox &>/dev/null; check_singbox=$?
            if [ ${check_singbox} -eq 0 ]; then
                yellow "sing-box 已经安装！\n"
            elif [ ${check_singbox} -eq 1 ]; then
                # 已装但未运行：只启动服务，绝不调 install_singbox 全量重装
                #（重装会轮换 Reality 证书并重写配置，旧节点全部失效）。
                yellow "sing-box 已安装但未运行，正在启动（不重装）...\n"
                if ! manage_service "sing-box" "start"; then
                    red "sing-box 启动失败，未执行重装；请检查配置后重试\n"
                fi
            else
                if ! command -v ip >/dev/null 2>&1; then
                    if command -v apt >/dev/null 2>&1 || command -v apk >/dev/null 2>&1; then
                        manage_packages install iproute2
                    else
                        manage_packages install iproute
                    fi
                fi
			    optimize_dns
                manage_packages install nginx jq tar openssl lsof coreutils
                _install_failed=0
                install_singbox || { red "sing-box 安装失败，已停止后续安装步骤"; _install_failed=1; }
                if [ "$_install_failed" = 0 ]; then
				TRAFFIC_SCRIPT_URL="https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/refs/heads/main/scripts/sing-box-name.sh"
TRAFFIC_SCRIPT="/etc/sing-box/sing-box-name.sh"
if verified_download "$TRAFFIC_SCRIPT_URL" "${TRAFFIC_SCRIPT}.new" ""; then
    mv -f "${TRAFFIC_SCRIPT}.new" "$TRAFFIC_SCRIPT"
    chmod 700 "$TRAFFIC_SCRIPT"
    "$TRAFFIC_SCRIPT" --init >/dev/null 2>&1 || true
else
    rm -f "${TRAFFIC_SCRIPT}.new"
    red "流量统计脚本下载失败或校验未通过，已跳过（不执行旧版本）"
fi
                if command_exists systemctl; then
                    main_systemd_services || { red "sing-box 服务启动失败，已停止后续安装步骤"; _install_failed=1; }
                elif command_exists rc-update; then
                    alpine_openrc_services
                    change_hosts
                    if ! rc-service sing-box restart; then
                        red "sing-box 服务启动失败，已停止后续安装步骤"
                        _install_failed=1
                    fi
                else
                    echo "Unsupported init system"
                    break
                fi
                fi

                if [ "$_install_failed" = 0 ]; then
                sleep 5
                
                add_nginx_conf
				ensure_nginx_autostart
				create_shortcut
				setup_vps_traffic_stats
                fi
            fi
           ;;
        2) uninstall_singbox ;;
        3) manage_singbox ;;
        4) manage_cf ;;
        5) check_nodes ;;
        6) edit_singbox_files ;;
        7) disable_open_sub ;;
		8) 
           clear
		   _sb_remote_tmp=$(mktemp /tmp/sb-remote.XXXXXX.sh)
           if verified_download "https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/sing.sh" "$_sb_remote_tmp" ""; then bash "$_sb_remote_tmp"; else red "远程脚本下载失败或校验未通过，已取消执行"; sleep 1; fi
           rm -f "$_sb_remote_tmp"
		   ;;
		9) manage_nodes_menu ;;
	    10) bbr_menu ;;
		11) update_script ;;
		12) iptables_ssl ;;
		13) 
           clear
		   _sb_remote_tmp=$(mktemp /tmp/sb-remote.XXXXXX.sh)
           if verified_download "https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/aa.sh" "$_sb_remote_tmp" ""; then bash "$_sb_remote_tmp"; else red "远程脚本下载失败或校验未通过，已取消执行"; sleep 1; fi
           rm -f "$_sb_remote_tmp"
		   ;;
		14) vps_s ;;
		15)  warp_manage ;;
		
		16) forgejo_manage ;;
		17) token_manage ;;
		18) fanout_menu ;;
	    
		99) 
           clear
		   _sb_remote_tmp=$(mktemp /tmp/sb-remote.XXXXXX.sh)
           if verified_download "https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/sing-boxjc.sh" "$_sb_remote_tmp" ""; then bash "$_sb_remote_tmp"; else red "远程脚本下载失败或校验未通过，已取消执行"; sleep 1; fi
           rm -f "$_sb_remote_tmp"
		   ;;
		0) exit 0 ;;
        *) red "无效的选项" ;;
   esac
   read -n 1 -s -r -p $'\033[1;91m按任意键返回...\033[0m' || break
done
fi
