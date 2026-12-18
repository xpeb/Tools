#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# sing-box.sh · sing-box 管理脚本 (root)
#
# SS/VLESS/Hysteria2/AnyTLS/Snell · TCP/WS/gRPC · REALITY/TLS · systemd/OpenRC
# 目录 /usr/local/etc/sing-box/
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
USR=sing-box
SVC=sing-box
DIR=/usr/local/etc/sing-box
BIN=$DIR/sing-box
CFG=$DIR/config.json
META=$DIR/meta.json          # 分享链接附加信息
CERTS=$DIR/certs
ACME_HOME=$DIR/.acme
MARK=$DIR/.created           # 脚本创建的用户/组标记
RELAY_CONF=$DIR/relay.conf
RELAY_NFT=$DIR/relay.nft
RELAY_IPFWD=$DIR/relay.ipfwd
NFT_MARK=$DIR/.nft-installed
NFT_TABLE=singbox_relay
NFT_SVC=$SVC-relay
GEO_SRS=$DIR/geoip-cn.srs
ACME_TAG=3.1.8
ACME_SHA256=b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b
LOG_FILE=/run/$SVC.log

PM=; INIT=; ARCH=; IP4=; IP6=; IPDONE=; XVER=; PICKED=; HRS=; BUF=
CERT_DOMAIN=; RPRIV=; RPUB=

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
pipe_say() { local l; while IFS= read -r l; do say "$l"; done; }
on_int() { echo; exit 0; }
# encodeURIComponent
urlenc() {
  local LC_ALL=C s=$1 i c o=
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    case $c in [A-Za-z0-9._~-]) o+=$c ;; *) printf -v c '%%%02X' "'$c"; o+=$c ;; esac
  done
  printf '%s' "$o"
}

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
  local w=8 cnt notice=$BUF
  BUF=
  cls
  printf '%ssing-box%s' "$B" "$N"
  if [ -n "$XVER" ]; then printf ' %sv%s%s' "$D" "$XVER" "$N"; w=$((w + 2 + ${#XVER})); fi
  if is_up; then printf ' %s●%s 运行中' "$G" "$N"; else printf ' %s○%s 已停止' "$R" "$N"; fi
  w=$((w + 9))
  if [ -f "$CFG" ]; then
    cnt=$(n_inb)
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
    command -v rc-service >/dev/null 2>&1 || { err "缺少 OpenRC"; exit 1; }
    INIT=openrc
  else
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then INIT=systemd
    else err "缺少 systemd"; exit 1; fi
  fi
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

# 安装依赖: pkg 包名...
pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq tar openssl ca-certificates iproute2)
  for c in curl jq tar openssl; do command -v "$c" >/dev/null 2>&1 || need=1; done
  ip -V 2>&1 | grep -q iproute2 || need=1      # busybox ip 不支持 route get
  if [ "$INIT" = openrc ]; then
    pk+=(libcap-utils)
    command -v setcap >/dev/null 2>&1 || need=1
  fi
  [ $need = 0 ] && return 0
  dim "安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败: ${pk[*]}"; exit 1; }
}

has_v6_global() { awk '$4=="00"{f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null; }

# 探测公网 IP: pub_ip 4|6 正则 URL...
pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { echo "$ip"; return 0; }
  done
  return 1
}
# 公网 IP → IP4 / IP6
get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  has_v6_global && IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  IPDONE=1
}

refresh_ver() { XVER=$("$BIN" version 2>/dev/null | awk 'NR==1{print $3}'); }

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

