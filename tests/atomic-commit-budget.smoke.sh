#!/usr/bin/env zsh
# Atomic snapshot + commit-timeout smoke
setopt errexit pipefail nounset
typeset -r REPO_ROOT="${0:A:h:h}"
typeset -r GITTY_SCRIPT="${GITTY_SCRIPT:-$REPO_ROOT/bin/gitty.sh}"
typeset -r GIT="/usr/bin/git"
[[ -x "$GITTY_SCRIPT" ]] || { print -u2 "🔴 missing $GITTY_SCRIPT"; exit 1 }

typeset FX="" BARE=""
trap 'rm -rf "$FX" "$BARE" 2>/dev/null || true' EXIT INT TERM
FX=$(mktemp -d /tmp/gitty-atomic.XXXXXX)
BARE=$(mktemp -d /tmp/gitty-atomic-bare.XXXXXX)
"$GIT" init -q --bare -b main "$BARE"
"$GIT" init -q -b main "$FX"
"$GIT" -C "$FX" remote add origin "$BARE"
"$GIT" -C "$FX" config user.email t@t
"$GIT" -C "$FX" config user.name t
"$GIT" -C "$FX" commit --allow-empty -qm init
"$GIT" -C "$FX" config core.hooksPath /dev/null

typeset -i PASS=0 FAIL=0
_pass() { print -u2 "🟢 PASS $1"; PASS=$((PASS+1)) }
_fail() { print -u2 "🔴 FAIL $1 - $2"; FAIL=$((FAIL+1)) }

integer i
for i in {1..10}; do
  print -r -- "f$i" > "$FX/f$i.txt"
done

out=$(
  cd "$FX" &&
  GITTY_CHUNK_PATHS=3 GITTY_COMMIT_TIMEOUT_SEC=10 GITTY_PARTIAL=1 \
    zsh "$GITTY_SCRIPT" "atomic-smoke" "$FX" 2>&1
) || true

ncommits=$("$GIT" -C "$FX" rev-list --count HEAD)
(( ncommits == 2 )) && _pass "one snapshot commit" || _fail "one snapshot commit" "commits=$ncommits"
nfiles=$("$GIT" -C "$FX" show --name-only --pretty=format: HEAD | grep -c '^f[0-9].*\.txt$')
(( nfiles == 10 )) && _pass "all paths in one commit" || _fail "all paths in one commit" "files=$nfiles"
print -r -- "$out" | grep -q 'deprecated and ignored' \
  && _pass "legacy chunk knob is explicit" || _fail "legacy chunk knob" "missing diagnostic"
print -r -- "$out" | grep -q 'Committing atomic snapshot' \
  && _pass "atomic snapshot announced" || _fail "atomic announcement" "missing"

mkdir -p "$FX/.hooks"
cat > "$FX/.hooks/pre-commit" <<'HOOK'
#!/bin/sh
sleep 10
HOOK
chmod +x "$FX/.hooks/pre-commit"
"$GIT" -C "$FX" config core.hooksPath .hooks
print -r -- "slow" > "$FX/slow.txt"

set +e
timeout_out=$(
  cd "$FX" &&
  GITTY_COMMIT_TIMEOUT_SEC=1 GITTY_PARTIAL=1 \
    zsh "$GITTY_SCRIPT" "timeout-smoke" "$FX" 2>&1
)
timeout_rc=$?
set -e

(( timeout_rc != 0 )) && _pass "timeout exits nonzero" || _fail "timeout exits nonzero" "rc=$timeout_rc"
print -r -- "$timeout_out" | grep -q 'Commit timed out after 1s' \
  && _pass "timeout is explicit" || _fail "timeout diagnostic" "missing"
ncommits=$("$GIT" -C "$FX" rev-list --count HEAD)
(( ncommits == 2 )) && _pass "timeout creates no commit" || _fail "timeout creates no commit" "commits=$ncommits"
"$GIT" -C "$FX" diff --cached --quiet -- slow.txt \
  && _fail "timeout preserves index" "slow.txt is not staged" || _pass "timeout preserves index"
[[ ! -e "$FX/.git/index.lock" ]] \
  && _pass "timeout cleans index lock" || _fail "timeout cleans index lock" "stale .git/index.lock"
if "$GIT" --git-dir="$BARE" cat-file -e HEAD:slow.txt 2>/dev/null; then
  _fail "timeout prevents push" "slow.txt reached remote"
else
  _pass "timeout prevents push"
fi

set +e
legacy_out=$(
  cd "$FX" &&
  GITTY_COMMIT_BUDGET_SEC=1 GITTY_PARTIAL=1 \
    zsh "$GITTY_SCRIPT" "legacy-timeout-smoke" "$FX" 2>&1
)
legacy_rc=$?
set -e
(( legacy_rc != 0 )) && _pass "legacy budget alias exits nonzero" \
  || _fail "legacy budget alias exits nonzero" "rc=$legacy_rc"
print -r -- "$legacy_out" | grep -q 'Commit timed out after 1s' \
  && _pass "legacy budget alias maps to timeout" \
  || _fail "legacy budget alias maps to timeout" "missing timeout"

print -u2 "atomic-commit-budget smoke: $PASS passed, $FAIL failed"
(( FAIL == 0 )) && exit 0 || exit 1
