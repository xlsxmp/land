#!/bin/sh
# Alpine 默认没有 bash：先自动安装并用 bash 重新执行
if [ -z "$BASH_VERSION" ]; then
  if ! command -v bash >/dev/null 2>&1 && command -v apk >/dev/null 2>&1; then
    apk add --no-cache bash >/dev/null 2>&1
  fi
  command -v bash >/dev/null 2>&1 || { echo "需要 bash，请先安装后重试"; exit 1; }
  exec bash "$0" "$@"
fi
#
# Shadowsocks 落地机一键脚本（Debian / Ubuntu / Alpine）
#
# 用途:
#   装在「出口 VPS」（落地机）上，作为 Shadowsocks 服务端（纯 TCP 链路，不依赖 UDP）。
#   服务端使用 sing-box（单个二进制，Debian / Alpine 通用）。
#   安装完成会输出一条 ss:// 链接，粘贴到 ArgoX Lite:  argox -w → 7 → 5（自有 VPS 落地）。
#   入口机的流量经链式出站到这台 VPS，目标站看到的出口 IP 就是这台 VPS 的 IP。
#
# 用法:
#   bash ss-exit.sh                 交互菜单（首次运行即安装）
#   bash ss-exit.sh install         安装
#   bash ss-exit.sh show            查看连接信息（ss:// 链接）
#   bash ss-exit.sh reset           重置密码（可同时换端口 / 加密方式）
#   bash ss-exit.sh status          查看运行状态
#   bash ss-exit.sh uninstall       卸载
#   安装后也可直接用快捷命令:  ss-exit
#
# 非交互安装: 预先导出变量即可跳过对应提问，例如
#   SS_PORT=443 SS_METHOD=chacha20-ietf-poly1305 SS_ENDPOINT=1.2.3.4 bash ss-exit.sh install
#
# 加密方式（SS_METHOD）:
#   chacha20-ietf-poly1305（默认）  与时间无关，兼容性最好，LXC / NAT 小鸡首选
#   aes-256-gcm / aes-128-gcm        有 AES 硬件加速时更快
#   2022-blake3-aes-128-gcm 等       新协议，抗重放更好，但要求两端时间误差 < 30 秒
#
# 防火墙: 自动处理 ufw / firewalld；云厂商安全组（如 AWS）要自己放行 TCP 端口（建议同时放行 UDP）

VERSION='1.0'

SB_VERSION="${SINGBOX_VERSION:-1.14.2}"
GH_PROXY="${GH_PROXY:-}"
DIR="${SS_DIR:-/etc/ss-exit}"
SB_BIN="${DIR}/sing-box"
CONF="${DIR}/config.json"
ENV_FILE="${DIR}/ss-exit.env"
SELF_COPY="${DIR}/ss-exit.sh"
SVC='argox-ss'
PORT_DEFAULT='443'
METHOD_DEFAULT='chacha20-ietf-poly1305'

# ---------------------------------------------------------------- 基础工具
warning() { echo -e "\033[31m\033[01m$*\033[0m"; }
error()   { echo -e "\033[31m\033[01m$*\033[0m"; exit 1; }
info()    { echo -e "\033[32m\033[01m$*\033[0m"; }
hint()    { echo -e "\033[33m\033[01m$*\033[0m"; }
reading() { read -rp "$(info "$1")" "$2"; }
ask()     { local _v=$1; shift; [ -n "${!_v}" ] || reading " $* " "$_v"; }

check_root() { [ "$(id -u)" = 0 ] || error "\n 必须以 root 运行，可先执行 sudo -i \n"; }

check_system() {
  local sys=''
  [ -s /etc/os-release ] && sys=$(. /etc/os-release; echo "${ID} ${ID_LIKE}")
  sys=${sys,,}
  if   [[ $sys =~ alpine ]]; then SYSTEM=Alpine
  elif [[ $sys =~ debian|ubuntu ]]; then SYSTEM=Debian
  else error "\n 仅支持 Debian / Ubuntu / Alpine \n"; fi
}

check_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  SB_ARCH=amd64 ;;
    aarch64|arm64) SB_ARCH=arm64 ;;
    armv7l)        SB_ARCH=armv7 ;;
    *) error "\n 暂不支持的架构: $(uname -m) \n" ;;
  esac
}

is_installed() { [ -s "$ENV_FILE" ] && [ -x "$SB_BIN" ] && [ -s "$CONF" ]; }
load_env()     { [ -s "$ENV_FILE" ] && . "$ENV_FILE"; }

