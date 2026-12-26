#!/usr/bin/env bash
# 服务器工具: 开启 BBR / 新增域名解析 / 更改域名解析 (Cloudflare)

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

# ---------- 记录当前使用的域名（配置文件）----------
DOMAIN_CONF=${DOMAIN_CONF:-/etc/cf-ip.conf}

# 读取已记录的域名（不 source 配置文件，只取 DOMAIN= 这一行）
saved_domain() {
    local d
    [[ -r $DOMAIN_CONF ]] || return 1
    d=$(sed -n 's/^DOMAIN=//p' "$DOMAIN_CONF" | head -n1 | tr -d '[:space:]"'"'"'' | tr 'A-Z' 'a-z')
    [[ $d =~ ^[^/?\&#:]+\.[^/?\&#:]+$ ]] || return 1
    echo "$d"
}

# 通用 KEY=VALUE 文件读写（不 source，只取指定的一行；写入时保留其他行）
kv_get() {   # 文件 键
    local v
    [[ -r $1 ]] || return 1
    v=$(sed -n "s/^$2=//p" "$1" | head -n1 | tr -d '\r')
    [[ -n $v ]] || return 1
    printf '%s' "$v"
}
kv_set() {   # 文件 键 值 [权限]
    local f=$1 k=$2 v=$3 mode=${4:-644} tmp
    tmp=$(umask 077; mktemp "${f}.XXXXXX" 2>/dev/null) || return 1
    { [[ -f $f ]] && grep -v "^$k=" "$f"; printf '%s=%s\n' "$k" "$v"; } > "$tmp"
    chmod "$mode" "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

kv_del() {   # 文件 键
    local f=$1 k=$2 tmp
    [[ -f $f ]] || return 0
    tmp=$(umask 077; mktemp "${f}.XXXXXX" 2>/dev/null) || return 1
    grep -v "^$k=" "$f" > "$tmp"
    chmod --reference="$f" "$tmp" 2>/dev/null
    mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

save_domain() {
    local d=$1
    kv_set "$DOMAIN_CONF" DOMAIN "$d" 644 || { echo "${R}[警告] 无法写入配置文件 $DOMAIN_CONF，域名未记录${N}" >&2; return 1; }
    [[ $(saved_domain) == "$d" ]] || { echo "${R}[警告] 配置文件自查失败${N}" >&2; return 1; }
    echo "已记录当前域名: ${G}${d}${N}（$DOMAIN_CONF）"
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

# ---------- Cloudflare 账号保存（可选，实现全自动）----------
CRED_FILE=${CRED_FILE:-/etc/cf-ip.cred}
CRED_DECLINED=0 CRED_BAD=0

# 从账号文件读取到 EMAIL / KEY（不 source，只取两行）
load_cred() {
    local e k
    [[ -r $CRED_FILE ]] || return 1
    e=$(sed -n 's/^EMAIL=//p' "$CRED_FILE" | head -n1 | tr -d '[:space:]')
    k=$(sed -n 's/^KEY=//p' "$CRED_FILE" | head -n1 | tr -d '[:space:]')
    [[ -n $e && -n $k ]] || return 1
    EMAIL=$e KEY=$k
}

save_cred() {
    kv_set "$CRED_FILE" EMAIL "$EMAIL" 600 && kv_set "$CRED_FILE" KEY "$KEY" 600 \
        || { echo "${R}[警告] 无法写入 $CRED_FILE，账号未保存${N}" >&2; return 1; }
    echo "已保存 Cloudflare 账号到 $CRED_FILE（权限 600，仅 root 可读）。以后不用再输入；想取消保存，删除该文件即可。"
}

# 登录一次，本次运行期间记住。优先用已保存的账号；没有或失效时才询问，并可选择保存
login() {
    [[ -n $EMAIL && -n $KEY ]] && return 0
    local e k
    if load_cred; then
        if api GET "/zones?per_page=5"; then
            echo "已使用保存的 Cloudflare 账号（$EMAIL）"; return 0
        fi
        echo "${R}已保存的账号验证失败，请重新输入（新账号验证通过后会覆盖保存）${N}"
        EMAIL="" KEY=""; CRED_BAD=1
    elif [[ -f $CRED_FILE ]]; then
        CRED_BAD=1
    fi
    echo
    read -rp "请输入 Cloudflare 邮箱: " EMAIL
    read -rsp "请输入 Global API Key（输入时不显示）: " KEY
    echo
    EMAIL=$(echo "$EMAIL" | tr -d '[:space:]')
    KEY=$(echo "$KEY" | tr -d '[:space:]')
    if [[ -n $EMAIL && -n $KEY ]] && api GET "/zones?per_page=5"; then
        if [[ ! -f $CRED_FILE || $CRED_BAD == 1 ]] && (( ! CRED_DECLINED )); then
            echo "提示: Global API Key 权限等同账号密码，保存后明文放在本机（仅 root 可读）。保存后「自动更换IP」可完全无人值守。"
            if confirm "是否保存账号，以后不再输入？"; then save_cred; else CRED_DECLINED=1; fi
        fi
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
    records_json=$(jq -c '[.result[] | select(.type=="A" or .type=="AAAA" or .type=="CNAME")]' <<<"$RES")
}

create_record() {
    local proxied=false body
    confirm "是否开启小黄云代理？" && proxied=true
    confirm "确认新增 $domain -> $new_ip ？" || { echo "已取消"; return 1; }
    body=$(jq -n --arg t "$type" --arg n "$domain" --arg c "$new_ip" --argjson p "$proxied" \
        '{type:$t, name:$n, content:$c, ttl:1, proxied:$p}')
    api POST "/zones/$zone_id/dns_records" "$body" || return 1
    echo "新增成功: $domain -> ${G}${new_ip}${N} （代理: $proxied）"
}

# ---------- 2. 新增解析 ----------
add_record() {
    local domain new_ip type zone_id records=() row rtype content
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
            echo "该解析已经存在，无需新增"; after_dns "$domain" "$new_ip"; return 0
        fi
    done
    if printf '%s\n' "${records[@]}" | grep -q " $type "; then
        echo "提示: 已有 $type 记录，继续新增会让域名同时解析到多个 IP。如需替换请用菜单 3"
        confirm "是否继续新增？" || return 0
    fi
    create_record && after_dns "$domain" "$new_ip"
}

# ---------- 3. 更改解析 ----------
# 菜单 3 选 2（修改其他域名）改完解析后的步骤。参数: 域名 IP
after_other() {
    local d=$1 ip=$2 sd ans def
    echo
    if sd=$(saved_domain 2>/dev/null) && [[ $sd != "$d" ]]; then
        def=n; read -rp "是否把 ${d} 记录为当前域名？（现在记录的是 ${sd}；记录后 -auto / -rotate 会针对新域名）[y/N]: " ans
    elif [[ $sd == "$d" ]]; then
        def=y; ans=""; echo "$d 已经是记录的域名"
    else
        def=y; read -rp "是否把 ${d} 记录为当前域名？（目前还没有记录）[Y/n]: " ans
    fi
    if [[ $def == y && $ans != [nN] ]] || [[ $def == n && $ans == [yY] ]]; then
        save_domain "$d" && echo "已记录当前域名: $d"
    else
        echo "不记录，记录的域名保持不变"
    fi
    echo
    confirm "请确认: ${d} 就是这台服务器本身吗？确认后继续出口 IP、证书、节点" || { echo "已结束，没有继续后面的步骤"; return 0; }
    if in_list "$ip" "${IPS[@]}"; then
        set_outbound_ip "$ip"
    else
        echo "新 IP $ip 不是本机网卡上的 IP，已跳过出口 IP 设置"
    fi
    echo
    if confirm "是否申请泛域名 SSL 证书（覆盖 $d 所在的整个主域名，已有覆盖它的有效证书会直接跳过；保存到 $CERT_DIR，自动续签）？"; then
        issue_cert "$d"
    fi
    echo
    if confirm "是否在 Xboard 新增节点？（复制节点 $XB_TEMPLATE_ID，节点域名用 $d）"; then
        add_xboard_quick "$d"
    fi
}

# 选择新 IP: 可以输入列表序号，也可以直接输入任意 IPv4 / IPv6（用于脚本读不到真实 IP 的服务器，如 AWS）
choose_ip_any() {
    local n
    echo
    show_ips "$@"
    while true; do
        read -rp "请输入 IP 的序号，或直接输入 IP 地址（0 返回菜单）: " n || return 1
        n=$(echo "$n" | tr -d '[:space:]')
        [[ $n == 0 || -z $n ]] && return 1
        if [[ $n =~ ^[1-9][0-9]*$ ]] && (( n <= ${#IPS[@]} )); then
            new_ip=${IPS[$((n-1))]}; break
        elif [[ $n =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && ! [[ $n =~ (^|\.)(25[6-9]|2[6-9][0-9]|[3-9][0-9][0-9])(\.|$) ]]; then
            new_ip=$n; break
        elif [[ $n == *:* && $n =~ ^[0-9a-fA-F:]+$ ]]; then
            new_ip=${n,,}; break
        fi
        echo "输入无效，请重新输入"
    done
    if [[ $new_ip == *:* ]]; then type=AAAA; else type=A; fi
    echo "已选择: $new_ip"
}

change_record() {
    local domain new_ip type zone_id records=() rows=() resolved=() matched="" r row n
    local record_id old_ip proxied body m
    need_tools || return 1
    local sd other=0 ch after=after_dns
    if sd=$(saved_domain); then
        echo "1. 修改记录的域名 ${G}${sd}${N}"
        echo "2. 修改其他域名（这台服务器的其他域名，或脚本读不到真实 IP 的情况）"
        echo "0. 返回"
        read -rp "请选择 [1]: " ch || return 0
        case ${ch:-1} in
            1) domain=$sd ;;
            2) other=1; input_domain "请输入要修改的域名" || return 1 ;;
            0) return 0 ;;
            *) echo "输入无效"; return 0 ;;
        esac
    else
        other=1
        input_domain "请输入要修改的域名" || return 1
    fi
    (( other )) && after=after_other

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
    if (( other )); then
        :   # 修改其他域名: 直接进入改解析
    elif [[ -n $matched ]]; then
        if ! confirm "域名解析为本机 IP ${G}${matched% }${N}，现在是否变更 IP？"; then
            # 不变更解析: 仍可把出口 IP 设为当前解析的本机 IP，并继续证书、节点
            m=${matched%% *}
            echo "不变更解析，继续后续步骤（以当前解析的本机 IP $m 为准）"
            after_dns "$domain" "$m"
            return 0
        fi
    else
        echo "解析结果不是本机 IP（开启了小黄云代理时也会这样）"
        confirm "是否仍要变更 IP？" || return 0
    fi

    if (( other )); then choose_ip_any "${resolved[@]}" || return 0; else choose_ip "${resolved[@]}" || return 0; fi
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
        create_record && $after "$domain" "$new_ip"
        return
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
    [[ ${old_ip,,} == "${new_ip,,}" ]] && { echo "新旧 IP 相同，无需修改"; $after "$domain" "$new_ip"; return 0; }
    confirm "确认修改 $domain: $old_ip -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg c "$new_ip" '{content:$c}')
    api PATCH "/zones/$zone_id/dns_records/$record_id" "$body" || return 1
    echo "修改成功: $domain -> ${G}${new_ip}${N} （代理状态不变: $proxied）"
    $after "$domain" "$new_ip"
}

# ---------- 4. 测试服务器 IP 连通性 ----------
# 从每个本机 IPv4 出发，TCP 连接三网节点（节点由 zstaticcdn.com 提供），能连上说明该 IP 到该线路是通的
# 格式: 名称 域名 端口 （可自行增删）
PROBES=(
    "河北电信 he-ct-v4.ip.zstaticcdn.com 80"
    "河北联通 he-cu-v4.ip.zstaticcdn.com 80"
    "河北移动 he-cm-v4.ip.zstaticcdn.com 80"
    "广东电信 gd-ct-v4.ip.zstaticcdn.com 80"
    "广东联通 gd-cu-v4.ip.zstaticcdn.com 80"
    "广东移动 gd-cm-v4.ip.zstaticcdn.com 80"
)

# 参数: 源IP 域名 端口；输出: "ok 毫秒" / "dns" / "bind" / "fail"
probe() {
    local out code ms
    out=$(curl -s -o /dev/null --interface "$1" --connect-timeout 4 --max-time 6 \
        -w '%{time_connect}' "http://$2:$3/" 2>/dev/null)
    code=$?
    if awk -v t="${out:-0}" 'BEGIN{exit !(t+0>0)}'; then
        ms=$(awk -v t="$out" 'BEGIN{v=int(t*1000+0.5); if(v<1)v=1; print v}')
        echo "ok $ms"
    elif [[ $code -eq 6 ]]; then echo dns
    elif [[ $code -eq 45 ]]; then echo bind
    else echo fail
    fi
}

test_ips() {
    local i j ip tmp def4 name host port status ms okc total=${#PROBES[@]} n=0
    command -v curl >/dev/null || { err "未找到 curl 命令，请先安装 curl"; return 1; }
    (( ${#IPS[@]} )) || { err "未检测到 IP 地址"; return 1; }
    tmp=$(mktemp -d) || { err "无法创建临时目录"; return 1; }

    # 系统当前默认的出口 IP（仅作标注）
    def4=$(ip -4 route get 114.114.114.114 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')

    # 当前域名（配置文件记录；没有记录时提醒输入一次，回车跳过）
    local cd="" cres=() cr
    if ! cd=$(saved_domain); then
        cd=""
        read -rp "未读取到记录的域名，请输入当前域名（直接回车跳过）: " cd || cd=""
        cd=$(echo "$cd" | tr -d '[:space:]' | tr 'A-Z' 'a-z'); cd=${cd%.}
        if [[ -n $cd && ! $cd =~ ^[^/?\&#:]+\.[^/?\&#:]+$ ]]; then
            echo "域名格式不正确，已跳过"; cd=""
        fi
    fi
    if [[ -n $cd ]] && ! saved_domain >/dev/null; then save_domain "$cd"; fi
    if [[ -n $cd ]]; then
        mapfile -t cres < <(resolve "$cd" A 1; resolve "$cd" AAAA 28)
        echo "当前域名: ${G}${cd}${N}"
        if (( ${#cres[@]} == 0 )); then
            echo "域名当前解析: （没有解析记录）"
        else
            for cr in "${cres[@]}"; do
                if in_list "$cr" "${IPS[@]}"; then echo "域名当前解析: ${G}${cr}${N}  (本机 IP)"
                else echo "域名当前解析: $cr  (不是本机 IP)"; fi
            done
        fi
        echo
    fi
    echo "正在测试各 IPv4 到三网节点的连通性（同时测试，最多约 10 秒）..."
    for i in "${!IPS[@]}"; do
        [[ ${IPS[$i]} == *:* ]] && continue
        for j in "${!PROBES[@]}"; do
            read -r _ host port <<<"${PROBES[$j]}"
            probe "${IPS[$i]}" "$host" "$port" > "$tmp/$i.$j" &
        done
        n=$((n+1))
    done
    wait

    echo
    for i in "${!IPS[@]}"; do
        ip=${IPS[$i]}
        if [[ $ip == *:* ]]; then
            echo "$((i+1)). ${NICS[$i]}  $ip  （IPv6，节点均为 IPv4，已跳过）"
            continue
        fi
        okc=0
        for j in "${!PROBES[@]}"; do
            read -r status _ < "$tmp/$i.$j"
            [[ $status == ok ]] && okc=$((okc+1))
        done
        echo "$((i+1)). ${NICS[$i]}  $ip  ${okc}/${total} 通$([[ $def4 == "$ip" ]] && echo '  (当前默认出口)')$([[ -n $cd ]] && in_list "$ip" "${cres[@]}" && echo "  ${G}(${cd} 当前解析)${N}")"
        for j in "${!PROBES[@]}"; do
            read -r name _ <<<"${PROBES[$j]}"
            read -r status ms < "$tmp/$i.$j"
            case $status in
                ok)   printf '     %-8s %s通  %sms%s\n' "$name" "$G" "$ms" "$N" ;;
                dns)  printf '     %-8s %s不通  (域名解析失败)%s\n' "$name" "$R" "$N" ;;
                bind) printf '     %-8s %s不通  (无法绑定该 IP 发包)%s\n' "$name" "$R" "$N" ;;
                *)    printf '     %-8s %s不通  (连接超时)%s\n' "$name" "$R" "$N" ;;
            esac
        done
    done
    rm -rf "$tmp"
    (( n )) || echo "没有可测试的 IPv4 地址"
    echo
    echo "提示: 不通 可能是该 IP 被封，也可能是该 IP 未正确绑定或路由异常；偶发超时可再测一次。"
    rotate_setup
}

# 恢复被删除的记录。参数: zone_id 若干条记录JSON
restore_records() {
    local zid=$1 rec body
    shift
    for rec in "$@"; do
        body=$(jq -c '{type,name,content,ttl,proxied:(.proxied//false)}' <<<"$rec")
        if api POST "/zones/$zid/dns_records" "$body"; then
            echo "  已恢复: $(jq -r '"\(.type) \(.name) \(.content)"' <<<"$rec")"
        else
            echo "  ${R}恢复失败，请手动在 Cloudflare 重新添加: $rec${N}"
        fi
    done
}

# ---------- 5. 删除域名并新增域名 ----------
replace_domain() {
    local domain new_ip type zone_id records=() records_json
    local old_domain new_domain old_zone new_zone olds=() deleted=() proxied=false
    local rec rid row rtype content skip_create=0 body found bad=0
    need_tools || return 1
    echo "说明: 只删除该域名在 Cloudflare 里的解析记录（A/AAAA/CNAME），不会删除整个站点，MX/TXT 等其他记录也不会动。"
    input_domain "请输入要删除的域名（完整域名，如 www.example.com）" || return 1
    old_domain=$domain

    read -rp "请输入要新增的域名（直接回车 = 沿用 $old_domain）: " new_domain
    new_domain=$(echo "$new_domain" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    new_domain=${new_domain%.}
    [[ -z $new_domain ]] && new_domain=$old_domain
    [[ $new_domain =~ ^[^/?\&#:]+\.[^/?\&#:]+$ ]] || { err "域名格式不正确"; return 1; }

    choose_ip || return 0
    confirm "新增的记录是否开启小黄云代理？" && proxied=true
    login || return 1

    # 先把所有检查做完，再动手删除
    domain=$old_domain
    find_zone || return 1
    old_zone=$zone_id
    get_records || return 1
    mapfile -t olds < <(jq -c '.[]' <<<"$records_json")
    if (( ${#olds[@]} == 0 )); then
        echo "在 Cloudflare 没有找到 $old_domain 的 A/AAAA/CNAME 记录，没有可删除的内容"
        confirm "是否只新增 $new_domain ？" || return 0
    fi

    domain=$new_domain
    find_zone || return 1
    new_zone=$zone_id
    if [[ $new_domain != "$old_domain" ]]; then
        get_records || return 1
        for row in "${records[@]}"; do
            read -r _ rtype content _ <<<"$row"
            if [[ $rtype == CNAME ]]; then
                err "$new_domain 已有 CNAME 记录，不能新增 $type 记录，请换一个域名"; return 1
            fi
            [[ $rtype == "$type" && ${content,,} == "${new_ip,,}" ]] && skip_create=1
        done
        if (( !skip_create )) && printf '%s\n' "${records[@]}" | grep -q " $type "; then
            echo "提示: $new_domain 已有 $type 记录，新增后会同时解析到多个 IP"
        fi
    fi
    if (( ${#olds[@]} == 0 && skip_create )); then
        echo "没有可删除的记录，且 $new_domain 已解析到 $new_ip，无需操作"; after_dns "$new_domain" "$new_ip"; return 0
    fi

    echo
    echo "即将执行:"
    if (( ${#olds[@]} )); then
        echo "  删除 $old_domain 的解析记录:"
        for rec in "${olds[@]}"; do
            echo "    - $(jq -r '"\(.type)  \(.content)  (代理: \(.proxied // false))"' <<<"$rec")"
        done
    fi
    if (( skip_create )); then
        echo "  新增 $new_domain -> $new_ip：已存在相同解析，不重复新增"
    else
        echo "  新增 $new_domain -> ${G}${new_ip}${N}  ($type，代理: $proxied)"
    fi
    confirm "确认执行？" || { echo "已取消"; return 0; }

    # 删除旧记录；任何一步失败都会把已删除的记录恢复回去
    for rec in "${olds[@]}"; do
        rid=$(jq -r '.id' <<<"$rec")
        if api DELETE "/zones/$old_zone/dns_records/$rid"; then
            deleted+=("$rec")
            echo "已删除: $(jq -r '"\(.type) \(.name) \(.content)"' <<<"$rec")"
        else
            echo "${R}删除失败，正在恢复已删除的记录...${N}"
            restore_records "$old_zone" "${deleted[@]}"
            return 1
        fi
    done

    if (( !skip_create )); then
        body=$(jq -n --arg t "$type" --arg n "$new_domain" --arg c "$new_ip" --argjson p "$proxied" \
            '{type:$t, name:$n, content:$c, ttl:1, proxied:$p}')
        if ! api POST "/zones/$new_zone/dns_records" "$body"; then
            echo "${R}新增失败，正在恢复已删除的记录...${N}"
            restore_records "$old_zone" "${deleted[@]}"
            return 1
        fi
        echo "已新增: $new_domain -> ${G}${new_ip}${N}"
    fi

    # 自查: 重新从 Cloudflare 读取，确认新记录存在、旧记录已删除
    echo "正在自查..."
    domain=$new_domain zone_id=$new_zone
    get_records || bad=1
    found=0
    for row in "${records[@]}"; do
        read -r _ rtype content _ <<<"$row"
        [[ $rtype == "$type" && ${content,,} == "${new_ip,,}" ]] && found=1
    done
    if (( found )); then
        echo "  [通过] $new_domain 已解析到 ${G}${new_ip}${N}"
    else
        echo "  ${R}[失败] 在 Cloudflare 没有查到 $new_domain -> $new_ip${N}"; bad=1
    fi
    if [[ $new_domain == "$old_domain" ]]; then
        if (( ${#records[@]} == 1 )); then
            echo "  [通过] $old_domain 的旧记录已清除，只剩新记录"
        else
            echo "  ${R}[失败] $old_domain 现有 ${#records[@]} 条记录，与预期的 1 条不符${N}"; bad=1
        fi
    else
        domain=$old_domain zone_id=$old_zone
        get_records || bad=1
        if (( ${#records[@]} == 0 )); then
            echo "  [通过] $old_domain 的解析记录已删除"
        else
            echo "  ${R}[失败] $old_domain 仍有 ${#records[@]} 条解析记录${N}"; bad=1
        fi
    fi
    if (( bad )); then err "自查未全部通过，请到 Cloudflare 后台核对"; return 1; fi
    echo "${G}全部完成${N}"
    after_dns "$new_domain" "$new_ip"
}

# ---------- 出口 IP 与 SSL 证书 ----------
SRC_CONF=${SRC_CONF:-/etc/set-src-ip.conf}
SRC_SCRIPT=${SRC_SCRIPT:-/usr/local/sbin/set-src-ip.sh}
SRC_UNIT=${SRC_UNIT:-/etc/systemd/system/set-src-ip.service}
CERT_DIR=${CERT_DIR:-/root/ygkkkca}
ACME_SH=${ACME_SH:-/root/.acme.sh/acme.sh}

# 当前访问外网使用的源 IP
current_src() {
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'
}

# 写出 set-src-ip.sh 和 systemd 服务（IP 从配置文件读取，不写死在脚本里）
write_src_files() {
    mkdir -p "$(dirname "$SRC_SCRIPT")" "$(dirname "$SRC_UNIT")" || return 1
    cat > "$SRC_SCRIPT" <<'EOS'
#!/bin/bash
# 把默认路由的源地址固定为配置文件里的 IP；验证不通则自动撤销
CONF=__CONF__
[ -r "$CONF" ] && . "$CONF"
[ -n "$IP" ] || { echo "未配置 IP"; exit 1; }

apply() {
  ip -4 -o addr show | awk '{split($4,a,"/"); print a[1]}' | grep -qxF "$IP" || { echo "本机没有 $IP"; return 1; }
  R=$(ip -4 route show default | head -n1 | sed -E 's/ src [0-9.]+//')
  [ -n "$R" ] || { echo "找不到默认路由"; return 1; }
  ip route replace $R src $IP || return 1
  if curl -4 -fs -m 10 https://api.ipify.org | grep -qx "$IP"; then
    echo "出站IP已改为 $IP"
  else
    ip route replace $R
    echo "$IP 不通，已撤销指定"
    return 1
  fi
}

# 开机时网络可能还没就绪，最多重试 10 次
if [ "$1" = "--boot" ]; then
  for i in 1 2 3 4 5 6 7 8 9 10; do apply && exit 0; sleep 15; done
  exit 1
fi
apply
EOS
    sed -i "s|__CONF__|$SRC_CONF|" "$SRC_SCRIPT"
    chmod +x "$SRC_SCRIPT"
    cat > "$SRC_UNIT" <<EOS
[Unit]
Description=Set outbound IPv4
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SRC_SCRIPT --boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOS
}

# 询问并设置服务器出口 IP。参数: 新 IP
# 第二个参数为 noask 时不再确认（菜单 6 用户已明确选择）
set_outbound_ip() {
    local ip=$1 ask=${2:-ask} cur old_conf="" bad=0
    if [[ $ip == *:* ]]; then
        echo "出口 IP 设置只支持 IPv4，$ip 是 IPv6，已跳过"; return 0
    fi
    cur=$(current_src)
    if [[ $cur == "$ip" ]]; then
        echo "当前出口 IP 已经是 ${G}${ip}${N}，无需修改"; return 0
    fi
    if [[ $ask == ask ]]; then
        confirm "是否把服务器出口 IP 改为 ${G}${ip}${N} ？（当前出口: ${cur:-未知}）" || return 0
    fi
    [[ $EUID -eq 0 ]] || { err "设置出口 IP 需要 root 权限"; return 1; }
    command -v systemctl >/dev/null || { err "没有 systemd，无法设置开机自动生效"; return 1; }

    [[ -f $SRC_CONF ]] && old_conf=$(cat "$SRC_CONF")
    write_src_files || { err "写入脚本或服务文件失败"; return 1; }
    printf 'IP=%s\n' "$ip" > "$SRC_CONF"
    if "$SRC_SCRIPT"; then
        systemctl daemon-reload
        systemctl enable set-src-ip >/dev/null 2>&1
    else
        # 失败: 恢复原来的配置，避免开机时反复尝试一个不通的 IP
        if [[ -n $old_conf ]]; then
            printf '%s\n' "$old_conf" > "$SRC_CONF"
            "$SRC_SCRIPT" >/dev/null 2>&1
            echo "已恢复为原来的出口 IP 设置"
        else
            rm -f "$SRC_CONF"
            systemctl disable set-src-ip >/dev/null 2>&1
        fi
        err "出口 IP 没有改成，$ip 无法正常访问外网"
        return 1
    fi

    # 自查: 当前出口、开机自启、配置文件
    echo "正在自查..."
    cur=$(current_src)
    if [[ $cur == "$ip" ]]; then echo "  [通过] 当前出口 IP 是 ${G}${ip}${N}"
    else echo "  ${R}[失败] 当前出口 IP 是 ${cur:-未知}${N}"; bad=1; fi
    if [[ $(systemctl is-enabled set-src-ip 2>/dev/null) == enabled ]]; then echo "  [通过] 已设置开机自动生效"
    else echo "  ${R}[失败] 开机自启没有生效${N}"; bad=1; fi
    if grep -qx "IP=$ip" "$SRC_CONF"; then echo "  [通过] 配置文件已记录 $ip"
    else echo "  ${R}[失败] 配置文件内容不对${N}"; bad=1; fi
    (( bad )) && { err "出口 IP 自查未全部通过"; return 1; }
    echo "${G}出口 IP 设置完成${N}"
}

ensure_cron() {
    command -v crontab >/dev/null && return 0
    echo "未检测到 crontab，正在安装 cron ..."
    if command -v apt-get >/dev/null; then apt-get update -qq; apt-get install -y -qq cron
    elif command -v dnf >/dev/null; then dnf install -y -q cronie
    elif command -v yum >/dev/null; then yum install -y -q cronie
    fi
    systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1
    command -v crontab >/dev/null
}

# 为域名申请 Let's Encrypt 证书（Cloudflare DNS 验证），保存到 $CERT_DIR 并自动续签。参数: 域名
# 泛域名证书的主域名: 域名有 2 个以上的点就取上一级（test.911panda.top -> 911panda.top），否则就是它自己
cert_base() {
    local d=$1 dots
    dots=${d//[^.]/}
    if (( ${#dots} >= 2 )); then echo "${d#*.}"; else echo "$d"; fi
}

# 现有证书是否已经是覆盖 *.$2 的泛域名证书、私钥匹配、至少还有 7 天有效期
cert_covers() {
    local p=$2 dre
    dre=${p//./\\.}
    [[ -s $CERT_DIR/cert.crt && -s $CERT_DIR/private.key ]] || return 1
    openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:\*\.${dre}(,|$|[[:space:]])" || return 1
    openssl x509 -in "$CERT_DIR/cert.crt" -noout -checkend 604800 >/dev/null 2>&1 || return 1
    [[ $(openssl x509 -in "$CERT_DIR/cert.crt" -noout -pubkey 2>/dev/null | sha256sum) == \
       $(openssl pkey -in "$CERT_DIR/private.key" -pubout 2>/dev/null | sha256sum) ]]
}

# 为域名所在的主域名申请泛域名证书（*.主域名 + 主域名）。已有覆盖它的有效证书就直接跳过
issue_cert() {
    local d=$1 mode=${2:-wild} rc bad=0 dre end alog p key names=()
    [[ $EUID -eq 0 ]] || { err "申请证书需要 root 权限"; return 1; }
    command -v openssl >/dev/null || { err "请先安装 openssl"; return 1; }
    p=$(cert_base "$d")
    CERT_RESULT="" CERT_WHY=""
    if [[ $mode == single ]]; then key=$d names=(-d "$d"); else key=$p names=(-d "$p" -d "*.$p"); fi
    if [[ $mode != single ]] && cert_covers "$d" "$p"; then
        echo "  [通过] 现有泛域名证书（*.$p）已覆盖 $d 且有效期充足，不需要重新申请"
        CERT_RESULT="已有泛域名证书（*.$p）覆盖，无需申请"
        return 0
    fi
    login || return 1

    if [[ ! -x $ACME_SH ]]; then
        echo "正在安装 acme.sh ..."
        ensure_cron || echo "警告: cron 未安装成功，自动续签可能不生效"
        if ! curl -fsSL --max-time 60 https://get.acme.sh | sh -s email="$EMAIL" >/tmp/acme-install.log 2>&1 || [[ ! -x $ACME_SH ]]; then
            tail -n 8 /tmp/acme-install.log 2>/dev/null
            err "acme.sh 安装失败（可能无法访问 get.acme.sh 或 GitHub），请检查网络后重试"; return 1
        fi
    fi

    if [[ $mode == single ]]; then echo "正在向 Let's Encrypt 申请 $d 的单域名证书（DNS 验证，约需 1~2 分钟）..."
    else echo "正在向 Let's Encrypt 申请泛域名证书 *.$p（DNS 验证，约需 1~2 分钟）..."; fi
    alog=$(mktemp) || { err "无法创建临时文件"; return 1; }
    CF_Email="$EMAIL" CF_Key="$KEY" "$ACME_SH" --issue --dns dns_cf "${names[@]}" -k ec-384 --server letsencrypt 2>&1 | tee "$alog"
    rc=${PIPESTATUS[0]}
    if (( rc == 2 )); then
        echo "该域名已有未到期的证书，直接使用现有证书"
        CERT_RESULT="沿用 acme.sh 里未到期的泛域名证书"
    elif (( rc != 0 )); then
        err "证书申请失败，保存目录里的原文件没有改动。可能原因:"
        if grep -qiE 'no longer recommended|really ?want to use' "$alog"; then
            echo "  · acme.sh 不接受该密钥长度（新版要求 ec-384），请更新到最新版脚本"; CERT_WHY="acme.sh 不接受密钥长度"
        elif grep -qiE 'rateLimited|too many (certificates|failed)|rate limit' "$alog"; then
            echo "  · Let's Encrypt 频率限制：同一域名反复申请次数过多，请等待（通常 1 小时~7 天）后再试"; CERT_WHY="Let's Encrypt 频率限制"
        elif grep -qiE 'invalid (domain|api key|email)|authentication|9103|6003|6102|Unable to authenticate|Could not get.*zone|invalid_domain' "$alog"; then
            echo "  · Cloudflare 认证或域名不在该账号下：请确认邮箱、Global API Key 正确，且该域名的主域名在这个账号里"; CERT_WHY="Cloudflare 认证失败"
        elif grep -qiE 'timed? ?out|Could not resolve|Failed to connect|Connection (refused|reset)|SSL connect' "$alog"; then
            echo "  · 网络问题：本机连不上 Let's Encrypt 或 Cloudflare API（检查 DNS、出口 IP 是否可访问外网，刚修改出口 IP 后可用菜单 6 换回）"; CERT_WHY="网络问题"
        elif grep -qiE 'NXDOMAIN|DNS problem|TXT|dnssleep|Verify finished' "$alog"; then
            echo "  · DNS 验证没通过：TXT 记录没生效，稍等几分钟后重试"; CERT_WHY="DNS 验证没通过"
        else
            echo "  · 其它原因，请看上面 acme.sh 的输出"
        fi
        echo "  · 详细日志: ${ACME_SH%/*}/acme.sh.log"
        rm -f "$alog"; return 1
    fi
    rm -f "$alog"

    mkdir -p "$CERT_DIR" || { err "无法创建 $CERT_DIR"; return 1; }
    "$ACME_SH" --install-cert -d "$key" --ecc \
        --key-file "$CERT_DIR/private.key" --fullchain-file "$CERT_DIR/cert.crt" \
        || { err "证书安装到 $CERT_DIR 失败"; return 1; }
    chmod 600 "$CERT_DIR/private.key"

    # 自查: 文件、域名、密钥匹配、有效期、自动续签
    echo "正在自查..."
    if [[ -s $CERT_DIR/cert.crt && -s $CERT_DIR/private.key ]]; then
        echo "  [通过] 已保存: $CERT_DIR/cert.crt 和 $CERT_DIR/private.key"
    else
        echo "  ${R}[失败] 证书文件不存在或为空${N}"; err "证书自查失败"; return 1
    fi
    dre=${p//./\\.}
    if [[ $mode == single ]]; then
        if openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:${d//./\\.}(,|$|[[:space:]])"; then
            echo "  [通过] 证书包含 $d"
        else
            echo "  ${R}[失败] 证书里没有 $d${N}"; bad=1
        fi
    elif openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:\*\.${dre}(,|$|[[:space:]])" &&
       openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:${dre}(,|$|[[:space:]])"; then
        echo "  [通过] 证书包含 *.$p 和 $p（$d 在覆盖范围内）"
    else
        echo "  ${R}[失败] 证书里没有 *.$p 或 $p${N}"; bad=1
    fi
    if [[ $(openssl x509 -in "$CERT_DIR/cert.crt" -noout -pubkey 2>/dev/null | sha256sum) == \
          $(openssl pkey -in "$CERT_DIR/private.key" -pubout 2>/dev/null | sha256sum) ]]; then
        echo "  [通过] 私钥与证书匹配"
    else
        echo "  ${R}[失败] 私钥与证书不匹配${N}"; bad=1
    fi
    end=$(openssl x509 -in "$CERT_DIR/cert.crt" -noout -enddate 2>/dev/null | cut -d= -f2)
    if openssl x509 -in "$CERT_DIR/cert.crt" -noout -checkend 86400 >/dev/null 2>&1; then
        echo "  [通过] 证书有效，到期时间: $end"
    else
        echo "  ${R}[失败] 证书已过期或即将过期: $end${N}"; bad=1
    fi
    if ! crontab -l 2>/dev/null | grep -q 'acme.sh.*--cron'; then
        ensure_cron && "$ACME_SH" --install-cronjob >/dev/null 2>&1
    fi
    if crontab -l 2>/dev/null | grep -q 'acme.sh.*--cron'; then
        echo "  [通过] 已设置自动续签（每天检查，到期前自动续签并覆盖上述两个文件）"
    else
        echo "  ${R}[失败] 没有找到自动续签的定时任务${N}"; bad=1
    fi
    (( bad )) && { err "证书自查未全部通过，请检查上面的失败项"; return 1; }
    if [[ $mode == single ]]; then CERT_RESULT="已申请 $d 的单域名证书"
    else [[ -n $CERT_RESULT && $CERT_RESULT == 沿用* ]] || CERT_RESULT="已申请泛域名证书（*.$p）"; fi
    echo "${G}SSL 证书申请完成${N}"
}

# ---------- 6. 修改出口 IP ----------
change_outbound() {
    local new_ip type
    echo "当前出口 IP: $(current_src || true)"
    choose_ip || return 0
    set_outbound_ip "$new_ip" noask
}

# 域名操作成功后的后续步骤: 出口 IP -> SSL 证书。参数: 域名 新IP
after_dns() {
    local d=$1 ip=$2
    echo
    save_domain "$d"
    set_outbound_ip "$ip"
    echo
    if confirm "是否申请泛域名 SSL 证书（覆盖 $d 所在的整个主域名，已有覆盖它的有效证书会直接跳过；保存到 $CERT_DIR，自动续签）？"; then
        issue_cert "$d"
    fi
    echo
    if confirm "是否在 Xboard 新增节点？（复制节点 $XB_TEMPLATE_ID，节点域名用 $d）"; then
        add_xboard_quick "$d"
    fi
}

# ---------- Xboard 公共函数 ----------
XB_BASE="" XB_PATH="" XB_AUTH="" XB_RES=""

# 调用 Xboard 后台接口，结果存入 XB_RES。参数: 方法 路径 [JSON]
xb_call() {
    local method=$1 path=$2 data=$3 hf="" raw code msg
    local args=(-sS --max-time 30 -A 'Mozilla/5.0' -X "$method"
        -H 'Accept: application/json' -H 'Content-Type: application/json' -w $'\n%{http_code}')
    if [[ -n $XB_AUTH ]]; then
        hf=$(mktemp) || return 1
        chmod 600 "$hf"
        printf 'Authorization: %s\n' "$XB_AUTH" > "$hf"
        args+=(-H "@$hf")
    fi
    [[ -n $data ]] && args+=(--data-binary @-)
    raw=$(curl "${args[@]}" "$XB_BASE$path" <<<"$data")
    local rc=$?
    [[ -n $hf ]] && rm -f "$hf"
    (( rc == 0 )) || { err "连接面板失败，请检查后台地址和网络"; return 1; }
    code=${raw##*$'\n'}
    XB_RES=${raw%$'\n'*}
    if ! jq -e . >/dev/null 2>&1 <<<"$XB_RES"; then
        err "面板返回的不是 JSON（可能被 CDN 或防火墙拦截，也可能后台路径不对，HTTP $code）: $(printf '%s' "$XB_RES" | head -c 100 | tr '\n' ' ')"
        return 1
    fi
    if [[ $code != 2* ]] || [[ $(jq -r '.status // empty' <<<"$XB_RES") == fail ]] \
        || jq -e '.errors' >/dev/null 2>&1 <<<"$XB_RES"; then
        msg=$(jq -r '(.message // .error // "") + (if .errors then " " + ([.errors[]?] | flatten | map(tostring) | join(", ")) else "" end)' <<<"$XB_RES")
        err "面板返回: ${msg:-HTTP $code}"
        return 1
    fi
    return 0
}

# 用 "后台地址!邮箱!密码" 登录 Xboard 后台。参数: 这一整段字符串
xb_login_str() {
    local s=$1 url rest email pass body auth admin
    s=${s%$'\r'}
    [[ $s == *'!'*'!'* ]] || { err "格式不对，应为 后台地址!邮箱!密码"; return 1; }
    url=${s%%!*}; rest=${s#*!}
    email=${rest%%!*}; pass=${rest#*!}
    url=$(echo "$url" | tr -d '[:space:]'); email=$(echo "$email" | tr -d '[:space:]')
    url=${url%%#*}
    [[ $url =~ ^(https?://[^/]+)/([^/?]+) ]] || { err "后台地址格式不对，需要包含后台路径，例如 https://panel.example.com/abcd1234"; return 1; }
    [[ -n $email && -n $pass ]] || { err "邮箱和密码都不能为空"; return 1; }
    XB_BASE=${BASH_REMATCH[1]} XB_PATH=${BASH_REMATCH[2]}
    echo "后台: $XB_BASE/$XB_PATH   账号: $email"
    body=$(E="$email" P="$pass" jq -nc '{email:env.E, password:env.P}')
    if ! xb_call POST /api/v1/passport/auth/login "$body"; then XB_BASE="" XB_PATH=""; return 1; fi
    auth=$(jq -r '.data.auth_data // empty' <<<"$XB_RES")
    admin=$(jq -r '.data.is_admin // empty' <<<"$XB_RES")
    if [[ -z $auth ]]; then err "登录失败，没有拿到令牌"; XB_BASE="" XB_PATH=""; return 1; fi
    if [[ $admin != 1 && $admin != true ]]; then err "该账号不是管理员"; XB_BASE="" XB_PATH=""; return 1; fi
    XB_AUTH=$auth
    echo "${G}登录成功${N}"
}

# 登录 Xboard 后台：优先用已保存的账号（菜单 4 里记录），没有才询问
xb_login() {
    [[ -n $XB_AUTH ]] && return 0
    local s
    if s=$(kv_get "$CRED_FILE" XB_LOGIN); then
        echo "使用已保存的 Xboard 后台账号登录..."
        xb_login_str "$s" && return 0
        [[ -t 0 ]] || { err "已保存的后台账号登录失败（改过密码？请删除 $CRED_FILE 里的 XB_LOGIN 行，到菜单 4 重新输入）"; return 1; }
        echo "已保存的后台账号登录失败，请重新输入"
    fi
    echo
    echo "请输入 后台地址!邮箱!密码 （用 ! 分隔，例如 https://panel.example.com/abcd1234!admin@example.com!密码）"
    read -rsp "输入（不会显示）: " s
    echo
    xb_login_str "$s"
}

xb_rollback_machine() {
    confirm "是否删除刚才新建的服务器（机器）ID $2？" || return 0
    xb_call POST "$1/machine/drop" "$(jq -nc --argjson id "$2" '{id:$id}')" && echo "已删除服务器 ID $2"
}

# ---------- 7. Xboard 一键添加服务器和节点（复制模板节点） ----------
XB_TEMPLATE_ID=${XB_TEMPLATE_ID:-292}   # 复制哪个节点（可用环境变量 XB_TEMPLATE_ID 临时改）
XB_WAIT_SECS=${XB_WAIT_SECS:-60}        # 安装后等待面板收到连接的最长秒数
XB_WAIT_STEP=${XB_WAIT_STEP:-5}

# 卸载本机已有的 xboard-node（--purge 会清除旧配置）。已有节点在运行时直接安装会出错，所以安装前先执行一次。
# 卸载失败（比如本来就没装）只提示，不中断安装。
XB_UNINSTALL_URL=${XB_UNINSTALL_URL:-https://raw.githubusercontent.com/cedar2025/xboard-node/dev/install.sh}
xb_uninstall_old() {
    local sh="bash" rc
    [[ $EUID -eq 0 ]] || sh="sudo bash"
    if command -v xboard-node >/dev/null || systemctl list-unit-files 2>/dev/null | grep -qi xboard-node; then
        echo "检测到本机已有 xboard-node，先卸载旧的（--purge）..."
    else
        echo "先执行一次卸载（本机没有检测到旧的 xboard-node，失败可忽略）..."
    fi
    curl -fsSL "$XB_UNINSTALL_URL" | $sh -s -- uninstall --purge --yes
    local ps=("${PIPESTATUS[@]}")
    rc=${ps[0]}; (( rc == 0 )) && rc=${ps[1]}
    if (( rc == 0 )); then echo "  [通过] 旧的 xboard-node 已卸载"
    else echo "  ${R}[提示] 卸载返回 $rc（可能本来就没装），继续安装${N}"; fi
}

# 安装前检查: 能否访问安装脚本和面板、是否 root、是否已安装。参数: 安装命令。有未通过项返回 1
xb_preflight() {
    local cmd=$1 url panel code bad=0
    url=$(grep -oE 'https://[^ |]*install\.sh' <<<"$cmd" | head -n 1)
    panel=$(sed -nE "s/.*--panel '([^']+)'.*/\\1/p" <<<"$cmd" | head -n 1)
    [[ -n $panel ]] || panel=$(sed -nE 's/.*--panel ([^ ]+).*/\1/p' <<<"$cmd" | head -n 1)
    echo "安装前检查:"
    if [[ $EUID -eq 0 ]] || command -v sudo >/dev/null; then echo "  [通过] 有安装权限"
    else echo "  ${R}[未通过] 不是 root，也没有 sudo${N}"; bad=1; fi
    if command -v systemctl >/dev/null; then echo "  [通过] 系统有 systemd"
    else echo "  ${R}[未通过] 没有 systemd，节点服务可能装不上${N}"; bad=1; fi
    if [[ -n $url ]] && curl -fsSI -m 10 -o /dev/null "$url" 2>/dev/null; then echo "  [通过] 能访问安装脚本 $url"
    else echo "  ${R}[未通过] 访问不了安装脚本 ${url:-（命令里没找到地址）}（这台服务器可能连不上 GitHub）${N}"; bad=1; fi
    if [[ -n $panel ]]; then
        code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$panel" 2>/dev/null); code=${code//[[:space:]]/}
        if [[ -n $code && $code != 000 ]]; then echo "  [通过] 能访问面板 $panel (HTTP $code)"
        else echo "  ${R}[未通过] 这台服务器访问不了面板 $panel${N}"; bad=1; fi
    else
        echo "  ${R}[未通过] 命令里没找到面板地址${N}"; bad=1
    fi
    if command -v xboard-node >/dev/null || systemctl list-unit-files 2>/dev/null | grep -qi xboard-node; then
        echo "  [提示] 这台服务器好像已经装过 xboard-node，安装前会先卸载旧的（--purge，旧配置会被清除）"
    fi
    return $bad
}

# 等待面板收到这台服务器（机器）的连接。参数: api2 机器ID
xb_wait_machine() {
    local api2=$1 mid=$2 waited=0 seen
    echo "等待面板收到这台服务器的连接（最多 ${XB_WAIT_SECS} 秒）..."
    while (( waited <= XB_WAIT_SECS )); do
        if xb_call GET "$api2/machine/fetch" 2>/dev/null; then
            seen=$(jq -r --argjson id "$mid" '.data[]? | select(.id==$id) | .last_seen_at // empty' <<<"$XB_RES")
            [[ -n $seen && $seen != null ]] && return 0
        fi
        (( waited >= XB_WAIT_SECS )) && break
        sleep "$XB_WAIT_STEP"; waited=$((waited + XB_WAIT_STEP))
    done
    return 1
}

# 把新节点排到最后（排序值 = 现有最大值 + 1）。任何失败都只提示，绝不影响后面的流程
xb_sort_last() {
    local id=$1 api2 nodes node target cur payload
    api2="/api/v2/$XB_PATH/server"
    {
        xb_call GET "$api2/manage/getNodes" || return 1
        nodes=$XB_RES
    } 2>/dev/null || return 1
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$nodes")
    [[ -n $node ]] || return 1
    target=$(jq -r --argjson id "$id" '([.data[]? | select(.id != $id) | (.sort // 0 | tonumber? // 0)] | max // 0) + 1' <<<"$nodes")
    [[ $target =~ ^[0-9]+$ ]] || return 1
    cur=$(jq -r '(.sort // 0) | tostring' <<<"$node")
    [[ $cur == "$target" ]] && return 0
    # 做法 1: 保存节点时带上 sort
    payload=$(xb_payload "$node" "$(jq -r '.host' <<<"$node")" | jq -c --argjson s "$target" '.sort = $s')
    if xb_call POST "$api2/manage/save" "$payload" 2>/dev/null \
       && xb_call GET "$api2/manage/getNodes" 2>/dev/null \
       && [[ $(jq -r --argjson id "$id" '.data[]? | select(.id==$id) | (.sort // 0) | tostring' <<<"$XB_RES") == "$target" ]]; then
        return 0
    fi
    # 做法 2: 面板自带的排序接口
    if xb_call POST "$api2/manage/sort" "$(jq -nc --argjson id "$id" --argjson o "$target" '[{id:$id, order:$o}]')" 2>/dev/null \
       && xb_call GET "$api2/manage/getNodes" 2>/dev/null \
       && [[ $(jq -r --argjson id "$id" '.data[]? | select(.id==$id) | (.sort // 0) | tostring' <<<"$XB_RES") == "$target" ]]; then
        return 0
    fi
    return 1
}

add_xboard_quick() {
    local pre_host=$1
    local api2 nodes_json tpl ttype mname node_name node_host mid mcmd cmd before after_json newids newid
    local payload final_json bad=0 rc seen_ok
    need_tools || return 1
    xb_login || return 1
    api2="/api/v2/$XB_PATH/server"

    # 1. 读取并检查模板节点
    xb_call GET "$api2/manage/getNodes" || return 1
    nodes_json=$(jq -c '.data // []' <<<"$XB_RES")
    tpl=$(jq -c --argjson id "$XB_TEMPLATE_ID" '.[] | select(.id==$id)' <<<"$nodes_json")
    [[ -n $tpl ]] || { err "面板里没有 ID 为 $XB_TEMPLATE_ID 的模板节点"; return 1; }
    ttype=$(jq -r '.type' <<<"$tpl")
    echo
    echo "模板节点 $XB_TEMPLATE_ID: $(jq -r '"\(.name)（协议 \(.type)，\(.host):\(.port)，后端端口 \(.server_port)，倍率 \(.rate)）"' <<<"$tpl")"
    echo "新节点会复制它的全部设置，只替换节点名称和节点域名"
    echo

    # 2. 输入
    read -rp "请输入新服务器的名称: " mname
    [[ -n ${mname//[[:space:]]/} ]] || { err "服务器名称不能为空"; return 1; }
    read -rp "请输入新节点的名称: " node_name
    [[ -n ${node_name//[[:space:]]/} ]] || { err "节点名称不能为空"; return 1; }
    if [[ -n $pre_host ]]; then
        node_host=$pre_host
        echo "节点域名: $node_host（沿用刚才设置解析的域名）"
    else
        read -rp "请输入节点域名: " node_host
    fi
    node_host=$(echo "$node_host" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    node_host=${node_host%.}
    [[ $node_host =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && $node_host == *.* ]] || { err "节点域名格式不正确"; return 1; }

    echo
    echo "即将执行:"
    echo "  1) 在面板新建服务器: $mname"
    echo "  2) 复制节点 $XB_TEMPLATE_ID 新建节点: $node_name | $node_host（其余设置不变）并绑定到新服务器"
    echo "  3) 获取 xboard-node 安装命令，先做安装前检查，再在这台服务器上执行"
    confirm "确认执行？" || { echo "已取消"; return 0; }

    # 3. 新建服务器（机器）
    xb_call POST "$api2/machine/save" "$(jq -nc --arg n "$mname" '{name:$n}')" || return 1
    mid=$(jq -r '.data.id // empty' <<<"$XB_RES")
    mcmd=$(jq -r '.data.install_command // empty' <<<"$XB_RES")
    [[ $mid =~ ^[0-9]+$ ]] || { err "没能读取到新服务器的 ID，请到后台核对"; return 1; }
    echo "已新建服务器: ID $mid ($mname)"

    # 4. 复制模板新建节点
    before=$(jq -c '[.[].id]' <<<"$nodes_json")
    payload=$(jq -c --arg name "$node_name" --arg host "$node_host" --argjson mid "$mid" '
        {type, name:$name, show, group_ids, route_ids, parent_id, machine_id:$mid, enabled, host:$host, port,
         server_port, tags, excludes, ips, rate, rate_time_enable, rate_time_ranges,
         custom_outbounds, custom_routes, cert_config, protocol_settings, transfer_enable}
        | with_entries(select(.value != null))' <<<"$tpl")
    if ! xb_call POST "$api2/manage/save" "$payload"; then
        xb_rollback_machine "$api2" "$mid"
        return 1
    fi
    xb_call GET "$api2/manage/getNodes" || { err "创建后无法重新读取节点列表，请到后台核对"; return 1; }
    after_json=$(jq -c '.data // []' <<<"$XB_RES")
    newids=$(jq -c --argjson b "$before" '[.[].id] - $b' <<<"$after_json")
    if [[ $(jq 'length' <<<"$newids") != 1 ]]; then
        err "没有找到新建的节点（或同时多出了几个），请到后台核对"; return 1
    fi
    newid=$(jq -r '.[0]' <<<"$newids")
    echo "已新建节点: ID $newid ($node_name)"
    if xb_sort_last "$newid"; then
        echo "  [通过] 新节点已排到最后"
    else
        echo "  [提示] 排序没有设置成功（不影响使用），需要时请到后台手动调整节点 $newid 的排序"
    fi

    # 5. 自查: 重新读取，核对名称、域名、绑定，以及其余设置是否与模板一致
    echo "正在自查..."
    if xb_call GET "$api2/manage/getNodes"; then
        final_json=$(jq -c '.data // []' <<<"$XB_RES")
        if jq -e --argjson id "$newid" --argjson t "$tpl" --arg name "$node_name" --arg host "$node_host" --argjson mid "$mid" '
            .[] | select(.id==$id)
            | def b: if type=="boolean" then . elif type=="number" then (. != 0) else (. == "1" or . == "true") end;
              (.name==$name and .host==$host and .type==$t.type and ((.machine_id // 0)|tonumber)==$mid
               and ((.port|tostring)==($t.port|tostring)) and ((.server_port|tostring)==($t.server_port|tostring))
               and ((.rate|tonumber)==($t.rate|tonumber)) and ((.show|b)==($t.show|b)))' \
            >/dev/null 2>&1 <<<"$final_json"; then
            echo "  [通过] 节点 $newid: 名称、域名、服务器绑定正确，协议、端口、倍率、显示状态与模板一致"
        else
            echo "  ${R}[失败] 节点 $newid 的信息与预期不一致，请到后台核对${N}"; bad=1
        fi
        if jq -e --argjson id "$newid" --argjson t "$tpl" '.[] | select(.id==$id) | .protocol_settings == $t.protocol_settings and .group_ids == $t.group_ids' \
            >/dev/null 2>&1 <<<"$final_json"; then
            echo "  [通过] 协议设置和权限组与模板完全一致"
        else
            echo "  [提示] 协议设置或权限组与模板有细微差别（面板可能做了规范化），请在后台看一眼"
        fi
    else
        echo "  ${R}[失败] 无法重新读取节点列表${N}"; bad=1
    fi
    if jq -e --argjson id "$newid" '.[] | select(.id==$id) | (.show==false or .show==0 or .show=="0")' >/dev/null 2>&1 <<<"$final_json"; then
        echo "  [提示] 新节点创建时是未启用（不显示）状态；安装成功并确认服务器连上面板后，会自动启用"
    fi
    if (( bad )); then
        err "自查未全部通过，请到后台核对节点信息"
        confirm "是否仍继续获取安装命令并安装 xboard-node？" || return 1
    fi

    # 6. 获取安装命令（以面板当前返回为准，取不到就用创建服务器时返回的）
    if xb_call GET "$api2/machine/installCommand?id=$mid" 2>/dev/null; then
        cmd=$(jq -r '.data.command // empty' <<<"$XB_RES")
    fi
    [[ -n $cmd ]] || cmd=$mcmd
    [[ -n $cmd ]] || { err "没能获取到安装命令，请到后台「服务器」页面复制"; return 1; }
    echo
    echo "xboard-node 安装命令:"
    echo "  $cmd"
    echo
    if ! xb_preflight "$cmd"; then
        echo
        echo "${R}检查有未通过的项目，先不执行安装。${N}节点和服务器已经建好，解决问题后可手动执行上面的命令。"
        confirm "是否仍然强制执行安装命令？" || return 1
    else
        echo
        confirm "检查全部通过，是否现在在这台服务器上执行安装命令？（会先卸载本机已有的 xboard-node）" || { echo "已跳过安装，需要时可手动执行上面的命令"; return 0; }
    fi

    # 7. 先卸载本机已有的 xboard-node（已在运行时直接安装会出错），再执行安装并验证
    [[ $EUID -eq 0 ]] && cmd=${cmd//sudo /}
    xb_uninstall_old
    bash -c "$cmd"
    rc=$?
    if (( rc != 0 )); then
        err "安装命令执行失败（退出码 $rc），节点和服务器已建好，可重试上面的命令"; return 1
    fi
    echo "  [通过] 安装命令执行完成"
    systemctl list-units --all --type=service --no-legend 2>/dev/null | grep -i xboard-node | sed 's/^/  [服务] /' | head -n 3
    if xb_wait_machine "$api2" "$mid"; then
        echo "  [通过] 面板已收到这台服务器的连接"
        xb_enable_node "$newid" || echo "${R}[提示] 自动启用没成功，请到后台手动启用节点 $newid${N}"
        echo "${G}全部完成: 服务器 ID $mid，节点 ID $newid${N}"
    else
        echo "  [提示] ${XB_WAIT_SECS} 秒内面板还没有收到这台服务器的连接，可能仍在启动。节点保持未启用状态，连上后请到后台启用（或稍后再运行本菜单检查）"
        echo "${G}安装已执行: 服务器 ID $mid，节点 ID $newid${N}"
    fi
}

# ---------- 8. 自动更换 IP（也可以用 `bash cf-ip.sh -auto` 直接运行）----------
# 流程: 读取记录的域名 → 输入 Cloudflare 账号 → 测试各 IPv4 连通性 → 把解析改成连通最好的 IP → 出口 IP 同步改成该 IP（全程不再确认）
# 可连通的标准: 6 个三网节点里至少通 AUTO_MIN_OK 个（默认 1）。可用环境变量 CF_EMAIL / CF_KEY 免输入账号。
AUTO_MIN_OK=${AUTO_MIN_OK:-1}
AUTO_RETEST_SECS=${AUTO_RETEST_SECS:-30}   # 判定不通后，等多少秒复测

# 测试每个本机 IPv4 的连通数，结果存入 OKC[序号]（序号与 IPS 对应）
# ---------- 没有可用 IP 时隐藏 vless 节点 ----------
# 节点当前是否显示。返回 0=显示 1=隐藏 2=读取失败。参数: 节点ID（需要已登录 Xboard）
xb_node_visible() {
    local id=$1 node
    xb_call GET "/api/v2/$XB_PATH/server/manage/getNodes" 2>/dev/null || return 2
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
    [[ -n $node ]] || return 2
    jq -e 'def b: if type=="boolean" then . elif type=="number" then (. != 0) else (. == "1" or . == "true") end; (.show | b)' >/dev/null 2>&1 <<<"$node"
    case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}

# 隐藏节点（show=false），回读确认。参数: 节点ID
xb_hide_node() {
    local id=$1 api2 node payload
    api2="/api/v2/$XB_PATH/server"
    xb_call GET "$api2/manage/getNodes" || return 1
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
    [[ -n $node ]] || { err "Xboard 里没有 ID 为 $id 的节点"; return 1; }
    payload=$(xb_payload "$node" "$(jq -r '.host' <<<"$node")" | jq -c '.show = false')
    xb_call POST "$api2/manage/save" "$payload" || return 1
    xb_node_visible "$id"
    (( $? == 1 )) || { err "已提交隐藏，但回读时节点 $id 仍是显示状态"; return 1; }
}

# 记录的 vless 节点 ID 列表（可以绑定多个，逗号或空格分隔），每行一个
vless_ids() {
    local v
    v=$(kv_get "$DOMAIN_CONF" VLESS_NODE_ID) || return 1
    printf '%s\n' "$v" | sed -E 's/[,，[:space:]]+/\n/g' | grep -E '^[0-9]+$'
}

# 刷新隐藏状态 HIDE_ST（空 / hidden / admin_opened）。我们隐藏过但节点现在是显示的 = 管理员手动打开了，记为 admin_opened，之后不再隐藏
HIDE_ST=""
hide_state_refresh() {
    local id ids=()
    HIDE_ST=$(kv_get "$DOMAIN_CONF" HIDE_STATE) || HIDE_ST=""
    [[ $HIDE_ST == hidden ]] || return 0
    mapfile -t ids < <(vless_ids) ; (( ${#ids[@]} )) || return 0
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null || return 0
    xb_login >/dev/null 2>&1 || return 0
    for id in "${ids[@]}"; do
        xb_node_visible "$id"
        if (( $? == 0 )); then
            HIDE_ST=admin_opened
            kv_set "$DOMAIN_CONF" HIDE_STATE admin_opened 644
            echo "节点 $id 之前被脚本隐藏，现在是显示状态（管理员手动打开了），不会再自动隐藏。"
            return 0
        fi
    done
}

# 确认没有可用 IP 时调用: 需要的话隐藏所有绑定的 vless 节点。全部都处于隐藏状态返回 0，否则返回 1
hide_node_if_needed() {
    local id rc ids=() bad=0
    hide_state_refresh
    if [[ $HIDE_ST == admin_opened ]]; then echo "管理员手动打开过节点，这次不再自动隐藏。"; return 1; fi
    mapfile -t ids < <(vless_ids)
    (( ${#ids[@]} )) || { echo "（没有记录 vless 节点 ID，不隐藏节点）"; return 1; }
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null || { echo "（没有记录 Xboard 后台账号，不隐藏节点）"; return 1; }
    xb_login >/dev/null 2>&1 || { echo "${R}[提示] 登录 Xboard 失败，没有隐藏节点${N}"; return 1; }
    for id in "${ids[@]}"; do
        xb_node_visible "$id"; rc=$?
        case $rc in
            1) echo "节点 $id 已经是隐藏状态" ;;
            0) if xb_hide_node "$id"; then
                   echo "  [通过] 没有可用 IP，已在 Xboard 后台隐藏 vless 节点 $id"
               else
                   echo "${R}[提示] 隐藏节点 $id 没有成功${N}"; bad=1
               fi ;;
            *) echo "${R}[提示] 读取 Xboard 节点 $id 的状态失败，没有隐藏${N}"; bad=1 ;;
        esac
    done
    (( bad == 0 )) || return 1
    kv_set "$DOMAIN_CONF" HIDE_STATE hidden 644
    echo "（有可用 IP 后会自动换域名并重新显示）"
}

# 复测后仍然没有可用 IP: 隐藏节点并推送
no_usable_handler() {
    local msg
    echo "${R}[提示] 没有可用的连通 IP：所有 IPv4 到三网节点都不通（至少要通 ${AUTO_MIN_OK} 个）。解析和出口 IP 都没有改动。${N}"
    if hide_node_if_needed; then
        msg="$(tg_name) 节点被墙❌，所有 IP 都不通，已隐藏节点，需要处理。"
    else
        msg="$(tg_name) 节点被墙❌，所有 IP 都不通，需要处理。"
    fi
    tg_alert_once NOUSABLE 6 "$msg"
}

probe_counts() {
    local i j host port tmp status okc
    OKC=()
    tmp=$(mktemp -d) || { err "无法创建临时目录"; return 1; }
    for i in "${!IPS[@]}"; do
        [[ ${IPS[$i]} == *:* ]] && continue
        for j in "${!PROBES[@]}"; do
            read -r _ host port <<<"${PROBES[$j]}"
            probe "${IPS[$i]}" "$host" "$port" > "$tmp/$i.$j" &
        done
    done
    wait
    for i in "${!IPS[@]}"; do
        [[ ${IPS[$i]} == *:* ]] && continue
        okc=0
        for j in "${!PROBES[@]}"; do
            read -r status _ < "$tmp/$i.$j"
            [[ $status == ok ]] && okc=$((okc+1))
        done
        OKC[$i]=$okc
    done
    rm -rf "$tmp"
}

# 从 OKC 里选最优 IP（使用调用者的 OKC IPS old_ip def4，设置 bestn pick）。没有可用 IP 返回 1
pick_best() {
    local i
    bestn=-1 pick=-1
    for i in "${!IPS[@]}"; do
        [[ ${IPS[$i]} == *:* ]] && continue
        (( OKC[i] >= AUTO_MIN_OK && OKC[i] > bestn )) && bestn=${OKC[$i]}
    done
    (( bestn >= 0 )) || return 1
    for i in "${!IPS[@]}"; do
        [[ ${IPS[$i]} == *:* ]] && continue
        (( OKC[i] == bestn )) || continue
        if [[ -n $old_ip && ${IPS[$i]} == "$old_ip" ]]; then pick=$i; break; fi
        if (( pick < 0 )) || [[ ${IPS[$i]} == "$def4" ]]; then pick=$i; fi
    done
    return 0
}

auto_change() {
    local domain zone_id="" records=() records_json rows=() row i n ip total=${#PROBES[@]}
    local record_id="" old_ip="" proxied=false body def4 bestn=-1 pick=-1 new_ip chk
    local OKC=() oi tip
    need_tools || return 1
    load_ips
    (( ${#IPS[@]} )) || { err "未检测到 IP 地址"; return 1; }

    # 1. 记录的域名
    if ! domain=$(saved_domain); then
        echo "${R}[提示] 没有记录的域名（$DOMAIN_CONF 不存在或为空）。${N}"
        echo "请先用菜单 2 / 3 / 5 设置一次域名解析，或在菜单 4 输入一次域名，之后再运行自动更换。"
        return 1
    fi
    echo "当前记录的域名: ${G}${domain}${N}"

    # 2. Cloudflare 账号
    [[ -z $EMAIL ]] && EMAIL=${CF_EMAIL:-}
    [[ -z $KEY ]] && KEY=${CF_KEY:-}
    login || return 1
    find_zone || return 1
    get_records || return 1
    if printf '%s\n' "${records[@]}" | grep -q ' CNAME '; then
        err "$domain 是 CNAME 记录，不能自动改为 A 记录，请先在 Cloudflare 后台处理"; return 1
    fi
    for row in "${records[@]}"; do [[ $row == *" A "* ]] && rows+=("$row"); done
    cleanup_old_domain
    rotate_resume_pending
    if (( ${#rows[@]} )); then
        read -r record_id _ old_ip proxied <<<"${rows[0]}"
        (( ${#rows[@]} > 1 )) && echo "${R}[提示] 该域名有 ${#rows[@]} 条 A 记录，只处理第一条（$old_ip）${N}"
        echo "当前解析: ${G}${old_ip}${N}"
    else
        echo "当前解析: （没有 A 记录，将新建）"
    fi

    # 3. 测试连通性
    echo "正在测试各 IPv4 到三网节点的连通性（约 10 秒）..."
    probe_counts || return 1
    def4=$(ip -4 route get 114.114.114.114 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
    echo
    for i in "${!IPS[@]}"; do
        ip=${IPS[$i]}
        if [[ $ip == *:* ]]; then continue; fi
        echo "$((i+1)). ${NICS[$i]}  $ip  ${OKC[$i]}/${total} 通$([[ $ip == "$old_ip" ]] && echo "  (当前解析)")"
    done
    echo

    # 4. 没有可用 IP? 先等一会儿复测，避免一时的网络波动误判
    if ! pick_best; then
        echo "${R}没有可用的连通 IP${N}，${AUTO_RETEST_SECS} 秒后复测..."
        sleep "$AUTO_RETEST_SECS"
        probe_counts || return 1
        if ! pick_best; then
            no_usable_handler
            return 2
        fi
        echo "复测后有可用 IP 了，继续。"
    fi
    kv_del "$DOMAIN_CONF" TG_LAST_NOUSABLE

    # 4.5 之前因为没有可用 IP 隐藏过节点，现在有可用 IP 了: 直接换域名并重新显示节点
    hide_state_refresh
    if [[ $HIDE_ST == hidden ]]; then
        echo "${G}之前因没有可用 IP 隐藏了节点，现在有可用 IP 了${N}，执行换域名并重新显示节点。"
        rotate_ready || return 1
        ROT_REASON="之前没有可用 IP，现在恢复" ROT_OLD_IP=${old_ip}
        rotate_core "${IPS[$pick]}"
        return $?
    fi

    # 5. 检测: 当前解析的 IP 对所有节点都不通 → 等一会儿复测，仍然全部不通就判定被封，执行换域名（同菜单 9）
    oi=-1
    for i in "${!IPS[@]}"; do [[ -n $old_ip && ${IPS[$i]} == "$old_ip" ]] && oi=$i; done
    tip=$old_ip
    if (( oi < 0 )) && [[ -n $def4 ]]; then
        # 解析的 IP 不是本机网卡上的 IP（比如 AWS 的公网 NAT）: 用默认出口的本机 IP 代为检测
        for i in "${!IPS[@]}"; do [[ ${IPS[$i]} == "$def4" ]] && oi=$i; done
        (( oi >= 0 )) && { tip=$def4; echo "解析的 IP ${old_ip:-（无）} 不是本机网卡上的 IP，用默认出口 $def4 代为检测"; }
    fi
    if (( oi < 0 )) || [[ ${IPS[$oi]} == *:* ]]; then
        echo "没有办法检测当前解析的 IP，没有做任何改动。"
        return 0
    fi
    if (( OKC[oi] > 0 )); then
        echo "${G}当前 IP 正常${N}（${OKC[oi]}/${total} 个节点能通），无需换域名。"
        [[ $HIDE_ST == admin_opened ]] && kv_del "$DOMAIN_CONF" HIDE_STATE
        kv_del "$DOMAIN_CONF" TG_LAST_BLOCK
        return 0
    fi
    echo "${R}当前检测的 IP $tip 对 ${total} 个节点全部不通${N}，${AUTO_RETEST_SECS} 秒后复测..."
    sleep "$AUTO_RETEST_SECS"
    probe_counts || return 1
    if (( OKC[oi] > 0 )); then
        echo "复测恢复（${OKC[oi]}/${total} 通），不判定被封，没有改动。"
        [[ $HIDE_ST == admin_opened ]] && kv_del "$DOMAIN_CONF" HIDE_STATE
        kv_del "$DOMAIN_CONF" TG_LAST_BLOCK
        return 0
    fi
    pick_best || { no_usable_handler; return 2; }
    echo "复测仍然全部不通，判定 IP 被封，开始换域名"
    rotate_ready || { echo "${R}[提示] 缺少换域名所需的记录，请先到菜单 4 记录 Xboard 登录和 vless 节点 ID。没有改动。${N}"; return 1; }
    tg_alert_once BLOCK 6 "$(tg_name) 节点被墙❌，正在自动修复。"
    ROT_REASON="当前 IP $tip 对 ${total} 个节点全部不通（已复测）" ROT_OLD_IP=${old_ip:-$tip}
    rotate_core "${IPS[$pick]}"
}

# ---------- 10. Telegram 推送（换域名结果、无可用 IP 提醒）----------
TG_API_BASE=${TG_API_BASE:-https://api.telegram.org}
TG_TOKEN_V="" TG_CHAT_V="" TG_RES=""
TG_RETRY_WAIT=${TG_RETRY_WAIT:-2}

# 读取已保存的机器人 token 和 chat ID。没设置返回 1
tg_load() {
    TG_TOKEN_V=$(kv_get "$CRED_FILE" TG_TOKEN) && TG_CHAT_V=$(kv_get "$CRED_FILE" TG_CHAT) || { TG_TOKEN_V="" TG_CHAT_V=""; return 1; }
}

tg_name() { kv_get "$DOMAIN_CONF" TG_NAME || hostname; }

# 调用 Telegram Bot API。参数: 方法 [curl 额外参数]；使用 TG_TOKEN_V，结果放在 TG_RES。token 通过权限 600 的临时配置文件传给 curl，不出现在进程列表里
tg_call() {
    local method=$1 cf; shift
    cf=$(mktemp) || return 1
    chmod 600 "$cf"
    printf 'url = "%s/bot%s/%s"\n' "${TG_API_BASE%/}" "$TG_TOKEN_V" "$method" > "$cf"
    TG_RES=$(curl -sS --max-time 15 -K "$cf" "$@" 2>&1)
    rm -f "$cf"
    jq -e '.ok == true' >/dev/null 2>&1 <<<"$TG_RES"
}

# 发送一条文本（纯文本，不解析格式）。失败只提示，绝不影响主流程。没设置推送时什么都不做
tg_send() {
    local text=$1 i
    [[ -n $TG_TOKEN_V && -n $TG_CHAT_V ]] || tg_load || return 0
    for i in 1 2 3; do
        if tg_call sendMessage --data-urlencode "chat_id=$TG_CHAT_V" --data-urlencode "text=$text" -d disable_web_page_preview=true; then
            echo "  [通过] 已推送到 Telegram"; return 0
        fi
        (( i < 3 )) && sleep "$TG_RETRY_WAIT"
    done
    echo "${R}[提示] Telegram 推送失败: $(jq -r '.description // empty' <<<"$TG_RES" 2>/dev/null | head -c 120)（不影响换域名）${N}"
    return 1
}

# 同一类提醒在若干小时内只推一次。参数: 键 小时数 文本
tg_alert_once() {
    local key=$1 hours=$2 text=$3 last now
    tg_load || return 0
    last=$(kv_get "$DOMAIN_CONF" "TG_LAST_$key") || last=0
    now=$(date +%s)
    (( now - last >= hours * 3600 )) || { echo "（Telegram 提醒 $hours 小时内已推送过，这次不重复推送）"; return 0; }
    tg_send "$text" && kv_set "$DOMAIN_CONF" "TG_LAST_$key" "$now" 644
    return 0
}

tg_now() { date '+%Y-%m-%d %H:%M %Z'; }

# 换域名结果推送。参数: ok | fail
# 证书步骤的"软"版本（换域名用）: 目录里已有覆盖新域名的有效证书（泛域名或这个域名的单域名证书）就直接使用；
# 否则直接申请新域名自己的单域名证书（名字组合每次都是新的，不会撞 Let's Encrypt 的"同一组名字每周 5 张"限制）。失败也不中断，永远返回 0
issue_cert_soft() {
    local d=$1 p end dre ddre
    p=$(cert_base "$d"); dre=${p//./\\.}; ddre=${d//./\\.}
    CERT_RESULT="" CERT_WHY=""
    if [[ -s $CERT_DIR/cert.crt && -s $CERT_DIR/private.key ]] \
       && openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:(\*\.${dre}|${ddre})(,|$|[[:space:]])" \
       && openssl x509 -in "$CERT_DIR/cert.crt" -noout -checkend 0 >/dev/null 2>&1 \
       && [[ $(openssl x509 -in "$CERT_DIR/cert.crt" -noout -pubkey 2>/dev/null | sha256sum) == \
             $(openssl pkey -in "$CERT_DIR/private.key" -pubout 2>/dev/null | sha256sum) ]]; then
        end=$(openssl x509 -in "$CERT_DIR/cert.crt" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
        CERT_RESULT="沿用目录里现有的证书（覆盖 $d，到期 $end），没有重新申请"
        echo "  [通过] $CERT_DIR 里已有覆盖 $d 的有效证书（到期 $end），直接使用，不重新申请"
        openssl x509 -in "$CERT_DIR/cert.crt" -noout -checkend 604800 >/dev/null 2>&1 \
            || echo "  ${R}[提示] 这张证书 7 天内到期，请确认 acme.sh 的自动续签正常${N}"
        return 0
    fi
    issue_cert "$d" single && return 0
    CERT_RESULT="申请失败（${CERT_WHY:-原因见日志}），也没有可用的现有证书（nowhere 的 TLS 可能不可用，vless 不受影响）"
    echo "${R}[提示] 证书申请失败，也没有可用的现有证书，仍继续后面的步骤（vless 不需要证书）${N}"
    return 0
}

ROT_INTERACTIVE=0 ROT_REASON="" ROT_OLD_IP="" ROT_NEW_IP="" ROT_ERR="" CERT_RESULT="" CERT_WHY="" ST_VLESS="未执行" ST_NOWHERE="未执行"
tg_notify_rotate() {
    local name
    tg_load || return 0
    name=$(tg_name)
    if [[ $ST_VLESS == *已启用* ]]; then
        tg_send "⚠️ ${name} 线路 nowhere 没有同步完成，请登录服务器查看。"
    else
        tg_send "⚠️ ${name} 线路自动换域名没有完全成功，请登录服务器查看。"
    fi
    return 0
}

# vless 节点已重装并启用: 马上推送修复成功，清掉隐藏状态和"被墙"提醒的去重记录（不等 nowhere 等后续步骤）
vless_ok_notify() {
    kv_set "$DOMAIN_CONF" SYNC_VLESS_DONE 1 644
    kv_del "$DOMAIN_CONF" HIDE_STATE
    kv_del "$DOMAIN_CONF" TG_LAST_BLOCK
    kv_del "$DOMAIN_CONF" TG_LAST_NOUSABLE
    tg_send "$(tg_name)节点修复成功✅，用户需更新订阅获取。"
}

# 菜单 10: Telegram 推送设置
tg_setup() {
    local token chat name how bot upd ans
    read -rsp "请输入机器人 token（来自 @BotFather；建议用专门通知的机器人，不要用群验证机器人；直接回车取消）: " token; echo
    token=$(echo "$token" | tr -d '[:space:]')
    [[ -n $token ]] || { echo "已取消"; return 0; }
    TG_TOKEN_V=$token
    if ! tg_call getMe; then
        err "token 无效或连不上 Telegram: $(jq -r '.description // empty' <<<"$TG_RES" 2>/dev/null | head -c 100)"; TG_TOKEN_V=""; return 1
    fi
    bot=$(jq -r '.result.username // "?"' <<<"$TG_RES")
    echo "机器人: @$bot"
    echo "怎么获得 chat ID？"
    echo "  1. 手动输入（推荐。个人用数字 ID，可向 @userinfobot 发消息获得；群聊是负数）"
    echo "  2. 自动识别（先给这个机器人发一句话；群聊要先把机器人拉进群并在群里发一句话）"
    read -rp "请选择 [1]: " how
    chat=""
    if [[ $how == 2 ]]; then
        if tg_call getWebhookInfo && [[ -n $(jq -r '.result.url // empty' <<<"$TG_RES") ]]; then
            echo "${R}这个机器人设置了 webhook，不能自动识别（会影响它原来的功能），请手动输入${N}"
        elif tg_call getUpdates -d limit=20; then
            upd=$(jq -r '[.result[] | (.message // .channel_post // .my_chat_member) | select(.chat) | .chat] | last // empty | "\(.id)|\(.title // .username // .first_name // "")|\(.type)"' <<<"$TG_RES")
            if [[ -n $upd ]]; then
                echo "识别到: ${upd#*|}  ID: ${upd%%|*}"
                confirm "使用这个 chat ID 吗？" && chat=${upd%%|*}
            else
                echo "没有读到消息。请先给机器人发一句话，再重新进入设置"
            fi
        else
            echo "${R}读取失败: $(jq -r '.description // empty' <<<"$TG_RES" 2>/dev/null | head -c 100)${N}"
        fi
    fi
    if [[ -z $chat ]]; then
        read -rp "请输入 chat ID（直接回车取消）: " chat
        chat=$(echo "$chat" | tr -d '[:space:]')
        [[ -n $chat ]] || { echo "已取消"; TG_TOKEN_V=""; return 0; }
    fi
    [[ $chat =~ ^-?[0-9]+$ || $chat =~ ^@[A-Za-z0-9_]+$ ]] || { err "chat ID 格式不对（数字，或 @频道名）"; TG_TOKEN_V=""; return 1; }
    read -rp "服务器名称（推送里显示，直接回车 = $(hostname)）: " name
    name=$(echo "$name" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    TG_CHAT_V=$chat
    if tg_send "✅ Telegram 推送设置成功
服务器：${name:-$(hostname)}
时间：$(tg_now)"; then
        kv_set "$CRED_FILE" TG_TOKEN "$token" 600 && kv_set "$CRED_FILE" TG_CHAT "$chat" 600 || { err "保存失败"; return 1; }
        if [[ -n $name ]]; then kv_set "$DOMAIN_CONF" TG_NAME "$name" 644; else kv_del "$DOMAIN_CONF" TG_NAME; fi
        echo "已保存。以后换域名、所有 IP 都不通时会推送到这个机器人（token 保存在 $CRED_FILE，权限 600）"
    else
        err "测试消息没发送成功，没有保存。请检查 token、chat ID，群聊还要确认机器人已经在群里"
        TG_TOKEN_V="" TG_CHAT_V=""
        return 1
    fi
}

tg_menu() {
    local c
    need_tools || return 1
    while true; do
        echo
        if tg_load; then
            echo "Telegram 推送: ${G}已设置${N}（chat ID $TG_CHAT_V，服务器名称 $(tg_name)）"
        else
            echo "Telegram 推送: 未设置"
        fi
        echo "  1. 设置或修改"
        echo "  2. 发送测试消息"
        echo "  3. 删除设置"
        echo "  0. 返回"
        read -rp "请选择 [0-3]: " c || return 0
        case $c in
            1) tg_setup ;;
            2) if tg_load; then tg_send "🔔 测试消息
服务器：$(tg_name)
时间：$(tg_now)"; else echo "还没有设置"; fi ;;
            3) if confirm "确认删除 Telegram 推送设置？"; then kv_del "$CRED_FILE" TG_TOKEN; kv_del "$CRED_FILE" TG_CHAT; kv_del "$DOMAIN_CONF" TG_NAME; echo "已删除"; fi ;;
            0|"") return 0 ;;
            *) echo "输入无效" ;;
        esac
    done
}

# ---------- 11. 添加服务器 IP（服务商额外给的 IP，/32，开机自动恢复）----------
EXTRA_UNIT=${EXTRA_UNIT:-/etc/systemd/system/add-extra-ips.service}

EXTRA_UNIT_DIR=${EXTRA_UNIT_DIR:-${EXTRA_UNIT%/*}}

# 读一个服务文件里的 "ip addr add/replace IP[/掩码] dev 网卡"，每行输出: IP 网卡（掩码可有可无，add 或 replace 都认）
unit_addrs() {
    awk '/^ExecStart=/ && match($0,/addr[ \t]+(add|replace)[ \t]+[0-9.]+(\/[0-9]+)?[ \t]+dev[ \t]+[^ \t]+/) {
        split(substr($0,RSTART,RLENGTH),a," "); ip=a[3]; sub(/\/.*/,"",ip); print ip, a[5]}' "$1"
}

# add-extra-ips.service 里的额外 IP，每行: IP 网卡（本脚本添加 IP 时就写这个服务）
extra_list() {
    [[ -f $EXTRA_UNIT ]] && unit_addrs "$EXTRA_UNIT"
    return 0
}

# 所有 systemd 服务文件里配置的 IP（包括别的脚本、手工建的 add-ip-xxx.service），每行: IP 网卡 服务文件
all_unit_addrs() {
    local f line
    for f in "$EXTRA_UNIT_DIR"/*.service; do
        [[ -f $f ]] || continue
        while read -r line; do [[ -n $line ]] && echo "$line $f"; done < <(unit_addrs "$f")
    done
}

# 网卡上现有的全局 IPv4，每行: IP 网卡 掩码 dynamic|static
live_addrs() {
    ip -4 -o addr show | awk '{for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1], $2, a[2], (index($0," dynamic")?"dynamic":"static")}}'
}

# 汇总网卡上的 IP 和各服务里的 IP，类别 E_KIND: sys=系统自带（动态获取或不是 /32，不可删除） unit=开机自动恢复 temp=仅当前有效 off=服务里有但现在不在网卡上
E_IP=() E_DEV=() E_MASK=() E_KIND=() E_UNIT=()
extra_collect() {
    local ip dev mask typ u
    declare -A uf=() seen=()
    E_IP=() E_DEV=() E_MASK=() E_KIND=() E_UNIT=()
    while read -r ip dev u; do
        [[ -n $ip ]] && uf[$ip]=${uf[$ip]:+${uf[$ip]},}${u##*/}
    done < <(all_unit_addrs)
    while read -r ip dev mask typ; do
        [[ -n $ip && $ip != 127.* ]] || continue
        seen[$ip]=1
        E_IP+=("$ip"); E_DEV+=("$dev"); E_MASK+=("$mask")
        if [[ -n ${uf[$ip]:-} ]]; then E_KIND+=(unit); E_UNIT+=("${uf[$ip]}")
        elif [[ $typ == dynamic || $mask != 32 ]]; then E_KIND+=(sys); E_UNIT+=("")
        else E_KIND+=(temp); E_UNIT+=(""); fi
    done < <(live_addrs)
    for ip in "${!uf[@]}"; do
        [[ -n ${seen[$ip]:-} ]] && continue
        E_IP+=("$ip"); E_DEV+=("?"); E_MASK+=(32); E_KIND+=(off); E_UNIT+=("${uf[$ip]}")
    done
}

extra_kind_text() {
    case $1 in
        sys)  echo "系统自带（不可删除）" ;;
        unit) echo "开机自动恢复（服务 $2）" ;;
        temp) echo "${R}仅当前有效（重启会丢）${N}" ;;
        off)  echo "${R}服务里有，但现在不在网卡上${N}（服务 $2）" ;;
    esac
}

# 按列表重写服务文件并设为开机自启。参数: 若干 "IP 网卡"。列表为空则停用并删除服务
extra_write() {
    local ipbin item ip dev
    ipbin=$(command -v ip)
    if (( $# == 0 )); then
        systemctl disable --now add-extra-ips.service >/dev/null 2>&1
        rm -f "$EXTRA_UNIT"
        systemctl daemon-reload >/dev/null 2>&1
        return 0
    fi
    {
        printf '[Unit]\nDescription=Add extra IPs\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\n'
        for item in "$@"; do
            read -r ip dev <<<"$item"
            echo "ExecStart=$ipbin addr replace $ip/32 dev $dev"
        done
        printf '\n[Install]\nWantedBy=multi-user.target\n'
    } > "$EXTRA_UNIT" || { err "写入 $EXTRA_UNIT 失败"; return 1; }
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable add-extra-ips.service >/dev/null 2>&1
    return 0
}

valid_ipv4() {
    local ip=$1 o
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for o in ${ip//./ }; do (( 10#$o <= 255 )) || return 1; done
    o=${ip%%.*}
    (( 10#$o != 0 && 10#$o != 127 && 10#$o < 224 ))
}

extra_add() {
    local dev ip items=() line l_ip l_dev
    dev=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [[ -n $dev ]] || { err "找不到默认路由的网卡"; return 1; }
    while read -r line; do [[ -n $line ]] && items+=("$line"); done < <(extra_list)
    echo "新 IP 会以 /32 添加到网卡 $dev，并设为开机自动恢复（服务 add-extra-ips）。"
    while true; do
        read -rp "请输入要添加的 IPv4 地址（直接回车结束）: " ip || break
        ip=$(echo "$ip" | tr -d '[:space:]')
        [[ -z $ip ]] && break
        if ! valid_ipv4 "$ip"; then echo "IP 格式不对，请重新输入"; continue; fi
        if ip -4 -o addr show | grep -qE "inet ${ip//./\\.}/"; then
            echo "$ip 已经在本机上了，不重复添加"
        else
            ip addr replace "$ip/32" dev "$dev" || { err "添加 $ip 失败"; continue; }
            items+=("$ip $dev")
            extra_write "${items[@]}" || continue
            echo "  [通过] 已添加 $ip（网卡 $dev），重启后会自动恢复"
            echo -n "  以该 IP 访问外网: "
            curl -4 -sS -m 10 --interface "$ip" https://api.ipify.org 2>&1 | head -c 80; echo
        fi
        confirm "是否继续添加 IP？" || break
    done
    load_ips
    echo
    show_ips
}

extra_show() {
    local i
    extra_collect
    (( ${#E_IP[@]} )) || { echo "没有读到任何 IP"; return 0; }
    for i in "${!E_IP[@]}"; do
        echo "$((i+1)). ${E_IP[$i]}/${E_MASK[$i]}  网卡 ${E_DEV[$i]}  $(extra_kind_text "${E_KIND[$i]}" "${E_UNIT[$i]}")"
    done
}

# 从各服务文件里去掉某个 IP 的 ip addr 行；没有 ExecStart 剩下就停用并删除这个服务。参数: IP 服务文件名
unit_forget_ip() {
    local ip=$1 name=$2 f
    f=$EXTRA_UNIT_DIR/$name
    [[ -f $f ]] || return 0
    sed -i -E "/^Exec(Start|Stop)=.*addr[[:space:]]+(add|replace|del)[[:space:]]+${ip//./\\.}(\/[0-9]+)?([[:space:]]|\$)/d" "$f"
    if ! grep -q '^ExecStart=' "$f"; then
        systemctl disable --now "$name" >/dev/null 2>&1
        rm -f "$f"
    fi
    systemctl daemon-reload >/dev/null 2>&1
}

extra_del() {
    local sel n i ip src ssh_ip del=() u
    extra_collect
    (( ${#E_IP[@]} )) || { echo "没有读到任何 IP"; return 0; }
    extra_show
    echo "（系统自带的 IP 不能删除）"
    read -rp "请输入要删除的序号（多个用空格分隔，回车取消）: " sel
    [[ -n $sel ]] || { echo "已取消"; return 0; }
    src=$(current_src); [[ -f $SRC_CONF ]] && src+=" $(sed -n 's/^IP=//p' "$SRC_CONF" | tr -d '"')"
    ssh_ip=$(awk '{print $3}' <<<"${SSH_CONNECTION:-}")
    for n in $sel; do
        [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#E_IP[@]} )) || { echo "序号 $n 无效，已忽略"; continue; }
        i=$((n-1)); ip=${E_IP[$i]}
        if [[ ${E_KIND[$i]} == sys ]]; then echo "${R}$ip 是系统自带的 IP，不能删除${N}"; continue; fi
        if [[ " $src " == *" $ip "* ]]; then echo "${R}$ip 正在作为出口 IP 使用，请先用菜单 6 换成别的 IP，再删除它${N}"; continue; fi
        if [[ -n $ssh_ip && $ip == "$ssh_ip" ]]; then echo "${R}$ip 是你现在 SSH 连接用的 IP，删除会掉线，已跳过${N}"; continue; fi
        del+=("$i")
    done
    (( ${#del[@]} )) || { echo "没有可删除的"; return 0; }
    confirm "确认删除选中的 ${#del[@]} 个 IP？" || { echo "已取消"; return 0; }
    for i in "${del[@]}"; do
        ip=${E_IP[$i]}
        [[ ${E_DEV[$i]} != "?" ]] && ip addr del "$ip/${E_MASK[$i]}" dev "${E_DEV[$i]}" 2>/dev/null
        if [[ -n ${E_UNIT[$i]} ]]; then
            for u in ${E_UNIT[$i]//,/ }; do unit_forget_ip "$ip" "$u"; done
        fi
        echo "  [通过] 已删除 $ip"
    done
    load_ips
}

# 把"仅当前有效"的 IP 写进 add-extra-ips.service，重启后自动恢复
extra_persist() {
    local i n sel items=() line add=() list=()
    extra_collect
    for i in "${!E_IP[@]}"; do [[ ${E_KIND[$i]} == temp ]] && list+=("$i"); done
    (( ${#list[@]} )) || { echo "没有「仅当前有效」的 IP，不需要处理"; return 0; }
    for n in "${!list[@]}"; do i=${list[$n]}; echo "$((n+1)). ${E_IP[$i]}  网卡 ${E_DEV[$i]}"; done
    read -rp "请输入要设为开机自动恢复的序号（多个用空格分隔，all = 全部，回车取消）: " sel
    [[ -n $sel ]] || { echo "已取消"; return 0; }
    [[ $sel == all ]] && sel=$(seq 1 ${#list[@]})
    while read -r line; do [[ -n $line ]] && items+=("$line"); done < <(extra_list)
    for n in $sel; do
        [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#list[@]} )) || { echo "序号 $n 无效，已忽略"; continue; }
        i=${list[$((n-1))]}; items+=("${E_IP[$i]} ${E_DEV[$i]}"); add+=("${E_IP[$i]}")
    done
    (( ${#add[@]} )) || { echo "没有可处理的"; return 0; }
    extra_write "${items[@]}" && echo "  [通过] ${add[*]} 已设为开机自动恢复"
}

extra_menu() {
    local c
    while true; do
        echo
        echo "添加服务器 IP"
        echo "  1. 添加 IP（可连续添加多个）"
        echo "  2. 查看服务器上的 IP（含开机是否自动恢复）"
        echo "  3. 删除 IP"
        echo "  4. 把「仅当前有效」的 IP 设为开机自动恢复"
        echo "  0. 返回"
        read -rp "请选择 [0-4]: " c || return 0
        case $c in
            1) extra_add ;;
            2) extra_show ;;
            3) extra_del ;;
            4) extra_persist ;;
            0|"") return 0 ;;
            *) echo "输入无效" ;;
        esac
    done
}

# ---------- 9. 换域名（IP 被封时: 新随机子域名 → 泛域名证书 → 改 vless / nowhere 节点并重装 → 删旧域名）----------
NW_SCRIPT_URL=${NW_SCRIPT_URL:-https://raw.githubusercontent.com/shimaokaanang-coder/nw/main/nowhere-agent-19.sh}
NW_TOKEN_V="" NW_PANEL_V="" NW_RES=""

# 读取已记录的 nowhere 面板地址和管理 token
nw_load() {
    NW_TOKEN_V=$(kv_get "$CRED_FILE" NW_TOKEN) && NW_PANEL_V=$(kv_get "$DOMAIN_CONF" NW_PANEL) \
        || { err "没有记录 nowhere 管理 token 或面板地址，请到菜单 4 输入"; return 1; }
}

# 调用 nowhere 插件的管理接口。参数: 方法 路径 [JSON]。使用 NW_TOKEN_V / NW_PANEL_V
nw_call() {
    local method=$1 path=$2 data=$3 hf raw code rc
    hf=$(mktemp) || return 1
    chmod 600 "$hf"
    printf 'X-Admin-Token: %s\n' "$NW_TOKEN_V" > "$hf"
    local args=(-sS --max-time 30 -A 'Mozilla/5.0' -X "$method" -H "@$hf"
        -H 'Accept: application/json' -H 'Content-Type: application/json' -w $'\n%{http_code}')
    [[ -n $data ]] && args+=(--data-binary @-)
    raw=$(curl "${args[@]}" "${NW_PANEL_V%/}$path" <<<"$data")
    rc=$?
    rm -f "$hf"
    (( rc == 0 )) || { err "连接 nowhere 面板失败，请检查面板地址和网络"; return 1; }
    code=${raw##*$'\n'}
    NW_RES=${raw%$'\n'*}
    if ! jq -e . >/dev/null 2>&1 <<<"$NW_RES"; then
        err "nowhere 面板返回的不是 JSON（HTTP $code）: $(printf '%s' "$NW_RES" | head -c 100 | tr '\n' ' ')"; return 1
    fi
    if [[ $code != 2* ]]; then
        err "nowhere 面板返回: $(jq -r '.message // "HTTP '"$code"'"' <<<"$NW_RES")"; return 1
    fi
    return 0
}

# 菜单 4 调用: 缺哪项就提示输入一次并记录（回车跳过）。已有记录的不再提示
rotate_setup() {
    local s v pnl nm=""
    need_tools >/dev/null 2>&1 || return 0

    if ! kv_get "$CRED_FILE" XB_LOGIN >/dev/null; then
        echo
        echo "[记录] 被封后自动换域名需要 Xboard 后台账号（只记录一次，保存在 $CRED_FILE，权限 600）"
        read -rsp "请输入 后台地址!邮箱!密码（直接回车跳过）: " s; echo
        s=${s%$'\r'}
        if [[ -n $s ]] && xb_login_str "$s"; then
            kv_set "$CRED_FILE" XB_LOGIN "$s" 600 && echo "已记录 Xboard 后台账号"
        fi
    fi

    if ! kv_get "$CRED_FILE" NW_TOKEN >/dev/null; then
        echo
        echo "[记录] nowhere 插件的管理 token（可选，不用 nowhere 就回车跳过；只记录一次）"
        read -rsp "请输入 nowhere 管理 token（直接回车跳过）: " s; echo
        s=${s%$'\r'}
        if [[ -n $s ]]; then
            pnl=$(kv_get "$DOMAIN_CONF" NW_PANEL) || pnl=$XB_BASE
            if [[ -n $pnl ]]; then read -rp "nowhere 所在面板地址（直接回车 = $pnl）: " v; [[ -n $v ]] && pnl=$v
            else read -rp "nowhere 所在面板地址（如 https://www.example.com）: " pnl; fi
            pnl=$(echo "${pnl%/}" | tr -d '[:space:]')
            if [[ $pnl =~ ^https?://[^/]+$ ]]; then
                NW_TOKEN_V=$s NW_PANEL_V=$pnl
                if nw_call GET /api/v1/nowhere/admin/nodes && jq -e '.data|type=="array"' >/dev/null 2>&1 <<<"$NW_RES"; then
                    kv_set "$CRED_FILE" NW_TOKEN "$s" 600 && kv_set "$DOMAIN_CONF" NW_PANEL "$pnl" 644 \
                        && echo "已记录 nowhere 管理 token 和面板地址 $pnl"
                else
                    echo "没有记录（上面是原因）"
                fi
            else
                err "面板地址格式不对（只填 https://域名），没有记录"
            fi
        fi
    fi

    if ! kv_get "$DOMAIN_CONF" VLESS_NODE_ID >/dev/null; then
        echo
        echo "[记录] vless 节点 ID（Xboard 里的节点 ID）。"
        echo "  可以绑定多个: 用逗号或空格分隔，比如 235,236。同一个域名在不同端口用 socks5 出站的多个节点都填上，"
        echo "  换域名（以及没有可用 IP 时隐藏节点）会同时处理这几个节点。"
        read -rp "请输入 vless 节点 ID（可多个，直接回车跳过）: " v
        v=$(printf '%s' "$v" | tr -d '\r')
        if [[ -n $v ]]; then
            local vl=() vi okl=() names="" bad=0
            mapfile -t vl < <(printf '%s\n' "$v" | sed -E 's/[,，[:space:]]+/\n/g' | grep -v '^$' | awk '!seen[$0]++')
            for vi in "${vl[@]}"; do [[ $vi =~ ^[0-9]+$ ]] || { err "节点 ID 必须是数字（$vi），没有记录"; bad=1; }; done
            if (( ! bad )); then
                if [[ -n $XB_AUTH ]] || { kv_get "$CRED_FILE" XB_LOGIN >/dev/null && xb_login; }; then
                    if xb_call GET "/api/v2/$XB_PATH/server/manage/getNodes"; then
                        for vi in "${vl[@]}"; do
                            nm=$(jq -r --argjson id "$vi" '.data[]? | select(.id==$id) | "\(.name)（\(.type)，\(.host)）"' <<<"$XB_RES")
                            if [[ -n $nm ]]; then names+=$'\n'"  $vi  $nm"; else err "Xboard 里没有 ID 为 $vi 的节点，没有记录"; bad=1; fi
                        done
                    else bad=1; fi
                else
                    echo "（还没有记录后台账号，暂时无法校验，先记录）"
                fi
            fi
            if (( ! bad )); then
                v=$(printf '%s\n' "${vl[@]}" | awk '!seen[$0]++' | paste -sd, -)
                kv_set "$DOMAIN_CONF" VLESS_NODE_ID "$v" 644 && echo "已记录 vless 节点 ID: $v$names"
            fi
        fi
    fi

    if ! kv_get "$DOMAIN_CONF" NOWHERE_NODE_ID >/dev/null; then
        echo
        read -rp "请输入 nowhere 节点 ID（可选，nowhere 管理页里的节点 ID，直接回车跳过）: " v
        if [[ -n $v ]]; then
            nm=""
            if [[ ! $v =~ ^[0-9]+$ ]]; then
                err "节点 ID 必须是数字，没有记录"
            else
                if nw_load 2>/dev/null; then
                    if nw_call GET /api/v1/nowhere/admin/nodes; then
                        nm=$(jq -r --argjson id "$v" '.data[]? | select(.id==$id) | "\(.name)（\(.host)）"' <<<"$NW_RES")
                        [[ -n $nm ]] || { err "nowhere 里没有 ID 为 $v 的节点，没有记录"; v=""; }
                    else v=""; fi
                else
                    echo "（还没有记录 nowhere token，暂时无法校验，先记录）"
                fi
                [[ -n $v ]] && kv_set "$DOMAIN_CONF" NOWHERE_NODE_ID "$v" 644 && echo "已记录 nowhere 节点 ID: $v ${nm}"
            fi
        fi
    fi
}

# 换域名所需的记录是否齐全（nowhere 是可选的，不要求）
rotate_ready() {
    local miss=()
    kv_get "$DOMAIN_CONF" VLESS_NODE_ID >/dev/null || miss+=("vless 节点 ID")
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null || miss+=("Xboard 后台账号")
    (( ${#miss[@]} == 0 )) && return 0
    err "换域名还缺少记录: ${miss[*]}。请先到菜单 4，按提示输入一次"
}

# nowhere 是否可用: 记录了面板地址、token 和节点 ID，并且在 nowhere 管理页里能找到这个节点 ID。结果: NW_ON=1/0，不可用时 NW_WHY 是原因
NW_ON=0 NW_WHY=""
nw_check() {
    local id
    NW_ON=0 NW_WHY=""
    id=$(kv_get "$DOMAIN_CONF" NOWHERE_NODE_ID) || { NW_WHY="没有记录 nowhere 节点 ID（可选）"; return 1; }
    nw_load 2>/dev/null || { NW_WHY="没有记录 nowhere 的 token 或面板地址"; return 1; }
    nw_call GET /api/v1/nowhere/admin/nodes 2>/dev/null || { NW_WHY="连不上 nowhere 管理页"; return 1; }
    jq -e --argjson id "$id" '.data[]? | select(.id==$id)' >/dev/null 2>&1 <<<"$NW_RES" || { NW_WHY="nowhere 里找不到节点 ID $id"; return 1; }
    NW_ON=1
}

# 删除某个域名在 Cloudflare 的全部解析记录（A/AAAA/CNAME），并回读确认。参数: 域名
delete_domain_records() {
    local domain=$1 zone_id="" records=() records_json row rid n=0
    find_zone || return 1
    get_records || return 1
    for row in "${records[@]}"; do
        read -r rid _ <<<"$row"
        api DELETE "/zones/$zone_id/dns_records/$rid" || return 1
        n=$((n+1))
    done
    get_records || return 1
    (( ${#records[@]} == 0 )) || { err "$domain 仍有 ${#records[@]} 条解析记录没删掉"; return 1; }
    echo "  [通过] 旧域名 $domain 的 $n 条解析记录已删除"
}

# 重装 xboard-node: 先卸载旧的，再取这台服务器的安装命令并运行。参数: api2 机器ID
xb_reinstall_machine() {
    local api2=$1 mid=$2 cmd="" rc
    if xb_call GET "$api2/machine/installCommand?id=$mid" 2>/dev/null; then
        cmd=$(jq -r '.data.command // empty' <<<"$XB_RES")
    fi
    [[ -n $cmd ]] || { err "没能获取到服务器 $mid 的安装命令"; return 1; }
    echo "xboard-node 安装命令: $cmd"
    [[ $EUID -eq 0 ]] && cmd=${cmd//sudo /}
    xb_uninstall_old
    bash -c "$cmd"
    rc=$?
    (( rc == 0 )) || { err "xboard-node 安装命令执行失败（退出码 $rc）"; return 1; }
    echo "  [通过] xboard-node 安装命令执行完成"
    if xb_wait_machine "$api2" "$mid"; then echo "  [通过] 面板已收到这台服务器的连接"
    else echo "  [提示] ${XB_WAIT_SECS} 秒内面板还没收到连接，可能仍在启动，请稍后到后台查看"; fi
}

# 把 getNodes 里的一条节点整理成 save 接口要的内容。参数: 节点JSON 域名 [true=同时设为启用]
xb_payload() {
    jq -c --arg host "$2" --arg on "${3:-}" '
        (if $on == "true" then .show = true | (if (.enabled // null) != null then .enabled = true else . end) else . end)
        | {id, type, name, show, group_ids, route_ids, parent_id, machine_id, enabled, host:$host, port,
           server_port, tags, excludes, ips, rate, rate_time_enable, rate_time_ranges,
           custom_outbounds, custom_routes, cert_config, protocol_settings, transfer_enable}
        | with_entries(select(.value != null))' <<<"$1"
}

# 让 Xboard 里的节点变成启用（显示）状态。已经启用就不动；否则用后台接口保存 show=true，并回读确认。参数: 节点ID
xb_enable_node() {
    local id=$1 api2 node payload after
    local isshow='def b: if type=="boolean" then . elif type=="number" then (. != 0) else (. == "1" or . == "true") end; (.show | b)'
    api2="/api/v2/$XB_PATH/server"
    xb_call GET "$api2/manage/getNodes" || return 1
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
    [[ -n $node ]] || { err "Xboard 里没有 ID 为 $id 的节点"; return 1; }
    if jq -e "$isshow" >/dev/null 2>&1 <<<"$node"; then
        echo "  [通过] 节点 $id 已经是启用状态"; return 0
    fi
    payload=$(xb_payload "$node" "$(jq -r '.host' <<<"$node")" true)
    xb_call POST "$api2/manage/save" "$payload" || return 1
    xb_call GET "$api2/manage/getNodes" || return 1
    after=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
    if jq -e "$isshow" >/dev/null 2>&1 <<<"$after"; then
        echo "  [通过] 节点 $id 已自动启用（后台可见）"
    else
        err "已提交启用，但回读时节点 $id 仍是未启用状态，请到后台手动启用"; return 1
    fi
}

# vless 节点第一步: 只改 host，其余字段原样保存，回读核对。不重装。参数: 新域名。可绑定多个节点，逐个处理，一个失败不影响其他。
# 结果: ROT_VIDS（改成功的节点）、ROT_VMIDS（它们所在的服务器，去重）、ROT_VFAIL（失败的节点数）
ROT_VIDS=() ROT_VMIDS=() ROT_VFAIL=0
rotate_vless_host() {
    local host=$1 id ids=() api2 node payload after mid
    ROT_VIDS=() ROT_VMIDS=() ROT_VFAIL=0
    mapfile -t ids < <(vless_ids)
    (( ${#ids[@]} )) || { err "没有记录 vless 节点 ID"; return 1; }
    xb_login || return 1
    api2="/api/v2/$XB_PATH/server"
    for id in "${ids[@]}"; do
        xb_call GET "$api2/manage/getNodes" || { ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
        [[ -n $node ]] || { err "Xboard 里没有 ID 为 $id 的 vless 节点"; ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        mid=$(jq -r '.machine_id // empty' <<<"$node")
        [[ $mid =~ ^[0-9]+$ && $mid != 0 ]] || { err "vless 节点 $id 没有绑定服务器，无法重装 xboard-node"; ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        echo "vless 节点 $id: $(jq -r '"\(.name)（\(.type)，\(.host):\(.port)）"' <<<"$node") -> 域名改为 $host"
        payload=$(xb_payload "$node" "$host")
        xb_call POST "$api2/manage/save" "$payload" || { ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        xb_call GET "$api2/manage/getNodes" || { ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        after=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
        [[ -n $after ]] || { err "保存后读不到 vless 节点 $id，请到后台核对"; ROT_VFAIL=$((ROT_VFAIL+1)); continue; }
        if [[ $(jq -r '.host' <<<"$after") != "$host" ]]; then err "自查失败：vless 节点 $id 的域名没有变成 $host"; ROT_VFAIL=$((ROT_VFAIL+1)); continue; fi
        if [[ $(jq -S -c '{type,name,machine_id,port,server_port}' <<<"$node") != $(jq -S -c '{type,name,machine_id,port,server_port}' <<<"$after") ]]; then
            echo "  ${R}[提示] vless 节点 $id 保存后除域名外的主要字段有变化，请到后台核对${N}"
        fi
        echo "  [通过] vless 节点 $id 的域名已改为 $host，其余设置未变"
        ROT_VIDS+=("$id")
        [[ " ${ROT_VMIDS[*]} " == *" $mid "* ]] || ROT_VMIDS+=("$mid")
    done
    (( ${#ROT_VIDS[@]} )) || return 1
    (( ROT_VFAIL == 0 )) || echo "${R}[提示] 有 $ROT_VFAIL 个 vless 节点没处理成功，会继续处理成功的，最后整体算未完成（下次运行会再试）${N}"
    return 0
}

# vless 节点第二步: 每台服务器只重装一次 xboard-node（几个节点在同一台服务器上就只装一次），并确保这些节点都是启用状态。有任何失败返回 1
rotate_vless_finish() {
    local mid id bad=0
    xb_login || return 1
    for mid in "${ROT_VMIDS[@]}"; do
        xb_reinstall_machine "/api/v2/$XB_PATH/server" "$mid" || bad=1
    done
    for id in "${ROT_VIDS[@]}"; do
        xb_enable_node "$id" || bad=1
    done
    (( bad == 0 && ROT_VFAIL == 0 ))
}

# nowhere 节点第一步: 只改 host，回读核对域名。不重装。参数: 新域名
rotate_nowhere_host() {
    local host=$1 id node after diff
    local keys='["name","token","port_start","port_end","tls_mode","crt_path","key_path","default_up","default_down","morph_enabled","morph_grade","morph_cipher","rate","socks5_enabled","socks5_host","socks5_port","socks5_username","socks5_password","default_rate_up","default_rate_down","status","sort","remark","group_ids"]'
    id=$(kv_get "$DOMAIN_CONF" NOWHERE_NODE_ID) || { err "没有记录 nowhere 节点 ID"; return 1; }
    nw_load || return 1
    nw_call GET /api/v1/nowhere/admin/nodes || return 1
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$NW_RES")
    [[ -n $node ]] || { err "nowhere 里没有 ID 为 $id 的节点"; return 1; }
    echo "nowhere 节点 $id: $(jq -r '"\(.name)（\(.host)）"' <<<"$node") -> 域名改为 $host"
    nw_call PUT "/api/v1/nowhere/admin/nodes/$id" "$(jq -nc --arg h "$host" '{host:$h}')" || return 1
    nw_call GET /api/v1/nowhere/admin/nodes || return 1
    after=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$NW_RES")
    if [[ $(jq -r '.host' <<<"$after") != "$host" ]]; then err "自查失败：nowhere 节点的域名没有变成 $host"; return 1; fi
    # 我们只提交了 host，其余字段不可能被脚本改动；有差异只提示（多半是 agent 自己更新了记录），不中断
    diff=$(jq -n -r --argjson a "$node" --argjson b "$after" --argjson k "$keys" '$k[] as $x | select($a[$x] != $b[$x]) | $x' | tr '\n' ' ')
    [[ -z $diff ]] || echo "  [提示] 保存后这些字段的值有变化（不是脚本改的，一般是 agent 自动更新）: $diff"
    echo "  [通过] nowhere 节点 $id 的域名已改为 $host"
}

# nowhere 节点第二步: 停掉所有端口服务并重新安装 agent，并确保节点是启用状态
rotate_nowhere_finish() {
    local id node ntoken name ps pe file
    id=$(kv_get "$DOMAIN_CONF" NOWHERE_NODE_ID) || return 1
    nw_load || return 1
    nw_call GET /api/v1/nowhere/admin/nodes || return 1
    node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$NW_RES")
    [[ -n $node ]] || { err "nowhere 里没有 ID 为 $id 的节点"; return 1; }
    ntoken=$(jq -r '.token' <<<"$node"); name=$(jq -r '.name // "Nowhere"' <<<"$node")
    ps=$(jq -r '.port_start // 20000' <<<"$node"); pe=$(jq -r '.port_end // 30000' <<<"$node")
    file=${NW_SCRIPT_URL%%\?*}; file=/root/${file##*/}
    echo "停止所有端口服务并重新安装 nowhere-agent ..."
    curl -fL --retry 3 "$NW_SCRIPT_URL" -o "$file" || { err "下载 nowhere 安装脚本失败（连不上 GitHub？）"; return 1; }
    bash "$file" install --panel "${NW_PANEL_V%/}" --token "$ntoken" --id "$id" --name "$name" \
        --port-start "$ps" --port-end "$pe" --yes || { err "nowhere-agent 安装失败"; return 1; }
    echo "  [通过] nowhere-agent 安装命令执行完成（节点启动需要几分钟，之后会自动连上面板）"
    if [[ $(jq -r '.status' <<<"$node") != 1 ]]; then
        nw_call PUT "/api/v1/nowhere/admin/nodes/$id" '{"status":1}' && echo "  [通过] nowhere 节点 $id 已自动启用"
    fi
}

# 补删上次没删掉的旧域名（需要已经登录 Cloudflare）
# 旧域名的单域名证书不再续签（避免旧证书续签后覆盖当前证书文件）。主域名（泛域名证书）不动
acme_forget() {
    local od=$1
    [[ -x $ACME_SH ]] || return 0
    [[ $(cert_base "$od") != "$od" ]] || return 0
    "$ACME_SH" --remove -d "$od" --ecc >/dev/null 2>&1
    rm -rf "${ACME_SH%/*}/${od}_ecc" "${ACME_SH%/*}/${od}" 2>/dev/null
    return 0
}

cleanup_old_domain() {
    local od cur
    od=$(kv_get "$DOMAIN_CONF" OLD_DOMAIN) || return 0
    cur=$(saved_domain)
    if [[ $od == "$cur" ]]; then kv_del "$DOMAIN_CONF" OLD_DOMAIN; return 0; fi
    echo "发现上次没删除的旧域名 $od，现在补删..."
    if delete_domain_records "$od"; then
        kv_del "$DOMAIN_CONF" OLD_DOMAIN
        acme_forget "$od"
    else
        echo "${R}[提示] 旧域名 $od 这次没删成，下次运行会再试${N}"
    fi
    return 0
}

ROT_STEP="" ROT_OLD="" ROT_RECORDED=0 ROT_DEL_PENDING=0

# 收尾: 只要新域名已经建立，不管后面成功还是失败，都要把旧域名删掉（删不掉会登记，下次运行自动补删）
rotate_finalize() {
    trap - EXIT INT TERM HUP
    (( ROT_DEL_PENDING )) || return 0
    ROT_DEL_PENDING=0
    echo
    echo "[收尾] 新域名已建立，删除旧域名 $ROT_OLD ..."
    cleanup_old_domain
    if kv_get "$DOMAIN_CONF" OLD_DOMAIN >/dev/null; then
        echo "${R}[提示] 旧域名 $ROT_OLD 这次没有删成，下次运行（菜单 8 / 9 / -auto / -rotate）会自动再删。${N}"
    fi
}

rotate_stop() {
    err "$1"
    ROT_ERR=$1
    rotate_finalize
    if (( ROT_RECORDED )); then
        echo "${R}已停在「$ROT_STEP」。新域名已记录，旧域名已按要求处理；节点同步没有做完，下次运行（菜单 8 / -auto）会自动继续，也可以直接重新执行菜单 9。${N}"
    else
        echo "${R}已停在「$ROT_STEP」。新域名还没有建立成功，旧域名 $ROT_OLD 保持不动；修正问题后再运行即可（已建好的新子域名下次会自动沿用）。${N}"
    fi
    tg_notify_rotate fail
    return 1
}

# 被中断 / 异常退出时: 同样收尾（删旧域名）并推送
rotate_interrupted() { trap - EXIT INT TERM HUP; rotate_stop "脚本被中断（收到终止信号）"; exit 130; }
rotate_on_exit() { trap - EXIT INT TERM HUP; (( ROT_DEL_PENDING )) && rotate_stop "脚本异常退出"; return 0; }

# 上次换域名后节点同步没做完（SYNC_PENDING）时，对当前域名继续完成: vless → （有 nowhere 时）证书和 nowhere
rotate_resume_pending() {
    local nd
    kv_get "$DOMAIN_CONF" SYNC_PENDING >/dev/null || return 0
    nd=$(saved_domain) || return 0
    rotate_ready || return 1
    echo
    echo "${R}[继续] 上次换域名的节点同步没有做完，现在对当前域名 $nd 继续...${N}"
    local vfail=0 nfail=0
    CERT_RESULT="" ST_VLESS="没有完成" ST_NOWHERE="未执行"
    if kv_get "$DOMAIN_CONF" SYNC_VLESS_DONE >/dev/null; then
        ST_VLESS="已改域名并重装，已启用"; echo "  [跳过] vless 上次已经同步完成"
    elif rotate_vless_host "$nd" && rotate_vless_finish; then ST_VLESS="已改域名并重装，已启用"; vless_ok_notify; else vfail=1; fi
    if nw_check; then
        issue_cert_soft "$nd"
        if rotate_nowhere_host "$nd" && rotate_nowhere_finish; then ST_NOWHERE="已改域名并重装（启动需几分钟）"; else ST_NOWHERE="没有完成"; nfail=1; fi
    else
        ST_NOWHERE="已跳过（$NW_WHY）"; echo "  [跳过] nowhere: $NW_WHY"
    fi
    if (( vfail || nfail )); then
        err "节点同步这次仍没完成（vless: $ST_VLESS；nowhere: $ST_NOWHERE），下次运行会再试"
        tg_notify_rotate fail
        return 1
    fi
    kv_del "$DOMAIN_CONF" SYNC_PENDING
    kv_del "$DOMAIN_CONF" SYNC_VLESS_DONE
    echo "  [通过] 节点同步完成"
}

# 换域名时的出口 IP: 现在用的出口 IP 还在本机上就不改（要改用菜单 6）；它已经不在本机了（或读不到），才改成新 IP
rotate_outbound() {
    local new_ip=$1 cfg cur
    load_ips
    cfg=""; [[ -f $SRC_CONF ]] && cfg=$(sed -n 's/^IP=//p' "$SRC_CONF" | tr -d '"' | head -1)
    cur=$(current_src)
    if [[ -n $cfg ]] && ! in_list "$cfg" "${IPS[@]}"; then
        echo "设置的出口 IP $cfg 已经不在本机上，改为新 IP $new_ip"
    elif [[ -z $cur ]] || ! in_list "$cur" "${IPS[@]}"; then
        echo "读不到当前出口 IP（或它已不在本机上），改为新 IP $new_ip"
    else
        echo "  [通过] 当前出口 IP ${cfg:-$cur} 仍在使用，不修改出口 IP（需要改请用菜单 6）"
        return 0
    fi
    set_outbound_ip "$new_ip" noask || echo "${R}[提示] 出口 IP 没有设置成功，继续后面的步骤${N}"
}

# 换域名主流程。参数: 要使用的新 IP（IPv4）
rotate_core() {
    local new_ip=$1 domain zone_id="" records=() records_json body nd="" p i chk="" pend rid cur_ip
    ROT_OLD=$(saved_domain) || { err "没有记录的域名"; return 1; }
    ROT_RECORDED=0 ROT_DEL_PENDING=0 ROT_ERR="" CERT_RESULT="" ST_VLESS="未执行" ST_NOWHERE="未执行" ROT_NEW_IP=$new_ip
    p=$(cert_base "$ROT_OLD")
    echo
    echo "${G}===== 换域名: $ROT_OLD  ->  新随机子域名（$p 下），IP $new_ip =====${N}"

    ROT_STEP="1/7 新增随机子域名解析"
    # 上次中途失败留下的子域名，直接沿用，不再随机生成新的
    pend=$(kv_get "$DOMAIN_CONF" PENDING_DOMAIN) || pend=""
    if [[ -n $pend && $pend != "$ROT_OLD" && $(cert_base "$pend") == "$p" ]]; then
        nd=$pend
        echo "沿用上次已建好的新子域名: $nd"
        domain=$nd
        find_zone || { rotate_stop "找不到 $nd 所在的 Cloudflare 域名"; return 1; }
        get_records || { rotate_stop "读取解析记录失败"; return 1; }
        rid="" cur_ip=""
        for chk in "${records[@]}"; do [[ $chk == *" A "* ]] && { read -r rid _ cur_ip _ <<<"$chk"; break; }; done
        if [[ -z $rid ]]; then
            body=$(jq -n --arg n "$nd" --arg c "$new_ip" '{type:"A", name:$n, content:$c, ttl:1, proxied:false}')
            api POST "/zones/$zone_id/dns_records" "$body" || { rotate_stop "新增解析失败"; return 1; }
        elif [[ ${cur_ip,,} != "${new_ip,,}" ]]; then
            api PATCH "/zones/$zone_id/dns_records/$rid" "$(jq -n --arg c "$new_ip" '{content:$c}')" || { rotate_stop "更新解析失败"; return 1; }
        fi
    else
        for i in 1 2 3 4 5 6 7 8; do
            nd=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 6).$p
            domain=$nd
            find_zone || { rotate_stop "找不到 $nd 所在的 Cloudflare 域名"; return 1; }
            get_records || { rotate_stop "读取解析记录失败"; return 1; }
            (( ${#records[@]} == 0 )) && break
            nd=""
        done
        [[ -n $nd ]] || { rotate_stop "连续 8 次随机的子域名都已存在，请重试"; return 1; }
        body=$(jq -n --arg n "$nd" --arg c "$new_ip" '{type:"A", name:$n, content:$c, ttl:1, proxied:false}')
        api POST "/zones/$zone_id/dns_records" "$body" || { rotate_stop "新增解析失败"; return 1; }
        kv_set "$DOMAIN_CONF" PENDING_DOMAIN "$nd" 644
    fi
    get_records || { rotate_stop "新增后读取解析失败"; return 1; }
    chk=$(printf '%s\n' "${records[@]}" | awk '$2=="A"{print $3; exit}')
    [[ ${chk,,} == "${new_ip,,}" ]] || { rotate_stop "自查失败：新域名的 A 记录是 ${chk:-空}，不是 $new_ip"; return 1; }
    echo "  [通过] 新域名 ${G}${nd}${N} -> ${G}${new_ip}${N}"

    # 新域名已经建立成功: 立刻记录成当前域名，并登记旧域名为必须删除、节点同步为待完成。
    # 从这里开始，无论后面哪一步失败（甚至被中断），收尾时都会删除旧域名。
    save_domain "$nd" || { rotate_stop "记录新域名失败"; return 1; }
    kv_set "$DOMAIN_CONF" OLD_DOMAIN "$ROT_OLD" 644
    kv_set "$DOMAIN_CONF" SYNC_PENDING 1 644
    kv_del "$DOMAIN_CONF" SYNC_VLESS_DONE
    kv_del "$DOMAIN_CONF" PENDING_DOMAIN
    ROT_RECORDED=1 ROT_DEL_PENDING=1
    trap 'rotate_on_exit' EXIT
    trap 'rotate_interrupted' INT TERM HUP

    ROT_STEP="2/7 出口 IP"
    rotate_outbound "$new_ip"

    # 先同步 vless（不需要证书），vless 一启用就推送"修复成功"，不等后面的步骤。
    # nowhere 是可选的: 记录了并且能找到节点 ID 才处理（证书 + 改域名 + 重装）；否则跳过，手动运行时再问要不要申请证书。两边互不阻塞
    local vfail=0 nfail=0
    ROT_STEP="3/7 vless: 修改节点域名、重装 xboard-node、确保启用"
    if rotate_vless_host "$nd"; then
        ST_VLESS="已改域名，待重装"
        if rotate_vless_finish; then ST_VLESS="已改域名并重装，已启用"; vless_ok_notify; else ST_VLESS="重装或启用失败"; vfail=1; fi
    else
        ST_VLESS="改域名失败"; vfail=1
    fi

    if nw_check; then
        ROT_STEP="4/7 证书"
        issue_cert_soft "$nd"
        ROT_STEP="5/7 nowhere: 修改节点域名、重装 nowhere-agent"
        if rotate_nowhere_host "$nd"; then
            ST_NOWHERE="已改域名，待重装"
            if rotate_nowhere_finish; then ST_NOWHERE="已改域名并重装（启动需几分钟）"; else ST_NOWHERE="重装失败"; nfail=1; fi
        else
            ST_NOWHERE="改域名失败"; nfail=1
        fi
    else
        ST_NOWHERE="已跳过（$NW_WHY）"
        echo "  [跳过] nowhere: $NW_WHY"
        if (( ROT_INTERACTIVE )) && confirm "是否为新域名 $nd 申请证书？（目录里已有覆盖它的证书会直接使用）"; then
            ROT_STEP="4/7 证书"
            issue_cert_soft "$nd"
        fi
    fi
    if (( vfail || nfail )); then
        rotate_stop "节点同步没有全部完成（vless: $ST_VLESS；nowhere: $ST_NOWHERE）"; return 1
    fi

    kv_del "$DOMAIN_CONF" SYNC_PENDING
    kv_del "$DOMAIN_CONF" SYNC_VLESS_DONE
    ROT_STEP="7/7 删除旧域名解析"
    rotate_finalize
    echo
    echo "${G}换域名完成${N}: $ROT_OLD -> ${G}${nd}${N}（IP ${G}${new_ip}${N}）"
    echo "提示: 用户需要刷新订阅才能拿到新域名。"
    [[ $ST_NOWHERE == 已改* ]] && echo "nowhere 节点启动需要几分钟。"
    trap - EXIT INT TERM HUP
}

# 手动换域名（菜单 9 / -rotate）: 测速选最优 IP，然后走换域名流程。参数: yes = 不再确认
rotate_manual() {
    local yes=$1 domain zone_id="" records=() records_json row i ip total=${#PROBES[@]}
    local OKC=() bestn=-1 pick=-1 def4 old_ip="" new_ip
    need_tools || return 1
    load_ips
    (( ${#IPS[@]} )) || { err "未检测到 IP 地址"; return 1; }
    if ! domain=$(saved_domain); then
        echo "${R}[提示] 没有记录的域名。请先用菜单 2 / 3 / 5 设置，或在菜单 4 输入一次域名。${N}"; return 1
    fi
    rotate_ready || return 1
    echo "当前记录的域名: ${G}${domain}${N}"
    [[ -z $EMAIL ]] && EMAIL=${CF_EMAIL:-}
    [[ -z $KEY ]] && KEY=${CF_KEY:-}
    login || return 1
    find_zone || return 1
    get_records || return 1
    cleanup_old_domain
    for row in "${records[@]}"; do [[ $row == *" A "* ]] && { read -r _ _ old_ip _ <<<"$row"; break; }; done
    echo "当前解析: ${old_ip:-（没有 A 记录）}"
    echo "正在测试各 IPv4 到三网节点的连通性（约 10 秒）..."
    probe_counts || return 1
    def4=$(ip -4 route get 114.114.114.114 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
    echo
    for i in "${!IPS[@]}"; do
        ip=${IPS[$i]}; [[ $ip == *:* ]] && continue
        echo "$((i+1)). ${NICS[$i]}  $ip  ${OKC[$i]}/${total} 通$([[ $ip == "$old_ip" ]] && echo "  (当前解析)")"
    done
    echo
    if ! pick_best; then
        echo "${R}[提示] 没有可用的连通 IP：所有 IPv4 到三网节点都不通。没有做任何改动。${N}"; return 2
    fi
    new_ip=${IPS[$pick]}
    echo "新域名将使用: ${G}${new_ip}${N}  (${bestn}/${total} 通)"
    if [[ $yes != yes ]]; then
        confirm "确认换域名？（新增随机子域名 → 改 vless 节点并重装 → 有 nowhere 时一并处理 → 最后删除旧域名 $domain）" || { echo "已取消"; return 0; }
    fi
    ROT_INTERACTIVE=0; [[ $yes == yes ]] || ROT_INTERACTIVE=1
    ROT_REASON="手动换域名" ROT_OLD_IP=$old_ip
    rotate_core "$new_ip"
}

# ---------- 12. 快速中转配置 ----------
# 中转节点: 同一个域名下，不同端口 + 不同 socks5 出站的多个节点。域名被屏蔽时，只批量换这几个节点的域名。
# 记录: RELAY_NODE_IDS（节点 ID，逗号分隔）、RELAY_TEMPLATE_ID（中转模板节点，只记一个，必须在 RELAY_NODE_IDS 里）、RELAY_SYNC_PENDING
# 当前域名 DOMAIN 和菜单 4 共用同一个记录，Xboard 后台账号 XB_LOGIN 和菜单 4 / 7 / 9 共用。
# 只改节点的域名，不改显示状态（管理员手动关闭的节点不会被打开）。不申请证书、不改出口 IP、不动 nowhere、不推送 Telegram。

relay_ids() {
    local v
    v=$(kv_get "$DOMAIN_CONF" RELAY_NODE_IDS) || return 1
    printf '%s\n' "$v" | sed -E 's/[,，[:space:]]+/\n/g' | grep -E '^[0-9]+$' | awk '!seen[$0]++'
}

# 保存 ID 列表（参数: 若干 ID；没有参数 = 全部删除）。模板节点不在列表里时一并取消
relay_ids_save() {
    local tpl
    if (( $# == 0 )); then
        kv_del "$DOMAIN_CONF" RELAY_NODE_IDS; kv_del "$DOMAIN_CONF" RELAY_TEMPLATE_ID; return 0
    fi
    kv_set "$DOMAIN_CONF" RELAY_NODE_IDS "$(printf '%s\n' "$@" | awk '!seen[$0]++' | paste -sd, -)" 644 || return 1
    if tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) && ! in_list "$tpl" "$@"; then
        kv_del "$DOMAIN_CONF" RELAY_TEMPLATE_ID
        echo "（中转模板节点 $tpl 已不在记录里，已一并取消）"
    fi
}

# 把用户输入的一串 ID 拆成数组 RP（去重，必须全是数字）
RP=()
relay_parse() {
    local x
    RP=()
    mapfile -t RP < <(printf '%s' "$1" | tr -d '\r' | sed -E 's/[,，[:space:]]+/\n/g' | grep -v '^$' | awk '!seen[$0]++')
    (( ${#RP[@]} )) || { err "没有输入节点 ID"; return 1; }
    for x in "${RP[@]}"; do [[ $x =~ ^[0-9]+$ ]] || { err "节点 ID 必须是数字（$x）"; RP=(); return 1; }; done
}

# 到后台核对这些 ID 是否存在并显示名称。参数: ID...。有不存在的返回 1；还没有后台账号 / 登录失败时，提示后返回 0（先记录，不校验）
relay_verify() {
    local x nm bad=0
    if ! { kv_get "$CRED_FILE" XB_LOGIN >/dev/null && xb_login; }; then
        echo "（还没有可用的后台账号，暂时无法核对节点，先记录）"; return 0
    fi
    xb_call GET "/api/v2/$XB_PATH/server/manage/getNodes" || return 1
    for x in "$@"; do
        nm=$(jq -r --argjson id "$x" '.data[]? | select(.id==$id) | "\(.name)（\(.type)，\(.host):\(.port)）"' <<<"$XB_RES")
        if [[ -n $nm ]]; then echo "  $x  $nm"; else err "Xboard 里没有 ID 为 $x 的节点"; bad=1; fi
    done
    (( bad == 0 ))
}

relay_header() {
    local d ids=() tpl n lg
    d=$(saved_domain) || d="（未记录）"
    mapfile -t ids < <(relay_ids)
    tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) || tpl="无"
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null && lg="已设置" || lg="未设置"
    echo "当前域名: ${G}${d}${N}   已记录节点: ${#ids[@]} 个${ids[*]:+（${ids[*]}）}   中转模板节点: $tpl   后台账号: $lg"
    [[ $(kv_get "$DOMAIN_CONF" RELAY_SYNC_PENDING) == 1 ]] && echo "${R}[提示] 上次换域名后，节点域名没有全部同步成功，请用 7 补做。${N}"
    return 0
}

# 重启本机 xboard-node 并看端口
relay_restart() {
    echo
    echo "[本机] systemctl restart xboard-node"
    if systemctl restart xboard-node; then
        sleep 2
        echo "[本机] ss -tlnp | grep ':443'"
        if ss -tlnp 2>/dev/null | grep ':443'; then :; else echo "${R}[提示] 没有看到 443 端口在监听，请检查 xboard-node 是否正常启动${N}"; fi
    else
        echo "${R}[提示] xboard-node 重启失败，请登录服务器查看: systemctl status xboard-node${N}"
    fi
}

# 把记录的每个节点的域名改成 $1（只改域名，其余字段包括显示状态都保持原样），回读核对。结果: RLY_OK / RLY_FAIL
RLY_OK=0 RLY_FAIL=0
relay_sync_hosts() {
    local host=$1 id ids=() api2 node payload after tpl show
    local isshow='def b: if type=="boolean" then . elif type=="number" then (. != 0) else (. == "1" or . == "true") end; (.show | b)'
    RLY_OK=0 RLY_FAIL=0
    mapfile -t ids < <(relay_ids)
    tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) || tpl=""
    xb_login || { RLY_FAIL=${#ids[@]}; return 1; }
    api2="/api/v2/$XB_PATH/server"
    for id in "${ids[@]}"; do
        xb_call GET "$api2/manage/getNodes" || { RLY_FAIL=$((RLY_FAIL+1)); continue; }
        node=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
        [[ -n $node ]] || { err "Xboard 里没有 ID 为 $id 的节点"; RLY_FAIL=$((RLY_FAIL+1)); continue; }
        if [[ $(jq -r '.host' <<<"$node") != "$host" ]]; then
            payload=$(xb_payload "$node" "$host")
            xb_call POST "$api2/manage/save" "$payload" || { RLY_FAIL=$((RLY_FAIL+1)); continue; }
            xb_call GET "$api2/manage/getNodes" || { RLY_FAIL=$((RLY_FAIL+1)); continue; }
            after=$(jq -c --argjson id "$id" '.data[]? | select(.id==$id)' <<<"$XB_RES")
            if [[ -z $after || $(jq -r '.host' <<<"$after") != "$host" ]]; then
                err "自查失败：节点 $id 的域名没有变成 $host"; RLY_FAIL=$((RLY_FAIL+1)); continue
            fi
            echo "  [通过] 节点 $id $(jq -r '"\(.name)（端口 \(.port)）"' <<<"$after") 域名已改为 $host"
        else
            after=$node
            echo "  [通过] 节点 $id $(jq -r '"\(.name)（端口 \(.port)）"' <<<"$after") 域名已经是 $host"
        fi
        RLY_OK=$((RLY_OK+1))
        # 显示状态不改，只提醒
        if [[ $id == "$tpl" ]]; then
            echo "         （中转模板节点，显示状态不动）"
        elif ! jq -e "$isshow" >/dev/null 2>&1 <<<"$after"; then
            echo "         ${R}[提醒] 这个节点目前是隐藏状态（没有改动它），需要的话请到后台手动打开${N}"
        fi
    done
    (( RLY_FAIL == 0 ))
}

# 2. 核对节点 ID
relay_check() {
    local d ids=() api2 live=() miss=() gone=() x tpl add
    d=$(saved_domain) || { err "还没有记录当前域名，请先用 3 设置"; return 1; }
    mapfile -t ids < <(relay_ids)
    xb_login || return 1
    xb_call GET "/api/v2/$XB_PATH/server/manage/getNodes" || return 1
    mapfile -t live < <(jq -r --arg d "${d,,}" '.data[]? | select((.host // "" | ascii_downcase) == $d) | .id' <<<"$XB_RES" | sort -n)
    echo "当前域名: ${G}${d}${N}"
    echo "后台使用该域名的节点: ${#live[@]} 个${live[*]:+（${live[*]}）}"
    echo "已记录的节点:         ${#ids[@]} 个${ids[*]:+（${ids[*]}）}"
    for x in "${live[@]}"; do in_list "$x" "${ids[@]}" || miss+=("$x"); done
    for x in "${ids[@]}"; do in_list "$x" "${live[@]}" || gone+=("$x"); done
    if (( ${#miss[@]} == 0 && ${#gone[@]} == 0 )); then
        echo "${G}一致${N}"
    else
        echo "${R}不一致${N}"
        for x in "${miss[@]}"; do echo "  后台有、没记录: $x  $(jq -r --argjson id "$x" '.data[]? | select(.id==$id) | "\(.name)（端口 \(.port)）"' <<<"$XB_RES")"; done
        for x in "${gone[@]}"; do
            add=$(jq -r --argjson id "$x" '.data[]? | select(.id==$id) | "域名是 \(.host)，不是当前域名"' <<<"$XB_RES")
            echo "  已记录、但${add:-后台找不到这个节点}: $x"
        done
    fi
    tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) || tpl=""
    for x in "${ids[@]}"; do
        [[ $x == "$tpl" ]] && continue
        xb_node_visible "$x"; (( $? == 1 )) && echo "  ${R}[提醒]${N} 节点 $x 目前是隐藏状态"
    done
    if (( ${#miss[@]} )); then
        echo
        if confirm "是否把「后台有、没记录」的 ${#miss[@]} 个节点（${miss[*]}）加进记录？"; then
            relay_ids_save "${ids[@]}" "${miss[@]}" && echo "已记录: $(relay_ids | paste -sd, -)"
        fi
    fi
    if (( ${#gone[@]} )); then
        echo "（「已记录、但域名不对」的节点没有自动删除；如果是记错了，用 5 修改或删除。域名没同步的，用 7 同步。）"
    fi
}

# 3. 当前域名
relay_domain_menu() {
    local d new c
    d=$(saved_domain) && echo "当前记录的域名: ${G}${d}${N}（和菜单 4 是同一个记录；这里只改记录，不动 Cloudflare 解析）" || echo "还没有记录域名"
    read -rp "输入新的域名（完整域名，回车 = 不修改）: " new
    new=$(printf '%s' "$new" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    [[ -n $new ]] || { echo "未修改"; return 0; }
    [[ $new =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || { err "域名格式不对"; return 1; }
    [[ $new == "$d" ]] && { echo "和现在记录的一样，未修改"; return 0; }
    echo "注意: 菜单 4 / 8 / 9 用的也是这个记录。"
    confirm "确认把记录的域名改为 $new ？" || { echo "已取消"; return 0; }
    save_domain "$new"
}

# 4. 后台地址账户密码
relay_login_menu() {
    local s c cur url mail
    if cur=$(kv_get "$CRED_FILE" XB_LOGIN); then
        url=${cur%%!*}; mail=${cur#*!}; mail=${mail%%!*}
        [[ $url =~ ^(https?://[^/]+) ]] && url=${BASH_REMATCH[1]}
        echo "已记录: 面板 ${url}/****   账号 $mail   （菜单 4 / 7 / 9 共用）"
    else
        echo "还没有记录后台账号"
    fi
    echo "1. 设置 / 修改（先登录验证，成功才保存）"
    echo "2. 删除记录"
    echo "0. 返回"
    read -rp "请选择 [0-2]: " c
    case $c in
        1)
            echo "格式: 后台地址!邮箱!密码   例如 https://panel.example.com/abcd1234!admin@example.com!密码"
            read -rsp "输入（不会显示，回车取消）: " s; echo
            s=${s%$'\r'}
            [[ -n $s ]] || { echo "已取消"; return 0; }
            need_tools >/dev/null 2>&1
            XB_AUTH="" XB_BASE="" XB_PATH=""
            if xb_login_str "$s"; then
                kv_set "$CRED_FILE" XB_LOGIN "$s" 600 && echo "已记录后台账号"
            else
                echo "没有保存（上面是原因）"
            fi ;;
        2)
            kv_get "$CRED_FILE" XB_LOGIN >/dev/null || { echo "没有记录可删"; return 0; }
            confirm "确认删除后台账号记录？（菜单 4 / 7 / 9 也会用不了，直到重新设置）" || { echo "已取消"; return 0; }
            kv_del "$CRED_FILE" XB_LOGIN && XB_AUTH="" XB_BASE="" XB_PATH="" && echo "已删除" ;;
        *) return 0 ;;
    esac
}

# 5. 节点 ID
relay_ids_menu() {
    local c s ids=() n i new
    while true; do
        mapfile -t ids < <(relay_ids)
        echo
        echo "已记录节点 ID: ${ids[*]:-（无）}"
        echo "1. 新增（可一次输入多个，用英文逗号隔开，例如 301,302,303）"
        echo "2. 修改某个 ID（输错了）"
        echo "3. 删除某个 ID"
        echo "4. 删除全部 ID"
        echo "0. 返回"
        read -rp "请选择 [0-4]: " c || return 0
        case $c in
            1)
                read -rp "输入要新增的节点 ID: " s
                relay_parse "$s" || continue
                new=()
                for i in "${RP[@]}"; do in_list "$i" "${ids[@]}" && echo "  $i 已经记录过，跳过" || new+=("$i"); done
                (( ${#new[@]} )) || { echo "没有需要新增的"; continue; }
                relay_verify "${new[@]}" || { echo "没有记录"; continue; }
                relay_ids_save "${ids[@]}" "${new[@]}" && echo "已记录: $(relay_ids | paste -sd, -)" ;;
            2)
                (( ${#ids[@]} )) || { echo "还没有记录"; continue; }
                for i in "${!ids[@]}"; do echo "  $((i+1)). ${ids[$i]}"; done
                read -rp "修改第几个: " n
                [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || { err "序号不对"; continue; }
                read -rp "把 ${ids[$((n-1))]} 改成（节点 ID）: " s
                relay_parse "$s" || continue
                (( ${#RP[@]} == 1 )) || { err "只能输入一个 ID"; continue; }
                in_list "${RP[0]}" "${ids[@]}" && [[ ${RP[0]} != "${ids[$((n-1))]}" ]] && { err "${RP[0]} 已经在记录里"; continue; }
                relay_verify "${RP[0]}" || { echo "没有修改"; continue; }
                local old=${ids[$((n-1))]} tpl
                ids[$((n-1))]=${RP[0]}
                if tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) && [[ $tpl == "$old" ]]; then
                    kv_set "$DOMAIN_CONF" RELAY_TEMPLATE_ID "${RP[0]}" 644 && echo "（中转模板节点也跟着改成 ${RP[0]}）"
                fi
                relay_ids_save "${ids[@]}" && echo "已修改: $old -> ${RP[0]}   现在: $(relay_ids | paste -sd, -)" ;;
            3)
                (( ${#ids[@]} )) || { echo "还没有记录"; continue; }
                for i in "${!ids[@]}"; do echo "  $((i+1)). ${ids[$i]}"; done
                read -rp "删除第几个: " n
                [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || { err "序号不对"; continue; }
                s=${ids[$((n-1))]}
                confirm "确认从记录里删除节点 $s ？（只删记录，不动后台的节点）" || { echo "已取消"; continue; }
                unset "ids[$((n-1))]"
                relay_ids_save "${ids[@]}" && echo "已删除 $s   现在: $(relay_ids | paste -sd, - || true)" ;;
            4)
                (( ${#ids[@]} )) || { echo "还没有记录"; continue; }
                confirm "确认删除全部 ${#ids[@]} 个节点 ID 记录？（连中转模板节点记录一起清除，只删记录，不动后台的节点）" || { echo "已取消"; continue; }
                relay_ids_save && echo "已全部删除" ;;
            *) return 0 ;;
        esac
    done
}

# 6. 中转模板节点
relay_template_menu() {
    local ids=() tpl c n i
    mapfile -t ids < <(relay_ids)
    tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) || tpl=""
    echo "中转模板节点: ${tpl:-（未设置）}"
    echo "（模板节点是给别的节点复制用的，不需要显示；换域名时只改它的域名，不改显示状态。只能设置一个，且必须是已记录的节点。）"
    echo "1. 设置 / 修改"
    echo "2. 取消"
    echo "0. 返回"
    read -rp "请选择 [0-2]: " c
    case $c in
        1)
            (( ${#ids[@]} )) || { echo "还没有记录节点 ID，请先用 5 添加"; return 0; }
            for i in "${!ids[@]}"; do echo "  $((i+1)). ${ids[$i]}"; done
            read -rp "选哪个（序号）: " n
            [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || { err "序号不对"; return 1; }
            kv_set "$DOMAIN_CONF" RELAY_TEMPLATE_ID "${ids[$((n-1))]}" 644 && echo "中转模板节点: ${ids[$((n-1))]}" ;;
        2)
            [[ -n $tpl ]] || { echo "没有设置"; return 0; }
            kv_del "$DOMAIN_CONF" RELAY_TEMPLATE_ID && echo "已取消" ;;
    esac
}

# 7. 把节点域名同步成当前域名
relay_sync_menu() {
    local d ids=()
    d=$(saved_domain) || { err "还没有记录当前域名"; return 1; }
    mapfile -t ids < <(relay_ids)
    (( ${#ids[@]} )) || { err "还没有记录节点 ID"; return 1; }
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null || { err "还没有记录后台账号"; return 1; }
    need_tools || return 1
    confirm "把 ${#ids[@]} 个节点（${ids[*]}）的域名同步为 $d ，然后重启本机 xboard-node？" || { echo "已取消"; return 0; }
    if relay_sync_hosts "$d"; then
        kv_del "$DOMAIN_CONF" RELAY_SYNC_PENDING
        echo "${G}全部同步完成${N}（$RLY_OK 个）"
    else
        echo "${R}成功 $RLY_OK 个，失败 $RLY_FAIL 个，请处理后再来一次。${N}"
    fi
    relay_restart
}

# 1. 快速更换中转域名（只需要一次确认）
relay_fast() {
    local domain zone_id="" records=() records_json row i ip total=${#PROBES[@]}
    local OKC=() bestn=-1 pick=-1 def4 old_ip="" new_ip old d p nd="" body chk ids=() x others=()
    need_tools || return 1
    d=$(saved_domain) || { err "还没有记录当前域名，请先用 3 设置"; return 1; }
    mapfile -t ids < <(relay_ids)
    (( ${#ids[@]} )) || { err "还没有记录节点 ID，请先用 5 添加"; return 1; }
    kv_get "$CRED_FILE" XB_LOGIN >/dev/null || { err "还没有记录后台账号，请先用 4 设置"; return 1; }
    load_ips
    (( ${#IPS[@]} )) || { err "未检测到 IP 地址"; return 1; }
    [[ -z $EMAIL ]] && EMAIL=${CF_EMAIL:-}
    [[ -z $KEY ]] && KEY=${CF_KEY:-}
    login || return 1
    xb_login || return 1
    domain=$d
    find_zone || return 1
    get_records || return 1
    cleanup_old_domain
    for row in "${records[@]}"; do [[ $row == *" A "* ]] && { read -r _ _ old_ip _ <<<"$row"; break; }; done
    echo "当前域名: ${G}${d}${N}   当前解析: ${old_ip:-（没有 A 记录）}"
    echo "正在测试各 IPv4 到三网节点的连通性（约 10 秒）..."
    probe_counts || return 1
    def4=$(ip -4 route get 114.114.114.114 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
    echo
    for i in "${!IPS[@]}"; do
        ip=${IPS[$i]}; [[ $ip == *:* ]] && continue
        echo "$((i+1)). ${NICS[$i]}  $ip  ${OKC[$i]}/${total} 通$([[ $ip == "$old_ip" ]] && echo "  (当前解析)")"
    done
    echo
    if ! pick_best; then
        echo "${R}[提示] 没有可用的连通 IP：所有 IPv4 到三网节点都不通。没有做任何改动（旧域名解析还在）。${N}"; return 2
    fi
    new_ip=${IPS[$pick]}
    # 菜单 4 绑定的 vless 节点如果也用这个域名、但不在中转记录里，换域名后它们会留在旧域名上
    if mapfile -t x < <(vless_ids) && (( ${#x[@]} )); then
        for i in "${x[@]}"; do in_list "$i" "${ids[@]}" || others+=("$i"); done
    fi
    echo "将要执行:"
    echo "  1. 马上删除 Cloudflare 上 $d 的全部解析"
    echo "  2. 在 $(cert_base "$d") 下生成随机子域名，A 记录指向 ${G}${new_ip}${N}（${bestn}/${total} 通）"
    echo "  3. 到后台把 ${#ids[@]} 个节点（${ids[*]}）的域名改成新域名（只改域名，不改显示状态）"
    echo "  4. 本机 systemctl restart xboard-node，并查看 443 端口"
    if (( ${#others[@]} )); then
        echo "${R}  [注意] 菜单 4 绑定的节点 ${others[*]} 不在中转记录里；如果它们也用 $d ，换域名后会留在旧域名上。需要的话先用 5 添加。${N}"
    fi
    confirm "确认开始？" || { echo "已取消"; return 0; }

    # 先建新域名（建成才删旧的，这样建不成时旧域名还在），然后马上删旧域名
    old=$d p=$(cert_base "$old")
    for i in 1 2 3 4 5 6 7 8; do
        nd=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 6).$p
        domain=$nd
        find_zone || return 1
        get_records || return 1
        (( ${#records[@]} == 0 )) && break
        nd=""
    done
    [[ -n $nd ]] || { err "连续 8 次随机的子域名都已存在，请重试（没有做任何改动）"; return 1; }
    body=$(jq -n --arg n "$nd" --arg c "$new_ip" '{type:"A", name:$n, content:$c, ttl:1, proxied:false}')
    api POST "/zones/$zone_id/dns_records" "$body" || { err "新增解析失败，没有做任何改动"; return 1; }
    get_records || return 1
    chk=$(printf '%s\n' "${records[@]}" | awk '$2=="A"{print $3; exit}')
    [[ ${chk,,} == "${new_ip,,}" ]] || { err "自查失败：新域名的 A 记录是 ${chk:-空}，不是 $new_ip（旧域名没有删）"; return 1; }
    echo "  [通过] 新域名 ${G}${nd}${N} -> ${G}${new_ip}${N}"
    save_domain "$nd" || { err "记录新域名失败（旧域名没有删）"; return 1; }
    kv_set "$DOMAIN_CONF" OLD_DOMAIN "$old" 644
    kv_set "$DOMAIN_CONF" RELAY_SYNC_PENDING 1 644
    echo "删除旧域名 $old 的解析..."
    if delete_domain_records "$old"; then
        kv_del "$DOMAIN_CONF" OLD_DOMAIN
        acme_forget "$old"
    else
        echo "${R}[提示] 旧域名 $old 这次没有删成，下次运行（菜单 8 / 9 / 12-1 / -auto）会自动再删。${N}"
    fi

    echo
    echo "[后台] 修改节点域名..."
    if relay_sync_hosts "$nd"; then
        kv_del "$DOMAIN_CONF" RELAY_SYNC_PENDING
        echo "${G}节点域名全部修改完成（$RLY_OK 个）${N}"
    else
        echo "${R}节点域名成功 $RLY_OK 个，失败 $RLY_FAIL 个。解析和记录已经换成新域名，失败的请用 7 补做。${N}"
    fi
    relay_restart
    echo
    echo "${G}中转域名已更换${N}: $old -> ${G}${nd}${N}（IP ${new_ip}）"
    echo "提示: 用户需要更新订阅才能拿到新域名。"
}

relay_menu() {
    local c
    need_tools || return 1
    while true; do
        echo
        relay_header
        echo "1. 快速更换中转域名（只需一次确认）"
        echo "2. 核对节点 ID（后台使用当前域名的节点数 vs 已记录数）"
        echo "3. 当前域名: 查看 / 修改记录"
        echo "4. 后台地址账户密码: 设置 / 修改 / 删除"
        echo "5. 节点 ID: 新增 / 修改 / 删除某个 / 删除全部"
        echo "6. 中转模板节点: 设置 / 取消"
        echo "7. 把节点域名同步成当前域名（换域名中途失败时补做）"
        echo "0. 返回"
        read -rp "请选择 [0-7]: " c || return 0
        echo
        case $c in
            1) relay_fast ;;
            2) relay_check ;;
            3) relay_domain_menu ;;
            4) relay_login_menu ;;
            5) relay_ids_menu ;;
            6) relay_template_menu ;;
            7) relay_sync_menu ;;
            0) return 0 ;;
            *) echo "输入无效" ;;
        esac
    done
}

# 命令行参数: -auto = 自动更换 IP（被封则换域名）后退出；-rotate = 直接换域名（不再确认）后退出
case ${1:-} in
    -auto|--auto|auto) auto_change; exit $? ;;
    -rotate|--rotate) rotate_manual yes; exit $? ;;
    -tg-test|--tg-test) need_tools || exit 1; if tg_load; then tg_send "🔔 测试消息
服务器：$(tg_name)
时间：$(tg_now)"; exit $?; else echo "还没有设置 Telegram 推送，请先在菜单 10 设置"; exit 1; fi ;;
esac

# ---------- 主菜单 ----------
while true; do
    load_ips
    echo
    show_ips
    echo
    echo "1. 开启 BBR"
    echo "2. 新增域名解析"
    echo "3. 更改域名解析"
    echo "4. 测试服务器IP连通性"
    echo "5. 删除域名并新增域名"
    echo "6. 修改出口IP"
    echo "7. Xboard 一键添加服务器和节点（复制节点 $XB_TEMPLATE_ID）"
    echo "8. 检测是否被屏蔽，被屏蔽则自动换域名（无需确认；也可用 bash cf-ip.sh -auto）"
    echo "9. 换域名（新随机子域名 + 改 vless 节点并重装 + 有 nowhere 时一并处理 + 删旧域名；也可用 bash cf-ip.sh -rotate）"
    echo "10. Telegram 推送设置（换域名结果、所有 IP 都不通时推送到你的机器人）"
    echo "11. 添加服务器 IP（服务商给的 IP，提示输入即可添加，可连续添加多个，开机自动恢复）"
    echo "12. 快速中转配置（中转节点批量换域名；记录域名 / 后台账号 / 节点 ID / 模板节点）"
    echo "0. 退出"
    read -rp "请选择 [0-12]: " choice || exit 0
    echo
    case $choice in
        1) enable_bbr ;;
        2) add_record ;;
        3) change_record ;;
        4) test_ips ;;
        5) replace_domain ;;
        6) change_outbound ;;
        7) add_xboard_quick ;;
        8) auto_change ;;
        9) rotate_manual ;;
        10) tg_menu ;;
        11) extra_menu ;;
        12) relay_menu ;;
        0) exit 0 ;;
        *) echo "输入无效，请重新选择"; continue ;;
    esac
    echo
    read -rp "按回车返回菜单..." _ || exit 0
done
