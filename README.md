<p align="center">
  <img
    src="https://raw.githubusercontent.com/vdutts7/squircle/main/webp/gitty.webp?v=1791347981"
    alt="gitty icon"
    width="80"
    height="80"
  />
</p>

<div align="center">

<h1 align="center">gitty</h1>
<p align="center"><i><b>diligent backup machine</b></i></p>
<p align="center"><i><b>land everything that can land, every run</b></i></p>

[![GitHub][github-badge]][github-url]
[![npm][npm]][npm-url]

</div>

<br/>

---

<table>
<thead>
<tr>
<th align="left"></th>
<th align="left">Path</th>
<th align="left">You get</th>
<th align="left">Verdict</th>
</tr>
</thead>
<tbody>
<tr>
<td width="56" align="left">
<img
src="https://raw.githubusercontent.com/vdutts7/squircle/main/webp/git.webp?v=1791347981"
width="40"
height="40"
alt="git"
/>
</td>
<td align="left">
<ul><li><code>git commit</code> all-or-nothing</li></ul>
</td>
<td align="left">
<ul>
<li>one conflict / huge file / submodule</li>
<li>whole checkpoint dies</li>
<li>remote unchanged</li>
</ul>
</td>
<td align="left">❌<br/><br/>stalls the backup</td>
</tr>
<tr>
<td width="56" align="left">
<img
src="https://raw.githubusercontent.com/vdutts7/squircle/main/webp/git.webp?v=1791347981"
width="40"
height="40"
alt="rebase"
/>
</td>
<td align="left">
<ul><li><code>pull --rebase</code></li></ul>
</td>
<td align="left">
<ul>
<li>same conflict N times</li>
<li>dirty tree mid-flight</li>
<li>other host still stranded</li>
</ul>
</td>
<td align="left">❌<br/><br/>sync theater</td>
</tr>
<tr>
<td width="56" align="left">
<img
src="https://raw.githubusercontent.com/vdutts7/squircle/main/webp/gitty.webp?v=1791347981"
width="40"
height="40"
alt="gitty"
/>
</td>
<td align="left">
<ul><li><code>gitty</code> drip</li></ul>
</td>
<td align="left">
<ul>
<li>push the clean subset</li>
<li>hold blockers locally (size / submodule / hook)</li>
<li>park only if nothing can land</li>
</ul>
</td>
<td align="left">✅<br/><br/>backup continues</td>
</tr>
</tbody>
</table>

```mermaid
flowchart LR
  T[tree] --> Q{can this path land?}
  Q -->|yes| P[commit + push]
  Q -->|conflict / too big / submodule / hook reject| H[hold back]
  P --> R[keep going]
  H --> R
  R --> F{anything still blocked?}
  F -->|held some| D[remote has the rest]
  F -->|nothing landed| K[park bak/pending-merge]
```

## Issue

### ❌ All-or-nothing stall

- one conflicted, oversized, or submodule path parks the whole checkpoint

- the rest of the tree sits unbacked on that machine

- drip: push the clean subset; hold the rest; never stall the backup

### ❌ Dual-machine strand

- laptop + desktop both edit

- N local commits replay against remote -> same conflict N times

- other machine's work never left that machine

### ❌ Checkpoint friction

- agents touch many repos per session

- `add` + `commit` + `push` per repo burns time

- one blocker used to abort the whole run

### ❌ Hook-block stalls the clean subset

- pre-commit rejects one path (context-pollution, tilde, policy)

- rest of the staged tree was fine

- drip: hook reports offender via `GITTY_HOLDBACK`; one retry lands the rest; hold with a specific reason

### ❌ Append ledger false conflicts

- two hosts append different `.ndjson` / `.jsonl` lines

- git sees one slot, two lines -> conflict

- nothing was edited; both lines should keep

<br/>

## Options

