# 3x-ui single-port test image.
# Base pinned to 3x-ui v3.12.0 (latest release as of 2026-12-07, verified via the
# github.com/MHSanaei/3x-ui/releases/latest redirect). The base image config
# (GHCR, verified) is Alpine 3.24.4, entrypoint /app/DockerEntrypoint.sh,
# panel on internal port 2053, XUI_MAIN_FOLDER=/app, xray-core bundled.
# Alpine => apk works (nginx install below).
# Design: nginx listens on the platform's single public $PORT and path-routes:
#   /        -> 3x-ui panel (127.0.0.1:2053)
#   /vless   -> Xray VLESS WS inbound (127.0.0.1:10001)
#   /vmess   -> Xray VMess WS inbound (127.0.0.1:10002)
#   /trojan  -> Xray Trojan WS inbound (127.0.0.1:10003)
# No Reality/TCP/UDP inbounds: single-port PaaS cannot expose them. That is
# expected and is part of the test result, not a bug.
FROM ghcr.io/mhsanaei/3x-ui:v3.12.0

# The base entrypoint starts fail2ban (iptables), which cannot work in an
# unprivileged PaaS container. Our own entrypoint replaces it, so disable it.
ENV XUI_ENABLE_FAIL2BAN=false

RUN apk add --no-cache nginx curl wget jq

# AcquaCloud runs the container as a NON-ROOT user. x-ui dies at startup
# if it cannot write its database: the base image declares
# VOLUME ["/etc/x-ui"], so the default DB folder /etc/x-ui is a root-owned
# 755 volume at runtime and the DB file cannot be created there
# ("Error initializing database: unable to open database file").
# A Dockerfile chmod on a VOLUME path is discarded at runtime, so instead
# redirect the DB (and the node-token keyring, which also defaults under
# /etc/x-ui) to a writable temp dir via env. The log folder /var/log/x-ui
# is pre-created world-writable for the same reason. (Root platforms are
# unaffected. No data persists on any of these PaaS platforms anyway.)
ENV XUI_DB_FOLDER=/tmp/x-ui-db
ENV XUI_NODE_TOKEN_KEY_FILE=/tmp/x-ui-db/node_token_key.json
RUN mkdir -p /var/log/x-ui && chmod 777 /var/log/x-ui

COPY nginx.conf.template /etc/nginx/nginx.conf.template
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]