save_env() {
  local k
  mkdir -p "$DIR"
  : > "$ENV_FILE"; chmod 600 "$ENV_FILE"
  for k in SS_PORT SS_METHOD SS_PASS SS_ENDPOINT; do printf '%s=%q\n' "$k" "${!k}" >> "$ENV_FILE"; done
}

svc_do() { # enable | restart | stop | disable | status
  local act=$1
  if [ "$SYSTEM" = Alpine ]; then
    case "$act" in
      enable)  rc-update add "$SVC" default >/dev/null 2>&1; rc-service "$SVC" restart >/dev/null 2>&1 ;;
      restart) rc-service "$SVC" restart >/dev/null 2>&1 ;;
      stop)    rc-service "$SVC" stop >/dev/null 2>&1 ;;
      disable) rc-service "$SVC" stop >/dev/null 2>&1; rc-update del "$SVC" default >/dev/null 2>&1 ;;
      status)  rc-service "$SVC" status >/dev/null 2>&1 ;;
    esac
  else
    case "$act" in
      enable)  systemctl daemon-reload; systemctl enable "$SVC" >/dev/null 2>&1; systemctl restart "$SVC" >/dev/null 2>&1 ;;
      restart) systemctl restart "$SVC" >/dev/null 2>&1 ;;
      stop)    systemctl stop "$SVC" >/dev/null 2>&1 ;;
      disable) systemctl disable --now "$SVC" >/dev/null 2>&1 ;;
      status)  systemctl is-active --quiet "$SVC" ;;
    esac
  fi
}

# ---------------------------------------------------------------- 依赖 / 下载 sing-box
install_deps() {
  info "\n 安装依赖 ..."
  if [ "$SYSTEM" = Alpine ]; then
    apk update >/dev/null 2>&1
    apk add --no-cache wget tar ca-certificates iproute2 bash >/dev/null 2>&1 || error "\n 依赖安装失败（请检查 apk 源） \n"
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1
    apt-get install -y wget tar ca-certificates iproute2 >/dev/null 2>&1 || error "\n 依赖安装失败（请检查 apt 源） \n"
  fi
  local c
  for c in wget tar ss base64; do command -v "$c" >/dev/null 2>&1 || error "\n 依赖 $c 安装失败 \n"; done
}

download_singbox() {
  local base url bin tmp="${DIR}/dl" urls=()
  rm -rf "$tmp"; mkdir -p "$tmp"
  base="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/sing-box-${SB_VERSION}-linux-${SB_ARCH}"
  if [ -n "$SINGBOX_URL" ]; then urls=("$SINGBOX_URL")
  else
    [ "$SYSTEM" = Alpine ] && urls+=("${base}-musl.tar.gz")   # Alpine(musl) 优先 musl 构建，不存在则回退
    urls+=("${base}.tar.gz")
  fi
  for url in "${urls[@]}"; do
    wget -qO "$tmp/sb.pkg" "${GH_PROXY}${url}" && [ -s "$tmp/sb.pkg" ] && break
    rm -f "$tmp/sb.pkg"
  done
  [ -s "$tmp/sb.pkg" ] || error "\n 下载 sing-box ${SB_VERSION} 失败（可设置 GH_PROXY 或 SINGBOX_URL 后重试） \n"
  if tar -tzf "$tmp/sb.pkg" >/dev/null 2>&1; then
    tar -xzf "$tmp/sb.pkg" -C "$tmp" || error "\n 解压 sing-box 失败 \n"
    bin=$(find "$tmp" -type f -name sing-box | head -n1)
  else
    bin="$tmp/sb.pkg"
  fi
  [ -n "$bin" ] && [ -f "$bin" ] || error "\n 安装包内没有找到 sing-box 可执行文件 \n"
  cp -f "$bin" "${SB_BIN}.new" && chmod +x "${SB_BIN}.new"
  "${SB_BIN}.new" version >/dev/null 2>&1 || { rm -f "${SB_BIN}.new"; error "\n 下载的 sing-box 无法运行（架构或 libc 不匹配？） \n"; }
  mv -f "${SB_BIN}.new" "$SB_BIN"
  rm -rf "$tmp"
}

# ---------------------------------------------------------------- 输入 / 生成
is_tcp_port_in_use() { ss -nlt 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]$1\$"; }

