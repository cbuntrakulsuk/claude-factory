#!/usr/bin/env bash
# Tests for what the ticket runner does when a step or a check fails: fix rounds, reruns, escalation,
# engines out of usage, blocking and leftovers. run-tests.sh runs this too; on its own:
# bash tests/recovery-tests.sh. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js"
tmp="$here/.tmp-recovery"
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
# run <settings> <ticket...>: start them side by side; the settings are read before start returns
run() {
  local n; settings "$1"; shift
  for n in "$@"; do
    printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[%s]}\n' "$n" "$n" "${labels-}" > "$tmp/gh/$n.json"
    (cd "$main" && node "$runner" start "$n" > /dev/null) || printf 'ticket %s did not start\n' "$n" &
    started+=("$n")
  done
  wait
}
started=()
state() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$runs/$1/state.json" "$2" 2>&1; }
finished() { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; }
wait_all() {
  local n i
  for n in "${started[@]}"; do
    i=0; while ! finished "$n" && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
    finished "$n" || printf 'ticket %s did not finish\n' "$n"
  done
}
steps() { state "$1" 's.steps.map(x=>x.step+":"+x.status).join(" ")'; } # in order
ran() { state "$1" 's.steps.map(x=>x.step).sort().join()'; }           # for checks that run side by side
engine() { state "$1" "s.steps.filter(x=>x.step=='$2').map(x=>x.engine).join()"; }
calls() { grep -c "^$1 $2\$" "$tmp/out/calls.txt"; }
sent() { printf '%s' "$tmp/out/$1-$2-$3.stdin.txt"; } # sent <ticket> <role> <call>
report() { printf '%s' "$runs/$1/report.md"; }
tree() { git -C "$main/.factory/worktrees/$1" "${@:2}"; }
# answer <ticket>-<role>: its script, from stdin
answer() { cat > "$tmp/answers/$1.sh"; }

git -C "$main" init -q
git -C "$main" symbolic-ref HEAD refs/heads/work
git -C "$main" config core.autocrlf false
git -C "$main" config user.name t; git -C "$main" config user.email t@t
printf 'the project file\n' > "$main/.factory/project.md"
settings '{}'
git -C "$main" add -A; git -C "$main" commit -qm one
base=$(git -C "$main" rev-parse HEAD)
printf 'mine\n' > "$main/uncommitted.txt"

# commits [<what to test>]: what an implementer does, for the scripts below. Sourced, so it sets $answer.
cat > "$tmp/commits.sh" <<'S'
commits() {
  echo "$call" >> "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work $call (#$ticket)"
  answer="SUMMARY: Ticket $ticket now works.
WHAT TO TEST:
1. ${1:-Solo: open it -> it shows $ticket}
NOTES: note $call
COMMIT: $(git rev-parse HEAD)"
}
S
export FAKE_LIB="$tmp/commits.sh"
# shellcheck disable=SC2016
lib='. "$FAKE_LIB"'
answer implementer <<< "$lib; commits"
answer reviewer <<< 'answer="VERDICT: PASS"'
answer tester <<< 'answer="VERDICT: PASS"'

