#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# shadowsocks.sh · shadowsocks-rust 服务端管理脚本 (root)
#
# Debian / Ubuntu (systemd) · Alpine (OpenRC)
# 目录 /usr/local/etc/shadowsocks/
# ──────────────────────────────────────────────────────────────

# 缺少 bash 时自动安装并重执行
if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive

USR=shadowsocks
SVC=shadowsocks
DIR=/usr/local/etc/shadowsocks
BIN=$DIR/ssserver
CFG=$DIR/config.json
META=$DIR/meta.json
MARK=$DIR/.created
LOG_FILE=/run/$SVC.log
RELAY_CONF=$DIR/relay.conf
RELAY_NFT=$DIR/relay.nft
RELAY_IPFWD=$DIR/relay.ipfwd
NFT_MARK=$DIR/.nft-installed
GUARD_MARK=$DIR/.cn-block
GUARD_LIST=$DIR/cn.zone
NFT_TABLE=${SVC}_relay
GUARD_TABLE=${SVC}_guard
NFT_SVC=$SVC-relay

PM=; INIT=; ARCH=
VER=; IP4=; IP6=; IPDONE=; HRS=; BUF=; PICKED=
METHODS=(2022-blake3-aes-256-gcm 2022-blake3-aes-128-gcm 2022-blake3-chacha20-poly1305 aes-256-gcm chacha20-ietf-poly1305 aes-128-gcm)
LM=(dual v4 v6)

# ── UI（与 xray-core.sh 一致） ──
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; D=$'\e[2m'; B=$'\e[1m'; N=$'\e[0m'
else
  R=; G=; Y=; C=; D=; B=; N=
fi

cls()  { printf '\033[H\033[2J'; }
mkhr() { local i; HRS=; for ((i=0; i<$1; i++)); do HRS+=─; done; }
hr()   { printf '%s%s%s\n' "$D" "$HRS" "$N"; }
say()  { printf '%s\n' "$*"; BUF+="$*"$'\n'; }
rule() { say "$D$HRS$N"; }
ok()   { say "$G✓$N $*"; }
err()  { say "$R✗$N $*"; }
warn() { say "$Y!$N $*"; }
dim()  { printf '%s%s%s\n' "$D" "$*" "$N"; }
inf()  { say "$(dim "$@")"; }
row()  { printf '%s%s%s: %s\n' "$D" "$1" "$N" "$2"; }
kv()   { say "$(row "$@")"; }
bad()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }
on_int() { echo; exit 0; }

is_q() { [[ "${1:-}" =~ ^[Qq]$ ]]; }

# encodeURIComponent
urlenc() {
  local LC_ALL=C s=$1 i c o=
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    if [[ $c == [A-Za-z0-9._~-] ]]; then o+=$c; else printf -v c '%%%02X' "'$c"; o+=$c; fi
  done
  printf '%s' "$o"
}

item() {
  if [ -n "${3:-}" ]; then printf '%s%s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

ask() {
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || exit 0
  printf -v "$1" '%s' "${_r:-$_d}"
}

yn() {
  local d=${2:-y} r h
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || exit 0
  r=${r:-$d}; [[ $r == [Yy]* ]]
}

choose() {
  local __v=$1 __t=$2 __i=1 __c __o; shift 2
  dim "$__t"
  for __o in "$@"; do item "$__i" "$__o"; __i=$((__i + 1)); done
  item 0 "返回"
  while :; do
    ask __c "选择" 0
    if ! [[ $__c =~ ^[0-9]{1,4}$ ]]; then bad "无效"; continue; fi
    __c=$((10#$__c))
    if [ "$__c" -gt "$#" ]; then bad "无效"; continue; fi
    [ "$__c" -eq 0 ] && return 1
    printf -v "$__v" '%s' "$__c"; return 0
  done
}

sel() { item 0 "${2:-返回}"; ask "$1" "选择" 0; }

pause() {
  local _
  read -r -p "${D}按回车返回${N}" _ || exit 0
  BUF=
}

# 页头: screen [标题]（显示上次结果 BUF）
screen() {
  local w=11 cnt notice=$BUF
  BUF=
  cls
  printf '%sShadowsocks%s' "$B" "$N"
  if [ -n "$VER" ]; then printf ' %sv%s%s' "$D" "$VER" "$N"; w=$((w + 2 + ${#VER})); fi
  if is_up 2>/dev/null; then printf ' %s●%s 运行中' "$G" "$N"
  else printf ' %s○%s 已停止' "$R" "$N"; fi
  w=$((w + 9))
  if [ -f "$CFG" ]; then
    cnt=$(n_inb 2>/dev/null)
    if [ -n "$cnt" ]; then printf ' %s入站 %s%s' "$D" "$cnt" "$N"; w=$((w + 6 + ${#cnt})); fi
  fi
  echo
  [ -n "${1:-}" ] && printf '%s› %s%s\n' "$D" "$1" "$N"
  mkhr "$w"; hr
  if [ -n "$notice" ]; then printf '%s' "$notice"; hr; fi
}

# ── 环境 ──
detect() {
  [ "$(id -u)" = 0 ] || { err "需要 root 运行"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null
  case " ${ID:-} ${ID_LIKE:-} " in
    *" alpine "*) PM=apk ;;
    *" debian "*|*" ubuntu "*) PM=apt ;;
    *) err "不支持此系统"; exit 1 ;;
  esac
  if [ "$PM" = apk ]; then
    command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ] || { err "缺少 OpenRC"; exit 1; }
    INIT=openrc
  else
    command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] || { err "缺少 systemd"; exit 1; }
    INIT=systemd
  fi
  case "$(uname -m)" in
    x86_64|amd64)       ARCH=x86_64 ;;
    aarch64|arm64)      ARCH=aarch64 ;;
    armv7l|armv7*)      ARCH=armv7 ;;
    armv6l|arm)         ARCH=arm ;;
    i386|i686)          ARCH=i686 ;;
    riscv64)            ARCH=riscv64gc ;;
    loongarch64)        ARCH=loongarch64 ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

# 安装依赖
pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq openssl tar ca-certificates)
  [ "$PM" = apt ] && pk+=(xz-utils) || pk+=(xz)
  if [ "$PM" = apk ]; then pk+=(libcap-utils); command -v setcap >/dev/null 2>&1 || need=1; fi
  for c in curl jq openssl tar xz sha256sum base64; do
    command -v "$c" >/dev/null 2>&1 || need=1
  done
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败: ${pk[*]}"; exit 1; }
}

