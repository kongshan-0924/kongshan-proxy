#!/bin/zsh
# 远程构建机（App 默认 m5，内核默认 iMac）的连接方式。build_sing_box.sh 与 release.sh prepare-remote 共用。
#
# ~/.ssh/config 里构建机经跳板（ProxyJump）连；跳板连不上说明人和构建机在同一局域网，改为直连。
#
# 构建机本身连不上、而 ~/.ssh/config 里有「<主机>-wan」条目时改用它：m5 的别名走公司局域网的 Bonjour 主机名，
# 在公司外解析不到，公网入口是 m5-wan（经 test-wan 跳板）。2026-11-21 在家用 m5 连不上，差点退回本机编译。
#
# 调用 kongshan_remote_setup <主机> 后，主机名一律用 $kongshan_host（可能已换成 -wan 入口）：
#   "${kongshan_ssh[@]}" "$kongshan_host" <命令>
#   rsync -e "$kongshan_rsh" ... "$kongshan_host:..."

# 按 <主机> 的跳板情况配好 kongshan_ssh / kongshan_rsh，返回能否连上。
_kongshan_remote_try() {
    local host=$1
    local jump=$(ssh -G "$host" 2>/dev/null | awk '$1 == "proxyjump" { print $2 }')
    kongshan_ssh=(ssh -o ServerAliveInterval=30)
    if [[ -n $jump && $jump != none ]] \
        && ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$jump" true 2>/dev/null; then
        print -u2 "跳板 $jump 连不上，按局域网直连 $host"
        kongshan_ssh+=(-o ProxyJump=none)
    fi
    kongshan_rsh=${(j: :)kongshan_ssh}
    "${kongshan_ssh[@]}" -o BatchMode=yes -o ConnectTimeout=8 "$host" true 2>/dev/null
}

kongshan_remote_setup() {
    local host=$1 wan=$1-wan
    kongshan_host=$host
    _kongshan_remote_try "$host" && return 0
    # ssh -G 对配置里没有的别名会把名字原样当主机名回显；回显不同，才说明真有这个条目。
    if [[ $(ssh -G "$wan" 2>/dev/null | awk '$1 == "hostname" { print $2 }') != ${wan:l} ]] \
        && _kongshan_remote_try "$wan"; then
        print -u2 "$host 连不上，改用公网入口 $wan"
        kongshan_host=$wan
        return 0
    fi
    print -u2 "连不上构建机 $host"
    return 1
}
