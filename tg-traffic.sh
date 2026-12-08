#!/bin/bash
# tg-traffic.sh —— 服务器流量统计 + Telegram 推送 + 超额断网（仅保留 SSH）
# 适用：Debian 12 / 13
set -u
export LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

#---------------- 默认值（实际配置在安装时输入，保存到配置文件）----------------
CONF="${TG_CONF:-/etc/tg-traffic.conf}"
SERVER_NAME="$(hostname)"; BOT_TOKEN=""; CHAT_ID=""
QUOTA="3T"; WARN_LIMIT="2.7T"; LOCK_LIMIT="2.9T"
RESET_ENABLE="yes"; RESET_DAY="1"; RESET_TZ="UTC"
SSH_PORT="22"; IFACE="auto"
CONF_KEYS="SERVER_NAME BOT_TOKEN CHAT_ID QUOTA WARN_LIMIT LOCK_LIMIT RESET_ENABLE RESET_DAY RESET_TZ SSH_PORT IFACE"

SELF="/usr/local/sbin/tg-traffic.sh"
DIR="${TG_STATE_DIR:-/var/lib/tg-traffic}"
STATE="$DIR/state"
LOG="$DIR/tg.log"
SYS_NET="${TG_SYS_NET:-/sys/class/net}"
BOOT_FILE="${TG_BOOT_FILE:-/proc/sys/kernel/random/boot_id}"
UNIT="/etc/systemd/system/tg-traffic.service"
KEYS="CY_UP CY_DOWN CY_EXTRA ALL_UP ALL_DOWN ALL_EXTRA LAST_RX LAST_TX BOOT_ID NIC PERIOD RESET_SIG WARNED LOCKED LAST_PUSH"

log() {
    local line
    line="$(date '+%F %T %Z') $*"
    echo "$line" >&2
    echo "$line" >> "$LOG" 2>/dev/null || true
}

die() { echo "错误：$*" >&2; exit 1; }

need_root() { [ "$EUID" -eq 0 ] || die "请使用 root 执行"; }

#---------------- 单位换算 ----------------
to_bytes() {
    local v="${1^^}"
    v="${v%B}"
    [[ "$v" =~ ^([0-9]+(\.[0-9]+)?)([GT])$ ]] || { [ "$v" = "0" ] && { echo 0; return 0; }; return 1; }
    awk -v n="${BASH_REMATCH[1]}" -v u="${BASH_REMATCH[3]}" \
        'BEGIN { m = (u=="T") ? 1024^4 : 1024^3; printf "%.0f\n", n*m }'
}

human() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1024^4) printf "%.3f TB", b/1024^4
        else printf "%.2f GB", b/1024^3 }'
}

check_config() {
    QUOTA_B=$(to_bytes "$QUOTA") || die "QUOTA 格式错误（示例 3T、500G）"
    WARN_B=$(to_bytes "$WARN_LIMIT") || die "WARN_LIMIT 格式错误"
    LOCK_B=$(to_bytes "$LOCK_LIMIT") || die "LOCK_LIMIT 格式错误"
    [ "$LOCK_B" -gt 0 ] || die "LOCK_LIMIT 必须大于 0"
    [ "$WARN_B" -le "$LOCK_B" ] || die "预警值不能大于断网值"
    [ "$LOCK_B" -le "$QUOTA_B" ] || die "断网值不能大于流量总额"
    [[ "$RESET_ENABLE" =~ ^(yes|no)$ ]] || die "RESET_ENABLE 只能是 yes 或 no"
    [[ "$RESET_DAY" =~ ^([1-9]|[12][0-9]|3[01])$ ]] || die "RESET_DAY 应为 1-31（不要补 0）"
    [ "$RESET_TZ" = "UTC" ] || [ -f "/usr/share/zoneinfo/$RESET_TZ" ] || die "时区不存在：$RESET_TZ"
    [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ] || die "SSH_PORT 错误"
}

