#!/usr/bin/env bash
# Runs INSIDE the Hermes VM as root (copied in and removed by `hermes-vm.sh dashboard`).
#   dashboard-guest.sh status    prints "enabled=yes|no listening=yes|no legacy=yes|no"
#   dashboard-guest.sh enable    serve the Hermes Webapp on the VM's loopback (127.0.0.1:9120) and, for the router's HTTPS proxy,
#                                only when WEBAPP_HTTPS=yes, on the VM's private-network address too (HERMES_IP env, firewalled
#                                to the router), and recreate the container
#   dashboard-guest.sh disable   stop serving it
# The Webapp is the browser version of Hermes Desktop, served by the gateway that already runs in the container. It is
# on when webapp.enabled is true in the container's config.yaml, and it must bind 0.0.0.0 inside the container for
# Docker's published port to reach it (Hermes then requires a sign-in; set with `hermes webapp password`). The compose
# file publishes that port on the VM's 127.0.0.1 only. "legacy" is the older, deprecated `hermes dashboard` on 9119,
# which an earlier version of this script enabled; `enable` replaces it.
set -euo pipefail
MODE=${1:?mode: status | enable | disable}
HERMES_IP=${HERMES_IP:?HERMES_IP not set}
HTTPS=${WEBAPP_HTTPS:-no}
COMPOSE=/home/hermes/hermes/compose.yaml
PORT=9120
# The router-facing address gets its own host port. Rootless Docker (inferred from its error on a real VM) also binds
# 127.0.0.1:<host port> for it, so reusing 9120 fails with "address already in use" next to the loopback line.
LAN_PORT=9121
HUID=$(id -u hermes)
as_hermes() { runuser -u hermes -- env XDG_RUNTIME_DIR="/run/user/$HUID" DOCKER_HOST="unix:///run/user/$HUID/docker.sock" "$@"; }
in_container() { as_hermes docker exec -u hermes hermes "$@"; }

[ -f "$COMPOSE" ] || { echo "ERROR: $COMPOSE not found" >&2; exit 1; }

PORT_ON='^      - "127\.0\.0\.1:9120:9120"$'
LEGACY_ON='^      - "127\.0\.0\.1:9119:9119"$|^      HERMES_DASHBOARD: "1"$'
is_enabled() { grep -qE '^    ports:$' "$COMPOSE" && grep -qE "$PORT_ON" "$COMPOSE"; }
# The second published address, for the router's HTTPS proxy.
LAN_LINE="      - \"$HERMES_IP:$LAN_PORT:9120\""
has_lan() { grep -qxF "$LAN_LINE" "$COMPOSE"; }
# The second address is published exactly when HTTPS through the router is wanted.
lan_ok() { if [ "$HTTPS" = yes ]; then has_lan; else ! has_lan; fi; }
is_legacy() { grep -qE "$LEGACY_ON" "$COMPOSE"; }
# Any HTTP answer through the published port means the Webapp is up (000 = nothing answered).
is_listening() {
  local code
  code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null || true)
  [ -n "$code" ] && [ "$code" != 000 ]
}
recreate() { as_hermes bash -c 'cd ~/hermes && docker compose up -d'; }
validate() { as_hermes bash -c 'cd ~/hermes && docker compose config --quiet'; }
restore_and_fail() {
  cp -p "$COMPOSE.before-dashboard" "$COMPOSE"
  echo "ERROR: $1. Your compose file was put back as it was." >&2
  # A failed recreate leaves the container stopped: bring it back up with the restored file.
  recreate >&2 || echo "ERROR: Hermes didn't start again. In the VM, run: cd ~/hermes && docker compose up -d" >&2
  exit 1
}
# The legacy dashboard's environment block, commented out (kept as comments so the file stays readable).
LEGACY_OFF=(-e 's~^    environment:$~    # environment:~' -e 's~^      HERMES_DASHBOARD: "1"$~    #   HERMES_DASHBOARD: "1"~')

