#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR=/opt/apps/com.volcengine.feilian/files
FEILIAN_USER=feilian
FEILIAN_UID=1000
LOG_DIR=/var/log/feilian

DISPLAY_NUM=${DISPLAY_NUM:-99}
VNC_GEOMETRY=${VNC_GEOMETRY:-1280x860x24}
VNC_PORT=${VNC_PORT:-5900}
NOVNC_PORT=${NOVNC_PORT:-6080}
SOCKS_PORT=${SOCKS_PORT:-1080}
COMPANY_ID=${COMPANY_ID:-}
EXTRA_GUI_ARGS=${EXTRA_GUI_ARGS:---disable-gpu --disable-dev-shm-usage}

log() { printf '[feilian %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { log "FATAL: $*"; exit 1; }

# Store state backups on feilian-home volume (outside APP_DIR) so APP_DIR ops can never wipe them
STATE_DIR="/home/feilian/.feilian-state"
STATE_FILES=(.config.json corplink.conf device.conf rpc.conf vpn.conf localserver.conf localserver.key localserver.pem)
save_state() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  for f in "${STATE_FILES[@]}"; do
    [ -f "$APP_DIR/$f" ] && cp -a "$APP_DIR/$f" "$STATE_DIR/$f" 2>/dev/null || true
  done
  [ -d "$APP_DIR/cert" ] && cp -a "$APP_DIR/cert" "$STATE_DIR/" 2>/dev/null || true
}

CHILDREN=()
cleanup() {
  trap - TERM INT EXIT
  log "Shutting down..."
  save_state
  for pid in "${CHILDREN[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  sleep 1
  for pid in "${CHILDREN[@]:-}"; do kill -9 "$pid" 2>/dev/null || true; done
}
trap cleanup TERM INT EXIT

wait_for_path() {
  local p=$1 t=${2:-30} i=0
  while [ ! -e "$p" ]; do
    i=$((i+1)); [ "$i" -gt $((t*5)) ] && return 1
    sleep 0.2
  done
}

mkdir -p "$LOG_DIR" /run/dbus /run/NetworkManager /run/lock /run/user/"$FEILIAN_UID" \
  "$APP_DIR/data" "$APP_DIR/logs" /var/lib/dbus

# Never let stale uninstall flag trigger self-uninstall
rm -f "$APP_DIR/.uninstall.cfg" "$STATE_DIR/.uninstall.cfg"

# Keep stable machine-id in persistent volume so Feilian device_id survives recreates
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
MID_STORE="$STATE_DIR/.machine-id"
if [ ! -s "$MID_STORE" ]; then
  if [ -s "$APP_DIR/data/.machine-id" ]; then
    cp "$APP_DIR/data/.machine-id" "$MID_STORE"
  else
    dbus-uuidgen > "$MID_STORE"
  fi
fi
cp "$MID_STORE" /etc/machine-id
cp "$MID_STORE" /var/lib/dbus/machine-id

# Restore persisted Feilian session/device/config files into immutable image app dir
for f in "${STATE_FILES[@]}"; do
  if [ -f "$STATE_DIR/$f" ] && [ ! -f "$APP_DIR/$f" ]; then
    cp -a "$STATE_DIR/$f" "$APP_DIR/$f"
    log "Restored $f from persistent state"
  fi
done
if [ -d "$STATE_DIR/cert" ]; then
  mkdir -p "$APP_DIR/cert"
  cp -a "$STATE_DIR/cert/." "$APP_DIR/cert/" 2>/dev/null || true
fi

# Pre-seed company_id if provided and not yet configured
if [ -n "$COMPANY_ID" ] && [ ! -s "$APP_DIR/corplink.conf" ]; then
  printf '{"company_id":"%s"}' "$COMPANY_ID" > "$APP_DIR/corplink.conf"
  log "Seeded company_id=$COMPANY_ID"
fi

# Periodic state snapshot so sudden restarts do not lose Feilian login/certs
(
  set +e
  while sleep 30; do
    save_state
  done
) &
CHILDREN+=($!)

# System D-Bus
if [ ! -S /run/dbus/system_bus_socket ]; then
  rm -f /run/dbus/pid
  dbus-daemon --system --fork --nopidfile || die "system dbus failed"
fi
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/run/dbus/system_bus_socket"
log "system dbus ready"

# NetworkManager (eth0 unmanaged)
mkdir -p /var/lib/NetworkManager /var/run/NetworkManager
/usr/sbin/NetworkManager --no-daemon >"$LOG_DIR/networkmanager.log" 2>&1 &
CHILDREN+=($!)
log "NetworkManager pid=$!"

# Virtual display + openbox + x11vnc + noVNC
export DISPLAY=":$DISPLAY_NUM"
Xvfb "$DISPLAY" -screen 0 "$VNC_GEOMETRY" -nolisten tcp -ac +extension RANDR \
  >"$LOG_DIR/xvfb.log" 2>&1 &
CHILDREN+=($!)
wait_for_path "/tmp/.X11-unix/X${DISPLAY_NUM}" 30 || die "Xvfb failed"

