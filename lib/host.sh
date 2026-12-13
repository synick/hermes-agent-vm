# shellcheck shell=bash
# host: everything on the Mac side. Each step is idempotent, so re-running is safe.

cmd_host() {
  load_config
  export_config
  say "Mac setup"
  info "This needs administrator rights (sudo) for three things, and nothing else:"
  info "  1. creating the two VMware Fusion networks ($FUSION_VMNET for Hermes, $UPLINK_VMNET for the router)"
  info "  2. installing the pf firewall anchor $PF_ANCHOR_NAME and its loader ($PF_DAEMON_LABEL)"
  info "  3. (later) reading pf rule counters during 'verify'"
  sudo -v || die "sudo is required for host setup"

  _host_fusion_networks
  _host_pf
  _host_llm_check
  _host_caddy
}

# _fusion_net_lines VMNET SUBNET MODE : the "answer" lines Fusion's networking file must contain.
#   isolated = no Mac adapter, no DHCP, no NAT: a private wire between Hermes and the router.
#   nat      = Mac adapter, DHCP and NAT: the router's way out.
_fusion_net_lines() {
  local n=${1#vmnet} subnet=$2 mode=$3
  echo "VNET_${n}_HOSTONLY_SUBNET=$subnet"
  echo "VNET_${n}_HOSTONLY_NETMASK=255.255.255.0"
  if [ "$mode" = isolated ]; then
    echo "VNET_${n}_VIRTUAL_ADAPTER=no"
    echo "VNET_${n}_DHCP=no"
  else
    echo "VNET_${n}_VIRTUAL_ADAPTER=yes"
    echo "VNET_${n}_DHCP=yes"
    echo "VNET_${n}_NAT=yes"
  fi
}
_fusion_net_ok() { # _fusion_net_ok VMNET SUBNET MODE
  local netfile="$FUSION_PREFS/networking" kv
  for kv in $(_fusion_net_lines "$@"); do
    grep -q "^answer ${kv%%=*} ${kv#*=}$" "$netfile" 2>/dev/null || return 1
  done
  if [ "$3" = isolated ]; then
    if grep -q "^answer VNET_${1#vmnet}_NAT yes$" "$netfile" 2>/dev/null; then return 1; fi
  else
    [ -f "$FUSION_PREFS/$1/dhcpd.conf" ] || return 1
  fi
  return 0
}
_fusion_net_apply() { # _fusion_net_apply VMNET SUBNET MODE
  local cli="$FUSION_LIB/vmnet-cfgcli" netfile="$FUSION_PREFS/networking" kv n=${1#vmnet}
  if [ "$3" = isolated ]; then
    sudo "$cli" vnetcfgremove "VNET_${n}_NAT" >/dev/null 2>&1 || true
  fi
  # vmnet-cfgcli reports success in text but not reliably in its exit code, so check the file afterwards.
  for kv in $(_fusion_net_lines "$@"); do
    sudo "$cli" vnetcfgadd "${kv%%=*}" "${kv#*=}" >/dev/null 2>&1 || true
    grep -q "^answer ${kv%%=*} ${kv#*=}$" "$netfile" \
      || die "Couldn't set ${kv%%=*}=${kv#*=} in $netfile. See 'Creating the Fusion networks by hand' in the README."
  done
}

_host_fusion_networks() {
  say "VMware Fusion networks"
  local need=""
  if _fusion_net_ok "$FUSION_VMNET" "$VM_SUBNET" isolated; then
    ok "$FUSION_VMNET (Hermes network, $VM_SUBNET/24): isolated - no Mac, no DHCP, no NAT"
  else need="$need hermes"; fi
  if _fusion_net_ok "$UPLINK_VMNET" "$UPLINK_SUBNET" nat; then
    ok "$UPLINK_VMNET (router uplink, $UPLINK_SUBNET/24): NAT + DHCP"
  else need="$need uplink"; fi
  [ -z "$need" ] && return 0

  local role
  for role in hermes router; do
    if vm_running "$role"; then die "$(vm_name_of "$role") is running. Stop the VMs first (./hermes-vm.sh stop): changing Fusion's networks restarts them."; fi
  done
  for role in $need; do
    if [ "$role" = hermes ]; then
      grep -q "^answer VNET_${FUSION_VMNET#vmnet}_" "$FUSION_PREFS/networking" 2>/dev/null \
        && warn "$FUSION_VMNET exists with other settings; it will become hermes-vm's isolated network"
    else
      grep -q "^answer VNET_${UPLINK_VMNET#vmnet}_" "$FUSION_PREFS/networking" 2>/dev/null \
        && warn "$UPLINK_VMNET exists with other settings; it will become the router's uplink"
    fi
  done
  yes_default "Continue?" || die "Pick other network names with ./hermes-vm.sh configure"
  fusion_quit_wait
  case "$need" in *hermes*) _fusion_net_apply "$FUSION_VMNET" "$VM_SUBNET" isolated ;; esac
  case "$need" in *uplink*) _fusion_net_apply "$UPLINK_VMNET" "$UPLINK_SUBNET" nat ;; esac
  sudo "$FUSION_LIB/vmnet-cli" --configure >/dev/null 2>&1 || true
  sudo "$FUSION_LIB/vmnet-cli" --stop >/dev/null 2>&1 || true
  sudo "$FUSION_LIB/vmnet-cli" --start >/dev/null 2>&1 || true
  _fusion_net_ok "$FUSION_VMNET" "$VM_SUBNET" isolated || die "Fusion didn't apply the settings for $FUSION_VMNET. See 'Creating the Fusion networks by hand' in the README."
  _fusion_net_ok "$UPLINK_VMNET" "$UPLINK_SUBNET" nat || die "Fusion didn't create $UPLINK_VMNET/dhcpd.conf. See 'Creating the Fusion networks by hand' in the README."
  ok "$FUSION_VMNET: isolated Hermes network ($VM_SUBNET/24)"
  ok "$UPLINK_VMNET: router uplink with NAT ($UPLINK_SUBNET/24)"
}

