# shellcheck shell=bash
# The optional Git route: ONE repository on one Git server, reachable through the gateway, plus a check of it.
# Same rules as the MCP route (lib/mcp-check.sh): the credential stays on the Mac, and nothing retries, because a
# server that throttles failed logins sees the gateway as one client.

# _git_upstream_block : prints the gateway's Git route (nothing while the feature is off).
# Only the three requests Git's smart HTTP protocol needs are allowed, for one repository. Each is rewritten to a
# fixed upstream path and query, so nothing the VM puts in the URL (dot segments, ?token=) reaches the server.
# Fails closed: without a usable credential the route is not rendered, and the path answers 403.
_git_upstream_block() {
  [ -n "${GIT_UPSTREAM_URL:-}" ] || return 0
  local prefix=$GIT_UPSTREAM_PREFIX repo=$GIT_UPSTREAM_REPO host secret auth why="" base svc
  host=${GIT_UPSTREAM_URL#*://}
  if secret=$(keychain_get "$GIT_KEYCHAIN_ACCOUNT"); then
    case "$secret" in
      ?*:?*) auth="Basic $(printf '%s' "$secret" | base64 | tr -d '\n')" ;;
      *)     why="the stored credential isn't username:token (both parts non-empty)" ;;
    esac
  else why="no Git credential in your Keychain"; fi
  if [ -n "$why" ]; then
    warn "Git route NOT set up: $why."
    warn "The gateway is running without it. Fix it with ./hermes-vm.sh configure, then ./hermes-vm.sh host."
    return 0
  fi
  base="/$prefix/$repo.git"
  for svc in upload receive; do
    # What 'git fetch' (upload-pack) and 'git push' (receive-pack) ask first.
    printf '\t@git_%s_refs {\n\t\tmethod GET\n\t\tpath %s/info/refs\n\t\tquery service=git-%s-pack\n\t}\n' "$svc" "$base" "$svc"
    _git_upstream_handle "git_${svc}_refs" "/$repo.git/info/refs?service=git-$svc-pack" "$host" "$auth"
    # The transfer itself. The trailing '?' drops any query.
    printf '\t@git_%s {\n\t\tmethod POST\n\t\tpath %s/git-%s-pack\n\t}\n' "$svc" "$base" "$svc"
    _git_upstream_handle "git_$svc" "/$repo.git/git-$svc-pack?" "$host" "$auth"
  done
}
_git_upstream_handle() { # _git_upstream_handle MATCHER UPSTREAM_URI HOST AUTH
  printf '\thandle @%s {\n\t\trewrite * %s\n\t\treverse_proxy %s {\n' "$1" "$2" "$GIT_UPSTREAM_URL"
  printf '\t\t\theader_up Host %s\n\t\t\theader_up -Cookie\n\t\t\theader_up -X-Webauth-*\n' "$3"
  printf '\t\t\theader_up Authorization "%s"\n\t\t}\n\t}\n\n' "$4"
}

# git_verdict STATUS SERVICE : what the status of <repo>.git/info/refs?service=git-<SERVICE>-pack means.
git_verdict() {
  local code=$1 what=read
  [ "$2" = receive ] && what=write
  case "$code" in
    200) echo "$what access works"; return 0 ;;
    401) echo "the server rejected the credential: fix it (./hermes-vm.sh configure) before anything else tries"; return 1 ;;
    429) echo "the server is throttling failed logins: wait 60 s, do not retry in a loop"; return 1 ;;
    403) echo "no $what access, or the gateway has no Git route (./hermes-vm.sh host says why)"; return 1 ;;
    404) echo "repository not found: check owner/repo, and that this user has access to it"; return 1 ;;
    502) echo "the gateway can't reach the Git server: DNS, a host firewall app (allow Caddy), or the server is down"; return 1 ;;
    000|'') echo "the gateway can't be reached or the Git server didn't answer in time"; return 1 ;;
    *) echo "unexpected HTTP $code"; return 1 ;;
  esac
}

git_remote_url() { echo "http://$VM_GW:$LLM_PORT/$GIT_UPSTREAM_PREFIX/$GIT_UPSTREAM_REPO.git"; }

# git_probe_status SERVICE : ONE request from inside Hermes (see mcp_probe_status for why from there).
git_probe_status() {
  local out rc=0
  vm_running hermes || return 1
  { [ -f "${SSH_KEY:-}" ] && ssh-add -l 2>/dev/null | grep -q "${SSH_KEY_COMMENT:-hermes-vm}"; } || return 1
  out=$(vm_ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
        "curl -s -o /dev/null -w '%{http_code}' -m 10 '$(git_remote_url)/info/refs?service=git-$1-pack'" 2>/dev/null) || rc=$?
  [ "$rc" -ne 255 ] || return 1
  case "$out" in [0-9][0-9][0-9]) printf '%s' "$out" ;; *) return 1 ;; esac
}

# git_check_gateway : read access, then (only if that worked) write access. Nothing is pushed.
git_check_gateway() {
  [ -n "${GIT_UPSTREAM_URL:-}" ] || return 0
  local svc code msg
  for svc in upload receive; do
    if ! code=$(git_probe_status "$svc"); then
      info "Git route not checked: couldn't reach Hermes over SSH. './hermes-vm.sh verify' checks it later."
      return 0
    fi
    if msg=$(git_verdict "$code" "$svc"); then ok "Git route: $msg"; else warn "Git route: $msg"; return 1; fi
  done
}
