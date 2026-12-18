#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# snell.sh · Snell Server 管理脚本 (root)
#
# Snell v6 / v5 · PSK/mode/DNS/egress-interface · systemd/OpenRC
# 目录 /usr/local/etc/snell/
# 官方下载 https://dl.nssurge.com/snell/ (二进制依赖 glibc)
# Alpine 用 gcompat；v5 官方包为 UPX 压缩，安装时自动解包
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
USR=snell
SVC=snell
DIR=/usr/local/etc/snell
BIN=$DIR/snell-server
CFG=$DIR/snell-server.conf
META=$DIR/meta.json
MARK=$DIR/.created           # 脚本创建的用户/组标记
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
DEFAULT_PORT=6160
VER6=6.0.0                   # 最新 v6 (beta)，默认
VER5=5.0.1                   # 稳定 v5

PM=; INIT=; ARCH=; IP4=; IP6=; IPDONE=; HRS=; BUF=
VER=; LISTEN=; PSK=; MODE=; DNS=; DIP=; EGRESS=; LMODE=; PORT=

# ── UI ──
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; D=$'\e[2m'; B=$'\e[1m'; N=$'\e[0m'
else
  R=; G=; Y=; C=; D=; B=; N=
fi

cls()  { printf '\033[H\033[2J'; }
mkhr() { local i; HRS=; for ((i=0; i<$1; i++)); do HRS+=─; done; }
hr()   { printf '%s%s%s\n' "$D" "$HRS" "$N"; }
# 结果暂存，下次清屏显示
say()  { printf '%s\n' "$*"; BUF+="$*"$'\n'; }
rule() { say "$D$HRS$N"; }
ok()   { say "$G✓$N $*"; }
err()  { say "$R✗$N $*"; }
warn() { say "$Y!$N $*"; }
dim()  { printf '%s%s%s\n' "$D" "$*" "$N"; }   # 过程提示（不入结果区）
inf()  { say "$(dim "$@")"; }
row()  { printf '%s%s%s: %s\n' "$D" "$1" "$N" "$2"; }   # 键值行（不入结果区）
kv()   { say "$(row "$@")"; }                            # 同上，入结果区
bad()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }   # 校验提示（不入结果区）
on_int() { echo; exit 0; }

