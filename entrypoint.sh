#!/bin/sh
# 3x-ui single-port entrypoint.
# All secrets come from env only (never baked into the image, never written
# to any file that leaves the container). Transient files live in /tmp.
# Required env: XRAY_UUID, XUI_PASSWORD.
# Optional env: XUI_USER (default admin), PORT (default 8080).
# Flow: set panel creds via CLI -> start x-ui in background -> start nginx
# EARLY on $PORT (so the platform sees the port listening within seconds,
# even while the panel is still starting) -> wait for the panel -> fetch a
# CSRF token -> log in via API -> create the 3 WS inbounds if missing
# (idempotent, so container restarts converge) -> reload nginx if the panel
# upstream differs -> wait on nginx (foreground keep-alive).
#
# Robustness (learned live on Shipzo/Acqua/Hostly 2026-12-07):
# - loopback calls use --noproxy '*' (some PaaS runtimes inject http_proxy
#   env vars, and curl would send localhost traffic to the proxy and fail);
# - the wait tries 127.0.0.1, [::1] and localhost in turn (the panel binds
#   [::]:2053, which is not always reachable over IPv4 loopback), accepts
#   ANY HTTP status as "answering" (a 302/404 still proves the server is
#   up), waits up to 180s, and records the working base URL;
# - the wait loop's curl probe MUST have `|| true`: without it, `set -e`
#   kills the script on the first refused probe (curl exit 7), because a
#   failing command substitution in a plain assignment is fatal under
#   `set -e`. (This exact bug killed the container ~5s after start on
#   Shipzo deployment #6 and Acqua deploy #3, commit 8b6a794.)
# - 3x-ui v3.12.0 protects POST /login (and all panel API POSTs) with a
#   CSRF middleware: a bare login POST is rejected 403. The fix is the
#   documented flow — GET /csrf-token (public, sets the session cookie),
#   then send the token as X-CSRF-Token with the same cookie jar on every
#   POST. Wrong credentials return HTTP 200 with success:false, NOT 403,
#   so a 403 after this fix would mean the CSRF flow itself broke.
#   CRITICAL (proven by Shipzo deployment #8/#9, round 4): the login
#   handler calls session.SetLoginUser, which runs s.Clear() — it WIPES
#   the pre-login CSRF token from the session ("the CSRF token above
#   all, outlives the privilege change" is forbidden). So the token
#   fetched before login is DEAD after login, and every API POST with it
#   gets 403. The entrypoint MUST re-fetch /csrf-token AFTER a successful
#   login and use the fresh post-login token for all inbound adds.
# - the panel API creates clients DISABLED unless the client JSON says
#   "enable":true: a client created without it has enable:false, and the
#   Xray-config builder SKIPS disabled clients entirely (model.go: a
#   client with enable:false is `continue`d out of the config), so the
#   UUID is not in the running Xray at all and every session is closed
#   immediately (WS close 1000) even though the UUID is "correct" and
#   the panel shows the inbound enabled. This was the Shipzo round-6
#   mystery: root 200, /vless 400, inbounds listed, UUID matching — but
#   the handshake failed. The entrypoint therefore sets "enable":true
#   on every client it creates, and repairs an existing inbound whose
#   client is disabled by updating it (jq reads the list).
# - nginx starts BEFORE the panel is ready (Acqua kills the deploy if
#   nothing answers on $PORT within 60s, and the panel can take ~60s+ to
#   start on a 0.13 vCPU / 128 MB container). nginx returns 502 for /
#   until the panel is up, then 200; /vless, /vmess, /trojan return 502
#   until Xray is up. The final config is reloaded if the discovered
#   panel upstream differs from the 127.0.0.1:2053 default.
# - the nginx config lives in /tmp (NOT /etc/nginx): AcquaCloud runs the
#   container as a non-root user and /etc/nginx is NOT writable there, so
#   writing /etc/nginx/nginx.conf dies with "Permission denied" and
#   `set -e` kills the container in ~4s (Acqua deploy #5, round 4).
#   nginx is started with `-c /tmp/nginx.conf -p /tmp/nginx/` so its
#   temp paths also resolve under /tmp. The template is read from
#   /etc/nginx/nginx.conf.template (readable everywhere); only the
#   generated config moves to /tmp.
# - every later API call and the nginx panel upstream use the discovered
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

