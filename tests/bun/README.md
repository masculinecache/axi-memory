# tests/bun — opencode axi-memory-bridge plugin tests

Self-contained bun:test suites extracted from the opencode
`axi-memory-bridge` plugin. They pin the plugin-side behavioral contract
that sits in front of the `mem` CLI:

- `axi-memory-bridge-recall.test.ts` — keyword extraction and
  keyword-Jaccard dedup scoring used to decide whether a chat turn is a
  duplicate recall (stop-word filtering, history averaging, max-word
  truncation).
- `axi-memory-bridge-chat-guard.test.ts` — the `chat.message` handler
  guard: a throw inside the handler is logged and never propagates into
  the host session.

Both files are intentionally standalone (no imports from the plugin
source), so they run anywhere bun is available:

```sh
bun test tests/bun
```

They are not wired into `tests/run.sh` or CI; the bash sandbox remains
the default gate. Run these on demand when changing the plugin bridge or
porting its recall-dedup logic into the CLI.
