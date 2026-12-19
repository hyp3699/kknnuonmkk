#!/bin/bash

# --- 定义颜色代码 ---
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

ip_address() {
    ipv4_address=$(curl -s -m 2 ipv4.ip.sb)
    ipv6_address=$(curl -s -m 2 ipv6.ip.sb)
}

manage_packages() {
    local action=$1
    shift
    if command -v apt >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MGR="apk"
    else
        red "未检测到支持的包管理器，请手动安装依赖。"
        return 1
    fi
    for package in "$@"; do
        if [ "$action" = "install" ]; then
            if command -v "$package" >/dev/null 2>&1; then
                continue
            fi      
            yellow "正在安装依赖: ${package}..."
            case "$PKG_MGR" in
                apt)
                    apt update -y >/dev/null 2>&1
                    apt install -y "$package" >/dev/null 2>&1
                    ;;
                dnf|yum)
                    $PKG_MGR install -y "$package" >/dev/null 2>&1
                    ;;
                apk)
                    apk add "$package" >/dev/null 2>&1
                    ;;
            esac
        fi
    done
    return 0
}

# 80 端口申请模式
run_ssl_task() {
    local domain="$1"
    [[ -z "$domain" ]] && reading "请输入域名: " domain
    [[ -z "$domain" ]] && red "域名不能为空" && return 1
    manage_packages "install" "curl" "socat"
    if command -v ss >/dev/null 2>&1; then
        local occupant=$(ss -ntlp | grep ":80 " | awk -F'users:\\(\\("' '{print $2}' | awk -F'"' '{print $1}' | head -n1)
        [[ -n "$occupant" ]] && red "错误: 80 端口正被 [${occupant}] 占用" && return 1
    fi
    [[ ! -f "$HOME/.acme.sh/acme.sh" ]] && skyblue "正在安装 acme.sh..." && curl -s https://get.acme.sh | sh >/dev/null 2>&1
    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1    
    # 与主脚本 / fanout 共用同一套 80 端口释放/恢复脚本（/root/release_80.sh、/root/restore_80.sh，
    # 状态文件 /root/.fanout-80-*）：acme 自动续期时先停掉占用 80 的服务、临时放行防火墙，
    # 完成后再恢复服务并撤回临时放行，避免续期时 80 被 nginx 等占用而失败。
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
    local reload_cmd='if command -v systemctl >/dev/null 2>&1; then systemctl reload nginx >/dev/null 2>&1; systemctl reload sing-box >/dev/null 2>&1; else rc-service nginx reload >/dev/null 2>&1 || rc-service nginx restart >/dev/null 2>&1; rc-service sing-box reload >/dev/null 2>&1 || rc-service sing-box restart >/dev/null 2>&1; fi; true'
    local save_path="/root/cert/${domain}"
    mkdir -p "$save_path"    
    skyblue "正在为 ${domain} 申请证书..."
    "$HOME/.acme.sh/acme.sh" --issue -d "$domain" --standalone --httpport 80 --force \
        --pre-hook "$release_80" --post-hook "$restore_80"
    if [ $? -eq 0 ]; then
        "$restore_80" >/dev/null 2>&1
        "$HOME/.acme.sh/acme.sh" --installcert -d "$domain" \
            --key-file "${save_path}/privkey.pem" \
            --fullchain-file "${save_path}/fullchain.pem" \
            --pre-hook "$release_80" --post-hook "$restore_80" \
            --reloadcmd "$reload_cmd"
        
        chmod 600 "${save_path}/privkey.pem"
        cert_file="${save_path}/fullchain.pem"
        key_file="${save_path}/privkey.pem"
        green "申请成功！"
        green "证书: ${cert_file}"
        green "私钥: ${key_file}"      
        "$HOME/.acme.sh/acme.sh" --upgrade --auto-upgrade >/dev/null 2>&1
    else
        "$restore_80" >/dev/null 2>&1
        red "申请失败，请检查域名解析和 80 端口"
        return 1
    fi
}

# Cloudflare DNS API 模式申请证书函数
issue_cf_dns_cert() {
    if [[ -z "$domain" ]]; then
        reading "请输入域名 (支持通配符如 *.example.com): " domain
    fi
    [[ -z "$domain" ]] && red "域名不能为空" && return 1    
    reading "请输入 Cloudflare 登录邮箱: " cf_email
    [[ -z "$cf_email" ]] && red "邮箱不能为空" && return 1    
    reading "请输入 Cloudflare Global API Key: " cf_key
    [[ -z "$cf_key" ]] && red "API Key 不能为空" && return 1      
    export CF_Email=$(echo "$cf_email" | tr -d '[:space:]')
    export CF_Key=$(echo "$cf_key" | tr -d '[:space:]')      
    manage_packages "install" "curl" "socat" "cron" "psmisc"     
    if [ ! -f "$HOME/.acme.sh/acme.sh" ]; then
        skyblue "正在安装 acme.sh..."
        curl https://get.acme.sh | sh -s email="$CF_Email" >/dev/null 2>&1
    fi      
    "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1      
    local save_path="/root/cert/${domain}"
    mkdir -p "$save_path"  
    skyblue "正在通过 DNS API 为 ${domain} 申请证书..."
    "$HOME/.acme.sh/acme.sh" --issue --dns dns_cf -d "$domain" --keylength ec-256 --force   
    if [ $? -eq 0 ]; then
        "$HOME/.acme.sh/acme.sh" --installcert -d "$domain" --ecc \
            --key-file "${save_path}/privkey.pem" \
            --fullchain-file "${save_path}/fullchain.pem"                
        chmod 600 "${save_path}/privkey.pem"
        cert_file="${save_path}/fullchain.pem"
        key_file="${save_path}/privkey.pem"        
        green "申请成功！"
        green "证书: ${cert_file}"
        green "私钥: ${key_file}"      
        "$HOME/.acme.sh/acme.sh" --upgrade --auto-upgrade >/dev/null 2>&1
    else
        red "申请失败，请检查 CF 邮箱/Key 是否正确，或 API 频率限制。"
        return 1
    fi
}