# 101: the review, the test and the suite all fail once.
answer 101-implementer <<S
$lib
if [ "\$call" = 1 ]; then touch suite-fails; git add suite-fails; commits
else git rm -q suite-fails; commits "Solo: press it -> it beeps"; fi
S
answer 101-reviewer <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: FAIL
PROBLEMS:
- [bug] a.js:1 wrong number -> wrong total
SUGGESTIONS:
- [duplicate] b.js:2 reuse c"; else answer="VERDICT: PASS"; fi
S
answer 101-tester <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: FAIL
PASSED:
- it opens (saw it)
FAILED:
- it closes: it stayed open
NEEDS HUMAN:
- [Solo] listen -> it sounds right"
else answer="VERDICT: PASS
PASSED:
- it opens (saw it) (passed in an earlier round)
- it closes (saw it)
NEEDS HUMAN:
- [Solo] listen -> it sounds right"; fi
S
answer 101-judge-failures <<< 'structured="{\"new_failures\":[\"SomeTest: expected 1\"],\"old_failures\":[],\"reason\":\"new\"}"'
# 102, 103: the review never passes. 103 has a fixer.
# shellcheck disable=SC2016
bad_review='answer="VERDICT: FAIL
PROBLEMS:
- [bug] a.js:$call still wrong -> wrong total"'
answer 102-reviewer <<< "$bad_review"
answer 103-reviewer <<< "$bad_review"
# 104: the implementer's session is gone when it is asked to fix.
answer 104-reviewer <<< "if [ \"\$call\" = 1 ]; then $bad_review; else answer='VERDICT: PASS'; fi"
answer 104-implementer <<< "$lib; if [ -n \"\$resumed\" ]; then FAKE_MODE=nosession; else commits; fi"
# 105: sequential, so the first test only comes after the fix. 106: nothing but the suite fails.
cp "$tmp/answers/104-reviewer.sh" "$tmp/answers/105-reviewer.sh"
cp "$tmp/answers/101-implementer.sh" "$tmp/answers/106-implementer.sh"
cp "$tmp/answers/101-judge-failures.sh" "$tmp/answers/106-judge-failures.sh"

# Reruns. 111: the first try commits, leaves a file and runs out of turns. 112: fails twice. 113, 114: no
# commit, until asked / not even then. 115: the review gives no verdict at first. 116: a fix without a
# commit, twice. 117: the COMMIT line is wrong at first.
answer 111-implementer <<S
$lib
if [ "\$call" = 1 ]; then commits; echo half > half.txt; FAKE_MODE=maxturns
else git add half.txt; git commit -qm "The rest"; answer="SUMMARY: done
WHAT TO TEST:
1. x
COMMIT: \$(git rev-parse HEAD)"; fi
S
answer 112-implementer <<< 'FAKE_MODE=noresult'
answer 113-implementer <<< "$lib; if [ -n \"\$resumed\" ]; then commits; else answer='I am done'; fi"
answer 114-implementer <<< 'answer="I am done"'
# shellcheck disable=SC2016
answer 115-reviewer <<< 'if [ "$call" = 1 ]; then answer="Looks fine"; else answer="VERDICT: PASS"; fi'
answer 116-implementer <<< "$lib; if [ \"\$call\" = 1 ] || [ \"\$call\" = 4 ]; then commits; else answer='Nothing to fix'; fi"
answer 116-reviewer <<< "if [ \"\$call\" = 1 ]; then $bad_review; else answer='VERDICT: PASS'; fi"
answer 117-implementer <<< "$lib; if [ \"\$call\" = 1 ]; then commits; answer=\${answer/COMMIT: */COMMIT: 0123456789}; else answer=\"COMMIT: \$(git rev-parse HEAD)\"; fi"

# 118: the fix fails twice.
answer 118-reviewer <<< "$bad_review"
answer 118-implementer <<< "$lib; if [ -n \"\$resumed\" ]; then FAKE_MODE=maxturns; else commits; fi"

# 119: commits, but never ends well. 120: its worktree stops being one, so git would act on the main folder.
answer 119-implementer <<< "$lib; commits; FAKE_MODE=maxturns"
answer 120-implementer <<< 'rm .git; FAKE_MODE=noresult'

# Simple tickets. 121: implement fails twice on the simple engine, with a commit. 122: the review fails
# after one fix round. 123: only the test does. 124: escalated, and fails there too.
answer 121-implementer <<< "$lib; commits; if [ \"\$call\" -le 2 ]; then echo x > mess.txt; FAKE_MODE=maxturns; fi"
answer 122-reviewer <<< "if [ \"\$call\" -le 2 ]; then $bad_review; else answer='VERDICT: PASS'; fi"
answer 123-tester <<< "if [ \"\$call\" -le 2 ]; then answer='VERDICT: FAIL
FAILED:
- it is red'; else answer='VERDICT: PASS'; fi"
answer 124-implementer <<< 'answer="I am done"'

