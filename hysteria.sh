#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# hysteria.sh · Hysteria 2 服务端管理脚本 (root)
#
# Debian / Ubuntu (systemd) · Alpine (OpenRC)
# 目录 /usr/local/etc/hysteria/
# ──────────────────────────────────────────────────────────────

if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe
export DEBIAN_FRONTEND=noninteractive

USR=hysteria
SVC=hysteria
DIR=/usr/local/etc/hysteria
BIN=$DIR/hysteria
CFG=$DIR/config.yaml
META=$DIR/meta.json
CERTS=$DIR/certs
ACME_DIR=$DIR/acme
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

PM=; INIT=; ARCH=; VER=; IP4=; IP6=; IPDONE=; HRS=; BUF=
LM=(dual v4 v6)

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
  local w=8 port notice=$BUF
  BUF=
  cls
  printf '%sHysteria%s' "$B" "$N"
  if [ -n "$VER" ]; then printf ' %sv%s%s' "$D" "$VER" "$N"; w=$((w + 2 + ${#VER})); fi
  if is_up 2>/dev/null; then printf ' %s●%s 运行中' "$G" "$N"
  else printf ' %s○%s 已停止' "$R" "$N"; fi
  w=$((w + 9))
  if [ -f "$META" ]; then
    port=$(meta_get listen_port 2>/dev/null)
    if [ -n "$port" ]; then printf ' %s:%s/udp%s' "$D" "$port" "$N"; w=$((w + 3 + ${#port})); fi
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
    x86_64|amd64)   ARCH=x86_64 ;;
    aarch64|arm64)  ARCH=aarch64 ;;
    armv7l|armv7*)  ARCH=armv7 ;;
    armv6l|arm)     ARCH=arm ;;
    i386|i686)      ARCH=i686 ;;
    riscv64)        ARCH=riscv64gc ;;
    loongarch64)    ARCH=loongarch64 ;;
    *) err "不支持的架构 $(uname -m)"; exit 1 ;;
  esac
}

pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq openssl ca-certificates)
  if [ "$PM" = apk ]; then pk+=(libcap-utils); command -v setcap >/dev/null 2>&1 || need=1; fi
  for c in curl jq openssl sha256sum; do command -v "$c" >/dev/null 2>&1 || need=1; done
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
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" 2>/dev/null; chmod 750 "$DIR" 2>/dev/null
  [ -d "$CERTS" ] && { chown root:"$USR" "$CERTS" 2>/dev/null; chmod 750 "$CERTS" 2>/dev/null; }
  [ -d "$ACME_DIR" ] && { chown "$USR:$USR" "$ACME_DIR" 2>/dev/null; chmod 700 "$ACME_DIR" 2>/dev/null; }
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
  for f in "$CERTS"/*.crt "$CERTS"/*.key; do
    [ -f "$f" ] || continue
    chown root:"$USR" "$f"
    case $f in *.key) chmod 640 "$f" ;; *) chmod 644 "$f" ;; esac
  done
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
Description=Hysteria 2 Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USR
Group=$USR
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=$BIN server -c $CFG --disable-update-check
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
description="Hysteria 2 Server"
command="$BIN"
command_args="server -c $CFG --disable-update-check"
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

reload() {
  if ! has_inbound; then
    if [ "${1:-}" = start ]; then err "尚未新增入站，无法启动"; return 1; fi
    svc stop; svc disable; guard_refresh; inf "尚未新增入站"; return 0
  fi
  svc enable
  svc restart
  sleep 1
  is_up || { sleep 1; is_up; } || { err "启动失败，请查看日志"; return 1; }
  guard_refresh
  ok "运行中"
}

refresh_ver() {
  VER=$("$BIN" version 2>/dev/null | sed -n 's/^Version:[[:space:]]*//p' | head -n 1 | sed 's/^v//')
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

# ── 元数据与 YAML 渲染 ──
meta_get() { [ -f "$META" ] && jq -r --arg k "$1" 'if has($k) then (.[$k] | tostring) else "" end' "$META" 2>/dev/null; }
has_inbound() { [ -f "$META" ] && jq -e 'type=="object" and (.listen_port != null)' "$META" >/dev/null 2>&1; }
yqstr() { jq -Rn --arg v "$1" '$v'; }

