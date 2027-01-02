#!/usr/bin/env bash
# Tests for the ticket runner's three judgments (runner/judgments.js). run-tests.sh runs this too; on its
# own: bash tests/judgment-tests.sh. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js"
tmp="$here/.tmp-judgment"
rm -rf "$tmp"
mkdir -p "$tmp/main/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main" runs="$tmp/main/.factory/runs"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n' "$name" "${out-}"; fi
}
is()     { out=$1; [ "$1" = "$2" ]; }
file_has()   { out="(in $1)"; [ -f "$1" ] && grep -qF -- "$2" "$1"; }
file_hasnt() { [ -f "$1" ] && ! file_has "$1" "$2"; }
settings() { printf '%s\n' "$1" > "$main/.factory/config.json"; }
# start <ticket...>: side by side
start() { local n; for n in "$@"; do start_one "$n" & done; wait; }
start_one() { (cd "$main" && node "$runner" start "$1" > /dev/null) || printf 'ticket %s did not start\n' "$1"; }
state() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$runs/$1/state.json" "$2" 2>&1; }
finished() { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; }
wait_done() {
  local n i
  for n in "$@"; do
    i=0; while ! finished "$n" && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
    finished "$n" || printf 'ticket %s did not finish\n' "$n"
  done
}
calls() { grep -c "^$1 $2\$" "$tmp/out/calls.txt"; }
asked() { printf '%s' "$tmp/out/$1-judge-$2.stdin.txt"; }
ticket() { printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[%s]}\n' "$1" "$1" "${2-}" > "$tmp/gh/$1.json"; }
# answer <ticket>-<role> <shell code>
answer() { printf '%s\n' "$2" > "$tmp/answers/$1.sh"; }

git -C "$main" init -q
git -C "$main" symbolic-ref HEAD refs/heads/work
git -C "$main" config core.autocrlf false
git -C "$main" config user.name t; git -C "$main" config user.email t@t
printf '## Testing\n\nKnown failures: OldKnownTest\n' > "$main/.factory/project.md"
settings '{}'
git -C "$main" add -A; git -C "$main" commit -qm one

cat > "$tmp/answers/implementer.sh" <<'S'
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket now works.
WHAT TO TEST:
1. Solo: open it -> it shows $ticket
NOTES: none
COMMIT: $(git rev-parse HEAD)"
S
answer reviewer 'answer="VERDICT: PASS"'
answer tester 'answer="VERDICT: PASS"'

levels='"roles":{"implementer":{"simple":"haiku","complex":"opus"}}'

echo "Level"
answer 21-judge-level 'structured="{\"level\":\"simple\",\"reason\":\"one number to tune\"}"'
# 22: no answer in the shape asked for, twice. 23: bad once, then good. 24: a level that doesn't exist.
# shellcheck disable=SC2016
answer 23-judge-level 'if [ -f "$FAKE_OUT/23-again" ]; then structured="{\"level\":\"simple\",\"reason\":\"a text\"}"; fi; touch "$FAKE_OUT/23-again"'
answer 24-judge-level 'structured="{\"level\":\"medium\",\"reason\":\"in between\"}"'
ticket 21; ticket 22; ticket 23; ticket 24; ticket 25 '{"name":"factory:simple"}'
ticket 26 '{"name":"factory:simple"},{"name":"factory:complex"}'; ticket 27
settings "{$levels,\"mode\":\"light\"}"
start 21 22 23 24 25 26
settings '{"mode":"light"}'; start 27
ticket 28 '{"name":"factory:simple"}'
settings '{"mode":"light","roles":{"reviewer":{"complex":"opus"}}}'; start 28
wait_done 21 22 23 24 25 26 27 28
expect "simple: the simple engine"       is "$(state 21 's.level+" "+s.steps.find(x=>x.step=="implement").engine')" 'simple haiku'
expect "...with the reason"              is "$(state 21 's.level_reason')" 'one number to tune'
expect "asked on the default engine"     is "$(state 21 's.steps.find(x=>x.step=="level-1").engine')" sonnet
expect "the question has the ticket"     file_has "$(asked 21 level)" 'Ticket #21: Ticket 21'
expect "...and today's rules"            file_has "$(asked 21 level)" 'about five acceptance criteria'
expect "...and the project file"         file_has "$(asked 21 level)" 'OldKnownTest'
expect "two bad answers: complex"        is "$(state 22 's.level+" "+s.steps.find(x=>x.step=="implement").engine')" 'complex opus'
expect "...after two calls"              is "$(calls 22 judge-level)" 2
expect "...and the ticket goes on"       is "$(state 22 's.status')" 'done'
expect "...the reason says so"           is "$(state 22 's.level_reason.includes("no usable answer")')" true
expect "...and the report"               file_has "$runs/22/report.md" 'no usable answer'
expect "one bad answer: asked again"     is "$(state 23 's.level+" "+s.level_reason')" 'simple a text'
expect "an unknown level is a bad answer" is "$(state 24 's.level')" complex
expect "a label wins"                    is "$(state 25 's.level+" "+s.level_reason')" 'simple label factory:simple'
expect "...with no call"                 is "$(calls 25 judge-level)" 0
expect "both labels: complex"            is "$(state 26 's.level')" complex
expect "no role has levels: no call"     is "$(calls 27 judge-level)" 0
expect "...and no level"                 is "$(state 27 's.level+", "+s.level_reason')" 'null, no role has an engine per level'
expect "no engine for simple: the complex one" is "$(state 28 's.status+" "+s.steps.find(x=>x.step=="review-1").engine')" 'done opus'