#---------------- 配置文件 ----------------
load_config() {
    local k v
    [ -f "$CONF" ] || die "未找到配置文件，请先执行 install"
    while IFS='=' read -r k v; do
        [[ " $CONF_KEYS " == *" $k "* ]] && printf -v "$k" '%s' "$v"
    done < "$CONF"
    check_config
}

save_config() {
    local k tmp="$CONF.tmp"
    ( umask 077; for k in $CONF_KEYS; do printf '%s=%s\n' "$k" "${!k}"; done > "$tmp" ) &&
        mv -f "$tmp" "$CONF"
}

v_name()  { [ -n "$1" ]; }
v_token() { [[ "$1" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; }
v_chat()  { [[ "$1" =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]]; }
v_quota() { local v="$1" n; [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] && v="${v}T"; n=$(to_bytes "$v") && [ "$n" -gt 0 ]; }
v_warn()  { local n; n=$(to_bytes "$1") && [ "$n" -le "$(to_bytes "$QUOTA")" ]; }
v_lock()  { local n; n=$(to_bytes "$1") && [ "$n" -gt 0 ] &&
            [ "$n" -ge "$(to_bytes "$WARN_LIMIT")" ] && [ "$n" -le "$(to_bytes "$QUOTA")" ]; }
v_yesno() { [[ "$1" =~ ^(yes|no)$ ]]; }
v_day()   { [[ "$1" =~ ^([1-9]|[12][0-9]|3[01])$ ]]; }
v_tz()    { [ "$1" = "UTC" ] || [ -f "/usr/share/zoneinfo/$1" ]; }
v_port()  { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }
v_nic()   { [ "$1" = "auto" ] || [ -d "$SYS_NET/$1" ]; }

ask() {     # $1=变量名  $2=提示  $3=校验函数
    local input shown="${!1}"
    [ "$1" = "BOT_TOKEN" ] && [ -n "$shown" ] && shown="已设置"
    while true; do
        if [ "$1" = "BOT_TOKEN" ]; then
            read -r -s -p "$2 [$shown]（输入不显示）：" input || die "输入中断"; echo
        else
            read -r -p "$2 [$shown]：" input || die "输入中断"
        fi
        [ -n "$input" ] || input="${!1}"
        if "$3" "$input"; then printf -v "$1" '%s' "$input"; return; fi
        echo "输入无效，请重新输入"
    done
}

# 只问总额，预警值取 90%，断网值取 总额-0.1T（至少 90%）
calc_limits() {
    local q; q=$(to_bytes "$QUOTA")
    read -r WARN_LIMIT LOCK_LIMIT <<< "$(awk -v q="$q" 'BEGIN{
        g=1024^3; w=q*0.9; l=q-0.1*1024^4; if (l<q*0.9) l=q*0.9; if (w>l) w=l
        printf "%.2fG %.2fG", w/g, l/g }')"
}

wizard() {
    echo "请输入配置，直接回车使用 [ ] 中的值"
    ask SERVER_NAME  "服务器名称" v_name
    ask BOT_TOKEN    "TG Bot Token" v_token
    ask CHAT_ID      "TG Chat ID" v_chat
    ask QUOTA        "监控流量总额是多少 T（填 3 即 3T，也可填 500G）" v_quota
    [[ "$QUOTA" =~ ^[0-9]+(\.[0-9]+)?$ ]] && QUOTA="${QUOTA}T"
    calc_limits
    echo "→ 预警值 $(human "$(to_bytes "$WARN_LIMIT")")，断网值 $(human "$(to_bytes "$LOCK_LIMIT")")"
    ask RESET_ENABLE "是否按月重置 yes/no" v_yesno
    if [ "$RESET_ENABLE" = "yes" ]; then
        ask RESET_DAY "每月几号重置 1-31" v_day
        ask RESET_TZ  "重置时区（如 UTC、Asia/Singapore）" v_tz
    fi
}

#---------------- 状态文件 ----------------
save_state() {
    local k tmp="$STATE.tmp"
    : > "$tmp" || { log "无法写入状态文件"; return 1; }
    for k in $KEYS; do printf '%s=%s\n' "$k" "${!k}" >> "$tmp" || return 1; done
    chmod 600 "$tmp"
    sync "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$STATE"
}

load_state() {
    local k v
    [ -f "$STATE" ] || { log "状态文件不存在，请先执行 install"; return 1; }
    for k in $KEYS; do unset "$k"; done
    while IFS='=' read -r k v; do
        [[ " $KEYS " == *" $k "* ]] && printf -v "$k" '%s' "$v"
    done < "$STATE"
    for k in $KEYS; do
        [ -n "${!k+x}" ] || { log "状态文件损坏：缺少 $k"; return 1; }
    done
    for k in CY_UP CY_DOWN CY_EXTRA ALL_UP ALL_DOWN ALL_EXTRA LAST_RX LAST_TX WARNED LOCKED; do
        [[ "${!k}" =~ ^[0-9]+$ ]] || { log "状态文件损坏：$k"; return 1; }
    done
}

with_lock() {
    mkdir -p "$DIR" && chmod 700 "$DIR"
    ( flock -w 120 9 || { log "等待文件锁超时"; exit 1; }; "$@" ) 9>"$DIR/lock"
}

#---------------- 网卡计数 ----------------
detect_nic() {
    if [ "$IFACE" != "auto" ]; then echo "$IFACE"; return; fi
    local n
    n=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [ -n "$n" ] || n=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    echo "$n"
}

read_counters() {
    RX=$(cat "$SYS_NET/$1/statistics/rx_bytes" 2>/dev/null) || return 1
    TX=$(cat "$SYS_NET/$1/statistics/tx_bytes" 2>/dev/null) || return 1
    [[ "$RX" =~ ^[0-9]+$ && "$TX" =~ ^[0-9]+$ ]]
}

accumulate() {
    local boot nic drx dtx
    boot=$(cat "$BOOT_FILE")
    nic="$NIC"
    if [ "$IFACE" != "auto" ]; then nic="$IFACE"
    elif [ ! -d "$SYS_NET/$nic" ]; then nic=$(detect_nic); fi
    [ -n "$nic" ] && read_counters "$nic" || return 1

    if [ "$boot" != "$BOOT_ID" ]; then
        drx=$RX; dtx=$TX                       # 重启后：开机以来的流量全部计入
    elif [ "$nic" != "$NIC" ]; then
        drx=0; dtx=0; log "网卡由 $NIC 变为 $nic，从当前值开始计数"
    else
        if [ "$RX" -ge "$LAST_RX" ]; then drx=$((RX - LAST_RX)); else drx=$RX; fi
        if [ "$TX" -ge "$LAST_TX" ]; then dtx=$((TX - LAST_TX)); else dtx=$TX; fi
    fi

    CY_DOWN=$((CY_DOWN + drx)); ALL_DOWN=$((ALL_DOWN + drx))
    CY_UP=$((CY_UP + dtx));     ALL_UP=$((ALL_UP + dtx))
    LAST_RX=$RX; LAST_TX=$TX; BOOT_ID=$boot; NIC=$nic
}

#---------------- 周期重置 ----------------
current_period() {
    [ "$RESET_ENABLE" = "yes" ] || { echo "none"; return; }
    local y m d first last eff
    read -r y m d <<< "$(TZ="$RESET_TZ" date '+%Y %m %d')"
    first="$y-$m-01"
    last=$(date -u -d "$first +1 month -1 day" +%d)
    eff=$RESET_DAY; [ "$eff" -le "$((10#$last))" ] || eff=$((10#$last))
    if [ "$((10#$d))" -lt "$eff" ]; then
        first=$(date -u -d "$first -1 month" +%F)
        last=$(date -u -d "$first +1 month -1 day" +%d)
        eff=$RESET_DAY; [ "$eff" -le "$((10#$last))" ] || eff=$((10#$last))
    fi
    printf '%s-%02d\n' "${first%-*}" "$eff"
}

reset_sig() { echo "$RESET_ENABLE|$RESET_DAY|$RESET_TZ"; }

clear_cycle() { CY_UP=0; CY_DOWN=0; CY_EXTRA=0; WARNED=0; LOCKED=0; }

#---------------- 推送 ----------------
send_tg() {
    local resp
    # Token 经标准输入传给 curl，避免出现在进程列表里
    resp=$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$BOT_TOKEN" |
        curl -sS --connect-timeout 5 -m 15 -K - \
            --data-urlencode "chat_id=$CHAT_ID" \
            --data-urlencode "text=$1" 2>&1)
    [[ "$resp" == *'"ok":true'* ]] && return 0
    log "推送失败：${resp//"$BOT_TOKEN"/***}"
    return 1
}

cycle_total() { echo $((CY_UP + CY_DOWN + CY_EXTRA)); }

report() {
    local used all left pct status since
    used=$(cycle_total)
    all=$((ALL_UP + ALL_DOWN + ALL_EXTRA))
    left=$((LOCK_B - used)); [ "$left" -ge 0 ] || left=0
    pct=$(awk -v u="$used" -v q="$QUOTA_B" 'BEGIN{printf "%.1f", q ? u*100/q : 0}')
    status="✅ 正常"
    [ "$used" -ge "$WARN_B" ] && status="⚠️ 已达预警值"
    [ "$LOCKED" -eq 1 ] && status="⛔ 已断网（仅 SSH ${SSH_PORT}）"
    if [ "$PERIOD" = "none" ]; then since="不重置"; else since="$PERIOD 起，$RESET_TZ"; fi

    echo "$1"
    echo "服务器：$SERVER_NAME"
    echo "时间：$(date '+%F %T %Z')"
    echo
    echo "【本周期】$since"
    echo "↑ 上传：$(human "$CY_UP")"
    echo "↓ 下载：$(human "$CY_DOWN")"
    [ "$CY_EXTRA" -gt 0 ] && echo "＋ 手动录入：$(human "$CY_EXTRA")"
    echo "合计：$(human "$used") / $(human "$QUOTA_B")（${pct}%）"
    echo "距断网：$(human "$left")"
    echo
    echo "【历史累计】"
    echo "↑ 上传：$(human "$ALL_UP")"
    echo "↓ 下载：$(human "$ALL_DOWN")"
    [ "$ALL_EXTRA" -gt 0 ] && echo "＋ 手动录入：$(human "$ALL_EXTRA")"
    echo "合计：$(human "$all")"
    echo
    echo "状态：$status"
}

#---------------- 防火墙（独立 nftables 表）----------------
rules() {
    cat <<EOF
table inet tg_guard
delete table inet tg_guard
table inet tg_guard {
    chain input {
        type filter hook input priority -10; policy drop;
        iifname "lo" accept
        tcp dport $SSH_PORT accept
        # 以下仅用于维持网络本身：DHCP、IPv6 邻居发现、MTU、云元数据
        udp sport 67 udp dport 68 accept
        udp sport 547 udp dport 546 accept
        icmp type { destination-unreachable, time-exceeded, parameter-problem } accept
        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-query } accept
        ip saddr 169.254.169.254 tcp sport 80 accept
    }
    chain output {
        type filter hook output priority -10; policy drop;
        oifname "lo" accept
        tcp sport $SSH_PORT accept
        udp sport 68 udp dport 67 accept
        udp sport 546 udp dport 547 accept
        icmp type { destination-unreachable, time-exceeded, parameter-problem } accept
        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-report, mld2-listener-report } accept
        ip daddr 169.254.169.254 tcp dport 80 accept
    }
    chain forward {
        type filter hook forward priority -10; policy drop;
    }
}
EOF
}

apply_lock() {
    rules | nft -f - || { log "!!! 断网规则应用失败，下一分钟重试"; return 1; }
}

remove_lock() {
    nft list table inet tg_guard >/dev/null 2>&1 || return 0
    nft delete table inet tg_guard || { log "解除规则失败"; return 1; }
}

#---------------- 主逻辑 ----------------
tick() {
    load_state || return 1
    accumulate || log "暂时读不到网卡计数"

    # 1. 周期重置
    local period sig event="" hour minute i
    period=$(current_period); sig=$(reset_sig)
    if [ "$sig" != "$RESET_SIG" ]; then
        PERIOD=$period; RESET_SIG=$sig         # 仅修改了重置设置：不清零
    elif [ "$period" != "none" ] && [[ "$period" > "$PERIOD" ]]; then
        # 本次采样的少量流量归入旧周期
        clear_cycle; PERIOD=$period; event="reset"
    fi

    # 2. 达到断网值：先发最后一条消息，再断网
    if [ "$LOCKED" -eq 0 ] && [ "$(cycle_total)" -ge "$LOCK_B" ]; then
        LOCKED=1; save_state || true
        log "达到断网值，启用保护"
        for i in 1 2 3; do
            send_tg "$(report "⛔ 流量达到 $(human "$LOCK_B")，即将断网。此后停止推送。")" && break
            sleep 3
        done
        apply_lock
        save_state
        return
    fi

    # 3. 已断网：保证规则存在，不再推送
    if [ "$LOCKED" -eq 1 ]; then
        apply_lock
        save_state
        return
    fi

    remove_lock
    save_state || return 1
    [ "$event" = "reset" ] && log "新周期开始，已重置：$PERIOD"

    # 4. 预警（发送成功才记为已发）
    hour=$(date +%Y%m%d%H); minute=$(date +%M)
    if [ "$WARNED" -eq 0 ] && [ "$(cycle_total)" -ge "$WARN_B" ]; then
        send_tg "$(report "⚠️ 流量预警：已达到 $(human "$WARN_B")")" && WARNED=1
    fi

    # 5. 整点推送（仅在 00-04 分发送，失败则下一分钟重试）
    if [ "$event" = "reset" ]; then
        send_tg "$(report "🔄 新周期开始，流量已重置")" && LAST_PUSH=$hour
    elif [ "$hour" != "$LAST_PUSH" ] && [ "$((10#$minute))" -lt 5 ]; then
        send_tg "$(report "📊 整点流量报告")" && LAST_PUSH=$hour
    fi
    save_state
}

count_only() { load_state && accumulate && save_state; }

boot_apply() { load_state && [ "$LOCKED" -eq 1 ] && apply_lock; return 0; }

run_loop() {
    while true; do
        with_lock tick
        sleep $((60 - 10#$(date +%S)))
    done
}

#---------------- 管理命令 ----------------
ask_size() {    # 结果写入 ANSWER（字节），直接回车则为空
    local s
    while true; do
        read -r -p "$1" s || die "输入中断"
        [ -z "$s" ] && { ANSWER=""; return; }
        ANSWER=$(to_bytes "$s") && return
        echo "格式错误，请输入如 500G、1.2T 或 0"
    done
}

confirm() {
    local a
    read -r -p "$1 输入 yes 继续：" a
    [ "$a" = "yes" ]
}

init_state() {  # $1=本周期已用  $2=历史累计（字节，可为空）
    local nic
    nic=$(detect_nic)
    [ -n "$nic" ] && read_counters "$nic" || die "无法读取网卡计数，请手动设置 IFACE"
    CY_UP=0; CY_DOWN=0; CY_EXTRA=0; ALL_UP=0; ALL_DOWN=0; ALL_EXTRA=0
    if [ -n "$1" ]; then CY_EXTRA=$1; else CY_UP=$TX; CY_DOWN=$RX; fi
    if [ -n "$2" ]; then ALL_EXTRA=$2
    elif [ -n "$1" ]; then ALL_EXTRA=$1
    else ALL_UP=$TX; ALL_DOWN=$RX; fi
    if [ $((ALL_UP + ALL_DOWN + ALL_EXTRA)) -lt "$(cycle_total)" ]; then
        echo "历史累计小于本周期用量，已按本周期用量处理"
        ALL_UP=$CY_UP; ALL_DOWN=$CY_DOWN; ALL_EXTRA=$CY_EXTRA
    fi
    LAST_RX=$RX; LAST_TX=$TX; BOOT_ID=$(cat "$BOOT_FILE"); NIC=$nic
    PERIOD=$(current_period); RESET_SIG=$(reset_sig)
    WARNED=0; LOCKED=0; LAST_PUSH=$(date +%Y%m%d%H)
}

do_install() {  # $1=config 时直接进入配置
    need_root
    if systemctl is-enabled --quiet traffic-guard 2>/dev/null || systemctl is-active --quiet traffic-guard 2>/dev/null; then
        die "检测到旧版 traffic-guard。请先执行：systemctl disable --now traffic-guard；若旧版已断网，再手动解除其 iptables 规则"
    fi

    local pkgs=""
    command -v nft >/dev/null || pkgs="$pkgs nftables"
    command -v curl >/dev/null || pkgs="$pkgs curl ca-certificates"
    command -v ip >/dev/null || pkgs="$pkgs iproute2"
    if [ -n "$pkgs" ]; then
        apt-get update && apt-get install -y $pkgs || die "依赖安装失败"
    fi
    local edit="y"
    if [ -f "$CONF" ]; then
        load_config
        if [ "${1:-}" != "config" ]; then
            read -r -p "已有配置文件，是否修改？(y/N)：" edit || die "输入中断"
        fi
    fi
    if [[ "$edit" =~ ^[Yy]$ ]]; then
        wizard
        save_config || die "保存配置失败"
        echo "配置已保存：$CONF"
    fi
    check_config
    rules | nft -c -f - || die "nftables 规则检查未通过"

    if command -v ss >/dev/null && ! ss -H -ltn "sport = :$SSH_PORT" | grep -q .; then
        die "端口 $SSH_PORT 没有监听，为避免断网后失联，已停止安装"
    fi

    mkdir -p "$DIR" && chmod 700 "$DIR"
    if [ "$(readlink -f "$0")" != "$SELF" ]; then cp "$0" "$SELF" || die "复制脚本失败"; fi
    chmod 700 "$SELF"

    if [ -f "$STATE" ]; then
        echo "保留已有流量记录"
    else
        echo "已用流量：直接读取网卡上传+下载合计，并从现在起持续累计"
        init_state "" ""
        if [ "$(cycle_total)" -ge "$LOCK_B" ]; then
            confirm "已用流量达到断网值，安装后会立即断网。" || die "已取消"
        fi
        with_lock save_state || die "保存状态失败"
    fi

    load_state || die "状态文件异常"
    if [ "$LOCKED" -eq 0 ] && [ "$(cycle_total)" -ge "$LOCK_B" ]; then
        echo "注意：本周期用量已达到断网值，服务启动后会断网"
        confirm "是否继续？" || die "已取消（配置已保存，请重新执行 config 修改）"
    fi
    if ! send_tg "$(report "✅ 流量监控安装测试")"; then
        confirm "推送测试失败。" || die "已取消"
    fi

    cat > "$UNIT" <<EOF
[Unit]
Description=Traffic monitor with Telegram report
DefaultDependencies=no
After=local-fs.target
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=simple
ExecStartPre=$SELF boot
ExecStart=$SELF run
ExecStop=$SELF count
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable tg-traffic.service && systemctl restart tg-traffic.service || die "服务启动失败"
    echo "安装完成。查看状态：tg-traffic.sh status"
}

show_status() { load_state || return 1; accumulate || true; report "📊 当前流量"; }

set_used() {    # $1=cycle|total  $2=数值  [$3=下载]
    load_state || return 1
    accumulate || true
    if [ "$1" = "cycle" ]; then
        if [ -n "$3" ]; then CY_UP=$2; CY_DOWN=$3; CY_EXTRA=0; else CY_UP=0; CY_DOWN=0; CY_EXTRA=$2; fi
        WARNED=0
    else
        if [ -n "$3" ]; then ALL_UP=$2; ALL_DOWN=$3; ALL_EXTRA=0; else ALL_UP=0; ALL_DOWN=0; ALL_EXTRA=$2; fi
    fi
    save_state && echo "已更新"
}

do_lock() { load_state || return 1; LOCKED=1; save_state && apply_lock && echo "已断网，仅保留 SSH"; }

do_unlock() {
    load_state || return 1
    accumulate || true
    if [ "$(cycle_total)" -ge "$LOCK_B" ]; then
        save_state
        echo "本周期用量仍达到断网值。请先调高 LOCK_LIMIT，或用 reset / set-used 修正"
        return 1
    fi
    LOCKED=0; save_state && remove_lock && echo "已解除"
}

do_reset() {
    load_state || return 1
    accumulate || true
    clear_cycle; PERIOD=$(current_period); RESET_SIG=$(reset_sig)
    save_state && remove_lock && echo "本周期已清零（历史累计保留）"
}

main() {
    local cmd="${1:-}" a b=""
    case "$cmd" in
        "")
            if [ -f "$CONF" ] && [ -f "$STATE" ]; then
                echo "已安装。命令：status | config | test | logs | set-used | reset | uninstall"
                need_root; load_config; with_lock show_status
            else do_install; fi ;;
        install) do_install ;;
        config)  do_install config ;;
        boot)    need_root; load_config; with_lock boot_apply ;;
        run)     need_root; load_config; run_loop ;;
        count)   need_root; load_config; with_lock count_only ;;
        status)  need_root; load_config; with_lock show_status ;;
        test)    load_config; send_tg "✅ 推送测试｜$SERVER_NAME" && echo "发送成功" ;;
        set-used)
            need_root; load_config
            [[ "${2:-}" =~ ^(cycle|total)$ ]] && [ -n "${3:-}" ] ||
                die "用法：set-used cycle|total 合计  或  set-used cycle|total 上传 下载"
            a=$(to_bytes "$3") || die "数值格式错误（如 500G、1.2T）"
            if [ -n "${4:-}" ]; then b=$(to_bytes "$4") || die "数值格式错误"; fi
            if [ "$2" = "cycle" ] && [ $((a + ${b:-0})) -ge "$LOCK_B" ]; then
                confirm "该数值达到断网值，一分钟内将断网。" || die "已取消"
            fi
            with_lock set_used "$2" "$a" "$b" ;;
        lock)    need_root; load_config; confirm "将立即断网，仅保留 SSH。" && with_lock do_lock ;;
        unlock)  need_root; load_config; with_lock do_unlock ;;
        reset)   need_root; load_config; confirm "将清零本周期流量并解除断网。" && with_lock do_reset ;;
        logs)    tail -n 50 "$LOG" ;;
        uninstall)
            need_root
            confirm "将卸载服务并解除断网。" || exit 1
            systemctl disable --now tg-traffic.service
            remove_lock
            rm -f "$UNIT"
            systemctl daemon-reload
            echo "已卸载。配置和流量记录保留在 $CONF、$DIR" ;;
        *)
            echo "用法：tg-traffic.sh {install|config|status|test|logs|set-used|lock|unlock|reset|uninstall}"
            return 1 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
