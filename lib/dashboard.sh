# shellcheck shell=bash
# dashboard: reach the Hermes Webapp (the browser version of Hermes Desktop; it replaces the deprecated `hermes
# dashboard`) from the Mac through an SSH tunnel, and switch it on or off in the VM.
#
#   Mac 127.0.0.1:PORT ──[ssh -L, via the router]──> Hermes VM 127.0.0.1:9120 ──> the Webapp served by the Hermes gateway
#
# The Webapp is never published beyond the VM's own loopback, so the SSH tunnel is the only way in, and the tunnel
# only listens on the Mac's loopback. Hermes also makes it ask for a sign-in (it must listen on 0.0.0.0 inside the
# container, which Hermes treats as network-facing), and `dashboard enable` helps you set that.

DASH_VM_PORT=9120

# _dash_guest MODE : run guest/dashboard-guest.sh as root in Hermes (copied in and removed afterwards). Returns its status.
_dash_guest() {
  local rc=0
  vm_scp "$REPO/guest/dashboard-guest.sh" /tmp/hermes-dashboard.sh || die "Couldn't copy the dashboard helper into Hermes"
  vm_sudo "bash /tmp/hermes-dashboard.sh $1" || rc=$?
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

_dash_enable() {
  say "Enable the Hermes Webapp"
  info "This will:"
  info "  1. let you set the Webapp's username and password (Hermes makes it ask for a sign-in)"
  info "  2. turn the Webapp on in Hermes and publish it on Hermes's own loopback only (127.0.0.1:$DASH_VM_PORT inside the VM)"
  [ "${DASH_LEGACY:-no}" != yes ] || info "  3. switch off the old, deprecated dashboard (port 9119) that an earlier version of this tool enabled"
  info "  Then recreate the Hermes container (a few seconds; its data is kept)."
  info "Nothing is opened to your network: the only way in is the SSH tunnel from this Mac."
  yes_default "Continue?" || return 1
  if yes_default "Set or change the Webapp login now?"; then
    info "You'll be asked for the VM admin password once (for sudo), then for the Webapp's username and password."
    offer_password_clipboard
    vm_ssh -t "sudo machinectl shell hermes@ /bin/bash -lc 'cd ~/hermes && docker compose exec -u hermes hermes hermes webapp password'" \
      || die "Setting the Webapp login failed, so nothing was enabled. Run: ./hermes-vm.sh dashboard enable"
  fi
  _dash_guest enable || die "Couldn't enable the Webapp (see above). Nothing else was changed."
  ok "Webapp enabled. Open it with: ./hermes-vm.sh dashboard"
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
  info "Sign in with the username and password you set with: ./hermes-vm.sh dashboard enable"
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
  case "${1:-}" in enable|disable|status|open) sub=$1; shift ;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)    [ -n "${2:-}" ] || die "--port needs a number"; port=$2; shift 2 ;;
      --port=*)  port=${1#--port=}; shift ;;
      --no-open) open_it=no; shift ;;
      *)         die "Unknown option '$1'. Usage: ./hermes-vm.sh dashboard [enable|disable|status] [--port N] [--no-open]" ;;
    esac
  done
  _valid_int "$port" 1024 65535 || die "--port: pick a number from 1024 to 65535"

  load_config; _require_vm; ensure_agent_key
  vm_running hermes || die "Hermes isn't running. Start it with: ./hermes-vm.sh start"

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
      ok "Webapp disabled: nothing is served or published from the VM any more"
      ;;
    status)
      _dash_state
      say "Hermes Webapp"
      info "Enabled in the VM:   $DASH_ENABLED"
      info "Listening in the VM: $DASH_LISTENING (on its own loopback, port $DASH_VM_PORT)"
      [ "$DASH_LEGACY" != yes ] || warn "The old, deprecated dashboard (port 9119) is still on; './hermes-vm.sh dashboard enable' switches to the Webapp"
      info "Reach it from this Mac with: ./hermes-vm.sh dashboard"
      ;;
    open)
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
