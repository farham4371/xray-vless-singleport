#!/bin/sh
# 3x-ui single-port entrypoint.
# All secrets come from env only (never baked into the image, never written
# to any file that leaves the container). Transient files live in /tmp.
# Required env: XRAY_UUID, XUI_PASSWORD.
# Optional env: XUI_USER (default admin), PORT (default 8080).
# Flow: set panel creds via CLI -> start x-ui in background -> wait for the
# panel -> log in via API -> create the 3 WS inbounds if missing (idempotent,
# so container restarts converge) -> nginx in foreground on $PORT.
set -e

PORT="${PORT:-8080}"
XUI_USER="${XUI_USER:-admin}"

if [ -z "$XRAY_UUID" ]; then echo "[entry] FATAL: XRAY_UUID env is empty" >&2; exit 1; fi
if [ -z "$XUI_PASSWORD" ]; then echo "[entry] FATAL: XUI_PASSWORD env is empty" >&2; exit 1; fi

# 1) Panel credentials, before first start (creates the DB if missing).
echo "[entry] setting panel credentials (user=$XUI_USER, port=2053)..."
if ! /app/x-ui setting -username "$XUI_USER" -password "$XUI_PASSWORD" -port 2053 > /tmp/xui-setting.log 2>&1; then
  echo "[entry] FATAL: 'x-ui setting' failed:" >&2
  sed "s|$XUI_PASSWORD|[redacted]|g" /tmp/xui-setting.log >&2 || true
  exit 1
fi

# 2) Start 3x-ui in the background.
echo "[entry] starting x-ui..."
/app/x-ui > /tmp/x-ui.log 2>&1 &
XUI_PID=$!

# 3) Wait for the panel login page (max 60s).
echo "[entry] waiting for panel on 127.0.0.1:2053..."
OK=0
i=0
while [ $i -lt 60 ]; do
  if curl -fsS -o /dev/null http://127.0.0.1:2053/login 2>/dev/null; then OK=1; break; fi
  i=$((i + 1)); sleep 1
done
if [ "$OK" != "1" ]; then
  echo "[entry] FATAL: panel did not answer in 60s" >&2
  tail -20 /tmp/x-ui.log >&2 || true
  exit 1
fi

# 4) Log in via the API (session cookie stays in /tmp, container-local).
echo "[entry] logging in to the panel API..."
cat > /tmp/login.json <<EOF
{"username":"$XUI_USER","password":"$XUI_PASSWORD"}
EOF
LOGIN_RESP=$(curl -fsS -c /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/login.json http://127.0.0.1:2053/login) || { echo "[entry] FATAL: login request failed" >&2; exit 1; }
rm -f /tmp/login.json
case "$LOGIN_RESP" in
  *'"success":true'*) echo "[entry] login OK" ;;
  *) echo "[entry] FATAL: login rejected: $LOGIN_RESP" >&2; exit 1 ;;
esac

# 5) Create the three WS inbounds if missing (idempotent).
# --- VLESS WS :10001 /vless ---
cat > /tmp/inbound-vless.json <<EOF
{"up":0,"down":0,"total":0,"remark":"vless-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10001,"protocol":"vless","settings":"{\"clients\":[{\"id\":\"$XRAY_UUID\",\"flow\":\"\",\"email\":\"vless\"}],\"decryption\":\"none\",\"fallbacks\":[]}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/vless\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
if curl -fsS -b /tmp/cookies.txt http://127.0.0.1:2053/panel/api/inbounds/list 2>/dev/null | grep -q '"remark":"vless-ws"'; then
  echo "[entry] vless-ws already exists — skipping"
else
  RESP=$(curl -fsS -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-vless.json http://127.0.0.1:2053/panel/api/inbounds/add) || { echo "[entry] FATAL: add vless-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] vless-ws created" ;;
    *) echo "[entry] FATAL: add vless-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# --- VMess WS :10002 /vmess ---
cat > /tmp/inbound-vmess.json <<EOF
{"up":0,"down":0,"total":0,"remark":"vmess-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10002,"protocol":"vmess","settings":"{\"clients\":[{\"id\":\"$XRAY_UUID\",\"alterId\":0,\"email\":\"vmess\"}],\"disableInsecureEncryption\":false}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/vmess\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
if curl -fsS -b /tmp/cookies.txt http://127.0.0.1:2053/panel/api/inbounds/list 2>/dev/null | grep -q '"remark":"vmess-ws"'; then
  echo "[entry] vmess-ws already exists — skipping"
else
  RESP=$(curl -fsS -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-vmess.json http://127.0.0.1:2053/panel/api/inbounds/add) || { echo "[entry] FATAL: add vmess-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] vmess-ws created" ;;
    *) echo "[entry] FATAL: add vmess-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# --- Trojan WS :10003 /trojan (password = the UUID) ---
cat > /tmp/inbound-trojan.json <<EOF
{"up":0,"down":0,"total":0,"remark":"trojan-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10003,"protocol":"trojan","settings":"{\"clients\":[{\"password\":\"$XRAY_UUID\",\"email\":\"trojan\"}]}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/trojan\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
if curl -fsS -b /tmp/cookies.txt http://127.0.0.1:2053/panel/api/inbounds/list 2>/dev/null | grep -q '"remark":"trojan-ws"'; then
  echo "[entry] trojan-ws already exists — skipping"
else
  RESP=$(curl -fsS -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-trojan.json http://127.0.0.1:2053/panel/api/inbounds/add) || { echo "[entry] FATAL: add trojan-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] trojan-ws created" ;;
    *) echo "[entry] FATAL: add trojan-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# 6) Summary (remarks only — never print UUIDs or passwords).
echo "[entry] inbounds now present:"
curl -fsS -b /tmp/cookies.txt http://127.0.0.1:2053/panel/api/inbounds/list 2>/dev/null | grep -o '"remark":"[^"]*"' || echo "[entry] WARNING: could not list inbounds for summary"

# 7) nginx on $PORT in the foreground (x-ui keeps running in background).
echo "[entry] generating nginx config for port $PORT..."
sed "s/__PORT__/$PORT/g" /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf
nginx -t || { echo "[entry] FATAL: nginx -t failed" >&2; exit 1; }
echo "[entry] starting nginx on $PORT (x-ui pid $XUI_PID in background)"
exec nginx -g 'daemon off;'
