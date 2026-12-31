#!/usr/bin/env bash
# 反向代理一键管理脚本（Nginx + Let's Encrypt）
# 功能：添加绑定 / 已绑定列表（修改、删除）/ 状态 / 卸载全部
set -u

STATE_DIR="${RP_STATE_DIR:-/etc/reverse-proxy-manager}"
BIND_DIR="$STATE_DIR/bindings"
CONF_DIR="${RP_CONF_DIR:-/etc/nginx/conf.d}"

if [ "$(id -u)" -ne 0 ] && [ -z "${RP_TEST:-}" ]; then
  echo "请用 root 运行：sudo bash $0"
  exit 1
fi

pause() { read -rp "按回车继续..." _ </dev/tty; }
conf_path() { echo "$CONF_DIR/rp-$1.conf"; }
bind_path() { echo "$BIND_DIR/$1"; }

# 兼容旧版单绑定 state 文件，迁移到 bindings/
migrate_old() {
  if [ -f "$STATE_DIR/state" ]; then
    local DOMAIN="" PORT=""
    . "$STATE_DIR/state"
    if [ -n "${DOMAIN:-}" ] && [ -n "${PORT:-}" ]; then
      mkdir -p "$BIND_DIR"
      [ -f "$(bind_path "$DOMAIN")" ] || printf 'PORT=%s\n' "$PORT" > "$(bind_path "$DOMAIN")"
    fi
    rm -f "$STATE_DIR/state"
  fi
}

list_domains() {
  migrate_old
  [ -d "$BIND_DIR" ] || return 0
  ls -1 "$BIND_DIR" 2>/dev/null | sort
}

get_port() {
  local PORT=""
  [ -f "$(bind_path "$1")" ] && . "$(bind_path "$1")"
  echo "${PORT:-}"
}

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
  mkdir -p "$CONF_DIR"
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

valid_domain() { echo "$1" | grep -Eq '^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; }
valid_port() { echo "$1" | grep -Eq '^[0-9]+$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# install_binding 域名 端口 邮箱
install_binding() {
  local domain="$1" port="$2" email="$3"
  ensure_nginx || return 1
  write_conf "$domain" "$port"
  reload_nginx || return 1
  echo "正在申请 HTTPS 证书..."
  if [ -n "$email" ]; then
    certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$email" --redirect
  else
    certbot --nginx -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email --redirect
  fi
  if [ $? -ne 0 ]; then
    echo "证书申请失败。常见原因：域名没解析到本机、80 端口被占或防火墙没放行。"
    echo "HTTP 反代已生效，可先用 http://$domain 访问，修好解析后在列表里选修改重试。"
  else
    echo "完成！访问 https://$domain"
  fi
  mkdir -p "$BIND_DIR"
  printf 'PORT=%s\n' "$port" > "$(bind_path "$domain")"
}

remove_binding() {
  local domain="$1" ask_cert="${2:-1}"
  rm -f "$(conf_path "$domain")" "$(bind_path "$domain")"
  reload_nginx
  if [ "$ask_cert" = "1" ]; then
    read -rp "同时删除 $domain 的 HTTPS 证书？(y/N): " yn </dev/tty
    if [ "$yn" = "y" ] || [ "$yn" = "Y" ]; then
      certbot delete --cert-name "$domain" --non-interactive 2>/dev/null || echo "证书删除失败或不存在，忽略。"
    fi
  fi
}

do_add() {
  local domain port email
  read -rp "请输入域名（如 cdt.example.com）: " domain </dev/tty
  valid_domain "$domain" || { echo "域名格式不对，已取消。"; return; }
  if [ -f "$(bind_path "$domain")" ]; then
    echo "$domain 已绑定（端口 $(get_port "$domain")），要改请到列表里选修改。"
    return
  fi
  read -rp "请输入要反代的本机端口: " port </dev/tty
  valid_port "$port" || { echo "端口不对，已取消。"; return; }
  read -rp "证书通知邮箱（可留空）: " email </dev/tty
  echo "请确认 $domain 已解析到本机公网 IP，否则证书申请会失败。"
  read -rp "确认继续？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  install_binding "$domain" "$port" "$email"
}

do_modify() {
  local domain="$1" old_port new_domain new_port email
  old_port="$(get_port "$domain")"
  echo "当前：$domain -> 127.0.0.1:$old_port"
  read -rp "新域名（留空保持 $domain）: " new_domain </dev/tty
  new_domain="${new_domain:-$domain}"
  valid_domain "$new_domain" || { echo "域名格式不对，已取消。"; return; }
  if [ "$new_domain" != "$domain" ] && [ -f "$(bind_path "$new_domain")" ]; then
    echo "$new_domain 已有绑定，已取消。"
    return
  fi
  read -rp "新端口（留空保持 $old_port）: " new_port </dev/tty
  new_port="${new_port:-$old_port}"
  valid_port "$new_port" || { echo "端口不对，已取消。"; return; }
  read -rp "证书通知邮箱（可留空）: " email </dev/tty
  read -rp "确认修改为 $new_domain -> 127.0.0.1:$new_port？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  if [ "$new_domain" != "$domain" ]; then
    rm -f "$(conf_path "$domain")" "$(bind_path "$domain")"
  fi
  install_binding "$new_domain" "$new_port" "$email"
}

do_list() {
  local domains=() d i sel action
  while IFS= read -r d; do [ -n "$d" ] && domains+=("$d"); done <<EOF
$(list_domains)
EOF
  if [ "${#domains[@]}" -eq 0 ]; then
    echo "暂无已绑定域名，先选 1 添加。"
    return
  fi
  echo "---- 已绑定列表 ----"
  i=1
  for d in "${domains[@]}"; do
    echo " $i. $d -> 127.0.0.1:$(get_port "$d")"
    i=$((i+1))
  done
  echo " 0. 返回"
  read -rp "选择要操作的编号: " sel </dev/tty
  [ "$sel" = "0" ] && return
  if ! echo "$sel" | grep -Eq '^[0-9]+$' || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#domains[@]}" ]; then
    echo "编号不对，已返回。"
    return
  fi
  d="${domains[$((sel-1))]}"
  echo "已选：$d -> 127.0.0.1:$(get_port "$d")"
  echo " 1. 修改"
  echo " 2. 删除"
  echo " 0. 返回"
  read -rp "请选择: " action </dev/tty
  case "$action" in
    1) do_modify "$d" ;;
    2)
      read -rp "确认删除 $d 的反代？(y/N): " yn </dev/tty
      if [ "$yn" = "y" ] || [ "$yn" = "Y" ]; then
        remove_binding "$d" 1
        echo "已删除 $d。"
      else
        echo "已取消。"
      fi
      ;;
    *) echo "已返回。" ;;
  esac
}

