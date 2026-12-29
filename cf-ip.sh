#!/usr/bin/env bash
# 服务器工具: Cloudflare 域名解析 / 测试 IP 连通性 / 出口 IP / 快速中转配置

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
        echo "提示: 已有 $type 记录，继续新增会让域名同时解析到多个 IP。如需替换请用菜单 2"
        confirm "是否继续新增？" || return 0
    fi
    create_record && after_dns "$domain" "$new_ip"
}

# ---------- 3. 更改解析 ----------
# 菜单 2 选 2（修改其他域名）改完解析后的步骤。参数: 域名 IP
after_other() {
    local d=$1 ip=$2 sd ans def
    echo
    if sd=$(saved_domain 2>/dev/null) && [[ $sd != "$d" ]]; then
        def=n; read -rp "是否把 ${d} 记录为当前域名？（现在记录的是 ${sd}）[y/N]: " ans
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
    confirm "请确认: ${d} 就是这台服务器本身吗？确认后继续设置出口 IP" || { echo "已结束，没有继续后面的步骤"; return 0; }
    if in_list "$ip" "${IPS[@]}"; then
        set_outbound_ip "$ip"
    else
        echo "新 IP $ip 不是本机网卡上的 IP，已跳过出口 IP 设置"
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
            # 不变更解析: 仍可把出口 IP 设为当前解析的本机 IP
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

SRC_CONF=${SRC_CONF:-/etc/set-src-ip.conf}
SRC_SCRIPT=${SRC_SCRIPT:-/usr/local/sbin/set-src-ip.sh}
SRC_UNIT=${SRC_UNIT:-/etc/systemd/system/set-src-ip.service}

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
# 第二个参数为 noask 时不再确认（菜单 5 用户已明确选择）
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

# 主域名: 域名有 2 个以上的点就取上一级（test.911panda.top -> 911panda.top），否则就是它自己
cert_base() {
    local d=$1 dots
    dots=${d//[^.]/}
    if (( ${#dots} >= 2 )); then echo "${d#*.}"; else echo "$d"; fi
}

# ---------- 6. 修改出口 IP ----------
change_outbound() {
    local new_ip type
    echo "当前出口 IP: $(current_src || true)"
    choose_ip || return 0
    set_outbound_ip "$new_ip" noask
}

# 域名操作成功后的后续步骤: 记录域名 -> 出口 IP。参数: 域名 新IP
after_dns() {
    local d=$1 ip=$2
    echo
    save_domain "$d"
    set_outbound_ip "$ip"
}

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

# 登录 Xboard 后台：优先用已保存的账号（菜单 6 里记录），没有才询问
xb_login() {
    [[ -n $XB_AUTH ]] && return 0
    local s
    if s=$(kv_get "$CRED_FILE" XB_LOGIN); then
        echo "使用已保存的 Xboard 后台账号登录..."
        xb_login_str "$s" && return 0
        [[ -t 0 ]] || { err "已保存的后台账号登录失败（改过密码？请删除 $CRED_FILE 里的 XB_LOGIN 行，到菜单 6 的 4 重新设置）"; return 1; }
        echo "已保存的后台账号登录失败，请重新输入"
    fi
    echo
    echo "请输入 后台地址!邮箱!密码 （用 ! 分隔，例如 https://panel.example.com/abcd1234!admin@example.com!密码）"
    read -rsp "输入（不会显示）: " s
    echo
    xb_login_str "$s"
}

AUTO_MIN_OK=${AUTO_MIN_OK:-1}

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

# 把 getNodes 里的一条节点整理成 save 接口要的内容。参数: 节点JSON 域名 [true=同时设为启用]
xb_payload() {
    jq -c --arg host "$2" --arg on "${3:-}" '
        (if $on == "true" then .show = true | (if (.enabled // null) != null then .enabled = true else . end) else . end)
        | {id, type, name, show, group_ids, route_ids, parent_id, machine_id, enabled, host:$host, port,
           server_port, tags, excludes, ips, rate, rate_time_enable, rate_time_ranges,
           custom_outbounds, custom_routes, cert_config, protocol_settings, transfer_enable}
        | with_entries(select(.value != null))' <<<"$1"
}

cleanup_old_domain() {
    local od cur
    od=$(kv_get "$DOMAIN_CONF" OLD_DOMAIN) || return 0
    cur=$(saved_domain)
    if [[ $od == "$cur" ]]; then kv_del "$DOMAIN_CONF" OLD_DOMAIN; return 0; fi
    echo "发现上次没删除的旧域名 $od，现在补删..."
    if delete_domain_records "$od"; then
        kv_del "$DOMAIN_CONF" OLD_DOMAIN
    else
        echo "${R}[提示] 旧域名 $od 这次没删成，下次运行会再试${N}"
    fi
    return 0
}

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

# 2. 核对节点 ID: 逐行列出使用当前域名的节点（ID-名称-端口），再对比记录
relay_check() {
    local d ids=() live=() miss=() gone=() x tpl line row id name port sp shown host tips=()
    d=$(saved_domain) || { err "还没有记录当前域名，请先用 3 设置"; return 1; }
    mapfile -t ids < <(relay_ids)
    tpl=$(kv_get "$DOMAIN_CONF" RELAY_TEMPLATE_ID) || tpl=""
    xb_login || return 1
    xb_call GET "/api/v2/$XB_PATH/server/manage/getNodes" || return 1
    # 每行: ID<TAB>名称<TAB>端口<TAB>服务端口提示<TAB>域名<TAB>显示(1/0)
    local rows
    rows=$(jq -r '.data[]? | [.id, .name, (.port|tostring), (if ((.server_port // .port) != .port) then "服务端口\(.server_port)" else "-" end), (.host // ""),
        (if (def b: if type=="boolean" then . elif type=="number" then (. != 0) else (. == "1" or . == "true") end; (.show | b)) then 1 else 0 end)] | @tsv' <<<"$XB_RES" | sort -t$'\t' -k3,3n -k1,1n)
    echo "当前域名: ${G}${d}${N}"
    while IFS=$'\t' read -r id name port sp host shown; do
        [[ -n $id && ${host,,} == "$d" ]] && live+=("$id")
    done <<<"$rows"
    echo
    echo "使用该域名的节点（${#live[@]} 个）:"
    (( ${#live[@]} )) || echo "（没有）"
    while IFS=$'\t' read -r id name port sp host shown; do
        [[ -n $id && ${host,,} == "$d" ]] || continue
        tips=()
        if ! in_list "$id" "${ids[@]}"; then tips+=("${R}没记录${N}")
        elif [[ $id == "$tpl" ]]; then tips+=("模板")
        fi
        if [[ $shown != 1 && $id != "$tpl" ]] && in_list "$id" "${ids[@]}"; then tips+=("${R}隐藏${N}"); fi
        line="$id-$port-$name"
        if (( ${#tips[@]} )); then
            line+="(${tips[0]}"
            for x in "${tips[@]:1}"; do line+="，$x"; done
            line+=")"
        fi
        echo "$line"
    done <<<"$rows"
    for x in "${live[@]}"; do in_list "$x" "${ids[@]}" || miss+=("$x"); done
    for x in "${ids[@]}"; do in_list "$x" "${live[@]}" || gone+=("$x"); done
    if (( ${#gone[@]} )); then
        echo
        echo "已记录、但域名不是当前域名:"
        for x in "${gone[@]}"; do
            row=$(while IFS=$'\t' read -r id name port sp host shown; do [[ $id == "$x" ]] && { echo "$id-$port-$name"; break; }; done <<<"$rows")
            echo "${R}${row:-$x（后台找不到这个节点）}${N}"
        done
    fi
    echo
    echo "已记录 ${#ids[@]} 个，后台使用该域名 ${#live[@]} 个"
    if (( ${#miss[@]} == 0 && ${#gone[@]} == 0 )); then
        echo "${G}一致${N}"
    else
        echo "${R}不一致${N}"
    fi
    if (( ${#miss[@]} )); then
        echo
        if confirm "是否把「没记录」的 ${#miss[@]} 个节点（${miss[*]}）加进记录？"; then
            relay_ids_save "${ids[@]}" "${miss[@]}" && echo "已记录: $(relay_ids | paste -sd, -)"
        fi
    fi
    if (( ${#gone[@]} )); then
        echo "（域名不对的节点没有自动删除；记错了用 5 修改或删除，域名没同步的用 7 同步。）"
    fi
}

# 3. 当前域名
relay_domain_menu() {
    local d new c
    if d=$(saved_domain); then
        echo "当前记录的域名: ${G}${d}${N}"
    else
        d=""; echo "还没有记录域名"
    fi
    echo "（和菜单 1 ~ 4 是同一个记录；这里只改本地记录，不动 Cloudflare 解析）"
    echo "1. 新增 / 修改"
    echo "2. 删除记录"
    echo "0. 返回"
    read -rp "请选择 [0-2]: " c
    case $c in
        1)
            read -rp "输入域名（完整域名，回车 = 取消）: " new
            new=$(printf '%s' "$new" | tr -d '[:space:]' | tr 'A-Z' 'a-z')
            [[ -n $new ]] || { echo "未修改"; return 0; }
            [[ $new =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || { err "域名格式不对"; return 1; }
            [[ $new == "$d" ]] && { echo "和现在记录的一样，未修改"; return 0; }
            if [[ -n $d ]]; then
                confirm "确认把记录的域名由 $d 改为 $new ？" || { echo "已取消"; return 0; }
            fi
            save_domain "$new" ;;
        2)
            [[ -n $d ]] || { echo "没有记录可删"; return 0; }
            confirm "确认删除记录的域名 $d ？（只删本地记录，Cloudflare 上的解析不动）" || { echo "已取消"; return 0; }
            kv_del "$DOMAIN_CONF" DOMAIN
            if saved_domain >/dev/null; then err "删除失败，请检查 $DOMAIN_CONF"; return 1; fi
            echo "已删除记录的域名" ;;
        *) return 0 ;;
    esac
}

# 4. 后台地址账户密码
relay_login_menu() {
    local s c cur url mail
    if cur=$(kv_get "$CRED_FILE" XB_LOGIN); then
        url=${cur%%!*}; mail=${cur#*!}; mail=${mail%%!*}
        [[ $url =~ ^(https?://[^/]+) ]] && url=${BASH_REMATCH[1]}
        echo "已记录: 面板 ${url}/****   账号 $mail   "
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
            confirm "确认删除后台账号记录？" || { echo "已取消"; return 0; }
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
    local OKC=() bestn=-1 pick=-1 def4 old_ip="" new_ip old d p nd="" body chk ids=()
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
    echo "将要执行:"
    echo "  1. 马上删除 Cloudflare 上 $d 的全部解析"
    echo "  2. 在 $(cert_base "$d") 下生成随机子域名，A 记录指向 ${G}${new_ip}${N}（${bestn}/${total} 通）"
    echo "  3. 到后台把 ${#ids[@]} 个节点（${ids[*]}）的域名改成新域名（只改域名，不改显示状态）"
    echo "  4. 本机 systemctl restart xboard-node，并查看 443 端口"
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
    else
        echo "${R}[提示] 旧域名 $old 这次没有删成，下次进入快速中转配置会自动再删。${N}"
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
        echo "3. 当前域名: 新增 / 修改 / 删除记录"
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

# ---------- 主菜单 ----------
while true; do
    load_ips
    echo
    show_ips
    echo
    echo "1. 新增域名解析"
    echo "2. 更改域名解析"
    echo "3. 测试服务器IP连通性"
    echo "4. 删除域名并新增域名"
    echo "5. 修改出口IP"
    echo "6. 快速中转配置（中转节点批量换域名；记录域名 / 后台账号 / 节点 ID / 模板节点）"
    echo "0. 退出"
    read -rp "请选择 [0-6]: " choice || exit 0
    echo
    case $choice in
        1) add_record ;;
        2) change_record ;;
        3) test_ips ;;
        4) replace_domain ;;
        5) change_outbound ;;
        6) relay_menu ;;
        0) exit 0 ;;
        *) echo "输入无效，请重新选择"; continue ;;
    esac
    echo
    read -rp "按回车返回菜单..." _ || exit 0
done
