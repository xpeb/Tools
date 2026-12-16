#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# mieru.sh · Mieru (mita) 服务端管理脚本 (root)
#
# Debian / Ubuntu (systemd) · Alpine (OpenRC)
# 目录 /usr/local/etc/mita/
# ──────────────────────────────────────────────────────────────

if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive

USR=mita
SVC=mita
DIR=/usr/local/etc/mita
BIN=$DIR/mita
CFG=$DIR/server_config.json
META=$DIR/meta.json
MARK=$DIR/.created
UDS_DIR=/run/mita
LIB_DIR=/var/lib/mita
LOG_FILE=/run/$SVC.log

PM=; INIT=; ARCH=; VER=; IP4=; IP6=; IPDONE=; HRS=; BUF=
DNS_OPTS=(USE_FIRST_IP PREFER_IPv4 PREFER_IPv6 ONLY_IPv4 ONLY_IPv6)

# ── UI ──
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

screen() {
  local w=5 notice=$BUF cnt
  BUF=
  cls
  printf '%sMieru%s' "$B" "$N"
  if [ -n "$VER" ]; then printf ' %sv%s%s' "$D" "$VER" "$N"; w=$((w + 2 + ${#VER})); fi
  if is_up 2>/dev/null; then printf ' %s●%s 运行中' "$G" "$N"
  else printf ' %s○%s 已停止' "$R" "$N"; fi
  w=$((w + 9))
  if [ -f "$CFG" ]; then
    cnt=$(jq -r '(.portBindings|length|tostring) + "/" + (.users|length|tostring)' "$CFG" 2>/dev/null)
    if [ -n "$cnt" ]; then printf ' %s端口/用户 %s%s' "$D" "$cnt" "$N"; w=$((w + 11 + ${#cnt})); fi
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
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    armv7l|armv7*) ARCH=armv7 ;;
    riscv64)       ARCH=riscv64 ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq tar ca-certificates)
  if [ "$PM" = apk ]; then pk+=(libcap-utils); command -v setcap >/dev/null 2>&1 || need=1; fi
  for c in curl jq tar sha256sum od; do command -v "$c" >/dev/null 2>&1 || need=1; done
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败: ${pk[*]}"; exit 1; }
}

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
    if [ "$INIT" = openrc ]; then set_cap; fi
  fi
  return 0
}

# ── 服务 ──
is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet "$SVC" 2>/dev/null
  else rc-service "$SVC" status 2>/dev/null | grep -q started; fi
}

svc() {
  local a=$1
  if [ "$INIT" = systemd ]; then
    case $a in start|restart) systemctl reset-failed "$SVC" >/dev/null 2>&1 || true ;; esac
    systemctl "$a" "$SVC" >/dev/null 2>&1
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
Description=Mieru mita proxy server
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
User=$USR
Group=$USR
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment="MITA_CONFIG_JSON_FILE=$CFG"
Environment="MITA_LOG_NO_TIMESTAMP=true"
ExecStartPre=+/bin/sh -c 'mkdir -p $UDS_DIR $LIB_DIR && chown $USR:$USR $UDS_DIR $LIB_DIR && chmod 775 $UDS_DIR'
ExecStart=$BIN run
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
Nice=-10

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "/etc/systemd/system/$SVC.service"
    systemctl daemon-reload
  else
    cat >"/etc/init.d/$SVC" <<EOF
#!/sbin/openrc-run
description="Mieru mita proxy server"
command="$BIN"
command_args="run"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE"
export MITA_CONFIG_JSON_FILE="$CFG"
export MITA_LOG_NO_TIMESTAMP=true

start_pre() {
  mkdir -p "$UDS_DIR" "$LIB_DIR"
  chown "$USR:$USR" "$UDS_DIR" "$LIB_DIR" 2>/dev/null || true
  chmod 775 "$UDS_DIR"
  : > "$LOG_FILE"
  chown "$USR:$USR" "$LOG_FILE" 2>/dev/null || true
}
EOF
    chmod 755 "/etc/init.d/$SVC"
  fi
  svc enable
}

logs_live() {
  screen "实时日志"
  trap ':' INT
  if [ "$INIT" = systemd ]; then journalctl -u "$SVC" -n 20 -f --no-pager
  else tail -n 20 -f "$LOG_FILE"; fi
  trap on_int INT
}