valid_host() { [[ "${1:-}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; }
valid_domain() {
  local d=${1:-}
  valid_host "$d" || return 1
  [[ "$d" == *.* ]] || return 1
  [[ ! "$d" =~ ^[0-9.]+$ ]]
}
gen_pass() { openssl rand -hex 16; }

cert_self_file() {
  local d=$1
  valid_domain "$d" || return 1
  mkdir -p "$CERTS"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$CERTS/$d.key" -out "$CERTS/$d.crt" -subj "/CN=$d" \
    -addext "subjectAltName=DNS:$d" >/dev/null 2>&1 || return 1
  fix_perms
  return 0
}

cert_pin() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null \
    | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'
}

is_self() {
  local i s
  i=$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer= *//')
  s=$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject= *//')
  [ -n "$i" ] && [ "$i" = "$s" ]
}

cert_end() {
  local end day yr m
  end=$(openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2)
  case $end in
    *" "*) m=$(awk -v x="$end" '{printf "%02d", (index("JanFebMarAprMayJunJulAugSepOctNovDec", $1)+2)/3}' <<<"$end")
           day=$(awk '{print $2}' <<<"$end"); yr=$(awk '{print $4}' <<<"$end")
           printf '%s-%s-%02d' "$yr" "$m" "$day" ;;
    *) printf '未知' ;;
  esac
}

tls_label() { case $1 in self) echo 自签证书 ;; import) echo 导入证书 ;; acme) echo ACME 自动 ;; *) echo "$1" ;; esac; }
listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈" ;; esac; }
obfs_label() { case $1 in salamander) echo Salamander ;; gecko) echo Gecko ;; *) echo "关闭" ;; esac; }
masq_label() { case $1 in proxy) echo "反向代理" ;; string) echo "固定文本" ;; file) echo "静态目录" ;; *) echo "关闭 (404)" ;; esac; }

render_config() {
  local mf=$1 out=$2 mode port listen tls_mode cert key cert_host pw up down ot op mt mv mrh email disable_udp
  mode=$(jq -r '.listen_mode // "dual"' "$mf")
  port=$(jq -r '.listen_port // "443"' "$mf")
  case $mode in
    v4) listen="0.0.0.0:$port" ;;
    v6) listen="[::]:$port" ;;
    *)  listen=":$port" ;;
  esac
  tls_mode=$(jq -r '.tls_mode // "self"' "$mf")
  cert=$(jq -r '.cert_file // ""' "$mf")
  key=$(jq -r '.key_file // ""' "$mf")
  cert_host=$(jq -r '.cert_host // ""' "$mf")
  pw=$(jq -r '.password // ""' "$mf")
  up=$(jq -r '.bandwidth_up // ""' "$mf")
  down=$(jq -r '.bandwidth_down // ""' "$mf")
  ot=$(jq -r '.obfs_type // "none"' "$mf")
  op=$(jq -r '.obfs_password // ""' "$mf")
  mt=$(jq -r '.masquerade_type // "none"' "$mf")
  mv=$(jq -r '.masquerade_value // ""' "$mf")
  mrh=$(jq -r 'if .masquerade_rewrite_host == true then "true" else "false" end' "$mf")
  email=$(jq -r '.acme_email // ""' "$mf")
  disable_udp=$(jq -r 'if .disable_udp == true then "true" else "false" end' "$mf")

  {
    printf 'listen: %s\n' "$(yqstr "$listen")"
    if [ "$tls_mode" = acme ]; then
      printf 'acme:\n  domains:\n'
      jq -r '.acme_domains[]? // empty' "$mf" | while IFS= read -r d; do
        [ -n "$d" ] && printf '    - %s\n' "$(yqstr "$d")"
      done
      [ -n "$email" ] && printf '  email: %s\n' "$(yqstr "$email")"
      printf '  dir: %s\n  type: http\n' "$(yqstr "$ACME_DIR")"
    else
      printf 'tls:\n  cert: %s\n  key: %s\n  sniGuard: dns-san\n' "$(yqstr "$cert")" "$(yqstr "$key")"
    fi
    printf 'auth:\n  type: password\n  password: %s\n' "$(yqstr "$pw")"
    if [ -n "$up" ] || [ -n "$down" ]; then
      printf 'bandwidth:\n'
      [ -n "$up" ] && printf '  up: %s\n' "$(yqstr "$up")"
      [ -n "$down" ] && printf '  down: %s\n' "$(yqstr "$down")"
    fi
    if [ "$ot" != none ] && [ -n "$ot" ]; then
      printf 'obfs:\n  type: %s\n  %s:\n    password: %s\n' "$ot" "$ot" "$(yqstr "$op")"
    fi
    case $mt in
      proxy)
        printf 'masquerade:\n  type: proxy\n  proxy:\n    url: %s\n    rewriteHost: %s\n' "$(yqstr "$mv")" "$mrh"
        ;;
      string)
        printf 'masquerade:\n  type: string\n  string:\n    content: %s\n' "$(yqstr "$mv")"
        ;;
      file)
        printf 'masquerade:\n  type: file\n  file:\n    dir: %s\n' "$(yqstr "$mv")"
        ;;
    esac
    printf 'disableUDP: %s\nspeedTest: false\nudpIdleTimeout: 60s\ncongestion:\n  type: bbr\n  bbrProfile: standard\n' "$disable_udp"
    printf 'quic:\n  initStreamReceiveWindow: 8388608\n  maxStreamReceiveWindow: 8388608\n  initConnReceiveWindow: 20971520\n  maxConnReceiveWindow: 20971520\n  maxIdleTimeout: 30s\n  maxIncomingStreams: 1024\n  disablePathMTUDiscovery: false\n  disableStatelessReset: false\n'
  } >"$out"
  return 0
}