# 配置归 root:$USR (组只读)；meta/acme 仅 root
fix_perms() {
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" "$CERTS" 2>/dev/null; chmod 750 "$DIR" "$CERTS" 2>/dev/null
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
  # chown 会清除 capability，仅属主不符时执行
  if [ -f "$BIN" ]; then
    [ "$(stat -c %U:%G "$BIN")" = root:root ] || chown root:root "$BIN"
    chmod 755 "$BIN"
  fi
  for f in "$CERTS"/*.crt "$CERTS"/*.key; do
    [ -f "$f" ] || continue
    chown root:"$USR" "$f"
    case $f in *.key) chmod 640 "$f" ;; *) chmod 644 "$f" ;; esac
  done
  [ -d "$ACME_HOME" ] && chmod 700 "$ACME_HOME"
  set_cap
}

# OpenRC 用 setcap 绑定 <1024 端口
# 幂等，防 chown/替换后丢失
set_cap() {
  [ "$INIT" = openrc ] || return 0
  [ -f "$BIN" ] || return 0
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null \
    || warn "setcap 失败，无法监听 <1024 端口"
}

# ── 服务 ──
svc_write() {
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=sing-box Service
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
ExecStart=$BIN run -c $CFG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 /etc/systemd/system/$SVC.service
    systemctl daemon-reload
    systemctl enable $SVC >/dev/null 2>&1
  else
    cat >/etc/init.d/$SVC <<EOF
#!/sbin/openrc-run
name="$SVC"
description="sing-box Service"
command="$BIN"
command_args="run -c $CFG"
command_user="$USR:$USR"
command_background=true
pidfile="/run/$SVC.pid"
start_stop_daemon_args="--stdout $LOG_FILE --stderr $LOG_FILE"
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
    rc-update add $SVC default >/dev/null 2>&1
  fi
}

svc() {   # svc start|stop|restart (静默)
  if [ "$INIT" = systemd ]; then systemctl "$1" $SVC; else rc-service $SVC "$1"; fi >/dev/null 2>&1
}

is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet $SVC 2>/dev/null
  else rc-service $SVC status 2>/dev/null | grep -q started; fi
}

# 实时日志 (Ctrl-C 返回)
# systemd: journalctl -f · OpenRC: 前台运行，结束后恢复服务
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

# 按配置启停: reload [start|restart]
reload() {
  local n
  n=$(n_inb)
  [[ $n =~ ^[0-9]+$ ]] || { err "读取配置失败"; return 1; }
  if [ "$n" -eq 0 ]; then
    if [ "${1:-}" = start ]; then err "暂无入站，无法启动"; return 1; fi
    svc stop
    inf "暂无入站"
    return 0
  fi
  svc "${1:-restart}"
  sleep 2
  if is_up; then ok "运行中"; else err "启动失败"; return 1; fi
}

# ── 安装 / 配置 ──
latest_tag() {
  local t
  t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $t == v* ]] || return 1
  echo "$t"
}

# 安装内核: core_install [标签] (优先 -musl，逐个试运行，SHA256 校验)
core_install() {
  local tag=${1:-} tmp f="" sfx rel want name cands=("")
  [ -n "$tag" ] || tag=$(latest_tag) || { err "获取版本失败"; return 1; }
  [ "$PM" = apk ] && cands=("-musl" "")
  dim "下载 sing-box $tag …"
  tmp=$(mktemp -d)
  rel=$(curl -fsSL -m15 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$tag" 2>/dev/null)
  for sfx in "${cands[@]}"; do
    want=; name=sing-box-${tag#v}-linux-$ARCH$sfx.tar.gz
    rm -rf "$tmp/x"; mkdir "$tmp/x"
    curl -fsSL -m300 -o "$tmp/s.tgz" "https://github.com/SagerNet/sing-box/releases/download/$tag/$name" 2>/dev/null || continue
    want=$(jq -r --arg n "$name" '.assets[]?|select(.name==$n)|.digest//empty' <<<"$rel" 2>/dev/null)
    want=${want#sha256:}
    if [ -n "$want" ] && [ "$want" != "$(sha256sum "$tmp/s.tgz" | awk '{print $1}')" ]; then
      err "SHA256 校验失败: $name"; rm -rf "$tmp"; return 1
    fi
    tar -xzf "$tmp/s.tgz" -C "$tmp/x" 2>/dev/null || continue
    f=$(find "$tmp/x" -type f -name sing-box | head -n 1)
    [ -n "$f" ] || continue
    chmod +x "$f"
    "$f" version >/dev/null 2>&1 && break
    f=""
  done
  [ -n "$f" ] || { err "下载失败或无法运行"; rm -rf "$tmp"; return 1; }
  [ -n "$want" ] || warn "无官方 SHA256，跳过校验"
  mkdir -p "$DIR" "$CERTS"
  install -m 755 "$f" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { err "安装失败"; rm -rf "$tmp" "$BIN.new"; return 1; }
  rm -rf "$tmp"
  fix_perms; refresh_ver
  ok "已安装 v$XVER"
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS"
  rm -f "$DIR/new.json" "$DIR/.new.json" "$DIR/.meta.new.json" "$DIR/.config.new.yaml" "$CFG.tmp" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  if [ ! -f "$CFG" ]; then
    cat >"$CFG" <<'EOF'
{
  "log": { "level": "warn", "timestamp": true },
  "dns": {
    "servers": [{ "type": "local", "tag": "local" }]
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct",
      "domain_resolver": { "server": "local", "strategy": "prefer_ipv4" }
    }
  ],
  "route": {
    "rules": [{ "ip_is_private": true, "action": "reject" }],
    "final": "direct"
  }
}
EOF
  fi
  [ -f "$META" ] || echo '{}' >"$META"
  fix_perms
}

n_inb() { jq '.inbounds|length' "$CFG" 2>/dev/null; }   # 入站数量

# 提交配置: 校验通过才替换
cfg_commit() {
  local t=$DIR/new.json out
  printf '%s\n' "$1" | jq . >"$t" 2>/dev/null || { err "JSON 无效"; rm -f "$t"; return 1; }
  if ! out=$("$BIN" check -c "$t" 2>&1); then
    err "配置校验失败"
    printf '%s\n' "$out" | tail -n 8 | pipe_say
    rm -f "$t"; return 1
  fi
  mv -f "$t" "$CFG"; fix_perms
  return 0
}

meta_edit() {
  if jq "$@" "$META" >"$META.tmp"; then mv -f "$META.tmp" "$META"; else rm -f "$META.tmp"; return 1; fi
}
meta_set()  { meta_edit --arg t "$1" --argjson m "$2" '.[$t]=$m'; }
meta_del()  { meta_edit --arg t "$1" 'del(.[$t])'; }
meta_move() {   # meta_move 旧标签 新标签
  [ "$1" != "$2" ] || return 0
  jq -e --arg t "$1" 'has($t)' "$META" >/dev/null 2>&1 || return 0
  jq --arg o "$1" --arg n "$2" 'if has($o) then .[$n]=.[$o] | del(.[$o]) else . end' "$META" >"$META.tmp" \
    && mv -f "$META.tmp" "$META"
}
host_meta() { jq -nc --arg h "$CERT_DOMAIN" '{host:$h}'; }   # 域名元数据

# ── 端口 ──
# 系统端口占用: port_used 端口 tcp|udp
port_used() {
  local h; h=$(printf ':%04X' "$1")
  if [ "$2" = tcp ]; then
    cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$h" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
  else
    cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$h" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
  fi
}

# 端口占用检查 (配置+系统)，返回 0=占用；$3 非空则静默
port_busy() {
  local p=$1 k=$2 q=${3:-} e
  while read -r e; do
    [ -z "$e" ] && continue
    if [ "$e" = both ] || [ "$k" = both ] || [ "$e" = "$k" ]; then
      [ -n "$q" ] || bad "端口 $p 已被入站使用"; return 0
    fi
  done < <(jq -r --argjson p "$p" '.inbounds[]|select(.listen_port==$p)|
           if .type=="hysteria2" then "udp" elif .type=="shadowsocks" then "both" else "tcp" end' "$CFG")
  if [ -f "$RELAY_CONF" ] && awk -v p="$p" -v k="$k" '$2==p && ($1==k || $1=="both" || k=="both"){f=1} END{exit !f}' "$RELAY_CONF"; then
    [ -n "$q" ] || bad "端口 $p 已被中转使用"; return 0
  fi
  if [ "$k" != udp ] && port_used "$p" tcp; then [ -n "$q" ] || bad "TCP $p 已占用"; return 0; fi
  if [ "$k" != tcp ] && port_used "$p" udp; then [ -n "$q" ] || bad "UDP $p 已占用"; return 0; fi
  return 1
}

# 询问端口: ask_port 变量 kind 默认端口 (占用则随机；0 返回)
ask_port() {
  local p d=$3 kl
  case $2 in tcp) kl=TCP ;; udp) kl=UDP ;; *) kl="TCP+UDP" ;; esac
  while port_busy "$d" "$2" q; do d=$(( RANDOM % 50000 + 10000 )); done
  while :; do
    ask p "端口${D}(${kl}，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    port_busy "$p" "$2" && continue
    printf -v "$1" '%s' "$p"; return 0
  done
}

ask_new_port() {   # ask_new_port 变量 kind 旧端口
  local p=$3 d=$3 k=$2 lbl
  case $k in tcp) lbl=TCP ;; udp) lbl=UDP ;; *) lbl=TCP+UDP ;; esac
  while :; do
    ask p "端口${D}(${lbl}，当前 $d，0=返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]] || [ "$((10#$p))" -lt 1 ] || [ "$((10#$p))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    p=$((10#$p))
    if [ "$p" != "$d" ] && port_busy "$p" "$k"; then continue; fi
    printf -v "$1" '%s' "$p"; return 0
  done
}

# ── 密钥 ──
gen_reality() {
  local o
  o=$("$BIN" generate reality-keypair 2>&1) || return 1
  RPRIV=$(awk -F': *' '/^PrivateKey/{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  RPUB=$(awk -F': *' '/^PublicKey/{print $2; exit}' <<<"$o" | tr -d '[:space:]')
  [ -n "$RPRIV" ] && [ -n "$RPUB" ]
}

# ── 证书 ──
valid_name() { [[ $1 =~ ^[A-Za-z0-9._:-]+$ ]]; }
# 询问域名: ask_domain 变量 (空/无效返回)
ask_domain() {
  local __d
  ask __d "域名${D}(空返回)${N}" ""
  [ -n "$__d" ] || return 1
  valid_name "$__d" || { err "域名无效"; return 1; }
  printf -v "$1" '%s' "$__d"
}

# 自签证书仅域名作 SNI，连接用服务器 IP
cert_self() {
  local d=$1
  valid_name "$d" || { err "域名无效"; return 1; }
  if [[ $d =~ ^[0-9.]+$ || $d == *:* ]]; then err "需域名，不支持 IP"; return 1; fi
  if [ -f "$CERTS/$d.crt" ] && ! yn "覆盖 certs/$d.crt? 旧链接将失效" n; then return 1; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$CERTS/$d.key" -out "$CERTS/$d.crt" -subj "/CN=$d" \
    -addext "subjectAltName=DNS:$d" >/dev/null 2>&1 || { err "生成失败"; return 1; }
  fix_perms
  ok "已生成 certs/$d.crt"
}

cert_import() {
  local d c k
  ask_domain d || return 1
  ask c "证书(fullchain)" ""; ask k "私钥" ""
  [ -f "$c" ] && [ -f "$k" ] || { err "文件不存在"; return 1; }
  openssl x509 -in "$c" -noout 2>/dev/null || { err "证书格式无效"; return 1; }
  [ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
    || { err "证书与私钥不匹配"; return 1; }
  install -m 644 "$c" "$CERTS/$d.crt" && install -m 600 "$k" "$CERTS/$d.key" || return 1
  CERT_DOMAIN=$d
  fix_perms
  ok "已导入 certs/$d.crt"
}

cert_acme() {
  local d=$1 e=$2 a=$ACME_HOME/acme.sh t out
  warn "域名需解析到本机，80 空闲"
  port_used 80 tcp && { err "TCP 80 已占用"; return 1; }
  dim "安装依赖…"
  if [ "$PM" = apt ]; then
    pkg socat cron || warn "依赖安装失败"
    systemctl enable --now cron >/dev/null 2>&1
  else
    pkg socat || warn "依赖安装失败"
    rc-update add crond default >/dev/null 2>&1; rc-service crond start >/dev/null 2>&1
  fi
  if [ ! -x "$a" ]; then
    t=$(mktemp -d)
    curl -fsSL -m60 "https://raw.githubusercontent.com/acmesh-official/acme.sh/$ACME_TAG/acme.sh" -o "$t/acme.sh" \
      || { err "下载 acme.sh 失败"; rm -rf "$t"; return 1; }
    printf '%s  %s\n' "$ACME_SHA256" "$t/acme.sh" | sha256sum -c - >/dev/null 2>&1 \
      || { err "acme.sh SHA256 校验失败"; rm -rf "$t"; return 1; }
    mkdir -p "$ACME_HOME"
    (cd "$t" && sh ./acme.sh --install --home "$ACME_HOME" --accountemail "$e" --noprofile >/dev/null 2>&1) \
      || { err "安装 acme.sh 失败"; rm -rf "$t"; return 1; }
    rm -rf "$t"
  fi
  "$a" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1
  dim "申请证书…"
  out=$("$a" --home "$ACME_HOME" --issue -d "$d" --standalone --keylength ec-256 2>&1)
  if [ ! -f "$ACME_HOME/${d}_ecc/$d.cer" ]; then
    err "证书申请失败:"; printf '%s\n' "$out" | tail -n 6 | pipe_say; return 1
  fi
  # 续期回调恢复权限；sing-box 自动重载证书
  "$a" --home "$ACME_HOME" --install-cert -d "$d" --ecc \
    --fullchain-file "$CERTS/$d.crt" --key-file "$CERTS/$d.key" \
    --reloadcmd "chgrp $USR '$CERTS/$d.key'; chmod 640 '$CERTS/$d.key'; chmod 644 '$CERTS/$d.crt'" >/dev/null 2>&1 \
    || { err "证书安装失败"; return 1; }
  fix_perms
  ok "证书已签发，已启用自动续期"
}

# 选择/新建证书 → CERT_DOMAIN (new 仅新建)
pick_cert() {
  local f c d e list=() opts=()
  CERT_DOMAIN=
  if [ "${1:-}" != new ]; then
    for f in "$CERTS"/*.crt; do [ -f "$f" ] && { d=${f##*/}; list+=("${d%.crt}"); }; done
    opts=("${list[@]}")
  fi
  opts+=("自签证书" "导入证书" "申请证书")
  choose c "选择证书" "${opts[@]}" || return 1
  if [ "$c" -le "${#list[@]}" ]; then
    CERT_DOMAIN=${list[$((c-1))]}
  else
    case $((c - ${#list[@]})) in
      1) ask d "自签域名${D}(仅 SNI)${N}" "bing.com"
         cert_self "$d" || return 1; CERT_DOMAIN=$d ;;
      2) cert_import || return 1 ;;
      3) ask_domain d || return 1
         ask e "邮箱${D}(到期提醒)${N}" "admin@$d"
         cert_acme "$d" "$e" || return 1; CERT_DOMAIN=$d ;;
    esac
  fi
  return 0
}

