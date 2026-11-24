# SSH Mon Server · Caddy HTTPS 反向代理部署指南

本文档用于为 `sshmon-server`（示例服务器 `139.224.194.32`）配置基于 `api.sshmon.com` + Caddy 的自动 HTTPS，修复 iOS ATS 拦截公网明文 HTTP 导致的手表只读令牌签发失败问题，并确保反向代理后的客户端真实 IP 限流与分享链接地址正确。

## 1. 端口与流量清单（已核对 `mesh/server/config.go` 与 `mesh/server/server.go`）

| 端口 / 协议 | 环境变量 | 流量类型 | 是否经过 Caddy | 防火墙 / 安全组策略 |
|---|---|---|---|---|
| TCP `80` / `443` | Caddy 监听 | ACME 证书签发、HTTPS API（`/api/v1/*`、`/v1/snapshots`、`/healthz`）、WebSocket 信令（`/ws/signal`）、WebSocket 加密中继（`/relay`） | **是** | **必须放行** |
| TCP `8090` | `SSHMON_LISTEN` | `sshmon-server` 后端 HTTP / WebSocket 监听端口 | 后端目标 `127.0.0.1:8090` | 过渡期保持放行；全部客户端改用 HTTPS 后改为绑定 `127.0.0.1:8090` 并**关闭安全组 8090** |
| UDP `3478` | `SSHMON_STUN_PORT_1` | 双端口 STUN 主端口（NAT 探测 / P2P 打洞） | **否（非 HTTP）** | **保持放行，不要经 Caddy 代理** |
| UDP `3479` | `SSHMON_STUN_PORT_2` | 双端口 STUN 副端口（NAT 探测 / P2P 打洞） | **否（非 HTTP）** | **保持放行，不要经 Caddy 代理** |

> 说明：WebSocket 信令（`/ws/signal`）与加密中继（`/relay`）复用 HTTP 监听端口，Caddy 的 `reverse_proxy` 默认自动透传 WebSocket 升级与 `X-Forwarded-For` / `X-Forwarded-Proto`。STUN 属于 UDP 非 HTTP 协议，不走 Caddy，保持原样直连。

---

## 2. DNS 配置（Cloudflare）

在 `sshmon.com` 的 Cloudflare DNS 面板中添加一条 A 记录：

- **类型**：`A`
- **名称**：`api`（完整域名 `api.sshmon.com`）
- **IPv4 地址**：`139.224.194.32`
- **代理状态**：**仅 DNS（灰色云朵 / DNS only）**

> 为什么用灰色云朵：由源站 Caddy 直接申请并自动续期 Let's Encrypt 证书，且客户端 IP 转发链路最简单。
> 若未来需要开启 Cloudflare 代理（橙色云朵），需将 Cloudflare SSL/TLS 模式设为 **Full (strict)**，并把 Cloudflare 官方回源 IP 网段加入 `SSHMON_TRUSTED_PROXIES`（或改为信任 `CF-Connecting-IP`）。

---

## 3. 安装与启动 Caddy（Debian / Ubuntu 官方源）

```bash
sudo apt update
sudo apt install -y debian-keyring debian-archive-keyring apt-transport-https curl
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | sudo gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | sudo tee /etc/apt/sources.list.d/caddy-stable.list
sudo apt update
sudo apt install -y caddy
```

部署本目录的 `Caddyfile`：

```bash
sudo cp Caddyfile /etc/caddy/Caddyfile
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl enable --now caddy
sudo systemctl reload caddy
```

---

## 4. 配置并重启 `sshmon-server`

参考 `sshmon-server.env.example` 更新服务环境变量：

- **过渡期**（兼容尚未切换的旧版 Mac / 节点）：
  ```bash
  SSHMON_LISTEN=0.0.0.0:8090
  SSHMON_PUBLIC_URL=https://api.sshmon.com
  SSHMON_TRUSTED_PROXIES=127.0.0.1/32,::1/128
  ```
- **迁移完成后**（所有 iPhone / Mac / 节点均已切换至 `https://api.sshmon.com`）：
  ```bash
  SSHMON_LISTEN=127.0.0.1:8090
  SSHMON_PUBLIC_URL=https://api.sshmon.com
  SSHMON_TRUSTED_PROXIES=127.0.0.1/32,::1/128
  ```
  随后在云服务器安全组中关闭 TCP `8090`（保留 TCP `80`/`443` 以及 UDP `3478`/`3479`）。

> 提示：若旧数据库中的管理员设置表已保存过旧的 `http://` 公网地址，重启后请同时在管理后台或通过 `PUT /api/v1/admin/settings` 将 `publicServerUrl` 更新为 `https://api.sshmon.com`，以确保生成的分享链接为 HTTPS。

---

## 5. 验证与排错

### 验证 HTTPS 与健康检查端点

`sshmon-server` 提供公开健康检查接口 `GET /healthz`：

```bash
curl -I https://api.sshmon.com/healthz
```

正常应返回 `HTTP/2 200` 且无证书告警。

### 验证客户端迁移

1. 在 iPhone 和 Mac 端退出旧的 `http://139.224.194.32:8090` 会话，改用 `https://api.sshmon.com` 重新登录。
2. 在 iPhone「设置 → Apple Watch」确认手表只读令牌显示「已签发」且无错误提示。

### 证书签发排错

- **TCP 80 端口必须公网可达**：Let's Encrypt HTTP-01 验证依赖 80 端口，确认云安全组与本机防火墙（`ufw` / `iptables`）均已放行 TCP 80 和 443。
- **确认 DNS 已生效且未开橙色云朵**：执行 `dig +short api.sshmon.com`，应直接返回 `139.224.194.32`。
- **查看 Caddy 日志**：
  ```bash
  sudo journalctl -u caddy -n 100 --no-pager
  ```
- **确认后端 `sshmon-server` 正在监听 8090**：
  ```bash
  curl -sS http://127.0.0.1:8090/healthz
  ```
