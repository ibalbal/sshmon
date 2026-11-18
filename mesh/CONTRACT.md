# SSH Mon Mesh Shared Contract (Single Source of Truth)

All 4 workstreams (`mesh/server`, `mesh/web`, `mesh/netd`, `Sources/SSHMon*`) MUST adhere strictly to these routes, JSON keys, and wire frames. Shared Go structs live in `mesh/proto`.

---

## 1. Go Environment & Build Cache Convention
- Module root: `/Users/y/data/ios/sshmon/mesh` (`module sshmon/mesh`)
- Always run Go commands with workspace-local cache so sandboxed builds succeed without network:
  ```sh
  GOPATH="/Users/y/data/ios/sshmon/.build/gopath" \
  GOMODCACHE="/Users/y/data/ios/sshmon/.build/gopath/pkg/mod" \
  GOCACHE="/Users/y/data/ios/sshmon/.build/gocache" \
  go test ./...
  ```

---

## 2. Server REST, WebSocket, Relay & STUN Contract (`mesh/server`)

### 2.1 HTTP JSON Envelope & Auth
- Base prefix: `/api/v1`
- Authorization header: `Authorization: Bearer <accessToken>`
- Error response (HTTP 4xx/5xx): `{"error": "human readable message"}`
- First registered user (or seeded via `--admin-user` / `--admin-pass` flags, default `admin` / auto-bootstrap if DB empty) gets `role: "admin"`. Subsequent self-registered users get `role: "user"`.

### 2.2 Public Auth Endpoints
- `POST /api/v1/auth/register` -> req `proto.AuthRequest` -> resp `proto.AuthResponse`
- `POST /api/v1/auth/login` -> req `proto.AuthRequest` -> resp `proto.AuthResponse`
- `POST /api/v1/auth/refresh` -> req `{"refreshToken": "..."}` -> resp `proto.AuthResponse`
- `GET /api/v1/auth/me` -> resp `proto.UserInfo`
- `POST /api/v1/auth/password` -> req `{"currentPassword": "...", "newPassword": "..."}` -> resp `{"ok": true}`