# 证书 SHA-256 指纹: VLESS pcs 参数
cert_pin() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'; }

# 证书到期日 / 是否自签
cert_end() {
  openssl x509 -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' |
    awk '{printf "%s-%02d-%02d", $4, (index("JanFebMarAprMayJunJulAugSepOctNovDec",$1)+2)/3, $2}'
}
is_self() {
  local i s
  i=$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer= *//')
  s=$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject= *//')
  [ -n "$i" ] && [ "$i" = "$s" ]
}

# 入站 TLS 配置: tls_json alpn 最低版本 (自动重载)
tls_json() {
  jq -nc --arg d "$CERT_DOMAIN" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" \
    --argjson a "$1" --arg v "$2" \
    '{enabled:true,server_name:$d,min_version:$v,certificate_path:$c,key_path:$k}
     + (if ($a|length) > 0 then {alpn:$a} else {} end)'
}

# ── 网络: 监听/出口 ──
# 监听: 双栈 "::" · 仅 IPv4 "0.0.0.0" · 仅 IPv6 绑定本机地址
L6=
local_ip6() { ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'; }
# 取本机 IPv6 → L6
prep_listen() {
  [ "$1" = v6 ] || return 0
  L6=$(local_ip6)
  [ -n "$L6" ] || { err "无法获取本机 IPv6"; return 1; }
}
# 从入站推断监听模式
LMODE_DEF='def lmode: (.listen // "::") as $l | if $l == "::" then "dual" elif $l == "0.0.0.0" then "v4" else "v6" end; '
listen_jq() { case $1 in v4) echo '.listen="0.0.0.0"' ;; v6) echo ".listen=\"$L6\"" ;; *) echo '.listen="::"' ;; esac; }

# 当前监听模式: 取首个入站，无则默认
cur_listen() {
  local m
  m=$(jq -r "$LMODE_DEF"'.inbounds[0] | if . == null then empty else lmode end' "$CFG" 2>/dev/null)
  [ -n "$m" ] || m=$(jq -r '._listen // empty' "$META" 2>/dev/null)
  [ -n "$m" ] || { has_v6_global && m=dual || m=v4; }
  echo "$m"
}
listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac; }

set_listen() {
  local new
  if [ "$1" = v6 ] && ! has_v6_global; then err "未启用 IPv6"; return 1; fi
  prep_listen "$1" || return 1
  new=$(jq ".inbounds |= map($(listen_jq "$1"))" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0
  meta_set _listen "\"$1\""
  ok "监听: $(listen_label "$1")"
  [ "$1" = v6 ] && inf "已绑定 $L6（变更需重设）"
  reload
}

# 出口: domain_resolver.strategy
# prefer_ipv4 / prefer_ipv6 / ipv4_only / ipv6_only
cur_egress() {
  jq -r '[.outbounds[]|select(.tag=="direct")][0].domain_resolver.strategy // "prefer_ipv4"
    | if . == "prefer_ipv4" then "v4first" elif . == "prefer_ipv6" then "v6first"
      elif . == "ipv4_only" then "v4only" elif . == "ipv6_only" then "v6only" else "v4first" end' "$CFG" 2>/dev/null
}
egress_label() {
  case $1 in
    v4first) echo "IPv4 优先" ;; v6first) echo "IPv6 优先" ;;
    v4only) echo "仅 IPv4" ;; v6only) echo "仅 IPv6" ;;
  esac
}

set_egress() {
  local s new
  case $1 in v4first) s=prefer_ipv4 ;; v6first) s=prefer_ipv6 ;; v4only) s=ipv4_only ;; v6only) s=ipv6_only ;; esac
  new=$(jq --arg s "$s" '.outbounds |= map(if .tag=="direct"
      then .domain_resolver = {server:"local",strategy:$s} else . end)' "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0
  ok "出口: $(egress_label "$1")"
  reload
}