# Files left behind. 131: by an implement step that is fine. 132: by one that fails. 133: by the tester.
answer 131-implementer <<< "$lib; commits; echo more >> work-131.txt; echo scratch > 'left over.txt'"
answer 132-implementer <<< 'echo half > half.txt; FAKE_MODE=noresult'
answer 133-tester <<< 'echo shot > shot.txt; answer="VERDICT: PASS"'

# Usage. on <engine>: whether the step runs on that one. 141: sonnet is out. 142, 143: with no fallback
# left. 144: opus, as it is named. 145, 146: rate limits that end, or don't. 147: the runner engine is out.
# 148: the review is out while the test passes. 149: the fix moves to the fallback. 150: the reviewer's
# engine and the fallback they share are both out by the time it is needed.
cat >> "$tmp/commits.sh" <<'S'
on() { grep -qx -- "$1" "$FAKE_OUT/$ticket-$role.args.txt"; }
S
answer 150-implementer <<< "$lib; if on haiku; then FAKE_MODE=credit; else commits; fi"
# shellcheck disable=SC2016
answer 150-reviewer <<< 'if grep -qx -- sonnet "$FAKE_OUT/$ticket-$role.args.txt"; then FAKE_MODE=credit; else answer="VERDICT: PASS"; fi'
for n in 141 144; do answer "$n-implementer" <<< "$lib; if on sonnet; then FAKE_MODE=credit; else commits; fi"; done
answer 142-implementer <<< 'echo half > half.txt; FAKE_MODE=credit'
answer 143-implementer <<< 'FAKE_MODE=credit'
answer 145-implementer <<< "$lib; if [ \"\$call\" -le 2 ]; then FAKE_MODE=ratelimit; else commits; fi"
answer 146-implementer <<< "$lib; if on sonnet; then FAKE_MODE=ratelimit; else commits; fi"
answer 147-judge-testing <<< 'FAKE_MODE=credit'
answer 148-reviewer <<< 'FAKE_MODE=credit'
answer 148-tester <<< 'sleep 1; answer="VERDICT: PASS
PASSED:
- it opens"'
answer 149-implementer <<< "$lib; if on sonnet && [ -n \"\$resumed\" ]; then FAKE_MODE=credit; else commits; fi"
cp "$tmp/answers/104-reviewer.sh" "$tmp/answers/149-reviewer.sh"

# 161: a simple ticket whose COMMIT line is never right. 162: a fix whose is never. 163: a failed test that
# lists nothing. 164: sequential, and the review fails after the test did. 165: out of usage in the fix.
wrong="answer=\${answer/COMMIT: */COMMIT: 0123456789}"
answer 161-implementer <<< "$lib; if [ \"\$call\" = 1 ]; then commits; $wrong; else answer='COMMIT: 0123456789'; fi"
answer 162-implementer <<< "$lib; if [ \"\$call\" -le 2 ]; then commits; fi; if [ \"\$call\" = 2 ]; then $wrong; elif [ \"\$call\" = 3 ]; then answer='COMMIT: 0123456789'; fi"
cp "$tmp/answers/104-reviewer.sh" "$tmp/answers/162-reviewer.sh"
answer 163-implementer <<< "$lib; if [ \"\$call\" = 1 ]; then commits; else commits 'Solo: press it -> it beeps'; fi"
# shellcheck disable=SC2016
answer 163-tester <<< 'if [ "$call" = 1 ]; then answer="VERDICT: FAIL
It never opened."; else answer="VERDICT: PASS"; fi'
answer 164-reviewer <<< "if [ \"\$call\" = 1 ]; then answer='VERDICT: PASS'; else $bad_review; fi"
answer 164-tester <<< 'answer="VERDICT: FAIL
FAILED:
- it closes: it stayed open"'
answer 165-reviewer <<< "$bad_review"
answer 165-implementer <<< "$lib; if [ -n \"\$resumed\" ]; then FAKE_MODE=credit; else commits; fi"
# 166, 169: the review says the ticket itself is wrong, with fix rounds left / with none left.
# 167: an ordinary failed review still goes to a fix round. 168: the fix review says the ticket is wrong.
answer 166-reviewer <<'S'
answer="VERDICT: FAIL
PROBLEMS:
- [ticket] acceptance criteria 1 and 2 contradict each other -> no commit can meet both"
S
cp "$tmp/answers/166-reviewer.sh" "$tmp/answers/169-reviewer.sh"
answer 167-reviewer <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: FAIL
PROBLEMS:
- [spec] app.js:12 the UI omits the literal label
  [ticket] -> criterion 2 fails"; else answer="VERDICT: PASS"; fi
