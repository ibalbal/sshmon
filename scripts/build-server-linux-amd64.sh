#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"
# shellcheck source=lib/go-toolchain.sh
source "$PWD/scripts/lib/go-toolchain.sh"
sshmon_use_go_toolchain "$PWD"

out_dir="$PWD/build/sshmon-server-linux-amd64"
archive="$PWD/build/sshmon-server-linux-amd64.tar.gz"
rm -rf "$out_dir"
mkdir -p "$out_dir" "$PWD/.build/gocache"

# 1. Always build fresh shadcn-vue web portal production bundle
npm_cache="$PWD/.build/npm-cache"
mkdir -p "$npm_cache"
npm --prefix "$PWD/mesh/web" --cache "$npm_cache" run build
cp -R "$PWD/mesh/web/dist" "$out_dir/web"

# 2. Cross-compile 100% static CGO-free Linux x86_64 (amd64) binary for CentOS 7/8/9+
(
  cd "$PWD/mesh"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPROXY="${GOPROXY:-https://mirrors.aliyun.com/goproxy/,https://goproxy.cn,direct}"
  export GOCACHE="$OLDPWD/.build/gocache"
  if [[ -d "$OLDPWD/.build/gopath/pkg/mod" ]]; then
    export GOPATH="$OLDPWD/.build/gopath"
    export GOMODCACHE="$OLDPWD/.build/gopath/pkg/mod"
  fi
  CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags sqlite3_flock -trimpath -ldflags="-s -w" \
    -o "$out_dir/sshmon-server" ./server/cmd/sshmon-server
)
chmod +x "$out_dir/sshmon-server"

# 3. Generate systemd service template & one-click CentOS install script
cat > "$out_dir/sshmon-server.service" <<'EOF'
[Unit]
Description=SSH Mon P2P Mesh Coordination, STUN & Relay Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/sshmon-server
ExecStart=/opt/sshmon-server/sshmon-server \
  --listen 0.0.0.0:8090 \
  --db-driver sqlite \
  --db-dsn /opt/sshmon-server/data/sshmon.db \
  --stun-port-1 3478 \
  --stun-port-2 3479 \
  --udp-relay-port 3480 \
  --static-dir /opt/sshmon-server/web \
  --public-url __PUBLIC_URL__
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

cat > "$out_dir/install-centos.sh" <<'EOF'
#!/bin/bash
set -euo pipefail

PUBLIC_ARG="${1:-}"
PORT="${2:-8090}"
if [[ -z "$PUBLIC_ARG" ]]; then
  PUBLIC_IP="$(curl -4 -s --max-time 4 ifconfig.me || hostname -I | awk '{print $1}')"
  PUBLIC_URL="https://${PUBLIC_IP}:${PORT}"
elif [[ "$PUBLIC_ARG" == https://* || "$PUBLIC_ARG" == http://* ]]; then
  PUBLIC_URL="${PUBLIC_ARG%/}"
else
  PUBLIC_URL="https://${PUBLIC_ARG}:${PORT}"
fi

echo "==> Installing sshmon-server to /opt/sshmon-server (Public URL: ${PUBLIC_URL})"
mkdir -p /opt/sshmon-server/data
if systemctl is-active --quiet sshmon-server 2>/dev/null; then
  systemctl stop sshmon-server
fi
cp -f ./sshmon-server /opt/sshmon-server/sshmon-server
chmod +x /opt/sshmon-server/sshmon-server
rm -rf /opt/sshmon-server/web
cp -R ./web /opt/sshmon-server/web

sed "s|__PUBLIC_URL__|${PUBLIC_URL}|g; s|0.0.0.0:8090|0.0.0.0:${PORT}|g" ./sshmon-server.service > /etc/systemd/system/sshmon-server.service
systemctl daemon-reload
systemctl enable --now sshmon-server

if systemctl is-active --quiet firewalld 2>/dev/null; then
  echo "==> Opening TCP ${PORT} and UDP 3478-3480 in CentOS firewalld..."
  firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null
  firewall-cmd --permanent --add-port=3478/udp >/dev/null
  firewall-cmd --permanent --add-port=3479/udp >/dev/null
  firewall-cmd --permanent --add-port=3480/udp >/dev/null
  firewall-cmd --reload >/dev/null
fi

echo ""
echo "✅ sshmon-server started!"
systemctl --no-pager --full status sshmon-server | head -n 12
echo ""
echo "👉 Web 管理后台与客户端填写地址: ${PUBLIC_URL}"
echo "⚠️  请确保云服务器厂商控制台【安全组】已放行: TCP ${PORT} 以及 UDP 3478、3479、3480"
EOF
chmod +x "$out_dir/install-centos.sh"

# Avoid macOS AppleDouble ._ files and xattr PAX headers in Linux tarball
COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -C "$PWD/build" -czf "$archive" sshmon-server-linux-amd64
file "$out_dir/sshmon-server"
ls -lh "$out_dir/sshmon-server" "$archive"
printf '%s\n' "Built CentOS x86_64 package: $archive"
