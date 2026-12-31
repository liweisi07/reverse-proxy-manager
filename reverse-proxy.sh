#!/usr/bin/env bash
# 反向代理一键管理脚本（Nginx + Let's Encrypt）
# 功能：添加绑定 / 已绑定列表（修改、删除）/ 状态 / 卸载全部
set -u

STATE_DIR="${RP_STATE_DIR:-/etc/reverse-proxy-manager}"
BIND_DIR="$STATE_DIR/bindings"
CONF_DIR="${RP_CONF_DIR:-/etc/nginx/conf.d}"
CERT_DIR="${RP_CERT_DIR:-}"
WEBROOT="${RP_WEBROOT:-}"
MODE="host"
NGINX_CONTAINER=""

# 检测 Docker 里的 Nginx（host 网络占 80、配置挂载到宿主机）
detect_mode() {
  [ -n "${RP_CONF_DIR:-}" ] && return 0
  command -v docker >/dev/null 2>&1 || return 0
  local name image mounts src dst
  while read -r name image; do
    case "$image" in *nginx*) ;; *) continue;; esac
    mounts=$(docker inspect "$name" --format '{{range .Mounts}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}' 2>/dev/null) || continue
    local conf_src="" cert_src="" web_src=""
    while IFS='|' read -r src dst; do
      case "$dst" in
        /etc/nginx/conf.d) conf_src="$src";;
        /etc/nginx/certs) cert_src="$src";;
        /var/www/html) web_src="$src";;
      esac
    done <<EOF
$mounts
EOF
    if [ -n "$conf_src" ] && [ -n "$cert_src" ] && [ -n "$web_src" ]; then
      MODE="docker"; NGINX_CONTAINER="$name"
      CONF_DIR="$conf_src"; CERT_DIR="$cert_src"; WEBROOT="$web_src"
      return 0
    fi
  done <<EOF
$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null)
EOF
}
detect_mode

if [ "$(id -u)" -ne 0 ] && [ -z "${RP_TEST:-}" ]; then
  echo "请用 root 运行：sudo bash $0"
  exit 1
fi

pause() { read -rp "按回车继续..." _ </dev/tty; }
conf_path() {
  local conf=""
  [ -f "$(bind_path "$1")" ] && conf=$(grep '^CONF=' "$(bind_path "$1")" | cut -d= -f2)
  if [ -n "$conf" ]; then echo "$CONF_DIR/$conf";
  elif [ "$MODE" = "docker" ]; then echo "$CONF_DIR/$1.conf";
  else echo "$CONF_DIR/rp-$1.conf"; fi
}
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

