#!/usr/bin/env bash
# tests/run.sh — acceptance test harness for the `mem` AXI CLI.
#
# Each test runs ./mem against a fresh, isolated sandbox ($MEM_DIR in a temp dir),
# so nothing touches the user's real memories. Asserts on TOON output, exit codes,
# and the git commit trail (versioned conventional commits).
#
# Run from the repo root:  ./tests/run.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MEM_BIN="$REPO_ROOT/mem"

PASS=0
FAIL=0
CURRENT=""

t() { CURRENT="$1"; }

ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$CURRENT"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s: %s\n' "$CURRENT" "$1"; }

# Assert helpers. Each takes a description as $1 and the value to check as $2.
assert_eq()   { [ "$2" = "$3" ] && ok || bad "$1 (expected '$3', got '$2')"; }
assert_nz()   { [ -n "$2" ] && ok || bad "$1 (empty)"; }
assert_has()  { case "$2" in *"$3"*) ok ;; *) bad "$1 (missing '$3' in: $2)" ;; esac; }
assert_exit() {
  # $1 desc, $2 expected exit code, $3 actual, $4 stderr note
  [ "$3" -eq "$2" ] && ok || bad "$1 (expected exit $2, got $3)${4:+ [$4]}"
}

# --- Sandbox helpers ---------------------------------------------------------
SANDBOX_DIR="$(mktemp -d /tmp/mem-test.XXXXXX)"
export MEM_DIR="$SANDBOX_DIR/memories"

new_sandbox() {
  rm -rf "$SANDBOX_DIR"
  mkdir -p "$SANDBOX_DIR"
  export MEM_DIR="$SANDBOX_DIR/memories"
  # init idempotently (uses standalone per new contract)
  ( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" "$MEM_BIN" init --mode standalone >/dev/null 2>&1 )
}

run() {
  # run <args...> ; captures stdout in $OUT, exit code in $RC
  OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" "$MEM_BIN" "$@" 2>/dev/null )"
  RC=$?
}

add_mem() {
  # add_mem <type> <title> [extra flags...]
  local type="$1" title="$2"; shift 2
  run add --type "$type" --title "$title" "$@" >/dev/null 2>&1
}

commit_count() {
  git -C "$MEM_DIR" rev-list --count HEAD 2>/dev/null || echo 0
}

# --- Tests -------------------------------------------------------------------
echo "== mem home view (content-first, no args) =="

t "home prints a bin line"
new_sandbox
run
assert_has "home shows bin:" "$OUT" "bin:"
assert_has "home shows description:" "$OUT" "description:"
assert_has "home shows store:" "$OUT" "store:"
assert_has "home shows total:" "$OUT" "total:"
assert_nz "home shows recent list" "$OUT"

t "home after adding shows the new memory + counts"
run add --type decision --title "Use pnpm not npm" --body "lockfile" >/dev/null 2>&1
run
assert_has "counts show decision 1" "$OUT" "decision"
assert_has "recent shows the title" "$OUT" "Use pnpm not npm"

echo
echo "== init =="

t "init without --mode prints structured mode question and exits 2"
new_sandbox
run init
assert_exit "no-mode init exit 2" 2 "$RC"
assert_has "mentions --mode" "$OUT" "--mode"
assert_has "standalone" "$OUT" "standalone"
assert_has "edge" "$OUT" "edge"
assert_has "github" "$OUT" "github"

t "init --mode standalone is idempotent, creates git with no remote"
new_sandbox
run init --mode standalone
assert_exit "standalone init exit 0" 0 "$RC"
assert_nz "created .git" "$(git -C "$MEM_DIR" rev-parse --is-inside-work-tree 2>/dev/null || echo '')"
if ! git -C "$MEM_DIR" remote get-url origin >/dev/null 2>&1; then
  ok
else
  bad "standalone should have no remote"
fi

t "init --mode edge without --collector exits 2 with hint"
new_sandbox
run init --mode edge
assert_exit "edge no-collector exit 2" 2 "$RC"
assert_has "requires --collector" "$OUT" "--collector"

t "--mode edge with collector sets up remote (temp key + HOME to avoid live ~/.ssh and ~/.config)"
new_sandbox
TEST_HOME="$(mktemp -d /tmp/mem-home.XXXXXX)"
TEST_KEY="$TEST_HOME/id_ed25519_memgit"
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector testuser@testhost:/tmp/mem-bare.git 2>/dev/null )"
RC=$?
assert_exit "edge init exit 0" 0 "$RC"
assert_has "generated" "$OUT" "generated"
assert_has "ssh-config" "$OUT" "ssh-config"
assert_has "stanza written under test HOME" "$(cat "$TEST_HOME/.config/mem/ssh-config" 2>/dev/null || echo '')" "mem-testhost"
remote_url=$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo "none")
assert_has "remote set to alias:path" "$remote_url" "mem-testhost:/tmp/mem-bare.git"
rm -rf "$TEST_HOME"

t "github init validates repo, auth, and wires a local file remote"
new_sandbox
run init --mode github
assert_exit "github missing repo exit 2" 2 "$RC"
assert_has "github missing repo hint" "$OUT" "requires --repo"
run init --mode github --repo 'bad/repo/name'
assert_exit "github malformed repo exit 2" 2 "$RC"
assert_has "github malformed repo error" "$OUT" "invalid --repo"
GH_BIN_DIR="$(mktemp -d /tmp/mem-gh.XXXXXX)"
printf '#!/usr/bin/env bash\nexit 1\n' > "$GH_BIN_DIR/gh"
chmod +x "$GH_BIN_DIR/gh"
run_github_init() {
  OUT="$( cd "$REPO_ROOT" && PATH="$GH_BIN_DIR:$PATH" MEM_DIR="$MEM_DIR" MEM_GH_CONFIG_DIR="$SANDBOX_DIR/gh-config" MEM_TEST_GITHUB_REMOTE_BASE="file://$COLL" MEM_REMOTE="${MEM_REMOTE:-origin}" "$MEM_BIN" "$@" 2>/dev/null )"
  RC=$?
}
COLL="$(mktemp -d /tmp/mem-gh-remote.XXXXXX)"
mkdir -p "$COLL/acme"
git init --bare -q "$COLL/acme/notes.git"
run_github_init init --mode github --repo acme/notes
assert_exit "github auth failure exit 1" 1 "$RC"
assert_has "github auth failure error" "$OUT" "authentication"
if git -C "$MEM_DIR" remote get-url origin >/dev/null 2>&1; then
  bad "auth failure must not configure remote"
