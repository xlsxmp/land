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
# WireGuard 落地机一键脚本（Debian / Ubuntu / Alpine）
#
# 用途:
#   装在「出口 VPS」（落地机）上，作为 WireGuard 服务端并开启 NAT 转发。
#   生成的客户端 .conf 直接导入 ArgoX Lite:  argox -w → 7 → 2（自定义 WireGuard 配置文件）。
#   入口机的流量经链式出站到这台 VPS，目标站看到的出口 IP 就是这台 VPS 的 IP。
#
# 用法:
#   bash wg-exit.sh                 交互菜单（首次运行即安装）
#   bash wg-exit.sh add  <名称>     新增客户端
#   bash wg-exit.sh show [名称]     查看 / 导出客户端配置
#   bash wg-exit.sh del  <名称>     删除客户端
#   bash wg-exit.sh status          查看运行状态
#   bash wg-exit.sh uninstall       卸载
#   安装后也可直接用快捷命令:  argox-wg
#
# 非交互安装: 预先导出变量即可跳过对应提问，例如
#   WG_PORT=51820 WG_ENDPOINT=1.2.3.4 WG_MTU=1380 CLIENT_NAME=entry1 bash wg-exit.sh install
#   WG_V6=0   强制不启用 IPv6（默认自动检测：本机有全局 IPv6 才启用）
#
# 说明:
#   - 内核没有 WireGuard 模块（部分 OpenVZ/LXC 容器）时，自动改用 wireguard-go（用户态），需要 /dev/net/tun
#   - 防火墙: 自动处理 ufw / firewalld；云厂商安全组要自己放行 UDP 端口
#   - 隧道内网段 10.66.66.0/24（IPv6: fd66:66:66::/64），服务端 10.66.66.1

VERSION='1.0'

WG_IF='wg0'
WG_DIR="${WG_DIR:-/etc/wireguard}"
ENV_FILE="${WG_DIR}/argox-exit.env"
CLIENT_DIR="${WG_DIR}/clients"
SELF_COPY="${WG_DIR}/argox-wg.sh"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-argox-wg.conf}"
V4_BASE='10.66.66'
V6_PREFIX='fd66:66:66::'
WG_PORT_DEFAULT='51820'
WG_MTU_DEFAULT='1380'

# ---------------------------------------------------------------- 基础工具
warning() { echo -e "\033[31m\033[01m$*\033[0m"; }
error()   { echo -e "\033[31m\033[01m$*\033[0m"; exit 1; }
info()    { echo -e "\033[32m\033[01m$*\033[0m"; }
hint()    { echo -e "\033[33m\033[01m$*\033[0m"; }
reading() { read -rp "$(info "$1")" "$2"; }
# ask 变量名 提示语 —— 变量已有值（环境变量预置）则跳过提问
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

is_installed() { [ -s "$ENV_FILE" ] && [ -s "${WG_DIR}/${WG_IF}.conf" ]; }

load_env() { [ -s "$ENV_FILE" ] && . "$ENV_FILE"; }

save_env() {
  local k
  mkdir -p "$WG_DIR"
  : > "$ENV_FILE"; chmod 600 "$ENV_FILE"
  for k in WG_PORT WG_ENDPOINT WG_MTU WG_NIC WG_V6; do printf '%s=%q\n' "$k" "${!k}" >> "$ENV_FILE"; done
}

# 服务管理: svc_do enable|restart|stop|disable|status
svc_do() {
  local act=$1
  if [ "$SYSTEM" = Alpine ]; then
    local s="wg-quick.${WG_IF}"
    case "$act" in
      enable)  ln -sf /etc/init.d/wg-quick "/etc/init.d/${s}"; rc-update add "$s" default >/dev/null 2>&1; rc-service "$s" restart >/dev/null 2>&1 ;;
      restart) rc-service "$s" restart >/dev/null 2>&1 ;;
      stop)    rc-service "$s" stop >/dev/null 2>&1 ;;
      disable) rc-service "$s" stop >/dev/null 2>&1; rc-update del "$s" default >/dev/null 2>&1; rm -f "/etc/init.d/${s}" ;;
      status)  ip link show "$WG_IF" >/dev/null 2>&1 ;;
    esac
  else
    local s="wg-quick@${WG_IF}"
    case "$act" in
      enable)  systemctl enable "$s" >/dev/null 2>&1; systemctl restart "$s" >/dev/null 2>&1 ;;
      restart) systemctl restart "$s" >/dev/null 2>&1 ;;
      stop)    systemctl stop "$s" >/dev/null 2>&1 ;;
      disable) systemctl disable --now "$s" >/dev/null 2>&1 ;;
      status)  ip link show "$WG_IF" >/dev/null 2>&1 ;;
    esac
  fi
}

