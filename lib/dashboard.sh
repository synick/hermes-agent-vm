# shellcheck shell=bash
# dashboard: reach the Hermes Webapp (the browser version of Hermes Desktop; it replaces the deprecated `hermes
# dashboard`) from the Mac, and switch it on or off in the VM. Two ways in (HTTPS only if WEBAPP_HTTPS=yes, asked by
# `configure`, or turned on with `dashboard https`):
#
#   HTTPS (opt-in):  Mac ──https://<router uplink address>──> Caddy on the router VM ──> Hermes VM <HERMES_IP>:9121
#                    The router's firewall accepts port 443 from the Mac only; Hermes's firewall accepts 9121 from the
#                    router only. The router's certificate is self-signed; the Mac trusts that one certificate.
#   Tunnel (`dashboard tunnel`): Mac 127.0.0.1:PORT ──[ssh -L, via the router]──> Hermes VM 127.0.0.1:9120
#
# Nothing else can reach the Webapp: the VM's published ports are its own loopback and its router-facing address, and
# the tunnel only listens on the Mac's loopback. Hermes also makes it ask for a sign-in (it must listen on 0.0.0.0 inside the
# container, which Hermes treats as network-facing), and `dashboard enable` helps you set that.

DASH_VM_PORT=9120

# _dash_guest MODE : run guest/dashboard-guest.sh as root in Hermes (copied in and removed afterwards). Returns its status.
_dash_guest() {
  local rc=0
  vm_scp "$REPO/guest/dashboard-guest.sh" /tmp/hermes-dashboard.sh || die "Couldn't copy the dashboard helper into Hermes"
  vm_sudo "env HERMES_IP='$HERMES_IP' WEBAPP_HTTPS='${WEBAPP_HTTPS:-no}' bash /tmp/hermes-dashboard.sh $1" || rc=$?
  vm_ssh -o BatchMode=yes "rm -f /tmp/hermes-dashboard.sh" || true
  return "$rc"
}

# _dash_state : sets DASH_ENABLED, DASH_LISTENING and DASH_LEGACY (yes|no) from what Hermes reports.
_dash_state() {
  local out
  out=$(_dash_guest status) || die "Couldn't read the Webapp's state from Hermes"
  DASH_ENABLED=$(printf '%s' "$out" | sed -n 's/.*enabled=\([a-z]*\).*/\1/p')
  DASH_LISTENING=$(printf '%s' "$out" | sed -n 's/.*listening=\([a-z]*\).*/\1/p')
  DASH_LEGACY=$(printf '%s' "$out" | sed -n 's/.*legacy=\([a-z]*\).*/\1/p')
}

# _dash_router MODE : run guest/router/70-dashboard-https.sh as root on the router VM. Prints its output.
_dash_router() {
  local rc=0
  vm_running router || die "The router VM isn't running. Start it with: ./hermes-vm.sh start"
  _push_bundle --router hermes-dash "$REPO/guest/router/70-dashboard-https.sh" "$REPO/guest/router/nftables.conf.tpl"
  vm_ssh --router -o BatchMode=yes "rm -rf /tmp/hermes-dash && mkdir -p /tmp/hermes-dash && tar -xzf /tmp/hermes-dash.tgz -C /tmp/hermes-dash" \
    || die "Couldn't copy the HTTPS helper to the router"
  vm_sudo --router "env HERMES_IP='$HERMES_IP' ROUTER_WAN_IP='$ROUTER_WAN_IP' VM_GW='$VM_GW' UPLINK_GW='$UPLINK_GW' LLM_PORT='$LLM_PORT' \
      FW_FILES=/tmp/hermes-dash bash /tmp/hermes-dash/70-dashboard-https.sh $1" || rc=$?
  vm_ssh --router -o BatchMode=yes "rm -rf /tmp/hermes-dash /tmp/hermes-dash.tgz" || true
  return "$rc"
}

DASH_CERT="$CONFIG_DIR/dashboard-router.crt"
_dash_url() { printf 'https://%s' "$ROUTER_WAN_IP"; }

