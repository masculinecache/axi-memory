#!/usr/bin/env bash
# Opt-in Cloudflare D1 integration checks. The default CI path is ./tests/run.sh.

set -uo pipefail

if [[ "${MEM_TEST_D1:-0}" != 1 ]]; then
  printf 'SKIP: prerequisite=MEM_TEST_D1=1 (D1 integration tests are opt-in)\n'
  exit 0
fi

if ! command -v wrangler >/dev/null 2>&1; then
  printf 'SKIP: prerequisite=wrangler (install Wrangler 4.155.0 or later)\n'
  exit 0
fi

DATABASE="${MEM_TEST_D1_DATABASE:-${MEM_D1_DATABASE:-}}"
if [[ -z "$DATABASE" ]]; then
  printf 'SKIP: prerequisite=MEM_TEST_D1_DATABASE (name of a disposable scratch D1 database)\n'
  exit 0
fi

if ! wrangler whoami >/dev/null 2>&1; then
  printf 'SKIP: prerequisite=Cloudflare authentication (wrangler login or CLOUDFLARE_API_TOKEN)\n'
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d /tmp/mem-d1-integration.XXXXXX)"
trap 'rm -rf -- "$TEST_DIR"' EXIT HUP INT TERM
STORE="$TEST_DIR/memories"

MEM_DIR="$STORE" "$REPO_ROOT/mem" init --mode d1 --database "$DATABASE" >/dev/null 2>&1 || {
  printf 'FAIL: d1 init database=%s\n' "$DATABASE"
  exit 1
}
MEM_DIR="$STORE" "$REPO_ROOT/mem" add --type decision --title "D1 integration fixture" \
  --body "round-trip fixture" >/dev/null 2>&1 || {
  printf 'FAIL: d1 add fixture database=%s\n' "$DATABASE"
  exit 1
}

MEM_DIR="$STORE" "$REPO_ROOT/mem" sync --init-schema >/dev/null 2>&1 || {
  printf 'FAIL: d1 schema database=%s\n' "$DATABASE"
  exit 1
}
MEM_DIR="$STORE" "$REPO_ROOT/mem" sync >/dev/null 2>&1 || {
  printf 'FAIL: d1 sync database=%s\n' "$DATABASE"
  exit 1
}
printf 'PASS: d1 integration database=%s\n' "$DATABASE"
