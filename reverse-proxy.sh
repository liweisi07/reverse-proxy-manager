#!/usr/bin/env bash
# 反向代理一键管理脚本（Nginx + Let's Encrypt）
# 功能：绑定域名反代到本机端口 / 重置 / 卸载 / 查看状态
set -u

STATE_DIR="/etc/reverse-proxy-manager"
STATE_FILE="$STATE_DIR/state"
CONF_DIR="/etc/nginx/conf.d"

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行：sudo bash $0"
  exit 1
fi

pause() { read -rp "按回车继续..." _ </dev/tty; }

load_state() {
  DOMAIN=""; PORT=""
  [ -f "$STATE_FILE" ] && . "$STATE_FILE"
}

save_state() {
  mkdir -p "$STATE_DIR"
  printf 'DOMAIN=%s\nPORT=%s\n' "$DOMAIN" "$PORT" > "$STATE_FILE"
}

conf_path() { echo "$CONF_DIR/rp-$1.conf"; }

ensure_nginx() {
  if ! command -v nginx >/dev/null 2>&1; then
    echo "未检测到 Nginx，正在安装..."
    apt-get update && apt-get install -y nginx || { echo "Nginx 安装失败"; return 1; }
  fi
  if ! command -v certbot >/dev/null 2>&1; then
    echo "未检测到 certbot，正在安装..."
    apt-get update && apt-get install -y certbot python3-certbot-nginx || { echo "certbot 安装失败"; return 1; }
  fi
  systemctl enable nginx >/dev/null 2>&1
  systemctl start nginx 2>/dev/null || true
}

write_conf() {
  local domain="$1" port="$2"
  cat > "$(conf_path "$domain")" <<EOF
server {
    listen 80;
    server_name $domain;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
}

reload_nginx() {
  if nginx -t; then
    systemctl reload nginx 2>/dev/null || nginx -s reload
    return 0
  else
    echo "Nginx 配置有误，未重载。"
    return 1
  fi
}

do_install() {
  local domain port email
  read -rp "请输入域名（如 cdt.example.com）: " domain </dev/tty
  if ! echo "$domain" | grep -Eq '^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
    echo "域名格式不对，已取消。"
    return
  fi
  read -rp "请输入要反代的本机端口: " port </dev/tty
  if ! echo "$port" | grep -Eq '^[0-9]+$' || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "端口不对，已取消。"
    return
  fi
  read -rp "证书通知邮箱（可留空）: " email </dev/tty

  echo "请确认 $domain 已解析到本机公网 IP，否则证书申请会失败。"
  read -rp "确认继续？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }

  ensure_nginx || return

  # 若之前绑过别的域名，先清掉旧配置
  load_state
  if [ -n "${DOMAIN:-}" ] && [ "$DOMAIN" != "$domain" ]; then
    rm -f "$(conf_path "$DOMAIN")"
    echo "已移除旧域名 $DOMAIN 的反代配置。"
  fi

  write_conf "$domain" "$port"
  reload_nginx || return

  echo "正在申请 HTTPS 证书..."
  if [ -n "$email" ]; then
    certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$email" --redirect
  else
    certbot --nginx -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email --redirect
  fi
  if [ $? -ne 0 ]; then
    echo "证书申请失败。常见原因：域名没解析到本机、80 端口被占或防火墙没放行。"
    echo "HTTP 反代已生效，可先用 http://$domain 访问，修好解析后重新运行本脚本选 1。"
  else
    echo "完成！访问 https://$domain"
  fi

  DOMAIN="$domain"; PORT="$port"; save_state
}

do_reset() {
  load_state
  if [ -z "${DOMAIN:-}" ]; then
    echo "还没有绑定记录，直接选 1 安装即可。"
    return
  fi
  echo "当前绑定：$DOMAIN -> 127.0.0.1:$PORT"
  read -rp "重置会删掉当前反代配置并重新绑定，继续？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  rm -f "$(conf_path "$DOMAIN")"
  rm -f "$STATE_FILE"
  reload_nginx
  echo "已清除，开始重新绑定："
  do_install
}

do_uninstall() {
  load_state
  if [ -z "${DOMAIN:-}" ]; then
    echo "还没有绑定记录，无需卸载。"
    return
  fi
  echo "当前绑定：$DOMAIN -> 127.0.0.1:$PORT"
  read -rp "确认卸载该反代？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  rm -f "$(conf_path "$DOMAIN")"
  reload_nginx
  read -rp "同时删除该域名的 HTTPS 证书？(y/N): " yn2 </dev/tty
  if [ "$yn2" = "y" ] || [ "$yn2" = "Y" ]; then
    certbot delete --cert-name "$DOMAIN" --non-interactive 2>/dev/null || echo "证书删除失败或不存在，忽略。"
  fi
  rm -rf "$STATE_DIR"
  echo "卸载完成（Nginx 本身未卸载，后端服务未动）。"
}

do_status() {
  load_state
  if [ -z "${DOMAIN:-}" ]; then
    echo "状态：未绑定"
    return
  fi
  echo "域名：$DOMAIN"
  echo "反代到：127.0.0.1:$PORT"
  echo "配置文件：$(conf_path "$DOMAIN")"
  nginx -t 2>&1 | tail -2
  echo -n "后端端口连通性："
  if curl -s -o /dev/null -m 3 "http://127.0.0.1:$PORT"; then echo "通"; else echo "不通（后端服务没起或端口不对）"; fi
  echo -n "HTTPS 访问："
  code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' "https://$DOMAIN" || echo "000")
  echo "HTTP 状态码 $code"
  certbot certificates 2>/dev/null | grep -A2 "Certificate Name: $DOMAIN" || true
}

while true; do
  load_state
  echo "================================"
  echo "      反向代理管理"
  if [ -n "${DOMAIN:-}" ]; then
    echo " 当前：$DOMAIN -> 127.0.0.1:$PORT"
  else
    echo " 当前：未绑定"
  fi
  echo "================================"
  echo " 1. 安装 / 绑定域名"
  echo " 2. 重置（换域名或端口）"
  echo " 3. 查看状态"
  echo " 4. 卸载反代"
  echo " 5. 退出"
  echo "================================"
  read -rp "请选择（1-5）: " choice </dev/tty || exit 0
  case "$choice" in
    1) do_install; pause ;;
    2) do_reset; pause ;;
    3) do_status; pause ;;
    4) do_uninstall; pause ;;
    5) exit 0 ;;
    *) echo "输入不对，请输入 1-5。" ;;
  esac
done