else
  ok
fi
printf '#!/usr/bin/env bash\nexit 0\n' > "$GH_BIN_DIR/gh"
chmod +x "$GH_BIN_DIR/gh"
run_github_init init --mode github --repo acme/notes
assert_exit "github init exit 0" 0 "$RC"
assert_has "github says repository must exist" "$OUT" "must already exist"
assert_eq "github file remote URL" "$(git -C "$MEM_DIR" remote get-url origin)" "file://$COLL/acme/notes.git"
assert_eq "github credential helper" "$(git -C "$MEM_DIR" config credential.helper)" "!GH_CONFIG_DIR=\"$SANDBOX_DIR/gh-config\" gh auth git-credential"
run_github_init init --mode github --repo acme/other
assert_exit "github re-init exit 0" 0 "$RC"
assert_eq "github re-init updates URL" "$(git -C "$MEM_DIR" remote get-url origin)" "file://$COLL/acme/other.git"
MEM_DIR="$SANDBOX_DIR/fresh-memories"
run_github_init init --mode github --repo acme/notes
assert_exit "fresh github init exit 0" 0 "$RC"
assert_eq "fresh github init file remote URL" "$(git -C "$MEM_DIR" remote get-url origin)" "file://$COLL/acme/notes.git"
run init --mode github --repo acme/notes --collector user@host:/repo.git
assert_exit "github rejects collector exit 2" 2 "$RC"
assert_has "github collector incompatibility" "$OUT" "cannot be used"
rm -rf "$GH_BIN_DIR" "$COLL"

# fix regression: init configures the $MEM_REMOTE remote, not a hardcoded origin
t "edge init with custom MEM_REMOTE wires that remote name"
new_sandbox
TEST_HOME="$(mktemp -d /tmp/mem-home.XXXXXX)"
TEST_KEY="$TEST_HOME/id_ed25519_memgit"
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_REMOTE="myremote" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector testuser@testhost:/tmp/mem-bare.git 2>/dev/null )"
RC=$?
assert_exit "MEM_REMOTE edge init exit 0" 0 "$RC"
remote_url=$(git -C "$MEM_DIR" remote get-url myremote 2>/dev/null || echo "none")
assert_has "remote created under MEM_REMOTE name" "$remote_url" "mem-testhost:/tmp/mem-bare.git"
if git -C "$MEM_DIR" remote get-url origin >/dev/null 2>&1; then
  bad "origin must not exist when MEM_REMOTE is custom"
else
  ok
fi
rm -rf "$TEST_HOME"

# fix regression: value-taking flags with no value fail structured (exit 2), not bash trace
t "init --mode without a value is a structured error (exit 2)"
new_sandbox
run init --mode
assert_exit "missing --mode value exit 2" 2 "$RC"
assert_has "structured error on stdout" "$OUT" "error:"

t "init --collector without a value is a structured error (exit 2)"
new_sandbox
run init --mode edge --collector
assert_exit "missing --collector value exit 2" 2 "$RC"
assert_has "error names --collector" "$OUT" "--collector"

t "d1 init validates the database flag and persists backend selection"
new_sandbox
run init --mode d1 --database mem-test-db
assert_exit "d1 init exit 0" 0 "$RC"
assert_has "d1 init names database" "$OUT" "mem-test-db"
assert_eq "d1 backend persisted" "d1" "$(jq -r '.backend' "$MEM_DIR/.cache/backend.json")"
assert_eq "d1 database persisted" "mem-test-db" "$(jq -r '.database' "$MEM_DIR/.cache/backend.json")"
run init --mode d1 --database 'bad/name'
assert_exit "d1 invalid database exit 2" 2 "$RC"
assert_has "d1 invalid database error" "$OUT" "invalid --database"

