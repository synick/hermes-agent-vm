# shellcheck shell=bash
# The optional MCP upstream route: what an HTTP status from it means, and a one-request check of the gateway.
#
# Why one request, never a retry: an upstream often throttles failed logins per client IP (for example 10 failures
# in 60 s, then 429). The gateway is the only client that upstream sees, so one bad credential locks out EVERY
# client of that server, not just the VM. So nothing here retries, and nothing loops.
# guest/verify-guest.sh has its own short copy of the fail list (it runs inside the VM); keep the two in step.

# mcp_verdict STATUS [WHERE] : prints what an HTTP status from <gateway>/<route>/mcp means.
# Returns 0 when the route works (anything that isn't one of the failures below, e.g. the MCP server's own 400/405/406
# for a bare GET) and 1 when it doesn't. WHERE is "mac" (the default: probed from this Mac) or "vm".
mcp_verdict() {
  local code=$1 where=${2:-mac}
  case "$code" in
    401) echo "the upstream rejected the credential: check the Keychain entry (./hermes-vm.sh configure). Stop and fix it before anything else tries: repeated bad attempts can lock out every client of that server for about 60 s"; return 1 ;;
    429) echo "the upstream is throttling failed logins: stop and wait 60 s, do not retry in a loop. If a 401 came first, fix the credential. Hermes may have parked this MCP server: restart Hermes and start a new session"; return 1 ;;
    403) echo "the gateway refused the path, so the route isn't set up: run ./hermes-vm.sh host (it says why if the credential is missing or invalid)"; return 1 ;;
    502) echo "the gateway can't reach the upstream: DNS, a firewall app such as Little Snitch (a rule tied to the caddy binary needs re-approving after 'brew upgrade caddy'), or the upstream is down"; return 1 ;;
    000|'')
      if [ "$where" = vm ]; then
        echo "the gateway can't reach the upstream: DNS, a firewall app such as Little Snitch (a rule tied to the caddy binary needs re-approving after 'brew upgrade caddy'), or the upstream is down"
      else echo "nothing answered on the gateway: are both VMs running? (./hermes-vm.sh status)"; fi
      return 1 ;;
    *) echo "reachable, and the upstream accepted the request (HTTP $code)"; return 0 ;;
  esac
}

# mcp_probe_status : ONE request to <gateway>/<route>/mcp, sent from inside Hermes (the way the agent reaches it, so it
# also proves the router's forward). Prints the HTTP status; returns 1 if the request couldn't be attempted at all
# (Hermes not running, no SSH key loaded, SSH failed). Every step is time-limited, so this can't hang.
# It runs in Hermes because the Mac can't reliably connect to its own uplink address: pf or a firewall app may
# silently drop that, and macOS 'nc -w' doesn't limit a connect (only 'nc -G' does), so a Mac-side probe would stall.
mcp_probe_status() {
  local out rc=0
  vm_running hermes || return 1
  { [ -f "${SSH_KEY:-}" ] && ssh-add -l 2>/dev/null | grep -q "${SSH_KEY_COMMENT:-hermes-vm}"; } || return 1
  out=$(vm_ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
        "curl -s -o /dev/null -w '%{http_code}' -m 10 http://$VM_GW:$LLM_PORT/$MCP_UPSTREAM_PREFIX/mcp" 2>/dev/null) || rc=$?
  [ "$rc" -ne 255 ] || return 1   # 255 = ssh itself failed (curl's own failures still print 000)
  case "$out" in [0-9][0-9][0-9]) printf '%s' "$out" ;; *) return 1 ;; esac
}

# mcp_check_gateway : the one-request check (mcp_probe_status), then a verdict. Returns 0 when fine or skipped, 1 on a
# failure. Prints no credential: the gateway adds it, and this request carries none.
mcp_check_gateway() {
  [ -n "${MCP_UPSTREAM_URL:-}" ] || return 0
  local code msg
  if ! code=$(mcp_probe_status); then
    info "MCP upstream not checked: couldn't reach Hermes over SSH (is it running?). './hermes-vm.sh verify' checks it later."
    return 0
  fi
  if msg=$(mcp_verdict "$code" vm); then ok "MCP upstream: $msg"; return 0; fi
  warn "MCP upstream: $msg"
  return 1
}