# _dash_https_state : sets DASH_HTTPS (yes|no): is the router serving HTTPS for the Webapp?
_dash_https_state() {
  local out
  [ "${WEBAPP_HTTPS:-no}" = yes ] && vm_running router || { DASH_HTTPS=no; return 0; }
  out=$(_dash_router status 2>/dev/null) || { DASH_HTTPS=no; return 0; }
  DASH_HTTPS=$(printf '%s' "$out" | sed -n 's/.*https=\([a-z]*\).*/\1/p'); DASH_HTTPS=${DASH_HTTPS:-no}
}

# _dash_https_enable : make the router proxy HTTPS to the Webapp, and make the Mac trust the router's one certificate.
_dash_https_enable() {
  local previous=${WEBAPP_HTTPS:-no}
  say "HTTPS to the Webapp, through the router VM"
  info "This will:"
  info "  1. add one rule to Hermes's firewall: the router may reach the Webapp's port (9121), nothing else new"
  info "  2. install Caddy on the router VM (from Ubuntu's repositories), with a self-signed certificate for $ROUTER_WAN_IP"
  info "  3. load the router firewall that accepts HTTPS (port 443) from this Mac only, and the Mac's pf rule for it"
  info "  4. trust that one certificate (not a certificate authority) in your login keychain, so the browser accepts it"
  yes_default "Continue?" || return 1
  if [ "$previous" != yes ]; then WEBAPP_HTTPS=yes; save_config; fi
  _apply_guest_firewall
  # Publish the Webapp on Hermes's router-facing address as well (a no-op if it already is).
  _dash_guest enable || die "Couldn't publish the Webapp to the router (see above)"
  info "Updating the Mac's pf rules (your Mac password, for sudo)"
  export_config   # the templates read the settings from the environment (as `host` does)
  _host_pf        # not behind "||": that would switch off errexit inside it, so a failed render could go unnoticed
  _dash_router enable || die "Setting up HTTPS on the router failed (see above). Nothing on the Mac was changed."
  vm_ssh --router -o BatchMode=yes "cat /etc/caddy/dashboard.crt" > "$DASH_CERT.new" \
    || die "Couldn't read the router's certificate"
  grep -q 'BEGIN CERTIFICATE' "$DASH_CERT.new" || die "The router's certificate looks wrong; not trusting it"
  mv "$DASH_CERT.new" "$DASH_CERT"
  info "Trusting that certificate for this Mac's login keychain (macOS will ask for your password)."
  security add-trusted-cert -r trustRoot -p ssl -k "$HOME/Library/Keychains/login.keychain-db" "$DASH_CERT" \
    || die "Couldn't trust the certificate. HTTPS is up on the router, but the browser will warn; or use: ./hermes-vm.sh dashboard tunnel"
  if curl -s -o /dev/null -m 8 --cacert "$DASH_CERT" -w '%{http_code}' "$(_dash_url)/" | grep -qv '^000$'; then
    ok "HTTPS works: $(_dash_url)"
  else
    warn "Set up, but $(_dash_url) didn't answer from this Mac. Is Hermes up and the Webapp enabled? ./hermes-vm.sh dashboard status"
  fi
}

# _dash_set_login MODE : set the Webapp's username and password in Hermes. MODE 'restart' also restarts Hermes, which
# only reads the sign-in when it starts ('no-restart' when the caller recreates the container anyway).
# `hermes webapp password` asks for the password only, so the username is asked here and passed with --username.
_dash_set_login() {
  local mode=$1 DASH_USER="" cmd
  ask DASH_USER "Webapp username" "admin"
  case "$DASH_USER" in ''|-*|*[!A-Za-z0-9._@-]*) warn "Username: letters, digits and . _ @ - only (not starting with -)"; return 1 ;; esac
  info "You'll be asked for the VM admin password once (for sudo), then for the new Webapp password, twice."
  offer_password_clipboard
  cmd="cd ~/hermes && docker compose exec -u hermes hermes hermes webapp password --username $DASH_USER"
  [ "$mode" != restart ] || cmd="$cmd && docker compose restart hermes"
  vm_ssh -t "sudo machinectl shell hermes@ /bin/bash -lc '$cmd'" || return 1
  info "Sign in as: $DASH_USER  (the output above should say the sign-in was set for that user)"
}