S
answer 170-reviewer <<'S'
answer="VERDICT: FAIL
PROBLEMS:
- [bug] app.js:1 wrong number -> wrong total
- [ticket] criteria 1 and 2 conflict
  -> one file cannot have two first lines
- [spec] app.js:3 missing label -> criterion 3 fails
CRITERIA:
- [missing] first line"
S
cp "$tmp/answers/164-tester.sh" "$tmp/answers/170-tester.sh"
answer 168-reviewer <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: FAIL
PROBLEMS:
- [bug] a.js:1 wrong number -> wrong total"; elif [ "$call" = 2 ]; then answer="VERDICT: FAIL
PROBLEMS:
- [ticket] the ticket asks for two first lines -> a person has to correct it"; else answer="VERDICT: PASS"; fi
S

suite='"test_command":"test ! -f suite-fails || { echo SomeTest: expected 1; exit 1; }"'
run "{\"mode\":\"full\",$suite}" 101
run '{"mode":"light","allow":{"implement":["Bash(mytool:*)"]}}' 102 104
run '{"mode":"light","roles":{"fixer":"opus"}}' 103
run '{"mode":"full","review_and_test":"sequential"}' 105
run "{\"mode\":\"light\",$suite}" 106
run "{\"mode\":\"light\",$suite}" 111
run '{"mode":"light"}' 112 113 114 115 116 117 118 119 120
levels='"roles":{"implementer":{"simple":"haiku","complex":"opus"},"reviewer":{"simple":"haiku","complex":"opus"}}'
labels='{"name":"factory:simple"}'
run "{\"mode\":\"light\",$levels}" 121 122 124 161
run "{\"mode\":\"full\",$levels}" 123
labels=""
wait_all
run '{"mode":"light"}' 131 132 162
run '{"mode":"full"}' 133 163
run '{"mode":"full","review_and_test":"sequential"}' 164
run '{"mode":"light"}' 166 167
labels='{"name":"factory:simple"}'
run "{\"mode\":\"light\",$levels}" 168
labels=""
run '{"mode":"full","review_and_test":"parallel"}' 170
run '{"mode":"light","max_fix_rounds":0}' 169
wait_all
# The runners below reach an engine out of usage, which is shared with the project's other runners;
# run them one at a time, clearing what they recorded before the next.
isolated() { rm -rf "$runs/engines-out"; run "$@"; wait_all; rm -rf "$runs/engines-out"; }
isolated '{"mode":"light"}' 142
isolated '{"mode":"light"}' 165
isolated '{"mode":"full","roles":{"reviewer":"opus"}}' 148
isolated '{"mode":"light","fallback":{"sonnet":"haiku"}}' 141
isolated '{"mode":"light","fallback":{"sonnet":"haiku"}}' 149
isolated '{"mode":"light","fallback":{"sonnet":"haiku","haiku":"sonnet"}}' 143
isolated '{"mode":"light","fallback":{"sonnet":"opus"}}' 144
isolated '{"mode":"light","rate_limit_wait_seconds":1}' 145
isolated '{"mode":"light","fallback":{"sonnet":"haiku"},"rate_limit_retries":1,"rate_limit_wait_seconds":1}' 146
isolated '{"mode":"auto","roles":{"runner":"opus"}}' 147
isolated '{"mode":"light","roles":{"implementer":"haiku"},"fallback":{"haiku":"opus","sonnet":"haiku"}}' 150