# 综合证书检查与申请 调用check_and_issue_ssl || return 1
check_and_issue_ssl() {
    local input_domain="$1"
    [[ -z "$input_domain" ]] && reading "请输入域名: " input_domain
    [[ -z "$input_domain" ]] && red "域名不能为空!" && return 1  
    domain="$input_domain"
    cert_file="/root/cert/${domain}/fullchain.pem"
    key_file="/root/cert/${domain}/privkey.pem"

    if [[ -f "$cert_file" && -f "$key_file" ]]; then
        skyblue "检测到域名 ${domain} 的证书已存在，直接使用。"
        return 0
    fi
    if [[ "$domain" == *.*.* ]]; then
        local parent_domain=$(echo "$domain" | cut -d'.' -f2-)
        local p_cert="/root/cert/${parent_domain}/fullchain.pem"
        local p_key="/root/cert/${parent_domain}/privkey.pem"

        if [[ -f "$p_cert" && -f "$p_key" ]]; then
            yellow "当前域名无证书，但检测到父域名 ${parent_domain} 已有证书。"
            reading "是否直接使用父域名证书？(y/n): " use_parent
            if [[ "$use_parent" == "y" ]]; then
                cert_file="$p_cert"
                key_file="$p_key"
                green "已选择使用 ${parent_domain} 的证书。"
                return 0
            fi
        fi
    fi
    echo -e "未检测到可用证书，请选择申请方式"
	echo -e "通过80端口申请 确保域名已解析到服务器并且已关闭代理模式"
    echo -e "1) 通过 80 端口申请 "
    echo -e "2) 通过 Cloudflare DNS API"
    reading "请输入选择 [1-2]: " ssl_choice

    case "$ssl_choice" in
        1) run_ssl_task "$domain" ;;
        2) issue_cf_dns_cert "$domain" ;;
        *) red "无效选择"; return 1 ;;
    esac
    if [[ $? -eq 0 && -f "$cert_file" ]]; then
        green "证书申请成功并已就绪！"
        return 0
    else
        red "证书申请失败，请检查日志。"
        return 1
    fi
}

add_swap() {
    clear
    purple "=== 虚拟内存 (Swap) ==="
    echo ""
    current_swap=$(free -m | awk '/Swap/ {print $2}')
    green "当前系统 Swap 容量: ${current_swap}MB"
    echo ""
    reading "请输入需要设置的 Swap 大小 (单位 MB): " swap_size
    if ! [[ "$swap_size" =~ ^[0-9]+$ ]]; then
        red "错误: 请输入有效的数字！"
        sleep 2
        return
    fi
    
    echo "正在处理中..."
    swapoff -a >/dev/null 2>&1
    rm -f /swapfile
    
    if ! fallocate -l ${swap_size}M /swapfile; then
        dd if=/dev/zero of=/swapfile bs=1M count=$swap_size status=progress
    fi
    
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    
    if ! grep -q "/swapfile" /etc/fstab; then
        echo "/swapfile none swap sw 0 0" >> /etc/fstab
    fi
    
    echo ""
    green "设置成功！当前系统内存状态："
    free -h
    echo ""
    read -n 1 -s -r -p "按任意键返回菜单..."
}