# ---------------------------------------------------------------- 安装依赖 / 内核检查
install_deps() {
  info "\n 安装依赖 ..."
  if [ "$SYSTEM" = Alpine ]; then
    apk update >/dev/null 2>&1
    apk add --no-cache wireguard-tools wireguard-tools-openrc iptables ip6tables iproute2 bash wget ca-certificates >/dev/null 2>&1 \
      || apk add --no-cache wireguard-tools iptables ip6tables iproute2 bash wget ca-certificates >/dev/null 2>&1 \
      || error "\n 依赖安装失败（请检查 apk 源，需要 community 仓库） \n"
    [ -e /etc/init.d/wg-quick ] || error "\n 缺少 OpenRC 服务脚本 /etc/init.d/wg-quick（wireguard-tools-openrc 安装失败） \n"
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1
    apt-get install -y wireguard-tools iptables iproute2 wget ca-certificates >/dev/null 2>&1 \
      || error "\n 依赖安装失败（请检查 apt 源） \n"
  fi
  command -v wg >/dev/null 2>&1 && command -v wg-quick >/dev/null 2>&1 || error "\n wireguard-tools 安装失败 \n"
}

# 内核自带 WireGuard 最好；没有就回退到 wireguard-go（wg-quick 在内核不支持时会自动调用它）
check_wg_kernel() {
  modprobe wireguard >/dev/null 2>&1
  if ip link add wgtest0 type wireguard >/dev/null 2>&1; then
    ip link del wgtest0 >/dev/null 2>&1
    return 0
  fi
  warning "\n 当前内核不支持 WireGuard（可能是 OpenVZ/LXC 容器），尝试改用 wireguard-go（用户态）..."
  if [ "$SYSTEM" = Alpine ]; then apk add --no-cache wireguard-go >/dev/null 2>&1
  else apt-get install -y wireguard-go >/dev/null 2>&1; fi
  command -v wireguard-go >/dev/null 2>&1 || error "\n 安装 wireguard-go 失败。请换用支持 WireGuard 的内核/虚拟化（KVM），或改用 Shadowsocks / Hysteria2 作为落地 \n"
  [ -c /dev/net/tun ] || error "\n 没有 /dev/net/tun，请在服务商面板开启 TUN/TAP 后重试 \n"
  hint " 已使用 wireguard-go 用户态实现（性能低于内核版）"
}

# ---------------------------------------------------------------- 网络信息 / 输入
is_udp_port_in_use() { ss -nlu 2>/dev/null | awk 'NR>1{print $5}' | grep -qE "[:.]$1\$"; }

default_nic() {
  local nic
  nic=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$nic" ] || nic=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  echo "$nic"
}

detect_ip() {
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ip.sb; do
    ip=$(wget -qO- -T 6 "$u" 2>/dev/null | tr -d '[:space:]')
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && { echo "$ip"; return 0; }
  done
  return 1
}

# 本机有全局 IPv6 默认路由才启用 IPv6（WG_V6=0/1 可强制覆盖）
detect_v6() {
  [ -n "$WG_V6" ] && return 0
  if ip -6 route show default 2>/dev/null | grep -q . && ip -6 addr show scope global 2>/dev/null | grep -q inet6; then WG_V6=1; else WG_V6=0; fi
}

input_port() {
  local n=0
  while true; do
    ((n++)); [ "$n" -gt 5 ] && error "\n 输入错误次数过多，退出 \n"
    ask WG_PORT "请输入 WireGuard 监听端口（UDP，默认 ${WG_PORT_DEFAULT}）:"
    WG_PORT=${WG_PORT:-$WG_PORT_DEFAULT}
    if [[ $WG_PORT =~ ^[0-9]+$ ]] && [ "$WG_PORT" -ge 1 ] && [ "$WG_PORT" -le 65535 ]; then
      is_udp_port_in_use "$WG_PORT" || break
      warning " UDP 端口 ${WG_PORT} 已被占用"
    else
      warning " 端口不合法"
    fi
    unset WG_PORT
  done
}

