# Backend options: GitHub-hosted remote and Cloudflare D1

Plan for masculinecache/axi-memory#24. Acceptance criterion: a plan for
development and testing. Issue #16 was closed without landing the feature;
this document supersedes the pointer left in `cmd_init` help text and is the
basis for the implementation phases below. Phase 1 (GitHub-hosted remote)
and Phases 2–4 (Cloudflare D1 sync backend) have shipped.

## Current model (unchanged baseline)

- The store is a local git repo of markdown files with YAML frontmatter;
  one commit per write; `mem sync` = `git pull --rebase && git push` against
  `$MEM_REMOTE` (default `origin`).
- `mem init` modes: `standalone` (no remote), `edge` (SSH collector wiring
  with a dedicated keypair and managed ssh-config stanza), and `github`
  (HTTPS GitHub remote via `gh auth`; shipped as Phase 1 — see README).
- Invariants that constrain any new backend: markdown is the source of
  truth; every command works offline; search is plain-file `rg`; conflicts
  are human-readable; secret values are refused at the gate.

## Decision: backends are sync transports, not storage formats

Both new options keep the markdown-plus-git local representation. A design
where D1 is the primary store and the local dir is only a cache was
considered and rejected: it breaks offline-first, breaks `rg` search over
plain files, removes diffable history, and requires rewriting every read
path for marginal benefit.

## Backend 1: GitHub-hosted remote (small)

Nothing in the CLI restricts the remote to SSH; `git remote add` with an
HTTPS GitHub URL plus `gh auth git-credential` already works with `mem
sync` unchanged. First-class wiring and documentation landed in Phase 1
(`mem init --mode github`; see README for usage). The bullets below record
the original plan.

- Add `mem init --mode github --repo <owner>/<name>`:
  1. Validate gh auth (`gh auth status` routed through the repo-local
     credential convention; identity rules in AGENTS.md still apply).
  2. Add the `$MEM_REMOTE` remote as `https://github.com/<owner>/<name>.git`.
  3. Print copy-pasteable setup steps (create the private repo if missing,
     credential-helper check).
- Document the SSH key-pinning recipe for hosts that stay on the `edge`
  path: the managed `~/.config/mem/ssh-config` Include already provides
  per-host alias isolation; add the `core.sshCommand` alternative for
  repos that must bypass a colliding global host alias.
- Scope: ~60 lines in `cmd_init`, one new help section, README matrix row.

## Backend 2: Cloudflare D1 sync backend

### Transport

The bash CLI shells out to `wrangler d1 execute <db>` (no Worker needed for
v1). Auth comes from the ambient wrangler login state or a
`CLOUDFLARE_API_TOKEN` scoped to D1; tokens are never written into the
store. `$MEM_D1_DATABASE` names the database after init.

### Schema (v1)

```sql
CREATE TABLE memories (
  id TEXT PRIMARY KEY,
  type TEXT NOT NULL,
  title TEXT NOT NULL,
  scope TEXT, status TEXT,
  priority INTEGER, confidence REAL,
  version INTEGER NOT NULL,
  created TEXT, updated TEXT,
  tags TEXT,
  abstract TEXT, body TEXT,
  deleted INTEGER NOT NULL DEFAULT 0,
  content_hash TEXT NOT NULL,
  synced_at TEXT NOT NULL
);
```

`content_hash` is a SHA-256 of the canonical serialized file; `deleted` is
a tombstone because a git deletion alone cannot express a remote deletion.

### Canonical serializer

One function owns rendering a memory row to a memory file (frontmatter plus
body) and one owns parsing a file to a row. Pull regenerates files from
rows; push extracts rows from files. Round-trip property: for any file
written by `mem`, parse-then-render is byte-identical. Files written by
hand that fail the round trip are reported by sync, not silently
rewritten.

### Sync algorithm

- State: last push/pull commit sha and timestamps live in
  `$MEM_DIR/.cache/d1-sync-state.json` (already gitignored via `.cache/`).
- Push: for each commit since the cursor, upsert changed objects;
  compare `content_hash` before overwrite.
- Pull: fetch rows where `synced_at` is newer than the pull cursor or
  `content_hash` differs; regenerate local files; remove files whose row
  carries `deleted = 1`.
- Conflict policy: on version or content-hash mismatch, write the remote
  variant as `<id>.conflict.md` next to the local file, print a structured
  line naming both sides, and exit 3. Resolution is `mem update` on the
  surviving file plus deleting the conflict copy. Never silent
  last-write-wins; this is the D1-path equivalent of ordinary git conflicts.
- Offline behavior is unchanged: every non-sync command works locally and
  sync batches later, matching the git path.

## Development plan

- Phase 0 (spike): manual `wrangler d1 execute` round-trip against a
  scratch database to confirm subprocess mechanics and auth resolution.
- Phase 1 (PR A) — shipped: `--mode github`, SSH-pinning docs, README
  matrix. It alone removes per-host SSH key wiring on greenfield hosts.
- Phase 2 (PR B) — shipped: D1 schema SQL, `mem init --mode d1 --database <name>`,
  push/pull mapping, sync-state file, conflict handling with exit 3.
- Phase 3 (PR C) — shipped: extract the canonical serializer; harden round-trip;
  map `mem forget`/`merge`/`dedup` deletions to tombstones.
- Phase 4 — shipped: update `docs/design.md` (backend section) and the README.

## Testing plan

- Extend `tests/run.sh`: flag validation for all init modes; GitHub-remote
  wiring tested against a local bare repo reached by a `file://` URL with
  the same remote-add code path; row-to-file and file-to-row transforms
  exercised with fixture JSON, no network.
- New opt-in `tests/run-d1.sh`, gated on `MEM_TEST_D1=1` plus wrangler and
  a scratch database. Without credentials it prints a structured SKIP line
  naming the missing prerequisite (never a silent pass). Default CI
  continues to run only the git path; D1 tests run locally on demand.
- Round-trip property test over the fixture memory set.
- New shell code passes `shellcheck -S error`; version-bump and CI matrix
  rules in AGENTS.md apply to every PR.

## Sequencing note

Phase 1 (GitHub-hosted remote) shipped first since it has no dependency on
D1 work: the migration friction both options address (per-host SSH key
management) is solved by the GitHub-hosted remote for most hosts, while D1
remains valuable where a structured query surface or a Cloudflare-native
deployment is preferred.
