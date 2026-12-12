# SSH Mon Mesh — 跨网直连、共享码与前后端分离服务端

本目录包含 `SSH Mon` 类 Tailscale 应用内组网体系的完整源码：

- `proto/`：服务端、Web 前端与客户端守护核共享的协议模型、子网白名单匹配（阻断 `127.0.0.0/8` 回环越权）与 `Ed25519` 授权票据验签。
- `server/`：Go 编写的协调控制、双端口 STUN（`3478/3479`）、WebSocket 信令（`/ws/signal`）与 443 零知识加密中继（`/relay`）后端（支持 **SQLite WAL 模式** 与 **MySQL 8.0+** 一键切换）。
- `web/`：基于 **Vue 3 + TypeScript + Vite + Tailwind CSS + `shadcn-vue`** 构建的双角色前端（**超级管理员运营总控台 + 普通用户设备与共享码自助后台**）。
- `netd/`：跨平台客户端组网守护核 `sshmon-netd`（单 UDP 端口分流、运营商大内网 CGNAT 双向打洞 + 生日悖论碰撞探测、0ms 中继抢通热切直连、免开启系统 `sshd` 的本机 `SM2` 指标流与原生 PTY 终端、内网受控 TCP 拨号器）。

---

## 1. 快速启动服务端与 Web 管理后台（本地联调）

### 启动 Go 后端（默认 SQLite 单文件存储）
```sh
# 编译服务端
GOSUMDB=off GOTOOLCHAIN=local GOPATH="$PWD/.build/gopath" GOMODCACHE="$PWD/.build/gopath/pkg/mod" GOCACHE="$PWD/.build/gocache" \
  go -C mesh build -o ../build/sshmon-server ./server/cmd/sshmon-server

# 启动（首个注册账号自动成为 admin 管理员，或通过 --admin-user / --admin-pass 预置）
./build/sshmon-server \
  --listen :8090 \
  --db-driver sqlite \
  --db-dsn ./build/sshmon-mesh.db \
  --stun-port-1 3478 \
  --stun-port-2 3479 \
  --public-url http://127.0.0.1:8090
```

### 启动 `shadcn-vue` 前端（开发热更新模式）
```sh
npm --prefix mesh/web run dev
# 访问 http://localhost:5173（自动代理 /api、/ws、/relay 到 127.0.0.1:8090）
```

### 生产环境一体化或切 MySQL 部署
```sh
# 1. 构建前端静态产物
npm --prefix mesh/web run build

# 2. 切换为 MySQL 数据库并托管前端静态资源（配合 TLS 443 证书）
./build/sshmon-server \
  --listen :443 \
  --tls-cert /etc/ssl/mesh/fullchain.pem \
  --tls-key /etc/ssl/mesh/privkey.pem \
  --db-driver mysql \
  --db-dsn "sshmon:password@tcp(127.0.0.1:3306)/sshmon_mesh?charset=utf8mb4&parseTime=True&loc=UTC" \
  --static-dir ./mesh/web/dist \
  --public-url https://mesh.yourdomain.com
```

---

## 2. 构建集成组网能力的 macOS 客户端

```sh
./scripts/build-app.sh
open "build/SSH Mon.app"
```
构建脚本会自动编译 `sshmon-netd` 并签名打入 `SSH Mon.app/Contents/Helpers/sshmon-netd`。打开设置窗口 → **「网络与拓扑 → 组网与设备中心」** 即可登录账号、开启本机直连监控/终端授信、配置内网通道白名单及生成/兑换 `SM-XXXX-XXXX` 共享码。

## 3. 调试开关：Mesh 只走中继

`AIRTTY_DEBUG_RELAY_ONLY=1` 仅用于调试，禁止用于生产配置。netd 只在启动时读取一次，启用时会记录警告。本端与所有 Mesh 对端都只走中继，即使设置了 `DirectOnly` 也一样。中继不可用时连接失败。

在 macOS 直装版上，普通退出（⌘Q）会保留 netd。**停止 netd 会结束托管的终端会话，请先保存工作。**

1. **开启**　在 App 菜单选择「退出并停止后台会话」（⌥⌘Q）。在当前登录用户的终端执行 `launchctl setenv AIRTTY_DEBUG_RELAY_ONLY 1`，再从访达重新打开 App。
2. **验证**　连接允许终端访问的 Mesh 节点，确认徽标显示中继。也可在仓库根目录运行以下脚本，校验 `route.kind == meshRelay` 和中继路径。请替换对端和中继区域 ID，若控制套接字路径与示例不同，也请替换为实际路径。

   ```sh
   AIRTTY_E2E_CONTROL_SOCKET="$HOME/Library/Application Support/AirTTY/run/c.sock" \
   AIRTTY_E2E_PEER_NODE_ID="<对端节点 ID>" \
   AIRTTY_E2E_RELAY_VIA="<中继区域 ID>" \
     ./scripts/e2e/conn-mesh-relay.sh
   ```

3. **关闭**　再次按 ⌥⌘Q，执行 `launchctl unsetenv AIRTTY_DEBUG_RELAY_ONLY`，再从访达打开 App。新启动的 netd 恢复正常选路。