do_status() {
  local domains=() d port code
  while IFS= read -r d; do [ -n "$d" ] && domains+=("$d"); done <<EOF
$(list_domains)
EOF
  if [ "${#domains[@]}" -eq 0 ]; then
    echo "状态：暂无绑定"
    return
  fi
  nginx -t 2>&1 | tail -2
  for d in "${domains[@]}"; do
    port="$(get_port "$d")"
    echo "---- $d -> 127.0.0.1:$port"
    echo -n " 后端端口："
    if curl -s -o /dev/null -m 3 "http://127.0.0.1:$port"; then echo "通"; else echo "不通（后端没起或端口不对）"; fi
    code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' "https://$d" || echo "000")
    echo " HTTPS 状态码：$code"
  done
}

do_uninstall_all() {
  local domains=() d
  while IFS= read -r d; do [ -n "$d" ] && domains+=("$d"); done <<EOF
$(list_domains)
EOF
  if [ "${#domains[@]}" -eq 0 ]; then
    echo "暂无绑定，无需卸载。"
    return
  fi
  echo "将删除全部 ${#domains[@]} 条绑定：${domains[*]}"
  read -rp "确认卸载全部反代？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  for d in "${domains[@]}"; do
    rm -f "$(conf_path "$d")"
  done
  reload_nginx
  read -rp "同时删除这些域名的 HTTPS 证书？(y/N): " yn2 </dev/tty
  if [ "$yn2" = "y" ] || [ "$yn2" = "Y" ]; then
    for d in "${domains[@]}"; do
      certbot delete --cert-name "$d" --non-interactive 2>/dev/null || true
    done
  fi
  rm -rf "$STATE_DIR"
  echo "卸载完成（Nginx 本身未卸载，后端服务未动）。"
}

do_shortcut() {
  local target="/usr/local/bin/z"
  if [ -e "$target" ]; then
    read -rp "$target 已存在，覆盖更新为最新版脚本？(y/N): " yn </dev/tty
    [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  fi
  echo "正在安装快捷键 z ..."
  if curl -fsSL "https://raw.githubusercontent.com/liweisi07/reverse-proxy-manager/main/reverse-proxy.sh" -o "$target.tmp" && [ -s "$target.tmp" ]; then
    mv "$target.tmp" "$target"
    chmod +x "$target"
    echo "完成！以后在终端输入 z 回车就能进入本脚本。"
  else
    rm -f "$target.tmp"
    echo "下载失败，检查网络后重试。"
  fi
}

while true; do
  count=$(list_domains | grep -c . || true)
  echo "================================"
  echo "      反向代理管理"
  echo " 已绑定：$count 条"
  echo "================================"
  echo " 1. 添加绑定（域名 + 手动端口）"
  echo " 2. 已绑定列表（修改 / 删除）"
  echo " 3. 查看状态"
  echo " 4. 卸载全部反代"
  echo " 5. 安装快捷键 z（以后输入 z 进入）"
  echo " 6. 退出"
  echo "================================"
  read -rp "请选择（1-6）: " choice </dev/tty || exit 0
  case "$choice" in
    1) do_add; pause ;;
    2) do_list; pause ;;
    3) do_status; pause ;;
    4) do_uninstall_all; pause ;;
    5) do_shortcut; pause ;;
    6) exit 0 ;;
    *) echo "输入不对，请输入 1-6。" ;;
  esac
done