# 2b) Start nginx EARLY on $PORT with the default panel upstream, so the
# platform health check sees a listening port within seconds. Reloaded
# later if the discovered upstream differs. Config + prefix live in /tmp
# (see header note: /etc/nginx is not writable on AcquaCloud).
echo "[entry] starting nginx early on $PORT (panel upstream 127.0.0.1:2053)..."
mkdir -p /tmp/nginx/logs /tmp/nginx/client_body_temp /tmp/nginx/proxy_temp /tmp/nginx/fastcgi_temp /tmp/nginx/uwsgi_temp /tmp/nginx/scgi_temp
sed -e "s/__PORT__/$PORT/g" -e "s/__PANEL_UPSTREAM__/127.0.0.1:2053/g" /etc/nginx/nginx.conf.template > /tmp/nginx.conf
nginx -c /tmp/nginx.conf -p /tmp/nginx/ -t || { echo "[entry] FATAL: nginx -t failed" >&2; exit 1; }
nginx -c /tmp/nginx.conf -p /tmp/nginx/ -g 'daemon off;' &
NGINX_PID=$!
echo "[entry] nginx started (pid $NGINX_PID)"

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
    # assignment is fatal under `set -e`.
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

# 4) CSRF token (3x-ui v3.12.0 requires X-CSRF-Token on every POST).
# GET /csrf-token is public and sets the session cookie; the same cookie
# jar must be used for the token fetch, the login and all API calls.
echo "[entry] fetching CSRF token..."
CSRF_RESP=$(curl -s --noproxy '*' -c /tmp/cookies.txt -b /tmp/cookies.txt --max-time 10 "$PANEL_BASE/csrf-token" 2>/dev/null || true)
CSRF_TOKEN=$(printf '%s' "$CSRF_RESP" | sed -n 's/.*"obj":"\([^"]*\)".*/\1/p')
if [ -z "$CSRF_TOKEN" ]; then
  echo "[entry] FATAL: could not get CSRF token: $CSRF_RESP" >&2
  exit 1
fi
echo "[entry] CSRF token OK"

# 5) Log in via the API (session cookie stays in /tmp, container-local).
echo "[entry] logging in to the panel API..."
cat > /tmp/login.json <<EOF
{"username":"$XUI_USER","password":"$XUI_PASSWORD"}
EOF
LOGIN_RESP=$(curl -s --noproxy '*' -c /tmp/cookies.txt -b /tmp/cookies.txt -H "X-CSRF-Token: $CSRF_TOKEN" -H 'Content-Type: application/json' --data @/tmp/login.json -w "\n%{http_code}" "$PANEL_BASE/login" 2>/dev/null || true)
rm -f /tmp/login.json
case "$LOGIN_RESP" in
  *'"success":true'*) echo "[entry] login OK" ;;
  *) echo "[entry] FATAL: login rejected: $LOGIN_RESP" >&2; exit 1 ;;
esac

# 5b) Re-fetch the CSRF token AFTER login. The login handler clears the
# session (SetLoginUser -> s.Clear()), which wipes the pre-login token —
# using it on any API POST returns 403. The fresh token lives in the
# logged-in session (same cookie jar).
echo "[entry] refreshing CSRF token after login..."
CSRF_RESP=$(curl -s --noproxy '*' -c /tmp/cookies.txt -b /tmp/cookies.txt --max-time 10 "$PANEL_BASE/csrf-token" 2>/dev/null || true)
CSRF_TOKEN=$(printf '%s' "$CSRF_RESP" | sed -n 's/.*"obj":"\([^"]*\)".*/\1/p')
if [ -z "$CSRF_TOKEN" ]; then
  echo "[entry] FATAL: could not refresh CSRF token after login: $CSRF_RESP" >&2
  exit 1
fi
echo "[entry] CSRF token refreshed"

# 6) Ensure the three WS inbounds exist AND their client is enabled
# (idempotent, so container restarts converge). Creates a missing inbound
# with "enable":true on its client; if the inbound exists but its client
# is disabled (the round-6 bug), updates the inbound to enable it.
ensure_inbound() {
  REMARK="$1"; JSONFILE="$2"
  curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" -o /tmp/inbounds.json 2>/dev/null || { echo "[entry] FATAL: could not list inbounds" >&2; exit 1; }
  IB_ID=$(jq -r --arg r "$REMARK" '.obj[] | select(.remark==$r) | .id' /tmp/inbounds.json 2>/dev/null | head -1)
  if [ -z "$IB_ID" ] || [ "$IB_ID" = "null" ]; then
    echo "[entry] $REMARK missing — creating..."
    RESP=$(curl -fsS --noproxy '*' -c /tmp/cookies.txt -b /tmp/cookies.txt -H "X-CSRF-Token: $CSRF_TOKEN" -H 'Content-Type: application/json' --data @"$JSONFILE" "$PANEL_BASE/panel/api/inbounds/add") || { echo "[entry] FATAL: add $REMARK failed (HTTP)" >&2; exit 1; }
    case "$RESP" in
      *'"success":true'*) echo "[entry] $REMARK created" ;;
      *) echo "[entry] FATAL: add $REMARK rejected: $RESP" >&2; exit 1 ;;
    esac
    return
  fi
  CLIENT_ON=$(jq -r --arg r "$REMARK" '.obj[] | select(.remark==$r) | (.settings | if type=="string" then fromjson else . end) | .clients[0].enable' /tmp/inbounds.json 2>/dev/null | head -1)
  if [ "$CLIENT_ON" = "true" ]; then
    echo "[entry] $REMARK already exists with an enabled client — skipping"
    return
  fi
  echo "[entry] $REMARK exists but its client is disabled — enabling via update..."
  jq --argjson id "$IB_ID" '. + {id: $id}' "$JSONFILE" > /tmp/inbound-update.json
  RESP=$(curl -fsS --noproxy '*' -c /tmp/cookies.txt -b /tmp/cookies.txt -H "X-CSRF-Token: $CSRF_TOKEN" -H 'Content-Type: application/json' --data @/tmp/inbound-update.json "$PANEL_BASE/panel/api/inbounds/update/$IB_ID") || { echo "[entry] FATAL: update $REMARK failed (HTTP)" >&2; exit 1; }
  case "$RESP" in
    *'"success":true'*) echo "[entry] $REMARK client enabled" ;;
    *) echo "[entry] FATAL: update $REMARK rejected: $RESP" >&2; exit 1 ;;
  esac
}

