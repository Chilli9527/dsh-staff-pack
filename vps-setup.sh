#!/usr/bin/env bash
# ============================================================
# DSH on VPS — 一鍵安裝（Ubuntu 24.04 LTS，root 身份跑）
# 做咩：Node 24 + DSH + DS Bot + Nginx HTTPS + Basic Auth + systemd 長開
# 用法 A（VPS 上互動）：bash vps-setup.sh
# 用法 B（由 dsh-to-vps.sh 搬機 script 呼叫）：預先設好環境變數
#   DSH_DOMAIN / DSH_AUTH_USER / DSH_AUTH_PASS / DSH_LOCAL_HOME
# ============================================================
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ 請用 root 身份執行（Hostinger Browser Terminal 預設係 root；如果唔係，先打 sudo -i）"
  exit 1
fi

AUTO=0
if [ -n "${DSH_DOMAIN:-}" ] && [ -n "${DSH_AUTH_PASS:-}" ]; then AUTO=1; fi

TARGET_HOME="${DSH_LOCAL_HOME:-/root}"
TARGET_DSH="${TARGET_HOME}/.dsh"
LOG_FILE="${TARGET_DSH}/logs/dsh-web.log"

echo "=============================================="
if [ "$AUTO" -eq 1 ]; then
  echo "  DSH 搬機：準備 VPS 環境（Ubuntu 24.04 LTS）"
else
  echo "  DSH + DS Bot 安裝到 VPS（Ubuntu 24.04 LTS）"
fi
echo "=============================================="
echo

if [ "$AUTO" -eq 1 ]; then
  DOMAIN="$DSH_DOMAIN"
  AUTH_USER="${DSH_AUTH_USER:-admin}"
  AUTH_PASS="$DSH_AUTH_PASS"
else
  read -rp "1) 你嘅 VPS 網域／Hostname（例如 srv123456.hstgr.cloud，或你自己域名）： " DOMAIN
  read -rp "2) 登入 DSH 嘅 Basic Auth 用戶名 [admin]： " AUTH_USER
  AUTH_USER="${AUTH_USER:-admin}"
  read -rsp "3) 設定 Basic Auth 密碼（最少 8 個位，輸入時唔會顯示）： " AUTH_PASS
  echo
  read -rsp "   再輸入一次： " AUTH_PASS2
  echo
  if [ "$AUTH_PASS" != "$AUTH_PASS2" ]; then echo "❌ 兩次密碼唔同"; exit 1; fi
fi

DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
if [ -z "$DOMAIN" ]; then echo "❌ 網域唔可以空白"; exit 1; fi
if [ "${#AUTH_PASS}" -lt 8 ]; then echo "❌ 密碼最少 8 個位"; exit 1; fi

echo
echo "== 1/7 安裝基本工具 =="
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates git xz-utils unzip rsync ffmpeg python3 python3-pip python3-venv jq sqlite3 nginx apache2-utils certbot python3-certbot-nginx >/dev/null

echo "== 2/7 安裝 Node.js 24.19.0 + pnpm =="
export NVM_DIR="/root/.nvm"
if [ ! -s "$NVM_DIR/nvm.sh" ]; then
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash >/dev/null
fi
# shellcheck disable=SC1091
. "$NVM_DIR/nvm.sh"
nvm install 24.19.0 >/dev/null
nvm alias default 24.19.0 >/dev/null
nvm use 24.19.0 >/dev/null
for b in node npm npx; do ln -sf "$NVM_BIN/$b" "/usr/local/bin/$b"; done
if ! npm install -g pnpm @deepseek-ai/dsh@0.2.2-rc.5 >/tmp/dsh-npm-install.log 2>&1; then
  echo "❌ npm 安裝 DSH 失敗，最後 30 行："
  tail -30 /tmp/dsh-npm-install.log || true
  exit 1
fi
for b in pnpm dsh; do ln -sf "$NVM_BIN/$b" "/usr/local/bin/$b"; done
node -v; dsh --version 2>/dev/null || true

echo "== 3/7 安裝 DS Bot 外掛 =="
mkdir -p "$TARGET_HOME" "$TARGET_DSH/logs" "$TARGET_DSH/bot/workspace"
chmod 700 "$TARGET_DSH"
# 令 /root/.dsh 都指去同一個資料夾（某些 DSH 指令會用預設路徑）
if [ "$TARGET_DSH" != "/root/.dsh" ] && [ ! -e /root/.dsh ]; then
  ln -s "$TARGET_DSH" /root/.dsh
fi
cd "$TARGET_HOME"
if ! HOME="$TARGET_HOME" DSH_HOME="$TARGET_DSH" dsh plugin --profile web add ds-bot@0.3.2 >/tmp/dsh-plugin-install.log 2>&1; then
  echo "❌ DS Bot 外掛安裝失敗，最後 30 行："
  tail -30 /tmp/dsh-plugin-install.log || true
  exit 1
fi

echo "== 4/7 設定 systemd 長開 =="
cat > /etc/systemd/system/dsh-web.service <<EOF
[Unit]
Description=DeepSeek Harness Web (VPS)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=HOME=${TARGET_HOME}
Environment=DSH_HOME=${TARGET_DSH}
Environment=PATH=/usr/local/bin:/usr/bin:/bin
WorkingDirectory=${TARGET_DSH}/bot/workspace
ExecStart=/usr/local/bin/dsh web --port 3080 --trusted-host ${DOMAIN} --trusted-host ${DOMAIN}:443 --no-open --public-url https://${DOMAIN}/
Restart=always
RestartSec=3
StandardOutput=append:${LOG_FILE}
StandardError=append:${LOG_FILE}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable dsh-web >/dev/null
systemctl restart dsh-web
sleep 3

echo "== 5/7 設定 Nginx + Basic Auth =="
rm -f /etc/nginx/sites-enabled/default
mkdir -p /var/www/html
cat > /etc/nginx/sites-available/dsh-web <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
ln -sf /etc/nginx/sites-available/dsh-web /etc/nginx/sites-enabled/dsh-web
nginx -t
systemctl reload nginx

echo "== 6/7 申請 Let's Encrypt HTTPS 證書 =="
certbot certonly --webroot -w /var/www/html -d "$DOMAIN" \
  --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring

printf '%s\n' "$AUTH_PASS" | htpasswd -ci /etc/nginx/.htpasswd_dsh "$AUTH_USER" >/dev/null
cat > /etc/nginx/sites-available/dsh-web <<EOF
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${DOMAIN};

    ssl_certificate /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;

    auth_basic "DeepSeek Harness";
    auth_basic_user_file /etc/nginx/.htpasswd_dsh;
    proxy_max_temp_file_size 0;

    location = /ping {
        auth_basic off;
        default_type text/plain;
        return 200 'ok';
    }
    location = /plugins/@deepseek-ai/dsh-client-connection/client.js {
        proxy_pass http://127.0.0.1:3080;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:3080;
        proxy_set_header Origin http://127.0.0.1:3080;
        proxy_set_header Accept-Encoding "";
        sub_filter_types text/javascript;
        sub_filter_once on;
        sub_filter 'isLoopback: pageLocation === void 0 || isLoopbackHostname(pageLocation.hostname)' 'isLoopback: true';
    }
    location / {
        proxy_pass http://127.0.0.1:3080;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:3080;
        proxy_set_header Origin http://127.0.0.1:3080;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};
    return 301 https://\$host\$request_uri;
}
EOF
nginx -t
systemctl reload nginx

cat > /usr/local/bin/dsh-url <<EOS
#!/usr/bin/env bash
grep -o 'https://[^ ]*token=[^ ]*' ${LOG_FILE} | tail -1
EOS
chmod +x /usr/local/bin/dsh-url

echo "== 7/7 完成，等 DSH 出登入連結 =="
URL=""
for i in $(seq 1 20); do
  URL="$(grep -o 'https://[^ ]*token=[^ ]*' "$LOG_FILE" 2>/dev/null | tail -1 || true)"
  [ -n "$URL" ] && break
  sleep 2
done

echo
echo "=============================================="
if [ "$AUTO" -eq 1 ]; then
  echo "✅ VPS 環境準備完成"
else
  echo "✅ 安裝完成"
fi
echo "網址：https://${DOMAIN}/"
echo "Basic Auth 帳戶：${AUTH_USER}（密碼係你頭先設定嗰個）"
if [ -n "$URL" ]; then
  printf '%s\n' "$URL" | tee "${TARGET_HOME}/dsh-url.txt"
  echo "（已存 ${TARGET_HOME}/dsh-url.txt；之後打 dsh-url 可以再攞最新連結）"
else
  echo "⚠️ 暫時未抽到登入連結；打 systemctl status dsh-web 同 tail -50 ${LOG_FILE} 睇下"
fi
echo
if [ "$AUTO" -eq 0 ]; then
  echo "下一步：開上面條連結 → Basic Auth 登入 → 設定 DeepSeek 帳戶／API key 同模型 → 開始用。"
fi
