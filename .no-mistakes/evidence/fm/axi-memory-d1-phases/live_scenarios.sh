#!/usr/bin/env bash
# Live scenario driver for the github-mode Phase 1 change.
# Drives the REAL ./mem binary against disposable local file:// git remotes
# and a throwaway gh stub. Nothing touches the operator's real data or creds.
set -uo pipefail

REPO_ROOT="/home/ubuntu/.no-mistakes/worktrees/4f10f9d56b7f/01MAFS0X016H684WDFG4DZ08W7"
MEM_BIN="$REPO_ROOT/mem"

PASS=0; FAIL=0
scenario() { printf '\n### SCENARIO %d: %s\n' "$1" "$2"; }
pass() { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  [FAIL] %s :: %s\n' "$1" "$2"; }
# contains <haystack> <needle>  -> returns 0 if needle in haystack
contains() { [[ "$1" == *"$2"* ]]; }

# ---- shared disposable fixtures ------------------------------------------------
ROOT="$(mktemp -d /tmp/mem-live.XXXXXX)"
SANDBOX="$ROOT/sandbox"
GH_BIN_DIR="$ROOT/ghbin"
COLL="$ROOT/coll"

make_gh_stub() {
  # $1 = exit code for `gh auth status`
  local rc="$1"
  mkdir -p "$GH_BIN_DIR"
  cat > "$GH_BIN_DIR/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "auth status") exit $rc ;;
  "auth git-credential")
    op="\$3"
    case "\$op" in
      get)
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
}

new_sandbox() { rm -rf "$SANDBOX"; mkdir -p "$SANDBOX"; }

run_mem() {
  OUT="$( cd "$REPO_ROOT" && PATH="$GH_BIN_DIR:$PATH" \
    MEM_DIR="$MEM_DIR" MEM_GH_CONFIG_DIR="$SANDBOX/ghcfg" \
    MEM_TEST_GITHUB_REMOTE_BASE="file://$COLL" \
    MEM_REMOTE="${MEM_REMOTE:-origin}" \
    "$MEM_BIN" "$@" 2>"$ROOT/err.log" )"
  RC=$?
  ERR="$(cat "$ROOT/err.log" 2>/dev/null || true)"
}

# ============================================================================
scenario 1 "github init -> mem add -> mem sync pushes memory into the remote (core intent)"
new_sandbox
MEM_DIR="$SANDBOX/memories"
mkdir -p "$COLL/acme"
git init --bare -q "$COLL/acme/notes.git"
make_gh_stub 0
run_mem init --mode github --repo acme/notes
[ "$RC" -eq 0 ] && pass "init github exit 0" || fail "init github exit 0" "rc=$RC err=$ERR"
url="$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo NONE)"
[ "$url" = "file://$COLL/acme/notes.git" ] && pass "remote URL = $url" || fail "remote URL" "got '$url'"
helper="$(git -C "$MEM_DIR" config credential.helper 2>/dev/null || echo NONE)"
contains "$helper" 'GH_CONFIG_DIR="' && contains "$helper" '/ghcfg' && contains "$helper" 'gh auth git-credential' \
  && pass "credential helper pinned to validated config dir" || fail "credential helper pinned" "got '$helper'"
run_mem add --type decision --title "GitHub remote round-trip" --body "sync must push this" --tags "live,github" --priority 70 >/dev/null 2>&1
[ "$RC" -eq 0 ] && pass "mem add exit 0" || fail "mem add" "rc=$RC err=$ERR"
run_mem sync
printf '  sync output:\n%s\n' "$OUT" | sed 's/^/    /'
[ "$RC" -eq 0 ] && pass "mem sync exit 0" || fail "mem sync exit 0" "rc=$RC err=$ERR"
contains "$OUT" "push: ok" && pass "sync reports push: ok" || fail "sync push: ok" "output: $OUT"
remote_files="$(git -C "$COLL/acme/notes.git" ls-tree -r --name-only HEAD 2>/dev/null)"
remote_md_count="$(printf '%s\n' "$remote_files" | grep -c 'objects/.*\.md' || true)"
printf '  remote tree files:\n'
printf '%s\n' "$remote_files" | sed 's/^/    /'
[ "$remote_md_count" -ge 1 ] && pass "memory markdown present in remote bare repo ($remote_md_count file(s))" \
  || fail "memory in remote" "md count=$remote_md_count"