### 2.3 User & Node Endpoints (Available to any logged-in user; Web Portal + `sshmon-netd`)
- `GET /api/v1/nodes` -> resp `{"nodes": []proto.NodeInfo}` (returns user's own nodes + nodes shared with user via active non-expired/non-revoked grants, with `isSharedWithMe: true` and fresh `grantTicket`)
- `POST /api/v1/nodes/register` -> req `proto.RegisterNodeRequest` -> resp `proto.NodeInfo`
- `PUT /api/v1/nodes/:id/policy` -> req `proto.NodeSelfPolicy` -> resp `proto.NodeInfo` (pushes `policy_updated` over WSS)
- `PUT /api/v1/nodes/:id` -> req `{"name": "..."}` -> resp `proto.NodeInfo`
- `DELETE /api/v1/nodes/:id` -> resp `{"ok": true}`

### 2.4 Share Codes & Grants Endpoints (Available to any logged-in user)
- `GET /api/v1/shares` -> resp `{"created": []proto.ShareCodeInfo, "grantsGiven": []proto.ShareGrantInfo, "grantsReceived": []proto.ShareGrantInfo}`
- `POST /api/v1/shares` -> req `proto.CreateShareRequest` -> resp `proto.ShareCodeInfo` (generates code `SM-XXXX-XXXX` and `shareUrl: "sshmon://share/SM-XXXX-XXXX?server=<url>"`)
- `POST /api/v1/shares/:id/revoke` -> resp `{"ok": true}` (revokes code AND cascades revocation to grants or blocks new sessions; broadcasts `grant_revoked` over WSS!)
- `POST /api/v1/shares/redeem` -> req `proto.RedeemShareRequest` -> resp `proto.ShareGrantInfo` (transactional check: not revoked, not expired, `maxUses == 0 || usedCount < maxUses`, owner != grantee; increments `usedCount`, creates/updates grant, returns signed `grantTicket`)
- `POST /api/v1/grants/:id/revoke` -> resp `{"ok": true}` (accessible by node owner OR grantee to remove/revoke; broadcasts `grant_revoked` over WSS!)

### 2.5 Admin-Only Endpoints (`role == "admin"`)
- `GET /api/v1/admin/stats` -> resp `proto.DashboardStats`
- `GET /api/v1/admin/users` -> resp `{"users": []proto.UserInfo}`
- `POST /api/v1/admin/users` -> req `{"username": "...", "password": "...", "role": "user"|"admin", "maxNodes": 20, "relayKbpsCap": 4096}` -> resp `proto.UserInfo`
- `PATCH /api/v1/admin/users/:id` -> req `{"disabled": bool, "role": string, "maxNodes": int, "relayKbpsCap": int, "newPassword": string}` -> resp `proto.UserInfo`
- `DELETE /api/v1/admin/users/:id` -> resp `{"ok": true}`
- `GET /api/v1/admin/nodes` -> resp `{"nodes": []proto.NodeInfo}` (all nodes across all users)
- `DELETE /api/v1/admin/nodes/:id` -> resp `{"ok": true}`
- `GET /api/v1/admin/shares` -> resp `{"shares": []proto.ShareCodeInfo, "grants": []proto.ShareGrantInfo}`
- `POST /api/v1/admin/shares/:id/revoke` -> resp `{"ok": true}`
- `GET /api/v1/admin/settings` -> resp `proto.ServerSettings`
- `PUT /api/v1/admin/settings` -> req `proto.ServerSettings` -> resp `proto.ServerSettings`

### 2.6 Signaling WebSocket (`GET /ws/signal?token=<accessToken>&nodeId=<nodeID>`)
- Exchanges JSON `proto.SignalEnvelope`.
- On connect: marks node `Online = true`, sends `peers_snapshot` to connecting node, broadcasts `peer_update` to authorized peers.
- On `hello`: updates node's `natType`, `endpoints`, `lanSubnets`, broadcasts `peer_update`.
- On `punch_request` (`toNodeId`): verifies caller is authorized to reach `toNodeId` (same owner OR active non-expired grant), then sends `punch_start` simultaneously to BOTH `fromNodeId` and `toNodeId` with each other's latest `endpoints` and `natType`!

### 2.7 Dual-Port STUN (`UDP :3478` and `:3479`, configurable)
- Responds to RFC 5389 Binding Request (`0x0001`, magic cookie `0x2112A442`) with Binding Success Response (`0x0101`) containing `XOR-MAPPED-ADDRESS` (`0x0020`).

### 2.8 Zero-Knowledge Encrypted Relay (`GET /relay?token=<accessToken>&nodeId=<selfNodeID>`)
- Upgrades to WebSocket binary framing (each WS binary message: `[36-byte padded dest/src NodeID UTF-8][ciphertext packet bytes]`).
- Relay forwards opaque encrypted UDP/QUIC datagrams between `selfNodeID` and `peerNodeID` ONLY if authorized (same owner or active grant), enforcing per-user `relayKbpsCap` token bucket rate limit and counting `RelayBytesForwarded` for `DashboardStats`!
- Server NEVER decrypts inner QUIC/mTLS traffic.

---

## 3. Local Daemon IPC & CLI Contract (`mesh/netd` <-> `Sources/SSHMon*`)

### 3.1 Binary Location & Lifecycle
- Binary name: `sshmon-netd`
- Packaged in macOS app at: `SSH Mon.app/Contents/Helpers/sshmon-netd` (alongside `SSHMonAskpass`), fallback dev path `.build/mesh/sshmon-netd` or `build/SSH Mon.app/Contents/Helpers/sshmon-netd`.
- Started by `SSHMonApp` with:
  ```sh
  sshmon-netd daemon --state-dir "~/Library/Application Support/SSHMon/mesh" --control-socket "/tmp/sm-mesh-<uid>/control.sock"
  ```
  (Directory created with `0700`, socket `0600`).

### 3.2 Local HTTP-over-Unix-Socket Control API (`http://unix/...`)
- `GET /v1/status` -> `proto.DaemonStatus`
- `POST /v1/auth/login` -> req `{"serverUrl": "...", "username": "...", "password": "...", "deviceName": "..."}` -> resp `proto.DaemonStatus`
- `POST /v1/auth/register` -> req `{"serverUrl": "...", "username": "...", "password": "...", "deviceName": "..."}` -> resp `proto.DaemonStatus`
- `POST /v1/auth/logout` -> resp `proto.DaemonStatus`
- `PUT /v1/self-policy` -> req `proto.NodeSelfPolicy` -> resp `proto.DaemonStatus`
- `POST /v1/shares` -> req `proto.CreateShareRequest` -> resp `proto.ShareCodeInfo`
- `POST /v1/shares/revoke` -> req `{"shareId": "..."}` -> resp `{"ok": true}`
- `POST /v1/grants/revoke` -> req `{"grantId": "..."}` -> resp `{"ok": true}`
- `POST /v1/shares/redeem` -> req `{"serverUrl": "...", "code": "..."}` -> resp `proto.ShareGrantInfo`
- `POST /v1/peers/ping` -> req `{"nodeId": "..."}` -> resp `proto.PeerRuntimeStatus`
- `POST /v1/peers/refresh` -> resp `proto.DaemonStatus`

### 3.3 Bridge CLI Subcommands (Used directly by Swift `SSHCoordinator` & `SSHTerminalSession`)
1. **Subnet Connector TCP Bridge (for OpenSSH `ProxyCommand`)**:
   ```sh
   sshmon-netd dial-tcp --control-socket <sock> --peer <nodeID> --target <host:port>
   ```
   Opens `SUBNET_TCP` stream over P2P QUIC (or Relay fallback) to `<nodeID>` for `<host:port>`, bridges `stdin`/`stdout` until EOF, exits non-zero on error (fail-closed, never falls back to local network!).
2. **Peer-Self Metrics Stream (No `sshd` needed on Peer)**:
   ```sh
   sshmon-netd stream-metrics --control-socket <sock> --peer <nodeID>
   ```
   Opens `PEER_METRICS` stream to `<nodeID>` and writes live `SM2\t{json}\n` frames to `stdout` (1s interval, identical schema to `DarwinCollectorScript` / `LinuxCollectorScript` so `LinuxFrameDecoder` + `LinuxMetricsProcessor` parse it natively!).
3. **Peer-Self Interactive PTY Shell (No `sshd` needed on Peer)**:
   ```sh
   sshmon-netd attach-pty --control-socket <sock> --peer <nodeID>
   ```
   Opens `PEER_PTY` stream to `<nodeID>`, reads initial TTY window size via `TIOCGWINSZ` on `stdin`, forwards `SIGWINCH` resize events as `PTYFrameResize`, streams terminal bytes bidirectionally, and exits with remote shell exit code. Runs directly inside `SwiftTerm`'s `terminal.startProcess(...)`!
