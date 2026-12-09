#!/usr/bin/env bash
# Pure test of lib/mcp-check.sh's status table. No network, no Caddy: safe anywhere, including CI.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/mcp-check.sh
. "$REPO/lib/mcp-check.sh"
fails=0
t() { # t STATUS WHERE EXPECT_RC TEXT_FRAGMENT
  local out rc=0
  out=$(mcp_verdict "$1" "$2") || rc=$?
  if [ "$rc" = "$3" ] && [[ $out == *"$4"* ]]; then printf 'PASS  %-4s (%s) -> rc=%s\n' "$1" "$2" "$rc"
  else printf 'FAIL  %-4s (%s): rc=%s (wanted %s), text: %s\n' "$1" "$2" "$rc" "$3" "$out"; fails=$((fails + 1)); fi
}
t 401 mac 1 "rejected the credential"
t 429 mac 1 "wait 60 s"
t 429 mac 1 "parked"
t 403 mac 1 "route isn't set up"
t 502 mac 1 "Little Snitch"
t 502 mac 1 "brew upgrade caddy"
t 000 mac 1 "nothing answered on the gateway"
t ''  mac 1 "nothing answered on the gateway"
t 000 vm  1 "can't reach the upstream"
for ok in 200 202 400 404 405 406 415 500; do t "$ok" mac 0 "reachable"; done
echo; if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