#查看内存占用排行
check_memory_usage() {
	clean_systemd_service() {
    local cmd_name="$1"
    local service_files
    service_files=$(find /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system \
        -maxdepth 2 -type f -iname "*${cmd_name}*.service" 2>/dev/null)
    if [ -z "$service_files" ]; then
        echo -e "\033[36m[*] 未检测到与 $cmd_name 相关的 systemd 服务文件。\033[0m"
        return 0
    fi
    echo -e "\033[33m[!] 检测到关联的 systemd 自启动服务文件：\033[0m"
    echo "$service_files"
    echo
    while read -r file; do
        [ -z "$file" ] && continue
        local svc_name
        svc_name=$(basename "$file")
        echo "============================================"
        echo -e "\033[35m服务分析：$svc_name\033[0m"
        echo "服务文件：$file"
        echo "--------------------------------------------"
        echo -e "\033[36m[启动命令]\033[0m"
        local exec_lines
        exec_lines=$(grep -E '^[[:space:]]*ExecStart(Pre|Post)?=' "$file" 2>/dev/null)
        if [ -n "$exec_lines" ]; then
            echo "$exec_lines" | sed 's/^/  /'
        else
            echo "  未找到 ExecStart"
        fi
        local script_paths=""
        script_paths=$(grep -E '^[[:space:]]*ExecStart(Pre|Post)?=' "$file" 2>/dev/null \
            | grep -oE '/[^[:space:]]+\.sh([[:space:]]|$)' \
            | sed 's/[[:space:]]*$//' \
            | sort -u)
        if [ -n "$script_paths" ]; then
            echo
            echo -e "\033[36m[关联启动脚本]\033[0m"
            while read -r script; do
                [ -z "$script" ] && continue
                if [ -f "$script" ]; then
                    echo -e "  \033[32m$script\033[0m"
                    local script_owner
                    script_owner=$(stat -c '%U:%G' "$script" 2>/dev/null)
                    local script_time
                    script_time=$(stat -c '%y' "$script" 2>/dev/null)
                    [ -n "$script_owner" ] && echo "    所有者: $script_owner"
                    [ -n "$script_time" ] && echo "    修改时间: $script_time"
                else
                    echo -e "  \033[31m$script（文件不存在）\033[0m"
                fi
            done <<< "$script_paths"
        fi
        echo
        echo -e "\033[36m[服务环境]\033[0m"
        local work_dir
        work_dir=$(grep -E '^[[:space:]]*WorkingDirectory=' "$file" 2>/dev/null)
        if [ -n "$work_dir" ]; then
            echo "  $work_dir"
        fi
        local env_file
        env_file=$(grep -E '^[[:space:]]*EnvironmentFile=' "$file" 2>/dev/null)
        if [ -n "$env_file" ]; then
            echo "  $env_file"
        fi
        local service_user
        service_user=$(grep -E '^[[:space:]]*User=' "$file" 2>/dev/null)
        if [ -n "$service_user" ]; then
            echo "  $service_user"
        fi
        echo
        echo -e "\033[36m[当前状态]\033[0m"
        local service_state
        service_state=$(systemctl is-active "$svc_name" 2>/dev/null)
        echo "  状态: ${service_state:-unknown}"
        local service_pid
        service_pid=$(systemctl show "$svc_name" -p MainPID --value 2>/dev/null)
        if [[ "$service_pid" =~ ^[0-9]+$ ]] && [ "$service_pid" -gt 0 ] \
            && [ -d "/proc/$service_pid" ]; then
            echo
            echo -e "\033[36m[当前运行进程]\033[0m"
            echo "  PID: $service_pid"
            local running_exe
            running_exe=$(readlink -f "/proc/$service_pid/exe" 2>/dev/null)
            if [ -n "$running_exe" ]; then
                echo "  EXE: $running_exe"
            fi
            local running_cmd
            running_cmd=$(tr '\0' ' ' < "/proc/$service_pid/cmdline" 2>/dev/null)
            if [ -n "$running_cmd" ]; then
                echo "  CMD: $running_cmd"
            fi
        fi
        echo
        echo -e "\033[36m[可能的创建脚本]\033[0m"
        local creator_found=0
        local search_name="$svc_name"
        local search_path="$file"
        local search_dirs=(
            /usr/local/bin
            /usr/local/sbin
            /usr/bin
            /usr/sbin
            /opt
            /etc
            /root
            /tmp
        )
        for search_dir in "${search_dirs[@]}"; do
            [ -d "$search_dir" ] || continue
            while read -r creator; do
                [ -z "$creator" ] && continue
                [ "$creator" = "$file" ] && continue
                if [ -f "$creator" ]; then
                    echo -e "  \033[32m发现可能创建脚本: $creator\033[0m"
                    grep -nE "$search_name|$search_path" "$creator" 2>/dev/null \
                        | head -n 5 \
                        | sed 's/^/    /'
                    creator_found=1
                fi
            done < <(
                find "$search_dir" -type f \
                    \( -name "*.sh" -o -name "*.bash" -o -name "*.service" \) \
                    -readable 2>/dev/null \
                    | head -n 3000
            )
        done
        if [ "$creator_found" -eq 0 ]; then
            echo "  未找到明确的创建脚本。"
            echo "  （systemd 本身不会记录 service 文件最初由哪个脚本创建）"
        fi
        echo
        echo -e "\033[36m[systemd 完整配置]\033[0m"
        systemctl cat "$svc_name" 2>/dev/null
        echo
        echo "============================================"
        echo
    done <<< "$service_files"
    read -p "是否同步停止、删除这些服务文件并重载 systemd？[y/N]: " confirm_svc
    if [[ "$confirm_svc" =~ ^[Yy]$ ]]; then
        echo "$service_files" | while read -r file; do
            [ -z "$file" ] && continue
            local svc_name
            svc_name=$(basename "$file")
            systemctl stop "$svc_name" 2>/dev/null
            systemctl disable "$svc_name" 2>/dev/null
            rm -f "$file"
            echo -e "\033[32m[+] 已清理服务文件: $file\033[0m"
        done
        systemctl daemon-reload
        echo -e "\033[32m[+] 已成功重载 systemd 配置 (daemon-reload)。\033[0m"
    fi
}

    while true; do
        clear
        echo -e "\033[35m=== 系统内存使用概况 ===\033[0m"
        local mem_total=$(free -m | awk '/Mem:/ {print $2}')
        local mem_used=$(free -m | awk '/Mem:/ {print $3}')
        local swap_total=$(free -m | awk '/Swap:/ {print $2}')
        local swap_used=$(free -m | awk '/Swap:/ {print $3}')
        local disk_info=$(df -h / | awk 'NR==2 {print $2, $3, $5}')
        local disk_total=$(echo $disk_info | awk '{print $1}')
        local disk_used=$(echo $disk_info | awk '{print $2}')
        local disk_perc=$(echo $disk_info | awk '{print $3}')
        
        echo -e "\033[31m物理内存: ${mem_used}MB / ${mem_total}MB\033[0m"
        echo -e "\033[31m虚拟内存: ${mem_used_swap:-$swap_used}MB / ${swap_total}MB\033[0m"
        echo -e "\033[31m硬盘占用: ${disk_used} / ${disk_total} (${disk_perc})\033[0m"
        
        echo "--------------------------------------------"
        echo -e "\033[35m=== 进程内存占用排行 (Top 30) ===\033[0m"
        echo -e "序号  程序名称           内存占用   PID"
        echo "--------------------------------------------"
        
        local -a pids
        local -a cmds
        local i=1
        
        while read -r pid rss raw_cmd; do
            local mem_mb=$(awk "BEGIN {printf \"%.1f\", $rss/1024}")
            local short_cmd=$raw_cmd
            if [[ ! "$short_cmd" =~ ^\[.*\]$ ]]; then
                short_cmd="${short_cmd##*/}"
            fi
            
            pids[$i]=$pid
            cmds[$i]=$short_cmd
            
            local mem_str="${mem_mb}MB"
            local display_cmd="${short_cmd:0:16}"
            
            printf "%-5s \033[32m%-18s\033[0m %-10s %-8s\n" "${i})" "$display_cmd" "$mem_str" "$pid"
            ((i++))
        done < <(ps aux --sort=-rss | awk 'NR>1 {print $2, $6, $11}' | head -n 30)

        echo "--------------------------------------------"
        echo ""
        
        read -p "请输入对应数字进行操作 (输入 0 退出当前页): " choice
        
        if [[ "$choice" == "0" ]]; then
            break
        elif [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 ]] && [[ "$choice" -lt "$i" ]]; then
            local target_pid="${pids[$choice]}"
            local target_cmd="${cmds[$choice]}"
            local exe_path=$(readlink -f /proc/$target_pid/exe 2>/dev/null)
            
            echo ""
            echo "您选中了进程: $target_cmd (PID: $target_pid)"
            if [ -n "$exe_path" ]; then
                echo -e "物理文件路径: \033[33m$exe_path\033[0m"
            else
                echo -e "物理文件路径: \033[31m无法获取 (可能是内核进程或权限不足)\033[0m"
            fi
            echo ""
            echo "请选择操作:"
            echo "  1) 仅强制结束进程 (释放内存，安全)"
            echo "  2) 结束进程，删除源文件 + 清理自启服务文件"
            if [ -x "$(command -v apt)" ]; then
                echo "  3) 尝试通过 apt 彻底卸载 + 清理残留自启文件"
            elif [ -x "$(command -v yum)" ]; then
                echo "  3) 尝试通过 yum 彻底卸载 + 清理残留自启文件"
            fi
            echo "  0) 取消并返回"
            read -p "请输入操作序号: " sub_choice
            
            case "$sub_choice" in
                1)
                    kill -9 "$target_pid" 2>/dev/null
                    echo -e "\033[32m[+] 进程已结束。\033[0m"
                    ;;
                2)
                    if [ -z "$exe_path" ]; then
                        echo -e "\033[31m[-] 找不到源文件，无法删除。\033[0m"
                    else
                        read -p "【危险】确定彻底删除 $exe_path 吗？[y/N]: " confirm_del
                        if [[ "$confirm_del" =~ ^[Yy]$ ]]; then
                            kill -9 "$target_pid" 2>/dev/null
                            rm -rf "$exe_path"
                            echo -e "\033[32m[+] 进程已结束，主程序文件已被彻底删除。\033[0m"
                            
                            # 执行 systemd 检查与清理
                            clean_systemd_service "$target_cmd"
                        else
                            echo "已取消删除。"
                        fi
                    fi
                    ;;
                3)
                    if [ -z "$exe_path" ]; then
                        echo -e "\033[31m[-] 找不到源文件路径，无法匹配包管理器。\033[0m"
                    else
                        read -p "确定要尝试卸载该程序吗？ [y/N]: " confirm_pkg
                        if [[ "$confirm_pkg" =~ ^[Yy]$ ]]; then
                            kill -9 "$target_pid" 2>/dev/null
                            if [ -x "$(command -v apt)" ]; then
                                pkg_name=$(dpkg -S "$exe_path" 2>/dev/null | awk -F: '{print $1}')
                                if [ -n "$pkg_name" ]; then
                                    echo -e "找到归属软件包: \033[33m$pkg_name\033[0m，开始卸载..."
                                    apt-get purge -y "$pkg_name"
                                    apt-get autoremove -y
                                    echo -e "\033[32m[+] 包管理器卸载完成。\033[0m"
                                else
                                    echo -e "\033[31m[-] 该文件未通过 apt 安装，无法通过 apt 卸载。\033[0m"
                                fi
                            elif [ -x "$(command -v yum)" ]; then
                                pkg_name=$(rpm -qf "$exe_path" 2>/dev/null)
                                if [[ ! "$pkg_name" =~ "is not owned" ]] && [ -n "$pkg_name" ]; then
                                    echo -e "找到归属软件包: \033[33m$pkg_name\033[0m，开始卸载..."
                                    yum remove -y "$pkg_name"
                                    echo -e "\033[32m[+] 包管理器卸载完成。\033[0m"
                                else
                                    echo -e "\033[31m[-] 该文件未通过 yum 安装，无法通过 yum 卸载。\033[0m"
                                fi
                            fi
                            
                            clean_systemd_service "$target_cmd"
                        else
                            echo "已取消卸载。"
                        fi
                    fi
                    ;;
                0|*)
                    echo "已取消操作。"
                    ;;
            esac
            
            echo "1秒后自动刷新页面..."
            sleep 1
        else
            echo -e "\033[31m无效的输入！\033[0m"
            sleep 1
        fi
    done
}
#直接退出ssh以后 5分钟结束孤儿进程
Configure_ssh_cleanup() {
    local ssh_config="/etc/ssh/sshd_config"
    local backup="/etc/ssh/sshd_config.bak.$(date +%Y%m%d_%H%M%S)"
    cp -a "$ssh_config" "$backup" || return 1
    sed -i \
        -e '/^[[:space:]]*ClientAliveInterval[[:space:]]/d' \
        -e '/^[[:space:]]*ClientAliveCountMax[[:space:]]/d' \
        "$ssh_config"
    printf '\nClientAliveInterval 60\nClientAliveCountMax 5\n' >> "$ssh_config"
    if ! sshd -t 2>/dev/null; then
        cp -af "$backup" "$ssh_config"
        return 1
    fi
    if systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; then
        return 0
    fi
    return 1
}