detect_ip() {
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ip.sb; do
    ip=$(wget -qO- -T 6 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && { echo "$ip"; return 0; }
  done
  return 1
}

valid_method() {
  [[ $1 =~ ^(2022-blake3-(aes-128-gcm|aes-256-gcm|chacha20-poly1305)|aes-(128|192|256)-gcm|chacha20-ietf-poly1305|xchacha20-ietf-poly1305)$ ]]
}

gen_password() { # 按加密方式生成合规密码（2022 系列要求固定长度的 base64 密钥）
  case "$1" in
    2022-blake3-aes-128-gcm)                                  head -c 16 /dev/urandom | base64 | tr -d '\n' ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)    head -c 32 /dev/urandom | base64 | tr -d '\n' ;;
    *) head -c 1024 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 24 ;;
  esac
}

input_port() {
  local n=0
  while true; do
    ((n++)); [ "$n" -gt 5 ] && error "\n 输入错误次数过多，退出 \n"
    ask SS_PORT "请输入 Shadowsocks 监听端口（TCP，默认 ${PORT_DEFAULT}）:"
    SS_PORT=${SS_PORT:-$PORT_DEFAULT}
    if [[ $SS_PORT =~ ^[0-9]+$ ]] && [ "$SS_PORT" -ge 1 ] && [ "$SS_PORT" -le 65535 ]; then
      is_tcp_port_in_use "$SS_PORT" || break
      warning " TCP 端口 ${SS_PORT} 已被占用（如有网站在用 443，请换一个端口）"
    else
      warning " 端口不合法"
    fi
    unset SS_PORT
  done
}

input_method() {
  if [ -z "$SS_METHOD" ]; then
    hint "\n 加密方式:\n 1. chacha20-ietf-poly1305（默认，与时间无关，兼容性最好）\n 2. aes-256-gcm\n 3. 2022-blake3-aes-128-gcm（新协议，要求两端时间误差 < 30 秒）"
    reading "\n 请选择 [1-3]，默认 1: " c
    case "$c" in 2) SS_METHOD=aes-256-gcm ;; 3) SS_METHOD=2022-blake3-aes-128-gcm ;; *) SS_METHOD=$METHOD_DEFAULT ;; esac
  fi
  valid_method "$SS_METHOD" || error "\n 不支持的加密方式: ${SS_METHOD} \n"
}