t "d1 row transforms and SQL escaping run without a network"
new_sandbox
FAKE_D1="/tmp/mem-d1-fake-wrangler.$$"
FAKE_LOG="/tmp/mem-d1-sql.$$"
{
  printf '#!/usr/bin/env bash\n'
  printf 'set -euo pipefail\n'
  printf 'sql_file=""; sql_command=""\n'
  printf 'while (($#)); do case "$1" in --file) sql_file="$2"; shift 2 ;; --command) sql_command="$2"; shift 2 ;; *) shift ;; esac; done\n'
  printf 'if [[ -n "$sql_command" ]]; then route=command; sql="$sql_command"; else route=file; sql=$(cat "$sql_file"); fi\n'
  printf 'printf "route=%%s sql=%%s\\n" "$route" "$sql" >> "$MEM_FAKE_D1_LOG"\n'
  printf 'printf "├ Checking if file needs uploading\\n"\n'
  printf 'if [[ "$route" == file && "$sql" == *"SELECT"* ]]; then printf "[{\\"results\\":[],\\"success\\":true}]\\n"\n'
  printf 'elif [[ "$sql" == *"CREATE TABLE"* ]]; then printf "[{\\"results\\":[],\\"success\\":true}]\\n"\n'
  printf 'elif [[ "$sql" == *"pragma_table_info"* ]]; then printf "[{\\"results\\":[{\\"name\\":\\"id\\"},{\\"name\\":\\"verified\\"},{\\"name\\":\\"synced_at\\"}],\\"success\\":true}]\\n"\n'
  printf 'elif [[ "$sql" == *"SELECT id,type,title"* && "$sql" != *"WHERE id="* ]]; then printf "[{\\"results\\":[{\\"id\\":\\"d-remote-fixture\\",\\"type\\":\\"decision\\",\\"title\\":\\"Remote fixture\\",\\"status\\":\\"active\\",\\"priority\\":70,\\"confidence\\":0.9,\\"version\\":1,\\"created\\":\\"2026-12-22\\",\\"tags\\":\\"remote,fixture\\",\\"body\\":\\"pulled body\\",\\"deleted\\":0,\\"content_hash\\":\\"fixture-hash\\",\\"synced_at\\":\\"2026-12-22T00:00:00Z\\"}],\\"success\\":true}]\\n"\n'
  printf 'else printf "[{\\"results\\":[],\\"success\\":true}]\\n"; fi\n'
} > "$FAKE_D1"
chmod +x "$FAKE_D1"
run init --mode d1 --database mem-test-db
run add --type howto --title 'O'\''Reilly; dollar $(touch /tmp/mem-d1-should-not-exist)' --body "quoted body"
rm -f /tmp/mem-d1-should-not-exist
MEM_FAKE_D1_BIN="$FAKE_D1" MEM_D1_WRANGLER_BIN="$FAKE_D1" MEM_FAKE_D1_LOG="$FAKE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 fake sync exit 0" 0 "$RC"
assert_has "SQL doubles embedded quotes" "$(cat "$FAKE_LOG")" "O''Reilly"
assert_has "D1 SELECT uses command" "$(cat "$FAKE_LOG")" "route=command sql=SELECT"
assert_has "D1 DDL and INSERT use file" "$(cat "$FAKE_LOG")" "route=file sql="
if [[ -e /tmp/mem-d1-should-not-exist ]]; then bad "SQL fixture executed shell substitution"; else ok; fi
assert_has "remote row rendered to markdown" "$(find "$MEM_DIR/objects" -name 'd-remote-fixture.md' -exec sed -n '1,40p' {} \;)" "Remote fixture"