menu_edit() {
  local tag proto port net sec cur d path gsvc new newtag newport id pw f edited=0 portk method n oc otype opw
  local -a opts acts
  screen "修改入站"
  pick_tag || return
  tag=$PICKED
  while :; do
    proto=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.type' "$CFG")
    port=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.listen_port' "$CFG")
    net=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|(.transport.type // (if .type=="vless" then "tcp" else "" end))' "$CFG")
    sec=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|(if .tls.reality.enabled==true then "reality" elif .tls.enabled==true then "tls" else "" end)' "$CFG" 2>/dev/null)
    [ -n "$proto" ] && [ -n "$port" ] || { err "入站不存在"; return 1; }

    opts=("修改端口"); acts=(port)
    case $proto in
      vless)
        [ "$net" = ws ] && { opts+=("修改 WebSocket 路径"); acts+=(path); }
        [ "$net" = grpc ] && { opts+=("修改 gRPC 服务名"); acts+=(gsvc); }
        [ "$sec" = reality ] && { opts+=("修改伪装域名"); acts+=(sni); }
        [ "$sec" = tls ] && { opts+=("更换证书"); acts+=(cert); }
        opts+=("重置 UUID"); acts+=(uuid)
        ;;
      shadowsocks) opts+=("重置密码"); acts+=(pw) ;;
      hysteria2)
        opts+=("更换证书"); acts+=(cert)
        opts+=("重置密码"); acts+=(pw)
        opts+=("修改混淆"); acts+=(obfs)
        ;;
      anytls)
        opts+=("更换证书"); acts+=(cert)
        opts+=("重置密码"); acts+=(pw)
        ;;
      snell)
        opts+=("重置 PSK"); acts+=(pw)
        if [ "$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.version // empty' "$CFG")" = 5 ]; then
          opts+=("修改混淆"); acts+=(obfs)
        fi
        ;;
    esac

    screen "修改入站"
    row 标签 "$tag"
    row 端口 "$port"
    case $proto in
      vless) row 类型 "VLESS / $net${sec:+ / $sec}" ;;
      shadowsocks) row 类型 "Shadowsocks" ;;
      hysteria2) row 类型 "Hysteria2 / TLS$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|if .obfs.type then " / " + (.obfs.type|ascii_upcase) else "" end' "$CFG")" ;;
      anytls) row 类型 "AnyTLS / TLS" ;;
      snell) row 类型 "Snell$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|" · v\(.version)" + (if .obfs_mode=="http" then " · HTTP" else "" end)' "$CFG")" ;;
    esac
    choose f "修改项目" "${opts[@]}" || break
    case ${acts[$((f-1))]} in
      port)
        case $proto in hysteria2) portk=udp ;; shadowsocks) portk=both ;; *) portk=tcp ;; esac
        ask_new_port newport "$portk" "$port" || continue
        [ "$newport" = "$port" ] && { inf "端口未变化"; continue; }
        newtag=$tag
        [[ $tag == *-$port ]] && newtag="${tag%-$port}-$newport"
        if [ "$newtag" != "$tag" ] && jq -e --arg t "$newtag" '.inbounds|any(.tag==$t)' "$CFG" >/dev/null 2>&1; then
          err "标签 $newtag 已存在"; continue
        fi
        new=$(jq --arg old "$tag" --arg new "$newtag" --argjson np "$newport" '
          .inbounds |= map(if .tag==$old then
            .tag=$new | .listen_port=$np
            | (if ((.users? // null) != null) then .users |= map(if ((.name? // "") == $old) then .name=$new else . end) else . end)
          else . end)' "$CFG")
        cfg_commit "$new" || continue
        [ "$newtag" != "$tag" ] && meta_move "$tag" "$newtag"
        tag=$newtag
        ok "端口已更新"
        reload
        ;;
      path)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.transport.path // ""' "$CFG")
        ask path "WebSocket 路径${D}(当前 $cur，0=返回)${N}" "$cur"
        [ "$path" = 0 ] && continue
        [[ $path == /* ]] || path=/$path
        [[ $path =~ ^/[A-Za-z0-9._~/-]*$ ]] || { err "路径含非法字符"; continue; }
        new=$(jq --arg t "$tag" --arg p "$path" '.inbounds |= map(if .tag==$t then .transport.path=$p else . end)' "$CFG")
        cfg_commit "$new" || continue
        ok "路径已更新"
        reload
        ;;
      gsvc)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.transport.service_name // ""' "$CFG")
        ask gsvc "gRPC 服务名${D}(当前 $cur，0=返回)${N}" "$cur"
        [ "$gsvc" = 0 ] && continue
        [[ $gsvc =~ ^[A-Za-z0-9_-]+$ ]] || { err "服务名含非法字符"; continue; }
        new=$(jq --arg t "$tag" --arg s "$gsvc" '.inbounds |= map(if .tag==$t then .transport.service_name=$s else . end)' "$CFG")
        cfg_commit "$new" || continue
        ok "服务名已更新"
        reload
        ;;
      sni)
        cur=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.tls.server_name // ""' "$CFG")
        ask d "伪装域名${D}(当前 $cur，0=返回)${N}" "$cur"
        [ "$d" = 0 ] && continue
        d=${d#*://}; d=${d%%/*}; d=${d%%:*}
        valid_name "$d" || { err "域名无效"; continue; }
        new=$(jq --arg t "$tag" --arg d "$d" '.inbounds |= map(if .tag==$t then .tls.server_name=$d | .tls.reality.handshake.server=$d else . end)' "$CFG")
        cfg_commit "$new" || continue
        ok "伪装域名已更新"
        reload
        ;;
      obfs)
        if [ "$proto" = snell ]; then
          choose oc "Snell 混淆" "关闭" "HTTP 混淆" || continue
          if [ "$oc" = 1 ]; then
            new=$(jq --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.obfs_mode) else . end)' "$CFG")
          else
            new=$(jq --arg t "$tag" '.inbounds |= map(if .tag==$t then .obfs_mode="http" else . end)' "$CFG")
          fi
          cfg_commit "$new" || continue
          ok "混淆已更新"; reload; continue
        fi
        choose oc "混淆方式" "关闭" "Salamander" "Gecko" || continue
        case $oc in
          1)
            new=$(jq --arg t "$tag" '.inbounds |= map(if .tag==$t then del(.obfs) else . end)' "$CFG")
            ;;
          2|3)
            [ "$oc" = 2 ] && otype=salamander || otype=gecko
            opw=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.obfs.password // empty' "$CFG")
            [ -n "$opw" ] || opw=$(openssl rand -hex 16)
            ask opw "混淆密码${D}(回车随机，0=返回)${N}" "$opw"
            [ "$opw" = 0 ] && continue
            [ -n "$opw" ] || { err "混淆密码不能为空"; continue; }
            new=$(jq --arg t "$tag" --arg ty "$otype" --arg p "$opw"               '.inbounds |= map(if .tag==$t then .obfs={type:$ty,password:$p} else . end)' "$CFG")
            ;;
        esac
        cfg_commit "$new" || continue
        ok "混淆已更新"
        reload
        ;;
      cert)
        pick_cert || continue
        new=$(jq --arg t "$tag" --arg d "$CERT_DOMAIN" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" '
          .inbounds |= map(if .tag==$t then .tls.server_name=$d | .tls.certificate_path=$c | .tls.key_path=$k else . end)' "$CFG")
        cfg_commit "$new" || continue
        meta_set "$tag" "$(host_meta)"
        ok "证书已更换"
        reload
        ;;
      uuid)
        id=$(cat /proc/sys/kernel/random/uuid)
        new=$(jq --arg t "$tag" --arg v "$id" '.inbounds |= map(if .tag==$t then .users[0].uuid=$v else . end)' "$CFG")
        cfg_commit "$new" || continue
        ok "UUID 已重置"
        reload
        ;;
      pw)
        case $proto in
          shadowsocks)
            method=$(jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t)|.method' "$CFG")
            case $method in *aes-128*) n=16 ;; *) n=32 ;; esac
            pw=$(openssl rand -base64 "$n")
            new=$(jq --arg t "$tag" --arg p "$pw" '.inbounds |= map(if .tag==$t then .password=$p else . end)' "$CFG")
            ;;
          snell)
            pw=$(openssl rand -hex 16)
            new=$(jq --arg t "$tag" --arg k "$pw" '.inbounds |= map(if .tag==$t then .psk=$k else . end)' "$CFG")
            ;;
          *)
            pw=$(openssl rand -hex 16)
            new=$(jq --arg t "$tag" --arg p "$pw" '.inbounds |= map(if .tag==$t then .users[0].password=$p else . end)' "$CFG")
            ;;
        esac
        cfg_commit "$new" || continue
        ok "认证信息已重置"
        reload
        ;;
    esac
    edited=1
  done
  [ $edited = 1 ] && show_link "$tag"
}

menu_net() {
  local c t lm=(dual v4 v6) eg=(v4first v6first v4only v6only)
  while :; do
    screen "网络设置"
    row 监听模式 "$(listen_label "$(cur_listen)")"
    row 出口策略 "$(egress_label "$(cur_egress)")"
    item 1 "监听模式"
    item 2 "出口策略"
    sel c
    case $c in
      1) choose t "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" && set_listen "${lm[t-1]}" ;;
      2) choose t "出口策略" "IPv4 优先" "IPv6 优先" "仅 IPv4" "仅 IPv6" && set_egress "${eg[t-1]}" ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 新增入站 ──
# 提交入站: commit_inbound 标签 JSON 元数据
commit_inbound() {
  local new mode
  mode=$(cur_listen); prep_listen "$mode" || return 1
  new=$(jq --argjson i "$2" ".inbounds += [\$i | $(listen_jq "$mode")]" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0     # 失败信息已在结果区
  meta_set "$1" "$3"
  reload
  show_link "$1" new      # 失败也显示链接
}

add_ss() {
  local t method n port pw tag ib
  choose t "加密方式" "2022-blake3-aes-128-gcm" "2022-blake3-aes-256-gcm" "2022-blake3-chacha20-poly1305" || return
  case $t in
    1) method=2022-blake3-aes-128-gcm; n=16 ;;
    2) method=2022-blake3-aes-256-gcm; n=32 ;;
    3) method=2022-blake3-chacha20-poly1305; n=32 ;;
  esac
  ask_port port both 8388 || return
  pw=$(openssl rand -base64 "$n")
  tag="ss-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg m "$method" --arg p "$pw" \
    '{type:"shadowsocks",tag:$tag,listen_port:$port,method:$m,password:$p}')
  commit_inbound "$tag" "$ib" '{}'
}

# 顺序: 协议 → 传输 → 安全 → 端口/证书
add_vless() {
  local t net sec port id flow="" d path="" gsvc="" ib m tag sid=""
  choose t "传输方式" "TCP" "WebSocket" "gRPC" || return
  case $t in 1) net=tcp ;; 2) net=ws ;; 3) net=grpc ;; esac
  if [ "$net" = ws ]; then
    sec=tls                                   # WS 不支持 REALITY
  else
    choose t "安全类型" "REALITY" "TLS" || return
    case $t in 1) sec=reality ;; 2) sec=tls ;; esac
  fi

  case $sec in
    reality)
      ask_port port tcp 443 || return
      [ "$port" != 443 ] && warn "建议使用 443 端口"
      ask d "伪装域名${D}(TLS 1.3，0=返回)${N}" "addons.mozilla.org"
      [ "$d" = 0 ] && return
      d=${d#*://}; d=${d%%/*}; d=${d%%:*}
      valid_name "$d" || { err "域名无效"; return; }
      gen_reality || { err "REALITY 密钥失败"; return; }
      sid=$(openssl rand -hex 8)
      ;;
    tls)
      pick_cert || return
      ask_port port tcp 443 || return
      ;;
  esac

  case $net in
    ws)
      ask path "WebSocket 路径${D}(0=返回)${N}" "/$(openssl rand -hex 4)"
      [ "$path" = 0 ] && return
      [[ $path == /* ]] || path=/$path
      [[ $path =~ ^/[A-Za-z0-9._~/-]*$ ]] || { err "路径含非法字符"; return; }
      ;;
    grpc)
      ask gsvc "gRPC 服务名${D}(0=返回)${N}" "$(openssl rand -hex 4)"
      [ "$gsvc" = 0 ] && return
      [[ $gsvc =~ ^[A-Za-z0-9_-]+$ ]] || { err "服务名含非法字符"; return; }
      ;;
  esac
  # Vision 仅用于 TCP
  [ "$net" = tcp ] && flow=xtls-rprx-vision

  id=$(cat /proc/sys/kernel/random/uuid)
  tag="vless-$net-$sec-$port"

  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg id "$id" --arg flow "$flow" '
    {type:"vless",tag:$tag,listen_port:$port,
     users:[({name:$tag,uuid:$id} + (if $flow!="" then {flow:$flow} else {} end))]}')
  case $net in
    ws)   ib=$(jq -c --arg p "$path" '.transport={type:"ws",path:$p}' <<<"$ib") ;;
    grpc) ib=$(jq -c --arg s "$gsvc" '.transport={type:"grpc",service_name:$s}' <<<"$ib") ;;
  esac

  case $sec in
    reality)
      ib=$(jq -c --arg s "$d" --arg k "$RPRIV" --arg i "$sid" '
        .tls={enabled:true,server_name:$s,
              reality:{enabled:true,handshake:{server:$s,server_port:443},private_key:$k,short_id:[$i]}}' <<<"$ib")
      m=$(jq -nc --arg p "$RPUB" '{pbk:$p}') ;;
    tls)
      ib=$(jq -c --argjson t "$(tls_json '[]' "$([ "$net" = tcp ] && echo 1.3 || echo 1.2)")" '.tls=$t' <<<"$ib")   # Vision 需 TLS 1.3
      m=$(host_meta) ;;
  esac
  commit_inbound "$tag" "$ib" "$m"
}

# TLS+密码入站: add_tls_pw 类型 标签前缀 端口类型 alpn 最低版本
add_tls_pw() {
  local port pw tag ib
  pick_cert || return
  ask_port port "$3" 8443 || return
  pw=$(openssl rand -hex 16)
  tag="$2-$port"
  ib=$(jq -nc --arg ty "$1" --arg tag "$tag" --argjson port "$port" --arg p "$pw" \
        --argjson tls "$(tls_json "$4" "$5")" '
    {type:$ty,tag:$tag,listen_port:$port,users:[{name:$tag,password:$p}],tls:$tls}')
  commit_inbound "$tag" "$ib" "$(host_meta)"
}
add_hy2() {
  local port pw tag ib oc otype="" opw=""
  pick_cert || return
  ask_port port udp 8443 udp || return
  choose oc "混淆方式" "关闭" "Salamander" "Gecko" || oc=1
  case $oc in
    2) otype=salamander ;;
    3) otype=gecko ;;
    *) otype="" ;;
  esac
  if [ -n "$otype" ]; then
    opw=$(openssl rand -hex 16)
    ask opw "混淆密码${D}(回车随机，0=返回)${N}" "$opw"
    [ "$opw" = 0 ] && return
    [ -n "$opw" ] || { err "混淆密码不能为空"; return; }
  fi
  pw=$(openssl rand -hex 16)
  tag="hy2-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --arg p "$pw" --argjson tls "$(tls_json '["h3"]' 1.3)" '
    {type:"hysteria2",tag:$tag,listen_port:$port,users:[{name:$tag,password:$p}],tls:$tls}')
  if [ -n "$otype" ]; then
    ib=$(jq -c --arg t "$otype" --arg p "$opw" '.obfs={type:$t,password:$p}' <<<"$ib")
  fi
  commit_inbound "$tag" "$ib" "$(host_meta)"
}
add_anytls() { add_tls_pw anytls anytls tcp '[]' 1.2; }

# Snell 需 sing-box 1.14+
add_snell() {
  local t o v port psk tag ib obfs=""
  choose t "协议版本" "版本 5" "版本 6" || return
  case $t in 1) v=5 ;; 2) v=6 ;; esac
  if [ "$v" = 5 ]; then
    choose o "Snell 混淆" "关闭" "HTTP 混淆" || o=1
    [ "$o" = 2 ] && obfs=http
  fi
  ask_port port tcp 8388 || return
  psk=$(openssl rand -hex 16)
  tag="snell-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --argjson v "$v" --arg k "$psk" --arg ob "$obfs" \
    '{type:"snell",tag:$tag,listen_port:$port,version:$v,psk:$k} + (if $ob != "" then {obfs_mode:$ob} else {} end)')
  commit_inbound "$tag" "$ib" '{}'
}

menu_add() {
  local c
  screen "新增入站"
  choose c "协议类型" "VLESS" "Shadowsocks" "Hysteria2" "AnyTLS" "Snell" || return
  case $c in 1) add_vless ;; 2) add_ss ;; 3) add_hy2 ;; 4) add_anytls ;; 5) add_snell ;; esac
}

# ── 分享链接 ──
# 分享链接按官方规范: VLESS(pcs) / SS / Hy2 / AnyTLS / Snell
# VLESS 值 encodeURIComponent；自签用 pcs
# SS 2022 不做 base64
# Hy2/AnyTLS 自签加 insecure=1，Hy2 另加 pinSHA256
# Snell 输出 Surge 节点配置
link_of() {   # link_of 标签 主机 [备注后缀]
  local tag=$1 host=$2 sfx=${3:-} proto port cred flow net path gsvc sec sni sid pbk ssm ssp psk ver q pin name uh obfs_type obfs_pw snell_obfs
  {
    read -r proto; read -r port; read -r cred; read -r flow; read -r net; read -r path; read -r gsvc
    read -r sec; read -r sni; read -r sid; read -r pbk; read -r ssm; read -r ssp; read -r psk; read -r ver
    read -r obfs_type; read -r obfs_pw; read -r snell_obfs
  } < <(jq -rs --arg t "$tag" '
    (.[0].inbounds[]|select(.tag==$t)) as $i | (.[1][$t] // {}) as $x
    | $i.users[0] as $u | $i.tls as $s | $i.transport as $r
    | [ $i.type, ($i.listen_port|tostring),
        ($u.uuid // $u.password // ""), ($u.flow // ""),
        ($r.type // "tcp"), ($r.path // ""), ($r.service_name // ""),
        (if $s.reality.enabled == true then "reality" else "tls" end),
        ((if $s.reality.enabled == true then $s.server_name else $x.host end) // ""),
        ($s.reality.short_id[0] // ""), ($x.pbk // ""),
        ($i.method // ""), ($i.password // ""), ($i.psk // ""), (($i.version // "")|tostring),
        ($i.obfs.type // ""), ($i.obfs.password // ""), ($i.obfs_mode // "") ] | .[]' "$CFG" "$META")
  [ -n "$proto" ] || return 1
  name=$(urlenc "$tag$sfx")
  uh=$host; [[ $host == *:* ]] && uh="[$host]"
  case $proto in
    vless)
      q="encryption=none&security=$sec&sni=$(urlenc "$sni")&fp=chrome"
      if [ "$sec" = reality ]; then
        q+="&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")&spx=%2F"
      elif is_self "$CERTS/$sni.crt"; then
        pin=$(cert_pin "$CERTS/$sni.crt"); [ -n "$pin" ] && q+="&pcs=$pin"
      fi
      [ -n "$flow" ] && q+="&flow=$(urlenc "$flow")"
      case $net in
        ws)   q+="&type=ws&path=$(urlenc "$path")&host=$(urlenc "$sni")" ;;
        grpc) q+="&type=grpc&serviceName=$(urlenc "$gsvc")&mode=gun" ;;
        *)    q+="&type=tcp" ;;
      esac
      echo "vless://$cred@$uh:$port?$q#$name" ;;
    shadowsocks)
      echo "ss://$(urlenc "$ssm"):$(urlenc "$ssp")@$uh:$port#$name" ;;
    hysteria2|anytls)   # scheme 同类型名
      q="sni=$(urlenc "$sni")"
      # 自签: insecure=1，Hysteria2 另加 pinSHA256
      if is_self "$CERTS/$sni.crt"; then
        q+="&insecure=1"
        if [ "$proto" = hysteria2 ]; then pin=$(cert_pin "$CERTS/$sni.crt"); [ -n "$pin" ] && q+="&pinSHA256=$pin"; fi
      fi
      if [ "$proto" = hysteria2 ] && [ -n "$obfs_type" ]; then
        q+="&obfs=$obfs_type&obfs-password=$(urlenc "$obfs_pw")"
      fi
      echo "$proto://$(urlenc "$cred")@$uh:$port/?$q#$name" ;;
    snell)
      if [ "$snell_obfs" = http ]; then
        echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver, obfs=http"
      else
        echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver"
      fi ;;
  esac
}

# 显示链接: show_link 标签 [new]
show_link() {
  local tag=$1 mode ty desc port mh h hs=() sfx
  IFS=$'\t' read -r mode ty desc port mh < <(jq -rs --arg t "$tag" "$LMODE_DEF"'(.[1][$t].host // "") as $h | .[0].inbounds[]|select(.tag==$t)|
    [ lmode, .type,
      (if .type=="vless" then
         "VLESS · \((.transport.type // "tcp")|ascii_upcase) · " + (if .tls.reality.enabled == true then "REALITY" else "TLS" end)
       elif .type=="shadowsocks" then "Shadowsocks · " + .method
       elif .type=="hysteria2" then "Hysteria2" + (if .obfs.type then " · " + (.obfs.type|ascii_upcase) else "" end)
       elif .type=="anytls" then "AnyTLS"
       else "Snell · v\(.version)" + (if .obfs_mode=="http" then " · HTTP" else "" end) end),
      "\(.listen_port)/" + (if .type=="hysteria2" then "udp" elif .type=="shadowsocks" then "tcp+udp" else "tcp" end),
      $h
    ] | join("\t")' "$CFG" "$META")
  [ -n "$mode" ] || { err "未找到入站"; return 1; }
  [ "${2:-}" = new ] && { ok "已创建"; rule; }
  kv 名称 "$tag"
  kv 协议 "$desc"
  kv 端口 "$port"
  rule
  if [ -n "$mh" ] && ! is_self "$CERTS/$mh.crt"; then
    hs=("$mh")                                  # 正式证书: 用域名
  else                                          # 自签/无证书: 用服务器 IP
    get_ip
    # shellcheck disable=SC2206  # 借分词去掉空值
    case $mode in v4) hs=($IP4) ;; v6) hs=($IP6) ;; *) hs=($IP4 $IP6) ;; esac
    [ ${#hs[@]} -gt 0 ] || hs=(YOUR_IP)
  fi
  for h in "${hs[@]}"; do
    sfx=
    if [ ${#hs[@]} -gt 1 ]; then
      if [[ $h == *:* ]]; then say "${D}IPv6${N}"; sfx=-v6; else say "${D}IPv4${N}"; fi
    fi
    say "$(link_of "$tag" "$h" "$sfx")"
  done
  [ "$ty" = snell ] && inf "Surge 节点配置"
  if [ -n "$mh" ] && is_self "$CERTS/$mh.crt"; then
    if [ "$ty" = anytls ]; then
      warn "自签证书($mh)：仅 insecure=1"
    else
      warn "自签证书($mh)：已附指纹，需允许不安全连接"
    fi
  fi
  inf "请放行端口"
}

# ── 入站列表/删除 ──
list_inbounds() {
  local n
  n=$(n_inb)
  if [ "${n:-0}" -eq 0 ]; then inf "暂无入站"; return 1; fi
  jq -r '.inbounds|to_entries[]|"\(.key+1)\t\(.value.tag)"' "$CFG" \
    | while IFS=$'\t' read -r i t; do item "$i" "$t"; done
  item 0 "返回"
}

pick_tag() {   # → PICKED
  local c
  PICKED=
  list_inbounds || return 1
  ask c "序号" ""
  [[ $c =~ ^[0-9]{1,6}$ ]] || return 1
  c=$((10#$c)); [ "$c" -ge 1 ] || return 1
  PICKED=$(jq -r --argjson i "$((c-1))" '.inbounds[$i].tag//empty' "$CFG")
  [ -n "$PICKED" ]
}

menu_list() {
  screen "入站列表"
  pick_tag && show_link "$PICKED"
}

menu_del() {
  local new
  screen "删除入站"
  pick_tag || return
  yn "确认删除 $PICKED?" n || return
  new=$(jq --arg t "$PICKED" 'del(.inbounds[]|select(.tag==$t))' "$CFG")
  cfg_commit "$new" || return
  meta_del "$PICKED"
  ok "已删除"
  reload
}

# ── 证书/服务/更新/卸载 ──
menu_cert() {
  local c f d t any used
  while :; do
    screen "证书管理"
    any=0
    for f in "$CERTS"/*.crt; do
      [ -f "$f" ] || continue
      any=1; d=${f##*/}; d=${d%.crt}
      if is_self "$f"; then t=自签; else t=正式; fi
      printf '%-26s %s到期 %s · %s%s\n' "$d" "$D" "$(cert_end "$f")" "$t" "$N"
    done
    [ $any = 1 ] || dim "暂无证书"
    item 1 "新增证书"
    item 2 "删除证书"
    sel c
    case $c in
      1) pick_cert new ;;
      2) ask_domain d || continue
         if [ ! -f "$CERTS/$d.crt" ]; then err "证书不存在"; continue; fi
         used=$(jq -r --arg c "$CERTS/$d.crt" '[.inbounds[].tls.certificate_path?]|index($c)//empty' "$CFG")
         if [ -n "$used" ]; then err "证书正被使用"; continue; fi
         if yn "确认删除证书 $d?" n; then
           [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$d" --ecc >/dev/null 2>&1
           rm -rf "$ACME_HOME/${d}_ecc"
           rm -f "$CERTS/$d.crt" "$CERTS/$d.key"; ok "已删除"
         fi ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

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

# 更新内核 (已是最新则跳过)
menu_update() {
  local tag
  screen "更新内核"
  tag=$(latest_tag) || { err "获取版本失败"; return; }
  refresh_ver
  if [ "$XVER" = "${tag#v}" ]; then
    ok "已是最新 v$XVER"; return
  fi
  dim "v${XVER:-?} → $tag"
  core_install "$tag" || return
  svc_write
  reload
}

acme_cron() { crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; }

# 彻底卸载并逐项检查
menu_uninstall() {
  local rmuser=0 rmgroup=0 rmnft=0 left=0 p rest
  screen "卸载脚本"
  yn "确认卸载全部数据?" n || return
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  [ -f "$NFT_MARK" ] && rmnft=1
  svc stop
  relay_remove
  rm -f /run/$SVC.pid "$LOG_FILE"
  if [ $rmnft = 1 ]; then
    nft_pkg_remove || warn "卸载 nftables 失败"
  fi
  # ACME 清理
  [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --uninstall >/dev/null 2>&1
  if acme_cron; then
    rest=$(crontab -l 2>/dev/null | grep -vF "$ACME_HOME")
    if [ -n "$rest" ]; then printf '%s\n' "$rest" | crontab -; else crontab -r >/dev/null 2>&1; fi
  fi
  # 服务与运行文件
  if [ "$INIT" = systemd ]; then
    systemctl disable $SVC >/dev/null 2>&1
  else
    rc-update del $SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$SVC.service /etc/init.d/$SVC
  if [ "$INIT" = systemd ]; then
    systemctl daemon-reload
    systemctl reset-failed $SVC $NFT_SVC >/dev/null 2>&1
  fi
  # 数据目录
  rm -rf "$DIR"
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
  for p in "$DIR" "$ACME_HOME" /etc/systemd/system/$SVC.service /etc/init.d/$SVC \
    /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC \
    /run/$SVC.pid /run/$NFT_SVC.pid "$LOG_FILE" /etc/sysctl.d/99-$SVC-relay.conf; do
    [ -e "$p" ] && { warn "残留 $p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户 $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组 $USR"; left=1; fi
  if [ $rmnft = 1 ] && nft_present; then warn "残留 nftables"; left=1; fi
  if acme_cron; then warn "残留定时任务"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; fi
  exit 0
}

# ── 防护与中转 ──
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
  elif nft list table ip "$NFT_TABLE" >/dev/null 2>&1; then printf '%s规则已加载%s' "$G" "$N"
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

cn_enabled() {
  jq -e '(.route.rules // []) | any((.rule_set // "") == "geoip-cn" and .action == "reject")' "$CFG" >/dev/null 2>&1
}
cn_label() { if cn_enabled; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }
cn_set() {
  local on=$1 new
  if [ "$on" = 1 ]; then
    [ -s "$GEO_SRS" ] || {
      dim "下载 geoip-cn…"
      fetch_file "$GEO_SRS" \
        https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs \
        https://cdn.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-cn.srs \
        || { err "下载规则集失败"; return 1; }
      chmod 644 "$GEO_SRS"
    }
    new=$(jq --arg p "$GEO_SRS" '
      .route |= (
        .rule_set = ([{"tag":"geoip-cn","type":"local","format":"binary","path":$p}]
          + ((.rule_set // []) | map(select(.tag != "geoip-cn"))))
        | .rules = ([{"rule_set":"geoip-cn","rule_set_ip_cidr_match_source":true,"action":"reject"}]
          + ((.rules // []) | map(select((.rule_set // "") != "geoip-cn"))))
      )' "$CFG") || { err "配置生成失败"; return 1; }
  else
    new=$(jq '
      .route |= (
        .rule_set = ((.rule_set // []) | map(select(.tag != "geoip-cn")))
        | (if (.rule_set | length) == 0 then del(.rule_set) else . end)
        | .rules = ((.rules // []) | map(select((.rule_set // "") != "geoip-cn")))
      )' "$CFG") || { err "配置生成失败"; return 1; }
  fi
  cfg_commit "$new" || return
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
  reload
}

bt_enabled() {
  jq -e '(.route.rules // []) | any(.protocol == "bittorrent" and .action == "reject")' "$CFG" >/dev/null 2>&1
}
bt_label() { if bt_enabled; then printf '%s已开启%s' "$G" "$N"; else echo "已关闭"; fi; }
bt_set() {
  local on=$1 new
  if [ "$on" = 1 ]; then
    new=$(jq '
      .route.rules = ([{"action":"sniff"},{"protocol":"bittorrent","action":"reject"}]
        + ((.route.rules // []) | map(select(. != {"action":"sniff"} and . != {"protocol":"bittorrent","action":"reject"}))))' "$CFG") \
      || { err "配置生成失败"; return 1; }
  else
    new=$(jq '
      .route.rules = ((.route.rules // []) | map(select(. != {"action":"sniff"} and . != {"protocol":"bittorrent","action":"reject"})))' "$CFG") \
      || { err "配置生成失败"; return 1; }
  fi
  cfg_commit "$new" || return
  if [ "$on" = 1 ]; then ok "已开启"; else ok "已关闭"; fi
  reload
}

# ── nftables 中转 ──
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

relay_svc_write() {
  local nb; nb=$(command -v nft)
  if [ "$INIT" = systemd ]; then
    cat >/etc/systemd/system/$NFT_SVC.service <<EOF
[Unit]
Description=$SVC nftables relay
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward'
ExecStartPre=-$nb delete table ip $NFT_TABLE
ExecStart=$nb -f $RELAY_NFT
ExecStop=-$nb delete table ip $NFT_TABLE

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable $NFT_SVC >/dev/null 2>&1
    systemctl restart $NFT_SVC >/dev/null 2>&1
  else
    cat >/etc/init.d/$NFT_SVC <<EOF
#!/sbin/openrc-run
description="$SVC nftables relay"
start() {
  ebegin "Loading $SVC relay"
  echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
  $nb delete table ip $NFT_TABLE 2>/dev/null
  $nb -f $RELAY_NFT
  eend \$?
}
stop() {
  $nb delete table ip $NFT_TABLE 2>/dev/null
  eend 0
}
EOF
    chmod 755 /etc/init.d/$NFT_SVC
    rc-update add $NFT_SVC default >/dev/null 2>&1
    rc-service $NFT_SVC restart >/dev/null 2>&1
  fi
}

relay_remove() {
  if [ "$INIT" = systemd ]; then
    systemctl disable --now $NFT_SVC >/dev/null 2>&1
  else
    rc-service $NFT_SVC stop >/dev/null 2>&1
    rc-update del $NFT_SVC default >/dev/null 2>&1
  fi
  rm -f /etc/systemd/system/$NFT_SVC.service /etc/init.d/$NFT_SVC /run/$NFT_SVC.pid
  [ "$INIT" = systemd ] && systemctl daemon-reload
  nft_present && nft delete table ip "$NFT_TABLE" 2>/dev/null
  rm -f "$RELAY_NFT" /etc/sysctl.d/99-$SVC-relay.conf
  if [ -f "$RELAY_IPFWD" ]; then
    [ "$(cat "$RELAY_IPFWD" 2>/dev/null)" = 0 ] && echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
    rm -f "$RELAY_IPFWD"
  fi
  return 0
}

relay_apply_rules() {
  local tmp=$RELAY_NFT.tmp line p lp dip dp
  local -a arr
  mapfile -t arr < <(relay_lines)
  if [ ${#arr[@]} -eq 0 ]; then relay_remove; return 0; fi
  nft_present || { err "未安装 nftables"; return 1; }
  [ -f "$RELAY_IPFWD" ] || printf '%s\n' "$(ip_forward_get)" > "$RELAY_IPFWD"
  ip_forward_on || warn "无法开启 IPv4 转发"
  mkdir -p /etc/sysctl.d
  printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-$SVC-relay.conf 2>/dev/null
  {
    echo "table ip $NFT_TABLE {"
    echo "  chain prerouting {"
    echo "    type nat hook prerouting priority -100; policy accept;"
    for line in "${arr[@]}"; do
      read -r p lp dip dp <<<"$line"
      case $p in
        tcp)  echo "    tcp dport $lp dnat to $dip:$dp" ;;
        udp)  echo "    udp dport $lp dnat to $dip:$dp" ;;
        both) echo "    tcp dport $lp dnat to $dip:$dp"
              echo "    udp dport $lp dnat to $dip:$dp" ;;
      esac
    done
    echo "  }"
    echo "  chain postrouting {"
    echo "    type nat hook postrouting priority 100; policy accept;"
    echo "    ct status dnat masquerade"
    echo "  }"
    echo "}"
  } > "$tmp"
  nft -c -f "$tmp" >/dev/null 2>&1 || { err "nft 规则无效"; rm -f "$tmp"; return 1; }
  nft delete table ip "$NFT_TABLE" 2>/dev/null
  nft -f "$tmp" 2>/dev/null || { err "nft 规则加载失败"; rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$RELAY_NFT"
  relay_svc_write
}

relay_add() {
  local t kind lp dip dp
  nft_install || return 1
  choose t "协议" "TCP+UDP" "TCP" "UDP" || return
  case $t in 1) kind=both ;; 2) kind=tcp ;; 3) kind=udp ;; esac
  ask_port lp "$kind" 10000 || return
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
  if ! relay_apply_rules; then
    sed -i '$d' "$RELAY_CONF"
    return 1
  fi
  ok "已添加: $lp/$kind → $dip:$dp"
}

relay_del() {
  local c idx line
  local -a arr out
  mapfile -t arr < <(relay_lines)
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
  relay_apply_rules || return 1
  ok "已删除"
}

relay_clear() {
  yn "确认清除全部中转规则?" n || return
  : > "$RELAY_CONF"
  relay_apply_rules
  ok "已清除"
}

nft_uninstall() {
  local had=0
  nft_present && had=1
  yn "确认卸载 nftables? 将清除规则与服务" n || return
  relay_remove
  : > "$RELAY_CONF"
  if [ $had = 1 ]; then
    nft_pkg_remove || { err "卸载 nftables 失败"; return 1; }
  fi
  rm -f "$NFT_MARK"
  if [ $had = 0 ]; then ok "nftables 未安装，已清理配置"; else ok "已卸载 nftables"; fi
}

menu_relay() {
  local c i l p lp dip dp
  while :; do
    screen "端口中转"
    row "nftables" "$(nft_state)"
    row "转发" "$([ "$(ip_forward_get)" = 1 ] && printf '%s已开启%s' "$G" "$N" || echo 未开启)"
    i=0
    while IFS= read -r l; do
      i=$((i+1))
      read -r p lp dip dp <<<"$l"
      row "$i" "$lp/$p → $dip:$dp"
    done < <(relay_lines)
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
      3) relay_apply_rules && ok "已重载" ;;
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
    row "禁止 BT/PT" "$(bt_label)"
    row "中转规则" "$(relay_count) 条"
    row "nftables" "$(nft_state)"
    item 1 "禁止大陆访问"
    item 2 "禁止 BT/PT"
    item 3 "端口中转"
    sel c
    case $c in
      1) if cn_enabled; then cn_set 0; else cn_set 1; fi ;;
      2) if bt_enabled; then bt_set 0; else bt_set 1; fi ;;
      3) menu_relay ;;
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
    item 1 "新增入站"
    item 2 "查看入站"
    item 3 "修改入站"
    item 4 "删除入站"
    item 5 "网络设置"
    item 6 "证书管理"
    item 7 "服务管理"
    item 8 "更新内核"
    item 9 "送中检测"
    item 10 "防护与中转"
    item 11 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_add; pause ;;
      2) menu_list; pause ;;
      3) menu_edit; pause ;;
      4) menu_del; pause ;;
      5) menu_net ;;
      6) menu_cert ;;
      7) menu_svc ;;
      8) menu_update; pause ;;
      9) menu_check; pause ;;
      10) menu_guard ;;
      11) menu_uninstall ;;
      0) exit 0 ;;
      *) err "无效" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请在终端中运行: bash sing-box.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 sing-box，是否安装?" y || exit 0
  fi
  deps
  ensure_user
  if [ $fresh = 1 ]; then
    core_install || exit 1
    cfg_init
    svc_write
    ok "安装完成"
  else
    cfg_init
    refresh_ver
    svc_write
  fi
  menu_main
}

main "$@"