clean_system() {
    clear
    purple "=== 系统清理 ==="
    echo ""
    yellow "正在识别系统包管理器并清理，请稍候..."
    echo ""
    green "1. 正在清理系统日志 (Journal)..."
    journalctl --vacuum-time=1s >/dev/null 2>&1
    journalctl --vacuum-size=50M >/dev/null 2>&1
    if command -v apt &>/dev/null; then
        green "2. 正在清理 Debian/Ubuntu 冗余组件..."
        apt autoremove --purge -y >/dev/null 2>&1
        apt clean -y >/dev/null 2>&1
        apt autoclean -y >/dev/null 2>&1
        apt remove --purge $(dpkg -l | awk '/^rc/ {print $2}') -y >/dev/null 2>&1
        green "3. 正在移除旧内核..."
        apt remove --purge $(dpkg -l | awk '/^ii linux-(image|headers)-[^ ]+/{print $2}' | grep -v $(uname -r | sed 's/-.*//') | xargs) -y >/dev/null 2>&1

    elif command -v yum &>/dev/null; then
        green "2. 正在清理 CentOS/RHEL 冗余组件..."
        yum autoremove -y >/dev/null 2>&1
        yum clean all >/dev/null 2>&1
        green "3. 正在移除旧内核..."
        yum remove $(rpm -q kernel | grep -v $(uname -r)) -y >/dev/null 2>&1

    elif command -v dnf &>/dev/null; then
        green "2. 正在清理 Fedora/New CentOS 冗余组件..."
        dnf autoremove -y >/dev/null 2>&1
        dnf clean all >/dev/null 2>&1
        green "3. 正在移除旧内核..."
        dnf remove $(rpm -q kernel | grep -v $(uname -r)) -y >/dev/null 2>&1

    elif command -v apk &>/dev/null; then
        green "2. 正在清理 Alpine 冗余组件..."
        apk autoremove -y >/dev/null 2>&1
        apk clean >/dev/null 2>&1
        green "3. 正在移除旧内核..."
        apk del $(apk info -vv | grep -E 'linux-[0-9]' | grep -v $(uname -r) | awk '{print $1}') -y >/dev/null 2>&1
    else
        red "未检测到支持的包管理器，清理跳过。"
    fi

    echo ""
    green "系统清理完成！"
    echo ""
    read -n 1 -s -r -p "按任意键返回菜单..."
}
#s-ui面板
sui_panel_menu() {
    while true; do
        clear
        purple "=== sui 面板==="
        echo "--------------"
        green  "1. 安装 sui 面板"
        red    "2. 卸载 sui 面板"
        echo "--------------"
        purple "0. 返回上一级菜单"
        reading "请输入选择 [0-2]: " sub_choice
		case $sub_choice in
                  1)
                    bash <(curl -Ls https://raw.githubusercontent.com/alireza0/s-ui/master/install.sh)
                    read -n 1 -s -r -p "按任意键继续..."
					;;
                  2)
                    systemctl disable sing-box --now
                    systemctl disable s-ui --now

                    rm -f /etc/systemd/system/s-ui.service
                    systemctl daemon-reload

                    rm -fr /usr/local/s-ui
                    clear
                    echo -e "${green}sui面板已卸载${re}"
                    break_end
                    ;;
            0) break ;;
        esac
    done
}