valid_domain() { echo "$1" | grep -Eq '^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; }
valid_port() { echo "$1" | grep -Eq '^[0-9]+$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

import_existing() {
  [ -d "$CONF_DIR" ] || return 0
  mkdir -p "$BIND_DIR"
  local f domain port
  for f in "$CONF_DIR"/*.conf; do
    [ -f "$f" ] || continue
    domain=$(grep -m1 -o 'server_name[[:space:]][^;]*' "$f" | awk '{print $2}')
    [ -n "$domain" ] && [ "$domain" != "_" ] || continue
    valid_domain "$domain" || continue
    [ -f "$(bind_path "$domain")" ] && continue
    port=$(grep -m1 -o 'proxy_pass http://127.0.0.1:[0-9]*' "$f" | grep -o '[0-9]*$')
    [ -n "$port" ] || continue
    printf 'PORT=%s\nCONF=%s\n' "$port" "$(basename "$f")" > "$(bind_path "$domain")"
  done
}

list_domains() {
  migrate_old
  import_existing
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
  if [ "$MODE" = "docker" ]; then
    if docker exec "$NGINX_CONTAINER" nginx -t; then
      docker exec "$NGINX_CONTAINER" nginx -s reload
      return 0
    fi
    echo "Nginx 配置有误，未重载。"
    return 1
  fi
  # pid 文件为空/不对时，按主进程号修复，避免误启动抢端口
  local master
  master=$(pgrep -f 'nginx: master process' | head -1)
  if [ -n "$master" ]; then
    [ "$(cat /run/nginx.pid 2>/dev/null)" = "$master" ] || echo "$master" > /run/nginx.pid
  fi
  if nginx -t; then
    if [ -n "$master" ]; then nginx -s reload; else nginx; fi
    return 0
  else
    echo "Nginx 配置有误，未重载。"
    return 1
  fi
}

write_conf_docker() {
  # $1域名 $2端口 $3是否带HTTPS(1/0)
  local domain="$1" port="$2" https="$3"
  mkdir -p "$CONF_DIR"
  if [ "$https" = "1" ]; then
    cat > "$(conf_path "$domain")" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $domain;
    ssl_certificate /etc/nginx/certs/$domain.crt;
    ssl_certificate_key /etc/nginx/certs/$domain.key;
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
  else
    cat > "$(conf_path "$domain")" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain;
    location /.well-known/acme-challenge/ { root /var/www/html; }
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
  fi
}

install_renew_hook() {
  [ "$MODE" = "docker" ] || return 0
  local hook_dir="/etc/letsencrypt/renewal-hooks/deploy"
  mkdir -p "$hook_dir"
  cat > "$hook_dir/reverse-proxy.sh" <<EOF
#!/bin/sh
# certbot 续期后把新证书同步到 Docker Nginx 挂载目录并 reload
for d in "$BIND_DIR"/*; do
  [ -f "\$d" ] || continue
  domain=\$(basename "\$d")
  if [ -f "/etc/letsencrypt/live/\$domain/fullchain.pem" ]; then
    cp "/etc/letsencrypt/live/\$domain/fullchain.pem" "$CERT_DIR/\$domain.crt"
    cp "/etc/letsencrypt/live/\$domain/privkey.pem" "$CERT_DIR/\$domain.key"
  fi
done
docker exec "$NGINX_CONTAINER" nginx -t && docker exec "$NGINX_CONTAINER" nginx -s reload
EOF
  chmod +x "$hook_dir/reverse-proxy.sh"
}

# install_binding 域名 端口 邮箱
install_binding() {
  local domain="$1" port="$2" email="$3"
  if [ "$MODE" = "docker" ]; then
    command -v certbot >/dev/null 2>&1 || { apt-get update && apt-get install -y certbot || return 1; }
    mkdir -p "$BIND_DIR"
    printf 'PORT=%s\nCONF=%s.conf\n' "$port" "$domain" > "$(bind_path "$domain")"
    write_conf_docker "$domain" "$port" 0
    reload_nginx || return 1
    echo "正在申请 HTTPS 证书（webroot 方式）..."
    if [ -n "$email" ]; then
      certbot certonly --webroot -w "$WEBROOT" -d "$domain" --non-interactive --agree-tos -m "$email"
    else
      certbot certonly --webroot -w "$WEBROOT" -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email
    fi
    if [ $? -ne 0 ]; then
      echo "证书申请失败。常见原因：域名没解析到本机、开了 Cloudflare 橙云代理、80 没放行。"
      echo "HTTP 反代已生效，可先用 http://$domain 访问，修好后在列表里选修改重试。"
      return 0
    fi
    cp "/etc/letsencrypt/live/$domain/fullchain.pem" "$CERT_DIR/$domain.crt"
    cp "/etc/letsencrypt/live/$domain/privkey.pem" "$CERT_DIR/$domain.key"
    write_conf_docker "$domain" "$port" 1
    reload_nginx || return 1
    install_renew_hook
    echo "完成！访问 https://$domain"
    return 0
  fi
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
  if [ "$MODE" = "docker" ]; then docker exec "$NGINX_CONTAINER" nginx -t 2>&1 | tail -2; else nginx -t 2>&1 | tail -2; fi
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

do_lock_port() {
  local domains=() d i sel port container
  while IFS= read -r d; do [ -n "$d" ] && domains+=("$d"); done <<EOF
$(list_domains)
EOF
  if [ "${#domains[@]}" -eq 0 ]; then echo "暂无已绑定域名。"; return; fi
  echo "---- 选择要锁定后端端口的绑定 ----"
  i=1
  for d in "${domains[@]}"; do echo " $i. $d -> 127.0.0.1:$(get_port "$d")"; i=$((i+1)); done
  echo " 0. 返回"
  read -rp "选择编号: " sel </dev/tty
  [ "$sel" = "0" ] && return
  if ! echo "$sel" | grep -Eq '^[0-9]+$' || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#domains[@]}" ]; then
    echo "编号不对，已返回。"; return
  fi
  d="${domains[$((sel-1))]}"; port="$(get_port "$d")"
  command -v docker >/dev/null 2>&1 || { echo "未检测到 Docker，无法自动锁定。"; return; }
  container=$(docker ps --format '{{.Names}} {{.Ports}}' | awk -v p=":$port->" '$0 ~ p {print $1; exit}')
  if [ -z "$container" ]; then
    echo "没找到把 $port 端口映射出来的 Docker 容器，可能已经只听本机或不是 Docker 部署。"
    ss -tlnp 2>/dev/null | grep ":$port " || true
    return
  fi
  echo "将把容器 $container 的 $port 端口改成只听 127.0.0.1，公网只能走域名 $d 访问。"
  echo "容器会重建（数据卷、环境变量、重启策略原样保留），服务断几秒。"
  read -rp "确认继续？(y/N): " yn </dev/tty
  [ "$yn" = "y" ] || [ "$yn" = "Y" ] || { echo "已取消。"; return; }
  command -v python3 >/dev/null 2>&1 || { echo "需要 python3 才能安全重建容器。"; return; }
  local script
  script=$(docker inspect "$container" | LOCK_PORT="$port" python3 -c '
import json, os, shlex, sys
info = json.load(sys.stdin)[0]
lock = os.environ["LOCK_PORT"]
name = info["Name"].lstrip("/")
hc = info.get("HostConfig", {})
args = ["docker", "run", "-d", "--name", name]
rp = hc.get("RestartPolicy", {}).get("Name", "")
if rp and rp != "no":
    args += ["--restart", rp]
net = hc.get("NetworkMode", "")
if net and net not in ("default", "bridge"):
    args += ["--network", net]
for cport, binds in (hc.get("PortBindings") or {}).items():
    for b in binds or []:
        host_ip = b.get("HostIp", "")
        host_port = b.get("HostPort", "")
        if host_port == lock:
            host_ip = "127.0.0.1"
        spec = f"{host_ip}:{host_port}:{cport}" if host_ip else f"{host_port}:{cport}"
        args += ["-p", spec]
for m in info.get("Mounts", []):
    if m.get("Type") == "bind":
        spec = m["Source"] + ":" + m["Destination"]
        if not m.get("RW", True):
            spec += ":ro"
        args += ["-v", spec]
    elif m.get("Type") == "volume" and m.get("Name"):
        args += ["-v", m["Name"] + ":" + m["Destination"]]
skip = ("PATH=", "LANG=", "PYTHON_VERSION=", "PYTHON_SHA256=", "PYTHONUNBUFFERED=", "PYTHONDONTWRITEBYTECODE=", "PIP_NO_CACHE_DIR=")
for e in info.get("Config", {}).get("Env", []) or []:
    if e.startswith(skip):
        continue
    args += ["-e", e]
args.append(info["Config"]["Image"])
cmd = info.get("Config", {}).get("Cmd") or []
args += cmd
print(" ".join(shlex.quote(a) for a in args))
')
  if [ -z "$script" ]; then echo "生成重建命令失败，已取消。"; return; fi
  echo "重建命令：$script"
  docker stop "$container" && docker rm "$container" || { echo "停止旧容器失败。"; return; }
  eval "$script" || { echo "新容器启动失败，请用上面的重建命令手动恢复。"; return; }
  sleep 3
  echo "当前监听："
  ss -tlnp 2>/dev/null | grep ":$port " || docker ps --filter "name=$container" --format '{{.Names}} {{.Ports}}'
  echo -n "域名访问："
  code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' --resolve "$d:443:127.0.0.1" "https://$d" || echo 000)
  echo "HTTPS 状态码 $code"
}

do_update() {
  local url="https://raw.githubusercontent.com/liweisi07/reverse-proxy-manager/main/reverse-proxy.sh"
  local tmp
  tmp=$(mktemp /tmp/reverse-proxy.XXXXXX.sh)
  echo "正在下载最新版脚本..."
  if ! curl -fsSL "$url" -o "$tmp" || [ ! -s "$tmp" ] || ! bash -n "$tmp"; then
    rm -f "$tmp"; echo "下载或校验失败，未更新。"; return
  fi
  if [ -e /usr/local/bin/z ]; then
    cp "$tmp" /usr/local/bin/z && chmod +x /usr/local/bin/z
    echo "快捷键 z 已更新到最新版。"
  fi
  echo "切换到新版脚本..."
  exec bash "$tmp"
}

while true; do
  count=$(list_domains | grep -c . || true)
  echo "================================"
  echo "      反向代理管理"
  echo " 已绑定：$count 条"
  [ "$MODE" = "docker" ] && echo " 模式：Docker Nginx（容器 $NGINX_CONTAINER，配置 $CONF_DIR）"
  echo "================================"
  echo " 1. 添加绑定（域名 + 手动端口）"
  echo " 2. 已绑定列表（修改 / 删除）"
  echo " 3. 查看状态"
  echo " 4. 卸载全部反代"
  echo " 5. 安装快捷键 z（以后输入 z 进入）"
  echo " 6. 锁定后端端口（只允许域名访问）"
  echo " 7. 更新脚本"
  echo " 8. 退出"
  echo "================================"
  read -rp "请选择（1-8）: " choice </dev/tty || exit 0
  case "$choice" in
    1) do_add; pause ;;
    2) do_list; pause ;;
    3) do_status; pause ;;
    4) do_uninstall_all; pause ;;
    5) do_shortcut; pause ;;
    6) do_lock_port; pause ;;
    7) do_update ;;
    8) exit 0 ;;
    *) echo "输入不对，请输入 1-8。" ;;
  esac
done
