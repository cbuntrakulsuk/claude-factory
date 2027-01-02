#!/usr/bin/env bash
# Tests for directions given while a ticket runs. run-tests.sh runs this too; on its own:
# bash tests/steer-tests.sh [work|checks|rounds|late|merge|conflict|again|baseline|repair|usage|next]. Without a part, all run side by side, each in a project of
# its own. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).
# The fake workers give the directions themselves, so each one comes at an exact moment.

# The checks are called through expect, and answer scripts are written in single quotes.
# shellcheck disable=SC2329,SC2016
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
part=${1-}
if [ -z "$part" ]; then
  mkdir -p "$here/.tmp-steer"
  parts='work checks rounds late merge conflict again baseline repair usage next'
  for p in $parts; do bash "${BASH_SOURCE[0]}" "$p" > "$here/.tmp-steer/$p.txt" 2>&1 & pids="${pids-} $!"; done
  rc=0; for pid in $pids; do wait "$pid" || rc=1; done
  for p in $parts; do cat "$here/.tmp-steer/$p.txt"; done
  exit "$rc"
fi
runner="$here/../runner/ticket-runner.js" scheduler="$here/../runner/scheduler.js"
tmp="$here/.tmp-steer/$part"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer FAKE_BOARD=1
export FAKE_MAIN="$main" FAKE_DIRECTIONS="$here/../runner/directions.js"
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 400 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
is()     { out=$1; [ "$1" = "$2" ]; }
file_has()   { out=$1; [ -f "$1" ] && grep -qF -- "$2" "$1"; }
git_main() { git -C "$main" "$@"; }
get() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$1" "$2" 2>&1; }
state() { get "$runs/$1/state.json" "$2"; } # state <n> <expression on s>
ticket() { get "$runs/status/board.json" "const t=s.tickets.find(x=>x.ticket==$1);$2"; }
settings() { printf '{"mode":"full","review_and_test":"sequential","max_fix_rounds":%s,"test_command":%s}\n' "$1" "${2-null}" > "$main/.factory/config.json"; }
issue() { local n; for n in "$@"; do printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$n" "$n" > "$tmp/gh/$n.json"; done; }
# when <ticket> <role> <call> <words>: that worker's call gives this direction while it works
when() { printf 'if [ "$call" = %s ]; then (cd "$FAKE_MAIN" && echo "%s" | node "$FAKE_DIRECTIONS" add "$ticket") > "$FAKE_OUT/$ticket-%s-%s.added.json"; fi\n' \
  "$3" "$4" "$2" "$3" >> "$tmp/answers/$1-$2.sh"; }
# answers <ticket> <role>: what follows its directions, from stdin, and then the usual answer
answers() { { cat; cat "$tmp/answers/$2.sh"; } >> "$tmp/answers/$1-$2.sh"; }
begin() { (cd "$main" && node "$runner" start "$1" --branch work > /dev/null 2>"$tmp/stderr.txt"); }
ended() { local i=0; while ! { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; } && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done; }
queue() { (cd "$main" && node "$scheduler" "$@" > /dev/null 2>"$tmp/stderr.txt"); }
idle() { local i=0; while [ -e "$runs/scheduler.lock" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done; }
steps() { state "$1" 's.steps.filter(x=>x.role!=="judge").map(x=>x.step).join(" ")'; }
given() { has "$(sed -n '/^## Directions from the user$/,$p' "$tmp/out/$1-$2-$3.stdin.txt")" "$4"; } # given <ticket> <role> <call> <words>
not_given() { ! given "$@"; }
added() { get "$tmp/out/$1-$2-$3.added.json" "$4"; } # the answer that direction got: added <ticket> <role> <call> <expression on s>

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
printf 'the project file\n' > "$main/.factory/project.md"
printf '.factory/config.json\n' > "$main/.gitignore"
settings 2
cat > "$tmp/answers/implementer.sh" <<'S'
echo "$call" >> "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work $call (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
WHAT TO TEST:
1. Solo: open it $call -> it shows
COMMIT: $(git rev-parse HEAD)"
S
printf 'answer="VERDICT: PASS"\n' | tee "$tmp/answers/reviewer.sh" > "$tmp/answers/tester.sh"
git_main add -A; git_main commit -qm one

finish() {
  printf '\n%s steer %s tests passed, %s failed\n' "$pass" "$part" "$fail"
  [ "$fail" -eq 0 ]; exit
}

if [ "$part" = work ]; then
  echo "A direction during the implement step"
  issue 61
  when 61 implementer 1 "make it blue"
  answers 61 implementer < /dev/null
  begin 61; ended 61
  expect "becomes a fix step, then the usual checks" is "$(steps 61)" "implement fix-directions-1 review-1 test-1"
  expect "...that has it"                  given 61 implementer 2 "make it blue"
  expect "...and the review too"           given 61 reviewer 1 "make it blue"
  expect "fix_rounds doesn't go up"        is "$(state 61 's.status+" "+s.fix_rounds')" "done 0"
  finish
fi

# fails <ticket> <role> <call> <problem>: that check fails
fails() { printf 'if [ "$call" = %s ]; then answer="VERDICT: FAIL\n%s:\n- %s"; return; fi\n' "$3" "$([ "$2" = tester ] && echo FAILED || echo PROBLEMS)" "$4" >> "$tmp/answers/$1-$2.sh"; }

if [ "$part" = checks ]; then
  issue 62 63 64 66 67 68
  when 62 reviewer 1 "make it blue"; fails 62 reviewer 1 "[bug] a.js:1 it is shut"; answers 62 reviewer < /dev/null
  when 63 reviewer 1 "make it blue"; answers 63 reviewer < /dev/null
  when 63 tester 1 "make it loud"; answers 63 tester < /dev/null
  fails 64 reviewer 1 "[bug] a.js:1 it is shut"; answers 64 reviewer < /dev/null
  when 64 implementer 2 "make it blue"; answers 64 implementer < /dev/null
  when 66 reviewer 1 "drop the second criterion"; fails 66 reviewer 1 "[ticket] two criteria contradict"; answers 66 reviewer < /dev/null
  when 67 reviewer 1 "keep the menu"; answers 67 reviewer < /dev/null
  answers 67 implementer <<'S'
if [ "$call" = 2 ]; then answer="SUMMARY: The menu is there already.
COMMIT: $(git rev-parse HEAD)"; return; fi
S
  when 68 reviewer 2 "make it blue"
  printf 'answer="I looked at it"\n' >> "$tmp/answers/68-reviewer.sh"
  for n in 62 63 64 66 67 68; do begin "$n" & starts="${starts-} $!"; done
  # shellcheck disable=SC2086
  wait $starts
  for n in 62 63 64 66 67 68; do ended "$n"; done

  echo "A direction during a review that fails"
  expect "joins the fix round"             is "$(steps 62)" "implement review-1 fix-1 review-2 test-1"
  expect "...with what the review found"   file_has "$tmp/out/62-implementer-2.stdin.txt" "it is shut"
  expect "...and the direction"            given 62 implementer 2 "make it blue"
  expect "...which the next review gets"   given 62 reviewer 2 "make it blue"
  expect "the round counts"                is "$(state 62 's.status+" "+s.fix_rounds')" "done 1"

  echo "Directions during a review and a test that pass"
  expect "wait for both, then get one fix step" is "$(steps 63)" "implement review-1 test-1 fix-directions-1 review-2 test-2"
  expect "the test isn't held to one that isn't in yet" not_given 63 tester 1 "make it blue"
  expect "the fix step has the first"      given 63 implementer 2 "make it blue"
  expect "...and the second"               given 63 implementer 2 "make it loud"
  expect "fix_rounds doesn't go up"        is "$(state 63 's.status+" "+s.fix_rounds')" "done 0"
  expect "the state says what each step was given" is "$(state 63 '["implement","review-1","test-1","fix-directions-1","review-2","test-2"].map(x=>(s.directions_given[x]||[]).length).join(" ")')" "0 0 0 2 2 2"
  expect "...and that both are applied, once" is "$(state 63 's.directions_applied.length+" "+(s.directions_applied.join()===s.directions_given["fix-directions-1"].join())')" "2 true"

  echo "A direction during a fix round"
  expect "gets its own step before the review" is "$(steps 64)" "implement review-1 fix-1 fix-directions-1 review-2 test-1"
  expect "the review covers both steps' commits" is "$(git_main rev-list --count "$(sed -n 's/^BASE: //p' "$tmp/out/64-reviewer-2.stdin.txt")..factory/64")" 2
  expect "...and checks the problem"       file_has "$tmp/out/64-reviewer-2.stdin.txt" "it is shut"
  expect "...and the direction"            file_has "$tmp/out/64-reviewer-2.stdin.txt" "New directions from the user"
  expect "the problem isn't fixed twice"   is "$(grep -c 'it is shut' "$tmp/out/64-implementer-3.stdin.txt")" 0

  echo "A direction that settles what is wrong with the ticket"
  expect "is applied instead of blocking"  is "$(state 66 's.status')" 'done'

  echo "A direction that the work follows already"
  expect "needs no commit"                 is "$(steps 67) $(state 67 's.status')" "implement review-1 test-1 fix-directions-1 review-2 test-2 done"
  expect "...but the reviewer checks it"   file_has "$tmp/out/67-reviewer-2.stdin.txt" "There are no commits"

  echo "A direction for a ticket that blocks"
  expect "is named in the report"          file_has "$runs/68/report.md" "1 of your directions came too late"
  finish
fi

if [ "$part" = rounds ]; then
  echo "A direction when no fix round is left"
  issue 65
  settings 0
  when 65 reviewer 1 "make it blue"; fails 65 reviewer 1 "[bug] a.js:1 it is shut"; answers 65 reviewer < /dev/null
  begin 65; ended 65
  expect "still gets its fix step"         is "$(steps 65) $(state 65 's.status+" "+s.fix_rounds')" "implement review-1 fix-directions-1 review-2 test-1 done 0"
  expect "...with what the review found"   file_has "$tmp/out/65-implementer-2.stdin.txt" "it is shut"
  finish
fi

case "$part" in merge|conflict|again|baseline|repair)
  # The suite gives the one for 71 and 73, in its worktree after the merge: after every check, and before the work
  # branch moves. 72's comes during its conflict fix.
  cat > "$main/suite.sh" <<'S'
ticket=$(git symbolic-ref --short HEAD 2>/dev/null); ticket=${ticket#factory/}
if { [ "$ticket" = 71 ] || [ "$ticket" = 73 ]; } && [ ! -f "$FAKE_OUT/$ticket-suite.json" ] && git rev-parse -q --verify HEAD^2 > /dev/null; then
  (cd "$FAKE_MAIN" && echo "make it blue" | node "$FAKE_DIRECTIONS" add "$ticket") > "$FAKE_OUT/$ticket-suite.json"
fi
[ ! -f broken.txt ] || { echo "test X failed"; exit 1; }
S
  echo one > "$main/shared.txt"
  git_main add suite.sh shared.txt; git_main commit -qm suite
  settings 0 '"bash suite.sh"'
  issue 71 72 73 74 75
esac

if [ "$part" = merge ]; then
  echo "A direction after the checks passed"
  # While 71 is implemented the work branch moves, so that its merge is a real one.
  answers 71 implementer <<'S'
if [ "$call" = 1 ]; then (cd "$FAKE_MAIN" && echo x > other.txt && git add other.txt && git commit -qm other); fi
S
  queue queue 71; idle
  expect "it is merged"                    is "$(ticket 71 t.state)" merged
  expect "...after a fix step and new checks" is "$(steps 71)" "implement review-1 test-1 fix-directions-1 review-2 test-2"
  expect "...with the direction"           given 71 implementer 2 "make it blue"
  expect "...and with what it changed"     is "$(git_main show work:work-71.txt | tr '\n' ' ')" "1 2 "
  expect "its answer names the step"       is "$(get "$tmp/out/71-suite.json" 's.next_step+": "+s.says')" \
    "fix: #71 passed its checks, and gets a fix step for this before it is merged."
  out=$(cd "$main" && echo "too late" | node "$FAKE_DIRECTIONS" add 71)
  expect "a later one hears that it is merged" has "$out" '"next_step":null,"after":null,"says":"#71 is merged already'
  finish
fi

if [ "$part" = conflict ]; then
  echo "A direction during the fix of a merge conflict"
  answers 72 implementer <<'S'
if [ "$call" = 1 ]; then
  echo ticket > shared.txt; git add shared.txt; git commit -qm "Shared (#72)"
  (cd "$FAKE_MAIN" && echo user > shared.txt && git add shared.txt && git commit -qm "user's shared")
elif git rev-parse -q --verify MERGE_HEAD > /dev/null; then
  (cd "$FAKE_MAIN" && echo "make it loud" | node "$FAKE_DIRECTIONS" add 72) > "$FAKE_OUT/72-conflict.json"
  echo both > shared.txt; git add shared.txt; git commit -q --no-edit
  answer="SUMMARY: Resolved.
COMMIT: $(git rev-parse HEAD)"; return
fi
S
  queue queue 72; idle
  expect "it is merged"                    is "$(ticket 72 t.state)" merged
  expect "...after the conflict fix, and a fix step of its own" is "$(steps 72)" \
    "implement review-1 test-1 fix-merge-1 review-merge-1 fix-directions-1 review-2 test-2"
  expect "the conflict's review isn't held to it" not_given 72 reviewer 2 "make it loud"
  expect "the fix step has it"             given 72 implementer 3 "make it loud"
  finish
fi

if [ "$part" = again ]; then
  echo "A direction after the fix rounds were used up"
  settings 1 '"bash suite.sh"'
  answers 73 implementer <<'S'
if [ "$call" = 1 ]; then (cd "$FAKE_MAIN" && echo x > other.txt && git add other.txt && git commit -qm other); fi
S
  fails 73 reviewer 1 "[bug] a.js:1 it is shut"; fails 73 reviewer 3 "[bug] a.js:1 it is not blue"; answers 73 reviewer < /dev/null
  queue queue 73; idle
  expect "gets fix rounds of its own"      is "$(ticket 73 t.state) $(steps 73)" \
    "merged implement review-1 fix-1 review-2 test-1 fix-directions-1 review-3 fix-2 review-4 test-2"
  finish
fi

if [ "$part" = baseline ]; then
  echo "A direction during a conflict fix, when the work branch's own suite fails"
  answers 74 implementer <<'S'
if [ "$call" = 1 ]; then
  echo ticket > shared.txt; git add shared.txt; git commit -qm "Shared (#74)"
  (cd "$FAKE_MAIN" && echo user > shared.txt && echo x > broken.txt && git add shared.txt broken.txt && git commit -qm "user's shared")
elif git rev-parse -q --verify MERGE_HEAD > /dev/null; then
  (cd "$FAKE_MAIN" && echo "make it loud" | node "$FAKE_DIRECTIONS" add 74) > /dev/null
  echo both > shared.txt; git add shared.txt; git commit -q --no-edit
  answer="SUMMARY: Resolved.
COMMIT: $(git rev-parse HEAD)"; return
fi
S
  cat > "$tmp/answers/74-judge-failures.sh" <<'S'
if sed -n '/^BASELINE:/,$p' "$FAKE_OUT/$ticket-judge-failures.stdin.txt" | grep -q 'test X failed'; then
  structured='{"new_failures":[],"old_failures":["test X"],"reason":"it failed before"}'
else structured='{"new_failures":["test X"],"old_failures":[],"reason":"nothing to compare with"}'; fi
S
  queue queue 74; idle
  expect "what fails there isn't blamed on the ticket" is "$(ticket 74 t.state) $(state 74 s.fix_rounds)" "merged 0"
  finish
fi

if [ "$part" = repair ]; then
  echo "A direction for a ticket whose merge was blocked"
  answers 75 implementer <<'S'
if [ "$call" = 1 ]; then
  echo ticket > shared.txt; git add shared.txt; git commit -qm "Shared (#75)"
  (cd "$FAKE_MAIN" && echo user > shared.txt && git add shared.txt && git commit -qm "user's shared")
elif git rev-parse -q --verify MERGE_HEAD > /dev/null; then
  echo both > shared.txt; git add shared.txt; git commit -q --no-edit
  answer="SUMMARY: Resolved.
COMMIT: $(git rev-parse HEAD)"; return
fi
S
  # The repair is only good enough once the direction is in.
  answers 75 reviewer <<'S'
if grep -q 'This is a conflict fix review' "$FAKE_OUT/$ticket-reviewer.stdin.txt" && ! grep -q '^## Directions from the user$' "$FAKE_OUT/$ticket-reviewer.stdin.txt"; then
  answer="VERDICT: FAIL
PROBLEMS:
- [bug] shared.txt:1 a side was dropped"; return
fi
S
  queue queue 75; idle
  expect "it is blocked"                   is "$(ticket 75 t.state)" blocked
  before=$(steps 75)
  (cd "$main" && echo "keep both sides" | node "$FAKE_DIRECTIONS" add 75) > /dev/null
  queue queue 75; idle
  out=$(steps 75)
  expect "the direction comes first, then the repair's review" is "${out#"$before "}" "fix-directions-1 review-2 test-2 review-merge-0"
  expect "...and it is merged"             is "$(ticket 75 t.state)" merged
  finish
fi

if [ "$part" = late ]; then
  issue 101 102 103 104 105
  nothing='answer="SUMMARY: Nothing to change.
COMMIT: $(git rev-parse HEAD)"; return'
  # configure <mode> <rounds> <test command>, for the ticket that begins next
  configure() { printf '{"mode":"%s","review_and_test":"sequential","max_fix_rounds":%s,"test_command":%s,"rate_limit_wait_seconds":0}\n' "$@" > "$main/.factory/config.json"; }
  configure light 0 '"test ! -f broken.txt"'
  when 101 implementer 1 "keep the menu"
  printf 'if [ "$call" = 1 ]; then echo x > broken.txt; git add broken.txt; else %s; fi\n' "$nothing" | answers 101 implementer
  printf '%s\n' "structured='{\"new_failures\":[\"test X\"],\"old_failures\":[],\"reason\":\"new\"}'" > "$tmp/answers/101-judge-failures.sh"
  begin 101
  configure full 1 null
  when 102 reviewer 1 "drop the second criterion"; fails 102 reviewer 1 "[ticket] two criteria contradict"; answers 102 reviewer < /dev/null
  printf 'if [ "$call" -gt 1 ]; then %s; fi\n' "$nothing" | answers 102 implementer
  begin 102
  configure full 0 null
  when 103 implementer 1 "make it blue"; when 103 implementer 2 "make it loud"
  echo 'if [ "$call" = 2 ]; then FAKE_MODE=ratelimit; return; fi' | answers 103 implementer
  begin 103
  when 105 implementer 1 "make it blue"
  echo 'if [ "$call" = 2 ]; then answer="Let me read the files first."; return; fi' | answers 105 implementer
  begin 105
  configure auto 0 null
  when 104 reviewer 1 "add a button"; answers 104 reviewer < /dev/null
  echo 'structured="{\"tested\":$([ "$call" = 1 ] && echo false || echo true),\"reason\":\"call $call\"}"' > "$tmp/answers/104-judge-testing.sh"
  begin 104
  for n in 101 102 103 104 105; do ended "$n"; done
  echo "Directions that change nothing, come in a wait, or change what the ticket is"
  expect "a failing suite isn't forgotten" is "$(state 101 's.status+" "+s.suite')" "blocked fail"
  expect "one can settle a failed check without a commit" is "$(state 102 s.status) $(steps 102)" "done implement review-1 fix-1 review-2 test-1"
  expect "one that comes in a rate limit wait gets its own step" is "$(state 103 s.status) $(steps 103)" \
    "done implement fix-directions-1 fix-directions-1 fix-directions-2 review-1 test-1"
  expect "...and the step before doesn't have it" not_given 103 implementer 3 "make it loud"
  expect "whether to test it is asked again" is "$(state 104 s.status) $(steps 104)" "done implement review-1 fix-directions-1 review-2 test-1"
  expect "a worker that just stops is asked to finish" is "$(state 105 s.status) $(steps 105)" \
    "done implement fix-directions-1 fix-directions-1 review-1 test-1"
  finish
fi

if [ "$part" = usage ]; then
  echo "A direction for a ticket that is out of usage"
  settings 0
  printf '{"mode":"full","review_and_test":"sequential","max_fix_rounds":0,"test_command":null,"fallback":{}}\n' > "$main/.factory/config.json"
  issue 81
  printf 'if [ "$call" = 1 ]; then FAKE_MODE=credit; return; fi\n' > "$tmp/answers/81-reviewer.sh"
  answers 81 reviewer < /dev/null
  queue queue 81; idle
  expect "it stopped in its review"        is "$(ticket 81 t.state)" out_of_usage
  out=$(cd "$main" && echo "make it blue" | node "$FAKE_DIRECTIONS" add 81)
  expect "the answer names the step"       has "$out" "#81 gets a fix step for it once it goes on."
  # It runs out once more in that fix step, and picks that one up again.
  printf 'if [ "$call" = 2 ]; then FAKE_MODE=credit; return; fi\n' > "$tmp/answers/81-implementer.sh"
  answers 81 implementer < /dev/null
  queue resume; idle
  expect "its fix step is cut off"         is "$(ticket 81 t.state) $(state 81 s.step)" "out_of_usage fix-directions-1"
  queue resume; idle
  expect "it goes on with that step, and is merged" is "$(ticket 81 t.state) $(steps 81)" \
    "merged implement review-1 fix-directions-1 fix-directions-1 review-1 test-1"
  expect "the direction is applied once"   is "$(state 81 's.directions_applied.length+" "+s.direction_fixes+" "+s.fix_rounds')" "1 1 0"
  finish
fi

if [ "$part" = next ]; then
  echo "Which step gets it"
  issue 91 92
  give() { out=$(cd "$main" && echo "make it blue" | node "$FAKE_DIRECTIONS" add "$1"); }
  give 92
  expect "before the start: implement"     has "$out" '"next_step":"implement","after":"it starts"'
  for role in implementer reviewer tester; do when 91 "$role" 1 "said to the $role"; answers 91 "$role" < /dev/null; done
  when 91 implementer 2 "said during the fix"; answers 91 implementer < /dev/null
  begin 91; ended 91
  expect "during implement: a fix after it" is "$(added 91 implementer 1 s.says)" "#91 gets a fix step for it once implement ends."
  expect "during a fix: a fix after it"    is "$(added 91 implementer 2 's.next_step+", "+s.after')" "fix, fix-directions-1 ends"
  expect "during a review: a fix after it" is "$(added 91 reviewer 1 's.next_step+", "+s.after')" "fix, review-1 ends"
  expect "during a test: the same"         is "$(added 91 tester 1 's.next_step+", "+s.after')" "fix, test-1 ends"
  give 91
  expect "a finished one that nothing merges: none" has "$out" '"next_step":null'
  # at <board state> <runner status>: what a direction for 94 is told then
  at() {
    printf '{"ticket":94,"status":"%s","started":"2026-01-02","implemented_step":"implement","directions_applied":[]}\n' "$2" > "$runs/94/state.json"
    printf '{"tickets":[{"ticket":94,"state":"%s","started":"2026-01-01"}]}\n' "$1" > "$runs/status/board.json"
    give 94
  }
  mkdir -p "$runs/94" "$runs/status"
  at running 'done'
  expect "checks just passed: before the merge" has "$out" 'before it is merged'
  at out_of_usage 'done'
  expect "out of usage in its merge: the same" has "$out" '"next_step":"fix","after":"it goes on"'
  at blocked 'done'
  expect "only its merge failed: when it is queued again" has "$out" '"next_step":"fix","after":"it is queued again"'
  at blocked blocked
  expect "blocked: when it is started over" has "$out" '"next_step":"implement","after":"it is started over"'
  rm "$runs/status/board.json"
  printf '{"ticket":94,"status":"running","started":"2026-01-02","implemented_step":"implement","directions_applied":[]}\n' > "$runs/94/state.json"
  give 94
  expect "its runner is gone: the same"    has "$out" '"next_step":"implement","after":"it is started over"'
  # A scheduler is about to merge 93: whoever gives a direction just then waits to hear how that went.
  mkdir -p "$runs/93"
  printf '{"ticket":93,"status":"done","started":"2026-01-02","implemented_step":"implement","directions_applied":[]}\n' > "$runs/93/state.json"
  printf '{"tickets":[{"ticket":93,"state":"merging","started":"2026-01-01"}]}\n' > "$runs/status/board.json"
  echo closing > "$runs/93/merge-gate"
  (sleep 2; echo merged > "$runs/93/merge-gate") & give 93
  expect "during the merge itself: it waits, and says merged" has "$out" '#93 is merged already'
  echo closing > "$runs/93/merge-gate"
  (sleep 2; rm "$runs/93/merge-gate") & give 93
  expect "...or that a fix step gets it"   has "$out" 'before it is merged'
  gate() { node -e 'const d=require(process.argv[1]),c=require(process.argv[2]);console.log(d.gate(c.places(process.argv[3],93)).close())' \
    "$FAKE_DIRECTIONS" "$here/../runner/common.js" "$main"; }
  expect "a merge can't begin with one unapplied" is "$(gate) $([ -e "$runs/93/merge-gate" ] && echo shut || echo open)" "false open"
  rm "$runs/93/directions.md"; mkdir "$runs/93/directions.md"
  expect "one that can't be read stops the merge, and leaves the gate open" is "$(gate 2>/dev/null) $([ -e "$runs/93/merge-gate" ] && echo shut || echo open)" " open"
  rmdir "$runs/93/directions.md"
  expect "...and can without"              is "$(gate) $(cat "$runs/93/merge-gate")" "true closing"
  finish
fi