port_used() {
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

refresh_ver() { VER=$("$BIN" version 2>/dev/null | awk 'NR==1{print $1}' | sed 's/^v//'); }

# 启动/重启并确认代理已监听首个端口
reload() {
  local p proto
  svc restart
  sleep 1
  if ! is_up; then sleep 1; is_up || { err "服务启动失败，请查看日志"; return 1; }; fi
  p=$(jq -r '.portBindings[0] | if .port then (.port|tostring) else (.portRange|split("-")[0]) end' "$CFG" 2>/dev/null)
  proto=$(jq -r '.portBindings[0].protocol // "TCP"' "$CFG" 2>/dev/null | tr 'A-Z' 'a-z')
  if [ -n "$p" ]; then
    if ! port_used "$p" "$proto"; then
      sleep 1
      if ! port_used "$p" "$proto"; then err "代理未监听端口 $p/$proto"; return 1; fi
    fi
  fi
  ok "运行中"
}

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

# ── 元数据与配置 ──
meta_get() { [ -f "$META" ] && jq -r --arg k "$1" 'if has($k) then (.[$k] | tostring) else "" end' "$META" 2>/dev/null; }
meta_update() { if jq "$@" "$META" >"$META.tmp" 2>/dev/null; then mv -f "$META.tmp" "$META"; chmod 600 "$META"; else rm -f "$META.tmp"; return 1; fi; }

gen_pass() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

valid_user_name() { local _n="${1:-}"; [ -n "$_n" ] || return 1; [ "$(printf '%s' "$_n" | wc -c | tr -d ' ')" -le 64 ]; }

ask_user_pass() {
  local _v=$1 _def _p _bytes
  _def=$(gen_pass)
  while :; do
    ask _p "密码${D}(回车随机，0=返回)${N}" "$_def"
    [ "$_p" = 0 ] && return 1
    [ -n "$_p" ] || continue
    _bytes=$(printf '%s' "$_p" | wc -c | tr -d ' ')
    [ "$_bytes" -le 64 ] || { bad "密码不能超过 64 字节"; continue; }
    printf -v "$_v" '%s' "$_p"; return 0
  done
}

# 端口规格 "PORT" 或 "START-END" → 输出 "START END"
spec_bounds() {
  local s=$1 a b
  [[ $s =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || return 1
  if [[ $s == *-* ]]; then a=${s%-*}; b=${s#*-}; else a=$s; b=$s; fi
  a=$((10#$a)); b=$((10#$b))
  [ "$a" -ge 1025 ] && [ "$a" -le 65535 ] && [ "$b" -ge 1025 ] && [ "$b" -le 65535 ] && [ "$a" -le "$b" ] || return 1
  printf '%s %s\n' "$a" "$b"
}

# 配置内端口冲突: binding_conflict 协议 START END [忽略索引]
binding_conflict() {
  local proto=$1 s=$2 e=$3 ignore=${4:-} idx pr ps pe
  while IFS=$'\t' read -r idx pr ps pe; do
    [ -n "$idx" ] || continue
    [ "$idx" = "$ignore" ] && continue
    [ "$pr" = "$proto" ] || continue
    if [ "$s" -le "$pe" ] && [ "$ps" -le "$e" ]; then return 0; fi
  done < <(jq -r '.portBindings|to_entries[]|[
      (.key|tostring),
      (.value.protocol // "TCP"),
      (if .value.port then (.value.port|tostring) else (.value.portRange|split("-")[0]) end),
      (if .value.port then (.value.port|tostring) else (.value.portRange|split("-")[1]) end)
    ]|@tsv' "$CFG" 2>/dev/null)
  return 1
}

cfg_init() {
  mkdir -p "$DIR"
  [ -f "$META" ] || echo '{}' >"$META"
  if [ ! -f "$CFG" ] || ! jq -e 'type=="object" and (.portBindings|type)=="array" and (.users|type)=="array"' "$CFG" >/dev/null 2>&1; then
    local pw
    pw=$(gen_pass)
    jq -n --arg pw "$pw" '{
      portBindings:[{port:8964,protocol:"TCP"},{port:8965,protocol:"UDP"}],
      users:[{name:"mieru",password:$pw}],
      loggingLevel:"INFO",
      mtu:1400,
      dns:{dualStack:"PREFER_IPv4"}
    }' >"$CFG"
  fi
  fix_perms
}

cfg_commit() {
  local new=$1 tmp=$DIR/.new.json old
  printf '%s\n' "$new" | jq . >"$tmp" 2>/dev/null || { err "配置 JSON 无效"; rm -f "$tmp"; return 1; }
  if [ ! -s "$tmp" ] || ! jq -e 'type=="object" and (.portBindings|type)=="array" and (.users|type)=="array"' "$tmp" >/dev/null 2>&1; then
    err "配置 JSON 无效"; rm -f "$tmp"; return 1
  fi
  old=$(cat "$CFG" 2>/dev/null)
  mv -f "$tmp" "$CFG" || { err "写入配置失败"; rm -f "$tmp"; return 1; }
  fix_perms
  if reload; then return 0; fi
  err "配置应用失败，已回滚"
  [ -n "$old" ] && printf '%s\n' "$old" >"$CFG"
  fix_perms
  svc restart >/dev/null 2>&1
  sleep 1
  return 1
}

# ── 内核安装/更新 ──
latest_ver() {
  local tag
  tag=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' \
    https://github.com/enfein/mieru/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $tag =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

core_install() {
  local ver=${1:-} tmp asset url want got f
  [ -n "$ver" ] || ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  asset="mita_${ver}_linux_${ARCH}.tar.gz"
  url="https://github.com/enfein/mieru/releases/download/v$ver/$asset"
  tmp=$(mktemp -d)
  dim "下载 mita v$ver ($ARCH)…"
  if ! curl -fsSL -m180 -o "$tmp/$asset" "$url" 2>/dev/null; then
    rm -rf "$tmp"; err "下载失败"; return 1
  fi
  want=$(curl -fsSL -m30 "$url.sha256.txt" 2>/dev/null | awk '{print $1; exit}')
  if [ -z "$want" ]; then rm -rf "$tmp"; err "未找到官方 SHA256"; return 1; fi
  got=$(sha256sum "$tmp/$asset" | awk '{print $1}')
  if [ "$got" != "$want" ]; then rm -rf "$tmp"; err "SHA256 校验失败"; return 1; fi
  mkdir -p "$tmp/x"
  if ! tar -xzf "$tmp/$asset" -C "$tmp/x" 2>/dev/null; then rm -rf "$tmp"; err "解压失败"; return 1; fi
  f=$(find "$tmp/x" -type f -name mita | head -n 1)
  [ -n "$f" ] || { rm -rf "$tmp"; err "未找到 mita 二进制"; return 1; }
  chmod +x "$f"
  if ! "$f" version >/dev/null 2>&1; then rm -rf "$tmp"; err "二进制无法运行"; return 1; fi
  if ! install -m 755 "$f" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    rm -rf "$tmp" "$BIN.new"; err "安装失败"; return 1
  fi
  rm -rf "$tmp"
  fix_perms; refresh_ver
  ok "已安装 v$VER"
}

# ── 分享链接（mierus:// 简版链接） ──
pick_user() {
  local n c name
  n=$(jq -r '.users|length' "$CFG" 2>/dev/null || echo 0)
  if [ "${n:-0}" -eq 0 ]; then err "暂无用户，请先添加用户"; return 1; fi
  if [ "$n" -eq 1 ]; then
    jq -r '.users[0].name' "$CFG"
    return 0
  fi
  item 0 "返回"
  jq -r '.users|to_entries[]|"\(.key+1)\t\(.value.name)"' "$CFG" | while IFS=$'\t' read -r i name; do item "$i" "$name"; done
  ask c "选择用户序号" ""
  [[ $c =~ ^[0-9]{1,4}$ ]] || return 1
  c=$((10#$c)); [ "$c" -ge 1 ] && [ "$c" -le "$n" ] || return 1
  jq -r --argjson i "$((c - 1))" '.users[$i].name // empty' "$CFG"
}

show_link() {
  local uname pw ch hosts=() h q uh mode mtu v proto s
  screen "分享链接"
  uname=$(pick_user) || return 1
  [ -n "$uname" ] || return 1
  pw=$(jq -r --arg n "$uname" '.users[]|select(.name==$n)|.password' "$CFG")
  mtu=$(jq -r '.mtu // 1400' "$CFG")
  kv 用户 "$uname"
  kv MTU "$mtu"
  kv 端口 "$(jq -r '[.portBindings[]|((if .port then (.port|tostring) else .portRange end) + "/" + (.protocol // "TCP"))]|join(", ")' "$CFG")"
  rule
  q="profile=default&mtu=$mtu&multiplexing=MULTIPLEXING_HIGH&handshake-mode=HANDSHAKE_STANDARD"
  while IFS=$'\t' read -r proto v; do
    [ -n "$proto" ] || continue
    q+="&port=$(urlenc "$v")&protocol=$(urlenc "$proto")"
  done < <(jq -r '.portBindings[]|[(.protocol // "TCP"), (if .port then (.port|tostring) else .portRange end)]|@tsv' "$CFG")

  ch=$(meta_get share_host)
  if [ -n "$ch" ]; then
    hosts=("$ch")
  else
    mode=$(jq -r '.listenIPAddress // empty' "$CFG")
    if [ -n "$mode" ] && [ "$mode" != "0.0.0.0" ] && [ "$mode" != "::" ]; then
      hosts=("$mode")
    else
      get_ip
      [ -n "$IP4" ] && hosts+=("$IP4")
      [ -n "$IP6" ] && hosts+=("$IP6")
      [ ${#hosts[@]} -gt 0 ] || hosts=("YOUR_IP")
    fi
  fi
  for h in "${hosts[@]}"; do
    uh=$h; [[ $h == *:* ]] && uh="[$h]"
    say "mierus://$(urlenc "$uname"):$(urlenc "$pw")@$uh?$q"
  done
  inf "请放行上述端口（TCP/UDP 按端口列表）"
}

valid_ip() {
  local ip=$1 o
  if [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    IFS=. read -ra o <<<"$ip"
    for x in "${o[@]}"; do [ "$((10#$x))" -le 255 ] || return 1; done
    return 0
  fi
  [[ $ip =~ ^[0-9a-fA-F:]+$ && $ip == *:* ]]
}

# ── 用户管理 ──
ask_user_index() {
  local n idx
  n=$(jq '.users|length' "$CFG" 2>/dev/null || echo 0)
  [ "${n:-0}" -gt 0 ] || { err "暂无用户"; return 1; }
  ask idx "用户序号${D}(0=返回)${N}" 0
  [[ $idx =~ ^[0-9]{1,4}$ ]] || return 1
  idx=$((10#$idx)); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || return 1
  printf -v "$1" '%s' "$idx"
}

menu_users() {
  local c n new uidx name np
  while :; do
    screen "用户管理"
    n=$(jq '.users|length' "$CFG" 2>/dev/null || echo 0)
    if [ "${n:-0}" -eq 0 ]; then dim "暂无用户"; else
      jq -r '.users|to_entries[]|"\(.key+1)\t\(.value.name)"' "$CFG" | while IFS=$'\t' read -r i name; do printf '%-3s %s\n' "$i" "$name"; done
    fi
    item 1 "新增用户"
    item 2 "删除用户"
    item 3 "重置密码"
    sel c
    case $c in
      1)
        ask name "用户名${D}(q=返回)${N}" "user$((n + 1))"
        is_q "$name" && continue
        valid_user_name "$name" || { err "用户名无效 (1-64 字节)"; continue; }
        if jq -e --arg n "$name" '.users|any(.name==$n)' "$CFG" >/dev/null 2>&1; then
          err "用户已存在"; continue
        fi
        ask_user_pass np || continue
        new=$(jq --arg n "$name" --arg p "$np" '.users += [{name:$n,password:$p}]' "$CFG")
        cfg_commit "$new" && ok "已添加用户 $name"
        ;;
      2)
        if [ "${n:-0}" -le 1 ]; then err "至少保留一个用户"; continue; fi
        ask_user_index uidx || continue
        name=$(jq -r --argjson i "$((uidx - 1))" '.users[$i].name' "$CFG")
        yn "确认删除用户 $name?" n || continue
        new=$(jq --argjson i "$((uidx - 1))" 'del(.users[$i])' "$CFG")
        cfg_commit "$new" && ok "已删除用户 $name"
        ;;
      3)
        ask_user_index uidx || continue
        name=$(jq -r --argjson i "$((uidx - 1))" '.users[$i].name' "$CFG")
        ask_user_pass np || continue
        new=$(jq --argjson i "$((uidx - 1))" --arg p "$np" '.users[$i].password=$p' "$CFG")
        cfg_commit "$new" && ok "已重置 $name 的密码"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 端口管理 ──
menu_ports() {
  local c proto spec bounds s e new idx n
  while :; do
    screen "端口管理"
    n=$(jq '.portBindings|length' "$CFG" 2>/dev/null || echo 0)
    if [ "${n:-0}" -eq 0 ]; then dim "暂无端口绑定"; else
      jq -r '.portBindings|to_entries[]|[
        (.key+1|tostring), (.value.protocol // "TCP"),
        (if .value.port then (.value.port|tostring) else .value.portRange end)
      ]|@tsv' "$CFG" | while IFS=$'\t' read -r i proto spec; do printf '%-3s %-4s %s\n' "$i" "$proto" "$spec"; done
    fi
    item 1 "新增端口"
    item 2 "删除端口"
    sel c
    case $c in
      1)
        choose proto "协议" "TCP" "UDP" || continue
        case $proto in 1) proto=TCP ;; *) proto=UDP ;; esac
        ask spec "端口/范围${D}(1025-65535，如 8964 或 20000-20010，q=返回)${N}" ""
        is_q "$spec" && continue
        bounds=$(spec_bounds "$spec") || { err "端口格式无效"; continue; }
        read -r s e <<<"$bounds"
        if binding_conflict "$proto" "$s" "$e"; then err "与现有端口冲突"; continue; fi
        if [ "$s" = "$e" ]; then
          if port_used "$s" "$(printf '%s' "$proto" | tr 'A-Z' 'a-z')"; then err "系统端口 $s 已占用"; continue; fi
          new=$(jq --arg p "$proto" --argjson n "$s" '.portBindings += [{port:$n,protocol:$p}]' "$CFG")
        else
          new=$(jq --arg p "$proto" --arg r "$s-$e" '.portBindings += [{portRange:$r,protocol:$p}]' "$CFG")
        fi
        cfg_commit "$new" && ok "已添加端口 $proto $spec"
        ;;
      2)
        if [ "${n:-0}" -le 1 ]; then err "至少保留一个端口"; continue; fi
        ask idx "端口序号${D}(0=返回)${N}" 0
        [[ $idx =~ ^[0-9]{1,4}$ ]] || continue
        idx=$((10#$idx)); [ "$idx" -ge 1 ] && [ "$idx" -le "$n" ] || continue
        new=$(jq --argjson i "$((idx - 1))" 'del(.portBindings[$i])' "$CFG")
        cfg_commit "$new" && ok "已删除端口"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 设置 ──
menu_settings() {
  local c v old h new global_opt
  while :; do
    screen "设置"
    row "MTU" "$(jq -r '.mtu // 1400' "$CFG")"
    row "DNS 策略" "$(jq -r '.dns.dualStack // "USE_FIRST_IP"' "$CFG")"
    old=$(jq -r '.listenIPAddress // empty' "$CFG")
    row "监听 IP" "${old:-全部}"
    h=$(meta_get share_host)
    row "分享主机" "${h:-自动}"
    row "日志级别" "$(jq -r '.loggingLevel // "INFO"' "$CFG")"
    item 1 "修改 MTU"
    item 2 "DNS 策略"
    item 3 "监听 IP"
    item 4 "分享主机"
    item 5 "日志级别"
    sel c
    case $c in
      1)
        v=$(jq -r '.mtu // 1400' "$CFG")
        ask v "MTU${D}(1280-1500，当前 $v，q=返回)${N}" "$v"
        is_q "$v" && continue
        if ! [[ $v =~ ^[0-9]{4}$ ]] || [ "$((10#$v))" -lt 1280 ] || [ "$((10#$v))" -gt 1500 ]; then
          err "MTU 范围 1280-1500"; continue
        fi
        new=$(jq --argjson m "$((10#$v))" '.mtu=$m' "$CFG")
        cfg_commit "$new" && ok "MTU: $((10#$v))"
        ;;
      2)
        choose v "DNS 策略" "USE_FIRST_IP" "PREFER_IPv4" "PREFER_IPv6" "ONLY_IPv4" "ONLY_IPv6" || continue
        global_opt=${DNS_OPTS[$((v - 1))]}
        new=$(jq --arg v "$global_opt" '.dns = ((.dns // {}) + {dualStack:$v})' "$CFG")
        cfg_commit "$new" && ok "DNS 策略: $global_opt"
        ;;
      3)
        old=$(jq -r '.listenIPAddress // empty' "$CFG")
        ask h "监听 IP${D}(空/- 全部，q=返回)${N}" "$old"
        is_q "$h" && continue
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          new=$(jq 'del(.listenIPAddress)' "$CFG")
          cfg_commit "$new" && ok "监听 IP: 全部"
        elif valid_ip "$h"; then
          new=$(jq --arg ip "$h" '.listenIPAddress=$ip' "$CFG")
          cfg_commit "$new" && ok "监听 IP: $h"
        else
          err "IP 地址无效"
        fi
        ;;
      4)
        ask h "分享主机${D}(- 自动，q=返回)${N}" "$(meta_get share_host)"
        is_q "$h" && continue
        old=$(meta_get share_host)
        [ "$h" = "$old" ] && continue
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          meta_update 'del(.share_host)' && ok "分享主机: 自动"
        elif [[ $h =~ ^[A-Za-z0-9._:-]+$ ]]; then
          meta_update --arg h "$h" '.share_host=$h' && ok "分享主机: $h"
        else
          err "主机名无效"
        fi
        ;;
      5)
        choose v "日志级别" "INFO" "DEBUG" "WARN" "ERROR" || continue
        case $v in 1) v=INFO ;; 2) v=DEBUG ;; 3) v=WARN ;; *) v=ERROR ;; esac
        new=$(jq --arg v "$v" '.loggingLevel=$v' "$CFG")
        cfg_commit "$new" && ok "日志级别: $v"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 服务/更新/卸载 ──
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
      1) reload ;;
      2) svc stop; ok "已停止" ;;
      3) reload ;;
      4) logs_live ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