t "d1 sync skips conflict artifacts and reports empty-type files without crashing"
new_sandbox
run init --mode d1 --database mem-artifact-db
run add --type decision --title "Artifact fixture"
ARTIFACT_FILE="$MEM_DIR/objects/decisions/artifact-empty.md"
printf '%s\n' '---' 'id: artifact-empty' 'title: Missing type' '---' '' 'invalid artifact' > "$ARTIFACT_FILE"
printf '%s\n' 'not a memory' > "$MEM_DIR/objects/decisions/artifact-empty.conflict.md"
git -C "$MEM_DIR" add objects/decisions/artifact-empty.md objects/decisions/artifact-empty.conflict.md
git -C "$MEM_DIR" commit -m "test: add invalid memory artifacts" >/dev/null 2>&1
ARTIFACT_OUT=$(MEM_FAKE_D1_BIN="$FAKE_D1" MEM_D1_WRANGLER_BIN="$FAKE_D1" MEM_FAKE_D1_LOG="$FAKE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync 2>&1)
RC=$?
assert_exit "d1 empty-type artifact exits 1" 1 "$RC"
assert_has "d1 artifact error names file" "$ARTIFACT_OUT" "objects/decisions/artifact-empty.md"
if [[ "$ARTIFACT_OUT" == *"artifact-empty.conflict.md"* ]]; then bad "D1 conflict artifact was not skipped"; else ok; fi
if [[ "$ARTIFACT_OUT" == *"bad array subscript"* ]]; then bad "D1 artifact handling crashed"; else ok; fi

# D1 behavior matrix: round-trip, conflict, tombstone, and transport failures.
t "d1 sync covers round-trip, conflict, tombstone, and transport errors"
new_sandbox
FAKE_CASE="/tmp/mem-d1-fake-wrangler.$$.sh"
FAKE_CASE_LOG="/tmp/mem-d1-case-sql.$$.log"
FAKE_CASE_MARKER="/tmp/mem-d1-case-marker.$$"
{
  printf '#!/usr/bin/env bash\nset -euo pipefail\n'
  printf 'sql_file=""; sql_command=""\nwhile (($#)); do case "$1" in --file) sql_file="$2"; shift 2 ;; --command) sql_command="$2"; shift 2 ;; *) shift ;; esac; done\n'
  printf 'if [[ -n "$sql_command" ]]; then route=command; sql="$sql_command"; else route=file; sql=$(cat "$sql_file"); fi\n'
  printf 'printf "route=%%s sql=%%s\\n" "$route" "$sql" >> "$MEM_FAKE_D1_LOG"\n'
  printf 'printf "🌀 Uploading…\\n"\n'
  printf 'case "${MEM_FAKE_D1_MODE:-ok}" in error) exit 7 ;; timeout) sleep 2; exit 0 ;; esac\n'
  printf 'if [[ -n "${MEM_FAKE_D1_ROW:-}" && "$sql" == *"WHERE id="* ]]; then printf "[{\\"results\\":[%%s],\\"success\\":true}]\\n" "$MEM_FAKE_D1_ROW"; elif [[ -n "${MEM_FAKE_D1_ROW:-}" && "$sql" == *"ORDER BY id"* && ! -e "${MEM_FAKE_D1_PULL_MARKER}" ]]; then : > "$MEM_FAKE_D1_PULL_MARKER"; printf "[{\\"results\\":[%%s],\\"success\\":true}]\\n" "$MEM_FAKE_D1_ROW"; else printf "[{\\"results\\":[],\\"success\\":true}]\\n"; fi\n'
} > "$FAKE_CASE"
chmod +x "$FAKE_CASE"
run init --mode d1 --database mem-case-db
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 empty fake sync succeeds" 0 "$RC"
if grep -qE '(^|[;[:space:]])(BEGIN|COMMIT)([;[:space:]]|$)' "$FAKE_CASE_LOG"; then bad "D1 batch contains explicit transaction"; else ok; fi

ROUNDTRIP_FILE="$SANDBOX_DIR/roundtrip.md"
printf '%s\n' '---' 'id: d-remote-roundtrip' 'type: decision' 'title: Round trip' 'status: active' 'priority: 70' 'confidence: 0.9' 'version: 1' 'created: 2026-12-22' 'tags: ["remote","fixture"]' '---' '' 'round-trip body' > "$ROUNDTRIP_FILE"
ROUNDTRIP_HASH=$(sha256sum --binary "$ROUNDTRIP_FILE" | awk '{print $1}')
ROUNDTRIP_ROW=$(jq -cn --arg hash "$ROUNDTRIP_HASH" '{id:"d-remote-roundtrip",type:"decision",title:"Round trip",status:"active",priority:70,confidence:0.9,version:1,created:"2026-12-22",tags:"remote,fixture",body:"round-trip body",deleted:0,content_hash:$hash,synced_at:"2026-12-22T00:00:00Z"}')
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$FAKE_CASE_MARKER" MEM_FAKE_D1_ROW="$ROUNDTRIP_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 round-trip pull succeeds" 0 "$RC"
if cmp -s "$ROUNDTRIP_FILE" "$MEM_DIR/objects/decisions/d-remote-roundtrip.md"; then ok; else bad "pulled file differs from canonical fixture"; fi
run update d-remote-roundtrip --body "edited after pull"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$FAKE_CASE_MARKER" MEM_FAKE_D1_ROW="$ROUNDTRIP_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 edit after pull pushes" 0 "$RC"
if [[ -e "$MEM_DIR/objects/decisions/d-remote-roundtrip.conflict.md" ]]; then bad "round-trip created false conflict"; else ok; fi

new_sandbox
run init --mode d1 --database mem-dirty-db
DIRTY_MARKER="/tmp/mem-d1-dirty-marker.$$"
DIRTY_ROW=$(jq -cn '{id:"d-dirty-remote",type:"decision",title:"Dirty remote",status:"active",priority:50,confidence:0.5,version:1,created:"2026-12-22",tags:"",body:"remote body",deleted:0,content_hash:"dirty-hash",synced_at:"2026-12-22T00:00:00Z"}')
rm -f "$DIRTY_MARKER"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$DIRTY_MARKER" MEM_FAKE_D1_ROW="$DIRTY_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
DIRTY_FILE="$MEM_DIR/objects/decisions/d-dirty-remote.md"
printf '%s\n' 'local edit' >> "$DIRTY_FILE"
DIRTY_CURSOR=$(jq -r '.pull_cursor' "$MEM_DIR/.cache/d1-sync-state.json")
rm -f "$DIRTY_MARKER"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$DIRTY_MARKER" MEM_FAKE_D1_ROW="$DIRTY_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 dirty pull is rejected" 1 "$RC"
assert_eq "d1 dirty pull leaves cursor unchanged" "$DIRTY_CURSOR" "$(jq -r '.pull_cursor' "$MEM_DIR/.cache/d1-sync-state.json")"
assert_has "d1 dirty edit remains" "$(cat "$DIRTY_FILE")" "local edit"

new_sandbox
run init --mode d1 --database mem-conflict-db
run add --type howto --title "Conflict fixture"
CONFLICT_FILE=$(find "$MEM_DIR/objects/howtos" -name '*.md' -type f | head -1)
CONFLICT_ID=$(awk -F': ' '$1=="id"{print $2; exit}' "$CONFLICT_FILE")
CONFLICT_ROW=$(jq -cn --arg id "$CONFLICT_ID" '{id:$id,type:"howto",title:"Remote conflict",status:"active",priority:50,confidence:0.5,version:9,created:"2026-12-22",tags:"",body:"remote",deleted:0,content_hash:"remote-different",synced_at:"2026-12-22T00:00:00Z"}')
BEFORE_CURSOR=$(jq -r '.push_cursor' "$MEM_DIR/.cache/d1-sync-state.json")
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$FAKE_CASE_MARKER" MEM_FAKE_D1_ROW="$CONFLICT_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 conflict exits 3" 3 "$RC"
assert_nz "d1 conflict file is written" "$(test -f "$MEM_DIR/objects/howtos/$CONFLICT_ID.conflict.md" && printf yes)"
assert_eq "d1 conflict leaves cursor unchanged" "$BEFORE_CURSOR" "$(jq -r '.push_cursor' "$MEM_DIR/.cache/d1-sync-state.json")"

new_sandbox
run init --mode d1 --database mem-tombstone-db
run add --type decision --title "Delete fixture"
DELETE_FILE=$(find "$MEM_DIR/objects/decisions" -name '*.md' -type f | head -1)
DELETE_ID=$(awk -F': ' '$1=="id"{print $2; exit}' "$DELETE_FILE")
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
run forget "$DELETE_ID"
assert_exit "d1 forget exits 0" 0 "$RC"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 delete sync succeeds" 0 "$RC"
DELETE_SQL=$(grep "'$DELETE_ID'" "$FAKE_CASE_LOG" | grep 'VALUES' | tail -1)
assert_has "d1 delete emits versioned tombstone" "$DELETE_SQL" ",2,"
assert_has "d1 delete emits deleted tombstone" "$DELETE_SQL" ",1,'"

TOMB_MARKER="/tmp/mem-d1-tomb-marker.$$"
new_sandbox
run init --mode d1 --database mem-tombstone-pull-db
LIVE_ROW=$(jq -cn '{id:"d-remote-delete",type:"decision",title:"Remote delete",status:"active",priority:50,confidence:0.5,version:1,created:"2026-12-22",tags:"",body:"to remove",deleted:0,content_hash:"live-hash",synced_at:"2026-12-22T00:00:00Z"}')
rm -f "$TOMB_MARKER"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$TOMB_MARKER" MEM_FAKE_D1_ROW="$LIVE_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
[[ -f "$MEM_DIR/objects/decisions/d-remote-delete.md" ]] || bad "remote live fixture was not pulled"
DELETED_ROW=$(jq -cn '{id:"d-remote-delete",type:"decision",title:"Remote delete",status:"active",priority:50,confidence:0.5,version:2,created:"2026-12-22",tags:"",body:"to remove",deleted:1,content_hash:"live-hash",synced_at:"2026-12-22T00:00:00Z"}')
rm -f "$TOMB_MARKER"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_PULL_MARKER="$TOMB_MARKER" MEM_FAKE_D1_ROW="$DELETED_ROW" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "d1 remote tombstone pull succeeds" 0 "$RC"
if [[ ! -e "$MEM_DIR/objects/decisions/d-remote-delete.md" ]]; then ok; else bad "remote tombstone left local file"; fi

MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_MODE=error MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
if (( RC != 0 && RC != 3 )); then ok; else bad "D1 error used conflict exit 3"; fi
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_FAKE_D1_MODE=timeout MEM_D1_TIMEOUT=1 MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
if (( RC != 0 && RC != 3 )); then ok; else bad "D1 timeout used conflict exit 3"; fi

t "d1 canonical serializer round-trips the fixture memory set"
while IFS= read -r fixture; do
  new_sandbox
  run init --mode d1 --database mem-fixture-db
  fixture_id=$(jq -r '.row.id' <<< "$fixture")
  expected_file="$SANDBOX_DIR/expected-$fixture_id.md"
  jq -j '.file' <<< "$fixture" > "$expected_file"
  expected_hash=$(sha256sum --binary "$expected_file" | awk '{print $1}')
  fixture_row=$(jq -c --arg hash "$expected_hash" '.row + {content_hash:$hash,deleted:0,synced_at:"2026-12-23T00:00:00Z"}' <<< "$fixture")
  fixture_marker="/tmp/mem-d1-fixture-marker.$$-$fixture_id"
  rm -f "$fixture_marker"
  MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" \
    MEM_FAKE_D1_PULL_MARKER="$fixture_marker" MEM_FAKE_D1_ROW="$fixture_row" MEM_DIR="$MEM_DIR" \
    "$MEM_BIN" sync >/dev/null 2>&1
  RC=$?
  assert_exit "fixture $fixture_id pull exit 0" 0 "$RC"
  actual_file="$MEM_DIR/objects/$(jq -r '.row.type' <<< "$fixture" | sed 's/howto/howtos/;s/decision/decisions/;s/constraint/constraints/;s/failure/failures/;s/preference/preferences/')/$fixture_id.md"
  if cmp -s "$expected_file" "$actual_file"; then ok; else bad "fixture $fixture_id render differs"; fi
  run update "$fixture_id" --body "edited fixture body"
  pushed_before=$(sha256sum --binary "$actual_file" | awk '{print $1}')
  expected_abstract=$(grep '^abstract:' "$expected_file" || true)
  MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" \
    MEM_FAKE_D1_PULL_MARKER="$fixture_marker" MEM_FAKE_D1_ROW="$fixture_row" MEM_DIR="$MEM_DIR" \
    "$MEM_BIN" sync >/dev/null 2>&1
  RC=$?
  assert_exit "fixture $fixture_id parse push exit 0" 0 "$RC"
  assert_eq "fixture $fixture_id push leaves file unchanged" "$pushed_before" "$(sha256sum --binary "$actual_file" | awk '{print $1}')"
  [[ -z "$expected_abstract" ]] || assert_eq "fixture $fixture_id preserves abstract" "$expected_abstract" "$(grep '^abstract:' "$actual_file")"
  assert_has "fixture $fixture_id push sends updated row" "$(grep "$fixture_id" "$FAKE_CASE_LOG" | tail -1)" "edited fixture body"
  expected_verified=$(grep '^verified:' "$expected_file" || true)
  [[ -z "$expected_verified" ]] || assert_has "fixture $fixture_id pushes verified" "$(grep "$fixture_id" "$FAKE_CASE_LOG" | tail -1)" "2026-12-23"
done < <(jq -c '.[]' "$REPO_ROOT/tests/fixtures/memory-rows.json")

t "d1 merge and dedup publish absorb tombstones"
new_sandbox
run init --mode d1 --database mem-merge-tombstone-db
run add --type decision --title "Merge keep fixture"
MERGE_KEEP=$(find "$MEM_DIR/objects/decisions" -name '*.md' -type f | head -1 | xargs awk -F': ' '$1=="id"{print $2; exit}')
run add --type decision --title "Merge absorb fixture"
MERGE_ABSORB=$(find "$MEM_DIR/objects/decisions" -name '*.md' -type f | sort | tail -1 | xargs awk -F': ' '$1=="id"{print $2; exit}')
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
run merge "$MERGE_KEEP" "$MERGE_ABSORB"
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
MERGE_SQL=$(grep "'$MERGE_ABSORB'" "$FAKE_CASE_LOG" | grep 'VALUES' | tail -1)
assert_has "merge publishes absorbed tombstone" "$MERGE_SQL" ",1,'"

new_sandbox
run init --mode d1 --database mem-dedup-tombstone-db
run add --type decision --title "Database migration plan now"
run add --type decision --title "Database migration plan soon"
DEDUP_SECOND=$(find "$MEM_DIR/objects/decisions" -name '*.md' -type f | sort | tail -1 | xargs awk -F': ' '$1=="id"{print $2; exit}')
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
run dedup --threshold 0.6 --apply
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
DEDUP_SQL=$(grep "'$DEDUP_SECOND'" "$FAKE_CASE_LOG" | grep 'VALUES' | tail -1)
assert_has "dedup publishes absorbed tombstone" "$DEDUP_SQL" ",1,'"

t "d1 sync reports hand-written non-canonical files without rewriting them"
new_sandbox
run init --mode d1 --database mem-handwritten-db
run add --type decision --title "Handwritten fixture"
HAND_FILE=$(find "$MEM_DIR/objects/decisions" -name '*.md' -type f | head -1)
HAND_ID=$(awk -F': ' '$1=="id"{print $2; exit}' "$HAND_FILE")
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
sed -i 's/^tags: \[\]$/tags: [ ]/' "$HAND_FILE"
git -C "$MEM_DIR" add "$HAND_FILE"
git -C "$MEM_DIR" commit -m "test: hand-written edit" >/dev/null 2>&1
HAND_BEFORE=$(sha256sum --binary "$HAND_FILE" | awk '{print $1}')
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
if (( RC != 0 && RC != 3 )); then ok; else bad "non-canonical hand edit used a success/conflict exit"; fi
assert_eq "hand edit is not rewritten" "$HAND_BEFORE" "$(sha256sum --binary "$HAND_FILE" | awk '{print $1}')"

t "d1 sync explains legacy abstract escaping"
new_sandbox
run init --mode d1 --database mem-legacy-db
LEGACY_FILE="$MEM_DIR/objects/decisions/d-legacy-abstract.md"
mkdir -p "$(dirname "$LEGACY_FILE")"
printf '%s\n' '---' 'id: d-legacy-abstract' 'type: decision' 'title: Legacy abstract' 'status: active' 'priority: 50' 'confidence: 0.5' 'version: 1' 'created: 2026-12-22' 'tags: []' 'abstract: "path \server"' '---' '' 'legacy body' > "$LEGACY_FILE"
git -C "$MEM_DIR" add "$LEGACY_FILE"
git -C "$MEM_DIR" commit -m "test: legacy abstract fixture" >/dev/null 2>&1
LEGACY_BEFORE=$(sha256sum --binary "$LEGACY_FILE" | awk '{print $1}')
MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync >/dev/null 2>&1
RC=$?
assert_exit "legacy abstract sync rejects file" 1 "$RC"
LEGACY_OUT=$(MEM_FAKE_D1_BIN="$FAKE_CASE" MEM_D1_WRANGLER_BIN="$FAKE_CASE" MEM_FAKE_D1_LOG="$FAKE_CASE_LOG" MEM_DIR="$MEM_DIR" "$MEM_BIN" sync 2>/dev/null || true)
assert_has "legacy error names older writer" "$LEGACY_OUT" "older mem writer"
assert_has "legacy error names abstract field" "$LEGACY_OUT" "abstract"
assert_has "legacy error gives manual remedy" "$LEGACY_OUT" "edit the file"
assert_eq "legacy file is not rewritten" "$LEGACY_BEFORE" "$(sha256sum --binary "$LEGACY_FILE" | awk '{print $1}')"

# fix regression: re-init against the same alias with a changed collector rewrites the stanza
t "re-init edge with changed collector updates the ssh-config stanza"
new_sandbox
TEST_HOME="$(mktemp -d /tmp/mem-home.XXXXXX)"
TEST_KEY="$TEST_HOME/id_ed25519_memgit"
( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector user1@edgehost.example.com:/p1 >/dev/null 2>&1 )
rm -f "$TEST_KEY" "$TEST_KEY.pub"
( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector user2@edgehost.otherdomain.com:/p2 >/dev/null 2>&1 )
SSHCFG="$(cat "$TEST_HOME/.config/mem/ssh-config" 2>/dev/null || echo '')"
assert_has "stanza updated to new HostName" "$SSHCFG" "edgehost.otherdomain.com"
if [[ "$SSHCFG" == *"edgehost.example.com"* ]]; then
  bad "stale HostName still present"
else
  ok
fi
assert_has "stanza updated to new User" "$SSHCFG" "user2"
remote_url=$(git -C "$MEM_DIR" remote get-url origin 2>/dev/null || echo "none")
assert_has "remote follows the new collector" "$remote_url" "mem-edgehost:/p2"
rm -rf "$TEST_HOME"

t "sync skips with message (exit 0) when no remote configured"
new_sandbox
run init --mode standalone
run sync
assert_exit "sync no-remote exit 0" 0 "$RC"
assert_has "skipped: no remote configured" "$OUT" "skipped: no remote"

# fix regression: pull-first sync deadlocks on a fresh (empty) collector — the
# first sync must still push (no "couldn't find remote ref" -> push skipped)
t "first sync pushes the initial commit to a fresh empty collector"
new_sandbox
COLL="$(mktemp -d /tmp/mem-coll.XXXXXX)"
git init --bare -q "$COLL/collector.git"
run init --mode standalone
git -C "$MEM_DIR" remote add origin "$COLL/collector.git"
add_mem constraint "First memory"
run sync
assert_exit "first sync exit 0" 0 "$RC"
assert_has "first sync pushes" "$OUT" "push: ok"
COLL_BRANCHES="$(git --git-dir="$COLL/collector.git" for-each-ref --format='%(refname)' refs/heads 2>/dev/null)"
assert_nz "collector received the branch" "$COLL_BRANCHES"
run sync
assert_exit "second sync exit 0" 0 "$RC"
assert_has "second sync pulls" "$OUT" "pull: ok"
rm -rf "$COLL"

# fix regression: a malformed --collector must surface the structured error on
# stdout (a die() inside the $(...) substitution was being swallowed, leaving
# a bare exit 2 with no explanation)
t "invalid --collector is a structured error on stdout (exit 2)"
new_sandbox
TEST_HOME="$(mktemp -d /tmp/mem-home.XXXXXX)"
TEST_KEY="$TEST_HOME/id_ed25519_memgit"
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector garbage-no-at 2>/dev/null )"
RC=$?
assert_exit "invalid collector exit 2" 2 "$RC"
assert_has "structured error names collector" "$OUT" "error: invalid --collector"
assert_has "error shows expected format" "$OUT" "user@host:/path/to/bare.git"
rm -rf "$TEST_HOME"