# ============================================================================
scenario 2 "re-init with a different repo updates the remote URL (idempotent wiring)"
run_mem init --mode github --repo acme/other
[ "$RC" -eq 0 ] && pass "re-init exit 0" || fail "re-init" "rc=$RC err=$ERR"
url="$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo NONE)"
[ "$url" = "file://$COLL/acme/other.git" ] && pass "URL updated to $url" || fail "URL update" "got '$url'"
contains "$OUT" "updated origin remote" && pass "re-init reports updated origin remote" || fail "re-init update message" "out=$OUT"

# ============================================================================
scenario 3 "fresh store: github init on an uninitialized MEM_DIR wires remote + helper"
MEM_DIR="$SANDBOX/fresh-memories"; rm -rf "$MEM_DIR"
run_mem init --mode github --repo acme/notes
[ "$RC" -eq 0 ] && pass "fresh github init exit 0" || fail "fresh github init" "rc=$RC err=$ERR"
url="$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo NONE)"
[ "$url" = "file://$COLL/acme/notes.git" ] && pass "fresh remote URL = $url" || fail "fresh remote URL" "got '$url'"
[ -d "$MEM_DIR/.git" ] && pass "fresh store has .git" || fail "fresh .git" "missing"
helper="$(git -C "$MEM_DIR" config credential.helper 2>/dev/null || echo NONE)"
contains "$helper" "GH_CONFIG_DIR=" && contains "$helper" "gh auth git-credential" \
  && pass "fresh helper persisted" || fail "fresh helper" "'$helper'"

# ============================================================================
scenario 4 "ADVERSARIAL: gh auth failure aborts init and writes NO remote/helper"
new_sandbox
MEM_DIR="$SANDBOX/memories"
make_gh_stub 1
run_mem init --mode github --repo acme/notes
[ "$RC" -eq 1 ] && pass "auth-fail exit 1" || fail "auth-fail exit 1" "rc=$RC out=$OUT err=$ERR"
contains "$OUT" "authentication" && pass "auth-fail message mentions authentication" || fail "auth-fail message" "out=$OUT err=$ERR"
if git -C "$MEM_DIR" remote get-url origin >/dev/null 2>&1; then fail "no remote after auth fail" "remote exists"; else pass "no remote configured after auth failure"; fi
h="$(git -C "$MEM_DIR" config credential.helper 2>/dev/null || true)"
[ -z "$h" ] && pass "no credential.helper written after auth failure" || fail "no helper after auth fail" "got '$h'"

# ============================================================================
scenario 5 "ADVERSARIAL: malformed / missing repo and flag incompatibilities all rejected (exit 2)"
new_sandbox
MEM_DIR="$SANDBOX/memories"
make_gh_stub 0
run_mem init --mode github
[ "$RC" -eq 2 ] && pass "missing --repo exit 2" || fail "missing repo exit 2" "rc=$RC out=$OUT"
contains "$OUT" "requires --repo" && pass "missing --repo hint" || fail "missing --repo hint" "out=$OUT err=$ERR"
run_mem init --mode github --repo 'bad/repo/name'
[ "$RC" -eq 2 ] && pass "malformed repo exit 2" || fail "malformed repo exit 2" "rc=$RC out=$OUT"
contains "$OUT" "invalid --repo" && pass "malformed repo error" || fail "malformed repo error" "out=$OUT err=$ERR"
run_mem init --mode github --repo acme/notes --collector user@host:/repo.git
[ "$RC" -eq 2 ] && pass "--collector incompatible with github exit 2" || fail "collector incompat exit 2" "rc=$RC out=$OUT"
contains "$OUT" "cannot be used" && pass "collector incompat message" || fail "collector incompat message" "out=$OUT err=$ERR"
run_mem init --mode standalone --repo acme/notes
[ "$RC" -eq 2 ] && pass "--repo without github mode exit 2" || fail "--repo without github exit 2" "rc=$RC out=$OUT"
contains "$OUT" "only be used with --mode github" && pass "--repo-without-github message" || fail "--repo-without-github message" "out=$OUT err=$ERR"
run_mem init --mode edge --collector u@h:/r.git --repo acme/notes 2>/dev/null
[ "$RC" -eq 2 ] && pass "--repo with edge mode exit 2" || fail "--repo with edge exit 2" "rc=$RC"
run_mem init --mode d1 --repo acme/notes
[ "$RC" -eq 2 ] && pass "unknown --mode d1 exit 2" || fail "unknown mode exit 2" "rc=$RC out=$OUT"

