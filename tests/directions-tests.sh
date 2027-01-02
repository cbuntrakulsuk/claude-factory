#!/usr/bin/env bash
# Tests for directions.js, and for how the user's directions reach the workers. run-tests.sh runs this too;
# on its own: bash tests/directions-tests.sh. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js" scheduler="$here/../runner/scheduler.js" directions="$here/../runner/directions.js"
tmp="$here/.tmp-directions"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 400 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
is()     { out=$1; [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
git_main() { git -C "$main" "$@"; }
add() { out=$(cd "$main" && node "$directions" add "$1" 2>"$tmp/stderr.txt"); rc=$?; } # the words on stdin

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
printf 'the project file\n' > "$main/.factory/project.md"
printf '{"mode":"full","test_command":null}\n' > "$main/.factory/config.json"
git_main add -A; git_main commit -qm one

echo "Saving a direction"
# shellcheck disable=SC2016,SC1112
words='Use the café’s “blue”, not $HOME or `red`.

  - 100% of it \n as is'
add 41 <<< "$words"
file="$runs/41/directions.md"
expect "it is saved"                     is "$rc" 0
expect "...and says where"               has "$(cd "$main" && node "$directions" add 42 <<< x)" '/.factory/runs/42/directions.md"'
expect "...word for word"                has "$(cat "$file")" "$words"
expect "...out of git's sight"           is "$(git_main status --porcelain)" ""
add 41 <<< "And make it loud"
expect "a second one is added"           has "$(cat "$file")" "And make it loud"
expect "...and the first one stays"      has "$(cat "$file")" "$words"
pids=()
for i in 1 2 3 4 5 6 7 8; do (cd "$main" && node "$directions" add 43 <<< "direction number $i." > /dev/null) & pids+=("$!"); done
wait "${pids[@]}"
expect "eight at once are all kept"      is "$(grep -o 'direction number [1-8]\.' "$runs/43/directions.md" | sort | tr -cd '1-8')" 12345678
add 44 <<< "  "
expect "no words: refused"               is "$rc" 2
expect "...and nothing is saved"         [ ! -e "$runs/44/directions.md" ]
add abc <<< "words"
expect "a ticket is a number"            is "$rc" 2

echo "The workers get them"
# 41: the implementer is asked to finish, then the review and the test fail once, so there is a fix. Both
# go on in the implementer's session.
cat > "$tmp/answers/implementer.sh" <<'S'
if [ "$ticket" = 41 ] && [ "$call" = 1 ]; then answer="I am done"; else
  echo "$call" >> "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work $call (#$ticket)"
  answer="SUMMARY: Ticket $ticket works.
WHAT TO TEST:
1. Solo: open it -> it shows
COMMIT: $(git rev-parse HEAD)"
fi
S
cat > "$tmp/answers/reviewer.sh" <<'S'
if [ "$ticket" = 41 ] && [ "$call" = 1 ]; then answer="VERDICT: FAIL
PROBLEMS:
- [spec] a.js:1 it is not blue"; else answer="VERDICT: PASS"; fi
S
cat > "$tmp/answers/tester.sh" <<'S'
if [ "$ticket" = 41 ] && [ "$call" = 1 ]; then answer="VERDICT: FAIL
FAILED:
- it opens: it stayed shut"; else answer="VERDICT: PASS"; fi
S
finished() { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; }
for n in 41 45; do
  printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$n" "$n" > "$tmp/gh/$n.json"
  (cd "$main" && node "$runner" start "$n" --branch work > /dev/null 2>"$tmp/stderr.txt")
done
for n in 41 45; do i=0; while ! finished "$n" && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done; done
out=$(cat "$runs/41/report.md" 2>/dev/null)
expect "the ticket is done after a fix"  has "$out" '# #41 Ticket 41: done'
# given <role> <call>: that step has the heading, and both directions below it
given() {
  local section; section=$(sed -n '/^## Directions from the user$/,$p' "$tmp/out/41-$1-$2.stdin.txt")
  has "$section" "$words" && has "$section" 'And make it loud'
}
expect "the implement step has them"     given implementer 1
expect "...also when asked to finish"    given implementer 2
expect "the fix step, in that session"   given implementer 3
expect "...which did resume it"          file_has "$tmp/out/41-implementer.args.txt" 'sess-implementer'
expect "the review"                      given reviewer 1
expect "the fix review"                  given reviewer 2
expect "the test"                        given tester 1
expect "the re-test"                     given tester 2
expect "a ticket without any has no such section" is "$(grep -l '^## Directions from the user' "$tmp"/out/45-*.stdin.txt)" ""
expect "nothing of it goes to GitHub"    is "$(grep -cvE '^(issue view |api repos/.*/parent )' "$tmp/gh/calls.txt")" 0

echo "A ticket that blocks on a direction"
printf '{"mode":"auto","max_fix_rounds":0,"test_command":null,"roles":{"implementer":{"simple":"haiku","complex":"opus"}}}\n' > "$main/.factory/config.json"
printf '{"number":46,"title":"Ticket 46","body":"Do the thing.","labels":[]}\n' > "$tmp/gh/46.json"
cat > "$tmp/answers/46-reviewer.sh" <<'S'
answer="VERDICT: FAIL
PROBLEMS:
- [spec] a.js:1 ignored the direction: match the secret Acme page"
S
add 46 <<< "match the secret Acme page"
(cd "$main" && FAKE_BOARD=1 node "$scheduler" queue 46 > /dev/null 2>"$tmp/stderr.txt")
i=0; while [ -e "$runs/scheduler.lock" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
out=$(cat "$tmp/gh/46.json")
expect "its level is judged with the direction" file_has "$tmp/out/46-judge-level.stdin.txt" 'secret Acme page'
expect "...and whether to test it"       file_has "$tmp/out/46-judge-testing.stdin.txt" 'secret Acme page'
expect "the report says what was ignored" file_has "$runs/46/report.md" 'secret Acme page'
expect "the issue says it is blocked"    has "$out" 'Blocked'
expect "...without the direction"        is "$(grep -l 'Acme' "$tmp/gh/46.json" "$tmp/gh/calls.txt")" ""

printf '\n%s directions tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