# 3x-ui面板
xui_panel_menu() {
    while true; do
        clear
        purple "=== 3x-ui 面板 ==="
        echo "--------------"
        green  "1. 安装 3x-ui "
        red    "2. 卸载 3x-ui "
        echo "--------------"
        purple "0. 返回上一级菜单"
        echo "--------------"
        reading "请输入选择 [0-2]: " sub_choice
        case $sub_choice in
            1)
                yellow "正在获取 3x-ui 安装脚本..."
                bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)
                echo ""
                read -n 1 -s -r -p "按任意键继续..."
                ;;
            2)
                yellow "正在卸载 3x-ui 并清理所有数据..."
                systemctl stop x-ui >/dev/null 2>&1
                systemctl disable x-ui >/dev/null 2>&1
                rm -f /etc/systemd/system/x-ui.service
                systemctl daemon-reload
                rm -rf /usr/local/x-ui
                rm -f /usr/bin/x-ui

                clear
                green "3x-ui 面板已卸载。"
                sleep 2
                break # 卸载完成返回上一级
                ;;
            0) 
                break 
                ;;
            *)
                red "无效输入，请输入 0-2"
                sleep 1
                ;;
        esac
    done
}

cloudreve_menu() {
    while true; do
        clear
        purple "=== Cloudreve 云盘 ==="
        echo "--------------"
        green  "1. 安装 Cloudreve "
		green  "2. 配置域名访问 "
        red    "3. 卸载 Cloudreve "
        echo "--------------"
        purple "0. 返回上一级菜单"
        reading "请输入选择 [0-2]: " cr_choice
        case $cr_choice in
            1)
                yellow "正在获取最新版本号..."
                new_version=$(curl -s https://api.github.com/repos/cloudreve/Cloudreve/releases/latest | grep tag_name | cut -d '"' -f 4)               
                if [ -z "$new_version" ]; then
                    red "获取版本号失败，请检查网络！"
                    sleep 2 ; break
                fi             
                arch=$(uname -m)
                [[ "$arch" == "x86_64" ]] && pkg="cloudreve_${new_version}_linux_amd64.tar.gz"
                [[ "$arch" == "aarch64" ]] && pkg="cloudreve_${new_version}_linux_arm64.tar.gz"
                mkdir -p /usr/local/cloudreve
                cd /usr/local/cloudreve             
                yellow "正在下载并解压 ${new_version}..."
                wget -q --show-progress "https://github.com/cloudreve/Cloudreve/releases/download/${new_version}/${pkg}"
                tar -zxf ${pkg} && chmod +x cloudreve
                rm -f ${pkg}
                cat > /etc/systemd/system/cloudreve.service <<EOF
[Unit]
Description=Cloudreve
After=network.target

[Service]
WorkingDirectory=/usr/local/cloudreve
ExecStart=/usr/local/cloudreve/cloudreve
Restart=on-abnormal

[Install]
WantedBy=multi-user.target
EOF
                systemctl daemon-reload
                systemctl enable cloudreve --now >/dev/null 2>&1            
                clear
                green "Cloudreve 安装并启动成功！"
                echo "------------------------------------------------"
                green "访问地址: http://$(curl -s ipv4.icanhazip.com):5212"
                echo "------------------------------------------------"
                read -n 1 -s -r -p "按任意键返回菜单..."
                ;;
			2)
                clear
                purple "=== 配置 Cloudreve 域名及 SSL === "
                yellow "注意：请确保域名已解析到此 IP！"
                echo ""
                check_and_issue_ssl
                if [ $? -ne 0 ]; then
                    red "证书申请环节出错，无法继续配置 HTTPS。"
                    sleep 2 ; continue
                fi               
                domain_name="$domain"
				local cl_conf="/usr/local/cloudreve/data/conf.ini"          
                if [ -f "$cl_conf" ]; then
                    if grep -q "Listen =" "$cl_conf"; then
                        sed -i 's/Listen =.*/Listen = 127.0.0.1:5212/' "$cl_conf"
                    else
                        echo -e "\n[System]\nListen = 127.0.0.1:5212" >> "$cl_conf"
                    fi
                    systemctl restart cloudreve
                else
                    red "未找到 Cloudreve 配置文件 $cl_conf，请先安装！"
                    sleep 2 && continue
                fi
                if ! command -v nginx &>/dev/null; then
                    yellow "正在安装 Nginx..."
                    manage_packages "install" "nginx"
                fi
                local conf_file="/etc/nginx/conf.d/cloudreve.conf"
                if [ -d "/etc/nginx/sites-available" ]; then
                    conf_file="/etc/nginx/sites-available/cloudreve.conf"
                    local symlink="/etc/nginx/sites-enabled/cloudreve.conf"
                fi
                cat > "$conf_file" <<EOF
server {
    listen 80;
    server_name $domain_name;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    server_name $domain_name;

    ssl_certificate $cert_file;
    ssl_certificate_key $key_file;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384;

    location / {
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_redirect off;
        proxy_pass http://127.0.0.1:5212;

        client_max_body_size 1024m;

		proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
EOF
                if [ -n "$symlink" ]; then
                    ln -sf "$conf_file" "$symlink"
                fi
                yellow "正在校验 Nginx 配置并重启..."
                if nginx -t >/dev/null 2>&1; then
                    systemctl restart nginx
                    green "HTTPS 域名访问配置成功！"
                    echo "------------------------------------------------"
                    green "访问地址: https://$domain_name"
                    echo "------------------------------------------------"
                else
                    red "Nginx 配置检测失败，请检查端口占用或配置文件。"
                fi
                read -n 1 -s -r -p "按任意键返回菜单..."
                ;;
            3)
                yellow "正在卸载并清理所有数据..."
                systemctl disable cloudreve --now >/dev/null 2>&1
                rm -f /etc/systemd/system/cloudreve.service
                systemctl daemon-reload
                rm -f /etc/nginx/sites-available/cloudreve.conf
                rm -f /etc/nginx/sites-enabled/cloudreve.conf
                rm -f /etc/nginx/conf.d/cloudreve.conf
                if nginx -t >/dev/null 2>&1; then
                    systemctl restart nginx >/dev/null 2>&1
                fi
                rm -rf /usr/local/cloudreve                     
                green "Cloudreve 已卸载"
                sleep 2
                break 
                ;;
            0) break ;;
        esac
    done
}

# File Browser 网盘
filebrowser_menu() {
    while true; do
        clear
        purple "=== File Browser 网盘管理 ==="
        echo "--------------"
        green  "1. 安装 File Browser"
        green  "2. 配置域名访问"
        red    "3. 卸载 File Browser"
        echo "--------------"
        purple "0. 返回上一级菜单"
        echo "--------------"
        reading "请输入选择 [0-3]: " fb_choice

        case $fb_choice in
            1)
                clear
                purple "=== 安装 File Browser ==="
                systemctl stop filebrowser >/dev/null 2>&1
                rm -rf /usr/local/filebrowser
                mkdir -p /usr/local/filebrowser
                yellow "正在执行官方安装脚本..."
                curl -fsSL https://raw.githubusercontent.com/filebrowser/get/master/get.sh | bash
                yellow "正在创建管理员账号 ..."          
                filebrowser -d /usr/local/filebrowser/filebrowser.db config init >/dev/null 2>&1
                filebrowser -d /usr/local/filebrowser/filebrowser.db config set --address 0.0.0.0 --port 8080 >/dev/null 2>&1
                filebrowser -d /usr/local/filebrowser/filebrowser.db users add admin admin12345678 --perm.admin >/dev/null 2>&1
                cat > /etc/systemd/system/filebrowser.service <<EOF