apply_meta() {
  local new=$1 tmpm=$DIR/.meta.new.json tmpc=$DIR/.config.new.yaml oldm oldc
  printf '%s\n' "$new" | jq . >"$tmpm" 2>/dev/null || { err "配置 JSON 无效"; rm -f "$tmpm"; return 1; }
  if [ ! -s "$tmpm" ] || ! jq -e 'type=="object"' "$tmpm" >/dev/null 2>&1; then
    err "配置 JSON 无效"; rm -f "$tmpm"; return 1
  fi
  render_config "$tmpm" "$tmpc" || { err "配置生成失败"; rm -f "$tmpm" "$tmpc"; return 1; }
  [ -s "$tmpc" ] || { err "配置生成失败"; rm -f "$tmpm" "$tmpc"; return 1; }
  oldm=$(cat "$META" 2>/dev/null)
  oldc=$(cat "$CFG" 2>/dev/null)
  mv -f "$tmpm" "$META"
  mv -f "$tmpc" "$CFG"
  fix_perms
  if reload; then return 0; fi
  err "配置应用失败，已回滚"
  if [ -n "$oldm" ]; then printf '%s\n' "$oldm" >"$META"; else rm -f "$META"; fi
  if [ -n "$oldc" ]; then printf '%s\n' "$oldc" >"$CFG"; else rm -f "$CFG"; fi
  fix_perms
  if has_inbound; then svc restart >/dev/null 2>&1; sleep 1; else svc stop >/dev/null 2>&1; fi
  return 1
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS" "$ACME_DIR"
  rm -f "$DIR/new.json" "$DIR/.new.json" "$DIR/.meta.new.json" "$DIR/.config.new.yaml" "$CFG.tmp" "$META.tmp" "$RELAY_NFT.tmp" 2>/dev/null
  [ -f "$META" ] || echo '{}' >"$META"
  if has_inbound; then
    # 清理旧版本遗留 meta 字段
    jq 'with_entries(select(.key | IN(
      "listen_mode","listen_port","password","bandwidth_up","bandwidth_down",
      "obfs_type","obfs_password","masquerade_type","masquerade_value",
      "masquerade_rewrite_host","tls_mode","cert_file","key_file","cert_host",
      "acme_domains","acme_email","share_host","tag","disable_udp"
    )))' "$META" >"$META.tmp" && mv -f "$META.tmp" "$META" || rm -f "$META.tmp"
    render_config "$META" "$CFG.tmp" && mv -f "$CFG.tmp" "$CFG" || { err "配置生成失败"; exit 1; }
  fi
  fix_perms
}