mkdir -p /run/user/"$FEILIAN_UID" /home/feilian/.config /home/feilian/.config/CorpLink/logs
cat > /home/feilian/.config/mimeapps.list <<'EOF'
[Default Applications]
x-scheme-handler/http=chromium-feilian.desktop
x-scheme-handler/https=chromium-feilian.desktop
text/html=chromium-feilian.desktop
x-scheme-handler/corplink=corplink.desktop
x-scheme-handler/feilian=corplink.desktop
x-scheme-handler/seal=corplink.desktop
EOF
chown "$FEILIAN_UID:$FEILIAN_UID" /run/user/"$FEILIAN_UID"
chmod 700 /run/user/"$FEILIAN_UID"
# Clear stale Electron/Chromium singleton locks left by ungraceful host/OrbStack shutdowns
rm -f /home/feilian/.config/CorpLink/Singleton* /home/feilian/.config/chromium/Singleton* 2>/dev/null || true
chown -R "$FEILIAN_UID:$FEILIAN_UID" /home/feilian/.config

runuser -u "$FEILIAN_USER" -- env DISPLAY="$DISPLAY" HOME=/home/feilian \
  openbox >"$LOG_DIR/openbox.log" 2>&1 &
CHILDREN+=($!)

x11vnc -display "$DISPLAY" -forever -shared -rfbport "$VNC_PORT" -localhost -quiet -noxdamage -nopw \
  >"$LOG_DIR/x11vnc.log" 2>&1 &
CHILDREN+=($!)

websockify --web=/usr/share/novnc "0.0.0.0:$NOVNC_PORT" "127.0.0.1:$VNC_PORT" \
  >"$LOG_DIR/novnc.log" 2>&1 &
CHILDREN+=($!)
log "noVNC listening on :$NOVNC_PORT"

# Strict VPN kill-switch for proxy user (socks):
# Proxy traffic may ONLY exit via Feilian utun (or lo), NEVER back out eth0 to host proxy (prevents loops & leaks).
iptables -N FEILIAN_SOCKS_KS 2>/dev/null || iptables -F FEILIAN_SOCKS_KS
iptables -C OUTPUT -j FEILIAN_SOCKS_KS 2>/dev/null || iptables -A OUTPUT -j FEILIAN_SOCKS_KS
iptables -A FEILIAN_SOCKS_KS -m owner --uid-owner socks -o eth0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FEILIAN_SOCKS_KS -m owner --uid-owner socks -o eth0 -p tcp -j REJECT --reject-with tcp-reset
iptables -A FEILIAN_SOCKS_KS -m owner --uid-owner socks -o eth0 -j REJECT --reject-with icmp-net-unreachable
log "Installed VPN kill-switch for socks proxy user"

# SOCKS5 + HTTP proxies (strictly VPN-only via kill-switch)
runuser -u socks -- microsocks -i 0.0.0.0 -p "$SOCKS_PORT" >"$LOG_DIR/microsocks.log" 2>&1 &
CHILDREN+=($!)
log "SOCKS5 (microsocks) listening on :$SOCKS_PORT (user=socks)"

runuser -u socks -- tinyproxy -d -c /etc/tinyproxy/feilian-tinyproxy.conf >"$LOG_DIR/tinyproxy.log" 2>&1 &
CHILDREN+=($!)
log "HTTP proxy (tinyproxy) listening on :8888 (user=socks)"

# Session D-Bus for Electron
SESSION_BUS_ADDRESS="$(runuser -u "$FEILIAN_USER" -- dbus-daemon --session --fork --print-address=1 --print-pid=2 2>/dev/null | head -n1 || true)"
log "session dbus: ${SESSION_BUS_ADDRESS:-none}"

# Official corplink-service (root inside isolated container only)
(
  set +e
  while :; do
    cd "$APP_DIR"
    "$APP_DIR/corplink-service" >>"$LOG_DIR/corplink-service.log" 2>&1
    rc=$?
    log "corplink-service exited rc=$rc, restarting in 3s"
    sleep 3
  done
) &
CHILDREN+=($!)

wait_for_service() {
  local i=0
  while [ "$i" -lt 120 ]; do
    if ss -ltn 2>/dev/null | grep -qE ':31055\b' && ss -ltn 2>/dev/null | grep -qE ':31056\b'; then
      log "corplink-service listening on 31055/31056"
      return 0
    fi
    i=$((i+1)); sleep 0.5
  done
  log "WARNING: corplink-service did not open 31055/31056 within 60s"
  return 1
}
wait_for_service || true

# Official Feilian Electron GUI (non-root user)
(
  set +e
  while :; do
    runuser -u "$FEILIAN_USER" -- env \
      PATH=/usr/local/bin:/usr/bin:/bin \
      BROWSER=/usr/local/bin/chromium-feilian \
      HOME=/home/feilian \
      USER="$FEILIAN_USER" \
      LOGNAME="$FEILIAN_USER" \
      SHELL=/bin/bash \
      DISPLAY="$DISPLAY" \
      XDG_RUNTIME_DIR=/run/user/"$FEILIAN_UID" \
      XDG_SESSION_TYPE=x11 \
      DBUS_SESSION_BUS_ADDRESS="${SESSION_BUS_ADDRESS:-}" \
      LANG=zh_CN.UTF-8 \
      NODE_ENV=production \
      ELECTRON_DISABLE_SECURITY_WARNINGS=1 \
      "$APP_DIR/corplink" --no-sandbox $EXTRA_GUI_ARGS >>"$LOG_DIR/corplink-gui.log" 2>&1
    rc=$?
    log "corplink GUI exited rc=$rc, restarting in 2s"
    sleep 2
  done
) &
CHILDREN+=($!)

log "Ready. Open http://127.0.0.1:${NOVNC_PORT}/ in browser to log in."
wait
