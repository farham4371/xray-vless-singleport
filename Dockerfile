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
# if it cannot create /var/log/x-ui and its database under /app (the
# base image's XUI_MAIN_FOLDER): "failed to create log folder
# /var/log/x-ui: permission denied" and "Error initializing database:
# unable to open database file". Pre-create the log dir and make both
# paths world-writable so a non-root user can write them. (Root platforms
# are unaffected.)
RUN mkdir -p /var/log/x-ui && chmod 777 /var/log/x-ui && chmod 777 /app

COPY nginx.conf.template /etc/nginx/nginx.conf.template
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]