menu_update() {
  local ver
  screen "更新内核"
  ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  refresh_ver
  if [ "$VER" = "$ver" ]; then ok "已是最新 v$VER"; return 0; fi
  dim "v${VER:-?} → v$ver"
  core_install "$ver" || return 1
  svc_write
  reload
}

menu_uninstall() {
  local rmuser=0 rmgroup=0 left=0 p
  screen "卸载脚本"
  yn "确认卸载全部数据?" n || return
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  svc stop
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
  rm -rf "$DIR"  "$UDS_DIR" "$LIB_DIR"
  if [ $rmuser = 1 ]; then
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
    if id "$USR" >/dev/null 2>&1; then sleep 1; if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi; fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  for p in "/etc/systemd/system/$SVC.service" "/etc/init.d/$SVC" "$DIR"  "$UDS_DIR" "$LIB_DIR" "/run/$SVC.pid" "$LOG_FILE"; do
    [ -e "$p" ] && { warn "残留: $p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户: $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组: $USR"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; else err "有残留，请检查"; fi
  exit 0
}

menu_main() {
  local c
  while :; do
    BUF=
    screen
    item 1 "用户管理"
    item 2 "端口管理"
    item 3 "系统设置"
    item 4 "分享链接"
    item 5 "服务管理"
    item 6 "更新内核"
    item 7 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_users ;;
      2) menu_ports ;;
      3) menu_settings ;;
      4) show_link; pause ;;
      5) menu_svc ;;
      6) menu_update; pause ;;
      7) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行: bash mieru.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 Mieru (mita)，是否安装?" y || exit 0
  fi
  deps
  ensure_user
  if [ $fresh = 1 ]; then
    core_install || exit 1
    cfg_init
    svc_write
    ok "安装完成"
    reload || warn "服务启动失败，请检查日志"
  else
    cfg_init
    refresh_ver
  fi
  menu_main
}

main "$@"