_dash_enable() {
  say "Enable the Hermes Webapp"
  info "This will:"
  info "  1. let you set the Webapp's username and password (Hermes makes it ask for a sign-in)"
  info "  2. turn the Webapp on in Hermes and publish it on Hermes's own loopback (for the SSH tunnel)"
  [ "${DASH_LEGACY:-no}" != yes ] || info "  3. switch off the old, deprecated dashboard (port 9119) that an earlier version of this tool enabled"
  info "  Then recreate the Hermes container (a few seconds; its data is kept)."
  [ "${WEBAPP_HTTPS:-no}" != yes ] || info "Then (next step, asks again) HTTPS through the router VM, reachable from this Mac only."
  yes_default "Continue?" || return 1
  if yes_default "Set or change the Webapp login now?"; then
    _dash_set_login no-restart || die "Setting the Webapp login failed, so nothing was enabled. Run: ./hermes-vm.sh dashboard enable"
  fi
  _dash_guest enable || die "Couldn't enable the Webapp (see above). Nothing else was changed."
  ok "Webapp enabled in Hermes"
  if [ "${WEBAPP_HTTPS:-no}" = yes ]; then
    _dash_https_enable || info "Skipped HTTPS. Open it through the SSH tunnel with: ./hermes-vm.sh dashboard tunnel"
  else
    info "Open it with: ./hermes-vm.sh dashboard  (SSH tunnel). For HTTPS through the router instead: ./hermes-vm.sh dashboard https"
  fi
}

# _dash_wait_listening : after (re)starting Hermes, give the Webapp up to ~45 seconds to come up.
_dash_wait_listening() {
  local i=0
  while [ "$i" -lt 15 ]; do
    _dash_state
    [ "$DASH_LISTENING" = yes ] && return 0
    i=$((i + 1)); sleep 3
  done
  return 1
}

# _dash_port_owner PORT : who holds 127.0.0.1:PORT on this Mac? Sets DASH_OWNER_PID, DASH_OWNER_NAME and DASH_OWNER to
#   free   nothing is listening
#   ours   this tool's own tunnel (an ssh -N -L from this Mac's PORT to the Webapp's port in the VM, with our key) that answers
#   stuck  the same kind of tunnel, but it doesn't answer (a hung ssh, or the VM's side is down)
#   other  anything else
_dash_port_owner() {
  local port=$1 cmd code
  DASH_OWNER=free; DASH_OWNER_PID=""; DASH_OWNER_NAME=""
  DASH_OWNER_PID=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -1 || true)
  [ -n "$DASH_OWNER_PID" ] || return 0
  DASH_OWNER_NAME=$(ps -p "$DASH_OWNER_PID" -o comm= 2>/dev/null | sed 's#.*/##' || true)
  cmd=$(ps -p "$DASH_OWNER_PID" -o command= 2>/dev/null || true)
  DASH_OWNER=other
  case "$cmd" in
    ssh\ *|*/ssh\ *)
      case "$cmd" in
        *" -L 127.0.0.1:$port:127.0.0.1:$DASH_VM_PORT "*) 
          case "$cmd" in *"$SSH_KEY"*) DASH_OWNER=stuck ;; esac ;;
      esac ;;
  esac
  if [ "$DASH_OWNER" = stuck ]; then
    # One request through the tunnel to the Webapp (it reaches Hermes, not any upstream); any HTTP answer means it is alive.
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$port/" 2>/dev/null || true)
    case "$code" in ''|000) ;; *) DASH_OWNER=ours ;; esac
  fi
}

# _dash_reuse PORT OPEN(yes|no) : the tunnel is already running: don't start another, just show the Webapp again.
_dash_reuse() {
  local port=$1 open_it=$2 url="http://localhost:$1"
  say "Hermes Webapp"
  ok "Already open: this tool's tunnel is running (pid $DASH_OWNER_PID) and the Webapp answers at $url"
  if [ "$open_it" = yes ]; then open "$url"; ok "Opened it in your browser again"; else info "Open it at $url"; fi
  info "The tunnel stays up in the terminal where you started it (Ctrl-C there closes it)."
}