# ── 分享链接 ──
show_link() {
  local mode port pw ot op mt tls_mode cert cert_host pin ch old hosts=() h sfx uh name q
  screen "分享链接"
  mode=$(meta_get listen_mode)
  port=$(meta_get listen_port)
  pw=$(meta_get password)
  ot=$(meta_get obfs_type); op=$(meta_get obfs_password)
  mt=$(meta_get masquerade_type)
  tls_mode=$(meta_get tls_mode)
  cert=$(meta_get cert_file)
  cert_host=$(meta_get cert_host)
  name=$(meta_get tag); [ -n "$name" ] || name=hysteria2
  kv 名称 "$name"
  kv 协议 "Hysteria2"
  kv 端口 "$port/udp"
  [ "$ot" != none ] && kv 混淆 "$(obfs_label "$ot")"
  kv 伪装 "$(masq_label "$mt")"
  kv TLS "$(tls_label "$tls_mode") · SNI $cert_host"
  rule

  q="sni=$(urlenc "$cert_host")"
  if [ "$tls_mode" != acme ] && [ -n "$cert" ] && [ -f "$cert" ] && is_self "$cert"; then
    pin=$(cert_pin "$cert")
    [ -n "$pin" ] && q+="&insecure=1&pinSHA256=$pin"
  fi
  if [ "$ot" != none ] && [ -n "$ot" ]; then
    q+="&obfs=$ot&obfs-password=$(urlenc "$op")"
  fi

  ch=$(meta_get share_host)
  if [ -n "$ch" ]; then
    hosts=("$ch")
  else
    get_ip
    case $mode in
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
    uh=$h; [[ $h == *:* ]] && uh="[$h]"
    say "hysteria2://$(urlenc "$pw")@$uh:$port/?$q#$(urlenc "$name$sfx")"
  done
  inf "请放行 UDP 端口 $port"
}

# ── 内核安装/更新 ──
latest_ver() {
  local url tag
  url=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' \
    https://github.com/HyNetworks/hysteria/releases/latest 2>/dev/null)
  tag=${url##*/tag/}
  [[ $tag =~ ^app/v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

asset_name() {
  case $ARCH in
    x86_64) echo hysteria-linux-amd64 ;;
    aarch64) echo hysteria-linux-arm64 ;;
    armv7) echo hysteria-linux-arm ;;
    arm) echo hysteria-linux-armv5 ;;
    i686) echo hysteria-linux-386 ;;
    riscv64gc) echo hysteria-linux-riscv64 ;;
    loongarch64) echo hysteria-linux-loong64 ;;
    *) return 1 ;;
  esac
}

core_install() {
  local ver=${1:-} tmp asset url hashes want got
  [ -n "$ver" ] || ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  asset=$(asset_name) || { err "不支持的架构"; return 1; }
  url="https://github.com/HyNetworks/hysteria/releases/download/app%2Fv$ver/$asset"
  tmp=$(mktemp -d)
  dim "下载 Hysteria v$ver ($asset)…"
  if ! curl -fsSL -m180 -o "$tmp/hysteria" "$url" 2>/dev/null; then
    rm -rf "$tmp"; err "下载失败"; return 1
  fi
  hashes=$(curl -fsSL -m30 "https://github.com/HyNetworks/hysteria/releases/download/app%2Fv$ver/hashes.txt" 2>/dev/null)
  want=$(printf '%s\n' "$hashes" | awk -v n="$asset" '{f=$2; sub(/^.*\//,"",f); if(f==n){print $1; exit}}')
  if [ -z "$want" ]; then rm -rf "$tmp"; err "未找到官方 SHA256"; return 1; fi
  got=$(sha256sum "$tmp/hysteria" | awk '{print $1}')
  if [ "$got" != "$want" ]; then rm -rf "$tmp"; err "SHA256 校验失败"; return 1; fi
  chmod +x "$tmp/hysteria"
  if ! "$tmp/hysteria" version >/dev/null 2>&1; then rm -rf "$tmp"; err "二进制无法运行"; return 1; fi
  if ! install -m 755 "$tmp/hysteria" "$BIN.new" || ! mv -f "$BIN.new" "$BIN"; then
    rm -rf "$tmp" "$BIN.new"; err "安装失败"; return 1
  fi
  rm -rf "$tmp"
  fix_perms; refresh_ver
  ok "已安装 v$VER"
}

# ── 基本设置 ──
ask_new_pass() {
  local _v=$1 _def _p
  _def=$(gen_pass)
  while :; do
    ask _p "密码${D}(回车随机，0=返回)${N}" "$_def"
    [ "$_p" = 0 ] && return 1
    [ -n "$_p" ] || continue
    printf -v "$_v" '%s' "$_p"; return 0
  done
}

validate_bw() {
  local v; v=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  [[ $v =~ ^[0-9]+(\.[0-9]+)?[[:space:]]*(bps|b|kbps|kb|k|mbps|mb|m|gbps|gb|g|tbps|tb|t)?$ ]]
}

bw_label() {
  local u d; u=$(meta_get bandwidth_up); d=$(meta_get bandwidth_down)
  if [ -z "$u" ] && [ -z "$d" ]; then echo "未限制"
  else echo "↑${u:-不限} ↓${d:-不限}"; fi
}

menu_basic() {
  local c np up down new
  while :; do
    screen "基本设置"
    row "监听端口" "$(meta_get listen_port)/udp"
    row "认证密码" "$(meta_get password)"
    row "带宽限制" "$(bw_label)"
    row "UDP 转发" "$([ "$(meta_get disable_udp)" = true ] && echo 关闭 || echo 开启)"
    item 1 "修改监听端口"
    item 2 "修改认证密码"
    item 3 "设置带宽限制"
    item 4 "切换 UDP 转发"
    sel c
    case $c in
      1)
        ask np "端口${D}(1-65535，当前 $(meta_get listen_port)，0=返回)${N}" "$(meta_get listen_port)"
        [ "$np" = 0 ] && continue
        is_q "$np" && continue
        if ! [[ $np =~ ^[0-9]{1,5}$ ]] || [ "$((10#$np))" -lt 1 ] || [ "$((10#$np))" -gt 65535 ]; then
          bad "端口 1-65535"; continue
        fi
        np=$((10#$np))
        new=$(jq --arg p "$np" '.listen_port=$p' "$META")
        apply_meta "$new" && ok "监听端口: $np/udp"
        ;;
      2)
        ask_new_pass np || continue
        new=$(jq --arg p "$np" '.password=$p' "$META")
        apply_meta "$new" && ok "已更新认证密码"
        ;;
      3)
        up=$(meta_get bandwidth_up); down=$(meta_get bandwidth_down)
        ask up "上行带宽${D}(如 100 mbps，- 清除)${N}" "$up"
        is_q "$up" && continue
        ask down "下行带宽${D}(- 清除)${N}" "$down"
        is_q "$down" && continue
        [ "$up" = "-" ] && up=""
        [ "$down" = "-" ] && down=""
        if [ -n "$up" ] && ! validate_bw "$up"; then bad "上行带宽格式无效"; continue; fi
        if [ -n "$down" ] && ! validate_bw "$down"; then bad "下行带宽格式无效"; continue; fi
        new=$(jq --arg u "$up" --arg d "$down" '.bandwidth_up=$u | .bandwidth_down=$d' "$META")
        apply_meta "$new" && ok "带宽限制: $(bw_label)"
        ;;
      4)
        new=$(jq '.disable_udp = (.disable_udp != true)' "$META")
        apply_meta "$new" && ok "UDP 转发: $([ "$(meta_get disable_udp)" = true ] && echo 关闭 || echo 开启)"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