echo "Test or not"
answer 31-judge-testing 'structured="{\"tested\":false,\"reason\":\"all steps are about looks\"}"'
answer 32-judge-testing 'structured="{\"tested\":true,\"reason\":\"a rule changed\"}"'
answer 33-judge-testing 'structured="{\"tested\":\"no\",\"reason\":\"a text, not true or false\"}"'
for n in 31 32 33 37; do ticket "$n"; done
ticket 34 '{"name":"factory:no-test"}'; ticket 35 '{"name":"factory:test"}'
ticket 36 '{"name":"factory:no-test"},{"name":"factory:test"}'
settings '{"mode":"auto","roles":{"runner":"opus"}}'
start 31 32 33 34 35 36
settings '{"mode":"full"}'; start 37
wait_done 31 32 33 34 35 36 37
steps='s.steps.map(x=>x.step).filter(x=>!x.startsWith("testing")).sort().join()'
expect "untested: no test step"          is "$(state 31 "$steps")" 'implement,review-1'
expect "...with the reason"              is "$(state 31 's.tested+" "+s.test_reason')" 'false all steps are about looks'
expect "...done, for a person to try"    file_has "$runs/31/report.md" '- Solo: open it -> it shows 31'
expect "asked on roles.runner"           is "$(state 31 's.steps.find(x=>x.step=="testing-1").engine')" opus
expect "the question has the list"       file_has "$(asked 31 testing)" '1. Solo: open it -> it shows 31'
expect "...the changed files"            file_has "$(asked 31 testing)" 'work-31.txt'
expect "...and today's rules"            file_has "$(asked 31 testing)" 'at least half the steps are checkable'
expect "tested: the test step runs"      is "$(state 32 "$steps"'+" "+s.test_reason')" 'implement,review-1,test-1 a rule changed'
expect "two bad answers: tested"         is "$(state 33 's.tested+" "+s.test_reason.includes("no usable answer")')" 'true true'
expect "...after two calls"              is "$(calls 33 judge-testing)" 2
expect "the no-test label wins"          is "$(state 34 's.tested+" "+s.test_reason')" 'false label factory:no-test'
expect "the test label wins"             is "$(state 35 's.tested+" "+s.test_reason')" 'true label factory:test'
expect "both labels: tested"             is "$(state 36 's.tested')" true
expect "labels: no call"                 is "$(calls 34 judge-testing) $(calls 35 judge-testing) $(calls 36 judge-testing)" '0 0 0'
expect "full: tested, no call"           is "$(state 37 's.tested+" "+s.test_reason') $(calls 37 judge-testing)" 'true full mode 0'
expect "light: untested, no call"        is "$(state 27 's.tested+" "+s.test_reason') $(calls 27 judge-testing)" 'false light mode 0'