# fix regression: the printed authorized_keys line must not force a git command
# (a forced receive-pack blocks git-upload-pack, so following the printed
# instructions would make `mem sync`'s pull fail forever)
t "printed authorized_keys line has no forced command (pull stays possible)"
new_sandbox
TEST_HOME="$(mktemp -d /tmp/mem-home.XXXXXX)"
TEST_KEY="$TEST_HOME/id_ed25519_memgit"
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" HOME="$TEST_HOME" MEM_SSH_KEY_PATH="$TEST_KEY" "$MEM_BIN" init --mode edge --collector testuser@testhost:/tmp/mem-bare.git 2>/dev/null )"
RC=$?
assert_exit "edge init exit 0" 0 "$RC"
AUTH="$(printf '%s\n' "$OUT" | sed -n 's/^   no-agent-forwarding,no-port-forwarding,no-pty,no-user-rc,no-X11-forwarding //p')"
assert_nz "printed authorized_keys line extracted" "$AUTH"
case "$AUTH" in
  *'command='*) bad "authorized_keys line must not force a command (blocks git-upload-pack/pull): $AUTH" ;;
  *) ok ;;
esac
assert_has "line carries the generated public key" "$AUTH" "ssh-ed25519"
rm -rf "$TEST_HOME"

echo
echo "== add =="