echo "A fix round"
expect "fix, then both checks again"     is "$(ran 101)" 'failures-1,fix-1,implement,review-1,review-2,test-1,test-2'
expect "...and the ticket is done"       is "$(state 101 's.status+" "+s.fix_rounds+" "+s.suite')" 'done 1 pass'
fix=$(sent 101 implementer 2)
expect "the fix resumes the implementer" file_has "$tmp/out/101-implementer.args.txt" 'sess-implementer'
expect "it gets the review problems"     file_has "$fix" 'wrong number -> wrong total'
expect "...the test failures"            file_has "$fix" 'it closes: it stayed open'
expect "...and the suite's new failures" file_has "$fix" 'AUTOMATED: new failures: SomeTest: expected 1'
expect "...not the suggestions"          file_hasnt "$fix" 'reuse c'
retest=$(sent 101 tester 2)
expect "the re-test has the failed step" file_has "$(sed '/^PASSED EARLIER:/,$d' "$retest" > "$tmp/list.txt"; echo "$tmp/list.txt")" 'it closes: it stayed open'
expect "...and what the fix changed"     file_has "$tmp/list.txt" 'Solo: press it -> it beeps'
expect "...not the first list"           file_hasnt "$tmp/list.txt" 'it shows 101'
expect "...what passed goes along"       file_has "$(sed -n '/^PASSED EARLIER:/,$p' "$retest" > "$tmp/earlier.txt"; echo "$tmp/earlier.txt")" 'it opens (saw it)'
expect "...and what a person must check" file_has "$tmp/earlier.txt" '[Solo] listen -> it sounds right'
rereview=$(sent 101 reviewer 2)
expect "the review covers only the fix"  file_has "$rereview" "BASE: $(git -C "$main" rev-parse factory/101~1)"
expect "...and says what it was to fix"  file_has "$rereview" 'This is a fix review'
expect "...with the problems"            file_has "$rereview" 'wrong number -> wrong total'
expect "report: the last commit"         file_has "$(report 101)" "Commit: $(git -C "$main" rev-parse factory/101)"
expect "report: a person's check, once"  is "$(grep -c 'it sounds right' "$(report 101)")" 1
expect "the suggestions are kept"        is "$(state 101 's.suggestions.length')" 1
expect "the suite alone starts a round"  is "$(ran 106) $(state 106 's.status')" 'failures-1,fix-1,implement,review-1,review-2 done'
expect "...its review says what it was to fix" file_has "$(sent 106 reviewer 2)" 'AUTOMATED: new failures: SomeTest'
expect "untested: a person gets the fix's steps too" file_has "$(report 106)" 'Solo: press it -> it beeps'

echo "Fix rounds run out"
expect "two rounds by default, then blocked" is "$(steps 102) $(state 102 's.status')" \
  'implement:ok review-1:ok fix-1:ok review-2:ok fix-2:ok review-3:ok blocked'
expect "...the second resumes too"       is "$(calls 102 implementer)" 3
expect "...with the newest problems"     file_has "$(sent 102 implementer 3)" 'a.js:2 still wrong'
expect "a fix has the implementer's rules" file_has "$tmp/out/102-implementer.args.txt" 'Bash(mytool:*)'
expect "...and the fix turn limit"       file_has "$tmp/out/102-implementer.args.txt" '120'
expect "report: why"                     file_has "$(report 102)" 'Blocked: review-3 failed, after 2 fix rounds'
expect "...what failed"                  file_has "$(report 102)" '- [bug] a.js:3 still wrong'
expect "...what was tried"               file_has "$(report 102)" '- fix-2 on sonnet'
expect "...under one screen"             [ "$(wc -l < "$(report 102)")" -le 45 ]
expect "the worktree and branch are kept" is "$(tree 102 rev-parse HEAD)" "$(git -C "$main" rev-parse factory/102)"
expect "the fixer takes the second round" is "$(engine 103 fix-1) $(engine 103 fix-2)" 'sonnet opus'
fixer=$(sent 103 implementer 3)
expect "...in a fresh session"           file_has "$fixer" '# Factory implementer'
expect "...told it takes over"           file_has "$fixer" 'tried to fix it, but the checks still fail'
expect "...with the ticket"              file_has "$fixer" 'Ticket #103: Ticket 103'
expect "...and the base"                 file_has "$fixer" "BASE: $base"
expect "a lost session: fixed in a fresh one" is "$(state 104 's.status+" "+s.fix_rounds') $(steps 104)" \
  'done 1 implement:ok review-1:ok fix-1:error fix-1:ok review-2:ok'
