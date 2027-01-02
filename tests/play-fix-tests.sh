#!/usr/bin/env bash
# Tests for play-test fixes: what the user says about a merged ticket, fixed and merged (scheduler.js fix).
# run-tests.sh runs this too; on its own: bash tests/play-fix-tests.sh [fix|still|review|branch|busy|usage|suite|late|recover].
# Without a part, all run side by side, each in a project of its own. No model calls (see fake-claude.sh) and
# no GitHub (see fake-gh.js).

# The checks are called through expect, and answer scripts are written in single quotes.
# shellcheck disable=SC2329,SC2016
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
part=${1-}
if [ -z "$part" ]; then
  mkdir -p "$here/.tmp-play-fix"
  parts='fix still review branch busy usage suite late recover'
  for p in $parts; do bash "${BASH_SOURCE[0]}" "$p" > "$here/.tmp-play-fix/$p.txt" 2>&1 & pids="${pids-} $!"; done
  rc=0; for pid in $pids; do wait "$pid" || rc=1; done
  for p in $parts; do cat "$here/.tmp-play-fix/$p.txt"; done
  exit "$rc"
fi
scheduler="$here/../runner/scheduler.js" directions="$here/../runner/directions.js"
tmp="$here/.tmp-play-fix/$part"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer FAKE_BOARD=1
export FAKE_MAIN="$main" FAKE_DIRECTIONS="$directions"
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
settings() { printf '{"mode":"full","review_and_test":"sequential","max_fix_rounds":0,"test_command":null%s}\n' "${1-}" > "$main/.factory/config.json"; }
issue() { printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$1" "$1" > "$tmp/gh/$1.json"; }
queue() { (cd "$main" && node "$scheduler" queue "$@" > /dev/null 2>"$tmp/stderr.txt"); }
fix() { local words=$1; shift; out=$(cd "$main" && node "$scheduler" fix "$@" 2>"$tmp/stderr.txt" <<< "$words"); rc=$?; } # fix <words> <ticket> [options]
idle() { local i=0; while [ -e "$runs/scheduler.lock" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done; }
steps() { state "$1" 's.steps.filter(x=>x.role!=="judge").map(x=>x.step+":"+x.engine).join(" ")'; }
sent() { echo "$tmp/out/$1-$2-$3.stdin.txt"; } # sent <ticket> <role> <call>
given() { has "$(sed -n '/^## Directions from the user$/,$p' "$(sent "$1" "$2" "$3")")" "$4"; }
base_of() { sed -n 's/^BASE: //p' "$(sent "$1" reviewer "$2")"; } # the BASE of a ticket's review call
commits() { git_main log --reverse --format=%s --no-merges "$1" | tr '\n' ' '; }
# fails <ticket> <call>: that review fails
fails() { printf 'if [ "$call" = %s ]; then answer="VERDICT: FAIL\nPROBLEMS:\n- [bug] a.js:1 it is still shut"; return; fi\n' "$2" >> "$tmp/answers/$1-reviewer.sh"; }
passes() { cat "$tmp/answers/reviewer.sh" >> "$tmp/answers/$1-reviewer.sh"; }

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
printf 'the project file\n' > "$main/.factory/project.md"
printf '.factory/config.json\n' > "$main/.gitignore"
settings ',"roles":{"implementer":"haiku","fixer":"opus"}'
cat > "$tmp/answers/implementer.sh" <<'S'
echo "$call" >> "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work $call (#$ticket)"
answer="SUMMARY: Version $call works.
WHAT TO TEST:
1. Solo: open it $call -> it shows
COMMIT: $(git rev-parse HEAD)"
S
printf 'answer="VERDICT: PASS"\n' | tee "$tmp/answers/reviewer.sh" > "$tmp/answers/tester.sh"
git_main add -A; git_main commit -qm one

finish() {
  printf '\n%s play-fix %s tests passed, %s failed\n' "$pass" "$part" "$fail"
  [ "$fail" -eq 0 ]; exit
}
another() { echo "$1" > "$main/$1.txt"; git_main add "$1.txt"; git_main commit -qm "$1"; } # a commit of someone else's

if [ "$part" = fix ]; then
  echo "What the user says about a merged ticket"
  issue 11
  (cd "$main" && node "$directions" add 11 <<< "use the blue one" > /dev/null)
  queue 11; idle
  cp "$runs/11/report.md" "$tmp/report.md"; cp "$runs/11/state.json" "$tmp/state.json"
  another other
  tip=$(git_main rev-parse work)
  fix "the door doesn't open" 11
  expect "is taken"                        has "$out" '"ok":true'
  idle
  expect "is fixed, reviewed and merged"   is "$(ticket 11 t.state) $(steps 11)" "merged fix-play-1:haiku review-1:$(state 11 's.steps.at(-1).engine')"
  expect "...on top of the current work branch" is "$(commits "$tip..work")" "Work 2 (#11) "
  expect "...with nothing that was merged reverted" is "$(git_main show work:work-11.txt | tr '\n' ' ')$(git_main show work:other.txt)" "1 2 other"
  expect "the fix has the user's words"    given 11 implementer 2 "the door doesn't open"
  expect "...as the problem to fix"        file_has "$(sent 11 implementer 2)" "$(get "$runs/11/state.json" '"the one of "+s.play.reports[0].split(" ")[0]')"
  expect "...and not the one that is in already" is "$(grep -c '^- the one of' "$(sent 11 implementer 2)")" 1
  expect "it goes on in the implementer's session" file_has "$tmp/out/11-implementer.args.txt" sess-implementer
  expect "the review has them too"         given 11 reviewer 2 "the door doesn't open"
  expect "...and only the fix's commits"   is "$(base_of 11 2)" "$tip"
  expect "it isn't a fix round"            is "$(state 11 s.fix_rounds)" 0
  expect "the original report is kept"     cmp -s "$tmp/report.md" "$runs/11/run-1/report.md"
  expect "...and its state"                cmp -s "$tmp/state.json" "$runs/11/run-1/state.json"
  expect "...and its steps"                [ -f "$runs/11/run-1/implement.result.json" ]
  expect "the report has what to try"      file_has "$runs/11/report.md" "open it 2"
  expect "its worktree is removed"         [ ! -e "$main/.factory/worktrees/11" ]
  finish
fi

if [ "$part" = still ]; then
  echo "The same thing is still wrong after the fix"
  issue 21
  queue 21; idle
  fix "the door is shut" 21; idle
  before=$(git_main rev-parse work)
  fix "it is still shut" 21 --still
  expect "is the second attempt"           has "$out" '"attempt":2'
  idle
  expect "goes to the fixer"               is "$(ticket 21 t.state) $(steps 21 | cut -d' ' -f1)" "merged fix-play-2:opus"
  expect "...in a session of its own"      file_has "$(sent 21 implementer 3)" "# Factory implementer"
  expect "...with the ticket text"         file_has "$(sent 21 implementer 3)" "Do the thing."
  expect "...and both things the user said" is "$(grep -c '^- the one of' "$(sent 21 implementer 3)")" 2
  expect "...and where the last try is"    file_has "$(sent 21 implementer 3)" "..$before\`"
  expect "earlier runs are all kept"       is "$(get "$runs/21/run-1/state.json" 's.steps[0].step') $(get "$runs/21/run-2/state.json" 's.steps[0].step')" "implement fix-play-1"
  before=$(git_main rev-parse work)
  fix "no, still shut" 21 --still
  expect "after two attempts it stops"     has "$rc $out" '1 {"ok":false,"refused":"attempts"'
  expect "...and says what was tried"      has "$out" "fix-play-1 on haiku"
  expect "...both times"                   has "$out" "fix-play-2 on opus"
  idle
  expect "...and starts nothing"           is "$(git_main rev-parse work)" "$before"
  fix "make it a curtain" 21
  idle
  expect "something new to try is a first attempt again" is "$(ticket 21 t.state) $(steps 21 | cut -d' ' -f1)" "merged fix-play-1:haiku"
  expect "...for only that"                is "$(grep -c '^- the one of' "$(sent 21 implementer 4)")" 1
  finish
fi

if [ "$part" = review ]; then
  issue 22; issue 23; issue 24; issue 25
  fails 22 2; passes 22
  fails 23 2; fails 23 3; passes 23
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/24-implementer.sh" <<'S'
case "$call" in 2|3) answer="SUMMARY: The door opens already."; return ;; esac
S
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/25-implementer.sh" <<'S'
[ "$call" = 1 ] || { answer="SUMMARY: Nothing to change.
COMMIT: $(git rev-parse HEAD)"; return; }
S
  queue 22 23 24 25; idle
  tip=$(git_main rev-parse work)
  fix "the door is shut" 22
  fix "the lamp is dark" 23
  fix "the bell is silent" 24
  fix "the clock is slow" 25
  idle
  echo "A fix that fails its review"
  expect "gets a second attempt from the fixer" is "$(ticket 22 t.state) $(steps 22 | sed 's/review-\([0-9]\):[a-z]*/review-\1/g')" \
    "merged fix-play-1:haiku review-1 fix-play-2:opus review-2"
  expect "...with what the review found"   file_has "$(sent 22 implementer 3)" "it is still shut"
  expect "...and what the user said"       given 22 implementer 3 "the door is shut"
  expect "the next review covers the whole fix" is "$(git_main log --format=%s "$(base_of 22 3)..factory/22" | grep -c 'Work [23]')" 2
  expect "no fix round is used"            is "$(state 22 s.fix_rounds)" 0

  echo "A fix that ends without a commit"
  expect "goes to the fixer too"           is "$(ticket 24 t.state) $(steps 24 | cut -d' ' -f1-3)" "merged fix-play-1:haiku fix-play-1:haiku fix-play-2:opus"
  expect "...and what it said is kept"     has "$(state 24 's.tried.join()')" "It said: The door opens already."

  expect "two without one block the ticket" is "$(ticket 25 t.state) $(steps 25 | sed 's/:[a-z]*//g')" \
    "blocked fix-play-1 fix-play-1 fix-play-2 fix-play-2"

  echo "Two attempts that fail"
  expect "block the ticket"                is "$(ticket 23 t.state) $(steps 23 | wc -w | tr -d ' ')" "blocked 4"
  expect "the report says what was tried"  file_has "$runs/23/report.md" "- fix-play-1 on haiku"
  expect "...both times"                   file_has "$runs/23/report.md" "- fix-play-2 on opus"
  expect "the merged work stays as it was" is "$(git_main show work:work-23.txt)" 1
  expect "...and the tickets that were fixed have theirs" is "$(git_main show work:work-22.txt | wc -l | tr -d ' ')" 3
  fix "try a candle" 23
  expect "another fix needs its worktree out of the way" has "$rc $out" '1 {"ok":false,"refused":"ticket"'
  expect "...and the words aren't saved then" is "$(grep -c candle "$runs/23/directions.md")" 0
  failed=$(git_main rev-parse factory/23)
  git_main worktree remove "$main/.factory/worktrees/23"
  fix "try a candle" 23; idle
  expect "then it starts again"            is "$(ticket 23 t.state) $(steps 23 | cut -d' ' -f1)" "merged fix-play-1:haiku"
  expect "...still for what was never fixed" is "$(grep -c '^- the one of' "$(sent 23 implementer 4)")" 2
  expect "...without the failed attempts"  is "$(git_main show work:work-23.txt | tr '\n' ' ')" "1 4 "
  expect "...whose commits are kept"       is "$(git_main rev-parse "kept/23-$(git_main rev-parse --short "$failed")")" "$failed"
  finish
fi

if [ "$part" = branch ]; then
  echo "An old ticket branch, and a session that is gone"
  issue 31; issue 32
  fix "it is shut" 31
  expect "a ticket that isn't merged is refused" has "$rc $out" '1 {"ok":false,"refused":"ticket"'
  expect "...and nothing is saved"         [ ! -e "$runs/31/directions.md" ]
  queue 31; idle
  git_main checkout -q factory/31
  fix "it is shut" 31
  expect "the ticket's own branch isn't a work branch" has "$rc $out" '1 {"ok":false,"refused":"ticket"'
  git_main checkout -q work
  git_main worktree add -q "$tmp/mine" factory/31
  echo mine > "$tmp/mine/mine.txt"; git -C "$tmp/mine" add mine.txt; git -C "$tmp/mine" commit -qm mine
  mine=$(git_main rev-parse factory/31)
  git_main branch elsewhere work~1
  git_main checkout -q elsewhere
  fix "it is shut" 31
  expect "a branch without the ticket's work is refused" has "$out" "doesn't have that"
  git_main checkout -q work
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/31-implementer.sh" <<'S'
[ -z "$resumed" ] || { FAKE_MODE=nosession; return; }
S
  (cd "$main" && node "$directions" add 31 <<< "it is shut" > /dev/null)
  out=$(cd "$main" && node "$scheduler" fix 31 --saved < /dev/null 2>"$tmp/stderr.txt")
  expect "words that are saved already can be used" has "$out" '"ok":true'
  idle
  expect "it is fixed and merged"          is "$(ticket 31 t.state) $(git_main show work:work-31.txt | tr '\n' ' ')" "merged 1 3 "
  expect "the old branch's own commit isn't in it" is "$(git_main log --format=%s work | grep -c '^mine$')" 0
  expect "...but is kept, where it is checked out" is "$(git -C "$tmp/mine" symbolic-ref --short HEAD) $(git -C "$tmp/mine" rev-parse HEAD)" \
    "kept/31-$(git_main rev-parse --short "$mine") $mine"
  expect "the worker starts fresh, with the ticket text" file_has "$(sent 31 implementer 3)" "Do the thing."
  expect "...and the user's words"         given 31 implementer 3 "it is shut"
  out=$(cd "$main" && node "$scheduler" fix 31 --saved < /dev/null 2>"$tmp/stderr.txt"); rc=$?
  expect "nothing new to fix is refused"   has "$rc $out" "1 {\"ok\":false"
  finish
fi

if [ "$part" = busy ]; then
  echo "A fix while the rest of its command still runs"
  settings ',"max_parallel_tickets":4'
  issue 41; issue 42
  printf '{"number":43,"title":"Ticket 43","body":"Do it.\\n\\nBlocked by #41","labels":[]}\n' > "$tmp/gh/43.json"
  hold() { printf 'for _ in $(seq 1 600); do [ -f "$FAKE_OUT/%s" ] && break; sleep 0.2; done\n' "$1"; }
  { hold go-42; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/42-implementer.sh"
  { echo 'if [ "$call" = 2 ]; then'; hold go-41; echo 'fi'; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/41-implementer.sh"
  until_is() { local i=0; while [ "$(ticket "$1" "$2")" != "$3" ] && [ "$i" -lt 600 ]; do sleep 0.2; i=$((i + 1)); done; is "$(ticket "$1" "$2")" "$3"; }
  queue 41 42
  expect "the first is merged"             until_is 41 t.state merged
  first=$(ticket 41 t.command)
  fix "it is shut" 41
  expect "its fix starts beside the other" until_is 41 't.state+" "+t.step' "running fix-play-1"
  fix "and dark" 41
  expect "another one is refused meanwhile" has "$out" "isn't finished (running)"
  out=$(cd "$main" && node "$directions" add 41 <<< "and dark")
  expect "...but a direction gets a fix step" has "$out" '#41 gets a fix step for it once fix-play-1 ends.'
  queue 43
  expect "a ticket it blocked doesn't wait for the fix" until_is 43 t.state merged
  touch "$tmp/out/go-42" "$tmp/out/go-41"; idle
  expect "both are merged"                 is "$(ticket 41 t.state) $(ticket 42 t.state)" "merged merged"
  expect "...the fix with the direction"   is "$(steps 41 | sed 's/:[a-z]*//g')" "fix-play-1 fix-directions-1 review-1"
  expect "the first command's report has both, as merged" is "$(grep -cE '^- #4[12] .* merged' "$runs/commands/$first/report.md")" 2
  expect "the fix has a report of its own" [ -f "$runs/commands/$(ticket 41 t.command)/report.md" ]
  expect "...and the issue one final label" is "$(get "$tmp/gh/41.json" 's.labels.join()')" factory:needs-human
  finish
fi

if [ "$part" = usage ]; then
  echo "A fix that runs out of usage"
  settings ',"fallback":{}'
  issue 51
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/51-implementer.sh" <<'S'
if [ "$call" = 2 ]; then FAKE_MODE=credit; return; fi
S
  queue 51; idle
  fix "it is shut" 51; idle
  expect "stops in its fix step"           is "$(ticket 51 t.state) $(state 51 s.step)" "out_of_usage fix-play-1"
  (cd "$main" && node "$scheduler" resume > /dev/null 2>"$tmp/stderr.txt"); idle
  expect "goes on with that, and is merged" is "$(ticket 51 t.state) $(steps 51 | sed 's/:[a-z]*//g')" "merged fix-play-1 fix-play-1 review-1"
  expect "...as one attempt"               is "$(state 51 s.play.attempts)" 1
  expect "only the earlier run is set aside" is "$(cd "$runs/51" && echo run-*)" run-1
  finish
fi

if [ "$part" = suite ]; then
  echo "A fix that breaks the test suite, for a ticket on a simple engine"
  echo '[ ! -f broken.txt ] || { echo "test X failed"; exit 1; }' > "$main/suite.sh"
  git_main add suite.sh; git_main commit -qm suite
  printf '{"mode":"light","max_fix_rounds":0,"test_command":"bash suite.sh","roles":{"implementer":{"simple":"haiku","complex":"opus"}}}\n' > "$main/.factory/config.json"
  issue 61
  echo 'structured="{\"level\":\"simple\",\"reason\":\"small\"}"' > "$tmp/answers/61-judge-level.sh"
  echo 'structured="{\"new_failures\":[\"test X\"],\"old_failures\":[],\"reason\":\"new\"}"' > "$tmp/answers/61-judge-failures.sh"
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/61-implementer.sh" <<'S'
if [ "$call" = 2 ]; then echo x > broken.txt; git add broken.txt; fi
if [ "$call" = 3 ]; then git rm -q broken.txt; fi
S
  queue 61; idle
  fix "it is shut" 61; idle
  expect "gets a second attempt, on the complex engine" is "$(ticket 61 t.state) $(steps 61 | tr ' ' '\n' | grep fix | tr '\n' ' ')" "merged fix-play-1:haiku fix-play-2:opus "
  expect "...with what failed"             file_has "$(sent 61 implementer 3)" "new failures: test X"
  expect "the level isn't judged again"    is "$(grep -c '^61 judge-level$' "$tmp/out/calls.txt")" 1
  expect "the suite passed on what was merged" file_has "$runs/61/report.md" "The test suite passed on exactly this commit."
  finish
fi

if [ "$part" = late ]; then
  echo "A direction after a fix passed on its second attempt"
  cat > "$main/suite.sh" <<'S'
if [ ! -f "$FAKE_OUT/told" ] && git rev-parse -q --verify HEAD^2 > /dev/null; then
  touch "$FAKE_OUT/told"
  (cd "$FAKE_MAIN" && echo "make it blue" | node "$FAKE_DIRECTIONS" add 71) > /dev/null
fi
S
  git_main add suite.sh; git_main commit -qm suite
  printf '{"mode":"light","max_fix_rounds":0,"test_command":"bash suite.sh"}\n' > "$main/.factory/config.json"
  issue 71
  # While the second attempt runs the work branch moves, so that its merge is a real one.
  cat - "$tmp/answers/implementer.sh" > "$tmp/answers/71-implementer.sh" <<'S'
if [ "$call" = 3 ]; then (cd "$FAKE_MAIN" && echo x > other.txt && git add other.txt && git commit -qm other); fi
S
  fails 71 2; fails 71 4; passes 71
  queue 71; idle
  fix "it is shut" 71; idle
  expect "gets attempts of its own"        is "$(ticket 71 t.state) $(steps 71 | sed 's/:[a-z]*//g')" \
    "merged fix-play-1 review-1 fix-play-2 review-2 fix-directions-1 review-3 fix-play-3 review-4"
  finish
fi

if [ "$part" = recover ]; then
  echo "A merged worktree that can't be removed"
  issue 81; issue 82
  cat - "$tmp/answers/reviewer.sh" > "$tmp/answers/81-reviewer.sh" <<'S'
[ "$call" != 1 ] || git worktree lock .
S
  queue 81 82; idle
  fix "it is shut" 81; fix "it is dark" 82; idle
  expect "blocks the fix"                  is "$(ticket 81 t.state)" blocked
  fix "it is shut" 81
  expect "...and isn't taken for a failed merge" is "$(case "$out" in *'Only its merge failed'*) echo yes ;; *) echo no ;; esac)" no
  queue 81; idle
  expect "...also when it is queued again" is "$(ticket 81 t.state)" blocked
  git_main worktree unlock "$main/.factory/worktrees/81"
  queue 81; idle
  expect "once it can, the fix runs"       is "$(ticket 81 t.state) $(steps 81 | sed 's/:[a-z]*//g')" "merged fix-play-1 review-1"

  echo "Setting the earlier run's files aside fails halfway"
  mkdir -p "$runs/82/run-2/review-1.task.md/x"
  fix "and cold" 82; idle
  expect "blocks the fix"                  is "$(ticket 82 t.state)" blocked
  rm -r "$runs/82/run-2/review-1.task.md"
  queue 82; idle
  expect "then it runs, for only what is new" is "$(ticket 82 t.state) $(grep -c '^- the one of' "$(sent 82 implementer 3)")" "merged 1"
  finish
fi
