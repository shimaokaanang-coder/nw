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
    confirm "确认新增 $domain -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg t "$type" --arg n "$domain" --arg c "$new_ip" --argjson p "$proxied" \
        '{type:$t, name:$n, content:$c, ttl:1, proxied:$p}')
    api POST "/zones/$zone_id/dns_records" "$body" || return 1
    echo "新增成功: $domain -> ${G}${new_ip}${N} （代理: $proxied）"
    post_setup "$domain" "$new_ip" "$type"
}

# ---------- 出口 IP ----------
# 参数: IPv4。写入 /usr/local/sbin/set-src-ip.sh 和 systemd 服务，开机自动生效
set_src_ip() {
    local ip=$1 script=/usr/local/sbin/set-src-ip.sh svc=/etc/systemd/system/set-src-ip.service
    [[ $EUID -eq 0 ]] || { err "设置出口 IP 需要 root 权限"; return 1; }
    command -v systemctl >/dev/null || { err "未找到 systemctl，无法设置开机自动生效"; return 1; }
    command -v curl >/dev/null || { err "请先安装 curl"; return 1; }

    cat > "$script" <<'EOF'
#!/bin/bash
IP=__SRC_IP__
ip -4 addr show | grep -qw "inet $IP" || { echo "本机没有 $IP"; exit 1; }
R=$(ip -4 route show default | head -n1 | sed -E 's/ src [0-9.]+//')
[ -n "$R" ] || { echo "找不到默认路由"; exit 1; }
ip route replace $R src $IP || exit 1
if curl -4 -fs -m 10 https://api.ipify.org | grep -qx "$IP"; then
  echo "出站IP已改为 $IP"
else
  ip route replace $R
  echo "$IP 不通，已撤销指定"; exit 1
fi
EOF
    sed -i "s/__SRC_IP__/$ip/" "$script"
    chmod +x "$script"

    cat > "$svc" <<'EOF'
[Unit]
Description=Set outbound IPv4
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/set-src-ip.sh
RemainAfterExit=yes
Restart=on-failure
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable set-src-ip >/dev/null 2>&1
    if ! systemctl restart set-src-ip; then
        systemctl disable --now set-src-ip >/dev/null 2>&1   # 失败时不要一直重试
        systemctl status set-src-ip --no-pager
        err "出口 IP 设置失败（已撤销，未启用开机自启）。请确认 $ip 已绑定在网卡上且能访问外网"
        return 1
    fi
    systemctl status set-src-ip --no-pager
    echo "当前出口 IP: $(curl -4 -s -m 10 https://api.ipify.org)"
}

# ---------- SSL 证书 ----------
CERT_DIR=/root/ygkkkca

# 复核证书：文件存在、域名匹配、私钥匹配、有效期、自动续签
verify_cert() {
    local d=$1 crt=$CERT_DIR/cert.crt key=$CERT_DIR/private.key bad=0 conf
    echo "正在复核证书..."
    if [[ -s $crt && -s $key ]]; then
        echo "  [通过] $crt 和 $key 已生成"
    else
        echo "  ${R}[失败] 证书文件缺失或为空${N}"; return 1
    fi
    if command -v openssl >/dev/null; then
        if openssl x509 -in "$crt" -noout -checkhost "$d" 2>/dev/null | grep -q 'does match'; then
            echo "  [通过] 证书域名匹配 $d"
        else
            echo "  ${R}[失败] 证书域名与 $d 不匹配${N}"; bad=1
        fi
        if [[ $(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null) == "$(openssl pkey -in "$key" -pubout 2>/dev/null)" ]]; then
            echo "  [通过] 私钥与证书匹配"
        else
            echo "  ${R}[失败] 私钥与证书不匹配${N}"; bad=1
        fi
        if openssl x509 -in "$crt" -noout -checkend 0 >/dev/null; then
            echo "  [通过] $(openssl x509 -in "$crt" -noout -enddate)"
        else
            echo "  ${R}[失败] 证书已过期${N}"; bad=1
        fi
    else
        echo "  未安装 openssl，跳过域名/私钥/有效期检查"
    fi
    conf=$HOME/.acme.sh/${d}_ecc/${d}.conf
    if grep -q "$crt" "$conf" 2>/dev/null; then
        echo "  [通过] acme.sh 续签后会自动覆盖到 $CERT_DIR"
    else
        echo "  ${R}[失败] acme.sh 未记录安装路径，续签后不会更新 $CERT_DIR${N}"; bad=1
    fi
    if crontab -l 2>/dev/null | grep -q 'acme\.sh.*--cron'; then
        echo "  [通过] 已有自动续签定时任务"
    else
        echo "  ${R}[失败] 没有找到 acme.sh 的定时续签任务${N}"; bad=1
    fi
    (( !bad ))
}

