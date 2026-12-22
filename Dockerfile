# syntax=docker/dockerfile:1.7
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=zh_CN.UTF-8 \
    LANGUAGE=zh_CN:zh \
    LC_ALL=zh_CN.UTF-8 \
    TZ=Asia/Shanghai

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    locales tzdata \
    xvfb xauth x11-utils x11-xserver-utils x11vnc novnc websockify openbox scrot \
    dbus dbus-x11 network-manager dnsmasq-base iw iproute2 iputils-ping iptables \
    procps psmisc ca-certificates curl \
    microsocks tinyproxy \
    libxtst6 libnss3 libnss3-tools auditd \
    libgtk-3-0 libgbm1 libasound2t64 libatspi2.0-0 libatk1.0-0 libatk-bridge2.0-0 \
    libcups2 libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 \
    libxrandr2 libpango-1.0-0 libcairo2 libx11-6 libx11-xcb1 libxcb1 \
    libxcb-dri3-0 libxext6 libxss1 libsecret-1-0 libcanberra0 libcanberra-gtk3-0 \
    fonts-noto-cjk fonts-dejavu-core \
 && sed -i 's/# zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen \
 && locale-gen \
 && ln -snf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
 && echo Asia/Shanghai > /etc/timezone \
 && rm -rf /var/lib/apt/lists/*

# Unpack official Volcengine Feilian Linux .deb without postinst (no systemd in container)
RUN --mount=type=bind,source=dist,target=/tmp/feilian-dist,ro \
    set -eux; \
    deb="$(ls /tmp/feilian-dist/FeiLian_Linux_*.deb 2>/dev/null | head -n1 || true)"; \
    [ -n "$deb" ] || { echo "ERROR: Put official FeiLian_Linux_*.deb into dist/ before building." >&2; exit 1; }; \
    dpkg-deb -x "$deb" /; \
    mkdir -p \
      /opt/apps/com.volcengine.feilian/files/data/edlp/back_paks/ui \
      /opt/apps/com.volcengine.feilian/files/data/edlp/back_paks/cfg \
      /opt/apps/com.volcengine.feilian/files/logs; \
    chown -R root:root /opt/apps/com.volcengine.feilian/files; \
    [ -f /etc/NetworkManager/dnsmasq.d/corplink.conf ] && chown root:root /etc/NetworkManager/dnsmasq.d/corplink.conf || true; \
    chmod 755 /opt/apps/com.volcengine.feilian/files/corplink \
              /opt/apps/com.volcengine.feilian/files/corplink-service

# Non-root users: feilian (Electron GUI) and socks (VPN-only proxy kill-switch)
RUN groupadd -g 1000 feilian \
 && useradd -m -u 1000 -g 1000 -s /bin/bash feilian \
 && groupadd -g 1001 socks \
 && useradd -r -u 1001 -g 1001 -s /usr/sbin/nologin socks \
 && mkdir -p /home/feilian/.config/CorpLink/logs \
 && chown -R feilian:feilian /home/feilian

# Browser + XDG URL handlers for SSO login (Feishu/Lark/IdP) and corplink:// callbacks
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    chromium xdg-utils desktop-file-utils libglib2.0-bin \
 && rm -rf /var/lib/apt/lists/* \
 && sed -i 's|--no-sandbox %U|--no-sandbox --disable-gpu --disable-dev-shm-usage %U|g' \
    /usr/share/applications/corplink.desktop \
    /usr/share/applications/com.volcengine.feilian.desktop \
 && mkdir -p /etc/chromium/policies/managed

COPY chromium-feilian /usr/local/bin/chromium-feilian
COPY xdg-open /usr/local/bin/xdg-open
COPY chromium-feilian.desktop /usr/share/applications/chromium-feilian.desktop
COPY chromium-policy.json /etc/chromium/policies/managed/feilian.json
RUN chmod 755 /usr/local/bin/chromium-feilian /usr/local/bin/xdg-open \
 && update-desktop-database /usr/share/applications

# NetworkManager must not touch container's eth0
RUN mkdir -p /etc/NetworkManager/conf.d /etc/NetworkManager/system-connections /var/lib/NetworkManager \
 && printf '%s\n' \
    '[keyfile]' \
    'unmanaged-devices=interface-name:eth0;interface-name:docker0;interface-name:veth*;interface-name:br-*' \
    > /etc/NetworkManager/conf.d/99-feilian-unmanaged.conf \
 && chmod 700 /etc/NetworkManager/system-connections

# Redirect noVNC root straight into auto-connected scaled session
RUN printf '%s\n' \
    '<!doctype html><meta http-equiv="refresh" content="0;url=vnc.html?autoconnect=1&resize=scale">' \
    > /usr/share/novnc/index.html

# Register Feilian in dpkg so corplink-service's `dpkg -L com.volcengine.feilian` check passes
# and neutralize post_uninstall.sh so corplink-service can never rm -rf /opt/apps/com.volcengine.feilian/files
RUN --mount=type=bind,source=dist,target=/tmp/feilian-dist,ro \
    set -eux; \
    deb="$(ls /tmp/feilian-dist/FeiLian_Linux_*.deb | head -n1)"; \
    pkg="$(dpkg-deb -f "$deb" Package)"; \
    { printf '\nPackage: %s\nStatus: install ok installed\n' "$pkg"; \
      dpkg-deb -f "$deb" | grep -v '^Package:'; \
      printf '\n'; } >> /var/lib/dpkg/status; \
    dpkg-deb --fsys-tarfile "$deb" | tar -tf - \
      | sed -e 's|^\./|/|' -e 's|^\.$|/.|' -e 's|/$||' -e 's|^$|/.|' \
      | grep '^/' | sort -u > "/var/lib/dpkg/info/${pkg}.list"; \
    printf '#!/bin/bash\nexit 0\n' > /opt/apps/com.volcengine.feilian/files/post_uninstall.sh; \
    chmod 555 /opt/apps/com.volcengine.feilian/files/post_uninstall.sh; \
    dpkg -L "$pkg" >/dev/null

COPY tinyproxy.conf /etc/tinyproxy/feilian-tinyproxy.conf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 755 /usr/local/bin/entrypoint.sh

EXPOSE 6080 1080 8888

HEALTHCHECK --interval=30s --timeout=5s --start-period=45s --retries=3 \
    CMD pgrep -f '/opt/apps/com.volcengine.feilian/files/corplink-service' >/dev/null && ss -ltn | grep -q ':1080' || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