# _dash_port_must_be_free PORT : stop with a clear message unless nothing listens on PORT (ours-and-alive is handled before this).
_dash_port_must_be_free() {
  local port=$1
  _dash_port_owner "$port"
  case "$DASH_OWNER" in
    free)  return 0 ;;
    ours)  die "A tunnel to the Webapp is already open on port $port (pid $DASH_OWNER_PID). Run ./hermes-vm.sh dashboard to show it again." ;;
    stuck) die "Port $port is held by this tool's tunnel (pid $DASH_OWNER_PID), but it isn't answering. Close it with: kill $DASH_OWNER_PID, then run ./hermes-vm.sh dashboard again." ;;
    *)     die "Port $port on this Mac is in use by '${DASH_OWNER_NAME:-another program}' (pid $DASH_OWNER_PID), not by this tool. Pick another: ./hermes-vm.sh dashboard --port $((port + 1))" ;;
  esac
}

# _dash_tunnel PORT OPEN(yes|no) : forward 127.0.0.1:PORT on the Mac to the Webapp in Hermes until Ctrl-C.
_dash_tunnel() {
  local port=$1 open_it=$2 url opener="" rc=0 interrupted=no
  url="http://localhost:$port"
  _dash_port_must_be_free "$port"
  say "Hermes Webapp"
  ok "Tunnel: $url on this Mac (loopback only) -> the Webapp in Hermes, through the router"
  info "Sign in with your Webapp login (forgotten? ./hermes-vm.sh dashboard password)"
  info "Press Ctrl-C to close the tunnel."
  if [ "$open_it" = yes ]; then
    # Open the browser once the tunnel is accepting connections (up to 20 seconds).
    ( i=0; while [ "$i" -lt 20 ]; do if nc -z 127.0.0.1 "$port" 2>/dev/null; then open "$url"; exit 0; fi; i=$((i + 1)); sleep 1; done ) &
    opener=$!
  fi
  trap 'interrupted=yes' INT   # Ctrl-C ends the tunnel, not this script mid-sentence (ssh exits 255 on it, as on a failure)
  vm_ssh -N -L "127.0.0.1:$port:127.0.0.1:$DASH_VM_PORT" -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 || rc=$?
  trap - INT
  [ -z "$opener" ] || kill "$opener" 2>/dev/null || true
  if [ "$interrupted" = yes ] || [ "$rc" -eq 0 ]; then echo; ok "Tunnel closed"
  else warn "The tunnel stopped (ssh exit $rc). Is Hermes still running? ./hermes-vm.sh status"; fi
}

