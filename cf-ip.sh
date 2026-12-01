#!/usr/bin/env bash
# 服务器工具: 开启 BBR / 新增域名解析 / 更改域名解析 (Cloudflare) / 改完解析后可同步修改服务器出口 IP

G=$'\033[32m'   # 绿色
R=$'\033[31m'   # 红色
N=$'\033[0m'    # 恢复默认

EMAIL="" KEY="" RES="" IPS=() NICS=()

err()     { echo "${R}错误: $*${N}" >&2; return 1; }
confirm() { local a; read -rp "$1 [y/N]: " a; [[ $a == [yY] ]]; }
# 判断第一个参数是否在后面的列表中（忽略大小写）
in_list() { local x=$1; shift; printf '%s\n' "$@" | grep -qixF -- "$x"; }

load_ips() {
    IPS=() NICS=()
    local v nic addr
    for v in -4 -6; do
        while read -r nic addr; do
            NICS+=("$nic"); IPS+=("$addr")
        done < <(ip -o "$v" addr show scope global | awk '{split($4,a,"/"); print $2, a[1]}')
    done
}

# 显示 IP 列表，参数中的 IP 标绿
show_ips() {
    local i
    echo "当前服务器ip地址列表"
    (( ${#IPS[@]} )) || echo "未检测到 IP 地址"
    for i in "${!IPS[@]}"; do
        if in_list "${IPS[$i]}" "$@"; then
            echo "$((i+1)). ${NICS[$i]}  ${G}${IPS[$i]}  (当前解析)${N}"
        else
            echo "$((i+1)). ${NICS[$i]}  ${IPS[$i]}"
        fi
    done
}

# ---------- 1. BBR ----------
enable_bbr() {
    local conf=/etc/sysctl.d/99-bbr.conf
    [[ $EUID -eq 0 ]] || { err "开启 BBR 需要 root 权限"; return 1; }
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
        echo "${G}BBR 已经是开启状态${N}"
    fi
    modprobe tcp_bbr 2>/dev/null
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        err "当前系统不支持 BBR（需要内核 4.9 以上，部分 OpenVZ/LXC 机器无法开启）。内核: $(uname -r)"
        return 1
    fi
    mkdir -p /etc/sysctl.d
    # 注释掉 sysctl.conf 中的同名旧配置，避免重启后被覆盖（原文件备份为 .bak）
    if [[ -f /etc/sysctl.conf ]]; then
        sed -i.bak -E 's/^[[:space:]]*(net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control)[[:space:]]*=/#&/' /etc/sysctl.conf
    fi
    printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > "$conf"
    sysctl -p "$conf" >/dev/null 2>&1
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
        echo "${G}BBR 开启成功${N}（队列算法: $(sysctl -n net.core.default_qdisc 2>/dev/null)）"
    else
        rm -f "$conf"
        err "BBR 开启失败，当前系统可能不允许修改内核参数"
    fi
}

# ---------- 公共函数 ----------
need_tools() {
    command -v curl >/dev/null || { err "请先安装 curl"; return 1; }
    command -v jq >/dev/null && return 0
    echo "正在安装 jq ..."
    if command -v apt-get >/dev/null; then apt-get update -qq; apt-get install -y -qq jq
    elif command -v dnf >/dev/null; then dnf install -y -q jq
    elif command -v yum >/dev/null; then yum install -y -q jq
    elif command -v apk >/dev/null; then apk add -q jq
    fi
    command -v jq >/dev/null || err "jq 安装失败，请手动安装"
}

input_domain() {
    read -rp "$1: " domain
    domain=$(echo "$domain" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    domain=${domain%.}
    [[ $domain =~ ^[^/?\&#:]+\.[^/?\&#:]+$ ]] || err "域名格式不正确"
}

resolve() {
    curl -sS --max-time 10 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=$1&type=$2" |
        jq -r --argjson t "$3" '.Answer[]? | select(.type==$t) | .data'
}

# 按序号选择 IP，结果存入 new_ip 和 type
choose_ip() {
    local n
    echo
    show_ips "$@"
    (( ${#IPS[@]} )) || return 1
    while true; do
        read -rp "请输入 IP 的序号（0 返回菜单）: " n || return 1
        [[ $n == 0 ]] && return 1
        [[ $n =~ ^[1-9][0-9]*$ ]] && (( n <= ${#IPS[@]} )) && break
        echo "序号无效，请重新输入"
    done
    new_ip=${IPS[$((n-1))]}
    if [[ $new_ip == *:* ]]; then type=AAAA; else type=A; fi
    echo "已选择: $new_ip"
}

# 调用 Cloudflare API，结果存入 RES
api() {
    local method=$1 path=$2 data=$3
    RES=$(curl -sS --max-time 20 -X "$method" \
        "https://api.cloudflare.com/client/v4$path" \
        -H @<(printf 'X-Auth-Email: %s\nX-Auth-Key: %s\n' "$EMAIL" "$KEY") \
        -H 'Content-Type: application/json' \
        ${data:+--data "$data"}) || { err "请求 Cloudflare 失败"; return 1; }
    [[ $(jq -r '.success' <<<"$RES" 2>/dev/null) == true ]] && return 0
    err "Cloudflare 返回: $(jq -r '[.errors[]?.message] | join("; ")' <<<"$RES" 2>/dev/null)"
}

# 登录一次，本次运行期间记住（不写入文件）
login() {
    [[ -n $EMAIL && -n $KEY ]] && return 0
    echo
    read -rp "请输入 Cloudflare 邮箱: " EMAIL
    read -rsp "请输入 Global API Key（输入时不显示）: " KEY
    echo
    EMAIL=$(echo "$EMAIL" | tr -d '[:space:]')
    KEY=$(echo "$KEY" | tr -d '[:space:]')
    if [[ -n $EMAIL && -n $KEY ]] && api GET "/zones?per_page=5"; then
        return 0
    fi
    EMAIL="" KEY=""
    err "账号验证失败"
}

find_zone() {
    local zone=$domain
    zone_id=""
    while [[ $zone == *.* ]]; do
        api GET "/zones?name=$zone" || return 1
        zone_id=$(jq -r '.result[0].id // empty' <<<"$RES")
        [[ -n $zone_id ]] && return 0
        zone=${zone#*.}
    done
    err "该账号下找不到域名 $domain"
}

# 读取该域名的 A / AAAA / CNAME 记录
get_records() {
    api GET "/zones/$zone_id/dns_records?name=$domain&per_page=100" || return 1
    mapfile -t records < <(jq -r '.result[] | select(.type=="A" or .type=="AAAA" or .type=="CNAME")
        | "\(.id) \(.type) \(.content) \(.proxied)"' <<<"$RES")
}

# 自查：重新从 Cloudflare 读取记录，内容必须等于期望 IP（$1=记录ID $2=期望IP）
verify_dns() {
    local got
    api GET "/zones/$zone_id/dns_records/$1" || return 1
    got=$(jq -r '.result.content // empty' <<<"$RES")
    if [[ ${got,,} != "${2,,}" ]]; then
        err "自查失败: Cloudflare 上记录内容为 '${got:-空}'，不是 $2，已停止后续操作"
        return 1
    fi
}

create_record() {
    local proxied=false body rid
    confirm "是否开启小黄云代理？" && proxied=true
    confirm "确认新增 $domain -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg t "$type" --arg n "$domain" --arg c "$new_ip" --argjson p "$proxied" \
        '{type:$t, name:$n, content:$c, ttl:1, proxied:$p}')
    api POST "/zones/$zone_id/dns_records" "$body" || return 1
    rid=$(jq -r '.result.id // empty' <<<"$RES")
    [[ -n $rid ]] || { err "自查失败: Cloudflare 没有返回新记录 ID"; return 1; }
    verify_dns "$rid" "$new_ip" || return 1
    echo "新增成功: $domain -> ${G}${new_ip}${N} （代理: $proxied）"
    dns_done=1
}

# ---------- 2. 新增解析 ----------
add_record() {
    local domain new_ip type zone_id records=() row rtype content dns_done=0
    need_tools || return 1
    input_domain "请输入要新增解析的域名（完整域名，如 www.example.com）" || return 1
    choose_ip || return 0
    login || return 1
    find_zone || return 1
    get_records || return 1
    for row in "${records[@]}"; do
        read -r _ rtype content _ <<<"$row"
        echo "已有记录: $rtype  $content"
        if [[ $rtype == CNAME ]]; then
            err "该域名已有 CNAME 记录，不能再新增 $type 记录"; return 1
        fi
        if [[ ${content,,} == "${new_ip,,}" ]]; then
            echo "该解析已经存在，无需新增"; return 0
        fi
    done
    if printf '%s\n' "${records[@]}" | grep -q " $type "; then
        echo "提示: 已有 $type 记录，继续新增会让域名同时解析到多个 IP。如需替换请用菜单 3"
        confirm "是否继续新增？" || return 0
    fi
    create_record
}

# ---------- 3. 更改解析 ----------
change_record() {
    local domain new_ip type zone_id records=() rows=() resolved=() matched="" r row n
    local record_id old_ip proxied body dns_done=0
    need_tools || return 1
    input_domain "请输入要修改的域名" || return 1

    mapfile -t resolved < <(resolve "$domain" A 1; resolve "$domain" AAAA 28)
    if (( ${#resolved[@]} == 0 )); then
        echo "该域名当前没有解析结果"
    else
        echo "域名当前解析结果:"
        for r in "${resolved[@]}"; do
            if in_list "$r" "${IPS[@]}"; then
                echo "${G}${r}${N}"; matched+="$r "
            else
                echo "$r"
            fi
        done
    fi
    echo
    if [[ -n $matched ]]; then
        confirm "域名解析为本机 IP ${G}${matched% }${N}，现在是否变更 IP？" || return 0
    else
        echo "解析结果不是本机 IP（开启了小黄云代理时也会这样）"
        confirm "是否仍要变更 IP？" || return 0
    fi

    choose_ip "${resolved[@]}" || return 0
    login || return 1
    find_zone || return 1
    get_records || return 1
    for row in "${records[@]}"; do
        [[ $row == *" $type "* ]] && rows+=("$row")
    done

    if (( ${#rows[@]} == 0 )); then
        if printf '%s\n' "${records[@]}" | grep -q " CNAME "; then
            err "该域名是 CNAME 记录，请先在 Cloudflare 后台删除"; return 1
        fi
        echo "没有 $type 记录可修改（原有其他类型的记录会保留）"
        confirm "是否改为新增 $type 记录？" || return 0
        create_record || return 1
        (( dns_done )) && offer_egress "$new_ip" "$type"
        return 0
    fi

    n=1
    if (( ${#rows[@]} > 1 )); then
        echo "找到多条 $type 记录:"
        for r in "${!rows[@]}"; do
            read -r _ _ old_ip proxied <<<"${rows[$r]}"
            echo "$((r+1)). $old_ip (代理: $proxied)"
        done
        read -rp "请选择要被替换的记录序号: " n
        [[ $n =~ ^[1-9][0-9]*$ ]] && (( n <= ${#rows[@]} )) || { err "序号无效"; return 1; }
    fi
    read -r record_id _ old_ip proxied <<<"${rows[$((n-1))]}"
    [[ ${old_ip,,} == "${new_ip,,}" ]] && { echo "新旧 IP 相同，无需修改"; return 0; }
    confirm "确认修改 $domain: $old_ip -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg c "$new_ip" '{content:$c}')
    api PATCH "/zones/$zone_id/dns_records/$record_id" "$body" || return 1
    verify_dns "$record_id" "$new_ip" || return 1
    echo "修改成功: $domain -> ${G}${new_ip}${N} （代理状态不变: $proxied）"
    offer_egress "$new_ip" "$type"
    return 0
}

# ---------- 4. 修改服务器出口 IP ----------
# 原理: 给默认路由加上 "src <IP>"，让本机主动发起的新连接使用该源地址
PROBE4=1.1.1.1
PROBE6=2606:4700:4700::1111

# 内核当前会使用的出口源地址（$1=4|6）
egress_src() {
    local probe=$PROBE4
    [[ $1 == 6 ]] && probe=$PROBE6
    ip -"$1" route get "$probe" 2>/dev/null |
        awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'
}

# 优先级最高的一条默认路由（去掉只读标志和 expires，保留原有 src）
default_route() {
    ip -"$1" route show default 2>/dev/null | head -n1 |
        sed -E 's/ (linkdown|dead|pervasive|offload|trap)( |$)/ /g; s/ expires [0-9]+sec//; s/[[:space:]]+$//'
}

# 外网探测（走当前路由），能连通返回 0
net_ok() {
    local url="https://1.1.1.1/cdn-cgi/trace"
    [[ $1 == 6 ]] && url="https://[$PROBE6]/cdn-cgi/trace"
    curl -"$1" -fsS --max-time 8 -o /dev/null "$url" 2>/dev/null
}

# 从外部看到的公网出口 IP
public_ip() {
    local url="https://1.1.1.1/cdn-cgi/trace"
    [[ $1 == 6 ]] && url="https://[$PROBE6]/cdn-cgi/trace"
    curl -"$1" -fsS --max-time 8 "$url" 2>/dev/null | awk -F= '$1=="ip"{print $2; exit}'
}

offer_egress() {
    echo
    confirm "域名已指向 $1，是否同时把服务器出口 IP 修改为 $1 ？" || return 0
    set_egress_ip "$1" "$2"
}

# $1=目标IP $2=A|AAAA
set_egress_ip() {
    local ip_=$1 rtype=$2 fam nic="" i c line raw new cur rdev back chk pub x ok=1 base_ok=1

    # ---- 自查 1: 权限与工具 ----
    [[ $EUID -eq 0 ]] || { err "修改出口 IP 需要 root 权限"; return 1; }
    for c in ip curl awk sed grep; do
        command -v "$c" >/dev/null || { err "缺少命令: $c"; return 1; }
    done
    if [[ $rtype == AAAA ]]; then fam=6; else fam=4; fi

    # ---- 自查 2: 目标 IP 必须是本机网卡上的地址 ----
    load_ips
    for i in "${!IPS[@]}"; do
        if [[ ${IPS[$i],,} == "${ip_,,}" ]]; then nic=${NICS[$i]}; break; fi
    done
    [[ -n $nic ]] || { err "$ip_ 不在本机任何网卡上，无法作为出口 IP"; return 1; }

    # ---- 自查 3: 地址状态正常（IPv6 的 tentative/dadfailed/deprecated 不能用）----
    line=$(ip -o -"$fam" addr show dev "$nic" 2>/dev/null | grep -iF " $ip_/" | head -n1)
    [[ -n $line ]] || { err "在网卡 $nic 上找不到地址 $ip_"; return 1; }
    if grep -qE 'tentative|dadfailed|deprecated' <<<"$line"; then
        err "地址 $ip_ 状态异常（tentative/dadfailed/deprecated），不能作为出口 IP"; return 1
    fi
    grep -q ' temporary' <<<"$line" && echo "提示: $ip_ 是临时地址，可能会过期失效"

    # ---- 自查 4: 默认路由 ----
    if ip -"$fam" route show default 2>/dev/null | grep -q nexthop; then
        err "检测到多路径(ECMP)默认路由，为避免断网不自动修改"; return 1
    fi
    raw=$(default_route "$fam")
    [[ -n $raw ]] || { err "没有找到 IPv$fam 默认路由，无法修改出口 IP"; return 1; }
    rdev=$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$raw")
    if [[ $rdev != "$nic" ]]; then
        echo "${R}警告: 默认路由走 ${rdev:-未知} 网卡，而 $ip_ 在 $nic 网卡上${N}"
        confirm "两者不一致可能导致无法联网（自查失败会自动回滚），仍要继续？" || { echo "已取消"; return 0; }
    fi

    # ---- 自查 5: 当前出口 ----
    cur=$(egress_src "$fam")
    [[ -n $cur ]] || { err "无法获取当前出口 IP（IPv$fam 路由不可用）"; return 1; }
    if [[ ${cur,,} == "${ip_,,}" ]]; then
        echo "${G}当前出口 IP 已经是 $ip_，无需修改${N}"; return 0
    fi
    net_ok "$fam" || base_ok=0
    (( base_ok )) || echo "提示: 修改前 IPv$fam 外网探测就不通，修改后不做联网回滚判断"

    echo "当前出口 IP: $cur"
    echo "将改为:      ${G}${ip_}${N}（网卡 $nic）"
    confirm "确认把服务器出口 IP 修改为 $ip_ ？（重启后失效，稍后可选开机自动生效）" || { echo "已取消"; return 0; }

    # ---- 执行 ----
    new="$(sed -E 's/ src [^ ]+//' <<<"$raw") src $ip_"
    # shellcheck disable=SC2086
    ip -"$fam" route replace $new || { err "修改路由失败，系统未做任何更改"; return 1; }

    # ---- 修改后自查（任何一项失败都回滚）----
    chk=$(default_route "$fam")
    [[ " ${chk,,} " == *" src ${ip_,,} "* ]] || ok=0
    x=$(egress_src "$fam"); [[ ${x,,} == "${ip_,,}" ]] || ok=0
    if (( ok && base_ok )); then net_ok "$fam" || ok=0; fi
    if (( ! ok )); then
        err "修改后自查未通过，正在回滚到修改前的路由 ..."
        # shellcheck disable=SC2086
        ip -"$fam" route replace $raw
        back=$(egress_src "$fam")
        if [[ ${back,,} == "${cur,,}" ]]; then
            echo "已回滚，出口 IP 恢复为 $cur"
        else
            err "回滚后自查异常（当前出口 ${back:-未知}），请手动检查: ip -$fam route"
        fi
        return 1
    fi
    echo "${G}出口 IP 修改成功${N}: $cur -> ${G}${ip_}${N}（内核选路自查通过）"

    pub=$(public_ip "$fam")
    if [[ -z $pub ]]; then
        echo "提示: 未能探测到公网出口 IP，请自行确认"
    elif [[ ${pub,,} == "${ip_,,}" ]]; then
        echo "公网探测: ${G}${pub}${N}，与目标一致"
    else
        echo "${R}注意: 公网探测到的出口 IP 是 $pub，与 $ip_ 不同${N}（NAT/云厂商弹性 IP 下，本机只能改内网源地址）"
    fi
    echo "说明: 已建立的连接保持旧源地址，新发起的连接才使用 $ip_"
    if confirm "是否设置开机自动生效（创建 systemd 服务）？"; then
        persist_egress "$fam" "$ip_"
    fi
    return 0
}

# 开机自动生效: 生成脚本 + systemd 服务，并立即验证
persist_egress() {
    local fam=$1 ip_=$2 x
    local script=/usr/local/sbin/egress-ip-v$1.sh
    local name=egress-ip-v$1.service
    local unit=/etc/systemd/system/egress-ip-v$1.service
    if ! command -v systemctl >/dev/null || [[ ! -d /run/systemd/system ]]; then
        err "未检测到 systemd，无法自动设置；可在网络配置中给默认路由加 src $ip_"; return 1
    fi
    mkdir -p /usr/local/sbin
    cat > "$script" <<'EOS'
#!/bin/sh
# 由 cf-ip.sh 生成: 开机时把默认路由的出口源地址设为 $EGRESS_IP
fam=${EGRESS_FAM:?}; want=${EGRESS_IP:?}
route=""; i=0
while [ "$i" -lt 60 ]; do
    if ip -o -"$fam" addr show scope global | awk '{split($4,a,"/"); print a[1]}' | grep -qixF "$want"; then
        if ip -"$fam" route show default | grep -q nexthop; then echo "多路径默认路由，跳过"; exit 0; fi
        route=$(ip -"$fam" route show default | head -n1 | sed -E 's/ src [^ ]+//; s/ (linkdown|dead|pervasive|offload|trap)( |$)/ /g; s/ expires [0-9]+sec//; s/[[:space:]]+$//')
        [ -n "$route" ] && break
    fi
    i=$((i+1)); sleep 1
done
[ -n "$route" ] || { echo "地址 $want 或默认路由未就绪，跳过"; exit 0; }
# shellcheck disable=SC2086
exec ip -"$fam" route replace $route src "$want"
EOS
    chmod 755 "$script"
    cat > "$unit" <<EOF
[Unit]
Description=Set egress source IP (IPv$fam) to $ip_
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=EGRESS_FAM=$fam
Environment=EGRESS_IP=$ip_
ExecStart=$script

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$unit"
    if ! { systemctl daemon-reload && systemctl enable "$name" >/dev/null 2>&1; } \
       || ! systemctl restart "$name" 2>/dev/null; then
        err "服务创建或启动失败，已清理（当前路由不受影响）"
        systemctl disable "$name" >/dev/null 2>&1; rm -f "$unit" "$script"; systemctl daemon-reload
        return 1
    fi
    x=$(egress_src "$fam")
    if [[ ${x,,} != "${ip_,,}" ]] || ! systemctl is-enabled --quiet "$name"; then
        err "自查失败（出口 ${x:-未知} / 服务未启用），已清理服务文件"
        systemctl disable "$name" >/dev/null 2>&1; rm -f "$unit" "$script"; systemctl daemon-reload
        return 1
    fi
    echo "${G}开机自动生效已设置${N}: $name（出口 IP $ip_，自查通过）"
    echo "取消方法: systemctl disable --now $name && rm -f $unit $script"
    echo "提示: DHCP/RA 续租可能重写默认路由而丢掉 src，若发现失效，重启该服务即可: systemctl restart $name"
}

# ---------- 主菜单 ----------
while true; do
    load_ips
    echo
    show_ips
    echo
    echo "1. 开启 BBR"
    echo "2. 新增域名解析"
    echo "3. 更改域名解析"
    echo "0. 退出"
    read -rp "请选择 [0-3]: " choice || exit 0
    echo
    case $choice in
        1) enable_bbr ;;
        2) add_record ;;
        3) change_record ;;
        0) exit 0 ;;
        *) echo "输入无效，请重新选择"; continue ;;
    esac
    echo
    read -rp "按回车返回菜单..." _ || exit 0
done