_host_pf() {
  say "Firewall: pf anchor $PF_ANCHOR_NAME"
  local tmp
  tmp=$(mktemp -d)
  render "$REPO/host/pf-anchor.tpl" "$tmp/anchor"
  render "$REPO/host/pf-load.sh.tpl" "$tmp/pf-load.sh"
  render "$REPO/host/pf-daemon.plist.tpl" "$tmp/pf.plist"
  plutil -lint -s "$tmp/pf.plist" || die "Generated launchd plist is invalid"

  local out
  # Syntax-check without the VM-interface lines (that interface may not exist yet). mac_nets is filled by pf-load.sh
  # at load time; any valid interface term does for the check (lo0 always exists).
  if ! out=$(grep -v 'vm_if' "$tmp/anchor" | sudo pfctl -a "$PF_ANCHOR_NAME" -D 'mac_nets=(lo0:network)' -nf - 2>&1); then
    echo "$out" | grep -v ALTQ >&2
    die "pf rejected the generated rules ($tmp/anchor)"
  fi

  sudo install -m 0644 -o root -g wheel "$tmp/anchor" "$PF_ANCHOR_FILE"
  sudo install -d -m 0755 -o root -g wheel "$SUPPORT_DIR"
  sudo install -m 0755 -o root -g wheel "$tmp/pf-load.sh" "$PF_LOADER"
  sudo install -m 0644 -o root -g wheel "$tmp/pf.plist" "$PF_DAEMON_PLIST"
  rm -rf "$tmp"

  sudo rm -f /var/run/hermes-vm-pf.iface
  launchd_load system "$PF_DAEMON_LABEL" "$PF_DAEMON_PLIST" sudo
  sleep 1
  sudo "$PF_LOADER"
  if sudo pfctl -a "$PF_ANCHOR_NAME" -s rules 2>/dev/null | grep -q "$UPLINK_GW"; then
    ok "Loaded; re-applied at boot and every 30 seconds by launchd"
  else
    die "The anchor didn't load. Check: sudo pfctl -a $PF_ANCHOR_NAME -s rules"
  fi
}

