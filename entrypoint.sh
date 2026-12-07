#!/bin/sh
# 3x-ui single-port entrypoint.
# All secrets come from env only (never baked into the image, never written
# to any file that leaves the container). Transient files live in /tmp.
# Required env: XRAY_UUID, XUI_PASSWORD.
# Optional env: XUI_USER (default admin), PORT (default 8080).
# Flow: set panel creds via CLI -> start x-ui in background -> wait for the
# panel -> log in via API -> create the 3 WS inbounds if missing (idempotent,
# so container restarts converge) -> nginx in foreground on $PORT.
#
# Robustness (learned live on Shipzo 2026-12-07, where the panel log showed
# "Web server running HTTP on [::]:2053" yet the old 60s curl loop on
# 127.0.0.1:2053/login never succeeded and the container FATAL-exited):
# - loopback calls use --noproxy '*' (some PaaS runtimes inject http_proxy
#   env vars, and curl would send localhost traffic to the proxy and fail);
# - the wait tries 127.0.0.1, [::1] and localhost in turn (the panel binds
#   [::]:2053, which is not always reachable over IPv4 loopback), accepts
#   ANY HTTP status as "answering" (a 302/404 still proves the server is
#   up), waits up to 180s, and records the working base URL;
# - every later API call and the nginx panel upstream use that discovered
#   base URL instead of a hardcoded 127.0.0.1.
set -e

PORT="${PORT:-8080}"
XUI_USER="${XUI_USER:-admin}"
export no_proxy="127.0.0.1,localhost,::1"
export NO_PROXY="127.0.0.1,localhost,::1"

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

# 3) Wait for the panel login page (max 180s). Any HTTP status counts as
# answering; only 000 (no connection at all) keeps waiting. Try IPv4
# loopback, IPv6 loopback and localhost in turn each round.
echo "[entry] waiting for panel (up to 180s)..."
PANEL_BASE=""
PANEL_UPSTREAM=""
i=0
while [ $i -lt 180 ]; do
  for BASE in "http://127.0.0.1:2053" "http://[::1]:2053" "http://localhost:2053"; do
    # NB: the `|| true` is REQUIRED — without it, `set -e` kills the script
    # the first time curl fails (connection refused while the panel is
    # still starting), because a failing command substitution in a plain
    # assignment is fatal under `set -e`. (This exact bug killed the
    # container ~5s after start on Shipzo deployment #6, commit 8b6a794.)
    CODE=$(curl -s --noproxy '*' --max-time 5 -o /dev/null -w "%{http_code}" "$BASE/login" 2>/dev/null || true)
    if [ "$CODE" != "000" ] && [ "$CODE" != "" ]; then
      PANEL_BASE="$BASE"
      case "$BASE" in
        "http://127.0.0.1:2053") PANEL_UPSTREAM="127.0.0.1:2053" ;;
        "http://[::1]:2053") PANEL_UPSTREAM="[::1]:2053" ;;
        "http://localhost:2053") PANEL_UPSTREAM="127.0.0.1:2053" ;;
      esac
      echo "[entry] panel answered on $BASE (HTTP $CODE)"
      break 2
    fi
  done
  i=$((i + 1)); sleep 1
done
if [ -z "$PANEL_BASE" ]; then
  echo "[entry] FATAL: panel did not answer in 180s" >&2
  tail -20 /tmp/x-ui.log >&2 || true
  exit 1
fi

# 4) Log in via the API (session cookie stays in /tmp, container-local).
echo "[entry] logging in to the panel API..."
cat > /tmp/login.json <<EOF
{"username":"$XUI_USER","password":"$XUI_PASSWORD"}
EOF
LOGIN_RESP=$(curl -fsS --noproxy '*' -c /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/login.json "$PANEL_BASE/login") || { echo "[entry] FATAL: login request failed" >&2; exit 1; }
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
if curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" 2>/dev/null | grep -q '"remark":"vless-ws"'; then
  echo "[entry] vless-ws already exists — skipping"
else
  RESP=$(curl -fsS --noproxy '*' -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-vless.json "$PANEL_BASE/panel/api/inbounds/add") || { echo "[entry] FATAL: add vless-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] vless-ws created" ;;
    *) echo "[entry] FATAL: add vless-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# --- VMess WS :10002 /vmess ---
cat > /tmp/inbound-vmess.json <<EOF
{"up":0,"down":0,"total":0,"remark":"vmess-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10002,"protocol":"vmess","settings":"{\"clients\":[{\"id\":\"$XRAY_UUID\",\"alterId\":0,\"email\":\"vmess\"}],\"disableInsecureEncryption\":false}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/vmess\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
if curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" 2>/dev/null | grep -q '"remark":"vmess-ws"'; then
  echo "[entry] vmess-ws already exists — skipping"
else
  RESP=$(curl -fsS --noproxy '*' -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-vmess.json "$PANEL_BASE/panel/api/inbounds/add") || { echo "[entry] FATAL: add vmess-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] vmess-ws created" ;;
    *) echo "[entry] FATAL: add vmess-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# --- Trojan WS :10003 /trojan (password = the UUID) ---
cat > /tmp/inbound-trojan.json <<EOF
{"up":0,"down":0,"total":0,"remark":"trojan-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10003,"protocol":"trojan","settings":"{\"clients\":[{\"password\":\"$XRAY_UUID\",\"email\":\"trojan\"}]}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/trojan\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
if curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" 2>/dev/null | grep -q '"remark":"trojan-ws"'; then
  echo "[entry] trojan-ws already exists — skipping"
else
  RESP=$(curl -fsS --noproxy '*' -b /tmp/cookies.txt -H 'Content-Type: application/json' --data @/tmp/inbound-trojan.json "$PANEL_BASE/panel/api/inbounds/add") || { echo "[entry] FATAL: add trojan-ws failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] trojan-ws created" ;;
    *) echo "[entry] FATAL: add trojan-ws rejected: $RESP" >&2; exit 1 ;;
  esac
fi

# 6) Summary (remarks only — never print UUIDs or passwords).
echo "[entry] inbounds now present:"
curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" 2>/dev/null | grep -o '"remark":"[^"]*"' || echo "[entry] WARNING: could not list inbounds for summary"

# 7) nginx on $PORT in the foreground (x-ui keeps running in background).
# The panel upstream uses the address the wait loop actually reached.
echo "[entry] generating nginx config for port $PORT (panel upstream $PANEL_UPSTREAM)..."
sed -e "s/__PORT__/$PORT/g" -e "s/__PANEL_UPSTREAM__/$PANEL_UPSTREAM/g" /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf
nginx -t || { echo "[entry] FATAL: nginx -t failed" >&2; exit 1; }
echo "[entry] starting nginx on $PORT (x-ui pid $XUI_PID in background)"
exec nginx -g 'daemon off;'
