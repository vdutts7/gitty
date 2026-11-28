#!/usr/bin/env zsh
# One command: git add, commit, force push. Run from any directory
# Part of @vd7/gitty - https://github.com/vdutts7/gitty

setopt errexit pipefail

# install-hooks subcommand: forward to bin/init-hooks.sh (v0.6.19+)
if [[ "${1:-}" == "install-hooks" ]]; then
  shift
  _bin_dir="${0:A:h}"
  _init="$_bin_dir/init-hooks.sh"
  if [[ ! -f "$_init" && -n "${GITTY:-}" ]]; then
    _init="$GITTY/bin/init-hooks.sh"
  fi
  [[ -f "$_init" ]] || { print -u2 "init-hooks.sh missing (set GITTY or run from package bin/)"; exit 1; }
  exec bash "$_init" "$@"
fi

# apply-flags|apply-attrs: restore Darwin attrs (chflags+owner) from .gitty/file-attrs.json
if [[ "${1:-}" == "apply-flags" || "${1:-}" == "apply-attrs" ]]; then
  shift
  _bin_dir="${0:A:h}"
  _af="$_bin_dir/hooks-lib/apply-file-attrs.sh"
  if [[ ! -f "$_af" && -n "${GITTY:-}" ]]; then
    _af="$GITTY/bin/hooks-lib/apply-file-attrs.sh"
  fi
  [[ -f "$_af" ]] || { print -u2 "apply-file-attrs.sh missing (set GITTY or run from package bin/)"; exit 1; }
  exec bash "$_af" "$@"
fi


typeset -r _GITTY_ROOT="${0:A:h:h}"

# Preserve CLI env overrides across optional GITTY_ENV source
_gitty_partial_cli=${GITTY_PARTIAL-}
_gitty_max_cli=${GITTY_MAX_FILE_BYTES-}
_gitty_plunger_cli=${GITTY_PLUNGER-}

# ---------- Load environment (opt-in via GITTY_ENV only) ----------
if [[ -n "${GITTY_ENV:-}" && -f "$GITTY_ENV" ]]; then
  # shellcheck source=/dev/null
  source "$GITTY_ENV"
fi

[[ -n "$_gitty_partial_cli" ]] && GITTY_PARTIAL="$_gitty_partial_cli"
[[ -n "$_gitty_max_cli" ]] && GITTY_MAX_FILE_BYTES="$_gitty_max_cli"
[[ -n "$_gitty_plunger_cli" ]] && GITTY_PLUNGER="$_gitty_plunger_cli"
GITTY_PARTIAL=${GITTY_PARTIAL:-1}
GITTY_PLUNGER=${GITTY_PLUNGER:-1}
# Path-batch commits (0 = single add -A commit). Budget 0 = no wall-clock cap.
GITTY_CHUNK_PATHS=${GITTY_CHUNK_PATHS:-80}
GITTY_COMMIT_BUDGET_SEC=${GITTY_COMMIT_BUDGET_SEC:-90}

# ---------- Cleanup handler ----------
cleanup() {
  local exit_code=$?
  mkdir -p /tmp/_deleteme
  setopt localoptions nullglob
  local tmp_files=(/tmp/script_$$_*)
  [[ ${#tmp_files[@]} -gt 0 ]] && mv "${tmp_files[@]}" /tmp/_deleteme/ 2>/dev/null || true
  exit $exit_code
}
trap cleanup EXIT SIGTERM SIGINT SIGHUP

# ---------- Partial commit/push: hold back offenders, proceed with the rest ----------
typeset -a gitty_held_paths=()
typeset -a gitty_held_reasons=()
typeset -a _gitty_staged_snapshot=()
typeset -a GITTY_GIT=(git -c core.quotePath=false)

gitty_read_staged_paths() {
  _gitty_staged_snapshot=()
  local p
  while IFS= read -r -d '' p; do
    [[ -n "$p" ]] && _gitty_staged_snapshot+=("$p")
  done < <("${GITTY_GIT[@]}" diff --cached --name-only -z 2>/dev/null || true)
}

gitty_refresh_staged_snapshot() { gitty_read_staged_paths; }

# ---------- Banned operations gate (godelify: gitty-destructive-op-ban, exit 96) ----------
# Runtime interception, not prose. shim-as-a-log on violation.
gitty_assert_no_banned_op() {
  local cmd="$1"
  case "$cmd" in
    *stash*)
      printf '🔴 gitty: git stash is banned (exit 96)\n  run: git reset HEAD -- <path>  (unstage) or gitty_safe_snapshot (backup)\n' >&2
      return 96 ;;
    *rebase*)
      printf '🔴 gitty: git rebase is banned (exit 96)\n  run: gitty uses merge-only sync via gitty_additive_integrate\n' >&2
      return 96 ;;
    *reset*--hard*)
      printf '🔴 gitty: git reset --hard is banned (exit 96)\n  run: git checkout -- <path>  (per-file) or gitty_safe_snapshot + manual fix\n' >&2
      return 96 ;;
  esac
  return 0
}

# ---------- Additive sync (merge-only integrate) ----------
# Sync := additive_git_integrate(origin/$branch). One primitive replaces the
# prior rebase + drip + autoheal + WIP-snapshot machinery. Conflicts route through
# permitted_additive_resolvers (config-driven) or park on a first-class ref.

# 0 = clean, 1 = conflict/unmerged markers present
gitty_working_tree_has_conflict() {
  local unmerged
  unmerged=$(git ls-files -u 2>/dev/null | head -c1)
  [[ -n "$unmerged" ]] && return 0
  # `git diff --check` reports leftover conflict markers (rc=2) and whitespace
  # errors (rc=1). Only conflict markers should trip this guard, so scan output
  # rather than trust rc alone. Do NOT combine with --quiet: --quiet short-
  # circuits on the first diff regardless of --check.
  local check_out
  check_out=$(git -c color.ui=never diff --check 2>/dev/null; git -c color.ui=never diff --cached --check 2>/dev/null)
  [[ "$check_out" == *"conflict marker"* ]] && return 0
  return 1
}

# 0 = a merge/rebase/cherry-pick is mid-flight, 1 = none
gitty_rebase_in_progress() {
  local gd
  gd=$(git rev-parse --git-dir 2>/dev/null) || return 1
  [[ -d "$gd/rebase-merge" ]] && return 0
  [[ -d "$gd/rebase-apply" ]] && return 0
  [[ -f "$gd/MERGE_HEAD" ]]  && return 0
  [[ -f "$gd/CHERRY_PICK_HEAD" ]] && return 0
  return 1
}

# Merge-state commit: structurally proves MERGE_HEAD exists before bypassing
# stale-base guard. Gate is filesystem state (outside agent decision plane),
# not an env var the agent can set. shim-as-a-log on violation.
gitty_merge_commit() {
  local gd
  gd=$(git rev-parse --git-dir 2>/dev/null) || return 1
  if [[ ! -f "$gd/MERGE_HEAD" ]]; then
    printf '🔴 gitty: merge commit attempted outside merge state (exit 95)\n  run: use gitty_additive_integrate, not manual merge commit\n' >&2
    return 1
  fi
  SKIP_STALE_BASE=1 git commit "$@"
}

# Snapshot HEAD onto a first-class ref (safe_snapshot). Durable,
# pushable, gc-safe. NEVER git stash.
gitty_safe_snapshot() {
  local kind="${1:-integrate}"
  local snap="bak/${kind}-$(date -u +%Y%m%dT%H%M%SZ)"
  git branch "$snap" HEAD 2>/dev/null || true
  git push origin "$snap" 2>/dev/null || echo "🔴 - Failed to push snapshot $snap to remote" >&2
  echo "🟡 - Safe snapshot: $snap"
}

# Load $ROOT/.gitty/additive-resolvers.yaml (tolerant, zsh-native line parser).
typeset -a _gitty_resolver_per_host_paths=()
typeset -a _gitty_resolver_per_host_globs=()
typeset -a _gitty_resolver_union_globs=()
typeset _gitty_resolver_union_key="ts"