<table>
<thead>
<tr>
<th align="left">Bin</th>
<th align="left">Job</th>
<th align="left">When</th>
</tr>
</thead>
<tbody>
<tr>
<td align="left"><code>gitty</code></td>
<td align="left">drip + holdback -> commit -> push</td>
<td align="left">default backup</td>
</tr>
<tr>
<td align="left"><code>gittylfs</code></td>
<td align="left">same + LFS track</td>
<td align="left">big binaries</td>
</tr>
<tr>
<td align="left"><code>gittyembedded</code></td>
<td align="left">submodules then parent</td>
<td align="left">dirty nested repos</td>
</tr>
<tr>
<td align="left"><code>gittyhealth</code></td>
<td align="left">report only</td>
<td align="left">inspect / mid-op</td>
</tr>
<tr>
<td align="left"><code>gittysnap</code></td>
<td align="left">snap -> merge -> abort clean</td>
<td align="left">solo multi-machine</td>
</tr>
<tr>
<td align="left"><code>gittyplunger</code></td>
<td align="left">trap -> rebuild unpushed range -> hold clog</td>
<td align="left">buried oversized blobs</td>
</tr>
<tr>
<td align="left"><code>gittyunion</code></td>
<td align="left">NDJSON union driver</td>
<td align="left">append ledgers</td>
</tr>
</tbody>
</table>

Separate bins. Same package. Plain `gitty` != `gittysnap`.

<br/>

## Setup

```bash
# scoped package; same bin names
npm i -g @vd7/gitty
```

Optional resolvers (missing file -> empty allowlist -> drip/park, no auto-resolve):

```yaml
per_host:
  paths:
    - registry/system-resource/manifest.json
  globs:
    - snapshots/$(hostname)/**
semantic_union:
  globs:
    - "**/*.ndjson"
    - "**/*.jsonl"
  key_field: ts
```

<br/>

## Usage

| path | do this | get this |
|---|---|---|
| A | `gitty` | drip + holdback checkpoint on remote |
| B | `gittysnap` | snapshot-first solo sync |
| C | `gittyunion install` | NDJSON union merge driver |
| D | `gitty-dispatch` | config-driven Git operation routing |
| E | `gittyplunger scan` | inspect oversized blobs buried in unpushed history |
| F | `gitty install-hooks` | always-on file-attrs (`uchg`+owner) 1:1 sync + optional `--with` mutators |

### Path A · `gitty`

```bash
# land whatever can land; hold blockers; park only if nothing can
gitty "checkpoint" "$HOME/Documents/a/gitty"
gitty -v
```

`GITTY_PARTIAL=1` default. Park-only: `GITTY_PARTIAL=0`. Bulldoze: `GITTY_FORCE=1`.

