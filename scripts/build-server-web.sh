#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"

raw_api_base_url="${1:-${VITE_API_BASE_URL:-https://api.sshmon.com}}"
while [[ "$raw_api_base_url" == */ ]]; do
  raw_api_base_url="${raw_api_base_url%/}"
done
export VITE_API_BASE_URL="$raw_api_base_url"

out_dir="$PWD/build/sshmon-web-dist"
archive="$PWD/build/sshmon-web-dist.tar.gz"
npm_cache="$PWD/.build/npm-cache"

rm -rf "$out_dir"
mkdir -p "$out_dir/nginx" "$npm_cache"

echo "==> [1/2] Building Vue 3 + Vite production bundle (mesh/web)..."
echo "    API Origin : ${VITE_API_BASE_URL} (direct subdomain API mode, no Nginx /api proxy needed)"
if [[ ! -d "$PWD/mesh/web/node_modules" ]]; then
  npm --prefix "$PWD/mesh/web" --cache "$npm_cache" ci
fi
(
  cd "$PWD/mesh/web"
  ./node_modules/.bin/vue-tsc -b
  ./node_modules/.bin/vite build
)
cp -R "$PWD/mesh/web/dist" "$out_dir/dist"

echo "==> [2/2] Generating Nginx static SPA HTTPS template & deploy script..."
cat > "$out_dir/nginx/sshmon-web.conf.template" <<'EOF'
# SSH Mon Web Portal — Pure Static Vue SPA Hosting (Split-Domain API Mode)
# 前端静态站点独立托管配置（API 与 WebSocket 直连独立子域名如 https://api.sshmon.com，无需 Nginx 反代 /api 或 /ws）
# 将 __DOMAIN__、__SSL_CERT__、__SSL_KEY__、__WEB_ROOT__ 替换为实际值（或直接运行 install-web-nginx.sh 自动生成）

server {
    listen 80;
    listen [::]:80;
    server_name __DOMAIN__;

    # 保留 ACME / Certbot HTTP-01 自动续签验证路径
    location ^~ /.well-known/acme-challenge/ {
        root __WEB_ROOT__;
        default_type "text/plain";
    }

    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name __DOMAIN__;

    ssl_certificate     __SSL_CERT__;
    ssl_certificate_key __SSL_KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;
    ssl_session_cache   shared:SSHMON_SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    root  __WEB_ROOT__;
    index index.html;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/json application/javascript text/xml application/xml image/svg+xml;

    # 静态构建产物长效强缓存（Vite 带内容哈希）
    location /assets/ {
        expires 30d;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Cache-Control "public, immutable";
        try_files $uri =404;
    }

    # 入口 HTML 协商缓存，确保发版后即时拉取最新哈希资源
    location = /index.html {
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "DENY" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        add_header Cache-Control "no-cache";
    }

    # Vue Router History 模式 SPA 回退
    location / {
        try_files $uri $uri/ /index.html;
    }
}
EOF

sed "s|__API_ORIGIN__|${VITE_API_BASE_URL}|g" > "$out_dir/install-web-nginx.sh" <<'EOF'
#!/bin/bash
set -euo pipefail

DOMAIN="${1:-}"
SSL_CERT="${2:-}"
SSL_KEY="${3:-}"
WEB_ROOT="${WEB_ROOT:-/var/www/sshmon-web}"

if [[ -z "$DOMAIN" ]]; then
  echo "用法:"
  echo "  仅更新静态文件:   $0 <前端域名>"
  echo "  同时生成Nginx配置: $0 <前端域名> <证书fullchain.pem路径> <私钥privkey.pem路径>"
  echo "示例:"
  echo "  $0 sshmon.com /etc/letsencrypt/live/sshmon.com/fullchain.pem /etc/letsencrypt/live/sshmon.com/privkey.pem"
  exit 1
fi

echo "==> Deploying static frontend files to ${WEB_ROOT}..."
mkdir -p "$WEB_ROOT"
find "$WEB_ROOT" -mindepth 1 -maxdepth 1 ! -name '.well-known' -exec rm -rf {} +
cp -R ./dist/. "$WEB_ROOT/"

if [[ -n "$SSL_CERT" && -n "$SSL_KEY" ]]; then
  if [[ -d /etc/nginx/conf.d ]]; then
    CONF_PATH="/etc/nginx/conf.d/sshmon-${DOMAIN}.conf"
  elif [[ -d /etc/nginx/sites-available ]]; then
    CONF_PATH="/etc/nginx/sites-available/sshmon-${DOMAIN}.conf"
  else
    CONF_PATH="./sshmon-${DOMAIN}.conf"
  fi

  sed \
    -e "s|__DOMAIN__|${DOMAIN}|g" \
    -e "s|__SSL_CERT__|${SSL_CERT}|g" \
    -e "s|__SSL_KEY__|${SSL_KEY}|g" \
    -e "s|__WEB_ROOT__|${WEB_ROOT}|g" \
    ./nginx/sshmon-web.conf.template > "$CONF_PATH"

  if [[ "$CONF_PATH" == /etc/nginx/sites-available/* && -d /etc/nginx/sites-enabled ]]; then
    ln -sf "$CONF_PATH" "/etc/nginx/sites-enabled/$(basename "$CONF_PATH")"
  fi

  echo "==> Written Nginx config: ${CONF_PATH}"
  if command -v nginx >/dev/null 2>&1; then
    nginx -t
    systemctl reload nginx 2>/dev/null || nginx -s reload
    echo "✅ Nginx 已验证并热重载完成！"
  fi
else
  echo "✅ 静态资源已更新到 ${WEB_ROOT}。"
  echo "👉 如需首次生成 Nginx HTTPS 配置，请传入证书路径重新执行，或参考 ./nginx/sshmon-web.conf.template。"
fi

echo ""
echo "🌐 Web 前端访问地址: https://${DOMAIN}"
echo "🔗 API / 信令直连域名: __API_ORIGIN__ (无需 Nginx /api 反向代理)"
echo "📱 macOS / iOS 客户端组网服务器填写: __API_ORIGIN__"
EOF
chmod +x "$out_dir/install-web-nginx.sh"

COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -C "$PWD/build" -czf "$archive" sshmon-web-dist
ls -lh "$archive"
printf '%s\n' "Built frontend Nginx package: $archive"