gitty_load_additive_resolvers() {
  _gitty_resolver_per_host_paths=()
  _gitty_resolver_per_host_globs=()
  _gitty_resolver_union_globs=()
  _gitty_resolver_union_key="ts"
  local cfg="${1:-.gitty/additive-resolvers.yaml}"
  [[ -f "$cfg" ]] || return 0
  local section="" sublist="" line val
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// }" ]] && continue
    if [[ "$line" == per_host:* ]]; then section="per_host"; sublist=""; continue; fi
    if [[ "$line" == semantic_union:* ]]; then section="union"; sublist=""; continue; fi
    if [[ "$line" =~ ^[[:space:]]+paths:[[:space:]]*$ ]]; then sublist="paths"; continue; fi
    if [[ "$line" =~ ^[[:space:]]+globs:[[:space:]]*$ ]]; then sublist="globs"; continue; fi
    if [[ "$line" =~ ^[[:space:]]+key_field:[[:space:]]* ]]; then
      val="${line#*key_field:}"; val="${val//[[:space:]]/}"; val="${val//\"/}"; val="${val//\'/}"
      _gitty_resolver_union_key="$val"
      continue
    fi
    if [[ "$line" == *-\ * ]]; then
      val="${line#*- }"; val="${val## }"; val="${val%% }"; val="${val//\"/}"; val="${val//\'/}"
      case "$section:$sublist" in
        per_host:paths) _gitty_resolver_per_host_paths+=("$val") ;;
        per_host:globs) _gitty_resolver_per_host_globs+=("$val") ;;
        union:globs)    _gitty_resolver_union_globs+=("$val") ;;
      esac
    fi
  done < "$cfg"
}

gitty_match_per_host() {
  local p="$1" entry
  for entry in "${_gitty_resolver_per_host_paths[@]}"; do
    [[ "$p" == "$entry" ]] && return 0
  done
  for entry in "${_gitty_resolver_per_host_globs[@]}"; do
    [[ "$p" == ${~entry} ]] && return 0
  done
  return 1
}

gitty_match_union() {
  local p="$1" entry
  for entry in "${_gitty_resolver_union_globs[@]}"; do
    [[ "$p" == ${~entry} ]] && return 0
  done
  return 1
}