Each run is one atomic snapshot (`git add -A` → one commit). Opt-in commit
wall-clock: `GITTY_COMMIT_TIMEOUT_SEC` (default `0` = unlimited). On timeout,
Gitty kills the commit/hook process tree, keeps the index, exits nonzero, and
does not push. `GITTY_COMMIT_BUDGET_SEC` is a compatibility alias.
`GITTY_CHUNK_PATHS` is deprecated and ignored. Detail:
[`docs/partial-commit`](docs/partial-commit%2Emd#atomic-snapshots-and-commit-timeout).

Integration preserves configured Git clean/smudge filters. If Git's internal
merge snapshot fails on a filtered worktree, gitty computes the clean merge
tree from Git objects, runs merge hooks against that tree, and restores only
incoming paths after proving they do not overlap local worktree changes.

Holdback reasons:

- optional `.gitty/holdback-reasons.json` or `GITTY_HOLDBACK_CATALOG`

- maps hook stderr → stable `[CODE] reason`

- missing catalog → offender stderr (never mute constant)

Stale remote tip: autoheal fetch+rebase unless `GITTY_NO_STALE_BASE_HEAL=1`.

### Path B · `gittysnap`

```bash
# both hosts on remote first; rc=2 on conflict; worktree clean
gittysnap
```

### Path C · `gittyunion`

```bash
# union + dedupe + stable-sort for .ndjson / .jsonl
gittyunion install
```

### Path D · `gitty-dispatch`

```bash
gitty-dispatch --config /absolute/path/dispatch.json --require-match -- push origin main
```

Configuration supplies policy; the binary supplies exact dispatch:

```json
{
  "dispatch": {"version": 1, "real_git": "/usr/bin/git"},
  "guarded_repos": [{
    "match": {"remote_urls": ["https://example.invalid/team/repo.git"]},
    "dispatch": {
      "mode": "redirect",
      "intercept_ops": ["push"],
      "passthrough_ops": ["status", "log", "diff"],
      "driver_argv": ["/absolute/path/sync-driver", "{repo_root}", "{operation}"],
      "authorized_ancestor": "/absolute/path/sync-driver"
    }
  }]
}
```

### Path E · `gittyplunger`

```bash
gittyplunger scan
gittyplunger plunge --yes
```

`scan` is read-only. `plunge` repairs only a linear local-only range, preserves
the original tip under `refs/gitty/plunger/traps/`, and leaves clog bytes local.
Plain `gitty` runs this repair automatically before push.

The driver runs when an intercepted operation has no exact canonical driver in
its process ancestry. Descendant Git calls pass through. Environment markers,
substrings, basenames, and shell evaluation never authorize a request. Rules,
driver paths, and intercepted operations remain consumer-owned configuration.
Driver paths may be absolute or start with `{config_dir}/`; both are
canonicalized before comparison. Use the standalone `{git_args}` element when a
driver needs the original Git argument vector. Git, Zsh, and jq are required.
Linux supports whitespace in driver paths; macOS ancestry verification fails
closed for such paths because `ps` does not expose exact argument boundaries.
Matched repositories are default-deny: every literal Git operation belongs in
either `intercept_ops` or `passthrough_ops`. Configuration and configured
executables are trusted inputs; process ancestry prevents accidental or agentic
route-around, not attacks by another process already running as the same user.

### Path F · `gitty install-hooks` / file-attrs

```bash
# once per clone — installs runners + always-on uchg 1:1 sync
gitty install-hooks
chflags uchg path/you/want/locked   # next commit writes .gitty/file-attrs.json
gitty apply-flags                   # reconcile now (also post-checkout / post-merge)
```

Git does not store `chflags`. Pre-commit syncs tracked `uchg` into
`.gitty/file-attrs.json` (`flags` + optional `owner`/`group`); checkout/pull applies that list back. Optional
`--with em-dashes,health-check,…` adds mutators. Full detail:
[`docs/file-attrs`](docs/file-attrs%2Emd) (GitHub; not in the npm tarball). Legacy name: [`docs/file-flags`](docs/file-flags%2Emd).

## Output

| signal | meaning |
|---|---|
| partial integrate | resolved subset committed; held paths stay local |
| holdback | oversized / submodule / push-reject / hook-reject / pre-push script-crash left unstaged |
| `[CODE] reason` | catalog match for pre-commit reject (else offender stderr line) |
| drip retry | hook emitted `GITTY_HOLDBACK` records; one aggregate unstage; one bounded commit retry |
| timeout | `GITTY_COMMIT_TIMEOUT_SEC` hit; commit/hook tree killed; index preserved; no push |
| plunge | oversized blob was buried in local-only history; original tip trapped, clean range rebuilt |
| park | nothing could land; `bak/pending-merge-*` + `remote-snapshot-*` |
| merge error | original Git diagnostic; exit 2; no conflict parking |

Local branch stays put on park. Nothing lost.

Other merge or merge-commit failures stop with exit 2 rather than masquerading
as parked conflicts. Any in-progress merge is left in place for manual recovery.

## Gotchas

| problem | fix | stability | why |
|---|---|---|---|
| one unresolvable file parks whole merge | drip (`GITTY_PARTIAL=1`): commit resolved subset | stable | backup as much as possible |
| stuck / slow pre-commit hooks | `GITTY_COMMIT_TIMEOUT_SEC=N` (opt-in; default unlimited) | stable | kill commit tree; keep index; no push |
| oversized path blocks push | leave `GITTY_PARTIAL=1` | stable | hold back; push the rest |
| oversized blob is buried in older unpushed commits | `gittyplunger scan`; plain `gitty` auto-plunges linear ranges | stable | trap original tip; rebuild only local-only history |
| pre-commit rejects one staged path | hook emits `GITTY_HOLDBACK` records; one aggregate retry holds offenders | stable | clean subset still lands; opaque hooks halt without scan |
| mute `pre-commit hook rejection` reason | `.gitty/holdback-reasons.json` or `GITTY_HOLDBACK_CATALOG` | stable | stable `[CODE]` + fix hint |
| remote ahead / stale-base guard | leave autoheal on; `GITTY_NO_STALE_BASE_HEAL=1` to skip | stable | fetch+rebase then retry |
| N-commit rebase replays same conflict N times | `merge --ff-only` then `--no-ff` once | stable | one merge, one conflict set |
| per-host artifact conflicts every sync | `.gitty/additive-resolvers.yaml` `per_host` | stable | ours on that host; `--no-ff` keeps both parents |
| `.ndjson` append conflict | `semantic_union` or `gittyunion install` | stable | union + dedupe + stable-sort |
| fresh clone drops union driver | re-run `gittyunion install` | stable | attrs alone insufficient |
| want `uchg` restored across clones | `gitty install-hooks`; `chflags uchg` paths; commit (pre-commit syncs inventory) | stable | 1:1 worktree <-> `.gitty/file-attrs.json`; apply on checkout/pull |
| nothing can land | park `bak/pending-merge-*` | stable | first-class ref; nothing lost; non-fatal |
| foreign-owned `.git` (old `sudo git`) | `sudo chown -R "$(whoami)" .git` | stable | fail-fast; `GITTY_SKIP_PERM_CHECK=1` opt out |

## Regression tests

`npm run test:integrate` (also included in `npm test`) requires Git, zsh, and
git-crypt. It exercises integration using disposable local repositories and
local remotes only.

## Docs

| Doc | Topic |
|---|---|
| [`docs/README`](docs/README%2Emd) | index |
| [`docs/commands`](docs/commands%2Emd) | all bins |
| [`docs/gittysnap`](docs/gittysnap%2Emd) | snapshot-first sync |
| [`docs/gittyplunger`](docs/gittyplunger%2Emd) | buried oversized-blob repair |
| [`docs/gittyunion`](docs/gittyunion%2Emd) | NDJSON union driver |
| [`docs/partial-commit`](docs/partial-commit%2Emd) | holdback + drip + atomic timeout |
| [`docs/environment`](docs/environment%2Emd) | env |
| [`docs/hooks`](docs/hooks%2Emd) | repo hooks |
| [`docs/file-attrs`](docs/file-attrs%2Emd) | `uchg`+owner 1:1 sync (`install-hooks`) |
| [`docs/file-flags`](docs/file-flags%2Emd) | renamed → file-attrs |

npm tarball = `bin/` + `README` only. `docs/` is GitHub.

## Contact

<a href="https://vd7.io"><img
src="https://res.cloudinary.com/ddyc1es5v/image/upload/v1773910810/readme-badges/readme-badge-vd7.png?v=1791347981" height="40"
alt="vd7.io"
/></a>
&nbsp;
<a href="https://x.com/vdutts7"><img
src="https://res.cloudinary.com/ddyc1es5v/image/upload/v1773910817/readme-badges/readme-badge-x.png?v=1791347981" height="40"
alt="/vdutts7"
/></a>

[github-badge]: https://img.shields.io/badge/gitty-000000?style=for-the-badge&logo=github&logoColor=white
[github-url]: https://github.com/vdutts7/gitty
[npm]: https://img.shields.io/badge/npm-@vd7/gitty-CB3837?style=for-the-badge&logo=npm
[npm-url]: https://www.npmjs.com/package/@vd7/gitty