[Unit]
Description=File Browser
After=network.target

[Service]
User=root
WorkingDirectory=/usr/local/filebrowser
ExecStart=/usr/local/bin/filebrowser -d /usr/local/filebrowser/filebrowser.db
Restart=on-abnormal

[Install]
WantedBy=multi-user.target
EOF
                systemctl daemon-reload
                systemctl enable filebrowser --now
                
                echo ""
                if systemctl is-active --quiet filebrowser; then
                    green "================================================"
                    green "      File Browser 安装成功！"
                    green "================================================"
                    green "访问地址: http://$(curl -s ipv4.icanhazip.com):8080"
                    yellow "管理员账号: admin"
                    yellow "初始密码: admin12345678"
                    green "================================================"
                else
                    red "服务启动失败，请检查端口 8080 是否被占用。"
                fi
                
                read -n 1 -s -r -p "按任意键返回菜单..."
                ;;
            2)
                clear
                purple "=== 配置 File Browser 域名 SSL ==="
                check_and_issue_ssl
                [[ $? -ne 0 ]] && sleep 2 && continue
                domain_name="$domain"
                cat > /etc/systemd/system/filebrowser.service <<EOF
[Unit]
Description=File Browser
After=network.target

[Service]
User=root
WorkingDirectory=/usr/local/filebrowser
ExecStart=/usr/local/bin/filebrowser -d /usr/local/filebrowser/filebrowser.db --address 127.0.0.1 --port 8080
Restart=on-abnormal

[Install]
WantedBy=multi-user.target
EOF
                systemctl daemon-reload
                systemctl restart filebrowser
                local conf_file="/etc/nginx/conf.d/filebrowser.conf"
                [[ -d "/etc/nginx/sites-available" ]] && conf_file="/etc/nginx/sites-available/filebrowser.conf"
                cat > "$conf_file" <<EOF
server {
    listen 80;
    server_name $domain_name;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    http2 on;
    server_name $domain_name;

    ssl_certificate $cert_file;
    ssl_certificate_key $key_file;

    client_max_body_size 1024m;

    location / {
        proxy_pass http://127.0.0.1:8080;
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
                [[ -d "/etc/nginx/sites-enabled" ]] && ln -sf "$conf_file" "/etc/nginx/sites-enabled/"
                
                if nginx -t; then
                    systemctl restart nginx
                    echo "------------------------------------------------"
                    green "访问地址: https://$domain_name"
                    echo "------------------------------------------------"
                else
                    red "Nginx 配置错误，请检查！"
                fi
                read -n 1 -s -r -p "按任意键返回..."
                ;;
            3)
                yellow "正在彻底卸载 File Browser..."
                systemctl disable filebrowser --now >/dev/null 2>&1
                rm -f /etc/systemd/system/filebrowser.service
                rm -f /usr/local/bin/filebrowser
                rm -rf /usr/local/filebrowser
                # 清理 Nginx
                rm -f /etc/nginx/conf.d/filebrowser.conf
                rm -f /etc/nginx/sites-available/filebrowser.conf
                rm -f /etc/nginx/sites-enabled/filebrowser.conf
                systemctl restart nginx >/dev/null 2>&1
                green "卸载完成"
                sleep 2 ; break
                ;;
            0) break ;;
        esac
    done
}