# 菜单项: item 序号 名称 [颜色]
item() {
  if [ -n "${3:-}" ]; then printf '%s%s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

# 输入: ask 变量 提示 [默认]
ask() {
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || { echo; exit 0; }
  printf -v "$1" '%s' "${_r:-$_d}"
}

# 确认: yn 提示 [y|n]
yn() {
  local d=${2:-y} r h
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || exit 0
  r=${r:-$d}; [[ $r == [Yy]* ]]
}

# 选择: choose 变量 标题 选项... (0 返回)
choose() {
  local __v=$1 __t=$2 __i=1 __c __o; shift 2
  dim "$__t"
  for __o in "$@"; do item "$__i" "$__o"; __i=$((__i+1)); done
  item 0 "返回"
  while :; do
    ask __c "选择" 0
    if ! [[ $__c =~ ^[0-9]{1,4}$ ]]; then bad "无效"; continue; fi
    __c=$((10#$__c))                       # 避免八进制
    if [ "$__c" -gt "$#" ]; then bad "无效"; continue; fi
    [ "$__c" -eq 0 ] && return 1
    printf -v "$__v" '%s' "$__c"; return 0
  done
}

# 页脚输入: sel 变量 [末项]
sel() { item 0 "${2:-返回}"; ask "$1" "选择" 0; }

# 页头: screen [标题]
# 显示上次结果 (BUF)
screen() {
  local w=5 cnt notice=$BUF
  BUF=
  cls
  printf '%sSnell%s' "$B" "$N"
  if [ -n "$VER" ]; then printf ' %sv%s%s' "$D" "$VER" "$N"; w=$((w + 2 + ${#VER})); fi
  if is_up; then printf ' %s●%s 运行中' "$G" "$N"; else printf ' %s○%s 已停止' "$R" "$N"; fi
  w=$((w + 9))
  if [ -f "$CFG" ]; then
    cnt=$(conf_get listen | sed 's/.*://')
    if [ -n "$cnt" ]; then printf ' %s端口 %s%s' "$D" "$cnt" "$N"; w=$((w + 6 + ${#cnt})); fi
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
    command -v rc-service >/dev/null 2>&1 || { err "缺少 OpenRC"; exit 1; }
    INIT=openrc
  else
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then INIT=systemd
    else err "缺少 systemd"; exit 1; fi
  fi
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    i386|i686)     ARCH=i386 ;;
    aarch64|arm64) ARCH=aarch64 ;;
    armv7l|armv7)  ARCH=armv7l ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

# 安装依赖: pkg 包名...
pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq unzip openssl ca-certificates iproute2)
  for c in curl jq unzip openssl; do command -v "$c" >/dev/null 2>&1 || need=1; done
  ip -V 2>&1 | grep -q iproute2 || need=1      # busybox ip 不支持 route get
  if [ "$PM" = apt ]; then
    pk+=(libstdc++6 upx-ucl)                   # Snell 二进制依赖 / UPX 解包
    command -v upx >/dev/null 2>&1 || need=1
  else
    pk+=(gcompat libstdc++ libgcc upx)         # glibc 兼容层 / UPX 解包
    apk info -e gcompat >/dev/null 2>&1 || need=1
    command -v upx >/dev/null 2>&1 || need=1
    pk+=(libcap-utils)
    command -v setcap >/dev/null 2>&1 || need=1
  fi
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败: ${pk[*]}"; exit 1; }
}

# /proc 大小恒为 0，按内容判断
has_v6_global() { awk '$4=="00"{f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null; }

# 公网 IP → IP4 / IP6
# 探测公网 IP: pub_ip 4|6 正则 URL...
pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { echo "$ip"; return 0; }
  done
  return 1
}
get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  has_v6_global && IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  IPDONE=1
}

# 版本: v6.0.0 / v5.0.1
parse_ver() { awk '{for(i=1;i<=NF;i++) if($i ~ /^v[0-9]+\.[0-9]+/){sub(/^v/,"",$i); print $i; exit}}'; }
refresh_ver() { VER=$("$BIN" -v 2>&1 | parse_ver); }
is_v6() { [ "${VER%%.*}" -ge 6 ] 2>/dev/null; }

# ── 用户/权限 ──
# 创建系统用户并记录标记
ensure_user() {
  local made_user=0 made_group=0 parent=${DIR%/*}
  [ -d "$parent" ] || install -d -m 755 "$parent"   # umask 077 下需显式 755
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

# 配置归 root:$USR (组只读)；meta 仅 root
fix_perms() {
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" 2>/dev/null; chmod 750 "$DIR" 2>/dev/null
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
  # chown 会清除 capability，仅属主不符时执行
  if [ -f "$BIN" ]; then
    [ "$(stat -c %U:%G "$BIN")" = root:root ] || chown root:root "$BIN"
    chmod 755 "$BIN"
  fi
  set_cap
}

# OpenRC 由 start-stop-daemon（init 脚本 --capabilities）注入 ambient caps。
# Snell 为 glibc 动态二进制，经 gcompat 解释器加载；给文件本身 setcap
# 反而会与 gcompat 冲突导致 capabilities 失效（低端口 / egress-interface
# 报 permission denied）。因此这里只需清除可能残留的文件 capabilities。
set_cap() {
  [ "$INIT" = openrc ] || return 0
  [ -f "$BIN" ] || return 0
  command -v setcap >/dev/null 2>&1 || return 0
  [ -n "$(getcap "$BIN" 2>/dev/null)" ] || return 0
  setcap -r "$BIN" 2>/dev/null || true
}

# ── 服务 ──
svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=Snell Server
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
ExecStart=$BIN -c $CFG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 /etc/systemd/system/$SVC.service
    systemctl daemon-reload
  else
    local capargs=
    if start-stop-daemon --help 2>&1 | grep -q -- '--capabilities'; then
      capargs="--capabilities ^cap_net_bind_service,^cap_net_admin,^cap_net_raw"
    fi
    cat >/etc/init.d/$SVC <<EOF
#!/sbin/openrc-run
name="$SVC"
description="Snell Server"
command="$BIN"
command_args="-c $CFG"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE $capargs"
rc_ulimit="-n 1048576"

start_pre() {
	: > "$LOG_FILE"
	chown "$USR:$USR" "$LOG_FILE" 2>/dev/null
	chmod 600 "$LOG_FILE"
}

depend() {
	need net
	after firewall
}
EOF
    chmod 755 /etc/init.d/$SVC
  fi
}

svc() {   # svc start|stop|restart (静默)
  if [ "$INIT" = systemd ]; then systemctl "$1" $SVC; else rc-service $SVC "$1"; fi >/dev/null 2>&1
}

svc_enable() {
  if [ "$INIT" = systemd ]; then systemctl enable $SVC >/dev/null 2>&1
  else rc-update add $SVC default >/dev/null 2>&1; fi
}

svc_disable() {
  if [ "$INIT" = systemd ]; then systemctl disable $SVC >/dev/null 2>&1
  else rc-update del $SVC default >/dev/null 2>&1; fi
}

is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet $SVC 2>/dev/null
  else rc-service $SVC status 2>/dev/null | grep -q started; fi
}

# 实时日志 (Ctrl-C 返回)
logs_live() {
  dim "日志中，Ctrl-C 返回"
  trap ':' INT
  if [ "$INIT" = systemd ]; then
    journalctl -u "$SVC" -n 20 -f --no-pager
  else
    touch "$LOG_FILE"
    tail -n 20 -f "$LOG_FILE"
  fi
  trap on_int INT
}

# 重启并确认状态
reload() {
  if ! has_cfg; then
    if [ "${1:-}" = start ]; then err "尚未新增入站，无法启动"; return 1; fi
    svc stop; svc_disable; guard_refresh; inf "尚未新增入站"; return 0
  fi
  svc_enable
  svc restart
  sleep 2
  if is_up; then guard_refresh; ok "运行中"; else err "启动失败，请查看日志"; return 1; fi
}

# ── 安装 / 内核 ──
# 下载并校验: snell_fetch 版本 目录
snell_fetch() {
  local v=$1 dir=$2 url got bin
  if [ "$v" = "$VER6" ] && [ "$ARCH" = armv7l ]; then err "v$v 不支持 armv7l"; return 1; fi
  url=https://dl.nssurge.com/snell/snell-server-v$v-linux-$ARCH.zip
  curl -fsSL -m300 -o "$dir/s.zip" "$url" || { err "下载失败"; return 1; }
  unzip -tq "$dir/s.zip" >/dev/null 2>&1 || { err "压缩包损坏"; return 1; }
  unzip -q -o "$dir/s.zip" -d "$dir/s" || { err "解压失败"; return 1; }
  bin=$dir/s/snell-server
  [ -f "$bin" ] || { err "压缩包内容异常"; return 1; }
  # v5 官方二进制为 UPX 压缩的 glibc static-pie，Alpine(musl) 无法直接执行
  # 解包为标准动态 ELF 后 gcompat 即可运行
  if command -v upx >/dev/null 2>&1 && upx -t "$bin" >/dev/null 2>&1; then
    dim "解包 UPX …"
    upx -d -q "$bin" >/dev/null 2>&1 || { err "UPX 解包失败"; return 1; }
  fi
  chmod +x "$bin"
  got=$("$bin" -v 2>&1 | parse_ver)
  [ "$got" = "$v" ] || { err "二进制版本不匹配: ${got:-无法运行}"; return 1; }
}

# 安装内核: snell_install 版本
snell_install() {
  local v=$1 tmp rc=1
  [ -n "$v" ] || { err "版本为空"; return 1; }
  dim "下载 Snell v$v …"
  tmp=$(mktemp -d)
  if snell_fetch "$v" "$tmp"; then
    if install -m 755 "$tmp/s/snell-server" "$BIN.new" && mv -f "$BIN.new" "$BIN"; then rc=0; else err "安装失败"; fi
  fi
  rm -rf "$tmp" "$BIN.new"
  [ $rc = 0 ] || return 1
  fix_perms; refresh_ver
  ok "已安装 v$VER"
}

# ── 配置 (snell-server.conf) ──
meta_get() { jq -r --arg k "$1" '.[$k] // empty' "$META" 2>/dev/null; }
has_cfg() { [ -f "$CFG" ]; }
need_cfg() { has_cfg || { err "尚未新增入站，请先选择「新增入站」"; return 1; }; }
meta_set() {
  [ -f "$META" ] || echo '{}' >"$META"
  if jq --arg k "$1" --arg v "$2" '.[$k]=$v' "$META" >"$META.tmp"; then mv -f "$META.tmp" "$META"
  else rm -f "$META.tmp"; return 1; fi
}

conf_get() {   # 读取 [snell-server] 键值
  [ -f "$CFG" ] || return 0
  awk -F= -v k="$1" '
    /^\[/ { s = ($0 ~ /^\[snell-server\]/); next }
    s { key=$1; gsub(/^[ \t]+|[ \t]+$/, "", key)
        if (key==k) { v=$0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t\r]+$/, "", v); print v; exit } }
  ' "$CFG"
}

cfg_load() {
  LISTEN=$(conf_get listen); PSK=$(conf_get psk); MODE=$(conf_get mode)
  DNS=$(conf_get dns); DIP=$(conf_get dns-ip-preference); EGRESS=$(conf_get egress-interface)
  local first m
  [ -n "$LISTEN" ] || LISTEN=0.0.0.0:$DEFAULT_PORT
  first=${LISTEN%%,*}
  PORT=${first##*:}
  [[ $PORT =~ ^[0-9]+$ ]] || PORT=$DEFAULT_PORT
  m=$(meta_get _listen)
  if [ -n "$m" ]; then LMODE=$m
  elif [[ $LISTEN == *0.0.0.0:* && $LISTEN == *'[::]:'* ]]; then LMODE=dual
  elif [[ $LISTEN == *'[::]:'* ]]; then LMODE=v6
  elif [[ $LISTEN == *0.0.0.0:* || $first =~ ^[0-9.]+:[0-9]+$ ]]; then LMODE=v4
  else LMODE=dual; fi
  [ -n "$MODE" ] || MODE=default
  if [ -z "$DIP" ] && [ "$(conf_get ipv6)" = false ]; then DIP=ipv4-only; fi
  [ -n "$DIP" ] || DIP=default
}

listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac; }

# 按版本生成 listen: listen_value 模式 端口
listen_value() {
  local mode=$1 p=$2
  if is_v6; then
    case $mode in
      v4) echo "0.0.0.0:$p" ;;
      v6) echo "[::]:$p" ;;
      *) if has_v6_global; then echo "0.0.0.0:$p,[::]:$p"; else echo "0.0.0.0:$p"; fi ;;
    esac
  else
    case $mode in
      v4) echo "0.0.0.0:$p" ;;
      v6) echo "[::]:$p" ;;
      *) if has_v6_global; then echo "[::]:$p"; else echo "0.0.0.0:$p"; fi ;;
    esac
  fi
}

cfg_save() {
  local tmp=$CFG.tmp
  {
    printf '[snell-server]\n'
    printf 'listen = %s\n' "$LISTEN"
    printf 'psk = %s\n' "$PSK"
    if is_v6; then
      printf 'mode = %s\n' "${MODE:-default}"
    fi
    if [ -n "$DNS" ]; then printf 'dns = %s\n' "$DNS"; fi
    if is_v6; then
      printf 'dns-ip-preference = %s\n' "${DIP:-default}"
    else
      case $DIP in ipv4-only) printf 'ipv6 = false\n' ;; *) printf 'ipv6 = true\n' ;; esac
    fi
    if [ -n "$EGRESS" ]; then printf 'egress-interface = %s\n' "$EGRESS"; fi
  } >"$tmp" || { rm -f "$tmp"; err "配置写入失败"; return 1; }
  mv -f "$tmp" "$CFG" || { rm -f "$tmp"; err "配置保存失败"; return 1; }
  fix_perms
  return 0
}

cfg_init() {
  mkdir -p "$DIR"
  rm -f "$DIR/new.json" "$DIR/.new.json" "$DIR/.meta.new.json" "$DIR/.config.new.yaml" "$CFG.tmp" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

# ── 校验 ──
valid_psk() { local s=$1; [ ${#s} -ge 12 ] && [ ${#s} -le 255 ] && [[ $s != *[[:space:]]* ]]; }
valid_ip4() {
  local IFS=. o
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $1; do [ "$((10#$o))" -le 255 ] || return 1; done
}
valid_ip6() { [[ $1 == *:* && $1 =~ ^[0-9A-Fa-f:.]+$ ]] && [[ $1 =~ [0-9A-Fa-f] ]]; }
valid_ip() { valid_ip4 "$1" || valid_ip6 "$1"; }
valid_dns() {
  local list=$1 s IFS=,
  [ -z "$list" ] && return 0
  for s in $list; do
    s=${s// /}
    [ -z "$s" ] && return 1
    valid_ip "$s" || return 1
  done
}
valid_iface() { [[ $1 =~ ^[A-Za-z0-9._:-]{1,15}$ ]] && ip link show dev "$1" >/dev/null 2>&1; }

# ── 端口 ──
port_used() {   # port_used 端口 [tcp|udp]
  local h; h=$(printf ':%04X' "$1")
  if [ "${2:-tcp}" = udp ]; then
    cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$h" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
  else
    cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$h" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
  fi
}

port_busy() {   # 返回 0=占用；$2 非空则静默
  local p=$1 q=${2:-}
  if port_used "$p" tcp; then [ -n "$q" ] || bad "TCP $p 已占用"; return 0; fi
  # v5 的 QUIC Proxy 同时监听 UDP
  if ! is_v6 && port_used "$p" udp; then [ -n "$q" ] || bad "UDP $p 已占用"; return 0; fi
  return 1
}

# 询问端口: ask_port 变量 默认端口 (占用则随机；0 返回)
ask_port() {
  local p d=$2
  while port_busy "$d" q; do d=$(( RANDOM % 50000 + 10000 )); done
  while :; do
    ask p "端口${D}(TCP，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    port_busy "$p" && continue
    printf -v "$1" '%s' "$p"; return 0
  done
}

ask_new_port() {   # ask_new_port 变量 旧端口
  local p d=$2
  while :; do
    ask p "端口${D}(TCP，当前 $d，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    if [ "$p" != "$d" ] && port_busy "$p"; then continue; fi
    printf -v "$1" '%s' "$p"; return 0
  done
}

# ── 配置展示 ──
# 输出 Surge 节点配置
show_link() {
  local hs=() h sfx line
  cfg_load
  [ -n "$PSK" ] || { err "未找到配置"; return 1; }
  kv 名称 "snell-$PORT"
  kv 协议 "Snell v$VER$(is_v6 && echo " · $MODE")"
  kv 监听 "$(listen_label "$LMODE")"
  kv 端口 "$PORT/$(if is_v6; then echo tcp; else echo tcp+udp; fi)"
  kv PSK "$PSK"
  [ -n "$DNS" ] && kv DNS "$DNS"
  if is_v6; then
    kv "DNS IP 偏好" "$DIP"
  else
    kv "IPv6 出站" "$([ "$DIP" = ipv4-only ] && echo 已关闭 || echo 已开启)"
  fi
  [ -n "$EGRESS" ] && kv 出口接口 "$EGRESS"
  rule
  get_ip
  # shellcheck disable=SC2206
  case $LMODE in v4) hs=($IP4) ;; v6) hs=($IP6) ;; *) hs=($IP4 $IP6) ;; esac
  [ ${#hs[@]} -gt 0 ] || hs=(YOUR_IP)
  for h in "${hs[@]}"; do
    sfx=
    if [ ${#hs[@]} -gt 1 ]; then
      if [[ $h == *:* ]]; then say "${D}IPv6${N}"; sfx=-v6; else say "${D}IPv4${N}"; fi
    fi
    line="snell-$PORT$sfx = snell, $h, $PORT, psk=$PSK, version=${VER%%.*}"
    is_v6 && [ "$MODE" != default ] && line+=", mode=$MODE"
    say "$line"
  done
  if is_v6; then
    warn "v6 为 beta，客户端需 version=6 且 mode 与服务端一致"
    inf "请放行 TCP $PORT"
  else
    inf "请放行 TCP+UDP $PORT（v5 QUIC 代理）"
  fi
  [ "$MODE" = unsafe-raw ] && is_v6 && warn "unsafe-raw 不加密不混淆，仅限可信内网或安全隧道"
}

menu_show() {
  need_cfg || return 1
  screen "查看配置"
  show_link
}

# ── 新增入站 ──
menu_add() {
  local c psk defpsk oldport=
  local lm=(dual v4 v6)
  screen "新增入站"
  if has_cfg; then
    cfg_load; oldport=$PORT
    yn "已存在入站，重新创建将重置端口/PSK（旧链接失效），继续?" n || return
  fi
  choose c "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" || return
  LMODE=${lm[$((c - 1))]}
  if [ "$LMODE" = v6 ] && ! has_v6_global; then err "未启用 IPv6"; return; fi
  if [ "$LMODE" = dual ] && ! has_v6_global; then
    inf "未检测到公网 IPv6，仅监听 IPv4"
    LMODE=v4
  fi
  if [ -n "$oldport" ]; then
    ask_new_port PORT "$oldport" || return
  else
    ask_port PORT "$DEFAULT_PORT" || return
  fi
  defpsk=$(openssl rand -hex 16)
  while :; do
    ask psk "PSK${D}(12-255 字节，回车随机，0=返回)${N}" "$defpsk"
    [ "$psk" = 0 ] && return
    valid_psk "$psk" && break
    bad "PSK 需 12-255 字节且不能包含空白"
  done
  PSK=$psk
  if is_v6; then
    choose c "加密模式" "default（混淆+AES，推荐）" "unshaped（仅 AES，快约 10%）" "unsafe-raw（明文，仅内网）" || return
    case $c in 1) MODE=default ;; 2) MODE=unshaped ;; 3) MODE=unsafe-raw ;; esac
  else
    MODE=default
  fi
  DNS=; DIP=default; EGRESS=
  LISTEN=$(listen_value "$LMODE" "$PORT")
  cfg_save || return 1
  meta_set _listen "$LMODE"
  ok "入站已创建"
  reload
  show_link
}

# ── 修改配置 ──
menu_edit() {
  local c newport newpsk t edited=0
  need_cfg || return 1
  local -a opts acts
  while :; do
    cfg_load
    screen "修改配置"
    row 版本 "v$VER"
    row 监听 "$(listen_label "$LMODE") · $LISTEN"
    row PSK "$PSK"
    is_v6 && row 加密模式 "$MODE"
    opts=("修改端口" "重置 PSK"); acts=(port psk)
    if is_v6; then opts+=("修改加密模式"); acts+=(mode); fi
    choose c "修改项目" "${opts[@]}" || break
    case ${acts[$((c-1))]} in
      port)
        ask_new_port newport "$PORT" || continue
        [ "$newport" = "$PORT" ] && { inf "端口未变化"; continue; }
        LISTEN=$(listen_value "$LMODE" "$newport"); PORT=$newport
        cfg_save || continue
        ok "端口已更新"
        reload
        ;;
      psk)
        newpsk=$(openssl rand -hex 16)
        PSK=$newpsk
        cfg_save || continue
        ok "PSK 已重置"
        reload
        ;;
      mode)
        choose t "加密模式" "default（混淆+AES，推荐）" "unshaped（仅 AES，快约 10%）" "unsafe-raw（明文，仅内网）" || continue
        case $t in 1) MODE=default ;; 2) MODE=unshaped ;; 3) MODE=unsafe-raw ;; esac
        cfg_save || continue
        ok "加密模式: $MODE"
        reload
        ;;
    esac
    edited=1
  done
  [ $edited = 1 ] && show_link
  return 0
}

# ── 网络设置 ──
set_listen() {
  local mode=$1 new
  cfg_load
  if [ "$mode" = v6 ] && ! has_v6_global; then err "未启用 IPv6"; return 1; fi
  if [ "$mode" = dual ] && ! has_v6_global; then
    inf "未检测到公网 IPv6，仅监听 IPv4"
    mode=v4
  fi
  new=$(listen_value "$mode" "$PORT")
  LISTEN=$new; LMODE=$mode
  cfg_save || return 1
  meta_set _listen "$mode"
  ok "监听: $(listen_label "$mode")"
  reload
}

set_dns() {
  local d
  cfg_load
  while :; do
    ask d "DNS 服务器${D}(逗号分隔 IP，- 清空，当前 ${DNS:-系统}，0=返回)${N}" "$DNS"
    [ "$d" = 0 ] && return
    [ "$d" = - ] && d=
    d=${d// /}
    valid_dns "$d" || { bad "DNS 地址无效"; continue; }
    DNS=$d; cfg_save || return 1
    ok "DNS 已更新: ${DNS:-系统默认}"
    reload
    return
  done
}

set_dip() {
  cfg_load
  DIP=$1
  cfg_save || return 1
  if is_v6; then ok "DNS IP 偏好: $DIP"
  else ok "IPv6 出站: $([ "$DIP" = ipv4-only ] && echo 已关闭 || echo 已开启)"; fi
  reload
}

set_egress() {
  local e
  cfg_load
  while :; do
    ask e "出口接口${D}(网卡名如 eth0，- 取消绑定，当前 ${EGRESS:-无}，0=返回)${N}" "$EGRESS"
    [ "$e" = 0 ] && return
    [ "$e" = - ] && e=
    if [ -n "$e" ] && ! valid_iface "$e"; then bad "接口不存在"; continue; fi
    EGRESS=$e; cfg_save || return 1
    ok "出口接口: ${EGRESS:-未绑定}"
    reload
    return
  done
}

menu_net() {
  local c t lm=(dual v4 v6) dp=(default prefer-ipv4 prefer-ipv6 ipv4-only ipv6-only)
  need_cfg || return 1
  while :; do
    cfg_load
    screen "网络设置"
    row 监听模式 "$(listen_label "$LMODE")"
    row DNS "${DNS:-系统默认}"
    if is_v6; then
      row "DNS IP 偏好" "$DIP"
    else
      row "IPv6 出站" "$([ "$DIP" = ipv4-only ] && echo 已关闭 || echo 已开启)"
    fi
    row 出口接口 "${EGRESS:-未绑定}"
    item 1 "监听模式"
    item 2 "DNS 服务器"
    if is_v6; then item 3 "DNS IP 偏好"; else item 3 "IPv6 出站"; fi
    item 4 "出口接口"
    sel c
    case $c in
      1) choose t "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" && set_listen "${lm[t-1]}" ;;
      2) set_dns ;;
      3) if is_v6; then
           choose t "DNS IP 偏好" "default（默认）" "prefer-ipv4（IPv4 优先）" "prefer-ipv6（IPv6 优先）" "ipv4-only（仅 IPv4）" "ipv6-only（仅 IPv6）" && set_dip "${dp[t-1]}"
         else
           choose t "IPv6 出站" "开启（允许解析 IPv6）" "关闭（仅 IPv4）" || continue
           if [ "$t" = 1 ]; then set_dip default; else set_dip ipv4-only; fi
         fi ;;
      4) set_egress ;;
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
  local c v
  screen "更新内核"
  row 当前版本 "v${VER:-未安装}"
  row 架构 "$ARCH"
  choose c "选择版本" "v$VER6（最新 · beta）" "v$VER5（稳定 · 支持 QUIC 代理）" || return
  case $c in 1) v=$VER6 ;; 2) v=$VER5 ;; esac
  if [ "$v" = "$VER6" ] && [ "$ARCH" = armv7l ]; then err "v$VER6 不支持 armv7l"; return; fi
  if [ "$VER" = "$v" ]; then ok "已是最新 v$VER"; return; fi
  dim "v${VER:-?} → v$v"
  snell_install "$v" || return
  svc_write
  if has_cfg; then
    cfg_load
    LISTEN=$(listen_value "$LMODE" "$PORT")
    cfg_save
    reload
  else
    ok "已更新内核（尚未新增入站）"
  fi
}

# 彻底卸载并逐项检查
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
  rm -f /run/$SVC.pid "$LOG_FILE"
  if [ "$INIT" = systemd ]; then
    systemctl disable $SVC >/dev/null 2>&1
  else
    rc-update del $SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$SVC.service /etc/init.d/$SVC
  if [ "$INIT" = systemd ]; then
    systemctl daemon-reload
    systemctl reset-failed $SVC >/dev/null 2>&1
  fi
  rm -rf "$DIR"
  if [ $rmnft = 1 ]; then
    nft_pkg_remove || warn "卸载 nftables 失败"
  fi
  # 用户/组 (仅脚本创建的)
  if [ $rmuser = 1 ]; then
    pkill -u "$USR" >/dev/null 2>&1
    pkill -9 -u "$USR" >/dev/null 2>&1
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  # 检查
  for p in "$DIR" /etc/systemd/system/$SVC.service /etc/init.d/$SVC /run/$SVC.pid "$LOG_FILE"; do
    [ -e "$p" ] && { warn "残留 $p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户 $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组 $USR"; left=1; fi
  if [ $rmnft = 1 ] && nft_present; then warn "残留 nftables"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; fi
  exit 0
}

# 防护端口: Snell 监听端口 (v5 同时有 QUIC UDP)
guard_ports_tcp() { cfg_load; printf '%s\n' "$PORT"; }
guard_ports_udp() { cfg_load; if ! is_v6; then printf '%s\n' "$PORT"; fi; }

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
# 子操作结果需确认后返回
pause() {
  [ -n "$BUF" ] || return 0
  local _
  read -r -p "${D}按回车返回${N}" _ || exit 0
  BUF=
}

menu_main() {
  local c
  while :; do
    BUF=
    screen
    if ! has_cfg; then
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
    item 1 "查看配置"
    item 2 "修改配置"
    item 3 "网络设置"
    item 4 "服务管理"
    item 5 "更新内核"
    item 6 "送中检测"
    item 7 "防护与中转"
    item 8 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_show; pause ;;
      2) menu_edit; pause ;;
      3) menu_net ;;
      4) menu_svc ;;
      5) menu_update; pause ;;
      6) menu_check; pause ;;
      7) menu_guard ;;
      8) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行: bash snell.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 Snell Server，是否安装?" y || exit 0
  fi
  deps
  ensure_user
  if [ $fresh = 1 ]; then
    snell_install "$VER6" || exit 1
    cfg_init
    svc_write
    ok "安装完成"
    inf "尚未新增入站，请从菜单选择「新增入站」"
  else
    cfg_init
    refresh_ver
    svc_write
    # 启动时规范化现有配置，清理旧版本残留字段
    if [ -n "$VER" ] && has_cfg; then cfg_load; cfg_save; fi
  fi
  menu_main
}

main "$@"