input_endpoint() {
  local def=''
  [ -n "$WG_ENDPOINT" ] || def=$(detect_ip)
  if [ -z "$WG_ENDPOINT" ]; then
    if [ -n "$def" ]; then reading " 请输入落地机公网 IP 或域名（默认 ${def}）: " WG_ENDPOINT
    else reading " 未能自动获取公网 IP，请输入落地机公网 IP 或域名: " WG_ENDPOINT; fi
  fi
  WG_ENDPOINT=${WG_ENDPOINT:-$def}
  WG_ENDPOINT=${WG_ENDPOINT//[[:space:]]/}
  [ -n "$WG_ENDPOINT" ] || error "\n 必须提供公网 IP 或域名 \n"
}

input_mtu() {
  WG_MTU=${WG_MTU:-$WG_MTU_DEFAULT}
  [[ $WG_MTU =~ ^[0-9]+$ ]] && [ "$WG_MTU" -ge 1280 ] && [ "$WG_MTU" -le 1500 ] || { warning " MTU 无效，使用 ${WG_MTU_DEFAULT}"; WG_MTU=$WG_MTU_DEFAULT; }
}

# ---------------------------------------------------------------- 系统设置: 转发 / 防火墙
setup_sysctl() {
  mkdir -p "$(dirname "$SYSCTL_FILE")"
  {
    echo 'net.ipv4.ip_forward=1'
    if [ "$WG_V6" = 1 ]; then
      echo 'net.ipv6.conf.all.forwarding=1'
      # 开启 IPv6 转发后，依赖 RA 获取地址/路由的机器会丢失 IPv6 连通性，必须设为 2
      echo "net.ipv6.conf.${WG_NIC}.accept_ra=2"
    fi
  } > "$SYSCTL_FILE"
  sysctl -q -p "$SYSCTL_FILE" >/dev/null 2>&1
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow "${WG_PORT}/udp" >/dev/null 2>&1 && info " 已在 ufw 放行 UDP ${WG_PORT}"
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${WG_PORT}/udp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && info " 已在 firewalld 放行 UDP ${WG_PORT}"
  fi
  hint " 提醒: 如果服务商有云防火墙 / 安全组，请手动放行 UDP ${WG_PORT}"
}

# ---------------------------------------------------------------- 服务端配置
gen_server_conf() {
  local addr="${V4_BASE}.1/24" f="${WG_DIR}/${WG_IF}.conf"
  [ "$WG_V6" = 1 ] && addr="${addr}, ${V6_PREFIX}1/64"
  mkdir -p "$WG_DIR"; chmod 700 "$WG_DIR"
  [ -s "${WG_DIR}/server.key" ] || { umask 077; wg genkey > "${WG_DIR}/server.key"; }
  wg pubkey < "${WG_DIR}/server.key" > "${WG_DIR}/server.pub"

  umask 077
  cat > "$f" << EOF
[Interface]
Address = ${addr}
ListenPort = ${WG_PORT}
PrivateKey = $(cat "${WG_DIR}/server.key")
PostUp = iptables -t nat -C POSTROUTING -s ${V4_BASE}.0/24 -o ${WG_NIC} -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s ${V4_BASE}.0/24 -o ${WG_NIC} -j MASQUERADE
PostUp = iptables -C FORWARD -i %i -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i %i -j ACCEPT
PostUp = iptables -C FORWARD -o %i -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -o %i -j ACCEPT
PostUp = iptables -t mangle -C FORWARD -o ${WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || iptables -t mangle -A FORWARD -o ${WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || true
PostDown = iptables -t nat -D POSTROUTING -s ${V4_BASE}.0/24 -o ${WG_NIC} -j MASQUERADE 2>/dev/null || true
PostDown = iptables -D FORWARD -i %i -j ACCEPT 2>/dev/null || true
PostDown = iptables -D FORWARD -o %i -j ACCEPT 2>/dev/null || true
PostDown = iptables -t mangle -D FORWARD -o ${WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
EOF
  if [ "$WG_V6" = 1 ]; then
    cat >> "$f" << EOF
PostUp = ip6tables -t nat -C POSTROUTING -s ${V6_PREFIX}/64 -o ${WG_NIC} -j MASQUERADE 2>/dev/null || ip6tables -t nat -A POSTROUTING -s ${V6_PREFIX}/64 -o ${WG_NIC} -j MASQUERADE || true
PostUp = ip6tables -C FORWARD -i %i -j ACCEPT 2>/dev/null || ip6tables -I FORWARD 1 -i %i -j ACCEPT || true
PostUp = ip6tables -C FORWARD -o %i -j ACCEPT 2>/dev/null || ip6tables -I FORWARD 1 -o %i -j ACCEPT || true
PostDown = ip6tables -t nat -D POSTROUTING -s ${V6_PREFIX}/64 -o ${WG_NIC} -j MASQUERADE 2>/dev/null || true
PostDown = ip6tables -D FORWARD -i %i -j ACCEPT 2>/dev/null || true
PostDown = ip6tables -D FORWARD -o %i -j ACCEPT 2>/dev/null || true
EOF
  fi
  chmod 600 "$f"
}

# 把服务端新配置热加载到运行中的接口（不中断已有连接）
live_reload() {
  if ip link show "$WG_IF" >/dev/null 2>&1; then
    wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF") 2>/dev/null
  fi
}

# ---------------------------------------------------------------- 客户端管理
client_endpoint() {
  local h=$WG_ENDPOINT
  [[ $h == *:* ]] && h="[${h}]"
  echo "${h}:${WG_PORT}"
}

list_clients() { ls -1 "$CLIENT_DIR" 2>/dev/null | sed 's/\.conf$//'; }

add_client() {
  local name=$1 n free='' ck cpub psk allow_s addr_c allow_c f="${WG_DIR}/${WG_IF}.conf"
  [[ $name =~ ^[A-Za-z0-9_-]+$ ]] || { warning " 客户端名称只允许字母、数字、- _"; return 1; }
  [ -e "${CLIENT_DIR}/${name}.conf" ] && { warning " 客户端 ${name} 已存在"; return 1; }

  for n in $(seq 2 254); do
    if ! grep -qF "AllowedIPs = ${V4_BASE}.${n}/32" "$f"; then free=$n; break; fi
  done
  [ -n "$free" ] || { warning " 客户端数量已满（最多 253 个）"; return 1; }

  ck=$(wg genkey); cpub=$(printf '%s' "$ck" | wg pubkey); psk=$(wg genpsk)
  allow_s="${V4_BASE}.${free}/32"; addr_c="${V4_BASE}.${free}/32"; allow_c='0.0.0.0/0'
  if [ "$WG_V6" = 1 ]; then
    allow_s="${allow_s}, ${V6_PREFIX}${free}/128"
    addr_c="${addr_c}, ${V6_PREFIX}${free}/128"
    allow_c='0.0.0.0/0, ::/0'
  fi

  {
    echo
    echo "# client: ${name}"
    echo '[Peer]'
    echo "PublicKey = ${cpub}"
    echo "PresharedKey = ${psk}"
    echo "AllowedIPs = ${allow_s}"
  } >> "$f"

  mkdir -p "$CLIENT_DIR"; chmod 700 "$CLIENT_DIR"
  umask 077
  cat > "${CLIENT_DIR}/${name}.conf" << EOF
[Interface]
PrivateKey = ${ck}
Address = ${addr_c}
MTU = ${WG_MTU}

[Peer]
PublicKey = $(cat "${WG_DIR}/server.pub")
PresharedKey = ${psk}
Endpoint = $(client_endpoint)
AllowedIPs = ${allow_c}
PersistentKeepalive = 25
EOF
  chmod 600 "${CLIENT_DIR}/${name}.conf"
  live_reload
  info " 客户端 ${name} 已创建: ${CLIENT_DIR}/${name}.conf（隧道地址 ${addr_c}）"
}

del_client() {
  local name=$1 f="${WG_DIR}/${WG_IF}.conf"
  [ -e "${CLIENT_DIR}/${name}.conf" ] || { warning " 客户端 ${name} 不存在"; return 1; }
  awk -v n="# client: ${name}" '
    $0 == n { skip = 1; next }
    skip && /^# client: / { skip = 0 }
    skip && /^\[Interface\]/ { skip = 0 }
    !skip { print }' "$f" > "${f}.new" && mv -f "${f}.new" "$f" && chmod 600 "$f"
  rm -f "${CLIENT_DIR}/${name}.conf"
  live_reload
  info " 客户端 ${name} 已删除"
}

show_client() {
  local name=$1 c
  if [ -z "$name" ]; then
    local arr; mapfile -t arr < <(list_clients)
    [ "${#arr[@]}" -gt 0 ] || { warning " 还没有客户端，请先新增"; return 1; }
    if [ "${#arr[@]}" -eq 1 ]; then name=${arr[0]}
    else
      hint "\n 现有客户端: ${arr[*]}"
      reading " 请输入要查看的客户端名称: " name
    fi
  fi
  [ -e "${CLIENT_DIR}/${name}.conf" ] || { warning " 客户端 ${name} 不存在"; return 1; }
  info "\n ===== ${CLIENT_DIR}/${name}.conf ====="
  cat "${CLIENT_DIR}/${name}.conf"
  info " ====================================="
  hint "\n 在入口机（运行 ArgoX 的那台）上导入:\n   1) 把上面的内容保存为 /root/vps-exit.conf，或直接下载:\n        scp root@${WG_ENDPOINT}:${CLIENT_DIR}/${name}.conf /root/vps-exit.conf\n   2) 运行  argox -w  →  选 7（切换来源）→ 选 2（自定义 WireGuard）→ 输入 /root/vps-exit.conf\n   3) 连通性测试通过后，出口 IP 应为 ${WG_ENDPOINT}\n"
}

# ---------------------------------------------------------------- 安装 / 状态 / 卸载
create_shortcut() {
  local self; self=$(readlink -f "$0" 2>/dev/null)
  if [ -f "$self" ] && [ "$self" != "$SELF_COPY" ]; then
    cp -f "$self" "$SELF_COPY" && chmod +x "$SELF_COPY"
    ln -sf "$SELF_COPY" /usr/bin/argox-wg
    info " 已创建快捷命令: argox-wg"
  fi
}

install_all() {
  is_installed && error "\n 已安装，请使用 argox-wg 管理 \n"
  info "\n WireGuard 落地机一键脚本 ${VERSION}\n"
  install_deps
  check_wg_kernel

  WG_NIC=$(default_nic)
  [ -n "$WG_NIC" ] || error "\n 找不到默认出口网卡（没有默认路由） \n"
  detect_v6
  input_port
  input_endpoint
  input_mtu

  gen_server_conf
  setup_sysctl
  open_firewall
  save_env
  svc_do enable
  sleep 2
  svc_do status || error "\n WireGuard 启动失败，请检查: wg-quick up ${WG_IF} \n"
  info "\n WireGuard 已运行: UDP ${WG_PORT}，出口网卡 ${WG_NIC}，IPv6: $([ "$WG_V6" = 1 ] && echo 已启用 || echo 未启用)"

  CLIENT_NAME=${CLIENT_NAME:-entry1}
  add_client "$CLIENT_NAME" || true
  create_shortcut
  show_client "$CLIENT_NAME"
}

show_status() {
  is_installed || error "\n 尚未安装 \n"
  load_env
  svc_do status && info " 服务运行中" || warning " 服务未运行"
  hint " 监听: UDP ${WG_PORT} | 出口网卡: ${WG_NIC} | IPv6: $([ "$WG_V6" = 1 ] && echo 已启用 || echo 未启用)"
  echo; wg show "$WG_IF" 2>/dev/null
  echo
}

uninstall_all() {
  is_installed || error "\n 尚未安装 \n"
  local c; reading "\n 确认卸载 WireGuard 落地配置（删除所有客户端密钥）？[y/N]: " c
  [[ ${c,,} = y ]] || { info " 已取消"; return; }
  svc_do disable
  rm -rf "$CLIENT_DIR" "${WG_DIR}/${WG_IF}.conf" "${WG_DIR}/server.key" "${WG_DIR}/server.pub" "$ENV_FILE" "$SELF_COPY" "$SYSCTL_FILE" /usr/bin/argox-wg
  info "\n 已卸载（wireguard-tools 软件包保留，如需移除请手动卸载） \n"
}

# ---------------------------------------------------------------- 菜单 / 入口
menu() {
  local c name
  echo; info " WireGuard 落地机一键脚本 ${VERSION}"
  if is_installed; then
    load_env
    svc_do status && hint " 状态: 运行中（UDP ${WG_PORT}）" || hint " 状态: 未运行"
    hint "\n 1. 查看 / 导出客户端配置\n 2. 新增客户端\n 3. 删除客户端\n 4. 查看运行状态\n 5. 重启服务\n 6. 卸载\n 0. 退出"
    reading "\n 请选择: " c
    case "$c" in
      1) show_client ;;
      2) reading " 请输入新客户端名称（字母数字 - _）: " name; add_client "$name" && show_client "$name" ;;
      3) hint " 现有客户端: $(list_clients | tr '\n' ' ')"; reading " 请输入要删除的客户端名称: " name; del_client "$name" ;;
      4) show_status ;;
      5) svc_do restart && info " 已重启" ;;
      6) uninstall_all ;;
      *) exit 0 ;;
    esac
  else
    hint "\n 1. 安装（WireGuard 服务端 + NAT 转发 + 生成客户端配置）\n 0. 退出"
    reading "\n 请选择: " c
    [ "$c" = 1 ] && install_all || exit 0
  fi
}

main() {
  check_root; check_system
  command -v ip >/dev/null 2>&1 || true
  case "$1" in
    install)   install_all ;;
    add)       is_installed || error "\n 尚未安装 \n"; load_env; add_client "$2" && show_client "$2" ;;
    show)      is_installed || error "\n 尚未安装 \n"; load_env; show_client "$2" ;;
    del)       is_installed || error "\n 尚未安装 \n"; load_env; del_client "$2" ;;
    status)    show_status ;;
    uninstall) uninstall_all ;;
    *)         menu ;;
  esac
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