menu_add() {
  local c t mode port pw d def_pw new oldport=
  local lm=(dual v4 v6)
  screen "新增入站"
  if has_inbound; then
    oldport=$(meta_get listen_port)
    yn "已存在入站，重新创建将覆盖当前配置（旧链接失效）?" n || return
  fi
  choose t "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" || return
  mode=${lm[$((t - 1))]}
  if [ "$mode" = v6 ] && ! has_v6_global; then err "未启用全局 IPv6"; return; fi
  if [ "$mode" = dual ] && ! has_v6_global; then inf "未检测到公网 IPv6，仅监听 IPv4"; mode=v4; fi
  while :; do
    ask port "监听端口${D}(UDP，1-65535，0=返回)${N}" "443"
    [ "$port" = 0 ] && return
    if ! [[ $port =~ ^[0-9]{1,5}$ ]] || [ "$((10#$port))" -lt 1 ] || [ "$((10#$port))" -gt 65535 ]; then
      bad "端口 1-65535"; continue
    fi
    port=$((10#$port))
    if [ "$port" != "$oldport" ] && port_in_use "$port" udp; then bad "UDP $port 已占用"; continue; fi
    break
  done
  def_pw=$(gen_pass)
  while :; do
    ask pw "认证密码${D}(回车随机，0=返回)${N}" "$def_pw"
    [ "$pw" = 0 ] && return
    [ -n "$pw" ] || continue
    break
  done
  while :; do
    ask d "自签证书域名 / SNI${D}(0=返回)${N}" "bing.com"
    [ "$d" = 0 ] && return
    valid_domain "$d" || { bad "需有效域名"; continue; }
    break
  done
  mkdir -p "$CERTS" "$ACME_DIR"
  if [ ! -f "$CERTS/$d.crt" ] || [ ! -f "$CERTS/$d.key" ]; then
    dim "生成自签证书…"
    cert_self_file "$d" || { err "证书生成失败"; return 1; }
  fi
  new=$(jq -n --arg mode "$mode" --arg port "$port" --arg pw "$pw" \
    --arg d "$d" --arg cert "$CERTS/$d.crt" --arg key "$CERTS/$d.key" '{
      listen_mode:$mode, listen_port:$port, password:$pw,
      bandwidth_up:"", bandwidth_down:"",
      obfs_type:"none", obfs_password:"",
      masquerade_type:"none", masquerade_value:"https://news.ycombinator.com/", masquerade_rewrite_host:true,
      tls_mode:"self", cert_file:$cert, key_file:$key, cert_host:$d,
      acme_domains:[], acme_email:"", share_host:"", tag:"hysteria2", disable_udp:false
    }')
  if apply_meta "$new"; then
    ok "入站已创建"
    show_link
  fi
}

# ── TLS 证书 ──
menu_tls() {
  local c d cert k email new
  while :; do
    screen "TLS 证书"
    row "模式" "$(tls_label "$(meta_get tls_mode)")"
    row "证书主机(SNI)" "$(meta_get cert_host)"
    if [ "$(meta_get tls_mode)" = acme ]; then
      row "ACME 域名" "$(jq -r '.acme_domains|join(", ")' "$META" 2>/dev/null)"
      row "ACME 邮箱" "$(meta_get acme_email)"
    else
      cert=$(meta_get cert_file)
      row "证书" "${cert##*/}"
      if [ -f "$cert" ]; then
        row "到期时间" "$(cert_end "$cert") · $([ "$(meta_get tls_mode)" = self ] || is_self "$cert" && echo 自签 || echo 正式)"
      fi
    fi
    item 1 "生成自签证书"
    item 2 "导入证书"
    item 3 "ACME 自动签发"
    sel c
    case $c in
      1)
        ask d "自签域名${D}(q=返回)${N}" "$(meta_get cert_host)"
        is_q "$d" && continue
        valid_domain "$d" || { err "需有效域名"; continue; }
        if [ -f "$CERTS/$d.crt" ] && ! yn "覆盖 certs/$d.crt?" n; then continue; fi
        if ! cert_self_file "$d"; then err "证书生成失败"; continue; fi
        new=$(jq --arg d "$d" --arg c "$CERTS/$d.crt" --arg k "$CERTS/$d.key" \
          '.tls_mode="self" | .cert_host=$d | .cert_file=$c | .key_file=$k' "$META")
        apply_meta "$new" && ok "已使用自签证书 ($d)"
        ;;
      2)
        ask d "证书域名(SNI)${D}(q=返回)${N}" "$(meta_get cert_host)"
        is_q "$d" && continue
        valid_domain "$d" || { err "需有效域名"; continue; }
        ask cert "证书路径${D}(fullchain)${N}" ""
        ask k "私钥路径${N}" ""
        [ -f "$cert" ] && [ -f "$k" ] || { err "文件不存在"; continue; }
        openssl x509 -in "$cert" -noout 2>/dev/null || { err "证书格式无效"; continue; }
        [ "$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
          || { err "证书与私钥不匹配"; continue; }
        if [ "$(readlink -f "$cert")" != "$(readlink -f "$CERTS/$d.crt" 2>/dev/null)" ]; then
          install -m 644 "$cert" "$CERTS/$d.crt" || { err "复制失败"; continue; }
        fi
        if [ "$(readlink -f "$k")" != "$(readlink -f "$CERTS/$d.key" 2>/dev/null)" ]; then
          install -m 600 "$k" "$CERTS/$d.key" || { err "复制失败"; continue; }
        fi
        fix_perms
        new=$(jq --arg d "$d" --arg c "$CERTS/$d.crt" --arg k "$CERTS/$d.key" \
          '.tls_mode="import" | .cert_host=$d | .cert_file=$c | .key_file=$k' "$META")
        apply_meta "$new" && ok "已导入证书 ($d)"
        ;;
      3)
        ask d "ACME 域名${D}(需解析到本机，q=返回)${N}" "$(meta_get cert_host)"
        is_q "$d" && continue
        valid_domain "$d" || { err "需有效域名"; continue; }
        ask email "ACME 邮箱${D}(q=返回)${N}" "$(meta_get acme_email)"
        is_q "$email" && continue
        [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { err "邮箱格式无效"; continue; }
        mkdir -p "$ACME_DIR"
        fix_perms
        new=$(jq --arg d "$d" --arg e "$email" \
          '.tls_mode="acme" | .cert_host=$d | .acme_domains=[$d] | .acme_email=$e' "$META")
        if apply_meta "$new"; then
          ok "已启用 ACME 自动签发 ($d)"
          warn "需域名解析到本机且 HTTP 80 端口可用"
        fi
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 伪装设置 ──
menu_masq() {
  local c v cur new
  while :; do
    screen "伪装设置"
    row "类型" "$(masq_label "$(meta_get masquerade_type)")"
    if [ "$(meta_get masquerade_type)" = none ]; then
      row "内容" "—"
    else
      row "内容" "$(meta_get masquerade_value)"
    fi
    item 1 "反向代理 (proxy)"
    item 2 "固定文本 (string)"
    item 3 "静态目录 (file)"
    item 4 "关闭伪装 (404)"
    sel c
    case $c in
      1)
        cur=$(meta_get masquerade_value)
        [ "$(meta_get masquerade_type)" = proxy ] || cur="https://news.ycombinator.com/"
        ask v "代理 URL${D}(q=返回)${N}" "$cur"
        is_q "$v" && continue
        [[ $v =~ ^https?://[^[:space:]]+$ ]] || { err "URL 格式无效"; continue; }
        new=$(jq --arg v "$v" '.masquerade_type="proxy" | .masquerade_value=$v | .masquerade_rewrite_host=true' "$META")
        apply_meta "$new" && ok "已设置反向代理伪装"
        ;;
      2)
        cur=$(meta_get masquerade_value)
        [ "$(meta_get masquerade_type)" = string ] || cur="hello"
        ask v "返回文本${D}(q=返回)${N}" "$cur"
        is_q "$v" && continue
        [ -n "$v" ] || { err "文本不能为空"; continue; }
        new=$(jq --arg v "$v" '.masquerade_type="string" | .masquerade_value=$v' "$META")
        apply_meta "$new" && ok "已设置固定文本伪装"
        ;;
      3)
        cur=$(meta_get masquerade_value)
        [ "$(meta_get masquerade_type)" = file ] || cur="/var/www"
        ask v "静态目录${D}(q=返回)${N}" "$cur"
        is_q "$v" && continue
        [ -d "$v" ] || { err "目录不存在"; continue; }
        new=$(jq --arg v "$v" '.masquerade_type="file" | .masquerade_value=$v' "$META")
        apply_meta "$new" && ok "已设置静态目录伪装"
        ;;
      4)
        new=$(jq '.masquerade_type="none"' "$META")
        apply_meta "$new" && ok "已关闭伪装"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 混淆设置 ──
menu_obfs() {
  local c ot op def new
  while :; do
    screen "混淆设置"
    row "类型" "$(obfs_label "$(meta_get obfs_type)")"
    ot=$(meta_get obfs_type)
    [ "$ot" != none ] && row "混淆密码" "$(meta_get obfs_password)"
    item 1 "关闭混淆"
    item 2 "Salamander 混淆"
    item 3 "Gecko 混淆"
    sel c
    case $c in
      1)
        new=$(jq '.obfs_type="none" | .obfs_password=""' "$META")
        apply_meta "$new" && ok "已关闭混淆"
        ;;
      2|3)
        if [ "$c" = 2 ]; then ot=salamander; else ot=gecko; fi
        def=$(meta_get obfs_password); [ -n "$def" ] || def=$(gen_pass)
        ask op "混淆密码${D}(回车随机/保持，q=返回)${N}" "$def"
        is_q "$op" && continue
        [ -n "$op" ] || { err "密码不能为空"; continue; }
        new=$(jq --arg t "$ot" --arg p "$op" '.obfs_type=$t | .obfs_password=$p' "$META")
        apply_meta "$new" && ok "已启用 $(obfs_label "$ot") 混淆"
        ;;
      0) return ;;
      *) err "无效" ;;
    esac
  done
}