expect "...with the ticket"              file_has "$(sent 104 implementer 3)" 'Ticket #104: Ticket 104'
expect "sequential: no test until the review passes" is "$(steps 105)" 'implement:ok review-1:ok fix-1:ok review-2:ok test-1:ok'
expect "...then the whole list"          file_has "$(sent 105 tester 1)" 'it shows 105'

echo "Steps that fail run once more"
expect "out of turns: run again"         is "$(steps 111) $(state 111 's.status')" 'implement:max_turns implement:ok review-1:ok done'
expect "...told what is already there"   file_has "$(sent 111 implementer 2)" 'An earlier try at this step was cut off'
expect "...the suite still runs"         is "$(state 111 's.suite')" pass
expect "no result twice: blocked"        is "$(steps 112) $(state 112 's.status')" 'implement:no_result implement:no_result blocked'
expect "...with the status and why"      file_has "$(report 112)" 'Blocked: implement ended as no_result: something broke'
expect "...and what was tried"           file_has "$(report 112)" '- implement ended as no_result: something broke. Run again.'
expect "no commit: asked to finish"      is "$(steps 113) $(state 113 's.status')" 'implement:ok implement:ok review-1:ok done'
expect "...in the same session"          file_has "$(sent 113 implementer 2)" 'You ended without committing.'
expect "...once"                         is "$(calls 114 implementer) $(state 114 's.status+" "+s.reason')" '2 blocked implement ended without a commit'
expect "no verdict: run again"           is "$(steps 115) $(state 115 's.status')" 'implement:ok review-1:ok review-1:ok done'
expect "a fix without a commit uses up its round" is "$(steps 116) $(state 116 's.status+" "+s.fix_rounds')" \
  'implement:ok review-1:ok fix-1:ok fix-1:ok fix-2:ok review-2:ok done 2'
expect "a wrong COMMIT line: asked for the right one" is "$(steps 117) $(state 117 's.status')" 'implement:ok implement:ok review-1:ok done'
expect "...the first message still counts" file_has "$(report 117)" 'Ticket 117 now works.'

expect "a fix that fails twice: blocked" is "$(steps 118) $(state 118 's.status')" 'implement:ok review-1:ok fix-1:max_turns fix-1:max_turns blocked'
expect "...with what it was to fix"      file_has "$(sed -n '/^## Problems left/,/^## What was/p' "$(report 118)" > "$tmp/left.txt"; echo "$tmp/left.txt")" 'a.js:1 still wrong'

expect "a failed step's commits are in the report" file_has "$(report 119)" "Commit: $(git -C "$main" rev-parse factory/119) on"
expect "no worktree any more: blocked"   is "$(state 120 's.status')" blocked
expect "...and the user's files are not stashed" file_has "$main/uncommitted.txt" mine

expect "a COMMIT line that stays wrong: the work still counts" is "$(steps 161) $(state 161 's.status+" "+s.escalated')" \
  'implement:ok implement:ok review-1:ok done false'
expect "...the report says so"           file_has "$(report 161)" "so the branch's last commit was taken"
expect "...a fix's too"                  is "$(steps 162) $(state 162 's.status')" 'implement:ok review-1:ok fix-1:ok fix-1:ok review-2:ok done'
expect "a failed test that lists nothing: the whole list again" file_has "$(sent 163 tester 2)" 'it shows 163'
expect "sequential: a failure not tested again is kept" file_has "$(sent 164 implementer 3)" 'it closes: it stayed open (not tested again since)'
expect "...in the report too"            file_has "$(report 164)" 'it closes: it stayed open (not tested again since)'
expect "out of usage in a fix: the problems are in the report" file_has \
  "$(sed -n '/^## Problems left/,/^## What was/p' "$(report 165)" > "$tmp/left.txt"; echo "$tmp/left.txt")" 'a.js:1 still wrong'