# /proc 大小恒为 0，按内容判断
has_v6_global() { awk '$4=="00"{f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null; }

# ── 用户/权限 ──
ensure_user() {
  local made_user=0 made_group=0 parent=${DIR%/*}
  [ -d "$parent" ] || install -d -m 755 "$parent"
  mkdir -p "$DIR"
  id "$USR" >/dev/null 2>&1 && return 0
  if [ "$PM" = apt ]; then
    if ! grep -q "^$USR:" /etc/group; then groupadd -r "$USR" && made_group=1; fi
    useradd -r -g "$USR" -M -d /nonexistent -s /usr/sbin/nologin "$USR" && made_user=1
  else
    if ! grep -q "^$USR:" /etc/group; then addgroup -S "$USR" && made_group=1; fi
    adduser -S -D -H -h /nonexistent -G "$USR" -s /sbin/nologin "$USR" && made_user=1
  fi
  if [ $made_user = 0 ]; then err "创建用户失败"; exit 1; fi
  echo user >>"$MARK"
  [ $made_group = 1 ] && echo group >>"$MARK"
  return 0
}

set_cap() {
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null || warn "setcap 失败，无法监听 <1024 端口"
}

fix_perms() {
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" 2>/dev/null; chmod 750 "$DIR" 2>/dev/null
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
  if [ -f "$BIN" ]; then
    [ "$(stat -c %U:%G "$BIN" 2>/dev/null)" = root:root ] || chown root:root "$BIN"
    chmod 755 "$BIN"
    [ "$INIT" = openrc ] && set_cap
  fi
}

# ── 服务 ──
is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet "$SVC" 2>/dev/null
  else rc-service "$SVC" status 2>/dev/null | grep -q started; fi
}

svc() {
  local a=$1
  if [ "$INIT" = systemd ]; then systemctl "$a" "$SVC" >/dev/null 2>&1
  else
    case $a in
      start|stop|restart) rc-service "$SVC" "$a" >/dev/null 2>&1 ;;
      enable) rc-update add "$SVC" default >/dev/null 2>&1 ;;
      disable) rc-update del "$SVC" default >/dev/null 2>&1 ;;
    esac
  fi
}

svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >"/etc/systemd/system/$SVC.service" <<EOF
[Unit]
Description=Shadowsocks Rust Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=$BIN -c $CFG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "/etc/systemd/system/$SVC.service"
    systemctl daemon-reload
  else
    cat >"/etc/init.d/$SVC" <<EOF
#!/sbin/openrc-run
description="Shadowsocks Rust Server"
command="$BIN"
command_args="-c $CFG"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE"

start_pre() {
  : > "$LOG_FILE"
  chown "$USR:$USR" "$LOG_FILE" 2>/dev/null || true
}
EOF
    chmod 755 "/etc/init.d/$SVC"
  fi
}

logs_live() {
  screen "实时日志"
  trap ':' INT
  if [ "$INIT" = systemd ]; then journalctl -u "$SVC" -n 20 -f --no-pager
  else tail -n 20 -f "$LOG_FILE"; fi
  trap on_int INT
}

n_inb() { jq '.servers|length' "$CFG" 2>/dev/null; }
has_inbound() { [ "$(n_inb 2>/dev/null || echo 0)" -gt 0 ]; }

reload() {
  local n
  n=$(n_inb 2>/dev/null || echo 0)
  if [ "${n:-0}" -eq 0 ]; then
    if [ "${1:-}" = start ]; then err "暂无入站，无法启动"; return 1; fi
    svc disable; svc stop; guard_refresh; inf "暂无入站"; return 0
  fi
  svc enable
  svc restart
  sleep 1
  is_up || { sleep 1; is_up; } || { err "启动失败，请查看日志"; return 1; }
  guard_refresh
  ok "运行中"
}

refresh_ver() { VER=$("$BIN" --version 2>/dev/null | awk 'NR==1{print $2}'); }

# 公网 IP
pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { printf '%s\n' "$ip"; return 0; }
  done
  return 1
}
get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  has_v6_global && IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  IPDONE=1
}

# ── 配置 ──
listen_addr() { case $1 in v4) echo "0.0.0.0" ;; *) echo "::" ;; esac; }
listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac; }

cfg_init() {
  mkdir -p "$DIR"
  rm -f "$DIR/new.json" "$DIR/.new.json" "$DIR/.meta.new.json" "$DIR/.config.new.yaml" "$CFG.tmp" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  if [ ! -f "$CFG" ] || ! jq -e '(.servers | type) == "array"' "$CFG" >/dev/null 2>&1; then
    jq -n '{servers:[],timeout:300,udp_timeout:300,no_delay:false,fast_open:false,ipv6_only:false}' >"$CFG"
  fi
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

meta_update() {
  if jq "$@" "$META" >"$META.tmp" 2>/dev/null; then mv -f "$META.tmp" "$META"; else rm -f "$META.tmp"; return 1; fi
}

custom_host() { [ -f "$META" ] && jq -r '.host // empty' "$META" 2>/dev/null; }

cur_listen() {
  local m=""
  if [ -f "$CFG" ] && [ "$(n_inb 2>/dev/null || echo 0)" -gt 0 ]; then
    jq -r 'if ((.servers[0].server // "") == "0.0.0.0") then "v4" elif (.ipv6_only // false) then "v6" else "dual" end' "$CFG"
    return
  fi
  [ -f "$META" ] && m=$(jq -r '._listen // empty' "$META" 2>/dev/null)
  if [ -n "$m" ]; then printf '%s\n' "$m"
  elif has_v6_global; then echo dual
  else echo v4; fi
}

set_listen() {
  local mode=$1 addr v6=false new
  case $mode in
    v4) addr="0.0.0.0" ;;
    dual) addr="::" ;;
    v6) addr="::"; v6=true ;;
    *) return 1 ;;
  esac
  if [ "$mode" = v6 ] && ! has_v6_global; then err "未启用全局 IPv6"; return 1; fi
  new=$(jq --arg a "$addr" --argjson v6 "$v6" '.servers |= map(.server=$a) | .ipv6_only=$v6' "$CFG")
  cfg_commit "$new" || return 1
  meta_update --arg k _listen --arg v "$mode" '.[$k]=$v' || true
  ok "监听: $(listen_label "$mode")"
}

# 提交配置；服务重启失败时自动回滚
cfg_commit() {
  local new=$1 tmp=$DIR/.new.json old oldn=0
  printf '%s\n' "$new" | jq . >"$tmp" 2>/dev/null && [ -s "$tmp" ] \
    && jq -e '(.servers | type) == "array"' "$tmp" >/dev/null 2>&1 \
    || { err "配置 JSON 无效"; rm -f "$tmp"; return 1; }
  old=$(cat "$CFG" 2>/dev/null)
  [ -n "$old" ] && oldn=$(printf '%s\n' "$old" | jq '.servers|length' 2>/dev/null || echo 0)
  mv -f "$tmp" "$CFG" || { err "写入配置失败"; rm -f "$tmp"; return 1; }
  fix_perms
  if reload; then return 0; fi
  err "配置应用失败，已回滚"
  if [ -n "$old" ]; then
    printf '%s\n' "$old" >"$CFG"; fix_perms
    if [ "${oldn:-0}" -gt 0 ]; then svc restart >/dev/null 2>&1; sleep 1
    else svc stop >/dev/null 2>&1; fi
  else
    rm -f "$CFG"; svc stop >/dev/null 2>&1
  fi
  return 1
}

# ── 端口 ──
port_used() {   # port_used 端口 tcp|udp
  local hp; hp=$(printf ':%04X' "$1")
  if [ -r /proc/net/tcp ]; then
    if [ "$2" = tcp ]; then
      cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$hp" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
    else
      cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$hp" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
    fi
  elif command -v ss >/dev/null 2>&1; then
    if [ "$2" = tcp ]; then ss -ltnH 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {f=1} END{exit !f}'
    else ss -lunH 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {f=1} END{exit !f}'; fi
  elif command -v netstat >/dev/null 2>&1; then
    if [ "$2" = tcp ]; then netstat -ltn 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {f=1} END{exit !f}'
    else netstat -lun 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {f=1} END{exit !f}'; fi
  else
    return 1
  fi
}

mode_kind() { case $1 in tcp_only) echo tcp ;; udp_only) echo udp ;; *) echo both ;; esac; }
kind_label() { case $1 in tcp) echo TCP ;; udp) echo UDP ;; *) echo TCP+UDP ;; esac; }
mode_label() { case $1 in tcp_only) echo "仅 TCP" ;; udp_only) echo "仅 UDP" ;; *) echo "TCP+UDP" ;; esac; }
mode_proto() { case $1 in tcp_only) echo tcp ;; udp_only) echo udp ;; *) echo "tcp+udp" ;; esac; }

port_busy() {
  local p=$1 k=$2 q=${3:-} e
  while IFS= read -r e; do
    [ -z "$e" ] && continue
    if [ "$e" = both ] || [ "$k" = both ] || [ "$e" = "$k" ]; then
      [ -n "$q" ] || bad "端口 $p 已被入站使用"; return 0
    fi
  done < <(jq -r --argjson p "$p" '.servers[]?|select(.server_port==$p)|(.mode // "tcp_and_udp")|if .=="udp_only" then "udp" elif .=="tcp_only" then "tcp" else "both" end' "$CFG" 2>/dev/null)
  if [ "$k" != udp ] && port_used "$p" tcp; then [ -n "$q" ] || bad "TCP $p 已占用"; return 0; fi
  if [ "$k" != tcp ] && port_used "$p" udp; then [ -n "$q" ] || bad "UDP $p 已占用"; return 0; fi
  return 1
}

ask_port() {   # ask_port 变量 标签 默认 类型(tcp|udp|both)
  local __v=$1 lbl=$2 d=$3 k=$4 p
  while port_busy "$d" "$k" q; do d=$((RANDOM % 50000 + 10000)); done
  while :; do
    ask p "端口${D}(${lbl}，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    if port_busy "$p" "$k"; then continue; fi
    printf -v "$__v" '%s' "$p"; return 0
  done
}

ask_new_port() {   # ask_new_port 变量 标签 当前 类型
  local __v=$1 lbl=$2 d=$3 k=$4 p
  while :; do
    ask p "端口${D}(${lbl}，当前 $d，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    if [ "$p" != "$d" ] && port_busy "$p" "$k"; then continue; fi
    printf -v "$__v" '%s' "$p"; return 0
  done
}

# ── 加密方式与密码 ──
choose_method() {
  local _c
  choose _c "加密方式" "${METHODS[@]}" || return 1
  printf -v "$1" '%s' "${METHODS[$((_c - 1))]}"
}

choose_mode() {
  local _c
  choose _c "传输模式" "TCP + UDP" "仅 TCP" "仅 UDP" || return 1
  case $_c in 1) printf -v "$1" '%s' tcp_and_udp ;; 2) printf -v "$1" '%s' tcp_only ;; *) printf -v "$1" '%s' udp_only ;; esac
}

pass_keylen() {
  case $1 in
    2022-blake3-aes-128-gcm) echo 16 ;;
    2022-blake3-*) echo 32 ;;
    *) echo 0 ;;
  esac
}

gen_pass() {
  local n; n=$(pass_keylen "$1")
  [ "$n" -gt 0 ] || n=32
  openssl rand -base64 "$n" | tr -d '\n'
}

valid_pass() {
  local m=$1 p=$2 n got
  [ -n "$p" ] || return 1
  n=$(pass_keylen "$m")
  [ "$n" -gt 0 ] || return 0
  [[ $p =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
  got=$(printf '%s' "$p" | openssl base64 -d -A 2>/dev/null | wc -c | tr -d ' ')
  [ "$got" = "$n" ]
}

ask_pass() {   # ask_pass 变量 加密方式
  local __v=$1 m=$2 def p
  def=$(gen_pass "$m")
  while :; do
    ask p "密码${D}(回车随机，0=返回)${N}" "$def"
    [ "$p" = 0 ] && return 1
    if valid_pass "$m" "$p"; then printf -v "$__v" '%s' "$p"; return 0; fi
    bad "密码不符合 $m 要求"
  done
}

# ── 内核安装/更新 ──
latest_ver() {
  local tag
  tag=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' \
    https://github.com/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
  printf '%s\n' "${tag#v}"
}

# 输出候选 release target，按优先顺序
target_list() {
  local gnn musl
  case $ARCH in
    x86_64)   gnn=x86_64-unknown-linux-gnu;          musl=x86_64-unknown-linux-musl ;;
    aarch64)  gnn=aarch64-unknown-linux-gnu;         musl=aarch64-unknown-linux-musl ;;
    armv7)    gnn=armv7-unknown-linux-gnueabihf;     musl=armv7-unknown-linux-musleabihf ;;
    arm)      gnn=arm-unknown-linux-gnueabihf;       musl=arm-unknown-linux-musleabihf ;;
    i686)     gnn="";                                musl=i686-unknown-linux-musl ;;
    riscv64gc) gnn=riscv64gc-unknown-linux-gnu;      musl=riscv64gc-unknown-linux-musl ;;
    loongarch64) gnn=loongarch64-unknown-linux-gnu;  musl=loongarch64-unknown-linux-musl ;;
    *) return 1 ;;
  esac
  if [ "$PM" = apk ]; then
    [ -n "$musl" ] && printf '%s\n' "$musl"
    [ -n "$gnn" ] && printf '%s\n' "$gnn"
  else
    [ -n "$gnn" ] && printf '%s\n' "$gnn"
    [ -n "$musl" ] && printf '%s\n' "$musl"
  fi
}

core_install() {   # core_install [版本号]
  local ver=${1:-} tmp base t url want got f rc=1
  [ -n "$ver" ] || ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  tmp=$(mktemp -d)
  base="https://github.com/shadowsocks/shadowsocks-rust/releases/download/v$ver"
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    url="$base/shadowsocks-v$ver.$t.tar.xz"
    dim "下载 v$ver ($t)…"
    curl -fsSL -m180 -o "$tmp/ss.tar.xz" "$url" 2>/dev/null || continue
    want=$(curl -fsSL -m30 "$url.sha256" 2>/dev/null | awk '{print $1; exit}')
    [ -n "$want" ] || { warn "无官方 SHA256，跳过校验"; continue; }
    got=$(sha256sum "$tmp/ss.tar.xz" | awk '{print $1}')
    if [ "$got" != "$want" ]; then err "SHA256 校验失败"; rm -rf "$tmp"; return 1; fi
    rm -rf "$tmp/x"; mkdir -p "$tmp/x"
    tar -xJf "$tmp/ss.tar.xz" -C "$tmp/x" 2>/dev/null || continue
    f=$(find "$tmp/x" -type f -name ssserver | head -n 1)
    [ -n "$f" ] || continue
    chmod +x "$f"
    "$f" --version >/dev/null 2>&1 || continue
    if install -m 755 "$f" "$BIN.new" && mv -f "$BIN.new" "$BIN"; then rc=0; fi
    break
  done < <(target_list)
  rm -rf "$tmp" "$BIN.new"
  [ $rc = 0 ] || { err "安装失败"; return 1; }
  fix_perms; refresh_ver
  ok "已安装 v$VER"
}

# ── 分享链接（SIP002） ──
ss_link() {   # ss_link 标签 主机 端口 加密方式 密码
  local tag=$1 host=$2 port=$3 method=$4 password=$5 info uh
  uh=$host
  [[ $host == *:* ]] && uh="[$host]"
  if [[ $method == 2022-blake3-* ]]; then
    # SIP002 / SIP022: AEAD-2022 不得使用 Base64URL，method 与 password 分别 percent-encode
    info="$(urlenc "$method"):$(urlenc "$password")"
  else
    # SIP002: 其他加密方式推荐 Base64URL（无填充）
    info=$(printf '%s:%s' "$method" "$password" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')
  fi
  printf 'ss://%s@%s:%s#%s' "$info" "$uh" "$port" "$(urlenc "$tag")"
}

show_link() {   # show_link 标签 [new]
  local tag=$1 method password port modev h sfx hosts=() ch cur
  local entry
  entry=$(jq -r --arg t "$tag" '.servers[]?|select(.remarks==$t)|[.method,.password,(.server_port|tostring),(.mode//"tcp_and_udp")]|@tsv' "$CFG" 2>/dev/null)
  [ -n "$entry" ] || { err "未找到入站 $tag"; return 1; }
  IFS=$'\t' read -r method password port modev <<<"$entry"
  [ "${2:-}" = new ] && { ok "已创建"; rule; }
  kv 名称 "$tag"
  kv 加密 "$method"
  kv 传输 "$(mode_label "$modev")"
  kv 端口 "$port/$(mode_proto "$modev")"
  rule
  ch=$(custom_host)
  if [ -n "$ch" ]; then
    hosts=("$ch")
  else
    get_ip
    cur=$(cur_listen)
    case $cur in
      v4) [ -n "$IP4" ] && hosts+=("$IP4") ;;
      v6) [ -n "$IP6" ] && hosts+=("$IP6") ;;
      *) [ -n "$IP4" ] && hosts+=("$IP4"); [ -n "$IP6" ] && hosts+=("$IP6") ;;
    esac
    [ ${#hosts[@]} -gt 0 ] || hosts=("YOUR_IP")
  fi
  for h in "${hosts[@]}"; do
    sfx=
    if [ ${#hosts[@]} -gt 1 ]; then
      if [[ $h == *:* ]]; then say "${D}IPv6${N}"; sfx=-v6; else say "${D}IPv4${N}"; fi
    fi
    say "$(ss_link "$tag$sfx" "$h" "$port" "$method" "$password")"
  done
  inf "请放行端口 ${port}/$(mode_proto "$modev")"
}

# ── 入站列表/增删改 ──
list_servers() {
  local n
  n=$(n_inb 2>/dev/null || echo 0)
  if [ "${n:-0}" -eq 0 ]; then inf "暂无入站"; return 1; fi
  jq -r '.servers|to_entries[]|"\(.key+1)\t\(.value.remarks // ("ss-" + (.value.server_port|tostring)))"' "$CFG" \
    | while IFS=$'\t' read -r i t; do item "$i" "$t"; done
  item 0 "返回"
}

pick_tag() {
  local c
  PICKED=
  list_servers || return 1
  ask c "序号" ""
  [[ $c =~ ^[0-9]{1,6}$ ]] || return 1
  c=$((10#$c)); [ "$c" -ge 1 ] && [ "$c" -le "$(n_inb)" ] || return 1
  PICKED=$(jq -r --argjson i "$((c - 1))" '.servers[$i] | (.remarks // ("ss-" + (.server_port|tostring)))' "$CFG" 2>/dev/null)
  [ -n "$PICKED" ]
}

menu_add() {
  local method modev port pw tag t kind addr new
  screen "新增入站"
  choose_method method || return
  choose_mode modev || return
  kind=$(mode_kind "$modev")
  while :; do
    ask_port port "$(kind_label "$kind")" 8388 "$kind" || return
    if jq -e --argjson p "$port" '.servers|any(.server_port==$p)' "$CFG" >/dev/null 2>&1; then
      bad "端口 $port 已被其他入站使用"; continue
    fi
    break
  done
  ask_pass pw "$method" || return
  addr=$(listen_addr "$(cur_listen)")
  tag="ss-$port"
  while :; do
    ask t "备注${D}(q=返回)${N}" "$tag"
    [ -z "$t" ] && t="$tag"
    is_q "$t" && return
    if [[ $t =~ [[:space:]] ]]; then bad "备注不能包含空白"; continue; fi
    if jq -e --arg t "$t" '.servers|any((.remarks // "")==$t)' "$CFG" >/dev/null 2>&1; then
      bad "备注已存在"; continue
    fi
    tag=$t; break
  done
  new=$(jq --arg a "$addr" --argjson p "$port" --arg pw "$pw" --arg m "$method" --arg md "$modev" --arg t "$tag" \
    '.servers += [{server:$a,server_port:$p,password:$pw,method:$m,mode:$md,remarks:$t}]' "$CFG")
  cfg_commit "$new" || return 1
  show_link "$tag" new
}

menu_list() {
  screen "入站列表"
  pick_tag && show_link "$PICKED"
}

menu_edit() {
  local tag method password port modev c newport pw nm nt ntag new
  screen "修改入站"
  pick_tag || return
  tag=$PICKED
  while :; do
    IFS=$'\t' read -r method password port modev < <(jq -r --arg t "$tag" '
      .servers[]?|select(.remarks==$t)|[.method,.password,(.server_port|tostring),(.mode//"tcp_and_udp")]|@tsv' "$CFG")
    [ -n "$method" ] || { err "未找到入站 $tag"; return 1; }
    screen "修改入站"
    row "名称" "$tag"
    row "加密" "$method"
    row "端口" "$port/$(mode_proto "$modev")"
    row "密码" "$password"
    item 1 "修改端口"
    item 2 "修改密码"
    item 3 "修改加密方式"
    item 4 "修改传输模式"
    item 5 "修改备注"
    sel c
    case $c in
      1)
        ask_new_port newport "$(kind_label "$(mode_kind "$modev")")" "$port" "$(mode_kind "$modev")" || continue
        [ "$newport" = "$port" ] && { inf "端口未变化"; continue; }
        ntag=$tag; [ "$tag" = "ss-$port" ] && ntag="ss-$newport"
        if [ "$ntag" != "$tag" ] && jq -e --arg t "$ntag" '.servers|any(.remarks==$t)' "$CFG" >/dev/null 2>&1; then
          err "标签 $ntag 已存在"; continue
        fi
        new=$(jq --arg t "$tag" --argjson p "$newport" --arg nt "$ntag" \
          '.servers |= map(if .remarks==$t then .server_port=$p | .remarks=$nt else . end)' "$CFG")
        if cfg_commit "$new"; then tag=$ntag; ok "已更新端口"; fi
        ;;
      2)
        ask_pass pw "$method" || continue
        new=$(jq --arg t "$tag" --arg p "$pw" \
          '.servers |= map(if .remarks==$t then .password=$p else . end)' "$CFG")
        cfg_commit "$new" && ok "已更新密码"
        ;;
      3)
        choose_method nm || continue
        ask_pass pw "$nm" || continue
        new=$(jq --arg t "$tag" --arg m "$nm" --arg p "$pw" \
          '.servers |= map(if .remarks==$t then .method=$m | .password=$p else . end)' "$CFG")
        cfg_commit "$new" && { method=$nm; ok "已更新加密方式"; warn "旧链接已失效"; }
        ;;
      4)
        choose_mode nm || continue
        new=$(jq --arg t "$tag" --arg m "$nm" \
          '.servers |= map(if .remarks==$t then .mode=$m else . end)' "$CFG")
        cfg_commit "$new" && { modev=$nm; ok "已更新传输模式"; }
        ;;
      5)
        ask nt "新备注${D}(q=返回)${N}" "$tag"
        [ -z "$nt" ] && continue
        is_q "$nt" && continue
        if [[ $nt =~ [[:space:]] ]]; then err "备注不能包含空白"; continue; fi
        if [ "$nt" != "$tag" ] && jq -e --arg t "$nt" '.servers|any(.remarks==$t)' "$CFG" >/dev/null 2>&1; then
          err "备注已存在"; continue
        fi
        new=$(jq --arg t "$tag" --arg nt "$nt" \
          '.servers |= map(if .remarks==$t then .remarks=$nt else . end)' "$CFG")
        cfg_commit "$new" && { tag=$nt; ok "已更新备注"; }
        ;;
      0) break ;;
      *) err "无效" ;;
    esac
  done
  show_link "$tag"
}

menu_del() {
  local tag new
  screen "删除入站"
  pick_tag || return
  tag=$PICKED
  yn "确认删除入站 $tag?" n || return
  new=$(jq --arg t "$tag" '.servers |= map(select(.remarks != $t))' "$CFG")
  cfg_commit "$new" && ok "已删除"
}

# ── 网络设置 ──
menu_net() {
  local c t h old new
  while :; do
    screen "网络设置"
    row "监听模式" "$(listen_label "$(cur_listen)")"
    old=$(custom_host)
    row "分享主机" "${old:-自动}"
    new=$(jq -r '.fast_open // false' "$CFG" 2>/dev/null)
    row "TCP Fast Open" "$([ "$new" = true ] && echo 开启 || echo 关闭)"
    item 1 "监听模式"
    item 2 "分享主机 (域名/IP)"
    item 3 "TCP Fast Open"
    sel c
    case $c in
      1) choose t "监听模式" "双栈" "仅 IPv4" "仅 IPv6" && set_listen "${LM[$((t - 1))]}" ;;
      2)
        ask h "分享主机${D}(- 自动，q=返回)${N}" "$old"
        is_q "$h" && continue
        [ "$h" = "$old" ] && continue
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          meta_update 'del(.host)' && ok "分享主机: 自动"
        elif [[ $h =~ ^[A-Za-z0-9._:-]+$ ]]; then
          meta_update --arg h "$h" '.host=$h' && ok "分享主机: $h"
        else
          err "主机名无效"
        fi
        ;;
      3)
        new=$(jq '.fast_open = (.fast_open != true)' "$CFG")
        cfg_commit "$new" && ok "TCP Fast Open: $(jq -r 'if .fast_open==true then "开启" else "关闭" end' "$CFG")"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 服务管理 ──
menu_svc() {
  local c
  while :; do
    screen "服务管理"
    row "服务状态" "$(is_up && echo 运行中 || echo 已停止)"
    item 1 "启动服务"
    item 2 "停止服务"
    item 3 "重启服务"
    item 4 "查看实时日志"
    sel c
    case $c in
      1) reload start ;;
      2) svc stop; ok "已停止" ;;
      3) reload ;;
      4) logs_live ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

menu_update() {
  local tag
  screen "更新内核"
  tag=$(latest_ver) || { err "获取版本失败"; return 1; }
  refresh_ver
  if [ "$VER" = "$tag" ]; then ok "已是最新 v$VER"; return 0; fi
  dim "v${VER:-?} → v$tag"
  core_install "$tag" || return 1
  svc_write
  if has_inbound; then reload; else ok "已更新内核（尚未新增入站）"; fi
}

# ── 卸载 ──
menu_uninstall() {
  local rmuser=0 rmgroup=0 rmnft=0 left=0 p
  screen "卸载脚本"
  yn "确认卸载全部数据?" n || return
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  [ -f "$NFT_MARK" ] && rmnft=1
  svc stop
  nft_svc_remove
  if [ "$INIT" = systemd ]; then
    systemctl disable "$SVC" >/dev/null 2>&1
    systemctl reset-failed "$SVC" >/dev/null 2>&1
  else
    rc-update del "$SVC" default >/dev/null 2>&1
  fi
  rm -f "/etc/systemd/system/$SVC.service" "/etc/init.d/$SVC" "/run/$SVC.pid" "$LOG_FILE"
  if [ "$INIT" = systemd ]; then systemctl daemon-reload >/dev/null 2>&1; fi
  if command -v pkill >/dev/null 2>&1; then
    pkill -u "$USR" >/dev/null 2>&1
    sleep 1
    pkill -9 -u "$USR" >/dev/null 2>&1
  fi
  rm -rf "$DIR"
  if [ $rmnft = 1 ]; then
    nft_pkg_remove || warn "卸载 nftables 失败"
  fi
  if [ $rmuser = 1 ]; then
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
    if id "$USR" >/dev/null 2>&1; then sleep 1; if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi; fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  for p in "/etc/systemd/system/$SVC.service" "/etc/init.d/$SVC" "$DIR" "/run/$SVC.pid" "$LOG_FILE"; do
    [ -e "$p" ] && { warn "残留: $p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户: $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组: $USR"; left=1; fi
  if [ $rmnft = 1 ] && nft_present; then warn "残留 nftables"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; else err "有残留，请检查"; fi
  exit 0
}

# 防护端口: Shadowsocks 入站
guard_ports_tcp() {
  jq -r '.servers[]? | select((.mode // "tcp_and_udp") != "udp_only") | .server_port' "$CFG" 2>/dev/null
}
guard_ports_udp() {
  jq -r '.servers[]? | select((.mode // "tcp_and_udp") != "tcp_only") | .server_port' "$CFG" 2>/dev/null
}

# ── 防护与中转 (nftables) ──
nft_present() { hash -r 2>/dev/null; command -v nft >/dev/null 2>&1; }
nft_install() {
  nft_present && return 0
  dim "安装 nftables…"
  pkg nftables || { err "安装 nftables 失败"; return 1; }
  nft_present || { err "未找到 nft"; return 1; }
  touch "$NFT_MARK"
}

nft_used_elsewhere() {
  local d
  for d in /usr/local/etc/xray /usr/local/etc/sing-box /usr/local/etc/hysteria \
           /usr/local/etc/mita /usr/local/etc/shadowsocks /usr/local/etc/snell; do
    [ "$d" = "$DIR" ] && continue
    [ -f "$d/.nft-installed" ] && return 0
  done
  return 1
}

nft_pkg_remove() {
  nft_present || return 0
  if nft_used_elsewhere; then
    dim "其他脚本仍在使用 nftables，跳过卸载"
    return 0
  fi
  dim "卸载 nftables…"
  if [ "$PM" = apt ]; then
    apt-get purge -y nftables >/dev/null 2>&1 || apt-get remove --purge -y nftables >/dev/null 2>&1
  else
    apk del nftables >/dev/null 2>&1
  fi
  ! nft_present
}

nft_state() {
  if ! nft_present; then echo "未安装"
  elif nft list table ip "$NFT_TABLE" >/dev/null 2>&1 || nft list table ip "$GUARD_TABLE" >/dev/null 2>&1; then
    printf '%s规则已加载%s' "$G" "$N"
  else echo "已安装 · 无规则"; fi
}

fetch_file() {   # fetch_file 文件 URL...
  local f=$1 t=$1.tmp u
  shift
  for u; do
    if curl -fsSL -m300 "$u" -o "$t" 2>/dev/null && [ -s "$t" ] && mv -f "$t" "$f"; then return 0; fi
  done
  rm -f "$t"; return 1
}

# ── 禁止大陆访问 (nftables 拦截大陆来源到代理端口) ──
guard_fetch_cn() {
  if [ ! -s "$GUARD_LIST" ] || ! grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' "$GUARD_LIST"; then
    dim "下载大陆 IP 列表…"
    fetch_file "$GUARD_LIST" \
      https://raw.githubusercontent.com/17mon/china_ip_list/master/china_ip_list.txt \
      https://www.ipdeny.com/ipblocks/data/aggregated/cn-aggregated.zone \
      || { rm -f "$GUARD_LIST"; err "下载大陆 IP 列表失败"; return 1; }
    grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' "$GUARD_LIST" \
      || { rm -f "$GUARD_LIST"; err "大陆 IP 列表格式无效"; return 1; }
    chmod 644 "$GUARD_LIST"
  fi
}

guard_cn_elements() {   # nft 集合元素
  awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+[ \t\r]*$/ {
    if (n++) printf ",\n"
    printf "      %s", $1
  } END { if (n) printf "\n" }' "$GUARD_LIST"
}

cn_enabled() { [ -f "$GUARD_MARK" ]; }
cn_label() { if cn_enabled; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }

guard_ports_summary() {
  local t u s=
  t=$(guard_ports_tcp | tr '\n' ' '); u=$(guard_ports_udp | tr '\n' ' ')
  t=${t% }; u=${u% }
  [ -n "$t" ] && s="TCP $t"
  [ -n "$u" ] && s="${s:+$s · }UDP $u"
  printf '%s' "${s:-无}"
}

guard_refresh() {   # 端口变化后同步规则 (静默)
  [ -f "$GUARD_MARK" ] || return 0
  nft_present || return 0
  nft_apply >/dev/null 2>&1 || true
  return 0
}

cn_set() {
  local on=$1
  if [ "$on" = 1 ]; then
    nft_install || return 1
    guard_fetch_cn || return 1
    touch "$GUARD_MARK"
    if ! nft_apply; then rm -f "$GUARD_MARK"; nft_apply >/dev/null 2>&1; return 1; fi
    ok "已开启"
  else
    rm -f "$GUARD_MARK"
    nft_apply || return 1
    ok "已关闭"
  fi
}

# ── nftables 公共应用 (防护 + 中转同一服务) ──
ip_forward_get() { cat /proc/sys/net/ipv4/ip_forward 2>/dev/null; }
ip_forward_on() {
  [ "$(ip_forward_get)" = 1 ] && return 0
  command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
  [ "$(ip_forward_get)" = 1 ] || echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
  [ "$(ip_forward_get)" = 1 ]
}

relay_lines() { [ -f "$RELAY_CONF" ] && awk 'NF==4' "$RELAY_CONF"; }
relay_count() { relay_lines | wc -l | tr -d ' '; }
valid_ipv4() {
  local IFS=. o
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $1; do [ "$((10#$o))" -le 255 ] || return 1; done
}

port_in_use() {   # port_in_use 端口 tcp|udp
  local h; h=$(printf ':%04X' "$1")
  if [ "$2" = udp ]; then
    cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$h" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
  else
    cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$h" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
  fi
}

relay_ask_port() {   # relay_ask_port 变量 类型 默认
  local __v=$1 kind=$2 d=$3 p lbl
  case $kind in tcp) lbl=TCP ;; udp) lbl=UDP ;; *) lbl=TCP+UDP ;; esac
  while :; do
    ask p "中转端口${D}($lbl，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    if [ "$kind" != udp ] && port_in_use "$p" tcp; then bad "TCP $p 已占用"; continue; fi
    if [ "$kind" != tcp ] && port_in_use "$p" udp; then bad "UDP $p 已占用"; continue; fi
    printf -v "$__v" '%s' "$p"; return 0
  done
}

nft_svc_write() {
  local nb fwd=
  nb=$(command -v nft)
  grep -q "table ip $NFT_TABLE" "$RELAY_NFT" 2>/dev/null \
    && fwd="ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward'"
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$NFT_SVC.service <<EOF
[Unit]
Description=$SVC nftables rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
$fwd
ExecStartPre=-$nb delete table ip $NFT_TABLE
ExecStartPre=-$nb delete table ip $GUARD_TABLE
ExecStart=$nb -f $RELAY_NFT
ExecStop=-$nb delete table ip $NFT_TABLE
ExecStop=-$nb delete table ip $GUARD_TABLE

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable $NFT_SVC >/dev/null 2>&1
    systemctl restart $NFT_SVC >/dev/null 2>&1
  else
    cat >/etc/init.d/$NFT_SVC <<EOF
#!/sbin/openrc-run
description="$SVC nftables rules"
start() {
  ebegin "Loading $SVC nft rules"
  grep -q "table ip $NFT_TABLE" "$RELAY_NFT" 2>/dev/null && echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
  $nb delete table ip $NFT_TABLE 2>/dev/null
  $nb delete table ip $GUARD_TABLE 2>/dev/null
  $nb -f $RELAY_NFT
  eend \$?
}
stop() {
  $nb delete table ip $NFT_TABLE 2>/dev/null
  $nb delete table ip $GUARD_TABLE 2>/dev/null
  eend 0
}
EOF
    chmod 755 /etc/init.d/$NFT_SVC
    rc-update add $NFT_SVC default >/dev/null 2>&1
    rc-service $NFT_SVC restart >/dev/null 2>&1
  fi
}

nft_svc_remove() {
  if [ "$INIT" = systemd ]; then
    systemctl disable --now $NFT_SVC >/dev/null 2>&1
  else
    rc-service $NFT_SVC stop >/dev/null 2>&1
    rc-update del $NFT_SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC /run/$NFT_SVC.pid
  [ "$INIT" = systemd ] && systemctl daemon-reload
  if nft_present; then
    nft delete table ip "$NFT_TABLE" 2>/dev/null
    nft delete table ip "$GUARD_TABLE" 2>/dev/null
  fi
  rm -f "$RELAY_NFT" /etc/sysctl.d/99-$SVC-relay.conf
  if [ -f "$RELAY_IPFWD" ]; then
    [ "$(cat "$RELAY_IPFWD" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
    rm -f "$RELAY_IPFWD"
  fi
  return 0
}

nft_apply() {
  local tmp=$RELAY_NFT.tmp line p lp dip dp t u have_relay=0 have_guard=0
  local -a arr=()
  if [ -f "$RELAY_CONF" ]; then
    while IFS= read -r line; do
      set -- $line
      [ $# -eq 4 ] && arr+=("$line")
    done < "$RELAY_CONF"
  fi
  [ ${#arr[@]} -gt 0 ] && have_relay=1
  cn_enabled && have_guard=1
  if [ $have_relay = 0 ] && [ $have_guard = 0 ]; then
    nft_svc_remove
    return 0
  fi
  nft_present || { err "未安装 nftables"; return 1; }
  if [ $have_relay = 1 ]; then
    [ -f "$RELAY_IPFWD" ] || printf '%s\n' "$(ip_forward_get)" > "$RELAY_IPFWD"
    ip_forward_on || warn "无法开启 IPv4 转发"
    mkdir -p /etc/sysctl.d
    printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-$SVC-relay.conf 2>/dev/null
  elif [ -f "$RELAY_IPFWD" ]; then
    [ "$(cat "$RELAY_IPFWD" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
    rm -f "$RELAY_IPFWD" /etc/sysctl.d/99-$SVC-relay.conf
  fi
  {
    if [ $have_guard = 1 ]; then
      printf 'table ip %s {\n' "$GUARD_TABLE"
      printf '  set cn {\n    type ipv4_addr\n    flags interval\n    auto-merge\n    elements = {\n'
      guard_cn_elements
      printf '    }\n  }\n'
      printf '  chain input {\n    type filter hook input priority 10; policy accept;\n'
      t=$(guard_ports_tcp | tr '\n' ' ')
      u=$(guard_ports_udp | tr '\n' ' ')
      for p in $t; do
        [[ $p =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || continue
        printf '    ip saddr @cn tcp dport %s counter drop\n' "$p"
      done
      for p in $u; do
        [[ $p =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || continue
        printf '    ip saddr @cn udp dport %s counter drop\n' "$p"
      done
      printf '  }\n}\n'
    fi
    if [ $have_relay = 1 ]; then
      printf 'table ip %s {\n' "$NFT_TABLE"
      printf '  chain prerouting {\n'
      printf '    type nat hook prerouting priority -100; policy accept;\n'
      for line in "${arr[@]}"; do
        read -r p lp dip dp <<<"$line"
        case $p in
          tcp)  printf '    tcp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp" ;;
          udp)  printf '    udp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp" ;;
          both) printf '    tcp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp"
                printf '    udp dport %s dnat to %s:%s\n' "$lp" "$dip" "$dp" ;;
        esac
      done
      printf '  }\n'
      printf '  chain postrouting {\n'
      printf '    type nat hook postrouting priority 100; policy accept;\n'
      printf '    ct status dnat masquerade\n'
      printf '  }\n}\n'
    fi
  } > "$tmp"
  nft -c -f "$tmp" >/dev/null 2>&1 || { err "nft 规则无效"; rm -f "$tmp"; return 1; }
  nft delete table ip "$NFT_TABLE" 2>/dev/null
  nft delete table ip "$GUARD_TABLE" 2>/dev/null
  nft -f "$tmp" 2>/dev/null || { err "nft 规则加载失败"; rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$RELAY_NFT"
  nft_svc_write
}

relay_add() {
  local t kind lp dip dp
  nft_install || return 1
  choose t "协议" "TCP+UDP" "TCP" "UDP" || return
  case $t in 1) kind=both ;; 2) kind=tcp ;; 3) kind=udp ;; esac
  relay_ask_port lp "$kind" 10000 || return
  while :; do
    ask dip "目标 IP${D}(0=返回)${N}" ""
    [ "$dip" = 0 ] && return
    valid_ipv4 "$dip" && break
    bad "IPv4 无效"
  done
  while :; do
    ask dp "目标端口${D}(0=返回)${N}" ""
    [ "$dp" = 0 ] && return
    if [[ $dp =~ ^[0-9]{1,5}$ ]] && [ "$((10#$dp))" -ge 1 ] && [ "$((10#$dp))" -le 65535 ]; then break; fi
    bad "端口 1-65535"
  done
  dp=$((10#$dp))
  printf '%s %s %s %s\n' "$kind" "$lp" "$dip" "$dp" >> "$RELAY_CONF"
  if ! nft_apply; then
    sed -i '$d' "$RELAY_CONF"
    return 1
  fi
  ok "已添加: $lp/$kind → $dip:$dp"
}

relay_del() {
  local c idx line
  local -a arr=() out
  if [ -f "$RELAY_CONF" ]; then
    while IFS= read -r line; do
      set -- $line
      [ $# -eq 4 ] && arr+=("$line")
    done < "$RELAY_CONF"
  fi
  [ ${#arr[@]} -gt 0 ] || { inf "暂无规则"; return 1; }
  ask c "删除序号${D}(0=返回)${N}" 0
  [[ $c =~ ^[0-9]+$ ]] || { err "序号无效"; return 1; }
  c=$((10#$c))
  [ "$c" -eq 0 ] && return
  if [ "$c" -lt 1 ] || [ "$c" -gt "${#arr[@]}" ]; then
    err "序号无效"; return 1
  fi
  out=()
  for idx in "${!arr[@]}"; do
    [ "$idx" -eq "$((c - 1))" ] || out+=("${arr[$idx]}")
  done
  if [ ${#out[@]} -gt 0 ]; then printf '%s\n' "${out[@]}" > "$RELAY_CONF"; else : > "$RELAY_CONF"; fi
  nft_apply || return 1
  ok "已删除"
}

relay_clear() {
  yn "确认清除全部中转规则?" n || return
  : > "$RELAY_CONF"
  nft_apply
  ok "已清除"
}

nft_uninstall() {
  local had=0
  nft_present && had=1
  yn "确认卸载 nftables? 将清除防护与中转规则" n || return
  rm -f "$GUARD_MARK"
  : > "$RELAY_CONF"
  nft_svc_remove
  if [ $had = 1 ]; then
    nft_pkg_remove || { err "卸载 nftables 失败"; return 1; }
  fi
  rm -f "$NFT_MARK"
  if [ $had = 0 ]; then ok "nftables 未安装，已清理规则"; else ok "已卸载 nftables"; fi
}

menu_relay() {
  local c i l p lp dip dp
  while :; do
    screen "端口中转"
    row "nftables" "$(nft_state)"
    row "转发" "$([ "$(ip_forward_get)" = 1 ] && printf '%s已开启%s' "$G" "$N" || echo 未开启)"
    i=0
    if [ -f "$RELAY_CONF" ]; then
      while IFS= read -r l; do
        [ -n "$l" ] || continue
        i=$((i+1))
        read -r p lp dip dp <<<"$l"
        row "$i" "$lp/$p → $dip:$dp"
      done < "$RELAY_CONF"
    fi
    [ $i -gt 0 ] || dim "暂无规则"
    item 1 "添加规则"
    item 2 "删除规则"
    item 3 "重载规则"
    item 4 "清除规则"
    item 5 "卸载 nftables"
    sel c
    case $c in
      1) relay_add ;;
      2) relay_del ;;
      3) nft_apply && ok "已重载" ;;
      4) relay_clear ;;
      5) nft_uninstall ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

menu_guard() {
  local c
  while :; do
    screen "防护与中转"
    row "禁止大陆访问" "$(cn_label)"
    row "防护端口" "$(guard_ports_summary)"
    row "中转规则" "$(relay_count) 条"
    row "nftables" "$(nft_state)"
    item 1 "禁止大陆访问"
    item 2 "端口中转"
    sel c
    case $c in
      1) if cn_enabled; then cn_set 0; else cn_set 1; fi ;;
      2) menu_relay ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 送中检测 ──
CN_UA_CHROME='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
CN_UA_IPHONE='Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1'

curl_err_text() {
  case $1 in
    5) echo 代理错误 ;; 6) echo DNS 解析失败 ;; 7) echo 无法连接 ;; 28) echo 连接超时 ;;
    35) echo TLS 握手失败 ;; 52) echo 空响应 ;; 56) echo 连接被重置 ;; 60) echo 证书校验失败 ;;
    *) echo "curl 错误 $1" ;;
  esac
}

# 抓取出口判定码 → CN_CODE / CN_REASON
cn_fetch() {   # cn_fetch -4|-6 google|meta
  local fam=$1 kind=$2 url resp rc http re ua
  if [ "$kind" = google ]; then
    ua=$CN_UA_CHROME; re='"GL":"[A-Z]{2}"'
    set -- https://www.youtube.com/premium https://www.youtube.com/
  else
    ua=$CN_UA_IPHONE; re='"country_code":"[A-Z]{2}"'
    set -- https://www.instagram.com/accounts/signup/phone/ https://www.instagram.com/
  fi
  CN_CODE=; CN_REASON=
  for url; do
    resp=$(curl -sL --compressed "$fam" --connect-timeout 6 -m 12 -A "$ua" \
      -w '\n__HTTP__%{http_code}' "$url" 2>/dev/null)
    rc=$?
    if [ "$rc" != 0 ]; then CN_REASON=$(curl_err_text "$rc"); continue; fi
    http=${resp##*__HTTP__}
    CN_CODE=$(printf '%s' "$resp" | grep -oE "$re" | head -n 1 | cut -d'"' -f4)
    if [ -n "$CN_CODE" ]; then CN_REASON=; return 0; fi
    CN_REASON="无判定字段(HTTP $http)"
  done
  CN_CODE=
  return 1
}

cn_row() {   # 名称 判定码 失败原因
  if [ -z "$2" ]; then warn "$1: 获取失败${3:+ · $3}"
  elif [ "$2" = CN ]; then err "$1: 送中 · CN"
  else ok "$1: 正常 · $2"; fi
}

menu_check() {
  local t fam g gr m mr
  screen "送中检测"
  choose t "检测出口" "IPv4" "IPv6" || return
  [ "$t" = 1 ] && fam=-4 || fam=-6
  if [ "$fam" = -6 ] && ! has_v6_global; then err "未启用 IPv6"; return; fi
  dim "检测中…"
  cn_fetch "$fam" google; g=$CN_CODE; gr=$CN_REASON
  cn_fetch "$fam" meta;   m=$CN_CODE; mr=$CN_REASON
  cn_row "Google / YouTube" "$g" "$gr"
  cn_row "Meta / Instagram" "$m" "$mr"
  rule
  if [ "$g" = CN ] || [ "$m" = CN ]; then
    local s=
    [ "$g" = CN ] && s="Google 送中"
    [ "$m" = CN ] && s="${s:+$s · }Meta 送中"
    if [ -z "$g" ] || [ -z "$m" ]; then s+=" · 另一项获取失败"; fi
    err "$s"
  elif [ -z "$g" ] || [ -z "$m" ]; then
    warn "部分检测失败"
  else
    ok "均未送中"
  fi
}

# ── 主菜单 ──
menu_main() {
  local c
  while :; do
    BUF=
    screen
    if ! has_inbound; then
      item 1 "新增入站"
      item 2 "服务管理"
      item 3 "更新内核"
      item 4 "送中检测"
      item 5 "防护与中转"
      item 6 "卸载脚本" "$R"
      sel c 退出脚本
      case $c in
        1) menu_add; pause ;;
        2) menu_svc ;;
        3) menu_update; pause ;;
        4) menu_check; pause ;;
        5) menu_guard ;;
        6) menu_uninstall ;;
        0) exit 0 ;;
        *) err "无效" ;;
      esac
      continue
    fi
    item 1 "新增入站"
    item 2 "查看入站"
    item 3 "修改入站"
    item 4 "删除入站"
    item 5 "网络设置"
    item 6 "服务管理"
    item 7 "更新内核"
    item 8 "送中检测"
    item 9 "防护与中转"
    item 10 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_add; pause ;;
      2) menu_list; pause ;;
      3) menu_edit; pause ;;
      4) menu_del; pause ;;
      5) menu_net ;;
      6) menu_svc ;;
      7) menu_update; pause ;;
      8) menu_check; pause ;;
      9) menu_guard ;;
      10) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行: bash shadowsocks.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 Shadowsocks-rust，是否安装?" y || exit 0
  fi
  deps
  ensure_user
  if [ $fresh = 1 ]; then
    core_install || exit 1
    cfg_init
    svc_write
    ok "安装完成"
    inf "尚未新增入站，请从菜单选择「新增入站」"
  else
    cfg_init
    refresh_ver
    svc_write
  fi
  menu_main
}

main "$@"
