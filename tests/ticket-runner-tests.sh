#!/usr/bin/env bash
# Tests for ticket-runner.js and process-lock.js. run-tests.sh runs this too; on its own:
# bash tests/ticket-runner-tests.sh. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js"
tmp="$here/.tmp-ticket"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory/engines" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers" "$tmp/session bin"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"
on_windows=false
if [ -r "/proc/$$/winpid" ]; then on_windows=true; fi

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer
export FACTORY_WATCH=1 # the runner must ignore it
unset OPENCODE_API_KEY
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 600 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
hasnt()  { ! has "$1" "$2"; }
is()     { [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
file_hasnt() { ! file_has "$1" "$2"; }
start() { out=$(cd "$main" && node "$runner" start "$1" 2>"$tmp/stderr.txt"); rc=$?; }
# get <json file> <expression on s>
get() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$1" "$2" 2>/dev/null; }
state() { get "$runs/$1/state.json" "$2"; }
wait_until() { local i=0; while ! "$@"; do sleep 0.2; i=$((i + 1)); [ "$i" -lt 1500 ] || return 1; done; }
finished() { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; }
wait_done() { local n; for n in "$@"; do wait_until finished "$n" || printf 'ticket %s did not finish\n' "$n"; done; }
on_step() { [ "$(state "$1" 's.step')" = "$2" ] && [ -f "$tmp/out/$1-implementer.stdin.txt" ]; }
settings() { printf '{"roles":{"implementer":{"simple":"nope","complex":"local"}},"max_fix_rounds":0,"mode":"%s","review_and_test":"%s","allow":{"test":["Bash(it'"'"'s *:*)"]},"test_command":%s}\n' \
  "$1" "$2" "$3" > "$main/.factory/config.json"; }
ticket() { printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.\\n\\n- [ ] It works"%s}\n' "$1" "$1" "${2-}" > "$tmp/gh/$1.json"; }
# The warning start gives when nothing but this computer itself is in the way.
can_leave=yes
if $on_windows; then
  can_leave=$(powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$here/windows-check.ps1" -CanLeave | tr -d '\r')
  printf 'Can a process leave every job on this computer: %s\n' "$can_leave"
fi
warned_rightly() { if [ "$can_leave" = yes ]; then has "$1" '"warning":null'; else has "$1" 'may end the runner'; fi; }
git_main() { git -C "$main" "$@"; }

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
# As an older /factory:setup left it: the worktrees folder isn't named.
printf 'runs/\n' > "$main/.factory/.gitignore"
printf 'the project file\n' > "$main/.factory/project.md"
printf 'FACTORY_KEY_ENV=OPENCODE_API_KEY\n' > "$main/.factory/engines/local.env"
suite='"echo \"a  b\" '"'*'"' && test ! -f suite-fails"'
settings full parallel "$suite"
git_main add -A; git_main commit -qm one
base=$(git_main rev-parse HEAD)
printf 'mine\n' > "$main/uncommitted.txt"
before=$(git_main status --porcelain --untracked-files=all; git_main rev-parse HEAD)

cat > "$tmp/answers/implementer.sh" <<'S'
printf '%s\n' "$PATH" > "$FAKE_OUT/$ticket-path.txt"
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket now works, \"really\".
WHAT TO TEST:
1. Solo: open it -> it shows $ticket
2. Solo: close it -> it is gone
NOTES: none
COMMIT: $(git rev-parse HEAD)"
S
cat > "$tmp/answers/reviewer.sh" <<'S'
answer="VERDICT: PASS
PROBLEMS: none
CRITERIA:
- [met] it works"
S
cat > "$tmp/answers/tester.sh" <<'S'
answer="VERDICT: PASS
AUTOMATED: 1/1, new failures: none
PASSED:
- open it
FAILED:
NEEDS HUMAN:
- [Solo] listen to it -> it sounds right"
S
printf '%s\n' 'structured="{\"tested\":true,\"reason\":\"a rule changed\"}"' > "$tmp/answers/judge-testing.sh"
printf '%s\n' 'structured="{\"level\":\"complex\",\"reason\":\"a rule changes\"}"' > "$tmp/answers/judge-level.sh"
# Waits for a file named <ticket>.go.
# shellcheck disable=SC2016
hold='i=0; while [ ! -f "$FAKE_ANSWERS/$ticket.go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done'
for n in 11 16 17 18 19; do { printf '%s\n' "$hold"; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/$n-implementer.sh"; done

echo "A ticket outlives the session that started it, with that session's environment"
ticket 11 ',"parent":10'
printf '{"number":10,"title":"The plan","body":"The parent spec text"}\n' > "$tmp/gh/10.json"
ticket 12; ticket 13; ticket 14; ticket 15; ticket 16; ticket 17; ticket 18; ticket 19
secret="only-in-the-session-$$"
set -m
# shellcheck disable=SC2030
( cd "$main" && export OPENCODE_API_KEY="$secret" CLAUDE_CONFIG_DIR="$tmp/session config" PATH="$tmp/session bin:$PATH"
  bash -c 'node "$1" start 11 > "$2.part" 2>"$3"; mv "$2.part" "$2"; sleep 300' _ "$runner" "$tmp/start-11.txt" "$tmp/stderr.txt" ) &
session=$!
set +m
wait_until [ -f "$tmp/start-11.txt" ]; out=$(cat "$tmp/start-11.txt")
expect "start answers"                   has "$out" '"ok":true,"ticket":11,'
wait_until on_step 11 implement
pid=$(get "$runs/11/runner.lock" 's.pid')
expect "the lock holds the runner's id"  has "$out" "\"pid\":$pid,"
started=$(node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1]));console.log(s.started===require(process.argv[2]).startOf(s.pid))' "$runs/11/runner.lock" "$here/../runner/process-lock.js")
expect "...and its start time"           is "$started" true
if $on_windows; then
  windows=$(powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$here/windows-check.ps1" -Windows "$pid" | tr -d '\r')
  out=$windows
  expect "nothing has a window"          has "$windows" 'checked, 0 with a window'
  expect "...the step was looked at too" [ "${windows%% *}" -ge 4 ]
  commands=$(powershell.exe -NoProfile -Command '(Get-CimInstance Win32_Process).CommandLine')
  taskkill //F //T //PID "$(cat "/proc/$session/winpid")" > /dev/null 2>&1
else
  commands=$(ps -A -ww -o args)
fi
out=$commands
expect "the command lines are seen"      has "$commands" 'ticket-runner.js'
expect "...and don't have the key"       hasnt "$commands" "$secret"
out=""
{ kill -KILL -- "-$session"; wait "$session"; } 2>/dev/null

start 11
expect "a second runner is refused"      is "$rc" 1
expect "...because of the lock"          has "$out" '"refused":"lock"'
expect "...naming the live process"      file_has "$tmp/stderr.txt" "live runner: process $pid, on implement"
expect "...and how to stop it"           file_has "$tmp/stderr.txt" 'Or stop it: '
touch "$tmp/answers/11.go"
wait_done 11
out=$(cat "$runs/11/report.md" "$runs/11/runner.log" 2>/dev/null)
expect "it finishes after its parent is killed" is "$(state 11 's.status')" "done"
expect "the engine key reached the worker" file_has "$tmp/out/11-implementer.env.txt" "ANTHROPIC_AUTH_TOKEN=$secret"
expect "...CLAUDE_CONFIG_DIR too"        file_has "$tmp/out/11-implementer.env.txt" "session config"
expect "...and PATH"                     file_has "$tmp/out/11-path.txt" "session bin"
expect "the key is in no file"           is "$(grep -rlF -- "$secret" "$main")" ""

echo "Its branch, worktree, steps and report"
sha=$(git_main rev-parse factory/11)
expect "main folder unchanged"           is "$(git_main status --porcelain --untracked-files=all; git_main rev-parse HEAD)" "$before"
expect "branch made from the work branch" is "$(git_main rev-parse factory/11~1)" "$base"
expect "work branch and base recorded"   is "$(state 11 's.work_branch+" "+s.base')" "work $base"
expect "commit recorded"                 is "$(state 11 's.commit')" "$sha"
expect "worktree is on the branch"       is "$(git -C "$main/.factory/worktrees/11" symbolic-ref --short HEAD)" factory/11
expect "all three steps ran"             is "$(state 11 's.steps.map(x=>x.step+":"+x.status).sort().join()')" 'implement:ok,level-1:ok,review-1:ok,test-1:ok'
expect "a complex ticket uses that engine" is "$(state 11 's.steps.find(x=>x.step=="implement").engine')" local
expect "no step is current at the end"   is "$(state 11 's.step')" null
expect "suite passed"                    is "$(state 11 's.suite')" pass
expect "the command got there as it is"  file_has "$runs/11/test-1.automated.txt" 'a  b *'
expect "an allow rule too"               file_has "$tmp/out/11-tester.args.txt" "Bash(it's *:*)"
expect "review gets the parent spec"     file_has "$tmp/out/11-reviewer.stdin.txt" 'The parent spec text'
expect "...and the base"                 file_has "$tmp/out/11-reviewer.stdin.txt" "BASE: $base"
expect "test gets the steps to test"     file_has "$tmp/out/11-tester.stdin.txt" '1. Solo: open it -> it shows 11'
report="$runs/11/report.md"
expect "report: status"                  file_has "$report" '# #11 Ticket 11: done'
expect "report: what now works"          file_has "$report" 'Ticket 11 now works, "really".'
expect "report: commit"                  file_has "$report" "Commit: $sha on factory/11"
expect "report: checks for a person"     file_has "$report" '- [Solo] listen to it -> it sounds right'
expect "report: under one screen"        [ "$(wc -l < "$report")" -le 40 ]
expect "no answer or temporary file left" is "$(find "$runs/11" -name 'start-*' -o -name '*.tmp' -o -name '*.new' -o -name '*.after-*')" ""

echo "Starting again is refused until the last try is cleared"
start 11
expect "worktree: refused"               has "$out" '"refused":"worktree"'
expect "...nothing was changed"          is "$(state 11 's.status')" "done"
expect "...says how its last run ended"  file_has "$tmp/stderr.txt" 'how its last run ended (done)'
expect "...how to remove the worktree"   file_has "$tmp/stderr.txt" 'git worktree remove "'
expect "...how to keep the commit"       file_has "$tmp/stderr.txt" 'git branch -m factory/11 kept/11-'
printf 'x\n' > "$main/.factory/worktrees/11/left.txt"
start 11
expect "...and counts uncommitted files" has "$out" 'with 1 uncommitted file'
rm "$main/.factory/worktrees/11/left.txt"
git_main worktree remove "$main/.factory/worktrees/11"
start 11
expect "branch: refused"                 has "$out" '"refused":"branch"'
expect "...says it has commits"          has "$out" "with 1 commit your current branch doesn't have"
git_main branch -m factory/11 kept/11

# shellcheck disable=SC2031
export OPENCODE_API_KEY=test-key-0000
echo "Modes, and failures that end as blocked"
settings light parallel "$suite"; start 12
expect "warns only if it can't outlive"  warned_rightly "$out"
settings auto sequential "$suite"
{ cat "$tmp/answers/reviewer.sh"; echo 'answer="VERDICT: FAIL
PROBLEMS:
- [bug] a.js:1 wrong number -> wrong total"'; } > "$tmp/answers/13-reviewer.sh"
start 13
printf 'answer="SUMMARY: nothing to do"\n' > "$tmp/answers/14-implementer.sh"; start 14
{ printf 'touch suite-fails; git add suite-fails\n'; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/15-implementer.sh"; start 15
start 99
wait_done 12 13 14 15 99; out=$(cat "$runs"/1[2345]/runner.log)
expect "light: done without a test step" is "$(state 12 's.status+" "+s.steps.map(x=>x.step).join()')" 'done level-1,implement,review-1'
expect "...the person gets its whole list" file_has "$runs/12/report.md" '- Solo: close it -> it is gone'
expect "a failed review blocks"          is "$(state 13 's.status+" "+s.reason')" 'blocked review-1 failed'
expect "...with its problems"            file_has "$runs/13/report.md" 'wrong number -> wrong total'
expect "sequential: then no test"        is "$(state 13 's.tested+" "+s.steps.map(x=>x.step).join()')" 'true level-1,implement,testing-1,review-1'
expect "no commit blocks"                file_has "$runs/14/report.md" 'Blocked: implement ended without a commit'
expect "a failing suite blocks"          file_has "$runs/15/report.md" 'Blocked: the test suite fails'
expect "an unreadable issue blocks"      file_has "$runs/99/report.md" 'Blocked: could not read issue #99'
expect "...before a worktree is made"    [ ! -e "$main/.factory/worktrees/99" ]
# auto tests, and both checks run to their end when one fails.
settings auto parallel null
cp "$tmp/answers/13-reviewer.sh" "$tmp/answers/16-reviewer.sh"

echo "Locks"
start_of() { node -e 'console.log(require(process.argv[1]).startOf(Number(process.argv[2])))' "$here/../runner/process-lock.js" "$1"; }
mkdir -p "$runs/16" "$runs/17"
node -e 'setTimeout(() => {}, 600000)' & other=$!
other_pid=$other; if $on_windows; then other_pid=$(cat "/proc/$other/winpid"); fi
printf '{"pid":%s,"started":"%s","steps":[]}\n' "$other_pid" "$(start_of "$other_pid")" > "$runs/16/runner.lock"
start 16
expect "a live process's lock refuses"   has "$out" '"refused":"lock"'
printf '{"pid":%s,"started":"another time","steps":[]}\n' "$other_pid" > "$runs/16/runner.lock"
start 16
expect "the same id, another program: starts" has "$out" '"ok":true'
printf '{"pid":%s,"started":"x","steps":[{"name":"implement","pid":%s,"started":"%s"}]}\n' 999999 "$other_pid" "$(start_of "$other_pid")" > "$runs/17/runner.lock"
start 17
expect "a dead runner's live step refuses" file_has "$tmp/stderr.txt" "last runner is gone, but its step implement still runs (process $other_pid)"
printf 'junk' > "$runs/17/runner.lock"; start 17
expect "an unreadable lock refuses"      has "$out" "isn't readable as a lock"
{ kill -KILL "$other"; wait "$other"; } 2>/dev/null
# Eight at once find the same dead lock.
printf '{"pid":%s,"started":"another time","steps":[]}\n' "$other_pid" > "$runs/17/runner.lock"
pids=()
for i in 1 2 3 4 5 6 7 8; do (cd "$main" && node "$runner" start 17 > "$tmp/race-$i.txt" 2>/dev/null) & pids+=("$!"); done
wait "${pids[@]}"; out=$(cat "$tmp"/race-*.txt)
expect "eight starts over a dead lock: one wins" is "$(grep -c '"ok":true' <<< "$out")" 1
expect "...the lock refuses the others"  is "$(grep -c '"refused":"lock"' <<< "$out")" 7
expect "...each got an answer"           is "$(find "$runs/17" -name 'start-*')" ""
touch "$tmp/answers/16.go" "$tmp/answers/17.go"

echo "A runner that is killed"
start 18
wait_until on_step 18 implement
pid=$(get "$runs/18/runner.lock" 's.pid') step=$(get "$runs/18/runner.lock" 's.steps[0].pid')
node -e 'process.kill(Number(process.argv[1]), "SIGKILL")' "$pid"
if $on_windows; then
  step_gone() { [ "$(start_of "$step")" = null ]; }
  expect "Windows: its step ends with it" wait_until step_gone
  start 18
  expect "its lock no longer counts"     has "$out" '"refused":"worktree"'
else
  start 18
  expect "its step still holds the ticket" file_has "$tmp/stderr.txt" "its step implement still runs (process $step)"
  kill "$step"; step_gone() { [ "$(start_of "$step")" = null ]; }; wait_until step_gone
  start 18
  expect "then its lock no longer counts" has "$out" '"refused":"worktree"'
fi

if $on_windows; then
  echo "A session whose window ends everything in it"
  in_job() { # in_job <yes|no> <ticket> <until file>
    (cd "$main" && powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$here/windows-check.ps1" -Job "$1" \
      -Run "node \"$runner\" start $2 > \"$tmp/job-$2.txt\" 2> \"$tmp/stderr.txt\"" -Until "$3")
    out=$(cat "$tmp/job-$2.txt")
  }
  in_job yes 19 "$tmp/job-19.txt"
  expect "may leave: warns only if an outer job holds it" warned_rightly "$out"
  touch "$tmp/answers/19.go"; wait_done 19
  expect "...and it finishes after that" is "$(state 19 's.status')" "done"
  ticket 20; in_job no 20 "$runs/20/report.md"
  expect "may not leave: start warns"    has "$out" '"ok":true'
  expect "...in its answer"              has "$out" 'may end the runner'
  expect "...as text"                    file_has "$tmp/stderr.txt" 'Warning: Windows did not let'
  expect "...in state.json"              has "$(state 20 's.warning')" 'may end the runner'
  expect "...in report.md"               file_has "$runs/20/report.md" 'Warning: Windows did not let'
fi

wait_done 16 17
out=$(cat "$runs/16/runner.log")
expect "auto tests; a failed check waits for the other" is "$(state 16 's.status+" "+s.steps.map(x=>x.step).sort().join()')" 'blocked implement,level-1,review-1,test-1,testing-1'
expect "no test command is no problem"   is "$(sed -n '/^## Problems left/,$p' "$runs/17/report.md" | sed -n 3p)" 'None.'

echo "It only reads"
out=$(cat "$tmp/gh/calls.txt")
expect "GitHub: nothing but reading issues" is "$(grep -cvE '^(issue view [0-9]+ --json |api repos/\{owner\}/\{repo\}/issues/[0-9]+/parent --jq)' "$tmp/gh/calls.txt")" 0
expect "main folder still unchanged"     is "$(git_main status --porcelain --untracked-files=all -- . ':!.factory/config.json'; git_main rev-parse HEAD)" "$before"

echo "Bad usage"
out=$(cd "$main" && node "$runner" start abc 2>&1); rc=$?
expect "a ticket is a number"            is "$rc" 2
out=$(cd "$main/.factory/worktrees/12" && node "$runner" start 12 2>/dev/null)
expect "not from a worktree"             has "$out" "this is a ticket's worktree"

printf '\n%s ticket runner tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