echo "A simple ticket moves to the complex engines"
expect "implement failed twice: complex" is "$(state 121 's.steps.map(x=>x.step+":"+x.engine).join(" ")')" \
  'implement:haiku implement:haiku implement-2:opus review-1:opus'
expect "...and done"                     is "$(state 121 's.status+" "+s.level+" "+s.escalated')" 'done complex true'
expect "...from scratch"                 is "$(tree 121 show HEAD:work-121.txt)" 3
expect "...its leftovers are stashed"    file_has "$(report 121)" '"factory #121 first try leftovers": mess.txt'
expect "...the reviewed base is the clean one" is "$(git -C "$main" diff "$base" "$(state 121 's.base')" | wc -l | tr -d ' ')" 0
expect "...the earlier commits are kept" is "$(git -C "$main" rev-list --count "$base..factory/121")" 4
expect "review failed after a fix: complex" is "$(state 122 's.steps.map(x=>x.step+":"+x.engine).join(" ")')" \
  'implement:haiku review-1:haiku fix-1:haiku review-2:haiku fix-2:opus review-3:opus'
expect "...not counted as a round"       is "$(state 122 's.status+" "+s.fix_rounds')" 'done 2'
expect "only the test failed: stays simple" is "$(state 123 's.status+" "+s.level+" "+s.escalated')" 'done simple false'
expect "escalates once, then blocked"    is "$(state 124 's.status+" "+s.steps.map(x=>x.engine).join()')" 'blocked haiku,haiku,opus,opus'
expect "...the report says so"           file_has "$(report 124)" '- Moved to the complex engines: implement ended without a commit'

echo "Files left behind are stashed"
stashed() { git -C "$main" stash list | grep -cF "$1"; }
expect "the ticket goes on"              is "$(state 131 's.status')" 'done'
expect "...its worktree is clean"        is "$(tree 131 status --porcelain --untracked-files=all)" ""
expect "...the stash is there"           is "$(stashed 'factory #131 implement leftovers')" 1
expect "...the report names it and the files" file_has "$(report 131)" \
  'stashed as "factory #131 implement leftovers": work-131.txt, left over.txt'
expect "a blocked ticket's too"          is "$(state 132 's.status') $(stashed 'factory #132 blocked leftovers') $(tree 132 status --porcelain)" 'blocked 1 '
expect "...in its report"                file_has "$(report 132)" '"factory #132 blocked leftovers": half.txt'
expect "...and its worktree is kept"     is "$(tree 132 symbolic-ref --short HEAD)" factory/132
expect "the tester's too"                file_has "$(report 133)" '"factory #133 checks leftovers": shot.txt'

echo "A review that says the ticket itself is wrong"
expect "blocks at once, with no fix round" is "$(steps 166) $(state 166 's.status+" "+s.fix_rounds')" 'implement:ok review-1:ok blocked 0'
expect "...and the implementer is not called again" is "$(calls 166 implementer)" 1
expect "...with the review's reason"     is "$(state 166 's.reason')" \
  'the ticket is wrong: acceptance criteria 1 and 2 contradict each other -> no commit can meet both'
expect "...in the report too"            file_has "$(report 166)" \
  'Blocked: the ticket is wrong: acceptance criteria 1 and 2 contradict each other -> no commit can meet both'
expect "...not as a failed review"       file_hasnt "$(report 166)" 'review-1 failed'
expect "...and its problem is listed"    file_has "$(report 166)" '- [ticket] acceptance criteria 1 and 2 contradict each other -> no commit can meet both'
expect "no fix rounds left: the same reason" is "$(steps 169) $(state 169 's.status+" "+s.reason')" \
  'implement:ok review-1:ok blocked the ticket is wrong: acceptance criteria 1 and 2 contradict each other -> no commit can meet both'
expect "a fix review that says so blocks too" is "$(steps 168) $(state 168 's.status+" "+s.fix_rounds')" \
  'implement:ok review-1:ok fix-1:ok review-2:ok blocked 1'