# 参数: 域名。使用 Cloudflare DNS 验证（不占用 80 端口，开了小黄云也可用）
issue_cert() {
    local d=$1 acme rc
    export HOME=/root
    acme=$HOME/.acme.sh/acme.sh
    [[ $EUID -eq 0 ]] || { err "申请证书需要 root 权限"; return 1; }
    need_tools || return 1
    login || return 1

    # 定时任务依赖 crontab
    if ! command -v crontab >/dev/null; then
        echo "正在安装 cron ..."
        if command -v apt-get >/dev/null; then apt-get update -qq; apt-get install -y -qq cron
        elif command -v dnf >/dev/null; then dnf install -y -q cronie
        elif command -v yum >/dev/null; then yum install -y -q cronie
        fi
        systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1
        command -v crontab >/dev/null || { err "未找到 crontab，无法设置自动续签，请先安装 cron"; return 1; }
    fi

    if [[ ! -x $acme ]]; then
        echo "正在安装 acme.sh ..."
        curl -fsSL --max-time 60 https://get.acme.sh | sh -s email="$EMAIL" >/dev/null 2>&1
        [[ -x $acme ]] || { err "acme.sh 安装失败，请检查网络（需能访问 get.acme.sh）"; return 1; }
    fi
    "$acme" --upgrade --auto-upgrade >/dev/null 2>&1
    "$acme" --install-cronjob >/dev/null 2>&1

    echo "正在为 ${G}${d}${N} 申请证书（Let's Encrypt，ECC，DNS 验证，约需 1-2 分钟）..."
    CF_Email=$EMAIL CF_Key=$KEY "$acme" --issue --dns dns_cf -d "$d" -k ec-256 --server letsencrypt
    rc=$?
    if (( rc == 2 )); then
        echo "该域名已有未到期的证书，直接使用现有证书"   # acme.sh 返回 2 = 跳过，不重复申请
    elif (( rc != 0 )); then
        err "证书申请失败（上面是 acme.sh 的输出）"; return 1
    fi

    # 其他域名之前如果也指向这个目录，去掉它们的安装路径，避免它们续签时把本域名的证书覆盖掉
    local f
    for f in "$HOME"/.acme.sh/*/*.conf; do
        [[ -f $f && $f != */"${d}_ecc"/* && $f != */"$d"/* ]] || continue
        if grep -q "$CERT_DIR/" "$f"; then
            sed -i '/^Le_Real\(Cert\|Key\|CACert\|FullChain\)Path=/d;/^Le_ReloadCmd=/d' "$f"
            echo "已取消旧域名 $(basename "$f" .conf) 对 $CERT_DIR 的自动覆盖"
        fi
    done

    mkdir -p "$CERT_DIR"
    "$acme" --install-cert -d "$d" --ecc \
        --key-file "$CERT_DIR/private.key" \
        --fullchain-file "$CERT_DIR/cert.crt" \
        --reloadcmd "chmod 600 $CERT_DIR/private.key" || { err "证书安装到 $CERT_DIR 失败"; return 1; }
    chmod 600 "$CERT_DIR/private.key"

    verify_cert "$d" || { err "证书复核未全部通过，请检查上面的输出"; return 1; }
    echo "${G}证书已保存并开启自动续签（每天检查，到期前自动更新）${N}"
    echo "  私钥: $CERT_DIR/private.key"
    echo "  证书: $CERT_DIR/cert.crt"
    echo "提示: acme.sh 为了自动续签，会把 Cloudflare 凭据保存在 ~/.acme.sh/account.conf（仅 root 可读）。"
    echo "提示: 续签后如需重启 nginx/xray 等服务，请自行在 --reloadcmd 里追加。"
}

# 域名解析完成（或已是目标状态）后: 询问出口 IP -> 询问证书。参数: 域名 IP 记录类型
post_setup() {
    local d=$1 ip=$2 t=$3
    echo
    if [[ $t == A ]]; then
        confirm "是否将服务器出口 IP 设置为 $ip ？" && { set_src_ip "$ip"; }
    else
        echo "提示: 出口 IP 设置目前只支持 IPv4，所选为 IPv6，已跳过"
    fi
    echo
    confirm "是否为 $d 生成 SSL 证书并开启自动续签？（会覆盖 $CERT_DIR 里已有的证书）" && { issue_cert "$d"; }
    return 0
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
            echo "该解析已经存在，无需新增"
            post_setup "$domain" "$new_ip" "$type"; return 0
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
        create_record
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
    if [[ ${old_ip,,} == "${new_ip,,}" ]]; then
        echo "新旧 IP 相同，无需修改"
        post_setup "$domain" "$new_ip" "$type"; return 0
    fi
    confirm "确认修改 $domain: $old_ip -> $new_ip ？" || { echo "已取消"; return 0; }
    body=$(jq -n --arg c "$new_ip" '{content:$c}')
    api PATCH "/zones/$zone_id/dns_records/$record_id" "$body" || return 1
    echo "修改成功: $domain -> ${G}${new_ip}${N} （代理状态不变: $proxied）"
    post_setup "$domain" "$new_ip" "$type"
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
        echo "没有可删除的记录，且 $new_domain 已解析到 $new_ip，无需操作"
        post_setup "$new_domain" "$new_ip" "$type"; return 0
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
    post_setup "$new_domain" "$new_ip" "$type"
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
    echo "0. 退出"
    read -rp "请选择 [0-5]: " choice || exit 0
    echo
    case $choice in
        1) enable_bbr ;;
        2) add_record ;;
        3) change_record ;;
        4) test_ips ;;
        5) replace_domain ;;
        0) exit 0 ;;
        *) echo "输入无效，请重新选择"; continue ;;
    esac
    echo
    read -rp "按回车返回菜单..." _ || exit 0
done