case "$MODE" in
  status)
    printf 'enabled=%s listening=%s legacy=%s\n' "$(is_enabled && echo yes || echo no)" "$(is_listening && echo yes || echo no)" \
      "$(is_legacy && echo yes || echo no)"
    ;;

  enable)
    if is_enabled && lan_ok && ! is_legacy; then echo "Already enabled in $COMPOSE"; exit 0; fi
    # Only toggle what the build wrote (or what an earlier version of this script left). A hand-edited file may differ.
    if ! grep -qE '^    #? ?ports:$' "$COMPOSE" || ! grep -qE '^ +(# +)?- "127\.0\.0\.1:(9119|9120):(9119|9120)"$' "$COMPOSE"; then
      echo "ERROR: $COMPOSE doesn't have the dashboard's ports block." >&2
      echo "       Add this under the hermes service by hand, then run: docker compose up -d" >&2
      printf '         ports:\n           - "127.0.0.1:%s:%s"\n' "$PORT" "$PORT" >&2
      exit 3
    fi
    # The Webapp's config is set inside the running container, so start Hermes first if it is stopped.
    in_container true >/dev/null 2>&1 || recreate || { echo "ERROR: Hermes isn't running and didn't start" >&2; exit 1; }
    cp -p "$COMPOSE" "$COMPOSE.before-dashboard"
    sed -E -i \
      -e 's~^    # ports:$~    ports:~' \
      -e 's~^    #   - "127\.0\.0\.1:(9119|9120):(9119|9120)"$~      - "127.0.0.1:9120:9120"~' \
      -e 's~^      - "127\.0\.0\.1:9119:9119"$~      - "127.0.0.1:9120:9120"~' "$COMPOSE"
    if is_legacy; then sed -i "${LEGACY_OFF[@]}" "$COMPOSE"; fi
    # HTTPS wanted: also publish on the private-network address (the router's proxy reaches it there; Hermes's firewall
    # lets only the router in). Not wanted: make sure that line is gone.
    if [ "$HTTPS" = yes ]; then
      has_lan || sed -i "/^      - \"127\.0\.0\.1:9120:9120\"$/a\\
$LAN_LINE" "$COMPOSE"
    else
      sed -i "\\~^ *- \"$HERMES_IP:$LAN_PORT:9120\"$~d" "$COMPOSE"
    fi
    chown hermes:hermes "$COMPOSE"; chmod 0640 "$COMPOSE"
    validate || restore_and_fail "the edited compose file isn't valid"
    is_enabled && lan_ok || restore_and_fail "the edit didn't produce the expected ports block"
    # Serve the Webapp on every interface *inside* the container; the published port keeps it on the VM's loopback.
    in_container hermes config set webapp.host 0.0.0.0 && in_container hermes config set webapp.port "$PORT" \
      && in_container hermes config set webapp.enabled true || restore_and_fail "couldn't set the Webapp's config"
    recreate || restore_and_fail "Docker couldn't start Hermes with the Webapp published"
    echo "Enabled: the Webapp is published on the VM's 127.0.0.1:$PORT"
    if [ "$HTTPS" = yes ]; then echo "Also published on $HERMES_IP:$LAN_PORT, which only the router may reach"; fi
    ;;

  disable)
    if ! is_enabled && ! is_legacy; then echo "Not enabled in $COMPOSE"; exit 0; fi
    cp -p "$COMPOSE" "$COMPOSE.before-dashboard"
    sed -E -i \
      -e 's~^    ports:$~    # ports:~' \
      -e 's~^      - "127\.0\.0\.1:(9119|9120):(9119|9120)"$~    #   - "127.0.0.1:9120:9120"~' \
      -e "\\~^ *- \"$HERMES_IP:$LAN_PORT:9120\"$~d" "$COMPOSE"
    if is_legacy; then sed -i "${LEGACY_OFF[@]}" "$COMPOSE"; fi
    chown hermes:hermes "$COMPOSE"; chmod 0640 "$COMPOSE"
    validate || restore_and_fail "the edited compose file isn't valid"
    in_container hermes config set webapp.enabled false || restore_and_fail "couldn't turn the Webapp off in Hermes's config"
    recreate || restore_and_fail "Docker couldn't restart Hermes"
    echo "Disabled: the Webapp is no longer served or published"
    ;;

  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac
