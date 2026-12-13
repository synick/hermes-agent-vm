#!/usr/bin/env bash
# Local test of the Git route with real 'git clone' and 'git push' against a throwaway Git server (git http-backend).
# It renders the real gateway block with _git_upstream_block and runs Caddy on spare loopback ports. Never touches a
# real server or credential. Needs caddy, git, python3 and curl. Run:  tests/git-stub.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v caddy >/dev/null || { echo "SKIP: caddy not installed"; exit 0; }
# shellcheck source=lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=lib/git-upstream.sh
. "$REPO/lib/git-upstream.sh"

W=$(mktemp -d); STUB_PID=""; CADDY_PID=""
cleanup() { [ -z "$CADDY_PID" ] || kill "$CADDY_PID" 2>/dev/null; [ -z "$STUB_PID" ] || kill "$STUB_PID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT
free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
STUB_PORT=$(free_port); GW_PORT=$(free_port)

# The client side must not see this Mac's Git settings or credential helpers.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test

mkdir -p "$W/srv/owner"
for r in vault other; do
  git init -q --bare -b main "$W/srv/owner/$r.git"
  git -C "$W/srv/owner/$r.git" config http.receivepack true
done

cat > "$W/stub.py" <<'PYEOF'
import http.server, os, subprocess, sys
root, log_file, port, want = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
class H(http.server.BaseHTTPRequestHandler):
    def _body(self):
        if self.headers.get("Transfer-Encoding", "").lower() != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length") or 0))
        out = b""
        while True:
            n = int(self.rfile.readline().split(b";")[0], 16)
            if n == 0:
                self.rfile.readline(); return out
            out += self.rfile.read(n); self.rfile.readline()
    def _h(self):
        with open(log_file, "a") as f:
            f.write("%s %s auth=%s cookie=%s\n" % (self.command, self.path, self.headers.get("Authorization", "-"), self.headers.get("Cookie", "-")))
        body = self._body()
        if self.headers.get("Authorization") != want:
            self.send_response(401); self.send_header("Content-Length", "0"); self.end_headers(); return
        path, _, query = self.path.partition("?")
        env = dict(os.environ, GIT_PROJECT_ROOT=root, GIT_HTTP_EXPORT_ALL="1", REMOTE_USER="t", PATH_INFO=path,
                   QUERY_STRING=query, REQUEST_METHOD=self.command, CONTENT_TYPE=self.headers.get("Content-Type", ""),
                   CONTENT_LENGTH=str(len(body)), HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", ""),
                   GIT_PROTOCOL=self.headers.get("Git-Protocol", ""))
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, _, data = out.partition(b"\r\n\r\n")
        status, headers = 200, []
        for line in head.decode().split("\r\n"):
            k, _, v = line.partition(": ")
            if k.lower() == "status": status = int(v.split()[0])
            elif k: headers.append((k, v))
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    do_GET = do_POST = _h
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PYEOF
CRED="testuser:testtoken"; WANT="Basic $(printf '%s' "$CRED" | base64)"
: > "$W/log"
python3 -I "$W/stub.py" "$W/srv" "$W/log" "$STUB_PORT" "$WANT" & STUB_PID=$!

UPLINK_GW=127.0.0.1; VM_GW=127.0.0.1; LLM_PORT=$GW_PORT
GIT_UPSTREAM_URL="http://127.0.0.1:$STUB_PORT"; GIT_UPSTREAM_REPO=owner/vault; GIT_UPSTREAM_PREFIX=git
FAKE_CRED=$CRED
keychain_get() { [ "$FAKE_CRED" != "<missing>" ] || return 1; printf '%s' "$FAKE_CRED"; }

pass=0; fail=0
check() { if [ "$2" = "$3" ]; then printf 'PASS  %s\n' "$1"; pass=$((pass + 1)); else printf 'FAIL  %s (got: %s, wanted: %s)\n' "$1" "$2" "$3"; fail=$((fail + 1)); fi; }
nreq() { wc -l < "$W/log" | tr -d ' '; }
start_gateway() {
  [ -z "$CADDY_PID" ] || { kill "$CADDY_PID" 2>/dev/null; wait "$CADDY_PID" 2>/dev/null; CADDY_PID=""; }
  BLOCK=$(_git_upstream_block 2>"$W/warn") || true
  printf '{\n\tadmin off\n\tauto_https off\n}\nhttp://127.0.0.1:%s {\n%s\n\thandle {\n\t\trespond "refused" 403\n\t}\n}\n' "$GW_PORT" "$BLOCK" > "$W/Caddyfile"
  caddy validate --config "$W/Caddyfile" --adapter caddyfile >/dev/null 2>&1 || { echo "FAIL  rendered Caddyfile doesn't validate"; fail=$((fail + 1)); }
  caddy run --config "$W/Caddyfile" --adapter caddyfile >"$W/caddy.log" 2>&1 & CADDY_PID=$!
  local i=0; while [ "$i" -lt 30 ]; do nc -z 127.0.0.1 "$GW_PORT" 2>/dev/null && return 0; i=$((i + 1)); sleep 0.2; done
  echo "FAIL  caddy didn't start"; fail=$((fail + 1))
}
code_of() { curl -s -o /dev/null -w '%{http_code}' -m 5 --path-as-is "$@"; }
G="http://127.0.0.1:$GW_PORT"

echo "== real clone, push and pull through the gateway"
start_gateway
URL=$(git_remote_url)
check "clone (empty repo)" "$(git clone -q "$URL" "$W/a" >/dev/null 2>&1; echo $?)" 0
echo hello > "$W/a/hello.md"; git -C "$W/a" add hello.md; git -C "$W/a" commit -qm hello
check "push" "$(git -C "$W/a" push -q origin HEAD:main >/dev/null 2>&1; echo $?)" 0
head -c 3000000 /dev/urandom > "$W/a/photo.bin"; git -C "$W/a" add photo.bin; git -C "$W/a" commit -qm photo
check "push of a 3 MB file (chunked request)" "$(git -C "$W/a" push -q origin HEAD:main >/dev/null 2>&1; echo $?)" 0
check "a second clone gets both commits" "$(git clone -q "$URL" "$W/b" >/dev/null 2>&1; git -C "$W/b" rev-parse HEAD 2>/dev/null)" "$(git -C "$W/a" rev-parse HEAD)"
check "pull --rebase" "$(git -C "$W/b" pull -q --rebase >/dev/null 2>&1; echo $?)" 0

echo "== the credential"
check "every request carried the gateway's credential" "$(grep -vc "auth=$WANT " "$W/log")" 0
: > "$W/log"
code_of -H 'Authorization: Basic Y2xpZW50OnN1cHBsaWVk' -H 'Cookie: a=b' "$URL/info/refs?service=git-upload-pack" >/dev/null
check "client Authorization replaced, Cookie dropped" "$(cut -d' ' -f3- "$W/log")" "auth=$WANT cookie=-"
: > "$W/log"
code_of "$URL/info/refs?service=git-upload-pack&token=x" >/dev/null
check "the client's query never reaches the server" "$(awk '{print $2}' "$W/log")" "/owner/vault.git/info/refs?service=git-upload-pack"
: > "$W/log"
code_of -X POST "$URL/git-upload-pack?token=x" >/dev/null
check "...nor on the transfer request" "$(awk '{print $2}' "$W/log")" "/owner/vault.git/git-upload-pack"

echo "== everything else is refused by the gateway"
: > "$W/log"
for p in /git/owner/other.git/info/refs?service=git-upload-pack /git/owner/vault.git /git/owner/vault.git/info/refs \
         /git/owner/vault.git/HEAD /git/owner/vault.git/info/lfs/objects/batch /git/api/v1/version /git/ /owner/vault.git/info/refs?service=git-upload-pack; do
  check "GET $p" "$(code_of "$G$p")" 403
done
check "POST to another repository" "$(code_of -X POST "$G/git/owner/other.git/git-receive-pack")" 403
check "DELETE on the repository" "$(code_of -X DELETE "$G/git/owner/vault.git/git-receive-pack")" 403
check "...and none of those reached the server" "$(nreq)" 0
: > "$W/log"
code_of "$G/git/owner/other.git/../vault.git/info/refs?service=git-upload-pack" >/dev/null
check "dot segments never reach the server as written" "$(grep -c -e other -e '\.\.' "$W/log")" 0

echo "== bad or missing credential"
FAKE_CRED="testuser:wrong"; start_gateway; : > "$W/log"
check "wrong token: 401" "$(code_of "$URL/info/refs?service=git-upload-pack")" 401
check "...after exactly one request" "$(nreq)" 1
for cred in "<missing>" "" "user:" "nocolon"; do
  FAKE_CRED=$cred; start_gateway; : > "$W/log"
  check "credential '$cred': no route" "$(printf '%s' "$BLOCK" | grep -c '@git_')" 0
  check "credential '$cred': 403, server sees nothing" "$(code_of "$URL/info/refs?service=git-upload-pack") $(nreq)" "403 0"
done

echo; printf '%d passed, %d failed\n' "$pass" "$fail"; [ "$fail" -eq 0 ]
