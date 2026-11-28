#!/usr/bin/env zsh
# Path-chunk + commit-budget smoke
setopt errexit pipefail nounset
typeset -r REPO_ROOT="${0:A:h:h}"
typeset -r GITTY_SCRIPT="${GITTY_SCRIPT:-$REPO_ROOT/bin/gitty.sh}"
typeset -r GIT="/usr/bin/git"
[[ -x "$GITTY_SCRIPT" ]] || { print -u2 "🔴 missing $GITTY_SCRIPT"; exit 1 }

typeset FX="" BARE=""
trap 'rm -rf "$FX" "$BARE" 2>/dev/null || true' EXIT INT TERM
FX=$(mktemp -d /tmp/gitty-chunk.XXXXXX)
BARE=$(mktemp -d /tmp/gitty-chunk-bare.XXXXXX)
"$GIT" init -q --bare -b main "$BARE"
"$GIT" init -q -b main "$FX"
"$GIT" -C "$FX" remote add origin "$BARE"
"$GIT" -C "$FX" -c user.email=t@t -c user.name=t commit --allow-empty -qm init
# isolate from developer global / core.hooksPath rewrite of commit subjects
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
  GITTY_CHUNK_PATHS=3 GITTY_COMMIT_BUDGET_SEC=120 GITTY_PARTIAL=1 \
    zsh "$GITTY_SCRIPT" "chunk-smoke" "$FX" 2>&1
) || true

ncommits=$("$GIT" -C "$FX" rev-list --count HEAD)
(( ncommits >= 3 )) && _pass "multi chunk commits (n=$ncommits)" || _fail "multi chunk" "commits=$ncommits"

print -r -- "$out" | grep -q 'Chunking 10 path' \
  && _pass "chunking announced" || _fail "chunking announced" "missing Chunking line"

print -r -- "$out" | grep -q 'Committing chunk 2' \
  && _pass "chunk 2 ran" || _fail "chunk 2" "missing"

# commit-msg hooks may rewrite subjects; assert chunk loop via runner output
print -r -- "$out" | grep -q 'Chunk commit done batches=4' \
  && _pass "four chunk batches" || _fail "batches" "missing done batches=4"

for i in {1..20}; do print -r -- "b$i" > "$FX/b$i.txt"; done
out2=$(
  cd "$FX" &&
  GITTY_CHUNK_PATHS=2 GITTY_COMMIT_BUDGET_SEC=1 GITTY_PARTIAL=1 \
    zsh "$GITTY_SCRIPT" "budget-smoke" "$FX" 2>&1
) || true
print -r -- "$out2" | grep -qE 'Commit budget|Chunking' \
  && _pass "budget path exercised" || _fail "budget" "out=$out2"

print -u2 "path-chunk-budget smoke: $PASS passed, $FAIL failed"
(( FAIL == 0 )) && exit 0 || exit 1
