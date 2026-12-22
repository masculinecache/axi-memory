#!/usr/bin/env bash
# Scenario 9: HTTPS sync actually invokes the configured gh credential helper.
#
# Builds a disposable authenticated HTTP git server (git http-backend CGI behind
# Basic auth) on 127.0.0.1, a bare repo, and a fake `gh` that both speaks the
# git credential helper protocol AND logs every `get` invocation. Then drives
# `mem init --mode github` (http remote base) -> `mem add` -> `mem sync` and
# asserts git asked the helper for credentials and the memory landed remotely.
set -uo pipefail

REPO_ROOT="/home/ubuntu/.no-mistakes/worktrees/4f10f9d56b7f/01MAFS0X016H684WDFG4DZ08W7"
MEM_BIN="$REPO_ROOT/mem"
EVID="/home/ubuntu/.no-mistakes/evidence/01MAFS0X016H684WDFG4DZ08W7"

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  [FAIL] %s :: %s\n' "$1" "$2"; }
contains() { [[ "$1" == *"$2"* ]]; }

ROOT="$(mktemp -d /tmp/mem-https.XXXXXX)"
SANDBOX="$ROOT/sandbox"
GH_BIN_DIR="$ROOT/ghbin"
COLL="$ROOT/coll"
HELPER_LOG="$ROOT/helper-invocations.log"

# fake gh: auth status ok; auth git-credential speaks the protocol + logs calls
mkdir -p "$GH_BIN_DIR"
cat > "$GH_BIN_DIR/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "auth status") exit 0 ;;
  "auth git-credential")
    op="\$3"
    case "\$op" in
      get)
        echo "GET invoked at \$(date +%s.%N)" >> "$HELPER_LOG"
        proto=""; h=""
        while IFS= read -r line; do
          case "\$line" in
            protocol=*) proto="\${line#protocol=}" ;;
            host=*) h="\${line#host=}" ;;
          esac
        done
        echo "protocol=\$proto"
        echo "host=\$h"
        echo "username=x-access-token"
        echo "password=fake-stub-token"
        ;;
      erase|store) exit 0 ;;
      *) exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$GH_BIN_DIR/gh"

# bare repo, exported for http-backend
mkdir -p "$COLL/acme"
git init --bare -q "$COLL/acme/notes.git"
touch "$COLL/acme/notes.git/git-daemon-export-ok"

# start the authenticated HTTP git server
export GIT_PROJECT_ROOT="$COLL"
PORT_LINE="$(( RANDOM % 1000 + 9000 ))"
python3 "$EVID/http_git_server.py" >"$ROOT/port.log" 2>"$ROOT/srv.err" &
SRV_PID=$!
# wait for the server to print its actual port
for _ in $(seq 1 50); do
  if [ -s "$ROOT/port.log" ]; then break; fi
  sleep 0.1
done
PORT="$(cat "$ROOT/port.log" | head -1)"
printf '### SCENARIO 9: HTTPS sync invokes the configured gh credential helper (authed http-backend on 127.0.0.1:%s)\n' "$PORT"

cleanup() {
  kill "$SRV_PID" >/dev/null 2>&1 || true
  wait "$SRV_PID" >/dev/null 2>&1 || true
  rm -rf "$ROOT"
}
trap cleanup EXIT

# run_mem with http remote base so the wired remote is an http:// URL git auths against
run_mem() {
  OUT="$( cd "$REPO_ROOT" && PATH="$GH_BIN_DIR:$PATH" \
    GIT_TERMINAL_PROMPT=0 \
    MEM_DIR="$MEM_DIR" MEM_GH_CONFIG_DIR="$SANDBOX/ghcfg" \
    MEM_TEST_GITHUB_REMOTE_BASE="http://127.0.0.1:$PORT" \
    MEM_REMOTE="${MEM_REMOTE:-origin}" \
    "$MEM_BIN" "$@" 2>"$ROOT/err.log" )"
  RC=$?
  ERR="$(cat "$ROOT/err.log" 2>/dev/null || true)"
}

MEM_DIR="$SANDBOX/memories"
mkdir -p "$SANDBOX"

run_mem init --mode github --repo acme/notes
[ "$RC" -eq 0 ] && pass "init github (http remote) exit 0" || fail "init github (http)" "rc=$RC err=$ERR"
url="$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo NONE)"
contains "$url" "http://127.0.0.1:$PORT" && pass "remote URL is http: $url" || fail "http remote URL" "got '$url'"
helper="$(git -C "$MEM_DIR" config credential.helper 2>/dev/null || echo NONE)"
contains "$helper" "gh auth git-credential" && pass "credential helper wired: $helper" || fail "helper wired" "'$helper'"

run_mem add --type decision --title "HTTPS credential helper round-trip" --body "git must ask gh for creds" --tags "live,https" --priority 90 >/dev/null 2>&1
[ "$RC" -eq 0 ] && pass "mem add exit 0" || fail "mem add" "rc=$RC err=$ERR"

# clear helper log right before sync so we only count sync-time invocations
: > "$HELPER_LOG"
run_mem sync
printf '  sync output:\n%s\n' "$OUT" | sed 's/^/    /'
[ "$RC" -eq 0 ] && pass "mem sync (https) exit 0" || fail "mem sync https exit 0" "rc=$RC err=$ERR out=$OUT"
contains "$OUT" "push: ok" && pass "https sync reports push: ok" || fail "https push: ok" "out=$OUT"

helper_calls="$(grep -c 'GET invoked' "$HELPER_LOG" 2>/dev/null || echo 0)"
printf '  credential helper get-invocations during sync: %s\n' "$helper_calls"
[ "$helper_calls" -ge 1 ] && pass "git invoked gh auth git-credential during HTTPS sync ($helper_calls call(s))" \
  || fail "credential helper invoked during sync" "log empty; err=$ERR"

# PROVE the memory landed in the remote over HTTPS
remote_files="$(git -C "$COLL/acme/notes.git" ls-tree -r --name-only HEAD 2>/dev/null)"
remote_md_count="$(printf '%s\n' "$remote_files" | grep -c 'objects/.*\.md' || true)"
printf '  remote tree files (fetched over HTTPS):\n'
printf '%s\n' "$remote_files" | sed 's/^/    /'
[ "$remote_md_count" -ge 1 ] && pass "memory present in remote bare repo over HTTPS ($remote_md_count file(s))" \
  || fail "memory in remote over HTTPS" "md count=$remote_md_count"

printf '\n========================\n'
printf 'SCENARIO 9 TOTALS: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
printf '========================\n'
exit $(( FAIL > 0 ? 1 : 0 ))