# Apply permitted_additive_resolvers to unmerged paths in an in-flight merge.
# per_host_byte_authoritative -> checkout --ours + add
# semantic_union -> union + dedupe + stable-sort by key_field
# Returns 0 iff every unmerged path resolved (index fully staged).
gitty_apply_additive_resolvers() {
  local audit=/tmp/gitty-resolver-audit-$$.log; : >"$audit"
  local -a unmerged=()
  local p ours theirs
  while IFS= read -r p; do [[ -n "$p" ]] && unmerged+=("$p"); done \
    < <(git diff --name-only --diff-filter=U 2>/dev/null)
  (( ${#unmerged[@]} == 0 )) && return 0
  local -a unresolved=()
  for p in "${unmerged[@]}"; do
    ours=$(git rev-parse ":2:$p" 2>/dev/null || echo -)
    theirs=$(git rev-parse ":3:$p" 2>/dev/null || echo -)
    if gitty_match_per_host "$p"; then
      if git checkout --ours -- "$p" 2>/dev/null && git add -- "$p" 2>/dev/null; then
        print -r -- "per_host_byte_authoritative $p ours=$ours theirs=$theirs" >>"$audit"
        continue
      fi
      unresolved+=("$p"); continue
    fi
    if gitty_match_union "$p" && command -v python3 >/dev/null 2>&1; then
      local out_blob=/tmp/gitty-out-$$.$RANDOM ours_blob=/tmp/gitty-ours-$$.$RANDOM theirs_blob=/tmp/gitty-theirs-$$.$RANDOM
      git show ":2:$p" >"$ours_blob" 2>/dev/null || : >"$ours_blob"
      git show ":3:$p" >"$theirs_blob" 2>/dev/null || : >"$theirs_blob"
      if python3 - "$_gitty_resolver_union_key" "$ours_blob" "$theirs_blob" "$out_blob" <<'PYEOF'
import json, sys
key, ours, theirs, out = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
seen=set(); rows=[]
for src in (ours, theirs):
    try: fh=open(src)
    except OSError: continue
    for line in fh:
        if not line.strip() or line in seen: continue
        seen.add(line)
        try: k=json.loads(line).get(key)
        except Exception: k=None
        rows.append((k if k is not None else "", len(rows), line))
rows.sort(key=lambda r:(str(r[0]), r[1]))
with open(out,"w") as f:
    for _,_,line in rows: f.write(line if line.endswith("\n") else line+"\n")
PYEOF
      then
        mv "$out_blob" "$p" 2>/dev/null && git add -- "$p" 2>/dev/null
        rm -f "$ours_blob" "$theirs_blob"
        print -r -- "semantic_union $p ours=$ours theirs=$theirs key=$_gitty_resolver_union_key" >>"$audit"
        continue
      fi
      rm -f "$out_blob" "$ours_blob" "$theirs_blob"
    fi
    unresolved+=("$p")
  done
  if (( ${#unresolved[@]} > 0 )); then
    for p in "${unresolved[@]}"; do
      gitty_record_held "$p" "unresolved conflict (no matching additive resolver)"
    done
    return 1
  fi
  return 0
}

# Park an unresolvable conflict on first-class refs, abort the merge, and
# return the branch untouched. NEVER stash. Zero data loss, non-fatal.
gitty_park_conflict() {
  local target_sha="$1"
  git merge --abort 2>/dev/null || true
  local ts snap_local snap_remote
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  snap_local="bak/pending-merge-$ts"
  snap_remote="remote-snapshot/$ts"
  git branch "$snap_local" HEAD 2>/dev/null || true
  git branch "$snap_remote" "$target_sha" 2>/dev/null || true
  git push origin "$snap_local" "$snap_remote" 2>/dev/null || true
  echo "🟡 - Conflict parked: $snap_local (local HEAD) + $snap_remote ($target_sha)"
  echo "     Resolve manually; local branch untouched; nothing lost."
}

gitty_merge_without_internal_stash() {
  local target_sha="$1" target_ref="$2" msg="$3"
  local head_before merge_output tree merge_commit gd msg_file tmp_index
  local -a changed_paths=()
  head_before=$(git rev-parse HEAD) || return 2
  merge_output=$(git merge-tree --write-tree --messages "$head_before" "$target_sha" 2>&1)
  local merge_tree_rc=$?
  if (( merge_tree_rc == 1 )); then
    return 1
  elif (( merge_tree_rc != 0 )); then
    print -r -- "$merge_output" >&2
    return 2
  fi
  tree="${merge_output%%$'\n'*}"
  git cat-file -e "$tree^{tree}" 2>/dev/null || {
    print -u2 "🔴 - Additive integrate fallback did not produce a tree."
    print -r -- "$merge_output" >&2
    return 2
  }
  while IFS= read -r -d '' p; do changed_paths+=("$p"); done \
    < <(git diff --name-only -z "$head_before" "$tree")
  local p
  for p in "${changed_paths[@]}"; do
    if ! git diff --quiet -- "$p" \
       || ! git diff --cached --quiet HEAD -- "$p"; then
      print -u2 "🔴 - Additive integrate fallback blocked by local changes: $p"
      return 2
    fi
  done
  gd=$(git rev-parse --git-dir) || return 2
  msg_file=$(mktemp "${TMPDIR:-/tmp}/gitty-merge-msg.XXXXXX")
  tmp_index=$(mktemp "${TMPDIR:-/tmp}/gitty-merge-index.XXXXXX")
  rm -f "$tmp_index"
  print -r -- "Merge $target_ref

$msg" >"$msg_file"
  GIT_INDEX_FILE="$tmp_index" git read-tree "$tree" || {
    rm -f "$msg_file" "$tmp_index"
    return 2
  }
  GIT_INDEX_FILE="$tmp_index" git hook run --ignore-missing pre-merge-commit || {
    rm -f "$msg_file" "$tmp_index"
    return 2
  }
  GIT_INDEX_FILE="$tmp_index" git hook run --ignore-missing commit-msg -- "$msg_file" || {
    rm -f "$msg_file" "$tmp_index"
    return 2
  }
  merge_commit=$(git commit-tree "$tree" -p "$head_before" -p "$target_sha" <"$msg_file") || {
    rm -f "$msg_file" "$tmp_index"
    return 2
  }
  rm -f "$msg_file" "$tmp_index"
  # Feed pathspecs via NUL stdin, never argv: a large integrate (tens of
  # thousands of changed paths) overflows ARG_MAX and aborts with E2BIG
  # ("argument list too long: git"). changed_paths was read NUL-safe above,
  # so --pathspec-file-nul round-trips any path byte-for-byte.
  if (( ${#changed_paths[@]} > 0 )); then
    printf '%s\0' "${changed_paths[@]}" \
      | git restore --source="$merge_commit" --staged --worktree \
          --pathspec-from-file=- --pathspec-file-nul || return 2
  fi
  if ! git update-ref -m "merge $target_ref" HEAD "$merge_commit" "$head_before"; then
    if (( ${#changed_paths[@]} > 0 )); then
      printf '%s\0' "${changed_paths[@]}" \
        | git restore --source="$head_before" --staged --worktree \
            --pathspec-from-file=- --pathspec-file-nul || true
    fi
    return 2
  fi
  git update-ref ORIG_HEAD "$head_before" || true
  git hook run --ignore-missing post-merge -- 0 || true
  echo "🟢 - Additive integrate: merged without Git internal stash [$head_before -> $merge_commit]"
  return 0
}

# Unlock / re-apply .gitty/file-attrs.json around worktree mutators (uchg blocks checkout).
gitty_file_flags_unlock() {
  local script="${_GITTY_ROOT}/bin/hooks-lib/apply-file-attrs.sh"
  local root="${root_dir:-$PWD}"
  [[ -x "$script" && -f "$root/.gitty/file-attrs.json" ]] || return 0
  bash "$script" --repo "$root" --unlock --quiet
}
gitty_file_flags_apply() {
  local script="${_GITTY_ROOT}/bin/hooks-lib/apply-file-attrs.sh"
  local root="${root_dir:-$PWD}"
  [[ -x "$script" && -f "$root/.gitty/file-attrs.json" ]] || return 0
  bash "$script" --repo "$root" --apply --quiet \
    || echo "🟡 - file-attrs apply failed (worktree updated; re-run: gitty apply-flags|apply-attrs)" >&2
}

# additive_git_integrate: doctrinal sync of origin/$branch into HEAD.
# Returns 0 = merged (or already present), 1 = parked conflict, 2 = merge error.
gitty_additive_integrate() {
  local branch="$1" msg="$2"
  local target_ref="origin/$branch"
  local target_sha head_before head_after base
  target_sha=$(git rev-parse --verify "${target_ref}^{commit}" 2>/dev/null) || return 0
  head_before=$(git rev-parse HEAD 2>/dev/null)
  if git merge-base --is-ancestor "$target_sha" HEAD 2>/dev/null; then
    return 0
  fi
  # uchg inventory would block merge; clear then re-apply on success
  gitty_file_flags_unlock || true
  # Prefer ff-only: no merge commit, preserves dirty index (disjoint files),
  # and matches the stale-base hook's own prescribed fix.
  # Keep filters active so decrypted worktree files compare correctly to the index.
  if git merge --ff-only --no-edit "$target_sha" >/dev/null 2>&1; then
    head_after=$(git rev-parse HEAD 2>/dev/null)
    echo "🟢 - Additive integrate (ff): $target_ref ($target_sha) [$head_before -> $head_after]"
    gitty_file_flags_apply
    return 0
  fi
  gitty_safe_snapshot "pre-integrate"
  local merge_output
  if merge_output=$(git merge --no-ff --no-edit "$target_sha" 2>&1); then
    head_after=$(git rev-parse HEAD 2>/dev/null)
    echo "🟢 - Additive integrate: merged $target_ref ($target_sha) [$head_before -> $head_after]"
    gitty_file_flags_apply
    return 0
  fi
  if [[ "$merge_output" == *"stash failed"* ]] \
     && ! git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    gitty_merge_without_internal_stash "$target_sha" "$target_ref" "$msg"
    local fallback_rc=$?
    if (( fallback_rc == 0 )); then
      gitty_file_flags_apply
      return 0
    elif (( fallback_rc == 1 )); then
      gitty_park_conflict "$target_sha"
      return 1
    fi
    echo "🔴 - Additive integrate fallback failed for $target_ref." >&2
    return 2
  fi
  if ! git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 \
     || [[ -z "$(git ls-files -u)" ]]; then
    echo "🔴 - Additive integrate failed for $target_ref; stopping without parking." >&2
    print -r -- "$merge_output" >&2
    return 2
  fi
  gitty_load_additive_resolvers "$root_dir/.gitty/additive-resolvers.yaml"
  local resolver_rc
  gitty_apply_additive_resolvers
  resolver_rc=$?
  local audit_body
  audit_body=$(cat /tmp/gitty-resolver-audit-$$.log 2>/dev/null || true)

  if (( resolver_rc == 0 )); then
    # All conflicts resolved - commit the merge
    if merge_output=$(gitty_merge_commit --no-edit -m "$msg

additive-git: permitted_additive_resolvers
$audit_body" 2>&1); then
      head_after=$(git rev-parse HEAD 2>/dev/null)
      echo "🟢 - Additive integrate: merged via resolvers [$head_before -> $head_after]"
      rm -f /tmp/gitty-resolver-audit-$$.log
      gitty_file_flags_apply
      return 0
    fi
  elif [[ "${GITTY_PARTIAL:-1}" == "1" ]]; then
    # Partial resolution: some paths resolved, others held back.
    # Check if any staged (resolved) paths exist beyond the unresolved ones.
    local -a still_unmerged=()
    local p
    while IFS= read -r p; do [[ -n "$p" ]] && still_unmerged+=("$p"); done \
      < <(git diff --name-only --diff-filter=U 2>/dev/null)
    if (( ${#still_unmerged[@]} > 0 )); then
      # Unstage unresolved conflict paths, checkout --ours to clear markers,
      # then re-add as-is so the merge can commit the resolved subset.
      for p in "${still_unmerged[@]}"; do
        git checkout --ours -- "$p" 2>/dev/null || true
        git add -- "$p" 2>/dev/null || true
      done
      if merge_output=$(gitty_merge_commit --no-edit -m "$msg

additive-git: partial drip-through (${#still_unmerged[@]} path(s) held back)
$audit_body" 2>&1); then
        head_after=$(git rev-parse HEAD 2>/dev/null)
        echo "🟢 - Additive integrate (partial): merged resolved subset [$head_before -> $head_after]"
        echo "🟡 - ${#still_unmerged[@]} path(s) held back - resolve manually on next commit"
        rm -f /tmp/gitty-resolver-audit-$$.log
        gitty_file_flags_apply
        return 0
      fi
    fi
  fi

  rm -f /tmp/gitty-resolver-audit-$$.log
  if [[ -z "$(git ls-files -u)" ]]; then
    echo "🔴 - Additive integrate failed for $target_ref; stopping without parking." >&2
    print -r -- "$merge_output" >&2
    return 2
  fi
  gitty_park_conflict "$target_sha"
  return 1
}

gitty_path_canonical() {
  local p="$1"
  command -v python3 >/dev/null 2>&1 || { print -r -- "$p"; return 0 }
  python3 -c 'import sys, unicodedata; print(unicodedata.normalize("NFKC", sys.argv[1]))' "$p"
}

gitty_path_from_display() {
  local p="$1"
  p="${p#\"}"; p="${p%\"}"
  print -r -- "$p"
}

gitty_path_match_staged() {
  local hint="$1" raw canon staged base
  raw=$(gitty_path_from_display "$hint")
  canon=$(gitty_path_canonical "$raw")
  for staged in "${_gitty_staged_snapshot[@]}"; do
    [[ "$(gitty_path_canonical "$staged")" == "$canon" ]] && { print -r -- "$staged"; return 0 }
  done
  base="${raw:t}"
  for staged in "${_gitty_staged_snapshot[@]}"; do
    [[ "${staged:t}" == "$base" ]] && { print -r -- "$staged"; return 0 }
  done
  [[ -n "$raw" ]] && { print -r -- "$raw"; return 0 }
  return 1
}

gitty_resolve_push_offender() {
  local output="$1" hint resolved
  hint=$(gitty_parse_push_offender "$output" 2>/dev/null || true)
  [[ -z "$hint" ]] && return 1
  gitty_refresh_staged_snapshot
  resolved=$(gitty_path_match_staged "$hint" 2>/dev/null || true)
  [[ -n "$resolved" ]] && { print -r -- "$resolved"; return 0 }
  return 1
}

gitty_record_held() {
  local path="$1" reason="$2"
  local existing
  for existing in "${gitty_held_paths[@]}"; do
    [[ "$existing" == "$path" ]] && return 0
  done
  gitty_held_paths+=("$path")
  gitty_held_reasons+=("$reason")
  echo "🔴 - $path - held back ($reason)"
}

gitty_file_size() {
  local file="$1"
  local size=0
  [[ -f "$file" ]] || { echo 0; return 0 }
  if [[ -x /usr/bin/stat ]]; then
    /usr/bin/stat -f%z "$file" 2>/dev/null && return 0
    /usr/bin/stat -c%s "$file" 2>/dev/null && return 0
  fi
  if command -v stat >/dev/null 2>&1; then
    stat -f%z "$file" 2>/dev/null && return 0
    stat -c%s "$file" 2>/dev/null && return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$file" 2>/dev/null && return 0
  fi
  echo 0
}

gitty_holdback_offenders() {
  [[ "${GITTY_PARTIAL:-1}" == 0 ]] && return 0

  setopt localoptions
  unsetopt errexit

  local -a held=()
  local -a reasons=()
  local path mode size max_bytes reason entry

  max_bytes=${GITTY_MAX_FILE_BYTES:-$((100 * 1024 * 1024))}

  [[ -n "${GITTY_DEBUG:-}" ]] && echo "🟡 - holdback scan (max=${max_bytes} bytes)" >&2

  local -a staged_paths=("${_gitty_staged_snapshot[@]}")
  [[ -n "${GITTY_DEBUG:-}" ]] && echo "🟡 - holdback staged: ${staged_paths[*]:-none}" >&2

  for path in "${staged_paths[@]}"; do
    [[ -z "$path" ]] && continue
    reason=""

    entry=$("${GITTY_GIT[@]}" ls-files -s -- "$path" 2>/dev/null || true)
    mode=${entry%% *}
    if [[ "$mode" == "160000" ]]; then
      reason="submodule (use gittyembedded)"
    elif [[ -f "$path" ]]; then
      size=$(gitty_file_size "$path")
      [[ -n "${GITTY_DEBUG:-}" ]] && echo "🟡 - holdback check $path size=$size" >&2
      if (( size > max_bytes )); then
        reason="exceeds push size limit (${size} bytes)"
      fi
    fi

    if [[ -n "$reason" ]]; then
      "${GITTY_GIT[@]}" reset HEAD -- "$path" 2>/dev/null || true
      held+=("$path")
      reasons+=("$reason")
    fi
  done

  if [[ ${#held[@]} -gt 0 ]]; then
    local i
    for i in {1..${#held[@]}}; do
      gitty_record_held "${held[$i]}" "${reasons[$i]}"
    done
    echo "🟡 - ${#held[@]} path(s) held back; proceeding with the rest"
    gitty_refresh_staged_snapshot
  fi
}

gitty_parse_push_offender() {
  local output="$1"
  local off_path

  off_path=$(printf '%s\n' "$output" | grep -oiE 'File [^[:space:]]+ is [0-9.]+ MB' | head -1 | awk '{print $2}')
  [[ -n "$off_path" ]] && { echo "$off_path"; return 0 }

  off_path=$(printf '%s\n' "$output" | grep -oiE 'remote: error: File [^[:space:]]+ is' | head -1 | awk '{print $4}')
  [[ -n "$off_path" ]] && { echo "$off_path"; return 0 }

  return 1
}

# Parse bash/zsh "path: line N:" / "path:N:" crash lines from pre-push stderr.
# Returns repo-relative path only when the file lives inside this worktree.
gitty_parse_hook_script_offender() {
  local output="$1"
  local root raw rel
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1

  raw=$(printf '%s\n' "$output" \
    | grep -oE '[^[:space:]"'"'"']+\.(sh|zsh|bash):[[:space:]]+line[[:space:]]+[0-9]+' \
    | head -1 \
    | sed -E 's/:[[:space:]]+line[[:space:]]+[0-9]+$//' ) || true
  if [[ -z "$raw" ]]; then
    raw=$(printf '%s\n' "$output" \
      | grep -oE '[^[:space:]"'"'"']+\.(sh|zsh|bash):[0-9]+:' \
      | head -1 \
      | sed -E 's/:[0-9]+:$//' ) || true
  fi
  [[ -z "$raw" ]] && return 1

  if [[ "$raw" == /* ]]; then
    case "$raw" in
      "$root"/*) rel="${raw#$root/}" ;;
      *) return 1 ;;
    esac
  else
    rel="${raw#./}"
  fi
  [[ -n "$rel" && -e "$root/$rel" ]] || return 1
  print -r -- "$rel"
  return 0
}

# Hold back a broken hook script that blocks every push: keep the broken bytes
# under .git/gitty-holdback/, restore HEAD's copy to the live path so subsequent
# hooks can run, leave the path unstaged so the recommit drops the bad change.
# NOTE: never name a local `path` — zsh ties path <-> PATH and clobbers $PATH.
gitty_holdback_hook_script() {
  local hb_path="$1" reason="${2:-pre-push hook script failure}"
  local root hold_dest hold_parent
  # Prefer the session root_dir (already cd'd); show-toplevel can flake after
  # soft-reset in some hookPath layouts.
  root="${root_dir:-}"
  [[ -n "$root" && -d "$root" ]] || root="$(pwd)"
  hold_dest="$root/.git/gitty-holdback/$hb_path"
  hold_parent="${hold_dest:h}"
  mkdir -p "$hold_parent"
  if [[ -f "$root/$hb_path" ]]; then
    cp -p "$root/$hb_path" "$hold_dest" 2>/dev/null || cp "$root/$hb_path" "$hold_dest"
  fi
  if git cat-file -e "HEAD:$hb_path" 2>/dev/null; then
    git checkout HEAD -- "$hb_path" 2>/dev/null || true
    git reset HEAD -- "$hb_path" 2>/dev/null || true
  else
    rm -f "$root/$hb_path"
    git reset HEAD -- "$hb_path" 2>/dev/null || true
  fi
  gitty_record_held "$hb_path" "$reason"
  echo "🟡 - restored prior $hb_path for live hooks; broken copy under .git/gitty-holdback/"
}

gitty_unstage_held_paths() {
  local p
  for p in "${gitty_held_paths[@]}"; do
    "${GITTY_GIT[@]}" reset HEAD -- "$p" 2>/dev/null || true
  done
}

gitty_commit_safe() {
  local msg="$1"
  gitty_unstage_held_paths
  git commit -m "$msg" 2>&1
}

gitty_holdback_path() {
  local path="$1" reason="$2"
  "${GITTY_GIT[@]}" reset HEAD -- "$path" 2>/dev/null || true
  gitty_record_held "$path" "$reason"
}

# Canonicalize a pre-commit hook rejection into a specific, stable holdback
# reason instead of the mute constant "pre-commit hook rejection".
# Catalog (optional): $GITTY_HOLDBACK_CATALOG or <repo>/.gitty/holdback-reasons.json.
#   rules[].match (regex) vs the raw hook stderr -> "[code] reason" with $1..$9
#   = capture groups (+ optional fix hint). No catalog / no match -> the most
#   specific offender stderr line + exit code (never a bare constant).
gitty_holdback_reason() {
  setopt localoptions
  unsetopt errexit
  local hb_path="$1" reject="$2"
  local catalog="${GITTY_HOLDBACK_CATALOG:-${root_dir:-$PWD}/.gitty/holdback-reasons.json}"
  local canon="" line ec

  if [[ -f "$catalog" ]] && command -v python3 >/dev/null 2>&1; then
    canon=$(GITTY_HB_PATH="$hb_path" GITTY_HB_REJECT="$reject" python3 - "$catalog" <<'PY' 2>/dev/null
import json, os, re, sys
try:
    cat = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
path = os.environ.get("GITTY_HB_PATH", "")
reject = os.environ.get("GITTY_HB_REJECT", "")
for rule in cat.get("rules", []):
    pat = rule.get("match")
    if not pat:
        continue
    try:
        m = re.search(pat, reject)
    except re.error:
        continue
    if not m:
        continue
    def _sub(mm):
        try:
            return m.group(int(mm.group(1))) or ""
        except Exception:
            return ""
    reason = re.sub(r"\$([1-9])", _sub, rule.get("reason", ""))
    out = f"[{rule.get('code', 'HOLD')}] {reason}".rstrip()
    fix = rule.get("fix", "")
    if fix:
        out += f" - {fix}"
    print(out)
    break
PY
)
    if [[ -n "$canon" ]]; then
      print -r -- "$canon"
      return 0
    fi
  fi

  # Fallback: the most specific stderr line we can find for this path.
  line=$(printf '%s\n' "$reject" | grep -F -- "$hb_path" 2>/dev/null | grep -iE 'error|exit|blocked|pollution|:[0-9]+' | head -1)
  [[ -z "$line" ]] && line=$(printf '%s\n' "$reject" | grep -iE 'exit [0-9]+|error|blocked' | head -1)
  line=$(printf '%s' "$line" | sed -E 's/^[^A-Za-z0-9]+//; s/[[:space:]]+/ /g; s/[[:space:]]*$//')
  ec=$(printf '%s\n' "$reject" | grep -oiE 'exit [0-9]+' | head -1 | grep -oE '[0-9]+')
  if [[ -n "$line" ]]; then
    [[ -n "$ec" && "$line" != *"$ec"* ]] && line="$line (exit $ec)"
    print -r -- "pre-commit: $line"
  elif [[ -n "$ec" ]]; then
    print -r -- "pre-commit hook rejection (exit $ec)"
  else
    print -r -- "pre-commit hook rejection"
  fi
}

gitty_report_partial() {
  local -a committed_paths=()
  local pushed_count=0
  local held_count=${#gitty_held_paths[@]}
  local i p

  if [[ "$committed" == true ]]; then
    while IFS= read -r -d '' p; do
      [[ -z "$p" ]] && continue
      committed_paths+=("$p")
    done < <("${GITTY_GIT[@]}" show --name-only --pretty=format: -z HEAD 2>/dev/null || true)
    pushed_count=${#committed_paths[@]}
  fi

  echo "── partial: commit/push ──"

  if [[ $pushed_count -gt 0 ]]; then
    for p in "${committed_paths[@]}"; do
      local is_held=false held_path
      for held_path in "${gitty_held_paths[@]}"; do
        [[ "$p" == "$held_path" ]] && is_held=true && break
      done
      [[ "$is_held" == true ]] && continue
      echo "🟢 - $p - committed and pushed"
    done
  elif [[ "$committed" == true ]]; then
    echo "🟢 - commit - committed and pushed"
    pushed_count=1
  elif [[ "$nothing_to_commit" == true && "$push_up_to_date" == true ]]; then
    echo "🟢 - remote - already up to date"
  elif [[ "$nothing_to_commit" == true ]]; then
    echo "🟢 - push - pending commits synced"
  fi

  if [[ $held_count -gt 0 ]]; then
    for i in {1..$held_count}; do
      echo "🔴 - ${gitty_held_paths[$i]} - not pushed (${gitty_held_reasons[$i]})"
    done
  fi

  if [[ $held_count -eq 0 && $pushed_count -gt 0 ]]; then
    echo "🟢 - all staged paths committed and pushed"
  elif [[ $held_count -gt 0 && $pushed_count -gt 0 ]]; then
    local pushed_ok=0 p is_held=false held_path
    for p in "${committed_paths[@]}"; do
      is_held=false
      for held_path in "${gitty_held_paths[@]}"; do
        [[ "$p" == "$held_path" ]] && is_held=true && break
      done
      [[ "$is_held" == false ]] && pushed_ok=$((pushed_ok + 1))
    done
    echo "🟢 - partial success - ${pushed_ok} pushed, ${held_count} held back"
  elif [[ $held_count -gt 0 && $pushed_count -eq 0 && "$nothing_to_commit" != true ]]; then
    echo "🔴 - nothing pushed - ${held_count} path(s) held back"
  fi
}

# ---------- Hook dashboard (logmoji) ----------
gitty_report_hooks() {
  local event="$1"
  local output="$2"
  local hook_rc="${3:-0}"

  echo "── hooks: ${event} ──"

  if [[ "$event" == "pre-commit" ]]; then
    if echo "$output" | grep -q '\[enforce-git-identity\] BLOCKED'; then
      echo "🔴 - enforce-git-identity - blocked"
    elif echo "$output" | grep -q '\[enforce-git-identity\] OK'; then
      echo "🟢 - enforce-git-identity - OK"
    elif [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - enforce-git-identity - passed"
    fi

    if echo "$output" | grep -q 'em dashes replaced with hyphens'; then
      echo "🟢 - check-em-dashes - fixed (em dash -> hyphen)"
    elif [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - check-em-dashes - passed"
    fi

    if echo "$output" | grep -q 'BLOCKED - staged files under a Python venv'; then
      echo "🔴 - check-python-venv - venv paths staged"
    elif [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - check-python-venv - passed"
    fi

    if echo "$output" | grep -q '\[readme-cache-bust\] bumped'; then
      echo "🟢 - readme-cache-bust - img v= bumped"
    elif echo "$output" | grep -q '\[readme-cache-bust\] skip'; then
      echo "🟢 - readme-cache-bust - skipped"
    fi

    if [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - drop-eof-newline-only - passed"
    fi

    if echo "$output" | grep -q 'COMMIT BLOCKED - not a repo collaborator'; then
      echo "🔴 - check-collaborator - not a repo collaborator"
    elif echo "$output" | grep -q '\[pre-commit\] git user.name not set'; then
      echo "🔴 - check-collaborator - git user.name not set"
    elif [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - check-collaborator - passed"
    fi

    # Surface local.d gate failures (check-tilde, scope-proof, stale-base, ...)
    # that the fixed-hook dashboard above has no branch for.
    if [[ "$hook_rc" -ne 0 ]]; then
      local _gl
      while IFS= read -r _gl; do
        _gl=$(printf '%s' "$_gl" | sed -E 's/^[^A-Za-z0-9]+//; s/[[:space:]]+/ /g; s/[[:space:]]*$//')
        [[ -n "$_gl" ]] && echo "🔴 - gate - $_gl"
      done < <(printf '%s\n' "$output" | grep -E '\(exit [0-9]+\)' || true)
    fi

    return 0
  fi

  if [[ "$event" == "pre-push" ]]; then
    if echo "$output" | grep -q 'Issues found - fix before pushing'; then
      echo "🔴 - health-check - issues found"
    elif echo "$output" | grep -q 'All checks passed'; then
      echo "🟢 - health-check - all checks passed"
    elif [[ "$hook_rc" -eq 0 ]]; then
      echo "🟢 - health-check - passed"
    fi
  fi
  return 0
}

# ---------- Help / version ----------
gitty_version() {
  local pkg="${_GITTY_ROOT}/package.json"
  local ver="unknown"
  if [[ -f "$pkg" ]]; then
    ver=$(grep -m1 '"version"' "$pkg" | sed -E 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
    [[ -z "$ver" ]] && ver="unknown"
  fi
  echo "gitty ${ver}"
  exit 0
}

gitty_usage_error() {
  echo "🔴 - $1" >&2
  echo "usage: gitty [-h|--help] [-v|-V|--version] [commit_mssg] [root_dir]" >&2
  exit 1
}

typeset -r _GITTY_DEFAULT_MSG='-------[gitty] snapshotting repo state-------'

show_help() {
  cat << EOF
Usage: gitty [-h|--help] [-v|-V|--version] [commit_mssg] [root_dir]

Git add, commit, and force push in one command.

Options:
  -h, --help      Show this help
  -v, -V, --version   Show version

Arguments:
  commit_mssg  Commit message (prompts if omitted; default ${_GITTY_DEFAULT_MSG})
  root_dir     Absolute repo root (prompts if omitted; default \$PWD)

Examples:
  gitty "fix bug" /path/to/repo
  gitty

EOF
  exit 0
}

typeset -a gitty_positional=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) show_help ;;
    -v|-V|--version) gitty_version ;;
    --)
      shift
      gitty_positional+=("$@")
      break
      ;;
    -*) gitty_usage_error "unknown flag: $1" ;;
    *) gitty_positional+=("$1"); shift ;;
  esac
done

(( ${#gitty_positional[@]} > 2 )) && gitty_usage_error "too many arguments"

commit_mssg="${gitty_positional[1]:-}"
root_dir="${gitty_positional[2]:-}"

[[ -z "$commit_mssg" ]] && {
  echo -n "Enter commit message [default: ${_GITTY_DEFAULT_MSG}]: "
  read commit_mssg
  [[ -z "$commit_mssg" ]] && commit_mssg="${_GITTY_DEFAULT_MSG}"
}

# Banner is ALWAYS the subject line. If caller provided a message, it becomes
# the body beneath the banner. Agent cannot opt out - structural, not optional.
if [[ "$commit_mssg" != "$_GITTY_DEFAULT_MSG" ]]; then
  commit_mssg="${_GITTY_DEFAULT_MSG}

${commit_mssg}"
fi

[[ -z "$root_dir" ]] && {
  echo -n "Enter root directory (absolute path) [default: $PWD]: "
  read root_dir
  [[ -z "$root_dir" ]] && root_dir="$PWD"
}

root_dir=$(echo "$root_dir" | sed "s/^[\"']//; s/[\"']$//")
root_dir=$(eval "echo $root_dir")

case "$root_dir" in
  /*) ;;
  *)
    echo "🔴 - Root directory must be an absolute path: $root_dir" >&2
    exit 1
    ;;
esac

[[ ! -d "$root_dir" ]] && {
  echo "🔴 - Directory does not exist: $root_dir" >&2
  exit 1
}

[[ ! -d "$root_dir/.git" && ! -f "$root_dir/.git" ]] && {
  echo "🔴 - Not a git repository: $root_dir" >&2
  exit 1
}

original_dir="$PWD"

cd "$root_dir" || {
  echo "🔴 - Failed to change to directory: $root_dir" >&2
  exit 1
}

if [[ -x "$root_dir/scripts/pre-gitty.sh" ]]; then
  "$root_dir/scripts/pre-gitty.sh"
fi

# Fail fast on foreign-owned .git (usually root from past `sudo git`).
# Cannot auto-chown without elevating; print heal command and exit.
gitty_perm_check() {
  [[ "${GITTY_SKIP_PERM_CHECK:-0}" == "1" ]] && return 0
  local gd bad
  gd=$(git rev-parse --absolute-git-dir 2>/dev/null) || return 0
  bad=$(find "$gd" -not -user "$(whoami)" 2>/dev/null | head -8)
  if [[ -n "$bad" ]]; then
    echo "🔴 - Foreign-owned paths under $gd (often root from sudo git)." >&2
    echo "$bad" | while IFS= read -r line; do
      [[ -n "$line" ]] && echo "     $line" >&2
    done
    echo "     heal: sudo chown -R \"\$(whoami)\" \"$gd\"" >&2
    echo "     then re-run gitty. (opt out: GITTY_SKIP_PERM_CHECK=1)" >&2
    return 1
  fi
  return 0
}

if ! gitty_perm_check; then
  cd "$original_dir"
  exit 1
fi

# Refuse to proceed if a rebase/merge/cherry-pick is mid-flight - otherwise the
# stale-base autoheal path would layer a new rebase on top of an in-progress one
# and produce genuinely unrecoverable state. Opt out with GITTY_ALLOW_INPROGRESS=1
# only if you know what you're doing (e.g. re-entering after resolving markers).
if [[ "${GITTY_ALLOW_INPROGRESS:-0}" != "1" ]] && gitty_rebase_in_progress; then
  echo "🔴 - A rebase/merge/cherry-pick is in progress in $root_dir." >&2
  echo "     Finish it (git rebase --continue / --abort, git merge --abort, etc.) or set" >&2
  echo "     GITTY_ALLOW_INPROGRESS=1 to force. Refusing to run - would compound the state." >&2
  cd "$original_dir"
  exit 1
fi

# Same for pre-existing unresolved conflict markers in the working tree.
if [[ "${GITTY_ALLOW_CONFLICTS:-0}" != "1" ]] && gitty_working_tree_has_conflict; then
  echo "🔴 - Working tree has conflict markers or unmerged paths in $root_dir." >&2
  echo "     Run 'git status', 'git diff --check', resolve, then re-run gitty." >&2
  echo "     Set GITTY_ALLOW_CONFLICTS=1 to override (not recommended - the pre-commit" >&2
  echo "     hooks may still reject the commit, and force-pushing conflict markers is" >&2
  echo "     the exact failure mode this guard exists to prevent)." >&2
  cd "$original_dir"
  exit 1
fi

# A repo can declare `merge=ndjson-union` in .gitattributes, but the driver itself
# lives in .git/config, which is NOT cloned. In a fresh clone the name resolves to
# nothing and git silently falls back to the conflicting default merge -- worse than
# having declared nothing at all. Re-register it here so the declaration is honored.
# Derivable, idempotent, and non-destructive. Opt out with GITTY_NO_UNION_AUTOINSTALL=1.
gitty_ensure_union_driver() {
  [[ "${GITTY_NO_UNION_AUTOINSTALL:-}" == 1 ]] && return 0
  [[ -f "$root_dir/.gitattributes" ]] || return 0
  grep -q 'merge=ndjson-union' "$root_dir/.gitattributes" 2>/dev/null || return 0
  [[ -z "$(git config --get merge.ndjson-union.driver 2>/dev/null)" ]] || return 0
  local union="${${(%):-%x}:A:h}/gittyunion.sh"
  [[ -x "$union" ]] || return 0
  git config merge.ndjson-union.name "union merge for append-only NDJSON ledgers" 2>/dev/null || return 0
  git config merge.ndjson-union.driver "'$union' merge %O %A %B %P" 2>/dev/null || return 0
  git config merge.ndjson-union.recursive binary 2>/dev/null || true
  echo "🟢 - Registered ndjson-union merge driver (declared in .gitattributes, missing in this clone)"
}

gitty_ensure_union_driver

gitty_bust_readme() {
  local bust="${${(%):-%x}:A:h}/readme-cache-bust.sh"
  [[ -x "$bust" && -f "$root_dir/README.md" ]] || return 0
  local -a bust_args=(--repo "$root_dir")
  if [[ "${README_CACHE_BUST:-}" == 1 ]]; then
    bust_args+=(--force)
  else
    bust_args+=(--if-dirty)
  fi
  "$bust" "${bust_args[@]}" 2>&1 || true
}


gitty_list_worktree_paths() {
  _gitty_work_paths=()
  local p
  while IFS= read -r -d '' p; do
    [[ -n "$p" ]] && _gitty_work_paths+=("$p")
  done < <(
    { git diff --name-only -z HEAD 2>/dev/null || true
      git ls-files --others --exclude-standard -z 2>/dev/null || true
    } 2>/dev/null
  )
}

# Commit dirty paths in batches under GITTY_CHUNK_PATHS / GITTY_COMMIT_BUDGET_SEC.
# Returns 0 always; sets committed / nothing_to_commit like the single-commit path.
gitty_commit_chunked() {
  local msg="$1"
  local chunk_n="${GITTY_CHUNK_PATHS:-80}"
  local budget="${GITTY_COMMIT_BUDGET_SEC:-90}"
  local start=$SECONDS batch=0 i=1 n left
  local -a paths=() chunk=()
  local p

  gitty_list_worktree_paths
  paths=("${_gitty_work_paths[@]}")
  n=${#paths[@]}

  if (( n == 0 )); then
    nothing_to_commit=true
    echo "🟢 - Nothing to commit (working tree clean)"
    echo "── hooks: pre-commit ──"
    echo "🟢 - skipped (nothing to commit)"
    return 0
  fi

  # Single-shot path when chunking disabled or tree fits one batch
  if (( chunk_n <= 0 || n <= chunk_n )); then
    echo "🟡 - Staging changes in $root_dir..."
    git add -A || {
      echo "🔴 - Failed to stage changes" >&2
      cd "$original_dir"
      exit 1
    }
    gitty_refresh_staged_snapshot
    [[ -n "${GITTY_DEBUG:-}" ]] && echo "🟡 - post-add staged: ${_gitty_staged_snapshot[*]:-none}" >&2
    gitty_holdback_offenders
    if git diff --cached --quiet 2>/dev/null; then
      if [[ ${#gitty_held_paths[@]} -gt 0 ]]; then
        echo "🟡 - Nothing committable after holdback; held back ${#gitty_held_paths[@]} path(s)"
        nothing_to_commit=true
      else
        nothing_to_commit=true
        echo "🟢 - Nothing to commit (working tree clean)"
      fi
      return 0
    fi
    echo "🟡 - Committing changes..."
    unsetopt errexit
    commit_output=$(gitty_commit_safe "$msg")
    commit_status=$?
    setopt errexit
    if [[ $commit_status -eq 0 ]]; then
      committed=true
      echo "$commit_output"
      gitty_report_hooks pre-commit "$commit_output" 0
    fi
    return 0
  fi

  echo "🟡 - Chunking $n path(s) (chunk=$chunk_n budget=${budget}s) in $root_dir..."
  while (( i <= n )); do
    if (( budget > 0 && SECONDS - start >= budget )); then
      echo "🟡 - Commit budget ${budget}s hit after ${batch} chunk commit(s); leftover=$((n - i + 1))"
      break
    fi
    chunk=()
    while (( i <= n && ${#chunk[@]} < chunk_n )); do
      chunk+=("${paths[$i]}")
      i=$((i + 1))
    done
    (( ${#chunk[@]} == 0 )) && break
    batch=$((batch + 1))
    git reset -q HEAD -- . 2>/dev/null || true
    git add -- "${chunk[@]}" 2>/dev/null || git add -A -- "${chunk[@]}" || true
    gitty_refresh_staged_snapshot
    gitty_holdback_offenders
    if git diff --cached --quiet 2>/dev/null; then
      continue
    fi
    cmsg="$msg chunk=${batch}"
    echo "🟡 - Committing chunk ${batch} (${#chunk[@]} path(s))..."
    unsetopt errexit
    commit_output=$(gitty_commit_safe "$cmsg")
    commit_status=$?
    setopt errexit
    if [[ $commit_status -eq 0 ]]; then
      committed=true
      echo "$commit_output"
      gitty_report_hooks pre-commit "$commit_output" 0
    else
      # leave remaining for next run / elimination path below
      echo "$commit_output" >&2
      break
    fi
  done
  left=$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  echo "🟡 - Chunk commit done batches=${batch} remaining_dirty=${left}"
}

gitty_bust_readme

committed=false
nothing_to_commit=false
commit_output=""
commit_status=1

gitty_commit_chunked "$commit_mssg"

if [[ "$committed" == true || "$nothing_to_commit" == true ]]; then
  :
else
  if [[ "${GITTY_NO_STALE_BASE_HEAL:-0}" != "1" ]] \
     && [[ "${_gitty_stale_base_healed:-0}" != "1" ]] \
     && echo "$commit_output" | grep -qE 'Stale-base guard'; then
    _gitty_stale_base_healed=1
    branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    echo "🟡 - Stale-base guard fired; additive-integrating origin/$branch..."
    git fetch origin "$branch" 2>/dev/null || git fetch origin 2>/dev/null || true
    unsetopt errexit
    gitty_additive_integrate "$branch" "$commit_mssg"
    ai_rc=$?
    setopt errexit
    if (( ai_rc == 0 )); then
      echo "🟢 - Autoheal integrate clean; re-staging and retrying commit..."
      git add -A || true
      if gitty_working_tree_has_conflict; then
        echo "🔴 - Conflict markers appeared during re-stage; aborting autoheal." >&2
        git reset -q HEAD -- . 2>/dev/null || true
        committed=false
      else
        gitty_refresh_staged_snapshot
        gitty_holdback_offenders
        unsetopt errexit
        commit_output=$(gitty_commit_safe "$commit_mssg")
        commit_status=$?
        setopt errexit
        if [[ $commit_status -eq 0 ]]; then
          committed=true
          echo "$commit_output"
          gitty_report_hooks pre-commit "$commit_output" 0
          echo "🟢 - Autohealed stale-base via additive integrate"
        fi
      fi
    elif (( ai_rc == 1 )); then
      echo "🔴 - Additive integrate parked; local branch untouched." >&2
      echo "     See bak/pending-merge-*  +  remote-snapshot/*  for both sides." >&2
    else
      cd "$original_dir"
      exit "$ai_rc"
    fi
  fi

  if [[ "$committed" != true && "${GITTY_PARTIAL:-1}" == "1" ]]; then
    local -a _elim_staged=("${(@f)$(git diff --cached --name-only 2>/dev/null)}")
    if (( ${#_elim_staged} > 1 )); then
      local _reject_output="$commit_output"
      gitty_report_hooks pre-commit "$commit_output" 1

      # One aggregate diagnostic pass, one commit retry. Hooks may emit
      # GITTY_HOLDBACK<TAB>path<TAB>code<TAB>holdable<TAB>detail records.
      # Opaque or control-plane failures halt without mutating the index.
      local -a _targeted_held=() _targeted_reasons=()
      local -A _targeted_seen=()
      local _record _path _code _holdable _detail _p _non_holdable=""
      while IFS=$'\t' read -r _record _path _code _holdable _detail; do
        [[ "$_record" == "GITTY_HOLDBACK" && -n "$_path" ]] || continue
        if [[ "$_holdable" != "true" ]]; then
          _non_holdable="$_path ($_code)"
          continue
        fi
        [[ -n "${_targeted_seen[$_path]:-}" ]] && continue
        for _p in "${_elim_staged[@]}"; do
          if [[ "$_p" == "$_path" ]]; then
            _targeted_seen[$_path]=1
            _targeted_held+=("$_path")
            _targeted_reasons+=("[$_code] ${_detail:-hook rejection}")
            break
          fi
        done
      done <<< "$_reject_output"

      # Compatibility for older hooks: accept every exact staged path they
      # explicitly name, but never infer by trial commits.
      if (( ${#_targeted_held[@]} == 0 )) && [[ -z "$_non_holdable" ]]; then
        local -a _elim_cands
        _elim_cands=("${(@f)$(printf '%s\n' "$_reject_output" \
          | grep -oE '(^|[[:space:]:(=])([A-Za-z0-9_./+-]+\.(sh|zsh|py|md|json|yaml|yml|txt|c|h|cpp|hpp|js|ts|jsx|tsx|go|rs|rb|toml|ini|xml|html|css|wasm|lua|zig|nix|env|conf|properties|proto))' \
          | sed -E 's/^[[:space:]:(=]+//; s|^\./||' || true)}")
        local _cand
        for _cand in "${_elim_cands[@]}"; do
          [[ -z "$_cand" || "$_cand" == /* || -n "${_targeted_seen[$_cand]:-}" ]] && continue
          for _p in "${_elim_staged[@]}"; do
            if [[ "$_p" == "$_cand" ]]; then
              _targeted_seen[$_cand]=1
              _targeted_held+=("$_cand")
              _targeted_reasons+=("$(gitty_holdback_reason "$_cand" "$_reject_output")")
              break
            fi
          done
        done
      fi

      if [[ -n "$_non_holdable" ]]; then
        printf '🔴 - Hook reported non-holdable control-plane failure: %s; index unchanged\n' "$_non_holdable" >&2
      elif (( ${#_targeted_held[@]} == 0 )); then
        echo "🔴 - Hook did not enumerate a staged offender; brute-force elimination disabled; index unchanged" >&2
      else
        printf '🟡 - Drip retry: holding back %d explicitly reported path(s)\n' "${#_targeted_held[@]}" >&2
        for _path in "${_targeted_held[@]}"; do
          git restore --staged -- "$_path" 2>/dev/null || true
        done
        if git diff --cached --quiet 2>/dev/null; then
          for _path in "${_targeted_held[@]}"; do git add -- "$_path" 2>/dev/null || true; done
          echo "🔴 - Every staged path was reported as an offender; retry skipped; index restored" >&2
        else
          unsetopt errexit
          commit_output=$(gitty_commit_safe "$commit_mssg")
          commit_status=$?
          setopt errexit
          if [[ $commit_status -eq 0 ]]; then
            committed=true
            echo "$commit_output"
            local _held_i
            for (( _held_i=1; _held_i<=${#_targeted_held[@]}; _held_i++ )); do
              gitty_record_held "${_targeted_held[$_held_i]}" "${_targeted_reasons[$_held_i]}"
            done
            gitty_report_hooks pre-commit "$commit_output" 0
            echo "🟢 - Partial commit (drip-additive): ${#_targeted_held[@]} path(s) held back (1 retry)"
          else
            for _path in "${_targeted_held[@]}"; do git add -- "$_path" 2>/dev/null || true; done
            echo "🔴 - Drip retry failed; brute-force elimination disabled; index restored" >&2
          fi
        fi
      fi
    fi
  fi

  if [[ "$committed" != true ]]; then
    if echo "$commit_output" | grep -qiE 'hook declined|BLOCKED|failed'; then
      echo "🔴 - Commit blocked by hook" >&2
      gitty_report_hooks pre-commit "$commit_output" 1
    else
      echo "🔴 - Failed to commit changes" >&2
    fi
    echo "$commit_output" >&2
    cd "$original_dir"
    exit 1
  fi
fi

push_up_to_date=false
push_attempt=0
push_max=${GITTY_PUSH_RETRIES:-8}

# ---------- Safe additive sync (multi-host aware) ----------
# Sync = additive_git_integrate(origin/$branch) + push. Merge-only; never rebase.
# Escape hatch: GITTY_FORCE=1 restores the old bulldoze behavior for solo repos.
while true; do
  unsetopt errexit

  if [[ "${GITTY_FORCE:-0}" == "1" ]]; then
    echo "🟡 - Force pushing to remote (GITTY_FORCE=1)..."
    if git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
      push_output=$(git push -f 2>&1)
    else
      push_output=$(git push -f -u origin HEAD 2>&1)
    fi
    push_status=$?
  else
    branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)

    echo "🟡 - Fetching remote..."
    git fetch origin "$branch" 2>/dev/null || git fetch origin 2>/dev/null || true

    # Retroactive holdback for oversized blobs already buried in the local-only
    # linear range. The original tip remains reachable through a plunger trap.
    if [[ "$GITTY_PLUNGER" == "1" ]] \
      && git rev-parse --verify "origin/$branch" >/dev/null 2>&1 \
      && git merge-base --is-ancestor "origin/$branch" HEAD 2>/dev/null; then
      typeset _plunger="$_GITTY_ROOT/bin/gittyplunger.py"
      [[ -x "$_plunger" ]] || {
        echo "🔴 - gittyplunger is missing or not executable: $_plunger" >&2
        cd "$original_dir"
        exit 1
      }
      echo "🟡 - Checking outgoing history for clogs..."
      unsetopt errexit
      _plunger_output=$(python3 "$_plunger" plunge "$root_dir" \
        --upstream "origin/$branch" --yes 2>&1)
      _plunger_status=$?
      if (( _plunger_status != 0 )); then
        print -r -- "$_plunger_output" >&2
        cd "$original_dir"
        exit "$_plunger_status"
      fi
      print -r -- "$_plunger_output"
    fi

    integrate_parked=false
    if git rev-parse --verify "origin/$branch" >/dev/null 2>&1; then
      echo "🟡 - Additive-integrating origin/$branch..."
      gitty_additive_integrate "$branch" "$commit_mssg"
      ai_rc=$?
      if (( ai_rc == 1 )); then
        push_output="integrate parked"
        push_status=1
        integrate_parked=true
      elif (( ai_rc != 0 )); then
        cd "$original_dir"
        exit "$ai_rc"
      fi
    fi

    if [[ "$integrate_parked" != true ]]; then
      echo "🟡 - Pushing to remote..."
      if git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
        push_output=$(git push origin "$branch" 2>&1)
      else
        push_output=$(git push -u origin HEAD 2>&1)
      fi
      push_status=$?

      if [[ $push_status -ne 0 ]]; then
        echo "🟡 - Push rejected; re-integrating and retrying..."
        git fetch origin "$branch" 2>/dev/null || true
        gitty_additive_integrate "$branch" "$commit_mssg"
        ai_rc=$?
        if (( ai_rc == 1 )); then
          push_output="integrate parked"
          push_status=1
          integrate_parked=true
        elif (( ai_rc != 0 )); then
          cd "$original_dir"
          exit "$ai_rc"
        else
          push_output=$(git push origin "$branch" 2>&1)
          push_status=$?
        fi
      fi
    fi
  fi

  setopt errexit

  if [[ "${integrate_parked:-false}" == true ]]; then
    cd "$original_dir"
    exit 0   # parked = non-fatal; branch untouched; nothing lost
  fi

  if [[ $push_status -eq 0 ]]; then
    if echo "$push_output" | grep -qiE 'everything up-to-date|up to date'; then
      push_up_to_date=true
      echo "🟢 - Nothing to push (remote up-to-date)"
    else
      echo "$push_output"
    fi
    gitty_report_hooks pre-push "$push_output" 0
    break
  fi

  offender=""
  offender_reason="push rejected"
  offender=$(gitty_resolve_push_offender "$push_output" 2>/dev/null || true)

  # Pre-push hook *script* crash (syntax/EOF): if the crashing path changed in
  # HEAD, drip like any other offender — hold it back, restore prior live hook,
  # push the rest. Policy hook failures with no path stay hard-stop.
  if [[ -z "$offender" && "${GITTY_PARTIAL:-1}" == "1" ]]; then
    _hook_script=""
    _hook_script=$(gitty_parse_hook_script_offender "$push_output" 2>/dev/null || true)
    if [[ -n "$_hook_script" ]]; then
      if git diff-tree --no-commit-id --name-only -r HEAD -- "$_hook_script" 2>/dev/null \
           | grep -qxF "$_hook_script"; then
        offender="$_hook_script"
        offender_reason="pre-push hook script failure"
      else
        echo "🔴 - Pre-push hook script crashed ($_hook_script) but path unchanged in HEAD; not holdable" >&2
      fi
    fi
  fi

  if [[ -z "$offender" || $push_attempt -ge $push_max ]]; then
    if echo "$push_output" | grep -qiE 'hook declined|BLOCKED|failed'; then
      echo "🔴 - Push blocked by hook" >&2
      gitty_report_hooks pre-push "$push_output" 1
    else
      echo "🔴 - Failed to push changes" >&2
    fi
    echo "$push_output" >&2
    cd "$original_dir"
    exit 1
  fi

  echo "🟡 - Push rejected $offender; holding back and retrying..."
  if [[ "$committed" == true ]]; then
    unsetopt errexit
    git reset --soft HEAD~1 2>/dev/null
    setopt errexit
    committed=false
  fi
  if [[ "$offender_reason" == "pre-push hook script failure" ]]; then
    gitty_holdback_hook_script "$offender" "$offender_reason"
  else
    gitty_holdback_path "$offender" "$offender_reason"
  fi
  gitty_holdback_offenders

  if git diff --cached --quiet 2>/dev/null; then
    echo "🔴 - Nothing left to push after holdback" >&2
    echo "$push_output" >&2
    cd "$original_dir"
    exit 1
  fi

  echo "🟡 - Recommitting without held-back paths..."
  unsetopt errexit
  commit_output=$(gitty_commit_safe "$commit_mssg")
  commit_status=$?
  setopt errexit
  if [[ $commit_status -ne 0 ]]; then
    echo "🔴 - Failed to recommit after holdback" >&2
    echo "$commit_output" >&2
    cd "$original_dir"
    exit 1
  fi
  committed=true
  echo "$commit_output"
  # zsh: ((0++)) yields status 1 under errexit — use arithmetic assignment
  push_attempt=$((push_attempt + 1))
done

# Report while still inside root_dir so `git show` names this repo's tip.
gitty_report_partial

cd "$original_dir"

if [[ "$nothing_to_commit" == true && "$push_up_to_date" == true ]]; then
  if [[ ${#gitty_held_paths[@]} -gt 0 ]]; then
    echo "🟢 - Remote synced (${#gitty_held_paths[@]} path(s) still held back locally)"
  else
    echo "🟢 - Nothing to commit or push - remote synced"
  fi
elif [[ "$committed" == true ]]; then
  if [[ ${#gitty_held_paths[@]} -gt 0 ]]; then
    echo "🟢 - Partial commit/push from $root_dir"
  else
    echo "🟢 - Successfully synced (additive) from $root_dir"
  fi
elif [[ "$nothing_to_commit" == true ]]; then
  echo "🟢 - Synced pending commits from $root_dir"
else
  echo "🟢 - Successfully added, committed, and pushed from $root_dir"
fi
