#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
#  sing-box.sh · sing-box 交互式管理脚本（无需命令行参数）
#
#  文档  https://sing-box.sagernet.org
#  入站  Shadowsocks / VLESS / Hysteria2 / AnyTLS / Snell（Snell 需 1.14.0+）
#  传输  TCP / WebSocket / gRPC（VLESS）
#  安全  REALITY / TLS（VLESS）
#  网络  监听：双栈 / 仅 IPv4 / 仅 IPv6    出口：IPv4 优先 / IPv6 优先 / 仅 IPv4 / 仅 IPv6
#  系统  Debian / Ubuntu (systemd) · Alpine (OpenRC) · amd64 / arm64
#  目录  /usr/local/etc/sing-box/（config.json 为唯一入站配置，证书在 certs/）
#  运行  脚本需 root 执行；sing-box 进程以低权限用户 sing-box 运行
# ──────────────────────────────────────────────────────────────

# Alpine 默认没有 bash：自动安装后以 bash 重新执行本脚本
if [ -z "${BASH_VERSION:-}" ]; then
  command -v apk >/dev/null 2>&1 && apk add --no-cache bash >/dev/null 2>&1
  command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
  echo "需要 bash" >&2; exit 1
fi

umask 077
shopt -s lastpipe 2>/dev/null
export DEBIAN_FRONTEND=noninteractive
USR=sing-box
SVC=sing-box
DIR=/usr/local/etc/sing-box
BIN=$DIR/sing-box
CFG=$DIR/config.json
META=$DIR/meta.json          # 生成分享链接所需的附加信息 (REALITY 公钥、证书域名)
CERTS=$DIR/certs
ACME_HOME=$DIR/.acme
MARK=$DIR/.created           # 记录由本脚本创建的用户/组，卸载时据此精确删除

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
# 结果输出同时写入 BUF；下一次清屏后在顶栏下显示一次并清空，避免信息堆积
say()  { printf '%s\n' "$*"; BUF+="$*"$'\n'; }
rule() { say "$D$HRS$N"; }
ok()   { say "$G✓$N $*"; }
err()  { say "$R✗$N $*"; }
warn() { say "$Y!$N $*"; }
dim()  { printf '%s%s%s\n' "$D" "$*" "$N"; }   # 过程提示/菜单文字，不进入结果区
inf()  { say "$(dim "$@")"; }
row()  { printf '%s%s%s %s\n' "$D" "$1" "$N" "$2"; }   # 键值行 (不进入结果区)
kv()   { say "$(row "$@")"; }                            # 同 row，但进入结果区
bad()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }   # 输入校验提示，不进入结果区
pipe_say() { local l; while IFS= read -r l; do say "$l"; done; }
on_int() { echo; exit 0; }
# 等同 encodeURIComponent (按字节编码，纯 bash，无需 jq)
urlenc() {
  local LC_ALL=C s=$1 i c o=
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    case $c in [A-Za-z0-9._~-]) o+=$c ;; *) printf -v c '%%%02X' "'$c"; o+=$c ;; esac
  done
  printf '%s' "$o"
}
mkhr 24

# 菜单项:  item 序号 名称 [整行颜色]
item() {
  if [ -n "${3:-}" ]; then printf '%s%s %s%s\n' "$3" "$1" "$2" "$N"
  else printf '%s%s%s %s\n' "$C" "$1" "$N" "$2"; fi
}

# 输入:  ask 变量 提示 [默认值]
ask() {
  local _d=${3:-} _r
  read -r -p "${C}›${N} $2${_d:+ ${D}[$_d]${N}}: " _r || { echo; exit 0; }
  printf -v "$1" '%s' "${_r:-$_d}"
}

# 确认:  yn 提示 [y|n]
yn() {
  local d=${2:-y} r h
  [ "$d" = y ] && h='Y/n' || h='y/N'
  read -r -p "${C}›${N} $1 ${D}[$h]${N}: " r || exit 0
  r=${r:-$d}; [[ $r == [Yy]* ]]
}

# 选择:  choose 变量 标题 选项...   (默认 0 = 返回上级，此时返回码为 1)
choose() {
  local __v=$1 __t=$2 __i=1 __c __o; shift 2
  dim "$__t"
  for __o in "$@"; do item "$__i" "$__o"; __i=$((__i+1)); done
  item 0 "返回上级"
  while :; do
    ask __c "选择" 0
    [[ $__c == [qQ] ]] && return 1
    if ! [[ $__c =~ ^[0-9]{1,4}$ ]]; then bad "无效选项"; continue; fi
    __c=$((10#$__c))                       # 避免 08 之类被当作八进制
    if [ "$__c" -gt "$#" ]; then bad "无效选项"; continue; fi
    [ "$__c" -eq 0 ] && return 1
    printf -v "$__v" '%s' "$__c"; return 0
  done
}

# 菜单页脚与输入:  sel 变量 [末项名称]
sel() { item 0 "${2:-返回上级}"; ask "$1" "选择" 0; }

# 页头:  screen [页面名]
# 清屏后在顶栏下显示上一步的结果 (BUF)；分割线长度与顶栏显示宽度一致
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
  [ "$(id -u)" = 0 ] || { err "请使用 root 运行"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null
  case " ${ID:-} ${ID_LIKE:-} " in
    *" alpine "*) PM=apk ;;
    *" debian "*|*" ubuntu "*) PM=apt ;;
    *) err "仅支持 Debian / Ubuntu / Alpine"; exit 1 ;;
  esac
  if [ "$PM" = apk ]; then
    command -v rc-service >/dev/null 2>&1 || { err "未找到 OpenRC"; exit 1; }
    INIT=openrc
  else
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then INIT=systemd
    else err "未检测到 systemd"; exit 1; fi
  fi
  case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) err "不支持的架构: $(uname -m)"; exit 1 ;;
  esac
}

