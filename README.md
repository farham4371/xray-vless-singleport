# xray-vless-singleport — 3x-ui (Sanaei panel) on a single public port

Test image: can 3x-ui run on the single-port PaaS platforms (CranL, Shipzo,
Ghaymah, AcquaCloud, Hostly)? Each platform exposes exactly ONE public
HTTP(S) port per app, no UDP, no extra TCP ports, no persistent disk on free
tiers. So this image runs nginx on `$PORT` as a path router:

| Public path | Inside the container |
|---|---|
| `/` (panel login, UI, `/panel/api/*`) | 3x-ui on 127.0.0.1:2053 |
| `/vless` | Xray VLESS WS inbound on 127.0.0.1:10001 |
| `/vmess` | Xray VMess WS inbound on 127.0.0.1:10002 |
| `/trojan` | Xray Trojan WS inbound on 127.0.0.1:10003 |

Base image: `ghcr.io/mhsanaei/3x-ui:v3.12.0` (pinned; latest release as of
2026-12-07). The entrypoint sets the panel login, starts 3x-ui, then creates
the three WS inbounds via the 3x-ui API (idempotent — container restarts
converge instead of duplicating inbounds).

## Env vars (set by the platform at deploy time; nothing secret is baked in)

| Var | Meaning |
|---|---|
| `XRAY_UUID` (required) | Client UUID for VLESS + VMess; password for Trojan |
| `XUI_PASSWORD` (required) | 3x-ui panel login password |
| `XUI_USER` (optional, default `admin`) | 3x-ui panel login username |
| `PORT` (optional, default `8080`) | Public port nginx listens on |

## Known limits (by design — these are the test questions, not bugs)

- No Reality / TCP / UDP inbounds (WireGuard, TUIC, Hysteria): a single
  HTTP(S) port cannot expose them.
- No persistent disk on free tiers: the 3x-ui SQLite DB (`/app/x-ui.db`)
  may be lost when the container is recreated. The entrypoint recreates the
  three inbounds on a fresh DB, but panel-added clients would be lost.
- Ghaymah sleeps after ~15 min idle; any HTTP request wakes it.
- AcquaCloud gives 128 MB/app: 3x-ui + xray + nginx may OOM there.

## Verify

- `https://<host>/` → 200, 3x-ui login page.
- `https://<host>/vless` → 400 (Xray WS probe).
- VLESS WS handshake: `vless_handshake.py <host> <uuid>` (path `/vless`).