expect "...and starts no second fix"     is "$(calls 168 implementer) $(state 168 's.reason')" \
  '2 the ticket is wrong: the ticket asks for two first lines -> a person has to correct it'
expect "...without escalating"           is "$(state 168 's.level+" "+s.escalated')" 'simple false'
reason='the ticket is wrong: criteria 1 and 2 conflict -> one file cannot have two first lines'
expect "a wrapped reason blocks despite a parallel test failure" is "$(state 170 's.status+" "+s.fix_rounds+" "+s.reason')" "blocked 0 $reason"
expect "...and reaches the report"       file_has "$(report 170)" "Blocked: $reason"
expect "...with all three findings and the test failure" is "$(state 170 's.problems.length+" "+s.problems[3]')" '4 it closes: it stayed open'
expect "an ordinary failed review still gets a fix" is "$(steps 167) $(state 167 's.status')" \
  'implement:ok review-1:ok fix-1:ok review-2:ok done'
expect "...and is not reported as a wrong ticket" file_hasnt "$(report 167)" 'the ticket is wrong'

echo "Out of usage, and rate limits"
on_engines() { state "$1" 's.steps.map(x=>x.step+":"+x.engine+":"+x.status).join(" ")'; }
expect "the fallback takes over, for the rest of the ticket" is "$(on_engines 141) $(state 141 's.status')" \
  'implement:sonnet:out_of_usage implement:haiku:ok review-1:haiku:ok done'
expect "...the report says so"           file_has "$(report 141)" 'sonnet ran out of usage in implement; haiku took over.'
expect "no fallback: not blocked"        is "$(state 142 's.status+" "+s.step') $(on_engines 142)" 'out_of_usage implement implement:sonnet:out_of_usage'
expect "...the report says which engine" file_has "$(report 142)" 'Out of usage: sonnet has none left for implement, and no fallback is set for it'
expect "...and what it said"             file_has "$(report 142)" 'Insufficient Balance'
expect "...that it isn't blocked"        file_has "$(report 142)" "The ticket isn't blocked"
expect "...its files stay where they are" is "$(tree 142 status --porcelain --untracked-files=all)" '?? half.txt'
expect "...and the report names them"    file_has "$(report 142)" 'Uncommitted files of the step that was cut off are still in the worktree: half.txt'
expect "...the runner is gone"           [ ! -e "$runs/142/runner.lock" ]
expect "fallbacks in a circle end"       is "$(on_engines 143) $(state 143 's.status')" \
  'implement:sonnet:out_of_usage implement:haiku:out_of_usage out_of_usage'
expect "opus only when it is named"      is "$(engine 144 implement) $(engine 142 implement)" 'sonnet,opus sonnet'
expect "a rate limit waits and tries again" is "$(on_engines 145) $(state 145 's.status')" \
  'implement:sonnet:rate_limited implement:sonnet:rate_limited implement:sonnet:ok review-1:sonnet:ok done'
expect "...and then counts as out of usage" is "$(on_engines 146)" \
  'implement:sonnet:rate_limited implement:sonnet:rate_limited implement:haiku:ok review-1:haiku:ok'
expect "the runner engine is out: no careful choice" is "$(state 147 's.status+" "+s.step+" "+s.tested')" 'out_of_usage testing null'
expect "the other check still ends"      is "$(state 148 's.status+" "+s.passed.join()')" 'out_of_usage it opens'
expect "a fix goes on in its session on the fallback" is "$(engine 149 fix-1) $(state 149 's.status')" 'sonnet,haiku done'
expect "...with the same task"           file_has "$(sent 149 implementer 3)" 'The checks found problems.'
expect "...as a resumed step"            file_has "$tmp/out/149-implementer.args.txt" 'sess-implementer'
expect "a fallback that is out already is passed over" is "$(on_engines 150)" \
  'implement:haiku:out_of_usage implement:opus:ok review-1:sonnet:out_of_usage review-1:opus:ok'
expect "...and the report has both"      file_has "$(report 150)" \
  'haiku ran out of usage in implement; opus took over. sonnet ran out of usage in review-1; opus took over.'

printf '\n%s recovery tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