cmd_dashboard() {
  local sub=open port=$DASH_VM_PORT open_it=yes
  case "${1:-}" in enable|disable|status|open|tunnel|https|password) sub=$1; shift ;; esac
  if [ "$sub" = https ] && [ "${1:-}" = off ]; then sub=https-off; shift; fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)    [ -n "${2:-}" ] || die "--port needs a number"; port=$2; shift 2 ;;
      --port=*)  port=${1#--port=}; shift ;;
      --no-open) open_it=no; shift ;;
      *)         die "Unknown option '$1'. Usage: ./hermes-vm.sh dashboard [enable|disable|status|password|tunnel|https [off]] [--port N] [--no-open]" ;;
    esac
  done
  _valid_int "$port" 1024 65535 || die "--port: pick a number from 1024 to 65535"

  load_config; _require_vm; ensure_agent_key
  vm_running hermes || die "Hermes isn't running. Start it with: ./hermes-vm.sh start"

  if [ "$sub" = open ]; then
    _dash_https_state
    if [ "$DASH_HTTPS" = yes ]; then
      say "Hermes Webapp"
      ok "$(_dash_url) (HTTPS through the router; only this Mac can connect)"
      info "Sign in with your Webapp login (forgotten? ./hermes-vm.sh dashboard password)"
      if [ "$open_it" = yes ]; then open "$(_dash_url)"; fi
      return 0
    fi
    [ "${WEBAPP_HTTPS:-no}" != yes ] || info "HTTPS isn't set up on the router (./hermes-vm.sh dashboard https); using the SSH tunnel."
    sub=tunnel
  fi

  case "$sub" in
    enable)
      _dash_state
      if [ "$DASH_ENABLED" = yes ] && [ "$DASH_LEGACY" != yes ]; then
        ok "The Webapp is already enabled. Open it with: ./hermes-vm.sh dashboard"; return 0
      fi
      _dash_enable || return 0
      ;;
    disable)
      _dash_state
      { [ "$DASH_ENABLED" = yes ] || [ "$DASH_LEGACY" = yes ]; } || { ok "The Webapp isn't enabled"; return 0; }
      _dash_guest disable || die "Couldn't disable the Webapp (see above)"
      if vm_running router; then _dash_router disable || warn "Couldn't stop HTTPS on the router; run disable again with the router up"; fi
      ok "Webapp disabled: nothing is served or published from the VM any more, and the router no longer serves HTTPS"
      ;;
    status)
      _dash_state
      say "Hermes Webapp"
      info "Enabled in the VM:   $DASH_ENABLED"
      info "Listening in the VM: $DASH_LISTENING (on its own loopback, port $DASH_VM_PORT)"
      [ "$DASH_LEGACY" != yes ] || warn "The old, deprecated dashboard (port 9119) is still on; './hermes-vm.sh dashboard enable' switches to the Webapp"
      _dash_https_state
      info "HTTPS on the router:  $DASH_HTTPS ($(_dash_url), this Mac only)"
      info "Reach it from this Mac with: ./hermes-vm.sh dashboard   (or the SSH tunnel: ./hermes-vm.sh dashboard tunnel)"
      ;;
    password)
      _dash_state
      [ "$DASH_ENABLED" = yes ] || die "The Webapp isn't enabled yet. Run: ./hermes-vm.sh dashboard enable"
      say "Webapp login"
      info "Sets the username and password, then restarts Hermes so they take effect."
      _dash_set_login restart || die "Setting the Webapp login failed (see above)"
      ;;
    https-off)
      WEBAPP_HTTPS=no; save_config
      _dash_router disable || die "Couldn't turn HTTPS off on the router (see above)"
      _apply_guest_firewall
      _dash_state
      [ "$DASH_ENABLED" != yes ] || _dash_guest enable || die "Couldn't stop publishing the Webapp to the router (see above)"
      rm -f "$DASH_CERT"
      ok "HTTPS is off: the router no longer serves it. Use: ./hermes-vm.sh dashboard  (SSH tunnel)"
      info "To drop the old certificate from your Keychain, delete 'hermes-router' in Keychain Access."
      ;;
    https)
      _dash_state
      [ "$DASH_ENABLED" = yes ] || die "The Webapp isn't enabled yet. Run: ./hermes-vm.sh dashboard enable"
      _dash_https_enable
      ;;
    tunnel)
      # A tunnel of ours is already up on this port (say, in another terminal tab): reuse it and open the browser again.
      _dash_port_owner "$port"
      if [ "$DASH_OWNER" = ours ]; then _dash_reuse "$port" "$open_it"; return 0; fi
      [ "$DASH_OWNER" = free ] || _dash_port_must_be_free "$port"
      _dash_state
      if [ "$DASH_ENABLED" != yes ] || [ "$DASH_LEGACY" = yes ]; then
        if [ "$DASH_LEGACY" = yes ]; then info "The old, deprecated dashboard is on; the Webapp replaces it."
        else info "The Webapp isn't enabled in the VM yet."; fi
        _dash_enable || return 0
        info "Waiting for the Webapp to start (up to 45 seconds)"
        _dash_wait_listening || die "The Webapp didn't start. Check Hermes's log: ./hermes-vm.sh ssh, then: sudo machinectl shell hermes@ and docker compose logs hermes"
      elif [ "$DASH_LISTENING" != yes ]; then
        info "Enabled, but not listening yet: waiting up to 45 seconds"
        _dash_wait_listening || die "The Webapp isn't listening. Check Hermes's log: ./hermes-vm.sh ssh, then: sudo machinectl shell hermes@ and docker compose logs hermes"
      fi
      _dash_tunnel "$port" "$open_it"
      ;;
  esac
}