# ── 网络设置 ──
menu_net() {
  local c t h mode old new
  while :; do
    screen "网络设置"
    row "监听模式" "$(listen_label "$(meta_get listen_mode)")"
    old=$(meta_get share_host)
    row "分享主机" "${old:-自动}"
    row "节点名称" "$(meta_get tag)"
    item 1 "监听模式"
    item 2 "分享主机 (域名/IP)"
    item 3 "节点名称"
    sel c
    case $c in
      1)
        choose t "监听模式" "双栈" "仅 IPv4" "仅 IPv6" || continue
        mode=${LM[$((t - 1))]}
        if [ "$mode" = v6 ] && ! has_v6_global; then err "未启用全局 IPv6"; continue; fi
        new=$(jq --arg m "$mode" '.listen_mode=$m' "$META")
        apply_meta "$new" && ok "监听模式: $(listen_label "$mode")"
        ;;
      2)
        ask h "分享主机${D}(- 自动，q=返回)${N}" "$old"
        is_q "$h" && continue
        [ "$h" = "$old" ] && continue
        if [ -z "$h" ] || [ "$h" = "-" ]; then
          new=$(jq 'del(.share_host)' "$META")
          apply_meta "$new" && ok "分享主机: 自动"
        elif valid_host "$h"; then
          new=$(jq --arg h "$h" '.share_host=$h' "$META")
          apply_meta "$new" && ok "分享主机: $h"
        else
          err "主机名无效"
        fi
        ;;
      3)
        ask h "节点名称${D}(q=返回)${N}" "$(meta_get tag)"
        is_q "$h" && continue
        [ -n "$h" ] || { err "名称不能为空"; continue; }
        if [[ $h =~ [[:space:]] ]]; then err "名称不能包含空白"; continue; fi
        new=$(jq --arg h "$h" '.tag=$h' "$META")
        apply_meta "$new" && ok "节点名称: $h"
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
  local ver
  screen "更新内核"
  ver=$(latest_ver) || { err "获取版本失败"; return 1; }
  refresh_ver
  if [ "$VER" = "$ver" ]; then ok "已是最新 v$VER"; return 0; fi
  dim "v${VER:-?} → v$ver"
  core_install "$ver" || return 1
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

# 防护端口: Hysteria 2 仅 UDP
guard_ports_tcp() { :; }
guard_ports_udp() { meta_get listen_port; }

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
    item 1 "基本设置"
    item 2 "TLS 证书"
    item 3 "伪装设置"
    item 4 "混淆设置"
    item 5 "网络设置"
    item 6 "分享链接"
    item 7 "服务管理"
    item 8 "更新内核"
    item 9 "送中检测"
    item 10 "防护与中转"
    item 11 "卸载脚本" "$R"
    sel c 退出脚本
    case $c in
      1) menu_basic ;;
      2) menu_tls ;;
      3) menu_masq ;;
      4) menu_obfs ;;
      5) menu_net ;;
      6) show_link; pause ;;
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
  [ -t 0 ] || { echo "请在终端中运行: bash hysteria.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未安装 Hysteria，是否安装?" y || exit 0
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
