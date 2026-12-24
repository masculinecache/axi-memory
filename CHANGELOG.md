# Changelog

## 0.3.1

- Route D1 SELECT reads through Wrangler `--command`, while keeping schema and write batches on `--file`.
- Ignore Wrangler progress lines before JSON responses so D1 sync remains readable across Wrangler minor versions.
- Skip stale `.conflict.md` artifacts and report invalid memory files with missing identifiers instead of crashing.
- The built-in response filtering makes the temporary `MEM_D1_WRANGLER_BIN` wrapper workaround unnecessary; remove it when upgrading.
