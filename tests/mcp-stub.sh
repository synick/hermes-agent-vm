#!/usr/bin/env bash
# Local test of the MCP upstream route against a STUB upstream (never the real one, never a real credential).
# It renders the real gateway block with _mcp_upstream_block, runs a throwaway Caddy on spare loopback ports, and checks:
#   - the credential the gateway adds replaces anything the client sent, and the /<prefix> is stripped
#   - a missing, empty or half-empty credential means the route is not rendered, and nothing reaches the upstream
#   - each check sends exactly ONE request upstream, and the verdict matches the status
# Needs caddy, python3 and curl. Run:  tests/mcp-stub.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v caddy >/dev/null || { echo "SKIP: caddy not installed"; exit 0; }
# shellcheck source=lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=lib/mcp-check.sh
. "$REPO/lib/mcp-check.sh"
# shellcheck source=lib/host.sh
. "$REPO/lib/host.sh"

W=$(mktemp -d); STUB_PID=""; CADDY_PID=""
cleanup() { [ -z "$CADDY_PID" ] || kill "$CADDY_PID" 2>/dev/null; [ -z "$STUB_PID" ] || kill "$STUB_PID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT
free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
STUB_PORT=$(free_port); GW_PORT=$(free_port)

cat > "$W/stub.py" <<'PYEOF'
import http.server, sys
status_file, log_file, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
class H(http.server.BaseHTTPRequestHandler):
    def _h(self):
        with open(log_file, "a") as f:
            f.write("%s %s auth=%s\n" % (self.command, self.path, self.headers.get("Authorization", "-")))
        code = int(open(status_file).read().strip())
        self.send_response(code); self.send_header("Content-Length", "0"); self.end_headers()
    do_GET = do_POST = do_DELETE = _h
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PYEOF
echo 400 > "$W/status"; : > "$W/log"
python3 -I "$W/stub.py" "$W/status" "$W/log" "$STUB_PORT" & STUB_PID=$!

# Settings the real functions read.
CONFIG_DIR=$W; UPLINK_GW=127.0.0.1; LLM_PORT=$GW_PORT
MCP_UPSTREAM_URL="http://127.0.0.1:$STUB_PORT"; MCP_UPSTREAM_PREFIX=board; MCP_UPSTREAM_AUTH=basic
FAKE_CRED="testuser:testpass"
keychain_get() { [ "$FAKE_CRED" != "<missing>" ] || return 1; printf '%s' "$FAKE_CRED"; }

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); else printf 'FAIL  %s (got: %s, wanted: %s)\n' "$1" "$2" "$3"; fail=$((fail + 1)); fi; }
nreq() { wc -l < "$W/log" | tr -d ' '; }
start_gateway() { # renders the block for the current FAKE_CRED/AUTH and (re)starts Caddy on it
  [ -z "$CADDY_PID" ] || { kill "$CADDY_PID" 2>/dev/null; wait "$CADDY_PID" 2>/dev/null; CADDY_PID=""; }
  local block; block=$(_mcp_upstream_block 2>"$W/warn") || true
  BLOCK=$block
  printf '{\n\tadmin off\n\tauto_https off\n}\nhttp://127.0.0.1:%s {\n%s\n\thandle {\n\t\trespond "refused" 403\n\t}\n}\n' "$GW_PORT" "$block" > "$W/Caddyfile"
  caddy validate --config "$W/Caddyfile" --adapter caddyfile >/dev/null 2>&1 || { echo "FAIL  rendered Caddyfile doesn't validate"; fail=$((fail + 1)); }
  caddy run --config "$W/Caddyfile" --adapter caddyfile >"$W/caddy.log" 2>&1 & CADDY_PID=$!
  local i=0; while [ "$i" -lt 30 ]; do nc -z 127.0.0.1 "$GW_PORT" 2>/dev/null && return 0; i=$((i + 1)); sleep 0.2; done
  echo "FAIL  caddy didn't start"; fail=$((fail + 1))
}
code_of() { curl -s -o /dev/null -w '%{http_code}' -m 5 "$@"; }
# The real probe runs inside Hermes over SSH; here it is one curl straight to the throwaway gateway.
mcp_probe_status() { code_of "http://127.0.0.1:$GW_PORT/$MCP_UPSTREAM_PREFIX/mcp"; }