# --- VLESS WS :10001 /vless ---
cat > /tmp/inbound-vless.json <<EOF
{"up":0,"down":0,"total":0,"remark":"vless-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10001,"protocol":"vless","settings":"{\"clients\":[{\"id\":\"$XRAY_UUID\",\"flow\":\"\",\"email\":\"vless\",\"enable\":true}],\"decryption\":\"none\",\"fallbacks\":[]}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/vless\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
ensure_inbound "vless-ws" /tmp/inbound-vless.json

# --- VMess WS :10002 /vmess ---
cat > /tmp/inbound-vmess.json <<EOF
{"up":0,"down":0,"total":0,"remark":"vmess-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10002,"protocol":"vmess","settings":"{\"clients\":[{\"id\":\"$XRAY_UUID\",\"alterId\":0,\"email\":\"vmess\",\"enable\":true}],\"disableInsecureEncryption\":false}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/vmess\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
ensure_inbound "vmess-ws" /tmp/inbound-vmess.json

# --- Trojan WS :10003 /trojan (password = the UUID) ---
cat > /tmp/inbound-trojan.json <<EOF
{"up":0,"down":0,"total":0,"remark":"trojan-ws","enable":true,"expiryTime":0,"listen":"127.0.0.1","port":10003,"protocol":"trojan","settings":"{\"clients\":[{\"password\":\"$XRAY_UUID\",\"email\":\"trojan\",\"enable\":true}]}","streamSettings":"{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"path\":\"/trojan\",\"headers\":{}}}","sniffing":"{\"enabled\":true,\"destOverride\":[\"http\",\"tls\",\"quic\",\"fakedns\"]}"}
EOF
ensure_inbound "trojan-ws" /tmp/inbound-trojan.json

# 7) Summary (remarks only — never print UUIDs or passwords).
echo "[entry] inbounds now present:"
curl -fsS --noproxy '*' -b /tmp/cookies.txt "$PANEL_BASE/panel/api/inbounds/list" 2>/dev/null | grep -o '"remark":"[^"]*"' || echo "[entry] WARNING: could not list inbounds for summary"

# 8) If the discovered panel upstream differs from the early default,
# regenerate the nginx config and reload.
if [ "$PANEL_UPSTREAM" != "127.0.0.1:2053" ]; then
  echo "[entry] panel upstream is $PANEL_UPSTREAM — reloading nginx..."
  sed -e "s/__PORT__/$PORT/g" -e "s/__PANEL_UPSTREAM__/$PANEL_UPSTREAM/g" /etc/nginx/nginx.conf.template > /tmp/nginx.conf
  nginx -c /tmp/nginx.conf -p /tmp/nginx/ -t || { echo "[entry] FATAL: nginx -t failed on reload config" >&2; exit 1; }
  nginx -c /tmp/nginx.conf -p /tmp/nginx/ -s reload || { echo "[entry] FATAL: nginx reload failed" >&2; exit 1; }
  echo "[entry] nginx reloaded with upstream $PANEL_UPSTREAM"
else
  echo "[entry] panel upstream is the default 127.0.0.1:2053 — no reload needed"
fi

# 9) Keep the container alive on nginx (x-ui runs in the background).
# If nginx exits, the container stops and the platform restarts it.
echo "[entry] setup complete — serving on $PORT (x-ui pid $XUI_PID, nginx pid $NGINX_PID)"
wait $NGINX_PID
