#!/usr/bin/env bash
# Runs INSIDE the Hermes VM as root (copied in and removed by `hermes-vm.sh dashboard`).
#   dashboard-guest.sh status    prints "enabled=yes|no listening=yes|no"
#   dashboard-guest.sh enable    publish the dashboard on the VM's loopback only (127.0.0.1:9119) and recreate the container
#   dashboard-guest.sh disable   stop publishing it
# The dashboard itself is a service inside the Hermes image that starts when HERMES_DASHBOARD=1; the compose file
# ships with the two blocks that turn it on commented out (guest/files/hermes/compose.yaml.tpl). This only toggles them.
set -euo pipefail
MODE=${1:?mode: status | enable | disable}
COMPOSE=/home/hermes/hermes/compose.yaml
HUID=$(id -u hermes)
as_hermes() { runuser -u hermes -- env XDG_RUNTIME_DIR="/run/user/$HUID" DOCKER_HOST="unix:///run/user/$HUID/docker.sock" "$@"; }

[ -f "$COMPOSE" ] || { echo "ERROR: $COMPOSE not found" >&2; exit 1; }

is_enabled() {
  grep -qE '^      - "127\.0\.0\.1:9119:9119"$' "$COMPOSE" && grep -qE '^      HERMES_DASHBOARD: "1"$' "$COMPOSE"
}
is_listening() { ss -Hltn 'sport = :9119' 2>/dev/null | grep -q .; }
recreate() { as_hermes bash -c 'cd ~/hermes && docker compose up -d' ; }
restore_and_fail() {
  cp -p "$COMPOSE.before-dashboard" "$COMPOSE"
  echo "ERROR: $1. Your compose file was put back as it was." >&2
  exit 1
}

case "$MODE" in
  status)
    printf 'enabled=%s listening=%s\n' "$(is_enabled && echo yes || echo no)" "$(is_listening && echo yes || echo no)"
    ;;

  enable)
    if is_enabled; then echo "Already enabled in $COMPOSE"; exit 0; fi
    # Only toggle the blocks the build wrote. If the file was edited by hand and doesn't have them, say so.
    for pat in '^    # ports:$' '^    #   - "127\.0\.0\.1:9119:9119"$' '^    # environment:$' '^    #   HERMES_DASHBOARD: "1"$'; do
      grep -qE "$pat" "$COMPOSE" || {
        echo "ERROR: $COMPOSE doesn't have the commented-out dashboard blocks (looked for: $pat)." >&2
        echo "       Add these under the hermes service by hand, then run: docker compose up -d" >&2
        printf '         ports:\n           - "127.0.0.1:9119:9119"\n         environment:\n           HERMES_DASHBOARD: "1"\n' >&2
        exit 3
      }
    done
    cp -p "$COMPOSE" "$COMPOSE.before-dashboard"
    sed -i \
      -e 's|^    # ports:$|    ports:|' \
      -e 's|^    #   - "127\.0\.0\.1:9119:9119"$|      - "127.0.0.1:9119:9119"|' \
      -e 's|^    # environment:$|    environment:|' \
      -e 's|^    #   HERMES_DASHBOARD: "1"$|      HERMES_DASHBOARD: "1"|' "$COMPOSE"
    chown hermes:hermes "$COMPOSE"; chmod 0640 "$COMPOSE"
    as_hermes bash -c 'cd ~/hermes && docker compose config --quiet' || restore_and_fail "the edited compose file isn't valid"
    recreate || restore_and_fail "Docker couldn't start Hermes with the dashboard published"
    echo "Enabled: dashboard published on the VM's 127.0.0.1:9119"
    ;;

  disable)
    if ! is_enabled; then echo "Not enabled in $COMPOSE"; exit 0; fi
    cp -p "$COMPOSE" "$COMPOSE.before-dashboard"
    sed -i \
      -e 's|^    ports:$|    # ports:|' \
      -e 's|^      - "127\.0\.0\.1:9119:9119"$|    #   - "127.0.0.1:9119:9119"|' \
      -e 's|^    environment:$|    # environment:|' \
      -e 's|^      HERMES_DASHBOARD: "1"$|    #   HERMES_DASHBOARD: "1"|' "$COMPOSE"
    chown hermes:hermes "$COMPOSE"; chmod 0640 "$COMPOSE"
    as_hermes bash -c 'cd ~/hermes && docker compose config --quiet' || restore_and_fail "the edited compose file isn't valid"
    recreate || restore_and_fail "Docker couldn't restart Hermes"
    echo "Disabled: the dashboard is no longer published"
    ;;

  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac
