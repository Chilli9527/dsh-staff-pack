#!/usr/bin/env bash
# ============================================================
# 將你部電腦（Mac）已經裝好嘅 DSH 搬上 Hostinger VPS
# 員工、技能、對話、記憶、登入狀態一次過搬；唔使喺 VPS 再裝一次 DSH／再登入 DeepSeek
# 用法：bash <(curl -fsSL https://chilli9527.github.io/dsh-staff-pack/dsh-to-vps.sh)
# 條件：VPS 係 Ubuntu 24.04 LTS、已經開通（hPanel 見到 Running）
# ============================================================
set -euo pipefail

SETUP_URL="https://chilli9527.github.io/dsh-staff-pack/vps-setup.sh"
DSH_DIR="${DSH_HOME:-$HOME/.dsh}"

say() { printf '%s\n' "$*"; }
die() { printf '❌ %s\n' "$*" >&2; exit 1; }

say "=============================================="
say "  將部電腦嘅 DSH 搬上 VPS（一鍵）"
say "=============================================="

[ -d "$DSH_DIR/bot" ] || die "搵唔到 $DSH_DIR/bot — 請先安裝好 DSH＋DS Bot＋員工包，再搬上 VPS。"
command -v ssh >/dev/null 2>&1 || die "搵唔到 ssh。"
command -v rsync >/dev/null 2>&1 || die "搵唔到 rsync。"
command -v curl >/dev/null 2>&1 || die "搵唔到 curl。"

if [ -d "$DSH_DIR/bot" ] && pgrep -f "DeepSeek Harness" >/dev/null 2>&1; then
  say "⚠️ 你部電腦好似仲開住 DeepSeek Harness。"
  read -rp "   請先完全退出 DSH（⌘Q），然後按 Enter 繼續；或打 n 離開：" GO
  [ "${GO:-}" = "n" ] && exit 1
fi

read -rp "1) VPS 嘅 IP address（hPanel → VPS → Overview 複製）： " VPS_IP
VPS_IP="$(printf '%s' "$VPS_IP" | tr -d '[:space:]')"
[ -n "$VPS_IP" ] || die "IP 唔可以空白。"