# 安装软件包:  pkg 包名...
pkg() {
  if [ "$PM" = apt ]; then apt-get update -qq && apt-get install -y -qq "$@"
  else apk add --no-cache "$@"; fi >/dev/null 2>&1
}

deps() {
  local c need=0 pk=(curl jq tar openssl ca-certificates iproute2)
  for c in curl jq tar openssl; do command -v "$c" >/dev/null 2>&1 || need=1; done
  ip -V 2>&1 | grep -q iproute2 || need=1      # busybox 的 ip 不支持 route get
  if [ "$INIT" = openrc ]; then
    pk+=(libcap-utils)
    command -v setcap >/dev/null 2>&1 || need=1
  fi
  [ $need = 0 ] && return 0
  dim "正在安装依赖…"
  pkg "${pk[@]}" || { err "依赖安装失败: ${pk[*]}"; exit 1; }
}

has_ipv6()  { grep -qs . /proc/net/if_inet6; }
has_v6_global() { awk '$4=="00"{f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null; }

# 探测公网 IP:  pub_ip 4|6 正则 URL...
pub_ip() {
  local f=$1 re=$2 u ip; shift 2
  for u; do
    ip=$(curl -"$f"fsS -m4 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ $re ]] && { echo "$ip"; return 0; }
  done
  return 1
}
# 公网 IPv4 / IPv6 → IP4 / IP6
get_ip() {
  [ -n "$IPDONE" ] && return 0
  IP4=$(pub_ip 4 '^[0-9]+(\.[0-9]+){3}$' https://api.ipify.org https://ifconfig.me https://icanhazip.com)
  has_v6_global && IP6=$(pub_ip 6 '^[0-9a-fA-F:]*:[0-9a-fA-F:]*$' https://api6.ipify.org https://ifconfig.me https://icanhazip.com)
  IPDONE=1
}

refresh_ver() { XVER=$("$BIN" version 2>/dev/null | awk 'NR==1{print $3}'); }

# ── 用户 / 权限 ──
# 创建专用系统用户 (无登录 shell、无家目录)，并写入标记文件，卸载时据此删除
ensure_user() {
  local made_user=0 made_group=0 parent=${DIR%/*}
  [ -d "$parent" ] || install -d -m 755 "$parent"   # umask 077 下 mkdir -p 会建成 700，sing-box 用户将无法访问
  mkdir -p "$DIR"
  id "$USR" >/dev/null 2>&1 && return 0
  if [ "$PM" = apt ]; then
    if ! grep -q "^$USR:" /etc/group; then groupadd -r "$USR" && made_group=1; fi
    useradd -r -g "$USR" -M -d /nonexistent -s /usr/sbin/nologin "$USR" && made_user=1
  else
    if ! grep -q "^$USR:" /etc/group; then addgroup -S "$USR" && made_group=1; fi
    adduser -S -D -H -h /nonexistent -G "$USR" -s /sbin/nologin "$USR" && made_user=1
  fi
  if [ $made_user = 0 ]; then err "创建用户 $USR 失败"; exit 1; fi
  echo user >>"$MARK"
  [ $made_group = 1 ] && echo group >>"$MARK"
  return 0
}

# 权限模型: 配置与密钥归 root:$USR 且仅组可读；meta 与 acme 目录仅 root 可访问
fix_perms() {
  local f
  id "$USR" >/dev/null 2>&1 || return 0
  [ -d "$DIR" ] || return 0
  chown root:"$USR" "$DIR" "$CERTS" 2>/dev/null; chmod 750 "$DIR" "$CERTS" 2>/dev/null
  if [ -f "$CFG" ]; then chown root:"$USR" "$CFG"; chmod 640 "$CFG"; fi
  if [ -f "$META" ]; then chown root:root "$META"; chmod 600 "$META"; fi
  # 注意: chown 会清除文件 capability，所以仅在属主不符时才执行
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

# Alpine (OpenRC) 用 setcap 授予绑定 1024 以下端口的能力 (systemd 由 AmbientCapabilities 处理)
# 幂等：已具备则跳过；fix_perms 每次都会调用，防止 chown 或替换二进制后丢失
set_cap() {
  [ "$INIT" = openrc ] || return 0
  [ -f "$BIN" ] || return 0
  command -v setcap >/dev/null 2>&1 || return 0
  getcap "$BIN" 2>/dev/null | grep -q cap_net_bind_service && return 0
  setcap cap_net_bind_service=+ep "$BIN" 2>/dev/null \
    || warn "setcap 失败 (文件系统不支持 xattr?)，sing-box 用户无法监听 1024 以下端口"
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
rc_ulimit="-n 1048576"

depend() {
	need net
	after firewall
}
EOF
    chmod 755 /etc/init.d/$SVC
    rc-update add $SVC default >/dev/null 2>&1
  fi
}

svc() {   # svc start|stop|restart (输出静默)
  if [ "$INIT" = systemd ]; then systemctl "$1" $SVC; else rc-service $SVC "$1"; fi >/dev/null 2>&1
}

is_up() {
  if [ "$INIT" = systemd ]; then systemctl is-active --quiet $SVC 2>/dev/null
  else rc-service $SVC status 2>/dev/null | grep -q started; fi
}

# 最近日志：服务启动失败时用于诊断
#   systemd  读取 journald
#   OpenRC   不落盘日志；以服务用户前台试运行 3 秒，捕获启动阶段的输出
logs() {
  local n=${1:-20}
  if [ "$INIT" = systemd ]; then
    journalctl -u "$SVC" -n "$n" --no-pager 2>/dev/null | pipe_say
  else
    su -s /bin/sh "$USR" -c "exec timeout 3 $BIN run -c $CFG" 2>&1 | tail -n "$n" | pipe_say
  fi
}

# 实时日志 (Ctrl-C 结束并返回菜单)
#   systemd  journalctl -f，服务不受影响
#   OpenRC   没有日志文件：暂停服务，前台运行内核直接输出，结束后自动恢复服务
logs_live() {
  if [ "$INIT" = systemd ]; then
    dim "实时日志，按 Ctrl-C 返回"
    trap ':' INT
    journalctl -u "$SVC" -n 20 -f --no-pager
    trap on_int INT
    return 0
  fi
  dim "Alpine 不保存日志文件：实时日志期间服务会暂停，结束后自动恢复"
  yn "继续?" y || return 0
  svc stop
  dim "实时日志，按 Ctrl-C 结束并恢复服务"
  trap ':' INT
  su -s /bin/sh "$USR" -c "exec $BIN run -c $CFG"
  trap on_int INT
  pkill -u "$USR" >/dev/null 2>&1     # 清理可能残留的前台进程，释放端口
  echo
  reload
}

# 按配置启停服务:  reload [start|restart]  (无入站时一律停止)
reload() {
  local n
  n=$(n_inb)
  [[ $n =~ ^[0-9]+$ ]] || { err "读取配置失败"; return 1; }
  if [ "$n" -eq 0 ]; then
    svc stop
    inf "暂无入站，服务已停止"
    return 0
  fi
  svc "${1:-restart}"
  sleep 2
  if is_up; then ok "服务运行中"; else err "服务启动失败，启动输出:"; logs 12; return 1; fi
}

# ── 安装 / 配置 ──
latest_tag() {
  local t
  t=$(curl -fsSLI -m15 -o /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | sed 's#.*/##')
  [[ $t == v* ]] || return 1
  echo "$t"
}

# core_install [tag]
# 官方 linux 包有三种: 无后缀 / -glibc / -musl；Alpine (musl) 优先 -musl，其余优先无后缀，
# 逐个下载并试运行，首个能运行的才安装。GitHub 为每个资产提供 sha256 摘要，取到则校验，不匹配即中止
core_install() {
  local tag=${1:-} tmp f="" sfx rel want name cands=("" "-glibc")
  [ -n "$tag" ] || tag=$(latest_tag) || { err "获取最新版本失败，请检查网络"; return 1; }
  [ "$PM" = apk ] && cands=("-musl" "")
  dim "正在下载 sing-box $tag …"
  tmp=$(mktemp -d)
  rel=$(curl -fsSL -m15 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$tag" 2>/dev/null)
  for sfx in "${cands[@]}"; do
    name=sing-box-${tag#v}-linux-$ARCH$sfx.tar.gz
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
  [ -n "$f" ] || { err "下载失败，或二进制无法在本系统运行"; rm -rf "$tmp"; return 1; }
  [ -n "$want" ] || warn "未能获取官方 SHA256 摘要 (GitHub API 不可用或限流)，已跳过校验"
  mkdir -p "$DIR" "$CERTS"
  install -m 755 "$f" "$BIN.new" && mv -f "$BIN.new" "$BIN" || { err "安装失败"; rm -rf "$tmp" "$BIN.new"; return 1; }
  rm -rf "$tmp"
  fix_perms; refresh_ver
  ok "sing-box v$XVER 已安装"
}

cfg_init() {
  mkdir -p "$DIR" "$CERTS"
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

n_inb() { jq '.inbounds|length' "${1:-$CFG}" 2>/dev/null; }   # 入站数量

# 提交配置：先校验，通过后才替换 config.json；失败则保持原配置不变
cfg_commit() {
  local t=$DIR/new.json out
  printf '%s\n' "$1" | jq . >"$t" 2>/dev/null || { err "JSON 无效"; rm -f "$t"; return 1; }
  # 无入站的配置部分内核版本会拒绝，仅做 JSON 校验
  if [ "$(n_inb "$t")" != 0 ] && ! out=$("$BIN" check -c "$t" 2>&1); then
    err "配置校验失败"
    printf '%s\n' "$out" | tail -n 8 | pipe_say
    rm -f "$t"; return 1
  fi
  mv -f "$t" "$CFG"; fix_perms
}

meta_edit() { jq "$@" "$META" >"$META.tmp" && mv -f "$META.tmp" "$META"; }
meta_set()  { meta_edit --arg t "$1" --argjson m "$2" '.[$t]=$m'; }
meta_del()  { meta_edit --arg t "$1" 'del(.[$t])'; }
host_meta() { jq -nc --arg h "$CERT_DOMAIN" '{host:$h}'; }   # 证书域名元数据

# ── 端口 ──
# 端口是否已被系统占用 (读取 /proc/net，无需 ss):  port_used 端口 tcp|udp
port_used() {
  local h; h=$(printf ':%04X' "$1")
  if [ "$2" = tcp ]; then
    cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v h="$h" '$4=="0A" && substr($2,length($2)-4)==h {f=1} END{exit !f}'
  else
    cat /proc/net/udp /proc/net/udp6 2>/dev/null | awk -v h="$h" 'substr($2,length($2)-4)==h {f=1} END{exit !f}'
  fi
}

# 检查端口占用 (入站配置 + 系统)。返回 0 = 已占用；kind: tcp|udp|both；第 3 参数非空时静默
port_busy() {
  local p=$1 k=$2 q=${3:-} e
  while read -r e; do
    [ -z "$e" ] && continue
    if [ "$e" = both ] || [ "$k" = both ] || [ "$e" = "$k" ]; then
      [ -n "$q" ] || bad "端口 $p 已被其他入站使用"; return 0
    fi
  done < <(jq -r --argjson p "$p" '.inbounds[]|select(.listen_port==$p)|
           if .type=="hysteria2" then "udp" elif .type=="shadowsocks" then "both" else "tcp" end' "$CFG")
  if [ "$k" != udp ] && port_used "$p" tcp; then [ -n "$q" ] || bad "TCP $p 已被系统占用"; return 0; fi
  if [ "$k" != tcp ] && port_used "$p" udp; then [ -n "$q" ] || bad "UDP $p 已被系统占用"; return 0; fi
  return 1
}

rand_port() { echo $(( RANDOM % 50000 + 10000 )); }

# 询问端口:  ask_port 变量 kind 默认端口  (默认端口被占用时自动换成随机端口；输入 0 返回)
ask_port() {
  local p d=$3 kl
  case $2 in tcp) kl=TCP ;; udp) kl=UDP ;; *) kl="TCP+UDP" ;; esac
  while port_busy "$d" "$2" q; do d=$(rand_port); done
  while :; do
    ask p "监听端口 ${D}(${kl}，0 返回)${N}" "$d"
    [ "$p" = 0 ] && return 1
    if ! [[ $p =~ ^[0-9]{1,5}$ ]]; then bad "端口无效，范围 1-65535"; continue; fi
    p=$((10#$p))                           # 08080 → 8080，避免被当作八进制 / 非法 JSON 数字
    if [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then bad "端口无效，范围 1-65535"; continue; fi
    port_busy "$p" "$2" && continue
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
# 询问域名:  ask_domain 变量  (留空返回 1；格式无效提示后返回 1)
ask_domain() {
  local __d
  ask __d "域名 ${D}(留空返回)${N}" ""
  [ -n "$__d" ] || return 1
  valid_name "$__d" || { err "域名格式无效"; return 1; }
  printf -v "$1" '%s' "$__d"
}

# 自签证书只签域名 (如 bing.com)：证书域名仅作 SNI，客户端连接地址仍是服务器 IP
cert_self() {
  local d=$1
  valid_name "$d" || { err "域名格式无效"; return 1; }
  if [[ $d =~ ^[0-9.]+$ || $d == *:* ]]; then err "自签证书需使用域名 (如 bing.com)，不支持 IP"; return 1; fi
  if [ -f "$CERTS/$d.crt" ] && ! yn "certs/$d.crt 已存在，覆盖会使旧证书指纹 / 分享链接失效，继续?" n; then return 1; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$CERTS/$d.key" -out "$CERTS/$d.crt" -subj "/CN=$d" \
    -addext "subjectAltName=DNS:$d" >/dev/null 2>&1 || { err "自签证书生成失败"; return 1; }
  fix_perms
  ok "已生成自签证书 certs/$d.crt"
}

cert_import() {
  local d c k
  ask_domain d || return 1
  ask c "证书文件 (fullchain)" ""; ask k "私钥文件" ""
  [ -f "$c" ] && [ -f "$k" ] || { err "文件不存在，请检查路径"; return 1; }
  openssl x509 -in "$c" -noout 2>/dev/null || { err "证书格式无效"; return 1; }
  [ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
    || { err "证书与私钥不匹配 (或私钥已加密 / 格式无效)"; return 1; }
  install -m 644 "$c" "$CERTS/$d.crt" && install -m 600 "$k" "$CERTS/$d.key" || return 1
  CERT_DOMAIN=$d
  fix_perms
  ok "已导入证书 certs/$d.crt"
}

cert_acme() {
  local d=$1 e=$2 a=$ACME_HOME/acme.sh t out
  warn "需要域名已解析到本机，且 80 端口空闲"
  port_used 80 tcp && { err "TCP 80 已被占用，无法使用 standalone 验证"; return 1; }
  dim "正在安装依赖 (socat / cron)…"
  if [ "$PM" = apt ]; then
    pkg socat cron || warn "依赖安装失败，申请可能不成功"
    systemctl enable --now cron >/dev/null 2>&1
  else
    pkg socat || warn "依赖安装失败，申请可能不成功"
    rc-update add crond default >/dev/null 2>&1; rc-service crond start >/dev/null 2>&1
  fi
  if [ ! -x "$a" ]; then
    t=$(mktemp -d)
    curl -fsSL -m60 https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh -o "$t/acme.sh" \
      || { err "下载 acme.sh 失败"; rm -rf "$t"; return 1; }
    mkdir -p "$ACME_HOME"
    (cd "$t" && sh ./acme.sh --install --home "$ACME_HOME" --accountemail "$e" --noprofile >/dev/null 2>&1) \
      || { err "安装 acme.sh 失败"; rm -rf "$t"; return 1; }
    rm -rf "$t"
  fi
  "$a" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1
  dim "正在申请证书…"
  out=$("$a" --home "$ACME_HOME" --issue -d "$d" --standalone --keylength ec-256 2>&1)
  if [ ! -f "$ACME_HOME/${d}_ecc/$d.cer" ]; then
    err "证书申请失败:"; printf '%s\n' "$out" | tail -n 6 | pipe_say; return 1
  fi
  # 续期后由 acme.sh 回调：恢复密钥权限；sing-box 会自动重载变更的证书文件 (官方文档)，无需重启
  "$a" --home "$ACME_HOME" --install-cert -d "$d" --ecc \
    --fullchain-file "$CERTS/$d.crt" --key-file "$CERTS/$d.key" \
    --reloadcmd "chgrp $USR '$CERTS/$d.key'; chmod 640 '$CERTS/$d.key'; chmod 644 '$CERTS/$d.crt'" >/dev/null 2>&1 \
    || { err "证书安装失败"; return 1; }
  fix_perms
  ok "证书已签发，自动续期已启用"
}

# 选择或新建证书，结果写入 CERT_DOMAIN；参数 new 表示仅新建
pick_cert() {
  local f c d e list=() opts=()
  CERT_DOMAIN=
  if [ "${1:-}" != new ]; then
    for f in "$CERTS"/*.crt; do [ -f "$f" ] && { d=${f##*/}; list+=("${d%.crt}"); }; done
    opts=("${list[@]}")
  fi
  opts+=("自签证书" "导入证书" "申请证书")
  choose c "证书选择" "${opts[@]}" || return 1
  if [ "$c" -le "${#list[@]}" ]; then
    CERT_DOMAIN=${list[$((c-1))]}
  else
    case $((c - ${#list[@]})) in
      1) ask d "自签域名 ${D}(仅作 SNI，连接地址仍用服务器 IP)${N}" "bing.com"
         cert_self "$d" || return 1; CERT_DOMAIN=$d ;;
      2) cert_import || return 1 ;;
      3) ask_domain d || return 1
         ask e "邮箱 ${D}(接收到期提醒)${N}" "admin@$d"
         cert_acme "$d" "$e" || return 1; CERT_DOMAIN=$d ;;
    esac
  fi
  return 0
}

# 证书 SHA-256 指纹 (小写十六进制，无冒号)：VLESS 分享链接 pcs 参数
cert_pin() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//; s/://g' | tr 'A-F' 'a-f'; }

# 证书到期日 YYYY-MM-DD / 是否自签 (issuer == subject)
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

# sing-box 入站 tls 对象:  tls_json alpn(JSON 数组，空则不限制) min_version  (key_path 文件变更后自动重载)
tls_json() {
  jq -nc --arg d "$CERT_DOMAIN" --arg c "$CERTS/$CERT_DOMAIN.crt" --arg k "$CERTS/$CERT_DOMAIN.key" \
    --argjson a "$1" --arg v "$2" \
    '{enabled:true,server_name:$d,min_version:$v,certificate_path:$c,key_path:$k}
     + (if ($a|length) > 0 then {alpn:$a} else {} end)'
}

# ── 网络: 监听 / 出口 ──
# 监听模式: "::" 双栈 · 仅 IPv4 "0.0.0.0" · 仅 IPv6 须绑定本机具体的 IPv6 地址 (sing-box 无 V6Only 选项)
L6=
local_ip6() { ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'; }
# 切换到 v6 模式前取得本机 IPv6 → L6
prep_listen() {
  [ "$1" = v6 ] || return 0
  L6=$(local_ip6)
  [ -n "$L6" ] || { err "无法获取本机 IPv6 地址，无法设置仅 IPv6 监听"; return 1; }
}
# jq 函数: 从入站推断监听模式
LMODE_DEF='def lmode: (.listen // "::") as $l | if $l == "::" then "dual" elif $l == "0.0.0.0" then "v4" else "v6" end; '
listen_jq() { case $1 in v4) echo '.listen="0.0.0.0"' ;; v6) echo ".listen=\"$L6\"" ;; *) echo '.listen="::"' ;; esac; }

# 当前监听模式: 取首个入站；无入站时取已保存值，再按系统是否启用 IPv6 给默认
cur_listen() {
  local m
  m=$(jq -r "$LMODE_DEF"'.inbounds[0] | if . == null then empty else lmode end' "$CFG" 2>/dev/null)
  [ -n "$m" ] || m=$(jq -r '._listen // empty' "$META" 2>/dev/null)
  [ -n "$m" ] || { has_ipv6 && m=dual || m=v4; }
  echo "$m"
}
listen_label() { case $1 in v4) echo "仅 IPv4" ;; v6) echo "仅 IPv6" ;; *) echo "双栈 (IPv4 + IPv6)" ;; esac; }

set_listen() {
  local new
  if [ "$1" != v4 ] && ! has_ipv6; then err "系统未启用 IPv6"; return 1; fi
  prep_listen "$1" || return 1
  new=$(jq ".inbounds |= map($(listen_jq "$1"))" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0
  meta_set _listen "\"$1\""
  ok "监听模式已设为: $(listen_label "$1")"
  [ "$1" = v6 ] && inf "已绑定本机 IPv6 $L6；本机地址变更后请重新设置一次"
  reload
}

# 出口优先级 (按官方文档): direct 出站 domain_resolver.strategy
#   prefer_ipv4 / prefer_ipv6 / ipv4_only / ipv6_only
cur_egress() {
  jq -r '[.outbounds[]|select(.tag=="direct")][0].domain_resolver.strategy // "default"
    | if . == "prefer_ipv4" then "v4first" elif . == "prefer_ipv6" then "v6first"
      elif . == "ipv4_only" then "v4only" elif . == "ipv6_only" then "v6only" else "default" end' "$CFG" 2>/dev/null
}
egress_label() {
  case $1 in
    v4first) echo "IPv4 优先" ;; v6first) echo "IPv6 优先" ;;
    v4only) echo "仅 IPv4" ;; v6only) echo "仅 IPv6" ;; *) echo "系统默认" ;;
  esac
}

