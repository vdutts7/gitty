# gitty docs

[@vd7/gitty](https://www.npmjs.com/package/@vd7/gitty)

| Doc | Covers |
|---|---|
| [commands.md](commands.md) | all bins |
| [gittysnap.md](gittysnap.md) | snapshot-first multi-machine sync |
| [gittyplunger.md](gittyplunger.md) | buried oversized-blob repair |
| [gittyunion.md](gittyunion.md) | NDJSON/JSONL union merge driver |
| [partial-commit.md](partial-commit.md) | holdback, drip-through, atomic timeout, buried-clog repair |
| [environment.md](environment.md) | env vars |
| [hooks.md](hooks.md) | `.hooks/` vs npm-only |
| [file-flags.md](file-flags.md) | `uchg` 1:1 sync via `install-hooks` |

## Quick start

```bash
npm i -g @vd7/gitty
gitty "checkpoint" /absolute/path/to/repo
```

## Which bin

| Situation | Command |
|---|---|
| Normal checkpoint | `gitty` |
| Bound stuck commit hooks | `gitty` + `GITTY_COMMIT_TIMEOUT_SEC` |
| Large binaries | `gittylfs` |
| Dirty submodules | `gittyembedded` |
| Inspect only | `gittyhealth` |
| Oversized blobs buried in unpushed history | `gittyplunger` |
| Solo laptop↔desktop | `gittysnap` |
| Append-only `.ndjson`/`.jsonl` | `gittyunion install` |
