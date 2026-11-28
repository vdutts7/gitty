# Partial commit (+ drip)

`gitty` is a backup machine: commit + push **as much as possible**, every run.

- paths that would block remote are held back locally; everything else goes through
- built into `gitty` itself (not repo `pre-commit`/`pre-push` hooks)
- drip-through on additive integrate: if resolvers clear some conflict paths and not others, commit the resolved subset; hold unresolved; do not park the whole merge (`GITTY_PARTIAL=1` default)

## Flow

```bash
git add -A
  → scan staged paths for offenders
  → unstage offenders (held back locally)
  → git commit
  → git push -f
  → if push rejects a file → unstage it, recommit, retry
```

## What gets held back

| Offender | When | Reason shown |
|----------|------|----------------|
| Submodule gitlink (`160000`) | Pre-commit scan | `submodule (use gittyembedded)` |
| File over size limit | Pre-commit scan | `exceeds push size limit (N bytes)` |
| Push-rejected path | After failed push | `push rejected` |
| Pre-commit hook reject | Elimination drip (`GITTY_PARTIAL=1`) | catalog `[CODE] reason` or offender stderr |
| Pre-push hook *script* crash | `path: line N:` (or `path:N:`) in push stderr, and path changed in `HEAD` | `pre-push hook script failure` |

Pre-push script crash drip restores the prior live copy of the hook so the next push can run, keeps the broken bytes under `.git/gitty-holdback/`, recommits without that path, and pushes the rest. Policy hook failures that do not name a changed path still hard-stop.

Default size limit: **100 MiB** (GitHub hard limit)
- Override with `GITTY_MAX_FILE_BYTES`

## Hook elimination drip

When `git commit` fails under `GITTY_PARTIAL=1` and more than one path is staged:

1. snapshot hook stderr
2. unstage each path in turn; retry commit on the remainder
3. on success, hold the eliminated path with `gitty_holdback_reason`
4. catalog (optional): `.gitty/holdback-reasons.json` or `GITTY_HOLDBACK_CATALOG`
   - `rules[].match` regex vs hook stderr → `[code] reason` (+ optional `fix`)
   - no catalog / no match → specific offender stderr + exit code (never mute `pre-commit hook rejection`)

Canonical test: `tests/holdback-reason.smoke.sh`

## Ex

4 files modified
- file1 is a 150 MiB blob
- file2 is a submodule pointer
- file3, file4 commit + push normally
  - held-back paths stay in your working tree unstaged

```bash
🟡 - Staging changes in /path/to/repo...
🔴 - huge.bin- held back (exceeds push size limit (500 bytes))
🟡 - 1 path(s) held back; proceeding with the rest
🟡 - Committing changes...
🟡 - Force pushing to remote...
── partial: commit/push ──
🟢 - ok.txt- committed and pushed
🟢 - fine.txt- committed and pushed
🔴 - huge.bin- not pushed (exceeds push size limit (500 bytes))
🟢 - partial success- 2 pushed, 1 held back
🟢 - Partial commit/push from /path/to/repo
```


## Atomic snapshots and commit timeout

Every run stages the complete dirty tree and creates one snapshot commit. Gitty
never splits a snapshot by arbitrary path count: hook policy, push holdback, and
retry all operate on that one commit.

Partial success remains available only through explicit holdback. A hook must
name a holdable offender; Gitty removes that path and retries the atomic commit
once. Opaque hook failures leave the index unchanged and stop before push.

Slow or stuck commit hooks can be bounded explicitly:

```bash
GITTY_COMMIT_TIMEOUT_SEC=120 gitty "backup" /path/to/repo
```

The default is `0` (unlimited) because hook runtime is repository policy. On
timeout, Gitty terminates the commit and its hook process tree, preserves the
staged index, exits nonzero, and does not push. `GITTY_COMMIT_BUDGET_SEC` remains
as a compatibility alias. `GITTY_CHUNK_PATHS` is deprecated and ignored.

## Push retry

- if a file slips past pre-scan (or the host rejects it for another size-related reason):
  - `gitty` parses push error → holds that path back → soft-resets the last commit → recommits without it → retries

Retries: `GITTY_PUSH_RETRIES` (default `8`).

## Buried outgoing-history clogs

Drip handles current staged paths and the commit Gitty just created.
`gittyplunger` handles the older case: an oversized blob already exists in one
or more commits reachable from local `HEAD` but not from upstream.

The first repair leg is intentionally narrow:

- upstream must be an ancestor of `HEAD`
- the unpushed range must be linear
- published history is never rewritten
- signed commits fail closed in v1
- the original tip is retained under `refs/gitty/plunger/traps/`
- only clog paths may differ between the original and rebuilt tips
- no push occurs inside `gittyplunger`

Plain `gitty` runs this check after fetch and before push. Disable automatic
repair with `GITTY_PLUNGER=0`.

## Canonical test

- run: `tests/partial-commit.smoke.sh`

```bash
npm run test:partial
# or
tests/partial-commit.smoke.sh
```

Expects: `huge.bin` held back (🔴), `ok.txt` + `fine.txt` pushed (🟢), partial success dashboard

## Integrate drip

On `additive_git_integrate` conflict:

1. run `.gitty/additive-resolvers.yaml` classes
2. if **all** conflict paths resolve → commit the merge
3. if **some** resolve (`GITTY_PARTIAL=1`) → commit the resolved subset; hold the rest; report at end of run
4. if **none** can land → park on `bak/pending-merge-*` (existing behavior)

## Disable partial / drip

Old all-or-nothing behavior:

```bash
GITTY_PARTIAL=0 gitty "message" /path/to/repo
```

## Submodule changes

- `gitty` does **not** recurse into submodules
- submodule pointer changes in parent are held back so parent push is not blocked
- use `gittyembedded` when you intend to commit submodule work first → *then* parent

## Large files with LFS

- `gitty` does not configure Git LFS. For LFS-tracked patterns, use `gittylfs`

## Rebase drip-through

On rebase conflict with remote (additive sync / stale-base autoheal), `gitty` holds back conflicting paths and commits+pushes the rest when `GITTY_PARTIAL=1` (default). Hard-exits only if every path conflicts or `GITTY_PARTIAL=0`.