echo "== route rendered with a valid credential"
start_gateway
check "block is rendered" "$([ -n "$BLOCK" ] && echo yes || echo no)" yes
: > "$W/log"; echo 400 > "$W/status"
check "bare GET is allowed through (stub says 400)" "$(code_of "http://127.0.0.1:$GW_PORT/board/mcp")" 400
check "upstream saw the path with the prefix stripped" "$(awk '{print $2}' "$W/log")" /mcp
check "upstream saw the gateway's credential" "$(cut -d' ' -f3- "$W/log")" "auth=Basic $(printf 'testuser:testpass' | base64)"
: > "$W/log"
code_of -H 'Authorization: Bearer client-supplied' "http://127.0.0.1:$GW_PORT/board/mcp" >/dev/null
check "a client-supplied Authorization is replaced" "$(cut -d' ' -f3- "$W/log")" "auth=Basic $(printf 'testuser:testpass' | base64)"
: > "$W/log"
check "other paths under the prefix stay 403" "$(code_of "http://127.0.0.1:$GW_PORT/board/admin")" 403
check "...and never reach the upstream" "$(nreq)" 0

echo "== one request per check, verdict per status"
for s in 401 429 403 502 400 405; do
  echo "$s" > "$W/status"; : > "$W/log"
  out=$(mcp_check_gateway 2>&1); rc=$?
  want_rc=1; case "$s" in 400|405) want_rc=0 ;; esac
  check "status $s: verdict rc" "$rc" "$want_rc"
  check "status $s: exactly one upstream request" "$(nreq)" 1
done
echo 401 > "$W/status"; : > "$W/log"
out=$(mcp_check_gateway 2>&1) || true
check "the check output never contains the credential" "$(printf '%s' "$out" | grep -c -e testpass -e "$(printf 'testuser:testpass' | base64)")" 0

echo "== unusable credentials: route not rendered, nothing reaches the upstream"
for cred in "<missing>" "" ":" "user:" ":pass" "nocolon"; do
  FAKE_CRED=$cred; start_gateway; echo 200 > "$W/status"; : > "$W/log"
  check "basic credential '$cred': no @mcp_upstream block" "$(printf '%s' "$BLOCK" | grep -c '@mcp_upstream')" 0
  check "basic credential '$cred': a warning was printed" "$(grep -c 'NOT set up' "$W/warn")" 1
  check "basic credential '$cred': the path answers 403" "$(code_of "http://127.0.0.1:$GW_PORT/board/mcp")" 403
  check "basic credential '$cred': upstream saw nothing" "$(nreq)" 0
done
MCP_UPSTREAM_AUTH=bearer
for cred in "<missing>" "" 'bad token!'; do
  FAKE_CRED=$cred; start_gateway
  check "bearer credential '$cred': no @mcp_upstream block" "$(printf '%s' "$BLOCK" | grep -c '@mcp_upstream')" 0
done
FAKE_CRED="abc123.def-456"; start_gateway; echo 400 > "$W/status"; : > "$W/log"
code_of "http://127.0.0.1:$GW_PORT/board/mcp" >/dev/null
check "a valid bearer token is sent as Bearer" "$(cut -d' ' -f3- "$W/log")" "auth=Bearer abc123.def-456"

echo "== upstream down -> 502 verdict"
MCP_UPSTREAM_AUTH=basic; FAKE_CRED="testuser:testpass"; start_gateway
kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; STUB_PID=""; sleep 0.5
out=$(mcp_check_gateway 2>&1); rc=$?
check "upstream down: verdict fails" "$rc" 1
check "upstream down: mentions Little Snitch" "$(printf '%s' "$out" | grep -c 'Little Snitch')" 1

echo; printf '%d passed, %d failed\n' "$pass" "$fail"; [ "$fail" -eq 0 ]