echo "New suite failures"
# The suite prints suite-out.txt and fails when there is one. An implementer that makes one:
{ cat <<'S'; cat "$tmp/answers/implementer.sh"; } > "$tmp/breaks.sh"
printf '3 passed, 1 failed\nSomeTest: expected 1\n' > suite-out.txt; git add suite-out.txt
S
for n in 41 42 43 44 45 48; do cp "$tmp/breaks.sh" "$tmp/answers/$n-implementer.sh"; ticket "$n"; done
ticket 47
old='structured="{\"new_failures\":[],\"old_failures\":[\"SomeTest: expected 1\"],\"reason\":\"SomeTest failed before\"}"'
for n in 41 45; do answer "$n-judge-failures" "$old"; done
answer 42-judge-failures 'structured="{\"new_failures\":[\"SomeTest: expected 1\"],\"old_failures\":[],\"reason\":\"SomeTest is not a known failure\"}"'
# 43: no answer in the shape. 44: a failing suite in which nothing failed. 48: the suite first fails in the
# test step, as it ran out of time after implement.
answer 44-judge-failures 'structured="{\"new_failures\":[],\"old_failures\":[],\"reason\":\"all fine\"}"'
answer 48-judge-failures 'structured="{\"new_failures\":[\"SomeTest: expected 1\"],\"old_failures\":[],\"reason\":\"new\"}"'
# 49: as 48, but with a kept result. 50, 51: output too long to send whole, with failures in its middle.
long() { # long <name> <lines in the middle>: an implementer whose suite prints that
  { printf '%s\n' "{ seq 1 20000; $2; seq 1 20000; } > suite-out.txt; git add suite-out.txt"; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/$1-implementer.sh"
}
ticket 49; cp "$tmp/breaks.sh" "$tmp/answers/49-implementer.sh"
ticket 50; long 50 'echo "FAIL HiddenTest: expected 1"'
ticket 51; long 51 'seq -f "error number %.0f, one of very many" 1 5000'
for n in 49 50 51; do answer "$n-judge-failures" "$old"; done
suite='test ! -f suite-out.txt || { cat suite-out.txt; exit 1; }'
with_suite() { settings "{\"max_fix_rounds\":0,\"mode\":\"$1\",\"test_command\":\"$2\"}"; }
with_suite light "$suite"; start 41 42 43 44 47 50 51
with_suite full "if [ ! -f ../48-again ]; then touch ../48-again; exit 124; fi; $suite"; start 48
# From here tickets start at a commit whose suite result is kept.
git -C "$main" commit -q --allow-empty -m two; mkdir -p "$runs/suite"
printf 'exit code: 1\nBaselineTest: was already broken\n' > "$runs/suite/$(git -C "$main" rev-parse HEAD).txt"
with_suite full "$suite"; start 45
with_suite full "if [ ! -f ../49-again ]; then touch ../49-again; exit 124; fi; $suite"; start 49
wait_done 41 42 43 44 45 47 48 49 50 51
failures='s.status+" "+s.suite+" "+s.suite_failures.join()'
expect "already there: the suite counts as passed" is "$(state 41 "$failures")" 'done pass '
expect "...with the reason"              is "$(state 41 's.suite_reason')" 'SomeTest failed before'
expect "the question has the output"     file_has "$(asked 41 failures)" 'SomeTest: expected 1'
expect "...and the known failures"       file_has "$(asked 41 failures)" 'Known failures: OldKnownTest'
expect "no kept result: compared with those" file_has "$(asked 41 failures)" 'known failures listed under **Testing**'
expect "new: blocked"                    is "$(state 42 "$failures")" 'blocked fail SomeTest: expected 1'
expect "...named in the report"          file_has "$runs/42/report.md" '- SomeTest: expected 1'
expect "two bad answers: new"            is "$(state 43 's.status+" "+s.suite+" "+s.suite_failures.length')" 'blocked fail 1'
expect "...after two calls"              is "$(calls 43 judge-failures)" 2
expect "...the reason says so"           is "$(state 43 's.suite_reason.includes("no usable answer")')" true
expect "no failure named: a bad answer"  is "$(state 44 's.status+" "+s.suite')" 'blocked fail'
expect "a passing suite: no call"        is "$(calls 47 judge-failures)" 0
expect "...and it passed"                is "$(state 47 's.suite+", "+s.suite_reason')" 'pass, every test passed'
expect "a kept result: compared with it" file_has "$(asked 45 failures)" 'BaselineTest: was already broken'
expect "...not with the known failures"  file_hasnt "$(asked 45 failures)" 'known failures listed under **Testing**'
expect "judged once for a commit"        is "$(state 45 "$failures") $(calls 45 judge-failures)" 'done pass  1'
expect "the tester is told"              file_has "$tmp/out/45-tester.stdin.txt" '- SomeTest: expected 1'
expect "not judged yet: the tester gets the kept result" file_has "$tmp/out/49-tester.stdin.txt" "/runs/49/baseline.automated.txt"
expect "...in a folder it may read"      file_has "$runs/49/baseline.automated.txt" 'BaselineTest: was already broken'
expect "the report names old failures"   file_has "$runs/41/report.md" 'still fails, as before this ticket: SomeTest: expected 1'
expect "long output: its failure lines are sent" file_has "$(asked 50 failures)" 'FAIL HiddenTest: expected 1'
expect "...too many to send: taken as new" is "$(state 51 's.status+" "+s.suite+" "+s.suite_failures.length')" 'blocked fail 1'
expect "first failing in the test step"  is "$(state 48 "$failures") $(calls 48 judge-failures)" 'blocked fail SomeTest: expected 1 1'

printf '\n%s judgment tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
