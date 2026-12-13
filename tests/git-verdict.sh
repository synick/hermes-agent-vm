#!/usr/bin/env bash
# Pure test of git_verdict's status table. No network: safe anywhere, including CI.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/git-upstream.sh
. "$REPO/lib/git-upstream.sh"
fails=0
t() { # t STATUS SERVICE EXPECT_RC TEXT_FRAGMENT
  local out rc=0
  out=$(git_verdict "$1" "$2") || rc=$?
  if [ "$rc" = "$3" ] && [[ $out == *"$4"* ]]; then printf 'PASS  %-4s (%s) -> rc=%s\n' "$1" "$2" "$rc"
  else printf 'FAIL  %-4s (%s): rc=%s (wanted %s), text: %s\n' "$1" "$2" "$rc" "$3" "$out"; fails=$((fails + 1)); fi
}
t 200 upload 0 "read access"
t 200 receive 0 "write access"
t 401 upload 1 "rejected the credential"
t 429 upload 1 "wait 60 s"
t 403 receive 1 "no write access"
t 404 upload 1 "not found"
t 502 upload 1 "can't reach"
t 000 upload 1 "didn't answer"
t 500 upload 1 "unexpected HTTP 500"
echo; if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
