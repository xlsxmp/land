#!/usr/bin/env bash
# VLESS(明文) + WS + Cloudflare CDN 一键脚本 — 纯 C 静态二进制, 源站无 TLS
# 用法: bash vless-ws-c.sh [install|info|uninstall]
# 支持 Debian/Ubuntu(systemd) 与 Alpine(OpenRC, 需 bash), amd64/arm64 通用静态二进制
# 注意: 无 VLESS Encryption, CF 可见 UUID 与目标地址; 胜在体积小(约77KB)/内存低
set -euo pipefail

# 二进制下载地址: 改成你 GitHub 仓库的 release 直链, 文件名 vless-ws-amd64 / vless-ws-arm64
BASE_URL=${BASE_URL:-https://raw.githubusercontent.com/xlsxmp/land/refs/heads/main}
BIN=/usr/local/bin/vless-ws-c
INFO=/root/vless_ws_c_node.txt
die() { echo "错误: $*" >&2; exit 1; }

service() { # $1=start|remove
  if [[ $INIT == systemd ]]; then
    case $1 in
      start)
        cat >/etc/systemd/system/vless-ws-c.service <<EOF
[Unit]
Description=VLESS WS (C)
After=network.target
[Service]
ExecStart=$BIN $PORT $UUID /$WSPATH
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable vless-ws-c >/dev/null 2>&1
        systemctl restart vless-ws-c
        sleep 1
        systemctl is-active -q vless-ws-c || die "启动失败，查看: journalctl -u vless-ws-c -e" ;;
      remove)
        systemctl disable --now vless-ws-c 2>/dev/null || true
        rm -f /etc/systemd/system/vless-ws-c.service
        systemctl daemon-reload ;;
    esac
  else
    case $1 in
      start)
        cat >/etc/init.d/vless-ws-c <<EOF
#!/sbin/openrc-run
command=$BIN
command_args="$PORT $UUID /$WSPATH"
command_background=yes
pidfile=/run/vless-ws-c.pid
error_log=/var/log/vless-ws-c.log
depend() { need net; }
EOF
        chmod +x /etc/init.d/vless-ws-c
        rc-update add vless-ws-c default >/dev/null 2>&1
        rc-service vless-ws-c restart
        sleep 1
        rc-service vless-ws-c status >/dev/null 2>&1 || die "启动失败，查看: tail /var/log/vless-ws-c.log" ;;
      remove)
        rc-service vless-ws-c stop 2>/dev/null || true
        rc-update del vless-ws-c default 2>/dev/null || true
        rm -f /etc/init.d/vless-ws-c /var/log/vless-ws-c.log ;;
    esac
  fi
}

install() {
  read -rp "域名（已在 CF 解析并开启小黄云）: " DOMAIN
  [[ $DOMAIN =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "域名格式不对"
  read -rp "源站端口 [80]: " PORT
  PORT=${PORT:-80}
  [[ $PORT =~ ^[0-9]+$ ]] && ((PORT > 0 && PORT < 65536)) || die "端口无效"
  if command -v ss >/dev/null; then
    ss -ltnpH "sport = :$PORT" | grep -qv 'vless-ws-c' && die "端口 $PORT 已被占用"
  else
    netstat -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" && $6=="LISTEN" && $7 !~ /vless-ws/ {f=1} END{exit !f}' &&
      die "端口 $PORT 已被占用"
  fi

  case $(uname -m) in
    x86_64) ARCH=amd64 ;; aarch64) ARCH=arm64 ;; *) die "不支持的架构 $(uname -m)" ;;
  esac
  need=""; for c in curl unzip; do command -v $c >/dev/null || need="$need $c"; done
  if [[ -n $need ]]; then
    if [[ $INIT == systemd ]]; then apt-get update -qq && apt-get install -y -qq $need >/dev/null 2>&1
    else apk add --no-cache $need >/dev/null 2>&1; fi
  fi || die "依赖安装失败:$need"
  tmp=$(mktemp -d)
  curl -fsSL "$BASE_URL/vless-ws-$ARCH.zip" -o "$tmp/bin.zip" || die "下载失败: $BASE_URL/vless-ws-$ARCH.zip"
  unzip -qo "$tmp/bin.zip" -d "$tmp" || die "解压失败"
  cp "$tmp/vless-ws-$ARCH" "$BIN.new" && chmod 755 "$BIN.new" && mv "$BIN.new" "$BIN"
  rm -rf "$tmp"

  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    UUID=$(cat /proc/sys/kernel/random/uuid)
  else
    UUID=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n' | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-4\3-8\4-\5/')
  fi
  WSPATH=$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')

  touch $INFO && chmod 600 $INFO
  service start

  cat >$INFO <<EOF
地址: $DOMAIN
端口: 443
UUID: $UUID
encryption: none
传输: ws  path: /$WSPATH
TLS: 开启  SNI/Host: $DOMAIN
源站端口: $PORT

分享链接:
vless://$UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&fp=chrome&alpn=http%2F1.1&type=ws&host=$DOMAIN&path=%2F$WSPATH#CF-WS-C
EOF
  echo; cat $INFO
  echo -e "\n已保存到 $INFO"
  echo "CF 设置: SSL/TLS 模式设为 Flexible；服务器放行 TCP $PORT"
  [[ $PORT == 80 ]] || echo "非 80 端口: 还需添加 Origin Rule，将 $DOMAIN 回源端口改为 $PORT"
}

uninstall() {
  [[ -f $INFO ]] || die "未发现本脚本的安装记录"
  service remove
  rm -f "$BIN" $INFO
  echo "已彻底卸载（CF 上的解析和规则请手动删除）"
}

[[ $EUID -eq 0 ]] || die "请用 root 运行"
if [[ -d /run/systemd/system ]]; then INIT=systemd
elif command -v rc-service >/dev/null; then INIT=openrc
else die "仅支持 systemd/OpenRC 系统"; fi
case ${1:-install} in
  install) install ;;
  info) cat $INFO ;;
  uninstall) uninstall ;;
  *) die "用法: $0 [install|info|uninstall]" ;;
esac