# ============================================================================
scenario 6 "UX: no-arg mem init structured prompt is internally consistent (mode[3], help[3], lists github)"
new_sandbox
MEM_DIR="$SANDBOX/memories"
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" "$MEM_BIN" init 2>"$ROOT/err.log" )"
RC=$?
[ "$RC" -eq 2 ] && pass "no-arg init exit 2" || fail "no-arg init exit 2" "rc=$RC"
mode_count="$(printf '%s\n' "$OUT" | sed -n 's/^mode\[\([0-9]\+\)].*/\1/p')"
help_count="$(printf '%s\n' "$OUT" | sed -n 's/^help\[\([0-9]\+\)].*/\1/p')"
mode_lines="$(printf '%s\n' "$OUT" | grep -c '^  standalone,\|^  edge,\|^  github,')"
help_lines="$(printf '%s\n' "$OUT" | grep -c '^  mem init --mode')"
printf '  mode[%s] vs %s mode rows; help[%s] vs %s help rows\n' "$mode_count" "$mode_lines" "$help_count" "$help_lines"
[ "$mode_count" = "$mode_lines" ] && pass "mode[N] count matches listed rows ($mode_count)" || fail "mode count" "header=$mode_count rows=$mode_lines"
[ "$help_count" = "$help_lines" ] && pass "help[N] count matches listed rows ($help_count)" || fail "help count" "header=$help_count rows=$help_lines"
contains "$OUT" "github" && pass "no-arg prompt lists github mode" || fail "no-arg prompt lists github" "missing github"
printf '  --- no-arg init output ---\n%s\n' "$OUT" | sed 's/^/    /'

# ============================================================================
scenario 7 "Help: mem init --help and mem --help list github mode consistently"
OUT="$( cd "$REPO_ROOT" && "$MEM_BIN" init --help 2>&1 )"
contains "$OUT" "github" && pass "mem init --help lists github" || fail "init --help github" "missing"
contains "$OUT" "--repo" && pass "mem init --help mentions --repo" || fail "init --help --repo" "missing"
contains "$OUT" "three modes" && pass "mem init --help says three modes" || fail "init --help three modes" "missing"
OUT="$( cd "$REPO_ROOT" && "$MEM_BIN" --help 2>&1 )"
contains "$OUT" "github" && pass "mem --help top-level lists github" || fail "top --help github" "missing"
printf '  --- top-level init summary line ---\n'
printf '%s\n' "$OUT" | grep 'init ' | sed 's/^/    /' | head -3

# ============================================================================
scenario 8 "Regression: standalone and edge modes still work (no remote for standalone, SSH wiring for edge)"
new_sandbox
MEM_DIR="$SANDBOX/memories"
run_mem init --mode standalone
[ "$RC" -eq 0 ] && pass "standalone init exit 0" || fail "standalone init" "rc=$RC err=$ERR"
if git -C "$MEM_DIR" remote get-url origin >/dev/null 2>&1; then fail "standalone no remote" "origin exists"; else pass "standalone has no remote"; fi
run_mem sync
contains "$OUT" "skipped: no remote" && pass "standalone sync skips (no remote)" || fail "standalone sync skip" "out=$OUT"
THOME="$ROOT/edge-home"; mkdir -p "$THOME"
OUT="$( cd "$REPO_ROOT" && PATH="$GH_BIN_DIR:$PATH" MEM_DIR="$MEM_DIR" HOME="$THOME" \
  MEM_SSH_KEY_PATH="$THOME/key" "$MEM_BIN" init --mode edge --collector u@h:/r.git 2>"$ROOT/err.log" )"
RC=$?
[ "$RC" -eq 0 ] && pass "edge init exit 0" || fail "edge init" "rc=$RC err=$ERR"
url="$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo NONE)"
contains "$url" "mem-h:" && pass "edge remote = $url" || fail "edge remote" "got '$url'"

printf '\n========================\n'
printf 'SCENARIO TOTALS: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
printf '========================\n'
exit $(( FAIL > 0 ? 1 : 0 ))