input_endpoint() {
  local def=''
  [ -n "$SS_ENDPOINT" ] || def=$(detect_ip)
  if [ -z "$SS_ENDPOINT" ]; then
    if [ -n "$def" ]; then reading " 请输入落地机公网 IP 或域名（默认 ${def}）: " SS_ENDPOINT
    else reading " 未能自动获取公网 IP，请输入落地机公网 IP 或域名: " SS_ENDPOINT; fi
  fi
  SS_ENDPOINT=${SS_ENDPOINT:-$def}
  SS_ENDPOINT=${SS_ENDPOINT//[[:space:]]/}
  [ -n "$SS_ENDPOINT" ] || error "\n 必须提供公网 IP 或域名 \n"
}

# ---------------------------------------------------------------- 配置 / 守护进程 / 防火墙
gen_config() {
  local listen='0.0.0.0'
  [ "${SS_LISTEN:-auto}" = auto ] && [ -f /proc/net/if_inet6 ] && listen='::'
  [ -n "$SS_LISTEN" ] && [ "$SS_LISTEN" != auto ] && listen=$SS_LISTEN
  mkdir -p "$DIR"; umask 077
  cat > "$CONF" << EOF
{
  "log": { "level": "warn", "timestamp": true },
  "dns": { "servers": [ { "type": "local", "tag": "local" } ] },
  "inbounds": [
    {
      "type": "shadowsocks",
      "tag": "ss-in",
      "listen": "${listen}",
      "listen_port": ${SS_PORT},
      "method": "${SS_METHOD}",
      "password": "${SS_PASS}"
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": { "default_domain_resolver": "local", "final": "direct" }
}
EOF
  chmod 600 "$CONF"
}

write_daemon() {
  if [ "$SYSTEM" = Alpine ]; then
    cat > "/etc/init.d/${SVC}" << EOF
#!/sbin/openrc-run

name="${SVC}"
command="${SB_BIN}"
command_args="run -c ${CONF}"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="${DIR}/ss.log"
error_log="${DIR}/ss.log"

depend() {
    need net
    after firewall
}
EOF
    chmod +x "/etc/init.d/${SVC}"
  else
    cat > "/etc/systemd/system/${SVC}.service" << EOF
[Unit]
Description=ArgoX Shadowsocks exit (sing-box)
After=network.target network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${DIR}
ExecStart=${SB_BIN} run -c ${CONF}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  fi
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow "${SS_PORT}/tcp" >/dev/null 2>&1 && ufw allow "${SS_PORT}/udp" >/dev/null 2>&1 && info " 已在 ufw 放行 ${SS_PORT}（TCP+UDP）"
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${SS_PORT}/tcp" --add-port="${SS_PORT}/udp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && info " 已在 firewalld 放行 ${SS_PORT}（TCP+UDP）"
  fi
  hint " 提醒: 如果服务商有云防火墙 / 安全组（如 AWS 安全组），请手动放行 TCP ${SS_PORT}（建议同时放行 UDP）"
}

# 应用配置: 生成 -> sing-box 自检 -> 重启；监听失败时回退到 0.0.0.0（本机没有 IPv6 的情况）
apply_config() {
  local out w=0
  gen_config
  out=$("$SB_BIN" check -c "$CONF" 2>&1) || { warning " sing-box 配置自检失败:\n$(head -n 10 <<< "$out")"; return 1; }
  svc_do enable
  while [ "$w" -lt 8 ] && ! is_tcp_port_in_use "$SS_PORT"; do sleep 1; w=$((w + 1)); done
  if ! is_tcp_port_in_use "$SS_PORT"; then
    if [ -z "$SS_LISTEN" ]; then
      hint " 监听 :: 失败，回退到仅 IPv4（0.0.0.0）重试 ..."
      SS_LISTEN=0.0.0.0 gen_config
      svc_do restart; w=0
      while [ "$w" -lt 8 ] && ! is_tcp_port_in_use "$SS_PORT"; do sleep 1; w=$((w + 1)); done
    fi
  fi
  is_tcp_port_in_use "$SS_PORT" || { warning " 服务没有开始监听 TCP ${SS_PORT}，请查看日志: $([ "$SYSTEM" = Alpine ] && echo "tail -n 30 ${DIR}/ss.log" || echo "journalctl -u ${SVC} -n 30 --no-pager")"; return 1; }
  return 0
}

# ---------------------------------------------------------------- ss:// 链接
build_uri() {
  local host=$SS_ENDPOINT ui
  [[ $host == *:* ]] && host="[${host}]"
  if [[ $SS_METHOD == 2022-* ]]; then
    # 2022 系列: userinfo 为 method:password，password 做百分号编码
    ui="${SS_METHOD}:$(printf '%s' "$SS_PASS" | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g')"
  else
    # 传统 AEAD（SIP002）: base64url(method:password)，不带 = 填充
    ui=$(printf '%s' "${SS_METHOD}:${SS_PASS}" | base64 | tr -d '\n=' | tr '+/' '-_')
  fi
  echo "ss://${ui}@${host}:${SS_PORT}#Exit-${SS_ENDPOINT}"
}

show_info() {
  is_installed || error "\n 尚未安装 \n"
  load_env
  info "\n ===== Shadowsocks 落地信息 ====="
  echo " 地址   : ${SS_ENDPOINT}"
  echo " 端口   : ${SS_PORT}（TCP）"
  echo " 加密   : ${SS_METHOD}"
  echo " 密码   : ${SS_PASS}"
  echo
  info " ss:// 链接（复制整行）:"
  build_uri
  info " ================================="
  hint "\n 在入口机（运行 ArgoX 的那台）上导入:\n   argox -w  →  选 7（切换来源）→ 选 5（自有 VPS 落地）→ 粘贴上面的 ss:// 链接\n 连通性测试通过后，出口 IP 应为 ${SS_ENDPOINT}。\n 注意: 云厂商安全组要放行 TCP ${SS_PORT}。\n"
}

# ---------------------------------------------------------------- 安装 / 重置 / 状态 / 卸载
create_shortcut() {
  local self; self=$(readlink -f "$0" 2>/dev/null)
  if [ -f "$self" ] && [ "$self" != "$SELF_COPY" ]; then
    cp -f "$self" "$SELF_COPY" && chmod +x "$SELF_COPY"
    ln -sf "$SELF_COPY" /usr/bin/ss-exit
    info " 已创建快捷命令: ss-exit"
  fi
}

install_all() {
  is_installed && error "\n 已安装，请使用 ss-exit 管理 \n"
  info "\n Shadowsocks 落地机一键脚本 ${VERSION}\n"
  install_deps
  mkdir -p "$DIR"
  check_arch
  input_port
  input_method
  input_endpoint
  info "\n 下载 sing-box ${SB_VERSION} ..."
  download_singbox
  SS_PASS=${SS_PASS:-$(gen_password "$SS_METHOD")}
  write_daemon
  save_env
  apply_config || error "\n 启动失败，已退出（可重新运行脚本再试） \n"
  open_firewall
  create_shortcut
  info "\n Shadowsocks 已运行: TCP ${SS_PORT}（${SS_METHOD}）"
  show_info
}

reset_pass() {
  is_installed || error "\n 尚未安装 \n"
  load_env
  local old_port=$SS_PORT old_method=$SS_METHOD np='' nm=''
  hint "\n 当前端口 ${SS_PORT}，加密方式 ${SS_METHOD}。直接回车保持不变。"
  reading " 新端口: " np
  if [ -n "$np" ]; then
    if [[ $np =~ ^[0-9]+$ ]] && [ "$np" -ge 1 ] && [ "$np" -le 65535 ] && ! is_tcp_port_in_use "$np"; then SS_PORT=$np
    else warning " 端口无效或已被占用，保持 ${SS_PORT}"; fi
  fi
  reading " 新加密方式（如 aes-256-gcm、2022-blake3-aes-128-gcm）: " nm
  if [ -n "$nm" ]; then valid_method "$nm" && SS_METHOD=$nm || warning " 不支持的加密方式，保持 ${SS_METHOD}"; fi
  SS_PASS=$(gen_password "$SS_METHOD")
  save_env
  if apply_config; then
    [ "$SS_PORT" != "$old_port" ] && open_firewall
    info " 已重置密码"
    show_info
  else
    warning " 应用失败，请检查配置（原端口 ${old_port}，原加密 ${old_method}）"
  fi
}

show_status() {
  is_installed || error "\n 尚未安装 \n"
  load_env
  svc_do status && info " 服务运行中" || warning " 服务未运行"
  hint " 监听: TCP ${SS_PORT} | 加密: ${SS_METHOD} | 版本: $("$SB_BIN" version 2>/dev/null | awk 'NR==1{print $3}')"
  is_tcp_port_in_use "$SS_PORT" && info " 端口 ${SS_PORT} 正在监听" || warning " 端口 ${SS_PORT} 没有监听"
}

uninstall_all() {
  is_installed || error "\n 尚未安装 \n"
  local c; reading "\n 确认卸载 Shadowsocks 落地服务？[y/N]: " c
  [[ ${c,,} = y ]] || { info " 已取消"; return; }
  svc_do disable
  if [ "$SYSTEM" = Alpine ]; then rm -f "/etc/init.d/${SVC}"
  else rm -f "/etc/systemd/system/${SVC}.service"; systemctl daemon-reload; fi
  rm -rf "$DIR" /usr/bin/ss-exit
  info "\n 已卸载 \n"
}

# ---------------------------------------------------------------- 菜单 / 入口
menu() {
  local c
  echo; info " Shadowsocks 落地机一键脚本 ${VERSION}"
  if is_installed; then
    load_env
    svc_do status && hint " 状态: 运行中（TCP ${SS_PORT}）" || hint " 状态: 未运行"
    hint "\n 1. 查看连接信息（ss:// 链接）\n 2. 重置密码 / 换端口 / 换加密方式\n 3. 查看运行状态\n 4. 重启服务\n 5. 卸载\n 0. 退出"
    reading "\n 请选择: " c
    case "$c" in
      1) show_info ;; 2) reset_pass ;; 3) show_status ;;
      4) svc_do restart && info " 已重启" ;; 5) uninstall_all ;; *) exit 0 ;;
    esac
  else
    hint "\n 1. 安装（Shadowsocks 服务端，纯 TCP，输出 ss:// 链接）\n 0. 退出"
    reading "\n 请选择: " c
    [ "$c" = 1 ] && install_all || exit 0
  fi
}

main() {
  check_root; check_system
  case "$1" in
    install)   install_all ;;
    show)      show_info ;;
    reset)     reset_pass ;;
    status)    show_status ;;
    uninstall) uninstall_all ;;
    *)         menu ;;
  esac
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
