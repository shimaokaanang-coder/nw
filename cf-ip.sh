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
            echo "该解析已经存在，无需新增"; return 0
        fi
    done
    if printf '%s\n' "${records[@]}" | grep -q " $type "; then
        echo "提示: 已有 $type 记录，继续新增会让域名同时解析到多个 IP。如需替换请用菜单 3"
        confirm "是否继续新增？" || return 0
    fi
    create_record && after_dns "$domain" "$new_ip"
}

# ---------- 3. 更改解析 ----------
change_record() {
    local domain new_ip type zone_id records=() rows=() resolved=() matched="" r row n
    local record_id old_ip proxied body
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
        create_record && after_dns "$domain" "$new_ip"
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
    [[ ${old_ip,,} == "${new_ip,,}" ]] && { echo "新旧 IP 相同，无需修改"; return 0; }
    confirm "确认修改 $domain: $old_ip -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg c "$new_ip" '{content:$c}')
    api PATCH "/zones/$zone_id/dns_records/$record_id" "$body" || return 1
    echo "修改成功: $domain -> ${G}${new_ip}${N} （代理状态不变: $proxied）"
    after_dns "$domain" "$new_ip"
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
        echo "$((i+1)). ${NICS[$i]}  $ip  ${okc}/${total} 通$([[ $def4 == "$ip" ]] && echo '  (当前默认出口)')"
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
        echo "没有可删除的记录，且 $new_domain 已解析到 $new_ip，无需操作"; return 0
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
issue_cert() {
    local d=$1 rc bad=0 dre end
    [[ $EUID -eq 0 ]] || { err "申请证书需要 root 权限"; return 1; }
    command -v openssl >/dev/null || { err "请先安装 openssl"; return 1; }
    login || return 1

    if [[ ! -x $ACME_SH ]]; then
        echo "正在安装 acme.sh ..."
        ensure_cron || echo "警告: cron 未安装成功，自动续签可能不生效"
        curl -fsSL https://get.acme.sh | sh -s email="$EMAIL" >/dev/null 2>&1
        [[ -x $ACME_SH ]] || { err "acme.sh 安装失败（可能无法访问 get.acme.sh），请手动安装后重试"; return 1; }
    fi

    echo "正在向 Let's Encrypt 申请 $d 的证书（DNS 验证，约需 1~2 分钟）..."
    CF_Email="$EMAIL" CF_Key="$KEY" "$ACME_SH" --issue --dns dns_cf -d "$d" -k ec-256 --server letsencrypt
    rc=$?
    if (( rc == 2 )); then
        echo "该域名已有未到期的证书，直接使用现有证书"
    elif (( rc != 0 )); then
        err "证书申请失败（上面是 acme.sh 的输出），保存目录里的原文件没有改动"; return 1
    fi

    mkdir -p "$CERT_DIR" || { err "无法创建 $CERT_DIR"; return 1; }
    "$ACME_SH" --install-cert -d "$d" --ecc \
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
    dre=${d//./\\.}
    if openssl x509 -in "$CERT_DIR/cert.crt" -noout -text 2>/dev/null | grep -qiE "DNS:${dre}(,|$|[[:space:]])"; then
        echo "  [通过] 证书包含域名 $d"
    else
        echo "  ${R}[失败] 证书里没有域名 $d${N}"; bad=1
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
    set_outbound_ip "$ip"
    echo
    if confirm "是否为 $d 申请 SSL 证书？（保存到 $CERT_DIR，自动续签，已有文件会被覆盖）"; then
        issue_cert "$d"
    fi
}

# ---------- 7. Xboard 添加服务器和节点 ----------
XB_BASE="" XB_PATH="" XB_AUTH="" XB_RES=""

# 带默认值的输入，结果存入 REPLY_VAL。参数: 提示 默认值
ask() {
    local v
    read -rp "$1${2:+ [$2]}: " v || return 1
    REPLY_VAL=${v:-$2}
}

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

# 登录 Xboard 后台（账号密码只在本次运行中使用，不写入文件）
xb_login() {
    [[ -n $XB_AUTH ]] && return 0
    local url email pass body auth admin
    echo
    read -rp "请输入后台地址（含后台路径，如 https://panel.example.com/abcd1234）: " url
    url=${url%%#*}
    [[ $url =~ ^(https?://[^/]+)/([^/?]+) ]] || { err "后台地址格式不对，需要包含后台路径，例如 https://panel.example.com/abcd1234"; return 1; }
    XB_BASE=${BASH_REMATCH[1]} XB_PATH=${BASH_REMATCH[2]}
    read -rp "请输入管理员邮箱: " email
    read -rsp "请输入管理员密码（输入时不显示）: " pass
    echo
    body=$(E="$email" P="$pass" jq -nc '{email:env.E, password:env.P}')
    if ! xb_call POST /api/v1/passport/auth/login "$body"; then XB_BASE="" XB_PATH=""; return 1; fi
    auth=$(jq -r '.data.auth_data // empty' <<<"$XB_RES")
    admin=$(jq -r '.data.is_admin // empty' <<<"$XB_RES")
    if [[ -z $auth ]]; then err "登录失败，没有拿到令牌"; XB_BASE="" XB_PATH=""; return 1; fi
    if [[ $admin != 1 && $admin != true ]]; then err "该账号不是管理员"; XB_BASE="" XB_PATH=""; return 1; fi
    XB_AUTH=$auth
    echo "${G}登录成功${N}"
}

xb_rollback_machine() {
    confirm "是否删除刚才新建的服务器（机器）ID $2？" || return 0
    xb_call POST "$1/machine/drop" "$(jq -nc --argjson id "$2" '{id:$id}')" && echo "已删除服务器 ID $2"
}

add_xboard_node() {
    local api2 nodes_json machines_json count tid tpl ttype mode mid="" mname="" mnotes="" mcmd=""
    local name host port sport rate showv=0 pos="" ans h before after_json newids newid sortbody
    local mcreated=0 bad=0 payload final_json
    need_tools || return 1
    xb_login || return 1
    api2="/api/v2/$XB_PATH/server"

    # 1. 读取现有节点和服务器
    xb_call GET "$api2/manage/getNodes" || return 1
    nodes_json=$(jq -c '.data // []' <<<"$XB_RES")
    count=$(jq 'length' <<<"$nodes_json")
    if (( count == 0 )); then
        err "面板里还没有任何节点。请先在后台手动建一个节点作为模板，之后就可以用脚本复制了"; return 1
    fi
    echo
    echo "面板里现有的节点（按排序）:"
    jq -r 'sort_by(.sort // 0, .id)[] | "  ID \(.id)  排序 \(.sort // 0)  \(.type)  \(.name)  \(.host):\(.port)  倍率 \(.rate)  服务器 \(.machine_id // "无")"' <<<"$nodes_json"
    xb_call GET "$api2/machine/fetch" || return 1
    machines_json=$(jq -c '.data // []' <<<"$XB_RES")
    echo
    echo "面板里现有的服务器（机器）:"
    if [[ $(jq 'length' <<<"$machines_json") == 0 ]]; then
        echo "  （还没有）"
    else
        jq -r '.[] | "  ID \(.id)  \(.name)  节点数 \(.servers_count // 0)"' <<<"$machines_json"
    fi

    # 2. 选模板
    echo
    read -rp "请输入作为模板的节点 ID（复制它的协议和设置）: " tid
    [[ $tid =~ ^[0-9]+$ ]] || { err "节点 ID 必须是数字"; return 1; }
    tpl=$(jq -c --argjson id "$tid" '.[] | select(.id==$id)' <<<"$nodes_json")
    [[ -n $tpl ]] || { err "没有 ID 为 $tid 的节点"; return 1; }
    ttype=$(jq -r '.type' <<<"$tpl")
    echo "模板: $(jq -r '"\(.name)（协议 \(.type)，\(.host):\(.port)）"' <<<"$tpl")"
    echo "提示: 协议设置（密钥、证书、密码等）会原样复制，请确认模板适合新节点"

    # 3. 服务器（机器）
    echo
    echo "服务器（机器）: 1) 新建一个  2) 选择已有的  3) 不绑定"
    read -rp "请选择 [1-3]: " mode
    case $mode in
        1) read -rp "请输入新服务器的名称: " mname
           [[ -n ${mname//[[:space:]]/} ]] || { err "服务器名称不能为空"; return 1; }
           read -rp "备注（可留空）: " mnotes ;;
        2) read -rp "请输入已有服务器的 ID: " mid
           [[ $mid =~ ^[0-9]+$ ]] || { err "服务器 ID 必须是数字"; return 1; }
           jq -e --argjson id "$mid" 'any(.[]; .id==$id)' >/dev/null <<<"$machines_json" \
               || { err "没有 ID 为 $mid 的服务器"; return 1; } ;;
        3) ;;
        *) err "选择无效"; return 1 ;;
    esac

    # 4. 节点自定义信息
    echo
    read -rp "请输入新节点的名称: " name
    [[ -n ${name//[[:space:]]/} ]] || { err "节点名称不能为空"; return 1; }
    show_ips
    read -rp "请输入节点地址（输入上面的 IP 序号，或直接输入域名/IP）: " h
    if [[ $h =~ ^[0-9]+$ ]]; then
        (( h >= 1 && h <= ${#IPS[@]} )) || { err "IP 序号超出范围"; return 1; }
        host=${IPS[$((h-1))]}
    else
        host=$(echo "$h" | tr -d '[:space:]')
    fi
    [[ -n $host ]] || { err "节点地址不能为空"; return 1; }
    ask "连接端口" "$(jq -r '.port' <<<"$tpl")" || return 1; port=$REPLY_VAL
    ask "后端服务端口" "$(jq -r '.server_port' <<<"$tpl")" || return 1; sport=$REPLY_VAL
    ask "倍率" "$(jq -r '.rate' <<<"$tpl")" || return 1; rate=$REPLY_VAL
    [[ $port =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || { err "连接端口必须是 1-65535 的数字"; return 1; }
    [[ $sport =~ ^[0-9]+$ ]] && (( sport >= 1 && sport <= 65535 )) || { err "后端服务端口必须是 1-65535 的数字"; return 1; }
    [[ $rate =~ ^[0-9]+(\.[0-9]+)?$ ]] || { err "倍率必须是数字"; return 1; }
    confirm "是否立即显示给用户？（选 N 则先隐藏）" && showv=1

    echo
    echo "新节点的排序位置: 0) 不调整  1) 排在最前  2) 排在最后  3) 指定位置"
    read -rp "请选择 [0-3]: " ans
    case $ans in
        0) ;;
        1) pos=1 ;;
        2) pos=$((count+1)) ;;
        3) read -rp "请输入位置序号（1-$((count+1))）: " pos
           [[ $pos =~ ^[0-9]+$ ]] && (( pos >= 1 && pos <= count+1 )) || { err "位置序号无效"; return 1; } ;;
        *) err "选择无效"; return 1 ;;
    esac

    echo
    echo "即将执行:"
    [[ $mode == 1 ]] && echo "  新建服务器（机器）: $mname"
    [[ $mode == 2 ]] && echo "  绑定已有服务器 ID: $mid"
    echo "  新建节点: $name | 协议 $ttype | $host:$port | 后端端口 $sport | 倍率 $rate | $( (( showv )) && echo 立即显示 || echo 先隐藏 )"
    [[ -n $pos ]] && echo "  排序: 放到第 $pos 位（会重新写入所有节点的排序值）"
    confirm "确认执行？" || { echo "已取消"; return 0; }

    # 5. 执行: 新建服务器 -> 新建节点 -> 找新节点 ID -> 排序
    if [[ $mode == 1 ]]; then
        xb_call POST "$api2/machine/save" "$(jq -nc --arg n "$mname" --arg o "$mnotes" '{name:$n} + (if $o=="" then {} else {notes:$o} end)')" || return 1
        mid=$(jq -r '.data.id // empty' <<<"$XB_RES")
        mcmd=$(jq -r '.data.install_command // empty' <<<"$XB_RES")
        [[ $mid =~ ^[0-9]+$ ]] || { err "没能读取到新服务器的 ID，请到后台核对"; return 1; }
        mcreated=1
        echo "已新建服务器: ID $mid ($mname)"
    fi

    before=$(jq -c '[.[].id]' <<<"$nodes_json")
    payload=$(jq -c --arg name "$name" --arg host "$host" --argjson port "$port" --argjson sport "$sport" \
        --argjson rate "$rate" --argjson show "$showv" --argjson mid "${mid:-null}" '
        {type, name:$name, show:$show, group_ids, route_ids, machine_id:$mid, enabled, host:$host, port:$port,
         server_port:$sport, tags, excludes, ips, rate:$rate, rate_time_enable, rate_time_ranges,
         custom_outbounds, custom_routes, cert_config, protocol_settings, transfer_enable}
        | with_entries(select(.value != null))' <<<"$tpl")
    if ! xb_call POST "$api2/manage/save" "$payload"; then
        (( mcreated )) && xb_rollback_machine "$api2" "$mid"
        return 1
    fi

    xb_call GET "$api2/manage/getNodes" || { err "创建后无法重新读取节点列表，请到后台核对"; return 1; }
    after_json=$(jq -c '.data // []' <<<"$XB_RES")
    newids=$(jq -c --argjson b "$before" '[.[].id] - $b' <<<"$after_json")
    if [[ $(jq 'length' <<<"$newids") != 1 ]]; then
        err "没有找到新建的节点（或同时多出了几个），请到后台核对"; return 1
    fi
    newid=$(jq -r '.[0]' <<<"$newids")
    echo "已新建节点: ID $newid ($name)"

    if [[ -n $pos ]]; then
        sortbody=$(jq -c --argjson nid "$newid" --argjson pos "$pos" '
            sort_by(.sort // 0, .id) | map(.id) | map(select(. != $nid)) as $ids
            | ($ids[:($pos-1)] + [$nid] + $ids[($pos-1):])
            | to_entries | map({id:.value, order:(.key+1)})' <<<"$after_json")
        xb_call POST "$api2/manage/sort" "$sortbody" || { echo "${R}排序失败，节点已创建，请到后台手动调整位置${N}"; bad=1; }
    fi

    # 6. 自查: 重新读取，核对节点信息、服务器绑定、排序
    echo "正在自查..."
    if xb_call GET "$api2/manage/getNodes"; then
        final_json=$(jq -c '.data // []' <<<"$XB_RES")
        if jq -e --argjson id "$newid" --arg name "$name" --arg host "$host" --arg type "$ttype" \
            --argjson port "$port" --argjson sport "$sport" --argjson rate "$rate" --argjson mid "${mid:-null}" '
            .[] | select(.id==$id)
            | (.name==$name and .host==$host and .type==$type
               and ((.port|tostring)==($port|tostring)) and ((.server_port|tostring)==($sport|tostring))
               and ((.rate|tonumber)==$rate) and (((.machine_id // 0)|tonumber)==(($mid // 0)|tonumber)))' \
            >/dev/null <<<"$final_json"; then
            echo "  [通过] 节点 $newid 的名称、协议、地址、端口、倍率${mid:+、服务器绑定}都与输入一致"
        else
            echo "  ${R}[失败] 节点 $newid 的信息与输入不一致，请到后台核对${N}"; bad=1
        fi
        if [[ -n $sortbody && $bad == 0 ]]; then
            if jq -e --argjson s "$sortbody" '. as $n | all($s[]; . as $i | (($n[] | select(.id==$i.id) | .sort) == $i.order))' \
                >/dev/null <<<"$final_json"; then
                echo "  [通过] 排序已生效，新节点排在第 $pos 位"
            else
                echo "  ${R}[失败] 排序值与预期不一致，请到后台核对${N}"; bad=1
            fi
        fi
    else
        echo "  ${R}[失败] 无法重新读取节点列表${N}"; bad=1
    fi
    (( bad )) && { err "自查未全部通过，请到后台核对"; return 1; }
    echo "${G}完成: 节点 ID $newid（$name）${N}"

    # 7. 新建了服务器时，给出安装命令，可选在本机直接执行
    if [[ -n $mcmd ]]; then
        echo
        echo "在要运行节点的服务器上执行这条命令安装并连接面板:"
        echo "  $mcmd"
        if confirm "是否在这台服务器上直接执行？"; then
            [[ $EUID -eq 0 ]] && mcmd=${mcmd//sudo /}
            bash -c "$mcmd"
        fi
    fi
}

# ---------- 8. Xboard 一键添加服务器和节点（复制模板节点） ----------
XB_TEMPLATE_ID=${XB_TEMPLATE_ID:-292}   # 复制哪个节点（可用环境变量 XB_TEMPLATE_ID 临时改）
XB_WAIT_SECS=${XB_WAIT_SECS:-60}        # 安装后等待面板收到连接的最长秒数
XB_WAIT_STEP=${XB_WAIT_STEP:-5}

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
        echo "  [提示] 这台服务器好像已经装过 xboard-node，重新执行可能会覆盖原来的配置"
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

add_xboard_quick() {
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
    read -rp "请输入节点域名: " node_host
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

    # 5. 自查: 重新读取，核对名称、域名、绑定，以及其余设置是否与模板一致
    echo "正在自查..."
    if xb_call GET "$api2/manage/getNodes"; then
        final_json=$(jq -c '.data // []' <<<"$XB_RES")
        if jq -e --argjson id "$newid" --argjson t "$tpl" --arg name "$node_name" --arg host "$node_host" --argjson mid "$mid" '
            .[] | select(.id==$id)
            | (.name==$name and .host==$host and .type==$t.type and (.machine_id|tonumber)==$mid
               and ((.port|tostring)==($t.port|tostring)) and ((.server_port|tostring)==($t.server_port|tostring))
               and ((.rate|tonumber)==($t.rate|tonumber)) and ((.show|tonumber)==($t.show|tonumber)))' \
            >/dev/null <<<"$final_json"; then
            echo "  [通过] 节点 $newid: 名称、域名、服务器绑定正确，协议、端口、倍率、显示状态与模板一致"
        else
            echo "  ${R}[失败] 节点 $newid 的信息与预期不一致，请到后台核对${N}"; bad=1
        fi
        if jq -e --argjson id "$newid" --argjson t "$tpl" '.[] | select(.id==$id) | .protocol_settings == $t.protocol_settings and .group_ids == $t.group_ids' \
            >/dev/null <<<"$final_json"; then
            echo "  [通过] 协议设置和权限组与模板完全一致"
        else
            echo "  [提示] 协议设置或权限组与模板有细微差别（面板可能做了规范化），请在后台看一眼"
        fi
    else
        echo "  ${R}[失败] 无法重新读取节点列表${N}"; bad=1
    fi
    (( bad )) && { err "自查未全部通过，请到后台核对；没有执行安装"; return 1; }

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
        confirm "检查全部通过，是否现在在这台服务器上执行安装命令？" || { echo "已跳过安装，需要时可手动执行上面的命令"; return 0; }
    fi

    # 7. 执行安装并验证
    [[ $EUID -eq 0 ]] && cmd=${cmd//sudo /}
    bash -c "$cmd"
    rc=$?
    if (( rc != 0 )); then
        err "安装命令执行失败（退出码 $rc），节点和服务器已建好，可重试上面的命令"; return 1
    fi
    echo "  [通过] 安装命令执行完成"
    systemctl list-units --all --type=service --no-legend 2>/dev/null | grep -i xboard-node | sed 's/^/  [服务] /' | head -n 3
    if xb_wait_machine "$api2" "$mid"; then
        echo "  [通过] 面板已收到这台服务器的连接"
        echo "${G}全部完成: 服务器 ID $mid，节点 ID $newid${N}"
    else
        echo "  [提示] ${XB_WAIT_SECS} 秒内面板还没有收到这台服务器的连接，可能仍在启动，请稍后到后台「服务器」页面查看状态"
        echo "${G}安装已执行: 服务器 ID $mid，节点 ID $newid${N}"
    fi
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
    echo "4. 测试服务器IP连通性"
    echo "5. 删除域名并新增域名"
    echo "6. 修改出口IP"
    echo "7. Xboard 添加服务器和节点"
    echo "8. Xboard 一键添加服务器和节点（复制节点 $XB_TEMPLATE_ID）"
    echo "0. 退出"
    read -rp "请选择 [0-8]: " choice || exit 0
    echo
    case $choice in
        1) enable_bbr ;;
        2) add_record ;;
        3) change_record ;;
        4) test_ips ;;
        5) replace_domain ;;
        6) change_outbound ;;
        7) add_xboard_node ;;
        8) add_xboard_quick ;;
        0) exit 0 ;;
        *) echo "输入无效，请重新选择"; continue ;;
    esac
    echo
    read -rp "按回车返回菜单..." _ || exit 0
done