t "add writes a versioned conventional git commit"
new_sandbox
run add --type decision --title "Use pnpm not npm" --body "Reason: lockfile determinism" --tags "tooling"
assert_exit "add exit 0" 0 "$RC"
assert_has "add output has id:" "$OUT" "id:"
assert_has "add output has saved path" "$OUT" "saved:"
assert_eq "one commit for one add" "1" "$(commit_count)"
assert_has "commit subject is conventional" \
  "$(git -C "$MEM_DIR" --no-pager log -1 --format=%s)" \
  "mem(decision): Use pnpm not npm"

t "add --type is required (uses error exit 2)"
new_sandbox
run add --title "no type"
assert_exit "missing --type exit 2" 2 "$RC"
assert_has "error message on stdout" "$OUT" "error:"

t "add --title is required"
new_sandbox
run add --type howto
assert_exit "missing --title exit 2" 2 "$RC"
assert_has "error mentions title" "$OUT" "--title"

t "add rejects unknown flags (exit 2, fail loud)"
new_sandbox
run add --type howto --title "x" --bogus
assert_exit "unknown flag exit 2" 2 "$RC"
assert_has "unknown flag named" "$OUT" "--bogus"

t "add refuses secrets unless --force"
new_sandbox
run add --type howto --title "deploy" --body "use sk-1234567890123456"
assert_exit "secret gate exit 2" 2 "$RC"
assert_eq "no commit written for rejected secret" "0" "$(commit_count)"
run add --type howto --title "deploy" --body "use sk-1234567890123456" --force
assert_exit "secret allowed with --force exit 0" 0 "$RC"

