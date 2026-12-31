# 反向代理管理脚本

Nginx + Let's Encrypt 反向代理一键管理，带交互菜单，支持多条域名绑定。

## 一键脚本

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/liweisi07/reverse-proxy-manager/main/reverse-proxy.sh)
```

> 需要 root 运行。运行前先把域名解析到服务器公网 IP。

## 功能

- **添加绑定**：手动输入域名和后端端口，自动安装 Nginx + certbot、写反代配置、申请 HTTPS 证书并强制跳转
- **已绑定列表**：列出全部已绑定域名，选中后可**修改**（换域名/端口，留空保持原值）或**删除**（可选删证书）
- **查看状态**：每条绑定的后端端口连通性与 HTTPS 状态码
- **安装快捷键 z**：把脚本装到 `/usr/local/bin/z`，以后终端输入 `z` 回车直接进入
- **锁定后端端口**：选一条绑定，自动找到映射该端口的 Docker 容器并重建为只听 `127.0.0.1`（数据卷、环境变量、重启策略保留），公网只能走域名访问
- **更新脚本**：下载最新版、更新快捷键 z 并直接切换到新版
- **卸载全部**：删除全部反代配置，可选删除证书；不卸载 Nginx，不动后端服务

## Docker Nginx 自动识别

如果 80 端口被 Docker 里的 Nginx 容器占用（host 网络、配置挂载到宿主机），脚本会自动识别：反代配置写进挂载的 `conf.d`、证书用 webroot 方式申请后同步到挂载的 `certs` 目录、在容器内 reload，并安装 certbot 续期钩子（续期后自动同步新证书并 reload）。已有的站点配置会自动导入已绑定列表。

## 说明

- 反代目标为 `127.0.0.1:<手动输入的端口>`
- 配置文件：`/etc/nginx/conf.d/rp-<域名>.conf`
- 绑定记录：`/etc/reverse-proxy-manager/bindings/<域名>`
- 建议后端服务只监听本机（如 Docker `-p 127.0.0.1:<端口>:<容器端口>`），避免绕过域名直接访问
