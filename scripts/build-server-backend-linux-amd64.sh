#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"
# shellcheck source=lib/go-toolchain.sh
source "$PWD/scripts/lib/go-toolchain.sh"
sshmon_use_go_toolchain "$PWD"

ARCH="${GOARCH:-amd64}"
out_dir="$PWD/build/sshmon-backend-linux-${ARCH}"
archive="$PWD/build/sshmon-backend-linux-${ARCH}.tar.gz"
rm -rf "$out_dir"
mkdir -p "$out_dir" "$PWD/.build/gocache"

echo "==> [1/2] Cross-compiling sshmon-server (linux/${ARCH}, CGO_ENABLED=0, backend-only)..."
(
  cd "$PWD/mesh"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPROXY="${GOPROXY:-https://mirrors.aliyun.com/goproxy/,https://goproxy.cn,direct}"
  export GOCACHE="$OLDPWD/.build/gocache"
  if [[ -d "$OLDPWD/.build/gopath/pkg/mod" ]]; then
    export GOPATH="$OLDPWD/.build/gopath"
    export GOMODCACHE="$OLDPWD/.build/gopath/pkg/mod"
  fi
  CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" go build -tags sqlite3_flock -trimpath -ldflags="-s -w" \
    -o "$out_dir/sshmon-server" ./server/cmd/sshmon-server
)
chmod +x "$out_dir/sshmon-server"

echo "==> [2/2] Generating systemd unit & backend install script..."
cat > "$out_dir/sshmon-server.service" <<'EOF'
[Unit]
Description=SSH Mon P2P Mesh Backend (Control Plane, STUN & UDP/WSS Relay)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/sshmon-server
Environment=SSHMON_TRUSTED_PROXIES=127.0.0.1/32,::1/128
ExecStart=/opt/sshmon-server/sshmon-server \
  --listen __LISTEN_ADDR__ \
  --db-driver sqlite \
  --db-dsn /opt/sshmon-server/data/sshmon.db \
  --stun-port-1 3478 \
  --stun-port-2 3479 \
  --udp-relay-port 3480 \
  --public-url __PUBLIC_URL__
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

cat > "$out_dir/install-backend.sh" <<'EOF'
#!/bin/bash
set -euo pipefail

PUBLIC_ARG="${1:-}"
LISTEN_ADDR="${2:-127.0.0.1:8090}"

if [[ -z "$PUBLIC_ARG" ]]; then
  echo "用法: $0 <对外域名或完整URL> [后端监听地址，默认 127.0.0.1:8090]"
  echo "示例: $0 https://mesh.example.com"
  echo "示例: $0 mesh.example.com 127.0.0.1:8090"
  exit 1
fi

if [[ "$PUBLIC_ARG" == https://* || "$PUBLIC_ARG" == http://* ]]; then
  PUBLIC_URL="${PUBLIC_ARG%/}"
else
  PUBLIC_URL="https://${PUBLIC_ARG%/}"
fi

echo "==> Installing sshmon-server backend to /opt/sshmon-server"
echo "    Public URL : ${PUBLIC_URL}"
echo "    Listen Addr: ${LISTEN_ADDR} (behind Nginx HTTPS reverse proxy)"
echo "    UDP Ports  : 3478 (STUN1), 3479 (STUN2), 3480 (Stateless UDP Relay)"

mkdir -p /opt/sshmon-server/data
if systemctl is-active --quiet sshmon-server 2>/dev/null; then
  systemctl stop sshmon-server
fi

cp -f ./sshmon-server /opt/sshmon-server/sshmon-server
chmod +x /opt/sshmon-server/sshmon-server

sed \
  -e "s|__PUBLIC_URL__|${PUBLIC_URL}|g" \
  -e "s|__LISTEN_ADDR__|${LISTEN_ADDR}|g" \
  ./sshmon-server.service > /etc/systemd/system/sshmon-server.service

systemctl daemon-reload
systemctl enable --now sshmon-server

if systemctl is-active --quiet firewalld 2>/dev/null; then
  echo "==> Opening UDP 3478, 3479, 3480 in firewalld..."
  firewall-cmd --permanent --add-port=3478/udp >/dev/null
  firewall-cmd --permanent --add-port=3479/udp >/dev/null
  firewall-cmd --permanent --add-port=3480/udp >/dev/null
  if [[ "$LISTEN_ADDR" != 127.0.0.1:* && "$LISTEN_ADDR" != localhost:* ]]; then
    tcp_port="${LISTEN_ADDR##*:}"
    firewall-cmd --permanent --add-port="${tcp_port}/tcp" >/dev/null
  fi
  firewall-cmd --reload >/dev/null
elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "active"; then
  echo "==> Opening UDP 3478, 3479, 3480 in ufw..."
  ufw allow 3478/udp >/dev/null
  ufw allow 3479/udp >/dev/null
  ufw allow 3480/udp >/dev/null
fi

echo ""
echo "✅ sshmon-server 后端已启动（前后端分离模式，未启用静态文件托管）！"
systemctl --no-pager --full status sshmon-server | head -n 14
echo ""
echo "📋 请确认云服务器【安全组】放行以下端口："
echo "   - TCP 80 / 443       （Nginx 域名 HTTPS 与前端/API/WSS 入口）"
echo "   - UDP 3478 / 3479    （双端口 STUN NAT 穿透探测，直连后端，不经 Nginx）"
echo "   - UDP 3480           （无状态高速 UDP 中继，直连后端，不经 Nginx）"
echo "⚠️  DNS 提醒：域名请直接 A/AAAA 解析至本机公网 IP（勿开 CDN 代理，否则 UDP 端口不可达）。"
EOF
chmod +x "$out_dir/install-backend.sh"

COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -C "$PWD/build" -czf "$archive" "sshmon-backend-linux-${ARCH}"
file "$out_dir/sshmon-server"
ls -lh "$out_dir/sshmon-server" "$archive"
printf '%s\n' "Built backend package: $archive"