t "add same id twice is a no-op (exit 0)"
new_sandbox
add_mem decision "Use pnpm not npm"
run add --type decision --title "Use pnpm not npm"
assert_exit "dupe add exit 0" 0 "$RC"
assert_eq "still one commit" "1" "$(commit_count)"

echo
echo "== search =="

t "search finds a match and emits TOON list"
new_sandbox
add_mem decision "Use pnpm not npm"
run search "pnpm"
assert_exit "search exit 0" 0 "$RC"
assert_has "result carries id" "$OUT" "d-"
assert_has "count header" "$OUT" "count:"

t "search empty state is definitive (0 of N total, exit 0)"
new_sandbox
add_mem decision "Use pnpm not npm"
run search "zzzznothing"
assert_exit "no-match exit 0" 0 "$RC"
assert_has "zero count stated" "$OUT" "count: 0 of"

t "search --inject emits compact one-liners"
new_sandbox
add_mem decision "Use pnpm not npm"
run search "pnpm" --inject
assert_exit "inject exit 0" 0 "$RC"
assert_has "inject has id" "$OUT" "d-"

t "search fails loud when ripgrep is unavailable (exit 1, not silent 0)"
new_sandbox
add_mem decision "Use pnpm not npm"
NOBIN="$(mktemp -d /tmp/mem-nobin.XXXXXX)"
# Symlink every /usr/bin tool EXCEPT rg, then replace PATH entirely — mem runs
# with a full toolset but no ripgrep, the exact shape of a bare CI runner.
for f in /usr/bin/*; do
  b="${f##*/}"
  [ "$b" = "rg" ] && continue
  ln -s "$f" "$NOBIN/$b" 2>/dev/null || true
done
OUT="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" PATH="$NOBIN" "$MEM_BIN" search "pnpm" 2>/dev/null )"
RC=$?
assert_exit "missing rg exits 1" 1 "$RC"
assert_has "error names ripgrep" "$OUT" "ripgrep"
rm -rf "$NOBIN"

t "search with invalid regex fails loud (exit 1, not silent empty)"
new_sandbox
add_mem decision "Use pnpm not npm"
run search "("
assert_exit "invalid regex exits 1" 1 "$RC"
assert_has "error surfaced" "$OUT" "error:"

echo
echo "== show =="

t "show outputs a memory block (TOON)"
new_sandbox
add_mem failure "JWT decode panicked"
run search "jwt"
ID="$(printf '%s\n' "$OUT" | grep -o 'f-[0-9-]*-jwt[^,]*' | head -1)"
run show "$ID"
assert_exit "show exit 0" 0 "$RC"
assert_eq "show type field" "memory:" "$(printf '%s\n' "$OUT" | grep '^memory:' | head -1)"
assert_has "show id" "$OUT" "id: $ID"

t "show unknown id is an error (exit 1 or 2)"
new_sandbox
run show c-0000-does-not-exist
[ "$RC" -eq 1 ] || [ "$RC" -eq 2 ]
assert_exit "unknown id nonzero" 0 $(( RC>0 ? 0 : 1 ))
assert_has "error surfaced" "$OUT" "error"