_host_llm_check() {
  local uport="${LLM_UPSTREAM_PORT:-8000}" listen
  if [ "$uport" = "8000" ]; then
    say "Splash"
    listen=$(lsof -nP -iTCP:8000 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | sort -u | tr '\n' ' ' || true)
    if [ -z "$listen" ]; then
      warn "Splash isn't running (nothing listening on 8000). Start com.lukasz.splash or splash serve."
    else
      ok "Listening on $listen"
    fi
    if command -v ollama >/dev/null && [ -n "$(ollama ps 2>/dev/null | awk 'NR>1')" ]; then
      warn "Ollama has models loaded in memory alongside Splash; run 'ollama stop <model>' to avoid memory contention."
    fi
    return
  fi

  say "Ollama"
  if ! command -v ollama >/dev/null; then
    warn "Not installed. Hermes needs a model; install Ollama, pull $LLM_MODEL, then run ./hermes-vm.sh host again."
    return
  fi
  listen=$(lsof -nP -iTCP:11434 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | sort -u | tr '\n' ' ' || true)
  if [ -z "$listen" ]; then
    warn "Ollama isn't running (nothing listening on 11434). Start the Ollama app."
  elif echo "$listen" | tr ' ' '\n' | grep -v '^$' | grep -qvE '^(127\.0\.0\.1|\[::1\]):11434$'; then
    warn "Ollama is listening beyond loopback ($listen). Anyone on your network can use it."
    info "Fix: launchctl setenv OLLAMA_HOST 127.0.0.1:11434   then quit and reopen Ollama."
  else
    ok "Listening on loopback only"
  fi
  if (ollama list 2>/dev/null || true) | awk 'NR>1 {print $1}' | grep -qxF "$LLM_MODEL"; then
    ok "Model $LLM_MODEL is pulled"
  else
    warn "Model $LLM_MODEL isn't pulled yet: ollama pull $LLM_MODEL"
  fi
}

# _mcp_upstream_block : prints the gateway's optional MCP route (nothing at all while the feature is off).
# One allow-listed path (/<prefix>/mcp) goes to one upstream; the gateway adds the credential from the Keychain,
# so it never enters the VM. Everything else stays 403.
# Fails closed: if the credential is missing, empty or unusable, the route is NOT rendered (with a loud warning) rather
# than rendered with an empty or placeholder Authorization header, which the upstream would count as a failed login.
# The Ollama routes are unaffected, and the MCP path then answers 403 without ever reaching the upstream.
_mcp_upstream_block() {
  [ -n "${MCP_UPSTREAM_URL:-}" ] || return 0
  local prefix=$MCP_UPSTREAM_PREFIX host secret auth why=""
  host=${MCP_UPSTREAM_URL#*://}
  case "$MCP_UPSTREAM_AUTH" in
    none)   auth="" ;;
    basic)  if secret=$(keychain_get "$MCP_KEYCHAIN_ACCOUNT"); then
              case "$secret" in ?*:?*) auth="Basic $(printf '%s' "$secret" | base64 | tr -d '\n')" ;; *) why="the stored credential isn't username:password (both parts non-empty)" ;; esac
            else why="no MCP upstream credential in your Keychain"; fi ;;
    bearer) if secret=$(keychain_get "$MCP_KEYCHAIN_ACCOUNT"); then
              case "$secret" in
                '')                    why="the stored MCP bearer token is empty" ;;
                *[!A-Za-z0-9._~+/=-]*) why="the MCP bearer token has characters this gateway won't write into its config (allowed: letters, digits and . _ ~ + / = -)" ;;
                *)                     auth="Bearer $secret" ;;
              esac
            else why="no MCP upstream credential in your Keychain"; fi ;;
    *)      die "MCP credential type '$MCP_UPSTREAM_AUTH' isn't one of none, basic, bearer" ;;
  esac
  if [ -n "$why" ]; then
    warn "MCP upstream route NOT set up: $why."
    warn "The gateway is running without it (the Ollama routes are fine; /$prefix/mcp answers 403). Fix it with ./hermes-vm.sh configure, then ./hermes-vm.sh host."
    return 0
  fi
  printf '\t@mcp_upstream {\n\t\tmethod GET POST DELETE\n\t\tpath /%s/mcp /%s/mcp/*\n\t}\n' "$prefix" "$prefix"
  printf '\thandle @mcp_upstream {\n\t\turi strip_prefix /%s\n\t\treverse_proxy %s {\n' "$prefix" "$MCP_UPSTREAM_URL"
  printf '\t\t\theader_up Host %s\n\t\t\theader_up -Cookie\n' "$host"
  # header_up replaces anything the VM sent, so it can't smuggle in its own credential.
  if [ -n "$auth" ]; then printf '\t\t\theader_up Authorization "%s"\n' "$auth"; else printf '\t\t\theader_up -Authorization\n'; fi
  printf '\t\t}\n\t}\n\n'
}