SOCK="$(mktemp -u /tmp/dsh-vps-XXXXXX.sock)"
TMP="$(mktemp -d /tmp/dsh-to-vps.XXXXXX)"
cleanup() {
  ssh -S "$SOCK" -O exit "root@$VPS_IP" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

say
say "2) 而家會問你 VPS 嘅 root 密碼（輸入時唔會顯示；係 Hostinger 開通時 Email／hPanel 見到嗰個）："
if ! ssh -fN -o ControlMaster=yes -o ControlPath="$SOCK" -o ControlPersist=15m \
     -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 \
     "root@$VPS_IP"; then
  die "SSH 連唔到 $VPS_IP。請檢查 IP、root 密碼、VPS 係咪 Running，或者 Hostinger 防火牆有冇封 22。"
fi
SSH="ssh -S $SOCK -o ServerAliveInterval=30"
RSH="ssh -S $SOCK"

if ! $SSH "root@$VPS_IP" "echo ok" >/dev/null 2>&1; then
  die "SSH 登入失敗。"
fi

REMOTE_HOST="$($SSH "root@$VPS_IP" "hostname" 2>/dev/null | tr -d '\r' || true)"
say
read -rp "3) 用嚟登入嘅網域／Hostname [${REMOTE_HOST}]: " DOMAIN
DOMAIN="${DOMAIN:-$REMOTE_HOST}"
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
[ -n "$DOMAIN" ] || die "網域唔可以空白。"

read -rp "4) 登入 VPS DSH 嘅 Basic Auth 用戶名 [admin]: " AUTH_USER
AUTH_USER="${AUTH_USER:-admin}"

while :; do
  read -rsp "5) 設定 Basic Auth 密碼（最少 8 個位，輸入時唔會顯示）： " AUTH_PASS
  echo
  read -rsp "   再輸入一次： " AUTH_PASS2
  echo
  if [ "$AUTH_PASS" != "$AUTH_PASS2" ]; then
    say "   兩次密碼唔同，再試一次。"
    continue
  fi
  if [ "${#AUTH_PASS}" -lt 8 ]; then
    say "   密碼最少 8 個位，再試一次。"
    continue
  fi
  break
done

LOCAL_USER="$(whoami)"
TARGET_HOME="$(dirname "$HOME")/$(basename "$HOME")"
TARGET_DSH="${TARGET_HOME}/.dsh"

say
say "== 下載安裝 script 並上傳去 VPS =="
curl -fsSL "$SETUP_URL" -o "$TMP/vps-setup.sh" || die "下載 $SETUP_URL 失敗，請檢查上網。"

ENVFILE="$TMP/dsh-vps.env"
{
  printf 'DSH_DOMAIN=%q\n' "$DOMAIN"
  printf 'DSH_AUTH_USER=%q\n' "$AUTH_USER"
  printf 'DSH_AUTH_PASS=%q\n' "$AUTH_PASS"
  printf 'DSH_LOCAL_HOME=%q\n' "$TARGET_HOME"
} > "$ENVFILE"
chmod 600 "$ENVFILE"

$SSH "root@$VPS_IP" "cat > /root/vps-setup.sh && chmod 700 /root/vps-setup.sh" < "$TMP/vps-setup.sh"
$SSH "root@$VPS_IP" "cat > /root/dsh-vps.env && chmod 600 /root/dsh-vps.env" < "$ENVFILE"

say
say "== 第一階段：喺 VPS 準備環境（約 10–15 分鐘；會裝 DSH 執行環境、HTTPS、24/7 長開）=="
say "   （畫面可能會停一停，唔好熄機，唔好按 Ctrl+C）"
if ! $SSH -t "root@$VPS_IP" "set -a; . /root/dsh-vps.env; set +a; bash /root/vps-setup.sh"; then
  die "VPS 環境準備出錯。將上面個錯誤畫面 copy 畀 Bot 睇。"
fi

say
say "== 第二階段：搬你部電腦嘅資料（員工、技能、對話、記憶、登入狀態）=="
$SSH "root@$VPS_IP" "systemctl stop dsh-web" || true

EX=(--exclude 'node_modules' --exclude '.DS_Store' --exclude '__pycache__' --exclude '.venv' --exclude 'state.lock' --exclude 'inflight.json' --exclude '*.pyc')
SIZE="$(du -sh "$DSH_DIR" 2>/dev/null | awk '{print $1}')"
say "   本機 $DSH_DIR 大小：${SIZE:-?}（cache／node_modules 等唔會搬）"

sync_item() {
  local rel="$1"
  local src="$DSH_DIR/$rel"
  [ -e "$src" ] || return 0
  say "   → 搬 $rel"
  if [ -d "$src" ]; then
    rsync -az -e "$RSH" "${EX[@]}" "$src/" "root@$VPS_IP:$TARGET_DSH/$rel/"
  else
    local dir
    dir="$(dirname "$rel")"
    rsync -az -e "$RSH" "${EX[@]}" "$src" "root@$VPS_IP:$TARGET_DSH/$dir/"
  fi
}

for item in .credentials.yaml .anonymous-user-id AGENTS.md settings.yaml mcp.json llm-deepseek bot sessions skills storages keys wa; do
  sync_item "$item"
done

say
say "== 第三階段：重開 VPS 上嘅 DSH，攞登入連結 =="
LOG_FILE="$TARGET_DSH/logs/dsh-web.log"
BEFORE="$($SSH "root@$VPS_IP" "grep -c 'token=' '$LOG_FILE' 2>/dev/null || true" | tr -d '[:space:]')"
BEFORE="${BEFORE:-0}"
$SSH "root@$VPS_IP" "chmod 700 '$TARGET_DSH'; rm -f '$TARGET_DSH/bot/state.lock' '$TARGET_DSH/bot/inflight.json'; systemctl start dsh-web"

URL=""
for i in $(seq 1 30); do
  sleep 2
  CNT="$($SSH "root@$VPS_IP" "grep -c 'token=' '$LOG_FILE' 2>/dev/null || true" | tr -d '[:space:]')"
  CNT="${CNT:-0}"
  if [ "$CNT" -gt "$BEFORE" ]; then
    URL="$($SSH "root@$VPS_IP" "grep -o 'https://[^ ]*token=[^ ]*' '$LOG_FILE' | tail -1" | tr -d '\r' || true)"
    [ -n "$URL" ] && break
  fi
done

$SSH "root@$VPS_IP" "rm -f /root/dsh-vps.env /root/vps-setup.sh" || true

say
say "=============================================="
if [ -n "$URL" ]; then
  say "✅ 搬機完成！"
  say "登入連結（請 copy 去手機／電腦瀏覽器）："
  say "$URL"
  say
  say "先輸入 Basic Auth：用戶名 $AUTH_USER ＋ 你頭先設定嘅密碼"
  say "網址：https://$DOMAIN/"
  say "⚠️ 之後每次重開 VPS，token 會變；喺 VPS Terminal 打 dsh-url 再攞最新連結。"
else
  say "⚠️ 資料已搬好，但係未抽到新登入連結。"
  say "請去 hPanel → VPS → Browser Terminal，打："
  say "  systemctl status dsh-web"
  say "  tail -50 $LOG_FILE"
  say "將畫面 copy 畀 Bot 睇。"
fi
say "=============================================="