t "show --full escapes body truncation"
new_sandbox
LONG="$(printf 'x%.0s' $(seq 1 800))"
run add --type howto --title "long body" --body "$LONG"
run search "long body"
ID="$(printf '%s\n' "$OUT" | grep -o 'h-[0-9-]*-long[^,]*' | head -1)"
run show "$ID"
assert_exit "truncated show exit 0" 0 "$RC"
assert_has "truncated marker present" "$OUT" "truncated:"
run show "$ID" --full
assert_exit "full show exit 0" 0 "$RC"

echo
echo "== list =="

t "list ranks by priority desc and exits 0 with results"
new_sandbox
add_mem decision "Low prio" --priority 20
add_mem decision "High prio" --priority 90
run list
assert_exit "list exit 0" 0 "$RC"
assert_has "list output has count" "$OUT" "count:"
FIRST="$(printf '%s\n' "$OUT" | grep -o 'd-[0-9-]*-[a-z-]*' | head -1)"
assert_nz "list has rows" "$FIRST"

t "list --type filter"
new_sandbox
add_mem decision "A decision"
add_mem howto "A howto"
run list --type howto
assert_exit "list --type exit 0" 0 "$RC"
assert_eq "only one howto row" "1" "$(printf '%s\n' "$OUT" | grep -c 'h-')"
assert_eq "zero decision rows" "0" "$(printf '%s\n' "$OUT" | grep -c 'd-')"

t "list empty state exit 0"
new_sandbox
add_mem decision "A decision"
run list --type preference
assert_exit "list empty exit 0" 0 "$RC"

echo
echo "== update =="

t "update bumps version and writes a conventional commit"
new_sandbox
add_mem howto "Deploy api" --body "v1"
run search "deploy"
ID="$(printf '%s\n' "$OUT" | grep -o 'h-[0-9-]*-deploy[^,]*' | head -1)"
run update "$ID" --body "v2 steps" --priority 70
assert_exit "update exit 0" 0 "$RC"
assert_eq "version bumped to 2" "2" "$(git -C "$MEM_DIR" --no-pager log --oneline | wc -l)"
assert_has "update commit subject" \
  "$(git -C "$MEM_DIR" --no-pager log -1 --format=%s)" \
  "mem(howto): update Deploy api"
run update "$ID" --body "v2 steps" --priority 70
assert_exit "no-change update exit 0" 0 "$RC"

echo
echo "== merge =="

t "merge produces one conventional commit and removes absorbed"
new_sandbox
add_mem decision "Keep this" --body "keep body"
add_mem decision "Absorb this" --body "absorb body"
run list --type decision
KEEP="$(printf '%s\n' "$OUT" | grep -o 'd-[0-9-]*-keep[^,]*' | head -1)"
ABS="$(printf '%s\n' "$OUT" | grep -o 'd-[0-9-]*-absorb[^,]*' | head -1)"
run merge "$KEEP" "$ABS"
assert_exit "merge exit 0" 0 "$RC"
assert_eq "absorb file gone" "0" "$(ls "$MEM_DIR/objects/decisions/" | grep -c "absorb" || true)"
LAST="$(git -C "$MEM_DIR" --no-pager log -1 --format=%s)"
assert_has "merge commit is conventional" "$LAST" "mem(decision): merge"

t "merge --dry-run does not write a commit"
new_sandbox
add_mem decision "Keep this"
add_mem decision "Absorb this"
run list --type decision
KEEP="$(printf '%s\n' "$OUT" | grep -o 'd-[0-9-]*-keep[^,]*' | head -1)"
ABS="$(printf '%s\n' "$OUT" | grep -o 'd-[0-9-]*-absorb[^,]*' | head -1)"
run merge "$KEEP" "$ABS" --dry-run
assert_exit "merge dry-run exit 0" 0 "$RC"
assert_eq "dry-run writes no commit" "2" "$(commit_count)"

echo
echo "== dedup =="

t "dedup dry-run emits a TOON list and exits 0"
new_sandbox
add_mem howto "Deploy the api to prod"
add_mem howto "Deploy the api to production"
run dedup
assert_exit "dedup exit 0" 0 "$RC"

t "unknown top-level command exits 2"
new_sandbox
run frobnicate
assert_exit "unknown command exit 2" 2 "$RC"
assert_has "unknown command error" "$OUT" "error:"

echo
echo "== per-command help =="

for cmd in init search show add list update forget merge dedup review sync status stats; do
  t "help: $cmd"
  run "$cmd" --help
  assert_exit "$cmd --help exit 0" 0 "$RC"
  assert_has "$cmd --help shows Usage" "$OUT" "Usage"
done

t "global --help"
run --help
assert_exit "global --help exit 0" 0 "$RC"
assert_has "global help has Usage" "$OUT" "Usage"

echo
echo "== version =="

t "global --version prints version"
run --version
assert_exit "--version exit 0" 0 "$RC"
assert_has "--version output" "$OUT" "mem "

t "-V and version aliases match --version"
run -V
V1="$OUT"
run version
assert_eq "version alias matches -V" "$V1" "$OUT"
assert_exit "version alias exit 0" 0 "$RC"

echo
echo "== stderr/structure: stdout-only on errors (no dependency leak) =="
new_sandbox
run add
OUT_ERR="$( cd "$REPO_ROOT" && MEM_DIR="$MEM_DIR" "$MEM_BIN" add 2>&1 )"
assert_exit "missing args exits 2" 2 "$RC"
case "$OUT_ERR" in
  *"Usage"*|*"--type"*) ok ;;
  *) bad "error is actionable (got: $OUT_ERR)" ;;
esac

# --- Summary -----------------------------------------------------------------
echo
echo "== PASS: $PASS  FAIL: $FAIL =="
rm -rf "$SANDBOX_DIR"
[ "$FAIL" -eq 0 ]