set_egress() {
  local s new
  case $1 in v4first) s=prefer_ipv4 ;; v6first) s=prefer_ipv6 ;; v4only) s=ipv4_only ;; v6only) s=ipv6_only ;; esac
  new=$(jq --arg s "$s" '.outbounds |= map(if .tag=="direct"
      then .domain_resolver = {server:"local",strategy:$s} else . end)' "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0
  ok "出口策略已设为: $(egress_label "$1")"
  reload
}

menu_net() {
  local c t lm=(dual v4 v6) eg=(v4first v6first v4only v6only)
  while :; do
    screen "网络设置"
    row 监听模式 "$(listen_label "$(cur_listen)")"
    row 出口策略 "$(egress_label "$(cur_egress)")"
    hr
    item 1 "监听模式"
    item 2 "出口策略"
    sel c
    case $c in
      1) choose t "监听模式" "双栈监听" "仅 IPv4" "仅 IPv6" && set_listen "${lm[t-1]}" ;;
      2) choose t "出口策略" "IPv4 优先" "IPv6 优先" "仅 IPv4" "仅 IPv6" && set_egress "${eg[t-1]}" ;;
      0|q|Q) return ;;
      *) err "无效选项" ;;
    esac
  done
}

# ── 新增入站 ──
# 提交入站:  commit_inbound 标签 入站JSON 元数据JSON
commit_inbound() {
  local new mode
  mode=$(cur_listen); prep_listen "$mode" || return 1
  new=$(jq --argjson i "$2" ".inbounds += [\$i | $(listen_jq "$mode")]" "$CFG") || { err "配置生成失败"; return 1; }
  cfg_commit "$new" || return 0     # 校验失败: 错误已写入结果区
  meta_set "$1" "$3"
  reload
  show_link "$1" new      # 即使服务启动失败也展示链接，便于排查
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

# 顺序: 协议(menu_add) → 传输 → 安全 → 端口 / 站点 / 证书 …
add_vless() {
  local t net sec port id flow="" d path="" gsvc="" ib m tag sid=""
  choose t "传输方式" "TCP" "WebSocket" "gRPC" || return
  case $t in 1) net=tcp ;; 2) net=ws ;; 3) net=grpc ;; esac
  if [ "$net" = ws ]; then
    sec=tls                                   # WebSocket 不支持 REALITY
  else
    choose t "安全类型" "REALITY" "TLS" || return
    case $t in 1) sec=reality ;; 2) sec=tls ;; esac
  fi

  case $sec in
    reality)
      ask_port port tcp 443 || return
      [ "$port" != 443 ] && warn "REALITY 监听非 443 端口会增加被封风险，建议使用 443"
      ask d "伪装站点 ${D}(需支持 TLS 1.3，0 返回)${N}" "addons.mozilla.org"
      [ "$d" = 0 ] && return
      d=${d#*://}; d=${d%%/*}; d=${d%%:*}
      valid_name "$d" || { err "站点格式无效，请输入域名"; return; }
      gen_reality || { err "REALITY 密钥生成失败"; return; }
      sid=$(openssl rand -hex 8)
      ;;
    tls)
      pick_cert || return
      ask_port port tcp 443 || return
      ;;
  esac

  case $net in
    ws)
      ask path "WebSocket 路径 ${D}(0 返回)${N}" "/$(openssl rand -hex 4)"
      [ "$path" = 0 ] && return
      [[ $path == /* ]] || path=/$path
      [[ $path =~ ^/[A-Za-z0-9._~/-]*$ ]] || { err "路径仅支持字母、数字及 . _ ~ - /"; return; }
      ;;
    grpc)
      ask gsvc "gRPC 服务名 ${D}(0 返回)${N}" "$(openssl rand -hex 4)"
      [ "$gsvc" = 0 ] && return
      [[ $gsvc =~ ^[A-Za-z0-9_-]+$ ]] || { err "服务名仅支持字母、数字及 _ -"; return; }
      ;;
  esac
  # Vision 流控仅用于 TCP (无额外传输层)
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
      ib=$(jq -c --argjson t "$(tls_json '[]' "$([ "$net" = tcp ] && echo 1.3 || echo 1.2)")" '.tls=$t' <<<"$ib")   # Vision 需要 TLS 1.3
      m=$(host_meta) ;;
  esac
  commit_inbound "$tag" "$ib" "$m"
}

# 证书 + 单密码类入站 (Hysteria2 / AnyTLS):  add_tls_pw 类型 标签前缀 端口类型 alpn(JSON) 最低TLS版本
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
add_hy2()    { add_tls_pw hysteria2 hy2 udp '["h3"]' 1.3; }
add_anytls() { add_tls_pw anytls anytls tcp '[]' 1.2; }

# Snell 入站自 sing-box 1.14.0 起支持
add_snell() {
  local t v port psk tag ib
  choose t "协议版本" "版本 5" "版本 6" || return
  case $t in 1) v=5 ;; 2) v=6 ;; esac
  ask_port port tcp 8388 || return
  psk=$(openssl rand -hex 16)
  tag="snell-$port"
  ib=$(jq -nc --arg tag "$tag" --argjson port "$port" --argjson v "$v" --arg k "$psk" \
    '{type:"snell",tag:$tag,listen_port:$port,version:$v,psk:$k}')
  commit_inbound "$tag" "$ib" '{}'
}

menu_add() {
  local c
  screen "新增入站"
  choose c "协议类型" "VLESS" "Shadowsocks" "Hysteria2" "AnyTLS" "Snell" || return
  case $c in 1) add_vless ;; 2) add_ss ;; 3) add_hy2 ;; 4) add_anytls ;; 5) add_snell ;; esac
}

# ── 分享链接 ──
# 分享链接遵循各协议官方规范:
#   VLESS    Xray 分享链接标准 (XTLS/Xray-core#716)：值均 encodeURIComponent；自签证书用 pcs 固定指纹
#   SS       SIP002 / SIP022：2022 系列 userinfo 不做 base64，method/password 百分号编码
#   Hy2      官方 URI：hysteria2://auth@host:port/?sni=..&insecure=0|1
#   AnyTLS   官方 URI：anytls://auth@host:port/?sni=..&insecure=0|1
#   Snell    无 URI 标准，输出 Surge 节点配置行
link_of() {   # link_of 标签 主机 [备注后缀]   (一次 jq 取出全部字段，按行读入)
  local tag=$1 host=$2 sfx=${3:-} proto port cred flow net path gsvc sec sni sid pbk ssm ssp psk ver q pin name uh
  {
    read -r proto; read -r port; read -r cred; read -r flow; read -r net; read -r path; read -r gsvc
    read -r sec; read -r sni; read -r sid; read -r pbk; read -r ssm; read -r ssp; read -r psk; read -r ver
  } < <(jq -rs --arg t "$tag" '
    (.[0].inbounds[]|select(.tag==$t)) as $i | (.[1][$t] // {}) as $x
    | $i.users[0] as $u | $i.tls as $s | $i.transport as $r
    | [ $i.type, ($i.listen_port|tostring),
        ($u.uuid // $u.password // ""), ($u.flow // ""),
        ($r.type // "tcp"), ($r.path // ""), ($r.service_name // ""),
        (if $s.reality.enabled == true then "reality" else "tls" end),
        ((if $s.reality.enabled == true then $s.server_name else $x.host end) // ""),
        ($s.reality.short_id[0] // ""), ($x.pbk // ""),
        ($i.method // ""), ($i.password // ""), ($i.psk // ""), (($i.version // "")|tostring) ] | .[]' "$CFG" "$META")
  [ -n "$proto" ] || return 1
  name=$(urlenc "$tag$sfx")
  uh=$host; [[ $host == *:* ]] && uh="[$host]"
  case $proto in
    vless)
      q="encryption=none&security=$sec&sni=$(urlenc "$sni")&fp=chrome"
      if [ "$sec" = reality ]; then
        q+="&pbk=$(urlenc "$pbk")&sid=$(urlenc "$sid")"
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
    hysteria2|anytls)   # URI scheme 与入站类型同名
      q="sni=$(urlenc "$sni")"
      # 自签证书: Hysteria2 同时附 insecure=1 与 pinSHA256 (叶子证书 SHA-256)；AnyTLS 无固定指纹参数，仅 insecure=1
      if is_self "$CERTS/$sni.crt"; then
        q+="&insecure=1"
        if [ "$proto" = hysteria2 ]; then pin=$(cert_pin "$CERTS/$sni.crt"); [ -n "$pin" ] && q+="&pinSHA256=$pin"; fi
      fi
      echo "$proto://$(urlenc "$cred")@$uh:$port/?$q#$name" ;;
    snell)
      echo "$tag$sfx = snell, $host, $port, psk=$psk, version=$ver" ;;
  esac
}

# 显示入站信息与分享链接:  show_link 标签 [new]
show_link() {
  local tag=$1 mode ty desc port mh h hs=() sfx
  IFS=$'\t' read -r mode ty desc port mh < <(jq -rs --arg t "$tag" "$LMODE_DEF"'(.[1][$t].host // "") as $h | .[0].inbounds[]|select(.tag==$t)|
    [ lmode, .type,
      (if .type=="vless" then
         "VLESS · \((.transport.type // "tcp")|ascii_upcase) · " + (if .tls.reality.enabled == true then "REALITY" else "TLS" end)
       elif .type=="shadowsocks" then "Shadowsocks · " + .method
       elif .type=="hysteria2" then "Hysteria2"
       elif .type=="anytls" then "AnyTLS"
       else "Snell · v\(.version)" end),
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
    hs=("$mh")                                  # 正式证书: 连接地址即域名，单条链接
  else                                          # 无证书 / 自签证书: 连接地址为服务器 IP (自签域名仅作 SNI)
    get_ip
    # shellcheck disable=SC2206  # IP 不含空白与通配符，借分词丢弃空值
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
  [ "$ty" = snell ] && inf "上方为 Surge 节点配置"
  [ -n "$mh" ] && is_self "$CERTS/$mh.crt" && warn "自签证书 (SNI: $mh，连接地址为服务器 IP)：VLESS 链接已附证书指纹 (pcs)；Hysteria2 链接已附证书指纹 (pinSHA256)；AnyTLS 需在客户端允许不安全连接"
  inf "请在防火墙 / 安全组放行上述端口"
}

# ── 入站列表 / 删除 ──
list_inbounds() {
  local n
  n=$(n_inb)
  if [ "${n:-0}" -eq 0 ]; then inf "暂无入站"; return 1; fi
  jq -r '.inbounds|to_entries[]|"\(.key+1)\t\(.value.tag)"' "$CFG" \
    | while IFS=$'\t' read -r i t; do item "$i" "$t"; done
  item 0 "返回上级"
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
  ok "已删除 $PICKED"
  reload
}

# ── 证书 / 服务 / 更新 / 卸载 ──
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
         if [ -n "$used" ]; then err "该证书正被入站使用"; continue; fi
         if yn "确认删除证书 $d?" n; then
           [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --remove -d "$d" --ecc >/dev/null 2>&1
           rm -rf "$ACME_HOME/${d}_ecc"
           rm -f "$CERTS/$d.crt" "$CERTS/$d.key"; ok "已删除证书 $d"
         fi ;;
      0|q|Q) return ;;
      *) err "无效选项" ;;
    esac
  done
}

menu_svc() {
  local c
  while :; do
    screen "服务控制"
    item 1 "启动服务"
    item 2 "停止服务"
    item 3 "重启服务"
    item 4 "实时日志"
    sel c
    case $c in
      1) reload start ;;
      2) svc stop; ok "已停止" ;;
      3) reload ;;
      4) logs_live ;;
      0|q|Q) return ;;
      *) err "无效选项" ;;
    esac
  done
}

# 更新内核：版本一致时不下载
menu_update() {
  local tag
  screen "更新内核"
  tag=$(latest_tag) || { err "获取最新版本失败，请检查网络"; return; }
  refresh_ver
  if [ "$XVER" = "${tag#v}" ]; then
    ok "已是最新版本 v$XVER"; return
  fi
  dim "v${XVER:-?} → $tag"
  core_install "$tag" || return
  svc_write
  reload
}

acme_cron() { crontab -l 2>/dev/null | grep -qF "$ACME_HOME"; }

# 严格卸载: 服务、定时任务、目录与数据、(本脚本创建的)用户与组，并逐项验证
menu_uninstall() {
  local rmuser=0 rmgroup=0 left=0 p
  screen "卸载程序"
  yn "确认卸载 sing-box 并删除全部数据?" n || return
  if [ -f "$MARK" ]; then
    grep -qx user "$MARK" && rmuser=1
    grep -qx group "$MARK" && rmgroup=1
  fi
  svc stop
  # ACME: 官方卸载 + 兜底清理 crontab 中的残留条目
  [ -x "$ACME_HOME/acme.sh" ] && "$ACME_HOME/acme.sh" --home "$ACME_HOME" --uninstall >/dev/null 2>&1
  if acme_cron; then crontab -l 2>/dev/null | grep -vF "$ACME_HOME" | crontab -; fi
  # 服务文件
  if [ "$INIT" = systemd ]; then
    systemctl disable $SVC >/dev/null 2>&1
    rm -f /etc/systemd/system/$SVC.service
    systemctl daemon-reload; systemctl reset-failed $SVC >/dev/null 2>&1
  else
    rc-update del $SVC default >/dev/null 2>&1
    rm -f /etc/init.d/$SVC /run/$SVC.pid
  fi
  rm -rf "$DIR"
  # 用户 / 组 (仅当由本脚本创建)
  if [ $rmuser = 1 ]; then
    pkill -u "$USR" >/dev/null 2>&1
    if [ "$PM" = apt ]; then userdel "$USR" >/dev/null 2>&1; else deluser "$USR" >/dev/null 2>&1; fi
  fi
  if [ $rmgroup = 1 ]; then
    if [ "$PM" = apt ]; then groupdel "$USR" >/dev/null 2>&1; else delgroup "$USR" >/dev/null 2>&1; fi
  fi
  # 验证
  for p in "$DIR" /etc/systemd/system/$SVC.service /etc/init.d/$SVC; do
    [ -e "$p" ] && { warn "残留 $p"; left=1; }
  done
  if [ $rmuser = 1 ] && id "$USR" >/dev/null 2>&1; then warn "残留用户 $USR"; left=1; fi
  if [ $rmgroup = 1 ] && grep -q "^$USR:" /etc/group; then warn "残留用户组 $USR"; left=1; fi
  if acme_cron; then warn "残留定时任务"; left=1; fi
  if [ $left = 0 ]; then ok "已卸载"; fi
  exit 0
}

# ── 主菜单 ──
# 主界面只显示菜单；子操作若产生结果 (链接、日志等)，等用户确认后再返回并清空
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
    item 2 "入站列表"
    item 3 "删除入站"
    hr
    item 4 "网络设置"
    item 5 "证书管理"
    item 6 "服务控制"
    item 7 "更新内核"
    item 8 "卸载程序" "$R"
    hr
    sel c 退出脚本
    case $c in
      1) menu_add; pause ;;
      2) menu_list; pause ;;
      3) menu_del; pause ;;
      4) menu_net ;;
      5) menu_cert ;;
      6) menu_svc ;;
      7) menu_update; pause ;;
      8) menu_uninstall ;;
      0|q|Q) exit 0 ;;
      *) err "无效选项" ;;
    esac
  done
}

main() {
  local fresh=0
  trap on_int INT
  [ -t 0 ] || { echo "请下载后在终端中运行: bash sing-box.sh"; exit 1; }
  detect
  if [ ! -x "$BIN" ]; then
    fresh=1
    screen "安装内核"
    yn "未检测到 sing-box，是否立即安装?" y || exit 0
  fi
  deps
  ensure_user
  if [ $fresh = 1 ]; then
    core_install || exit 1
    cfg_init
    svc_write
    ok "安装完成，下一步请新增入站"
  else
    cfg_init
    refresh_ver
  fi
  menu_main
}

[ "${BASH_SOURCE[0]:-$0}" = "$0" ] && main "$@"