_host_caddy() {
  LLM_UPSTREAM_PORT="${LLM_UPSTREAM_PORT:-8000}"
  export LLM_UPSTREAM_PORT
  say "LLM gateway (Caddy on $UPLINK_GW:$LLM_PORT -> 127.0.0.1:$LLM_UPSTREAM_PORT, reached by Hermes through the router)"
  local caddy uid
  caddy=$(command -v caddy) || die "caddy not found (brew install caddy)"
  export CADDY_BIN="$caddy"
  mkdir -p "$LOG_DIR"
  MCP_UPSTREAM_BLOCK=$(_mcp_upstream_block) || exit 1
  export MCP_UPSTREAM_BLOCK
  GIT_UPSTREAM_BLOCK=$(_git_upstream_block) || exit 1
  export GIT_UPSTREAM_BLOCK
  ( umask 077; render "$REPO/host/Caddyfile.tpl" "$CONFIG_DIR/Caddyfile" )
  chmod 600 "$CONFIG_DIR/Caddyfile"
  "$caddy" validate --config "$CONFIG_DIR/Caddyfile" --adapter caddyfile >/dev/null 2>&1 \
    || die "Caddy rejected $CONFIG_DIR/Caddyfile (run: caddy validate --config $CONFIG_DIR/Caddyfile)"
  mkdir -p "$(dirname "$CADDY_AGENT_PLIST")"
  render "$REPO/host/caddy-agent.plist.tpl" "$CADDY_AGENT_PLIST"
  plutil -lint -s "$CADDY_AGENT_PLIST" || die "Generated Caddy plist is invalid"
  uid=$(id -u)
  launchd_load "gui/$uid" "$CADDY_AGENT_LABEL" "$CADDY_AGENT_PLIST"
  ok "Installed as a LaunchAgent. It starts serving once the router's network is up."
  if [ -n "${MCP_UPSTREAM_URL:-}" ]; then
    if grep -q '@mcp_upstream' "$CONFIG_DIR/Caddyfile"; then
      ok "MCP upstream route on: http://$VM_GW:$LLM_PORT/$MCP_UPSTREAM_PREFIX/mcp -> $MCP_UPSTREAM_URL"
      info "In the VM, point Hermes at that address (e.g. hermes mcp add <name> --url http://$VM_GW:$LLM_PORT/$MCP_UPSTREAM_PREFIX/mcp)."
      info "If a firewall app such as Little Snitch is installed, allow Caddy to reach ${MCP_UPSTREAM_URL#*://} (that host and port only)."
      mcp_check_gateway || true   # one request, no retry; it only warns, so the rest of the setup carries on
    else
      warn "MCP upstream is configured but its route was not rendered (see above), so it is off until the credential is fixed."
    fi
  fi
  if [ -n "${GIT_UPSTREAM_URL:-}" ]; then
    if grep -q '@git_upload' "$CONFIG_DIR/Caddyfile"; then
      ok "Git route on: $(git_remote_url) -> $GIT_UPSTREAM_URL/$GIT_UPSTREAM_REPO"
      info "In the VM, use that address as the remote, with no credential."
      info "If a firewall app such as Little Snitch is installed, allow Caddy to reach ${GIT_UPSTREAM_URL#*://}."
      git_check_gateway || true
    else
      warn "A Git repository is configured but its route was not rendered (see above)."
    fi
  fi
}
