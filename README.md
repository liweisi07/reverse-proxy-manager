# 反向代理管理脚本

Nginx + Let's Encrypt 反向代理一键管理，带交互菜单。

## 一键脚本

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/liweisi07/reverse-proxy-manager/main/reverse-proxy.sh)
```

> 需要 root 运行。运行前先把域名解析到服务器公网 IP。

## 功能

- **安装 / 绑定域名**：手动输入域名和后端端口，自动安装 Nginx + certbot、写反代配置、申请 HTTPS 证书并强制跳转
- **重置**：删除当前绑定，重新绑定域名或端口
- **查看状态**：当前绑定、后端端口连通性、HTTPS 状态码、证书信息
- **卸载**：删除反代配置，可选删除证书；不卸载 Nginx，不动后端服务

## 说明

- 反代目标为 `127.0.0.1:<手动输入的端口>`
- 配置文件：`/etc/nginx/conf.d/rp-<域名>.conf`
- 状态文件：`/etc/reverse-proxy-manager/state`
- 建议后端服务只监听本机（如 Docker `-p 127.0.0.1:<端口>:<容器端口>`），避免绕过域名直接访问