# --- 主菜单与逻辑循环 ---
while true; do
   clear
   echo ""
   green "1. 虚拟内存"
   green "2. 内存占用"
   green "3. 系统清理"
   green "4. S-UI面板"
   green "5. 3X-UI面板"
   green "6. Cloudreve云盘"
   green "7. FileBrowser网盘"
   green "8. 切换优先ipv4/ipv6"
   green "9. fanout"
   green "10. 三网回程测试"
   green "11. 其他ipv6隧道"
   green "12. journald内存占用修改"
   green "13. 自动结束ssh孤儿进程"
   green "14. 影视播放器（弹幕+网页版）"
   echo  "==============="
   red "0. 退出脚本"
   echo "==========="
   reading "请输入选择: " choice
   echo ""

   case $choice in
        1)
            add_swap
            ;;
		2)
            check_memory_usage
            ;;
        3)
            clean_system
            ;;
        4)
            sui_panel_menu
            ;;
		5)
            xui_panel_menu
            ;;
        6)
            cloudreve_menu
            ;;
		7)
            filebrowser_menu
            ;;
		8)
            clear
            GAI_CONF="/etc/gai.conf"

            echo ""
            if grep -qE '^\s*precedence\s+::ffff:0:0/96\s+100' "$GAI_CONF" 2>/dev/null; then
                echo "当前网络优先级设置: IPv4 优先"
            else
                echo "当前网络优先级设置: IPv6 优先"
            fi
            echo "------------------------"

            echo ""
            echo "切换的网络优先级"
            echo "------------------------"
            echo "1. IPv4 优先          2. IPv6 优先      3. 禁用 IPv6"
            echo "------------------------"
            read -p "选择优先的网络: " choice

            case $choice in
                1)
                    [ ! -f "${GAI_CONF}.bak" ] && cp "$GAI_CONF" "${GAI_CONF}.bak" 2>/dev/null
                    [ ! -f "$GAI_CONF" ] && touch "$GAI_CONF"
                    sed -i '/^\s*precedence\s\+::ffff:0:0\/96/d' "$GAI_CONF"
                    echo "precedence ::ffff:0:0/96  100" >> "$GAI_CONF"
                                       
                    v6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
                    if [ "$v6_disabled" -eq 1 ]; then
                        echo -e "\n${yellow}IPv6 已禁用，是否需要开启？[Y/N]${re}"
                        read -p "是否需要开启？[Y/N]" choice
                        if [[ "$choice" =~ [Yy] ]]; then
                            sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1
                            sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
                            sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1
                
                            sed -i '/net.ipv6.conf.all.disable_ipv6/d' /etc/sysctl.conf
                            sed -i '/net.ipv6.conf.default.disable_ipv6/d' /etc/sysctl.conf
                            sed -i '/net.ipv6.conf.lo.disable_ipv6/d' /etc/sysctl.conf

                            {
                                echo "net.ipv6.conf.all.disable_ipv6 = 0"
                                echo "net.ipv6.conf.default.disable_ipv6 = 0"
                                echo "net.ipv6.conf.lo.disable_ipv6 = 0"
                            } >> /etc/sysctl.conf

                            sysctl -p >/dev/null 2>&1
                        fi
                    fi
                    echo -e "\n${green}已切换为 IPv4 优先(IPv6 仍然可用，只是优先级降低)${re}\n"
                    ;;
                2)
                    [ ! -f "${GAI_CONF}.bak" ] && cp "$GAI_CONF" "${GAI_CONF}.bak" 2>/dev/null
                    [ ! -f "$GAI_CONF" ] && touch "$GAI_CONF"
                    # 移除 IPv4 优先规则即可恢复默认 IPv6 优先
                    sed -i '/^\s*precedence\s\+::ffff:0:0\/96/d' "$GAI_CONF"
                    sysctl -w net.ipv6.conf.all.disable_ipv6=0 > /dev/null 2>&1
                    echo -e "\n${green}已切换为 IPv6 优先(IPv4 仍然可用，只是优先级降低)${re}\n"
                    ;;
                3)
                    sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
                    sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
                    sysctl -w net.ipv6.conf.lo.disable_ipv6=1 >/dev/null 2>&1

                    sed -i '/net.ipv6.conf.all.disable_ipv6/d' /etc/sysctl.conf
                    sed -i '/net.ipv6.conf.default.disable_ipv6/d' /etc/sysctl.conf
                    sed -i '/net.ipv6.conf.lo.disable_ipv6/d' /etc/sysctl.conf

                    {
                        echo "net.ipv6.conf.all.disable_ipv6 = 1"
                        echo "net.ipv6.conf.default.disable_ipv6 = 1"
                        echo "net.ipv6.conf.lo.disable_ipv6 = 1"
                    } >> /etc/sysctl.conf

                    sysctl -p >/dev/null 2>&1
                    sed -i '/^\s*precedence\s\+::ffff:0:0\/96/d' "$GAI_CONF" 2>/dev/null
                    echo -e "\n${yellow}✓ IPv6 已在系统层禁用${re}\n"
                    ;;
                *)
                    echo "无效的选择"
                    ;;
            esac
            ;;
		9) 
		    bash <(curl -fsSL https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/fanout/install.sh)
		    echo ""
		    echo "----------------------------------------"
		    read -p "安装已完成，快捷命令f已创建, 按回车键返回主菜单..."
		    ;;
		10) 
		    bash <(curl -fsSL https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh)
		    ;;
		11) 
		    bash <(curl -fsSL https://raw.githubusercontent.com/hyp3699/sssssssssssiiii/main/scripts/Tunnel-tongyong.sh)
		    ;;

		12)
    read -p "请输入 journald 日志限制大小 (例如 16M, 32M) [默认 16M]: " size
    size=${size:-16M}
    read -p "请输入 journald 内存限制大小 (例如 32M, 64M) [默认 64M]: " mem
    mem=${mem:-64M}
    sudo mkdir -p /etc/systemd/journald.conf.d/
    sudo tee /etc/systemd/journald.conf.d/limit.conf > /dev/null <<EOF
[Journal]
RuntimeMaxUse=$size
SystemMaxUse=$size
EOF
    sudo mkdir -p /etc/systemd/system/systemd-journald.service.d/
    sudo tee /etc/systemd/system/systemd-journald.service.d/memory.conf > /dev/null <<EOF
[Service]
MemoryMax=$mem
EOF
    sudo systemctl daemon-reload
    sudo systemctl restart systemd-journald
    sudo journalctl --vacuum-size="$size"
    echo
    echo "[✔] journald 优化完成"
    echo "[✔] 运行时日志限制: $size"
    echo "[✔] 磁盘日志限制: $size"
    echo "[✔] journald RAM 限制: $mem"
    echo
    sudo systemctl show systemd-journald \
        -p MemoryCurrent \
        -p MemoryMax
    echo
    sudo journalctl --disk-usage
    ;;
	    13) 
		    Configure_ssh_cleanup
		    ;;
		14)
		    if [ -x /usr/local/bin/ys ]; then
		        ys
		    else
		        bash <(curl -fsSL "https://raw.githubusercontent.com/hyp3699/kknnuonmkk/main/filer/danmu/ys.sh?t=$(date +%s)")
		    fi
		    ;;
        0)
            echo "退出脚本"
            exit 0
            ;;
        *)
            red "请输入正确的数字"
            sleep 1
            ;;
   esac
done

