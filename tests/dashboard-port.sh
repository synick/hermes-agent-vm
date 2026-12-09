#!/usr/bin/env bash
# Local test of _dash_port_owner (lib/dashboard.sh): free / ours / stuck / other, using throwaway listeners on spare
# loopback ports. No VM, no SSH: a "tunnel" is a python listener whose process title looks like our ssh -N -L.
# Needs perl, python3, curl and lsof. Run:  tests/dashboard-port.sh   (takes ~10 s: the hung-tunnel case waits for curl's timeout)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=lib/dashboard.sh
. "$REPO/lib/dashboard.sh"
SSH_KEY=/fake/hermes_key   # what the look-alike tunnels carry; the code compares against $SSH_KEY

W=$(mktemp -d); PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done; rm -rf "$W"; }
trap cleanup EXIT
free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
# Look-alike "tunnels" are perl listeners that set their own process title (a python launcher would discard it on macOS).
# They run with an EMPTY environment (env -i): on macOS a perl process title can expose the memory after it in 'ps',
# which would otherwise be this shell's environment variables (API keys included). Padding the title does not prevent it.
cat > "$W/answer.pl" <<'PLEOF'
use IO::Socket::INET;
$0 = $ARGV[0]; my $port = $ARGV[1];
my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => $port, ReuseAddr => 1) or die "listen: $!";
while (my $c = $s->accept) {
  my $line; while (defined($line = <$c>)) { last if $line =~ /^\r?\n$/ }
  print $c "HTTP/1.1 302 Found\r\nLocation: /login\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"; close $c;
}
PLEOF
cat > "$W/silent.pl" <<'PLEOF'
use IO::Socket::INET;
$0 = $ARGV[0]; my $port = $ARGV[1];
my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => $port, ReuseAddr => 1) or die "listen: $!";
my @held; while (my $c = $s->accept) { push @held, $c }   # accepts, never answers
PLEOF
PAD=$(printf '%*s' 1500 '')
wait_listen() { local i=0; while [ "$i" -lt 30 ]; do nc -z 127.0.0.1 "$1" 2>/dev/null && return 0; i=$((i + 1)); sleep 0.2; done; echo "listener didn't start on $1"; }
# fake SCRIPT PORT TITLE : run a listener whose process title is TITLE (plain "perl" when TITLE is empty)
fake() { local script=$1 port=$2 title=${3:-perl-listener}
  env -i PATH="$PATH" perl "$W/$script" "$title$PAD" "$port" & PIDS+=($!); wait_listen "$port"; }

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); else printf 'FAIL  %s (got: %s, wanted: %s)\n' "$1" "$2" "$3"; fail=$((fail + 1)); fi; }
owner() { _dash_port_owner "$1"; printf '%s' "$DASH_OWNER"; }

P=$(free_port); check "nothing listening: free" "$(owner "$P")" free

P=$(free_port); fake answer.pl "$P"
check "an unrelated program on the port: other" "$(owner "$P")" other

P=$(free_port); fake answer.pl "$P" "ssh -o IdentitiesOnly=yes -i $SSH_KEY -N -L 127.0.0.1:$P:127.0.0.1:$DASH_VM_PORT -o ExitOnForwardFailure=yes"
check "our tunnel, Webapp answers: ours" "$(owner "$P")" ours
_dash_port_owner "$P"; check "...and its pid is recorded" "$([ -n "${DASH_OWNER_PID:-}" ] && echo yes || echo no)" yes

P=$(free_port); fake silent.pl "$P" "ssh -o IdentitiesOnly=yes -i $SSH_KEY -N -L 127.0.0.1:$P:127.0.0.1:$DASH_VM_PORT -o ExitOnForwardFailure=yes"
check "our tunnel, but it never answers: stuck" "$(owner "$P")" stuck

P=$(free_port); fake answer.pl "$P" "ssh -o IdentitiesOnly=yes -i /some/other/key -N -L 127.0.0.1:$P:127.0.0.1:$DASH_VM_PORT"
check "an ssh tunnel with a different key: other" "$(owner "$P")" other

P=$(free_port); fake answer.pl "$P" "ssh -o IdentitiesOnly=yes -i $SSH_KEY -N -L 127.0.0.1:$P:127.0.0.1:9119"
check "our key but forwarding to the old dashboard port 9119: other" "$(owner "$P")" other

P=$(free_port); fake answer.pl "$P" "ssh -i $SSH_KEY -N -L 127.0.0.1:$((P + 1)):127.0.0.1:$DASH_VM_PORT"
check "our key, a different local port in -L: other" "$(owner "$P")" other

echo; printf '%d passed, %d failed\n' "$pass" "$fail"; [ "$fail" -eq 0 ]
