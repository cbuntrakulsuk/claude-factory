#!/usr/bin/env bash
# Tests for scheduler.js and merge-ticket.js. run-tests.sh runs this too; on its own:
# bash tests/scheduler-tests.sh [queue|recover|merge|branch|block|usage|files|safety|finish|parallel|stop|handoff|requeue|outage|ready|guard]. Without a part, all run side by side, each in a
# project of its own. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js). stop runs only on Windows.

# The checks are called through expect and wait_until, and answer scripts are written in single quotes.
# shellcheck disable=SC2329,SC2016
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
part=${1-}
if [ -z "$part" ]; then
  mkdir -p "$here/.tmp-scheduler"
  parts='queue recover merge branch block usage files safety finish parallel stop handoff requeue outage ready guard'
  for p in $parts; do bash "${BASH_SOURCE[0]}" "$p" > "$here/.tmp-scheduler/$p.txt" 2>&1 & pids="${pids-} $!"; done
  rc=0; for pid in $pids; do wait "$pid" || rc=1; done
  for p in $parts; do cat "$here/.tmp-scheduler/$p.txt"; done
  exit "$rc"
fi
scheduler="$here/../runner/scheduler.js"
tmp="$here/.tmp-scheduler/$part"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"
board="$runs/status/board.json"
on_windows=false
if [ -r "/proc/$$/winpid" ]; then on_windows=true; fi

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer
export FAKE_MAIN="$main"
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 400 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
hasnt()  { ! has "$1" "$2"; }
is()     { out=$1; [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
there() { local f; for f in "$@"; do [ -f "$main/$f" ] || return 1; done; }
git_main() { git -C "$main" "$@"; }
ask() { out=$(cd "$main" && node "$scheduler" "$@" 2>"$tmp/stderr.txt"); rc=$?; }
get() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$1" "$2" 2>&1; }
# ticket <n> <expression on t>, from the board
ticket() { get "$board" "const t=s.tickets.find(x=>x.ticket==$1);$2"; }
wait_until() { local i=0; while ! "$@"; do sleep 0.2; i=$((i + 1)); [ "$i" -lt 1500 ] || { echo "gave up waiting: $*"; return 1; }; done; }
idle() { [ ! -e "$runs/scheduler.lock" ]; }
on() { [ "$(ticket "$1" 't.state+" "+t.step')" = "$2" ]; }
settings() { printf '{"mode":"light","max_fix_rounds":0,"max_parallel_tickets":1,"test_command":%s}\n' "$1" > "$main/.factory/config.json"; }
issue() { local n; for n in "$@"; do printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$n" "$n" > "$tmp/gh/$n.json"; done; }
issue_with() { # issue_with <n> <body> [extra JSON members]
  node -e 'const fs=require("fs"), path=require("path"); const extra=process.argv[4]?JSON.parse("{"+process.argv[4]+"}"):{}; fs.writeFileSync(path.join(process.env.FAKE_GH, process.argv[1]+".json"), JSON.stringify({number:Number(process.argv[2]),title:"Ticket "+process.argv[2],body:process.argv[3],labels:[],...extra}));' "$1" "$1" "$2" "${3-}";
}
# before_work <ticket>: what its implementer does first, from stdin
before_work() { { cat; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/$1-implementer.sh"; }
# judge <new> <old> <ticket>: what the runner finds in a failing suite
judge() { printf 'structured="{\\"new_failures\\":[%s],\\"old_failures\\":[%s],\\"reason\\":\\"compared\\"}"\n' "$1" "$2" > "$tmp/answers/$3-judge-failures.sh"; }
# Waits for a file named <ticket>.go.
# shellcheck disable=SC2016
hold='i=0; while [ ! -f "$FAKE_ANSWERS/$ticket.go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done'
start_of() { node -e 'console.log(require(process.argv[1]).startOf(Number(process.argv[2])))' "$here/../runner/process-lock.js" "$1"; }

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
git init -q --bare "$tmp/origin.git"; git_main remote add origin "$tmp/origin.git"
printf 'the project file\n' > "$main/.factory/project.md"
printf '*.local\n.factory/config.json\n' > "$main/.gitignore"
printf 'one\n' > "$main/shared.txt"
settings '"bash suite.sh"'
cat > "$tmp/answers/implementer.sh" <<'S'
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
printf 'answer="VERDICT: PASS"\n' > "$tmp/answers/reviewer.sh"
# The suite fails on what is in fails.txt. once.sh, if there, runs first, once, at a merge commit.
cat > "$main/suite.sh" <<'S'
if [ -f "$FAKE_ANSWERS/once.sh" ] && git rev-parse -q --verify HEAD^2 > /dev/null; then
  mv "$FAKE_ANSWERS/once.sh" "$FAKE_ANSWERS/once.done"; bash "$FAKE_ANSWERS/once.done"
fi
echo "suite at $(git rev-parse HEAD)"; cat fails.txt 2>/dev/null; test ! -s fails.txt
S
git_main add -A; git_main commit -qm one

finish() {
  expect "nothing was pushed"            is "$(git -C "$tmp/origin.git" for-each-ref)" ""
  printf '\n%s scheduler %s tests passed, %s failed\n' "$pass" "$part" "$fail"
  [ "$fail" -eq 0 ]; exit
}

if [ "$part" = handoff ]; then
  echo "Command options, ready-list deduplication and one completion notice"
  export FAKE_BOARD=1
  settings null
  issue 31 32 33 34 35
  printf '%s\n' "$hold" 'if [ "$call" = 1 ]; then FAKE_MODE=credit; return; fi' | before_work 31
  printf 'answer="VERDICT: PASS\nNEEDS HUMAN:\n- Check the rendered page"\n' > "$tmp/answers/tester.sh"
  ask queue --mode full --engine implementer=opus --engine tester=haiku --fallback haiku --no-watch 31
  expect "the first command is accepted" is "$rc" 0
  wait_until on 31 'running implement'
  session="$here/../runner/session.js"
  status() { (cd "$main" && node "$session" status) > "$tmp/status.json"; get "$tmp/status.json" "$1"; }
  expect "status shows a live scheduler and the step" is "$(status 's.scheduler_running+" "+s.tickets[0].ticket+" "+s.tickets[0].step')" 'true 31 implement'
  ask queue --ready-only 31 32
  expect "a separate ready-list command is accepted" is "$rc" 0
  touch "$tmp/answers/31.go"
  wait_until idle
  expect "the ready-list command owns only its new ticket" is "$(get "$board" 'JSON.stringify(s.commands[1].tickets)')" '[32]'
  expect "full mode and tester override reach only ticket 31" is "$(get "$runs/31/state.json" 's.steps.find(x=>x.role==="test").engine')" haiku
  expect "ticket 32 uses the saved mode and remains headless" is "$(get "$runs/32/state.json" 's.mode+" "+s.tested+" "+s.watching')" 'light false false'
  expect "the override applies to fallback too" is "$(get "$runs/31/state.json" 's.steps.filter(x=>x.role==="implement").map(x=>x.engine+":"+x.status).join()')" 'opus:out_of_usage,haiku:ok'
  expect "both commands finish" is "$(get "$board" 's.commands.filter(c=>c.report).length')" 2

  # A scheduler that was killed leaves its lock and its entry on the board.
  cp "$board" "$tmp/board.json"
  node -e 'const fs=require("fs"),f=process.argv[1],s=JSON.parse(fs.readFileSync(f));s.scheduler={pid:4321,warning:null};s.tickets[0].state="running";fs.writeFileSync(f,JSON.stringify(s))' "$board"
  printf '{"pid":4321,"started":"long ago","steps":[]}\n' > "$runs/scheduler.lock"
  expect "status sees that a scheduler was killed" is "$(status 's.scheduler_running+" "+s.tickets[0].state')" 'false running'
  rm "$runs/scheduler.lock"; cp "$tmp/board.json" "$board"

  stop_hook() {
    (cd "$main" && node -e 'console.log(JSON.stringify({hook_event_name:"Stop",cwd:process.cwd(),last_assistant_message:process.argv[1],session_id:process.argv[2]}))' "$@" | node "$session" hook)
  }
  printf '{"tickets":[{"n":99,"status":"checking"}]}\n' > "$runs/state.json"
  out=$(stop_hook "Queued." first)
  expect "the hook requests notices but omits the full report" has "$out" '#31 finished, 1 check for you'
  expect "legacy work is reported" has "$out" 'state.json (1 ticket left)'
  expect "a concurrent reply cannot claim the same notices" is "$(stop_hook 'Another reply.' later)" ''
  (cd "$main" && node -e 'console.log(JSON.stringify({hook_event_name:"SessionEnd",cwd:process.cwd(),session_id:"first"}))' | node "$session" hook)
  out=$(stop_hook "A new reply." later)
  expect "closing the first session lets the next reply show the notices" has "$out" '#31 finished, 1 check for you'
  expect "all notices reach a later session" is "$(stop_hook "$(printf '#31 finished, 1 check for you\n#32 finished, 0 checks for you\nAn unfinished Factory run from an older version is saved in .factory/runs/state.json (1 ticket left).')" later)" ''
  expect "sending them again is unnecessary" is "$(stop_hook 'All set.' later)" ''
  out=$(cd "$main" && node "$session" report "$(get "$board" 's.commands[0].id')")
  expect "the report is readable by request" has "$out" 'Check the rendered page'

  printf 'FAKE_MODE=credit\n' > "$tmp/answers/33-reviewer.sh"
  ask queue 33; wait_until idle
  expect "a stopped review leaves the implementation available" is "$(ticket 33 't.state')" out_of_usage
  printf 'answer="VERDICT: PASS"\n' > "$tmp/answers/33-reviewer.sh"
  ask resume --current-branch; wait_until idle
  expect "resume finishes a ticket that stopped during review" is "$(ticket 33 't.state')" merged
  expect "resume keeps the original implementation" is "$(grep -c '^33 implementer$' "$tmp/out/calls.txt")" 1

  echo "Shutdown waits for the report and other active work"
  export FACTORY_SHUTDOWN_CMD='echo fake shutdown' FACTORY_SHUTDOWN_POLL=0.2
  printf '%s\n' "$hold" | before_work 35
  ask queue --shutdown 34
  ask queue 35
  wait_until on 35 'running implement'
  guard_status() { [ "$(get "$runs/shutdown.json" 's.status')" = "$1" ]; }
  wait_until guard_status armed
  expect "a second ticket keeps shutdown armed" guard_status armed
  touch "$tmp/answers/35.go"
  wait_until idle
  wait_until guard_status shutting_down
  expect "shutdown was triggered after reports for both tickets" is "$(get "$board" 's.commands.slice(-2).filter(c=>c.report).length')" 2
  (cd "$main" && node "$here/../runner/shutdown-guard.js" cancel) >/dev/null

  cat > "$tmp/answers/32-implementer.sh" <<'S'
echo revised > work-32.txt
git add work-32.txt
git commit -qm "Update (#32)"
answer="SUMMARY: Revised ticket 32.
COMMIT: $(git rev-parse HEAD)"
S
  ask queue --explicit 32; wait_until idle
  expect "an individually named finished ticket can run again" is "$(git_main show work:work-32.txt)" revised
  finish
fi

if [ "$part" = requeue ]; then
  echo "A resumed fix that changes nothing is not reviewed as if it had"
  printf '{"mode":"light","max_fix_rounds":2,"test_command":null}\n' > "$main/.factory/config.json"
  issue 41 42
  cat > "$tmp/answers/41-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: FAIL
PROBLEMS:
- missing null check"; else answer="VERDICT: PASS"; fi
S
  cp "$tmp/answers/41-reviewer.sh" "$tmp/answers/42-reviewer.sh"
  # Call 2 is the fix that is cut off, 3 and 4 its resumed tries, and 5 the next fix round.
  cat > "$tmp/answers/41-implementer.sh" <<'S'
case "$call" in
  1) echo work > "work-$ticket.txt"; git add .; git commit -qm "Work (#$ticket)" ;;
  2) echo half > half.txt; FAKE_MODE=credit ;;
  5) echo fixed > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Fix (#$ticket)" ;;
esac
answer="SUMMARY: Work.
COMMIT: $(git rev-parse HEAD)"
S
  cp "$tmp/answers/41-implementer.sh" "$tmp/answers/42-implementer.sh"
  ask queue 41; wait_until idle
  expect "the fix is cut off" is "$(ticket 41 't.state')" out_of_usage
  expect "...and the report says what is open" file_has "$runs/41/report.md" 'missing null check'
  ask resume; wait_until idle
  expect "another fix round follows" is "$(ticket 41 't.state') $(git_main show work:work-41.txt)" 'merged fixed'
  expect "the empty fix was not reviewed" is "$(grep -c '^41 reviewer$' "$tmp/out/calls.txt")" 2
  expect "the report leaves out what was fixed" is "$(grep -c 'missing null check\|cut off are still' "$runs/41/report.md")" 0
  expect "...and so does the combined one" is "$(grep -c 'missing null check\|cut off are still' "$(get "$board" 's.commands[0].report')")" 0

  printf '{"mode":"light","max_fix_rounds":1,"test_command":null}\n' > "$main/.factory/config.json"
  ask queue 42; wait_until idle
  ask resume; wait_until idle
  expect "without a round left it is blocked" is "$(ticket 42 't.state')" blocked
  expect "...for what the review found" has "$(ticket 42 't.problems.join()')" 'missing null check'
  expect "...and stays off the work branch" is "$(git_main ls-tree --name-only work work-42.txt)" ''
  finish
fi

if [ "$part" = outage ]; then
  printf '{"mode":"light","max_fix_rounds":0,"max_parallel_tickets":2,"test_command":null}\n' > "$main/.factory/config.json"
  issue 43 44 45 46
  once='if [ "$call" = 1 ]; then FAKE_MODE=credit; return; fi'
  echo "$once" | before_work 43
  echo "$once" | before_work 46
  printf '%s\n' "$hold" | before_work 45

  echo "An outage doesn't outlast its run"
  ask queue 43; wait_until idle
  expect "the engine runs out" is "$(ticket 43 't.state')" out_of_usage
  ask queue 44; wait_until idle
  expect "a later run tries the engine again" is "$(ticket 44 't.state') $(get "$runs/44/state.json" 's.steps[0].engine+" "+s.engines_out.length')" 'merged sonnet 0'

  echo "Options and waits of a ticket asked for again"
  export FACTORY_SHUTDOWN_CMD='echo fake shutdown' FACTORY_SHUTDOWN_POLL=0.2
  ask queue 45; wait_until on 45 'running implement'
  ask queue --explicit 43 --engine implementer=opus --shutdown --wait 43:45:src/audio.js
  waits() { [ "$(ticket 43 't.state+" "+t.waits_on.map(w=>w.ticket+w.files.join()).join()')" = 'waiting 45src/audio.js' ]; }
  expect "the wait is kept" wait_until waits
  armed() { [ "$(get "$board" 'Number.isInteger(s.commands[0].shutdown_guard)')" = true ]; }
  expect "a guard is armed for its command" wait_until armed
  expect "...and it waits" has "$(ticket 43 't.waits_for.why')" 'src/audio.js'
  touch "$tmp/answers/45.go"; wait_until idle
  (cd "$main" && node "$here/../runner/shutdown-guard.js" cancel) >/dev/null
  expect "it is merged" is "$(ticket 43 't.state')" merged
  expect "...by the engine asked for" is "$(get "$runs/43/state.json" 's.steps.filter(x=>x.step==="implement").at(-1).engine')" opus

  echo "A ticket whose worktree was removed starts from the beginning"
  ask queue 46; wait_until idle
  expect "it is out of usage" is "$(ticket 46 't.state')" out_of_usage
  git_main worktree remove --force "$main/.factory/worktrees/46"; git_main branch -qD factory/46
  ask queue 46; wait_until idle
  expect "it is merged" is "$(ticket 46 't.state') $(git_main show work:work-46.txt)" 'merged 46'
  finish
fi

if [ "$part" = ready ]; then
  echo "Ready tickets that ended run again"
  export FAKE_BOARD=1
  settings null
  relabel() { node -e 'const fs=require("fs"),f=process.argv[1],s=JSON.parse(fs.readFileSync(f));Object.assign(s,JSON.parse(process.argv[2]));fs.writeFileSync(f,JSON.stringify(s))' "$tmp/gh/47.json" "$1"; }
  issue_with 47 'Do the thing.' '"reject":true'
  relabel '{"labels":["ready-for-agent"]}'
  printf 'answer="VERDICT: FAIL\nPROBLEMS:\n- wrong"\n' > "$tmp/answers/47-reviewer.sh"
  ask queue --ready-only 47; wait_until idle
  expect "blocked, and its label update failed" is "$(ticket 47 't.state+" "+t.final_label')" 'blocked undefined'
  git_main worktree remove --force "$main/.factory/worktrees/47"; git_main branch -qD factory/47
  relabel '{"reject":false}'
  printf 'answer="VERDICT: PASS"\n' > "$tmp/answers/47-reviewer.sh"
  ask queue --ready-only 47; wait_until idle
  expect "it runs again" is "$(ticket 47 't.state+" "+!!t.final_label')" 'merged true'
  expect "...and is no longer ready" hasnt "$(get "$tmp/gh/47.json" 's.labels.join()')" ready-for-agent

  calls() { grep -c '^47 implementer$' "$tmp/out/calls.txt"; }
  before=$(calls)
  ask queue --ready-only 47; wait_until idle
  expect "an old list doesn't run merged work again" is "$(calls)" "$before"
  cat > "$tmp/answers/47-implementer.sh" <<'S'
echo revised > work-47.txt; git add work-47.txt; git commit -qm "Update (#47)"
answer="SUMMARY: Revised.
COMMIT: $(git rev-parse HEAD)"
S
  relabel '{"labels":["ready-for-agent"]}'
  ask queue --ready-only 47; wait_until idle
  expect "marked ready again, it does" is "$(git_main show work:work-47.txt)" revised
  finish
fi

if [ "$part" = guard ]; then
  export FACTORY_SHUTDOWN_CMD='echo fake shutdown' FACTORY_SHUTDOWN_POLL=0.2
  echo "An unreadable settings file doesn't stop the scheduler from arming the guard"
  issue 48 49
  printf '{"mode":"light",}\n' > "$main/.factory/config.json"
  ask queue --shutdown 48; wait_until idle
  expect "the ticket is blocked" is "$(ticket 48 't.state')" blocked
  expect "the guard was armed" is "$(get "$board" 'Number.isInteger(s.commands[0].shutdown_guard)')" true
  expect "the command has its report" is "$(get "$board" '!!s.commands[0].report')" true
  (cd "$main" && node "$here/../runner/shutdown-guard.js" cancel) >/dev/null

  echo "A guard that can't start is in the report"
  wait_cancelled() { [ "$(get "$runs/shutdown.json" 's.status')" = cancelled ]; }
  wait_until wait_cancelled; sleep 2
  rm -f "$runs/shutdown.json"; mkdir "$runs/shutdown.json" # so no guard can save its state
  settings null
  ask queue --shutdown 49; wait_until idle
  expect "the ticket is merged" is "$(ticket 49 't.state')" merged
  expect "the report says so" file_has "$(get "$board" 's.commands[1].report')" 'The computer will not shut down'
  finish
fi

if [ "$part" = finish ]; then
  export FAKE_BOARD=1
  printf '{"close_done":true,"test_command":"bash suite.sh"}\n' > "$main/.factory/config.json"
  printf '## Docs\n\nRecord the changes.\n' > "$main/.factory/project.md"
  echo OldTest > "$main/fails.txt"; git_main add fails.txt
  git_main commit -qam docs
  cat > "$tmp/answers/docs-batch-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo docs > shared.txt
  echo work > "$FAKE_MAIN/shared.txt"; git -C "$FAKE_MAIN" commit -qam concurrent
else
  printf 'work\ndocs\n' > shared.txt
fi
git add shared.txt; git commit -qm "Docs $call"
answer="SUMMARY: documented.
COMMIT: $(git rev-parse HEAD)"
S
  judge '' '\"OldTest\"' docs-batch
  mkdir -p "$runs/status" "$runs/11"
  echo '{"number":11,"labels":["ready-for-agent","factory:reviewing","keep"]}' > "$tmp/gh/11.json"
  echo '{"labels":[],"lost":true,"reject":true}' > "$tmp/gh/12.json"
  echo '{"children":[11]}' > "$tmp/gh/10.json"
  echo '{"tested":true,"started":"2025","notes":["consolidate: helpers"],"steps":[{"engine":"fake","role":"implement","cost_usd":1,"elapsed_s":3}]}' > "$runs/11/state.json"
  cat > "$board" <<'JSON'
{"version":1,"commands":[{"id":"batch","tickets":[11,12],"expanded_parents":[10],"requested":"2025"},{"id":"legacy","tickets":[11]},{"id":"replaced","tickets":[11],"expanded_parents":[]}],
"tickets":[{"ticket":11,"command":"batch","started":"2025","state":"merged","work_branch":"work","commit":"abcdef","title":"First"},
{"ticket":12,"command":"batch","state":"blocked","branch":"factory/12","reason":"broken"}]}
JSON
  ask resume; wait_until idle
  report="$runs/commands/batch/report.md"
  expect "old failure judged for Docs" file_has "$tmp/out/calls.txt" 'docs-batch judge-failures'
  expect "historical command skipped" is "$(get "$board" 's.commands[1].historical')" true
  expect "another command cannot reuse this ticket" is "$(get "$board" '!!s.commands[2].report')" false
  expect "Docs conflict resolved" file_has "$main/shared.txt" docs
  expect "Docs resolution reviewed" file_has "$tmp/out/calls.txt" 'docs-batch reviewer'
  expect "provider cost caveat" file_has "$report" 'Provider charges may differ'
  expect "merged ticket in prompt" file_has "$tmp/out/docs-batch-implementer-1.stdin.txt" '#11 First'
  expect "blocked ticket omitted" hasnt "$(cat "$tmp/out/docs-batch-implementer-1.stdin.txt")" '#12'
  expect "done label" is "$(get "$tmp/gh/11.json" 's.labels.join()')" 'keep,factory:done'
  expect "commit comment" file_has "$tmp/gh/11.json" abcdef
  expect "expanded parent closed" is "$(get "$tmp/gh/10.json" 's.state')" closed
  expect "failed GitHub action reported" file_has "$report" 'label unavailable'
  expect "candidate reported" file_has "$report" 'consolidate: helpers'
  expect "lost reply gives one comment" is "$(get "$tmp/gh/12.json" 's.comments.length')" 1
  echo '{"children":[11,13],"state":"open"}' > "$tmp/gh/10.json"
  echo '{"number":13,"state":"open"}' > "$tmp/gh/13.json"
  node -e 'const f=process.argv[1], b=require(f); delete b.commands[0].report; delete b.commands[0].actions["close #10"]; delete b.commands[0].actions["comment #11"]; require("fs").writeFileSync(f,JSON.stringify(b))' "$board"
  ask resume; wait_until idle
  expect "new open child prevents stale parent closure" is "$(get "$tmp/gh/10.json" 's.state')" open
  expect "restart gives one comment" is "$(get "$tmp/gh/11.json" 's.comments.length')" 1
  expect "one Docs step and one fix" is "$(grep -c '^docs-batch implementer' "$tmp/out/calls.txt")" 2
  echo 'FAKE_MODE=credit' > "$tmp/answers/docs-failure-implementer.sh"
  node -e 'const f=process.argv[1], b=require(f); b.tickets[0].command="failure"; b.commands.push({id:"failure",tickets:[11],expanded_parents:[],requested:"2025"}); require("fs").writeFileSync(f,JSON.stringify(b))' "$board"
  ask resume; wait_until idle
  expect "Docs failure still gives a report" file_has "$runs/commands/failure/report.md" 'Docs: Failed'
  echo '## Docs' > "$main/.factory/project.md"; echo none >> "$main/.factory/project.md"
  echo '{"number":11,"labels":[],"rejectClose":true}' > "$tmp/gh/11.json"
  mkdir -p "$runs/14"
  echo '{"number":14,"labels":[]}' > "$tmp/gh/14.json"
  echo '{"started":"2025","tested":true,"needs_human":["[QA] Start","[QA] Stop","[Design] Review"]}' > "$runs/14/state.json"
  node -e 'const f=process.argv[1], b=require(f); b.tickets[0].command="checks";
    b.tickets.push({...b.tickets[0],ticket:14}); b.commands.push({id:"checks",tickets:[11,14],expanded_parents:[],requested:"2025"});
    require("fs").writeFileSync(f,JSON.stringify(b))' "$board"
  ask resume; wait_until idle
  report="$runs/commands/checks/report.md"
  expect "failed closure explicit" file_has "$report" 'closure failed'
  expect "checks grouped by owner" is "$(grep -cF '[QA]' "$report")" 1
  expect "checks retain ticket number" file_has "$report" '#14 Stop'
  finish
fi

if [ "$part" = queue ]; then
  export FAKE_BOARD=1
  echo '{"labels":[],"waitForRelease":true}' > "$tmp/gh/40.json"
  node -e 'const fs=require("fs"), path=require("path"), s={main:process.cwd(),progressUpdates:new Map()};
    const {progressLabels}=require(process.argv[1]);
    progressLabels(s,{ticket:40,step:"implement"});
    const folder=process.env.FAKE_GH;
    const timer=setInterval(()=>{
      if (fs.existsSync(path.join(folder,"calls.txt")) && fs.readFileSync(path.join(folder,"calls.txt"),"utf8").includes("issue edit 40")) {
        fs.writeFileSync(path.join(folder,"release"),""); clearInterval(timer);
      }
    },20);
    Promise.all(s.progressUpdates.values()).finally(()=>clearInterval(timer))' "$here/../runner/finish-command.js"
  expect "scheduler can work while a GitHub edit waits" file_has "$tmp/gh/40.json" 'factory:implementing'
  issue 41 42 43
  printf '%s\n' "$hold" | before_work 41

  echo "Requests written at the same moment"
  (cd "$main" && node "$scheduler" queue 41 42 > "$tmp/q1.txt" 2>&1) & a=$!
  (cd "$main" && node "$scheduler" queue 43 > "$tmp/q2.txt" 2>&1) & b=$!
  wait "$a" "$b"; out=$(cat "$tmp/q1.txt" "$tmp/q2.txt")
  expect "both are accepted"             is "$(grep -c '"ok":true' <<< "$out")" 2
  all_there() { [ "$(get "$board" 's.tickets.map(t=>t.ticket).sort().join()')" = 41,42,43 ]; }
  expect "...and carried out"            wait_until all_there
  expect "one command for each request"  is "$(get "$board" 's.commands.map(c=>c.tickets.join()).sort().join(" ")')" '41,42 43'
  expect "a ticket names its command"    is "$(get "$board" 's.tickets.every(t=>s.commands.find(c=>c.id==t.command).tickets.includes(t.ticket))')" true
  expect "the board has a format version" is "$(get "$board" 's.version')" 1
  first=$(get "$board" 's.tickets.find(t=>t.state=="running").ticket')
  if [ "$first" = 43 ]; then wait_until on 43 "merged null"; fi
  expect "the first ticket runs"         wait_until on 41 "running implement"
  expect "progress label while running" wait_until file_has "$tmp/gh/41.json" 'factory:implementing'
  expect "no final label while waiting" hasnt "$(cat "$tmp/gh/42.json")" 'factory:needs-human'
  expect "the next one waits for it"     is "$(ticket 42 't.state+" "+t.waits_for.tickets')" "waiting 41"
  ask queue 42 41
  expect "one scheduler answers"         is "$(get "$runs/scheduler.lock" 's.pid')" "$(node -pe 'JSON.parse(process.argv[1]).scheduler' "$out")"
  touch "$tmp/answers/41.go"
  expect "it ends when nothing is left"  wait_until idle
  expect "all are merged"                is "$(get "$board" 's.tickets.map(t=>t.ticket+t.state).sort().join()')" '41merged,42merged,43merged'
  expect "light tickets need play-tests" file_has "$tmp/gh/41.json" 'factory:needs-human'
  expect "...each listed once"           is "$(get "$board" 's.commands.at(-1).already_on_board.join()')" '42,41'
  expect "one runner at a time"          is "$(grep -c 'starting a runner' "$runs/scheduler.log")" 3
  expect "only one scheduler ran"        is "$(grep -c 'started as process' "$runs/scheduler.log")" 1
  expect "the work is on the work branch" there work-41.txt work-42.txt work-43.txt
  expect "the main folder is clean"      is "$(git_main status --porcelain)" ""
  expect "no request is left"            is "$(ls "$runs/requests")" ""
  expect "no scheduler on the board"     is "$(get "$board" 's.scheduler')" null

  echo "Bad usage"
  ask queue abc
  expect "a ticket is a number"          is "$rc" 2
  finish
fi

if [ "$part" = recover ]; then
  issue 44 45 46
  printf '%s\n' "$hold" | before_work 44
  printf 'answer="SUMMARY: nothing to do"\n' > "$tmp/answers/45-implementer.sh"

  echo "A scheduler that is killed"
  ask queue 44 45 46; before=$(git_main rev-parse HEAD)
  wait_until on 44 "running implement"
  pid=$(get "$runs/scheduler.lock" 's.pid')
  node -e 'process.kill(Number(process.argv[1]), "SIGKILL")' "$pid"
  # Another program has its process id now.
  node -e 'setTimeout(() => {}, 600000)' & other=$!
  other_pid=$other; if $on_windows; then other_pid=$(cat "/proc/$other/winpid"); fi
  printf '{"pid":%s,"started":"another time","steps":[]}\n' "$other_pid" > "$runs/scheduler.lock"
  ask resume
  expect "its lock doesn't count"        has "$out" '"ok":true'
  expect "...so another one starts"      [ "$(get "$runs/scheduler.lock" 's.pid')" != "$other_pid" ]
  printf 'not json' > "$runs/requests/0-broken.json"; touch -t 202001010000 "$runs/requests/0-broken.json"
  touch "$tmp/answers/44.go"; wait_until idle
  { kill -KILL "$other"; wait "$other"; } 2>/dev/null
  expect "it takes over the live runner" is "$(ticket 44 't.state') $(grep -c 'starting a runner for #44' "$runs/scheduler.log")" "merged 1"
  expect "a request it can't read is set aside" is "$(ls "$runs/requests")" '0-broken.json.bad'

  echo "A blocked ticket"
  expect "it is blocked, and says why"   is "$(ticket 45 't.state+": "+t.reason')" 'blocked: implement ended without a commit'
  expect "...keeps its worktree"         [ -d "$main/.factory/worktrees/45" ]
  expect "...and the next one goes on"   is "$(ticket 46 't.state')" merged
  expect "only passing work was merged"  is "$(git_main log --format=%s --no-merges "$before.." | sort | tr '\n' ' ')" 'Work (#44) Work (#46) '
  ask queue 45; wait_until idle
  expect "queued again: refused until it is cleared" has "$(ticket 45 't.state+" "+t.reason+" "+t.how_to_clear.join()')" 'git worktree remove'

  out=$(cd "$main/.factory/worktrees/45" && node "$scheduler" queue 46 2>/dev/null)
  expect "not from a worktree"           has "$out" '"ok":false'
  finish
fi

# ---------------------------------------------------------------------------------------------
issue 51 52 53 54 55 56 61 62 63 71 72 73
commit_main() { git_main commit -q -m "$1"; }
tip() { git_main rev-parse work; }

if [ "$part" = merge ]; then
echo "The work branch moved while the ticket ran, and again while the merge was tested"
before_work 51 <<'S'
echo a > "$FAKE_MAIN/a.txt"; git -C "$FAKE_MAIN" add a.txt; git -C "$FAKE_MAIN" commit -qm a
S
cat > "$tmp/answers/once.sh" <<'S'
echo b > "$FAKE_MAIN/b.txt"; git -C "$FAKE_MAIN" add b.txt; git -C "$FAKE_MAIN" commit -qm b
S
ask queue 51; wait_until idle
expect "it is merged"                    is "$(ticket 51 't.state')" merged
expect "the merge started over"          [ -f "$tmp/answers/once.done" ]
expect "the work branch is the tested commit" file_has "$runs/51/merge-2.automated.txt" "suite at $(tip)"
expect "...which has everything"         there a.txt b.txt work-51.txt
expect "...and is on the board"          is "$(ticket 51 't.commit')" "$(tip)"
expect "the report says so"              file_has "$runs/51/report.md" "Commit: $(tip) on factory/51, merged into work. Not pushed. The test suite passed on exactly this commit."
expect "...in its title"                 file_has "$runs/51/report.md" '# #51 Ticket 51: merged'
expect "its worktree is removed"         [ ! -e "$main/.factory/worktrees/51" ]
expect "...for git too"                  is "$(git_main worktree list | wc -l | tr -d ' ')" 1

echo "The user's uncommitted files are in the way"
before_work 52 <<'S'
echo theirs >> shared.txt; echo theirs > new.txt; echo theirs > secret.local
git add shared.txt new.txt; git add -f secret.local
S
echo mine >> "$main/shared.txt"; echo mine > "$main/new.txt"; echo mine > "$main/other.txt"
before=$(tip)
ask queue 52; wait_until idle
expect "the board names them"            is "$(ticket 52 't.state+" "+t.waits_for.files.sort()')" 'merging new.txt,shared.txt'
expect "nothing is changed"              is "$(tip) $(tail -n 1 "$main/shared.txt") $(cat "$main/new.txt" "$main/other.txt" | tr '\n' ' ')" "$before mine mine mine "
git_main checkout -q shared.txt; rm "$main/new.txt"; echo mine > "$main/secret.local"
ask resume; wait_until idle
expect "an ignored file counts too"      is "$(ticket 52 't.waits_for.files.join()') $(cat "$main/secret.local")" 'secret.local mine'
rm "$main/secret.local"
ask resume; wait_until idle
expect "once they are gone it is merged" is "$(ticket 52 't.state+" "+t.waits_for') $(tail -n 1 "$main/shared.txt")" 'merged null theirs'
expect "a file that isn't in the way stays" is "$(git_main status --porcelain)" '?? other.txt'
rm "$main/other.txt"
finish
fi

if [ "$part" = branch ]; then
echo "Another branch is checked out, there is no test command, and the worktree can't be removed"
settings null
if $on_windows; then
  before_work 53 <<< 'mkdir held.local'
else
  before_work 53 <<< 'mkdir held.local; touch held.local/x; chmod a-w held.local'
fi
# shellcheck disable=SC2016
printf '%s\n' 'answer="VERDICT: PASS"; : > "$FAKE_ANSWERS/53.reviewing"' "$hold" > "$tmp/answers/53-reviewer.sh"
ask queue 53
wait_until [ -f "$tmp/answers/53.reviewing" ]
git_main checkout -q -b elsewhere; before=$(tip)
tree53="$main/.factory/worktrees/53"
# What holds a file or folder has to outlast the merge on a slow machine. It is ended below.
if $on_windows; then
  (cd "$tree53/held.local" && exec node -e 'setTimeout(() => {}, 600000); require("fs").writeFileSync(process.argv[1], "")' "$tmp/holding") & holder=$!
  wait_until [ -f "$tmp/holding" ]
fi
touch "$tmp/answers/53.go"; wait_until idle
expect "the recorded branch moved"       is "$(ticket 53 't.state+" "+t.work_branch') $(git_main log -1 --format=%s work)" 'merged work Work (#53)'
expect "...and the other did not"        is "$(git_main rev-parse HEAD) $(git_main status --porcelain)" "$before "
expect "no suite ran for the merge"      [ ! -e "$runs/53/merge-1.automated.txt" ]
expect "...and the report says so"       file_has "$runs/53/report.md" 'No test command is set, so it was merged without running a test suite.'
expect "a failed removal is no failure"  [ -d "$tree53" ]
if $on_windows; then { kill -KILL "$holder"; wait "$holder"; } 2>/dev/null; sleep 1; else chmod u+w "$tree53/held.local"; fi
ask resume; wait_until idle
expect "...and is made up for later"     [ ! -e "$tree53" ]
finish
fi

if [ "$part" = usage ]; then
  echo "An engine that runs out of usage"
  before_work 61 <<'S'
echo OldTest > "$FAKE_MAIN/fails.txt"; git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qm 'a test fails'
S
  printf 'FAKE_MODE=credit\n' > "$tmp/answers/61-judge-failures.sh"
  ask queue 61 62; wait_until idle
  expect "the ticket ends as out of usage" is "$(ticket 61 't.state')" out_of_usage
  expect "no command report yet" is "$(get "$board" '!!s.commands[0].report')" false
  expect "no other is started"           is "$(ticket 62 't.state+" "+t.waits_for.tickets')" 'waiting 61'
  judge '' '\"OldTest\"' 61; judge '' '\"OldTest\"' 62
  # Someone's check-merge still runs when the scheduler comes back.
  node -e 'setTimeout(() => {}, 6000)' & other=$!
  other_pid=$other; if $on_windows; then other_pid=$(cat "/proc/$other/winpid"); fi
  printf '{"pid":%s,"started":"%s","steps":[]}\n' "$other_pid" "$(start_of "$other_pid")" > "$runs/61/runner.lock"
  ask resume; wait_until idle
  expect "resume goes on with both, once the live runner is done" is "$(ticket 61 't.state') $(ticket 62 't.state')" 'merged merged'
  expect "...without implementing again" is "$(grep -c '^61 implementer' "$tmp/out/calls.txt")" 1

  echo "A runner's lock that is damaged"
  printf '%s\n' "$hold" | before_work 63
  ask queue 63; wait_until on 63 "running implement"
  # The runner writes its lock once more when it knows when its step started.
  settled() { [ "$(get "$runs/63/runner.lock" '!!(s.steps[0]&&s.steps[0].started)')" = true ]; }; wait_until settled
  printf 'junk' > "$runs/63/runner.lock"
  expect "the ticket is blocked, not waited for" wait_until on 63 "blocked null"
  expect "...saying how to clear it"     has "$(ticket 63 't.reason+t.how_to_clear.join()')" 'delete that file'
  touch "$tmp/answers/63.go"; ended() { [ ! -e "$runs/63/runner.lock" ]; }; wait_until ended; wait_until idle
  finish
fi

if [ "$part" = files ]; then
  echo "A submodule in the worktree, and a report that can't be written"
  git init -q "$tmp/lib"; git -C "$tmp/lib" -c user.name=t -c user.email=t@t commit -q --allow-empty -m lib
  git_main -c protocol.file.allow=always submodule --quiet add "$tmp/lib" lib; commit_main 'a submodule'
  before_work 71 <<< 'git -c protocol.file.allow=always submodule --quiet update --init 2>&1'
  before_work 72 <<< 'git -c protocol.file.allow=always submodule --quiet update --init 2>&1; git -C lib -c user.name=t -c user.email=t@t commit -q --allow-empty -m new; git add lib'
  # Once 71 is merged into, its report.md can't be replaced.
  # shellcheck disable=SC2016
  printf '%s\n' 'rm "$FAKE_MAIN/.factory/runs/71/report.md"; mkdir "$FAKE_MAIN/.factory/runs/71/report.md"' > "$tmp/answers/once.sh"
  # shellcheck disable=SC2016
  { echo 'echo a > "$FAKE_MAIN/a.txt"; git -C "$FAKE_MAIN" add a.txt; git -C "$FAKE_MAIN" commit -qm a'; cat "$tmp/answers/71-implementer.sh"; } > "$tmp/answers/x"; mv "$tmp/answers/x" "$tmp/answers/71-implementer.sh"
  ask queue 71 72; wait_until idle
  expect "merged, whatever became of the report" is "$([ -f "$tmp/answers/once.done" ] && ticket 71 't.state')" merged
  expect "its worktree is removed"       [ ! -e "$main/.factory/worktrees/71" ]
  expect "one with a commit only its submodule has is kept" is "$(ticket 72 't.state') $(git -C "$main/.factory/worktrees/72/lib" log -1 --format=%s)" 'merged new'
  if $on_windows; then
    echo "A file that another program holds"
    echo one > "$main/zz-held.txt"; git_main add zz-held.txt; commit_main held
    before_work 73 <<< 'echo two > aa-new.txt; echo two > shared.txt; echo two > zz-held.txt; git add aa-new.txt shared.txt zz-held.txt'
    powershell.exe -NoProfile -Command "\$h = [IO.File]::Open('$main/zz-held.txt', 'Open', 'Read', 'Read'); Set-Content '$tmp/held' x; Start-Sleep 600" & holder=$!
    wait_until [ -f "$tmp/held" ]
    ask queue 73; wait_until idle
    ticket 73 't.state+" "+JSON.stringify(t.waits_for)'; git_main status --porcelain
    expect "git's own half-done update isn't called the user's" has "$(ticket 73 't.state+" "+t.waits_for.why')" 'merging git could only partly update'
    { kill -KILL "$holder"; wait "$holder"; } 2>/dev/null
  fi
  finish
fi

# Each test adds its own files on the work branch, so they don't depend on one another.
issue 81 82 83 84 85 86 87 88
new_file() { printf '%s\n' "$2" > "$main/$1"; git_main add "$1"; commit_main "add $1"; }

if [ "$part" = safety ]; then
  issue 89 90 91
  # Restore the persisted board/state left when a scheduler or runner is stopped.
  interrupted() {
    node -e 'const fs=require("fs"), [board,state,id,status]=process.argv.slice(1);
      const b=JSON.parse(fs.readFileSync(board)), s=JSON.parse(fs.readFileSync(state));
      b.tickets.find(t=>t.ticket===+id).state="merging";
      s.merge.status=status;
      fs.writeFileSync(board,JSON.stringify(b)); fs.writeFileSync(state,JSON.stringify(s))' \
      "$board" "$runs/$1/state.json" "$1" "$2"
    ask resume; wait_until idle
  }
  cat > "$tmp/answers/implementer.sh" <<'S'
file="$ticket.txt"
if [ "$call" = 1 ]; then
  echo ticket > "$file"; git add "$file"; git commit -qm ticket
  echo work > "$FAKE_MAIN/$file"; git -C "$FAKE_MAIN" commit -qam work
  git -C "$FAKE_MAIN" rev-parse HEAD > "$FAKE_OUT/$ticket.work"
elif [ "$ticket" = 89 ]; then
  # Stage the unresolved markers, then leave them in the retry as well.
  echo "attempt $call" >> "$file"; git add "$file"; git commit -qm unresolved
elif [ "$ticket" = 90 ]; then
  echo ticket > "$file"; git add "$file"; git commit -q --allow-empty -m rejected
else
  printf 'work\nticket\n' > "$file"; echo NewTest > fails.txt
  git add "$file" fails.txt; git commit -qm resolved
fi
answer="SUMMARY: Work.
COMMIT: $(git rev-parse HEAD)"
S
  echo "Markers cannot pass even with a passing reviewer and suite"
  new_file 89.txt base
  ask queue 89; wait_until idle
  expect "two unfinished resolutions block" is "$(ticket 89 't.state')" blocked
  expect "the marker is reported" has "$(ticket 89 't.problems.join()')" 'conflict marker'
  expect "no marker reaches work" is "$(tip) $(git_main show work:89.txt)" "$(cat "$tmp/out/89.work") work"

  echo "A rejected resolution cannot bypass review after restart or requeue"
  new_file 90.txt base
  cat > "$tmp/answers/90-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: PASS"
else answer="VERDICT: FAIL
PROBLEMS:
- work side dropped"; fi
S
  ask queue 90; wait_until idle
  expect "two rejections block" is "$(ticket 90 't.state')" blocked
  interrupted 90 blocked
  expect "a restarted scheduler respects the runner's block" is "$(ticket 90 't.state')" blocked
  ask queue 90; wait_until idle
  expect "queueing again requires review" is "$(ticket 90 't.state')" blocked
  expect "review saw both parents" file_has "$runs/90/review-merge-0.task.md" 'git diff MERGE^2 HEAD'
  expect "the rejected commit stays off work" is "$(tip) $(git_main show work:90.txt)" "$(cat "$tmp/out/90.work") work"
  printf 'answer="VERDICT: PASS"\n' > "$tmp/answers/90-reviewer.sh"
  tree="$main/.factory/worktrees/90"
  printf 'work\nticket\n' > "$tree/90.txt"; git -C "$tree" commit -qam corrected
  reviews=$(grep -c '^90 reviewer$' "$tmp/out/calls.txt")
  interrupted 90 checking
  expect "a cut-off review runs before merging" is "$(grep -c '^90 reviewer$' "$tmp/out/calls.txt")" "$((reviews+1))"
  expect "the reviewed result is merged" is "$(ticket 90 't.state') $(git_main show work:90.txt | tr '\n' ' ')" 'merged work ticket '

  echo "A first conflict fix interrupted before commit gets its merge back"
  issue 97 98
  cat > "$tmp/answers/97-implementer.sh" <<'S'
file="$ticket.txt"
if [ "$call" = 1 ]; then
  echo ticket > "$file"; git commit -qam ticket
  echo work > "$FAKE_MAIN/$file"; git -C "$FAKE_MAIN" commit -qam work
elif [ "$ticket" = 97 ]; then
  if [ "$call" = 2 ]; then FAKE_MODE=credit
  else printf 'work\nticket\n' > "$file"; git add "$file"; git commit -q --no-edit; fi
elif [ "$call" = 2 ]; then
  echo ticket > "$file"; git add "$file"; git commit -qm rejected
fi
answer="SUMMARY: Work.
COMMIT: $(git rev-parse HEAD)"
S
  cp "$tmp/answers/97-implementer.sh" "$tmp/answers/98-implementer.sh"
  new_file 97.txt base
  ask queue 97; wait_until idle
  expect "interrupted without a commit" is "$(ticket 97 't.state')" out_of_usage
  ask resume; wait_until idle
  expect "resume recreates the conflict" file_has "$runs/97/fix-merge-1.task.md" "merge is in progress"
  expect "resolution merged" is "$(ticket 97 't.state') $(git_main show work:97.txt | tr '\n' ' ')" 'merged work ticket '

  echo "A retry without a commit cannot release a rejected resolution"
  new_file 98.txt base
  cat > "$tmp/answers/98-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: PASS"
else answer="VERDICT: FAIL
PROBLEMS:
- work side dropped"; fi
S
  ask queue 98; wait_until idle
  expect "retry made no commit" is "$(get "$runs/98/state.json" 's.merge.status+" "+s.merge.fix_pending+" "+s.merge.attempt')" 'blocked true 2'
  ask queue 98; wait_until idle
  expect "requeue reviews the original resolution" file_has "$runs/98/review-merge-0.task.md" 'git diff MERGE^2 HEAD'
  expect "rejected resolution stays off work" is "$(ticket 98 't.state') $(git_main show work:98.txt)" 'blocked work'

  echo "A failing conflict fix requires the current work baseline"
  new_file 91.txt base
  judge '\"NewTest\"' '' 91
  ask queue 91; wait_until idle
  expect "the work tip was tested" file_has "$tmp/out/91-judge-failures.stdin.txt" "suite at $(cat "$tmp/out/91.work")"
  expect "the new failure blocks" is "$(ticket 91 't.state') $(tip)" "blocked $(cat "$tmp/out/91.work")"
  finish
fi

if [ "$part" = parallel ]; then
  parallel_config() { printf '%s\n' "$1" > "$main/.factory/config.json"; }
  parallel_settings() { parallel_config "{\"mode\":\"light\",\"max_fix_rounds\":0,\"test_command\":\"bash suite.sh\"${1:-}}"; }
  write_suite() { cat > "$main/suite.sh"; git_main add suite.sh; git_main commit -qm "suite for the parallel tests"; }

  echo "Up to max_parallel_tickets run side by side (default 2)"
  parallel_settings ""
  issue 101 102 103
  printf '%s\n' "$hold" | before_work 101
  printf '%s\n' "$hold" | before_work 102
  printf '%s\n' "$hold" | before_work 103
  ask queue 101 102 103
  two_going() { [ "$(get "$board" 's.tickets.filter(t=>t.state=="running"&&t.step=="implement").map(t=>t.ticket).sort().join()')" = "101,102" ]; }
  expect "two tickets run at once by default" wait_until two_going
  expect "...each in its own worktree" [ -d "$main/.factory/worktrees/101" -a -d "$main/.factory/worktrees/102" ]
  expect "the third waits for a free slot" is "$(ticket 103 't.state+" "+t.waits_for.tickets.join()')" "waiting 101,102"
  expect "...and says why" has "$(ticket 103 't.waits_for.why')" 'free slot'
  expect "...and has not started" [ ! -e "$main/.factory/worktrees/103" ]
  touch "$tmp/answers/101.go"
  refilled() { [ "$(ticket 101 't.state')" = merged ] && [ "$(ticket 102 't.state+" "+t.step')" = "running implement" ] && [ "$(ticket 103 't.state+" "+t.step')" = "running implement" ]; }
  expect "a merged ticket frees its slot for the next" wait_until refilled
  expect "no more than two run or merge at once" is "$(get "$board" 's.tickets.filter(t=>["running","merging"].includes(t.state)).length')" 2
  touch "$tmp/answers/102.go" "$tmp/answers/103.go"
  expect "all are merged" wait_until idle
  expect "...on the work branch" is "$(get "$board" 's.tickets.map(t=>t.ticket+t.state).sort().join()')" '101merged,102merged,103merged'
  expect "tickets started together share a base" is "$(get "$runs/101/state.json" 's.base')" "$(get "$runs/102/state.json" 's.base')"

  echo "Side-by-side tickets don't see each other's changes, and merges wait their turn"
  write_suite <<'S'
if git rev-parse -q --verify HEAD^2 > /dev/null; then
  touch "$FAKE_OUT/merge-entered-${PWD##*/}"
  if mkdir "$FAKE_OUT/merge-first" 2>/dev/null; then
    i=0; while [ ! -f "$FAKE_ANSWERS/merge.go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
  elif [ ! -f "$FAKE_ANSWERS/merge.go" ]; then
    touch "$FAKE_OUT/merge-overlap"
  fi
fi
test ! -s fails.txt
S
  cat > "$tmp/answers/111-implementer.sh" <<'S'
touch "$FAKE_OUT/111-started"
i=0; while [ ! -f "$FAKE_OUT/112-started" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
if [ -e b-file.txt ]; then touch "$FAKE_OUT/111-saw-112"; fi
echo one > a-file.txt; git add a-file.txt; git commit -qm "Work (#$ticket)"
echo one > "$FAKE_MAIN/from-111.txt"; git -C "$FAKE_MAIN" add from-111.txt; git -C "$FAKE_MAIN" commit -qm "Work on work (#111)"
touch "$FAKE_OUT/111-work-committed"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
  cat > "$tmp/answers/112-implementer.sh" <<'S'
touch "$FAKE_OUT/112-started"
i=0; while [ ! -f "$FAKE_OUT/111-started" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
if [ -e a-file.txt ]; then touch "$FAKE_OUT/112-saw-111"; fi
i=0; while [ ! -f "$FAKE_OUT/111-work-committed" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
echo two > b-file.txt; git add b-file.txt; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
  issue 111 112
  ask queue 111 112
  both_up() { [ -f "$tmp/out/111-started" ] && [ -f "$tmp/out/112-started" ]; }
  expect "both start together" wait_until both_up
  merges_ready() {
    [ -d "$tmp/out/merge-first" ] &&
      [ "$(get "$board" 's.tickets.filter(t=>[111,112].includes(t.ticket)&&t.state=="merging").length')" = 2 ]
  }
  expect "both reach merging while the first suite is held" wait_until merges_ready
  expect "only one merge can enter its suite" is "$(get "$board" 's.tickets.filter(t=>[111,112].includes(t.ticket)&&t.step=="suite").length')" 1
  touch "$tmp/answers/merge.go"
  expect "both finish and merge" wait_until idle
  expect "neither saw the other's changes" is "$([ -e "$tmp/out/111-saw-112" ] && echo saw || echo no) $([ -e "$tmp/out/112-saw-111" ] && echo saw || echo no)" 'no no'
  expect "both are merged with their work" is "$(ticket 111 't.state') $(ticket 112 't.state') $(git_main show work:a-file.txt) $(git_main show work:b-file.txt)" 'merged merged one two'
  both_suites_ran() { [ -f "$tmp/out/merge-entered-111" ] && [ -f "$tmp/out/merge-entered-112" ]; }
  expect "both merge suites ran" both_suites_ran
  expect "the second suite stayed out until release" [ ! -e "$tmp/out/merge-overlap" ]

  echo "A ticket waits for its blocker to be merged, then starts from the branch that has it"
  write_suite <<'S'
if git rev-parse -q --verify HEAD^2 > /dev/null && [ -f "$FAKE_ANSWERS/121-gate" ]; then
  touch "$FAKE_OUT/121-in-merge-suite"
  i=0; while [ ! -f "$FAKE_ANSWERS/121-go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
fi
test ! -s fails.txt
S
  rm -f "$tmp/answers/121-go" "$tmp/answers/121-gate"
  touch "$tmp/answers/121-gate"
  issue 121
  issue_with 122 $'## Blocked by\n\nWaiting on the API redesign.\n\n- #121\n\nAcceptance criteria:\n- Do the thing with #999.'
  cat > "$tmp/answers/121-implementer.sh" <<'S'
echo from121 > from-121.txt; git add from-121.txt; git commit -qm "Work (#$ticket)"
echo work121 > "$FAKE_MAIN/work-121.txt"; git -C "$FAKE_MAIN" add work-121.txt; git -C "$FAKE_MAIN" commit -qm "Work on work (#121)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
  cat > "$tmp/answers/122-implementer.sh" <<'S'
if [ -f from-121.txt ] && [ -f work-121.txt ]; then touch "$FAKE_OUT/122-saw-121"; fi
echo from122 > from-122.txt; git add from-122.txt; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
  ask queue 122 121
  blocker_merging() { [ "$(ticket 121 't.state')" = merging ] && [ "$(ticket 122 't.state+" "+t.step')" = "waiting null" ]; }
  expect "the blocker runs first even when queued second" wait_until blocker_merging
  expect "...read from its Blocked by list, not its prose" is "$(ticket 122 't.blocked_by.join()')" 121
  expect "the blocked ticket has not started" [ ! -e "$main/.factory/worktrees/122" ]
  expect "...it waits for the merge" is "$(ticket 122 't.waits_for.tickets.join()')" 121
  expect "...and says so" has "$(ticket 122 't.waits_for.why')" 'not merged'
  expect "...it did not start while the blocker only finished" [ ! -e "$runs/122/state.json" ]
  touch "$tmp/answers/121-go"
  expect "both end merged" wait_until idle
  expect "...the blocker first" is "$(get "$board" 's.tickets.find(t=>t.ticket==121).finished <= s.tickets.find(t=>t.ticket==122).started')" true
  expect "...from a branch that contains the blocker" is "$(get "$runs/122/state.json" 's.base')" "$(get "$board" 's.tickets.find(t=>t.ticket==121).commit')"
  expect "...and the blocked ticket saw its changes" [ -f "$tmp/out/122-saw-121" ]
  rm -f "$tmp/answers/121-gate"

  echo "A queued ticket can be told to wait for another for changing the same part of a file"
  parallel_settings ""
  issue 131 132 133
  printf '%s\n' "$hold" | before_work 131
  printf '%s\n' "$hold" | before_work 133
  { echo 'if [ -f work-131.txt ]; then touch "$FAKE_OUT/132-saw-131"; fi'; printf '%s\n' "$hold"; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/132-implementer.sh"
  ask queue --wait 132:131:src/app.js 131 132
  expect "the wait is accepted" has "$out" '"ok":true'
  wait_until on 131 "running implement"
  expect "the second waits for the first" is "$(ticket 132 't.state+" "+t.waits_for.tickets.join()')" "waiting 131"
  expect "...and the board gives the reason" has "$(ticket 132 't.waits_for.why')" 'both change the same part of src/app.js'
  expect "...it has not started" [ ! -e "$main/.factory/worktrees/132" ]
  ask queue --wait 132:133:src/other.js 133
  expect "another wait is added to the same ticket" has "$out" '"ok":true'
  both_waits() { [ "$(ticket 132 't.waits_on.map(w=>w.ticket).join()')" = '131,133' ]; }
  expect "...both waits are kept" wait_until both_waits
  board_waits_for_both() { [ "$(ticket 132 't.waits_for.tickets.join()')" = '131,133' ]; }
  expect "...and the board waits for both" wait_until board_waits_for_both
  touch "$tmp/answers/133.go"
  merged_133() { [ "$(ticket 133 't.state')" = merged ]; }
  expect "the newly named ticket merges" wait_until merged_133
  expect "...but the first still holds it back" is "$(ticket 132 't.state+" "+t.waits_for.tickets.join()')" "waiting 131"
  touch "$tmp/answers/131.go"
  started_after() { [ "$(ticket 131 't.state')" = merged ] && [ "$(ticket 132 't.state+" "+t.step')" = "running implement" ]; }
  expect "once both are merged, it starts from the branch with them" wait_until started_after
  touch "$tmp/answers/132.go"
  expect "both remaining tickets merge" wait_until idle
  expect "...and it saw what the first changed" is "$(ticket 132 't.state') $([ -f "$tmp/out/132-saw-131" ] && echo saw || echo no)" 'merged saw'

  echo "A blocked blocker keeps a ticket waiting, and a blocker that is open and not queued is named"
  parallel_settings ""
  issue 141
  issue_with 142 $'Blocked by: #141\n\nDo the thing.'
  printf 'answer="SUMMARY: nothing to do"\n' > "$tmp/answers/141-implementer.sh"
  ask queue 141 142
  expect "the blocker blocks" wait_until idle
  expect "the ticket whose blocker is blocked keeps waiting" is "$(ticket 142 't.state+" "+t.waits_for.tickets.join()')" "waiting 141"
  expect "...and says its blocker is blocked" has "$(ticket 142 't.waits_for.why')" '#141, which is blocked'
  expect "...and did not start" [ ! -e "$main/.factory/worktrees/142" ]
  expect "...so its command has no report yet" is "$(get "$board" '!!s.commands.at(-1).report')" false

  parallel_settings ""
  issue 152
  issue_with 151 'Do the thing.' '"blocked_by":[152]'
  { echo 'if [ -f work-152.txt ]; then touch "$FAKE_OUT/151-saw-152"; fi'; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/151-implementer.sh"
  ask queue 151
  expect "an open blocker that is not queued isn't started" wait_until idle
  expect "...the ticket waits for it" is "$(ticket 151 't.state+" "+t.waits_for.tickets.join()')" "waiting 152"
  expect "...and the board says it is open and not queued" has "$(ticket 151 't.waits_for.why')" '#152, which is open and not queued'
  expect "...it did not start" [ ! -e "$main/.factory/worktrees/151" ]
  ask queue 152
  expect "once its blocker is queued and merged, it starts" wait_until idle
  expect "...both are merged" is "$(ticket 151 't.state') $(ticket 152 't.state')" 'merged merged'
  expect "...and it saw its blocker's changes" [ -f "$tmp/out/151-saw-152" ]

  echo "A ticket whose issue can't be read waits instead of starting unchecked"
  parallel_settings ""
  rm -f "$tmp/gh/153.json"
  ask queue 153
  expect "it waits while its blockers are unknown" wait_until idle
  expect "...saying it could not be read" has "$(ticket 153 't.state+" "+t.waits_for.why')" 'waiting could not read what blocks it'
  expect "...and did not start" [ ! -e "$main/.factory/worktrees/153" ]
  issue 153
  ask resume
  expect "once it can be read, it starts and merges" wait_until idle
  expect "...it is merged" is "$(ticket 153 't.state')" merged

  echo "A failed native dependency lookup cannot pass the gate"
  issue_with 154 'Do the thing.' '"blocked_by":[155],"dependenciesUnavailable":true'
  issue 155
  ask queue 154
  expect "native lookup failure leaves the ticket waiting" wait_until idle
  expect "...and reports the failure" has "$(ticket 154 't.state+" "+t.waits_for.why')" 'waiting could not read what blocks it: GitHub blocking links:'
  issue_with 154 'Do the thing.' '"blocked_by":[155]'
  ask resume
  expect "the retry reads the native dependency" wait_until idle
  expect "...and reports the open blocker" has "$(ticket 154 't.waits_for.why')" '#155, which is open and not queued'
  ask queue 155
  expect "both tickets finish on their original branch" wait_until idle
  expect "...and merge" is "$(ticket 154 't.state') $(ticket 155 't.state')" 'merged merged'

  echo "A blocker merged into a different branch does not release the dependent"
  issue_with 156 'Blocked by: #155'
  git_main branch other-work "$(get "$runs/155/state.json" 's.base')"
  git_main switch -q other-work
  ask queue 156
  expect "the dependent waits" wait_until idle
  expect "...and reports the missing integration" has "$(ticket 156 't.waits_for.why')" 'its merge could not be verified on other-work'
  git_main merge -q --ff-only work
  ask resume
  expect "the dependent runs after integration" wait_until idle
  expect "...and merges" is "$(ticket 156 't.state')" merged
  git_main switch -q work

  issue_with 164 'Blocked by: #165'
  issue_with 165 'Closed without a code change.' '"state":"closed"'
  ask queue 164
  expect "a GitHub closure alone does not verify a merge" wait_until idle
  expect "...and the dependent still waits" has "$(ticket 164 't.waits_for.why')" 'its merge could not be verified on work'

  echo "A held merge retry waits for capacity and accepts ordering constraints"
  parallel_settings ',"max_parallel_tickets":1'
  issue 157 158 159
  printf '%s\n' "$hold" | before_work 158
  printf 'keep me\n' > "$main/work-157.txt"
  ask queue 157 158
  expect "the second ticket takes the slot after the first merge is held" wait_until on 158 "running implement"
  mv "$main/work-157.txt" "$tmp/kept-157.txt"
  ask resume
  retry_waits_for_slot() { [ "$(ticket 157 't.state+" "+t.waits_for.why')" = 'merging one ticket runs at a time' ]; }
  expect "resume waits for the occupied slot" wait_until retry_waits_for_slot
  ask queue --wait 157:159:work-157.txt 159
  retry_waits_for_blocker() { [ "$(ticket 157 't.waits_for.tickets.join()')" = 159 ]; }
  expect "the pending merge accepts a new ordering constraint" wait_until retry_waits_for_blocker
  touch "$tmp/answers/158.go"
  expect "all three finish" wait_until idle
  expect "the named ticket merges before the retry" is "$(get "$board" 'const a=s.tickets.find(t=>t.ticket==157), b=s.tickets.find(t=>t.ticket==159); a.state=="merged" && b.state=="merged" && b.finished <= a.finished')" true

  echo "When an engine runs out of usage in one runner, the others switch on their next step"
  parallel_config '{"mode":"light","max_fix_rounds":0,"max_parallel_tickets":2,"fallback":{"sonnet":"haiku"},"test_command":null}'
  issue 161 162
  cat > "$tmp/answers/161-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  touch "$FAKE_OUT/161-first"
  i=0; while [ ! -f "$FAKE_OUT/162-started" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
  FAKE_MODE=credit
else
  echo haiku > engine-161.txt; git add engine-161.txt; git commit -qm "Work (#$ticket)"
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
fi
S
  cat > "$tmp/answers/162-implementer.sh" <<'S'
touch "$FAKE_OUT/162-started"
i=0; while [ ! -f "$FAKE_ANSWERS/162.go" ] && [ "$i" -lt 3000 ]; do sleep 0.2; i=$((i + 1)); done
echo sonnet > engine-162.txt; git add engine-162.txt; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
  ask queue 161 162
  usage_state() {
    node -e 'const u=require(process.argv[1]); console.log(Object.keys(u.sharedOut(process.argv[2])).join(","))' "$here/../runner/engine-usage.js" "$main"
  }
  out_marked() { [ "$(usage_state)" = sonnet ]; }
  expect "one runner records the engine out of usage" wait_until out_marked
  expect "...while the other is still on its step" is "$(ticket 162 't.state+" "+t.step')" "running implement"
  issue 163
  ask queue 163
  queued_163() { [ "$(get "$board" 's.tickets.some(t=>t.ticket==163)')" = true ]; }
  expect "the scheduler has carried out the unrelated request" wait_until queued_163
  expect "an unrelated queue request leaves the outage recorded" out_marked
  touch "$tmp/answers/162.go"
  expect "both finish and merge" wait_until idle
  expect "the first ticket switched to its fallback" is "$(get "$runs/161/state.json" 's.steps.filter(x=>x.step=="implement").map(x=>x.engine+":"+x.status).join()')" 'sonnet:out_of_usage,haiku:ok'
  expect "the other finished that step on the old engine" is "$(get "$runs/162/state.json" 's.steps.find(x=>x.step=="implement").engine')" sonnet
  expect "...and switched on its next step" is "$(get "$runs/162/state.json" 's.steps.find(x=>x.step=="review-1").engine')" haiku
  expect "...and its report says so" file_has "$runs/162/report.md" 'sonnet ran out of usage in review-1; haiku took over.'
  ask resume; wait_until idle
  expect "resume lets engines be tried again" is "$(usage_state)" ''
  expect "a pre-resume result cannot replace the new outage, and the reason is redacted" env FACTORY_TEST_SECRET=test-outage-secret node -e '
      const assert = require("node:assert/strict"), u = require(process.argv[1]), main = process.argv[2];
      const old = u.generation(main);
      u.clearOut(main);
      u.markOut(main, u.generation(main), "sonnet", {why: process.env.FACTORY_TEST_SECRET, ticket: 162});
      u.markOut(main, old, "sonnet", {why: "old", ticket: 161});
      assert.equal(u.sharedOut(main).sonnet.ticket, 162);
      assert.equal(u.sharedOut(main).sonnet.why, "***");' "$here/../runner/engine-usage.js" "$main"

  echo "Bad wait"
  ask queue --wait bad 191
  expect "a malformed wait is bad usage" is "$rc" 2
  finish
fi

if [ "$part" = stop ]; then
  if ! $on_windows; then
    echo "The repeated stop test runs on Windows only"
    finish
  fi
  echo "Force-killing a runner while several tickets run ends its worker and leaves the others running"
  parallel_config() { printf '%s\n' "$1" > "$main/.factory/config.json"; }
  parallel_config '{"mode":"light","max_fix_rounds":0,"max_parallel_tickets":4,"test_command":null}'
  long_hold='i=0; while [ ! -f "$FAKE_ANSWERS/$ticket.go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done'
  printf '%s\n' "$long_hold" | before_work 171
  printf '%s\n' "$long_hold" | before_work 172
  issue 171 172
  for round in 1 2 3 4 5; do
    V=$((180 + round)); issue "$V"
    cat > "$tmp/answers/$V-implementer.sh" <<'S'
FAKE_MODE=busy
echo "$out" > "$FAKE_OUT/victim-$ticket.path"
S
  done
  ask queue 171 172
  bystanders_up() {
    [ "$(ticket 171 't.state+" "+t.step')" = "running implement" ] && [ "$(ticket 172 't.state+" "+t.step')" = "running implement" ] &&
      [ -f "$runs/171/runner.lock" ] && [ -f "$runs/172/runner.lock" ]
  }
  expect "two tickets run while the rest are tested" wait_until bystanders_up
  # survivors <step dir>: what still runs of the step's process tree and of what the worker started
  survivors() { node "$here/survivors.js" "$1/step-tree.pids" "$1"/beat-*.pids 2>&1; }
  beats() { (cd "$1" && for f in beat-*; do printf '%s=%s ' "$f" "$(wc -c < "$f")"; done); }
  stopped() { # stopped <step dir>: its worker and all it started are gone, and none of them by itself
    local dir=$1 before after left tries=0
    until left=$(survivors "$dir"); [ -z "$left" ] || [ "$tries" -ge 5 ]; do sleep 1; tries=$((tries + 1)); done
    before=$(beats "$dir"); sleep 2; after=$(beats "$dir")
    out="still running: ${left:-nothing}; beats before: $before after: $after; $([ ! -e "$dir/expired" ] || echo 'some ended by themselves')"
    [ -z "$left" ] && [ "$before" = "$after" ] && [ ! -e "$dir/expired" ]
  }
  snapshot_step() {
    # Include the intermediate shell processes in the check, each with its start time. The busy
    # worker also records the descendants that start after this snapshot.
    FACTORY_TEST_STEP_PID="$1" powershell.exe -NoProfile -NonInteractive -Command '
      $ErrorActionPreference = "Stop"
      $pids = [Collections.Generic.HashSet[int]]::new()
      $null = $pids.Add([int]$env:FACTORY_TEST_STEP_PID)
      $all = Get-CimInstance Win32_Process
      do {
        $before = $pids.Count
        foreach ($p in $all) { if ($pids.Contains([int]$p.ParentProcessId)) { $null = $pids.Add([int]$p.ProcessId) } }
      } while ($pids.Count -gt $before)
      foreach ($p in $all) {
        if ($pids.Contains([int]$p.ProcessId)) { "$($p.ProcessId) $(([DateTimeOffset]$p.CreationDate).ToUnixTimeMilliseconds())" }
      }
    ' > "$2/step-tree.pids"
  }
  for round in 1 2 3 4 5; do
    V=$((180 + round))
    ask queue "$V"
    expect "round $round: the victim starts" has "$out" '"ok":true'
    victim_up() { [ -f "$tmp/out/victim-$V.path" ] && d=$(cat "$tmp/out/victim-$V.path") && [ -s "$d/beat-worker" ] && [ -s "$d/beat-child" ] && [ -s "$d/beat-script" ] && [ -s "$d/beat-native" ] && [ -s "$d/beat-nested" ] && [ -s "$d/worker.pid" ]; }
    expect "round $round: its worker and children run" wait_until victim_up
    vdir=$(cat "$tmp/out/victim-$V.path")
    victim_pid() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const x=s.steps.find(y=>y.name=="implement"); console.log(x?x.pid:"")' "$runs/$V/runner.lock"; }
    victim_known() { [ -n "$(victim_pid)" ]; }
    expect "round $round: its runner is known" wait_until victim_known
    step_pid=$(victim_pid)
    expect "round $round: snapshot its process tree" snapshot_step "$step_pid" "$vdir"
    if [ "$round" = 1 ]; then
      for f in child script native nested; do
        expect "the check sees $f while it runs" has "$(node "$here/survivors.js" "$vdir/beat-$f.pids" 2>&1)" fake-tree.js
      done
      expect "...and the step's own processes" has "$(node "$here/survivors.js" "$vdir/step-tree.pids" 2>&1)" step-job.ps1
    fi
    # Its exit code says nothing here: it also fails when a process ends just before its turn.
    taskkill //F //T //PID "$step_pid" > "$vdir/taskkill.txt" 2>&1
    victim_done() { [ ! -e "$runs/$V/runner.lock" ] && [ "$(get "$runs/$V/state.json" 's.status')" = blocked ]; }
    expect "round $round: the ticket ended" wait_until victim_done
    expect "round $round: its worker and everything it started ended" stopped "$vdir"
    expect "round $round: the other tickets kept running" bystanders_up
  done
  touch "$tmp/answers/171.go" "$tmp/answers/172.go"
  expect "the other tickets finish and merge" wait_until idle
  expect "...both merged" is "$(ticket 171 't.state') $(ticket 172 't.state')" 'merged merged'
  finish
fi

echo "A conflict goes back to the runner, which fixes it and has the fix reviewed"
new_file a.txt base
cat > "$tmp/answers/81-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo "first ticket" > a.txt; git add a.txt; git commit -qm "Work (#$ticket)"
  echo "second ticket" > "$FAKE_MAIN/a.txt"; echo other > "$FAKE_MAIN/other.txt"
  git -C "$FAKE_MAIN" add other.txt; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
  side=$(git -C "$FAKE_MAIN" commit-tree HEAD^{tree} -p HEAD^ -m side)
  git -C "$FAKE_MAIN" merge -q --no-ff -m nested "$side"
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
else
  printf 'second ticket\nfirst ticket\n' > a.txt; git add a.txt; git commit -q --no-edit
  answer="SUMMARY: Resolved the conflict in a.txt.
COMMIT: $(git rev-parse HEAD)"
fi
S
ask queue 81; wait_until idle
expect "the conflict is fixed and it is merged" is "$(ticket 81 't.state')" merged
expect "both changes are kept"           is "$(git_main show work:a.txt | tr '\n' ' ')" 'second ticket first ticket '
expect "the rest of the work branch is merged too" there other.txt
expect "the suite passed"                file_has "$runs/81/report.md" 'The test suite passed on exactly this commit.'
expect "the fix step names the conflicting file" file_has "$runs/81/fix-merge-1.task.md" 'a.txt'
expect "...and how to finish the merge"  file_has "$runs/81/fix-merge-1.task.md" 'git commit --no-edit'
allowed81=$(sed -n '/^--allowedTools$/{n;p;}' "$tmp/out/81-implementer.args.txt")
expect "the worker may git add and commit" has "$allowed81" 'Bash(git add:*)'
expect "...and commit"                   has "$allowed81" 'Bash(git commit:*)'
expect "...without being given git merge" hasnt "$allowed81" 'git merge'
expect "the fix is reviewed"             file_has "$tmp/out/81-reviewer-2.stdin.txt" 'conflict fix review'
expect "...for the files that conflicted" file_has "$tmp/out/81-reviewer-2.stdin.txt" 'a.txt'
expect "...naming the merge commit"      file_has "$tmp/out/81-reviewer-2.stdin.txt" "MERGE: $(git_main rev-parse work)"
expect "...leaving out the work branch's other changes" file_has "$tmp/out/81-reviewer-2.stdin.txt" 'Leave out'
expect "the try is not a fix round"      is "$(get "$runs/81/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed 1 0'

echo "Two failed tries at a conflict block the ticket and leave the work branch as it was"
new_file b.txt base
cat > "$tmp/answers/82-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > b.txt; git add b.txt; git commit -qm "Work (#$ticket)"
  echo work > "$FAKE_MAIN/b.txt"; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
else
  answer="SUMMARY: I could not resolve the conflict.
COMMIT: $(git rev-parse HEAD)"
fi
S
ask queue 82; wait_until idle
expect "it is blocked after two tries"   is "$(ticket 82 't.state+": "+t.reason')" 'blocked: merging work into factory/82 still conflicts in b.txt after 2 tries (fix-merge-2 ended without a commit)'
expect "...with the work branch unchanged" is "$(git_main log -1 --format=%s work) $(git_main show work:b.txt)" 'Work (#80) work'
expect "...and none of the ticket on it"  is "$(if git_main merge-base --is-ancestor factory/82 work; then echo merged; else echo no; fi)" no
expect "...and no merge left half done"  is "$(git -C "$main/.factory/worktrees/82" status --porcelain)" ""
expect "...and its report says so"       file_has "$runs/82/report.md" 'Blocked: merging work into factory/82 still conflicts in b.txt after 2 tries'
expect "...each try was a fix step"      is "$(find "$runs/82" -name 'fix-merge-*.task.md' | wc -l | tr -d ' ')" 2
expect "...which don't count as fix rounds" is "$(get "$runs/82/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'blocked 2 0'
expect "...asked to finish each time"    is "$(grep -c '^82 implementer$' "$tmp/out/calls.txt")" 5

echo "A blocked ticket resolved by hand merges when queued again"
tree82="$main/.factory/worktrees/82"
git -C "$tree82" merge -q work > /dev/null 2>&1
printf 'work\nticket\n' > "$tree82/b.txt"; git -C "$tree82" add b.txt; git -C "$tree82" commit -q --no-edit
ask queue 82; wait_until idle
expect "a manual resolution is reviewed" file_has "$runs/82/review-merge-0.task.md" 'conflict fix review'
expect "both sides survive" is "$(ticket 82 't.state') $(git_main show work:b.txt | tr '\n' ' ')" 'merged work ticket '

echo "A fix review that fails sends the ticket back for another try"
new_file c.txt base
cat > "$tmp/answers/83-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > c.txt; git add c.txt; git commit -qm "Work (#$ticket)"
  echo work > "$FAKE_MAIN/c.txt"; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
elif [ "$call" = 2 ]; then
  echo ticket > c.txt; git add c.txt; git commit -q --no-edit
  answer="SUMMARY: Resolved the conflict in c.txt.
COMMIT: $(git rev-parse HEAD)"
else
  printf 'work\nticket\n' > c.txt; echo fixed > fix-note.txt; git add c.txt fix-note.txt; git commit -qm "Address the review (#$ticket)"
  answer="SUMMARY: Kept both changes and added the note.
COMMIT: $(git rev-parse HEAD)"
fi
S
cat > "$tmp/answers/83-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then
  answer="VERDICT: PASS"
elif [ "$call" = 2 ]; then
  answer="VERDICT: FAIL
PROBLEMS:
- [bug] c.txt:1 the work branch's line was dropped -> keep both lines"
else
  answer="VERDICT: PASS"
fi
S
ask queue 83; wait_until idle
expect "it is merged after the second try" is "$(ticket 83 't.state')" merged
expect "...with the conflict resolved"   is "$(git_main show work:c.txt | tr '\n' ' ')" 'work ticket '
expect "...and the review's fix in it"   there fix-note.txt
expect "...after two tries"              is "$(get "$runs/83/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed 2 0'
expect "the second fix is told what the review found" file_has "$runs/83/fix-merge-2.task.md" "the work branch's line was dropped"
expect "...and so is its review"         file_has "$tmp/out/83-reviewer-3.stdin.txt" "the work branch's line was dropped"
expect "...which is a conflict fix review again" file_has "$tmp/out/83-reviewer-3.stdin.txt" 'conflict fix review'
expect "...and the first review covered the resolution" file_has "$tmp/out/83-reviewer-2.stdin.txt" 'conflict fix review'

echo "A new suite failure after the merge becomes a fix step"
new_file d.txt base
cat > "$tmp/answers/84-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > d.txt; git add d.txt; git commit -qm "Work (#$ticket)"
  echo NewTest > "$FAKE_MAIN/fails.txt"; echo other > "$FAKE_MAIN/other.txt"
  git -C "$FAKE_MAIN" add fails.txt other.txt; git -C "$FAKE_MAIN" commit -qm 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
else
  : > fails.txt; git add fails.txt; git commit -q --allow-empty -m "Fix the failing test (#$ticket)"
  answer="SUMMARY: Fixed the new failure.
COMMIT: $(git rev-parse HEAD)"
fi
S
cat > "$tmp/answers/84-reviewer.sh" <<'S'
if [ "$call" = 2 ]; then answer="VERDICT: FAIL
PROBLEMS:
- verify the fix again"
else answer="VERDICT: PASS"; fi
S
judge '\"NewTest\"' '' 84
ask queue 84; wait_until idle
expect "the new failure is fixed and it is merged" is "$(ticket 84 't.state')" merged
expect "...and the suite passes"         file_has "$runs/84/report.md" 'The test suite passed on exactly this commit.'
expect "...after two tries"                is "$(get "$runs/84/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed 2 0'
expect "the fix step names the failure"  file_has "$runs/84/fix-merge-1.task.md" 'NewTest'
expect "...and says where the output is" file_has "$runs/84/fix-merge-1.task.md" 'merge-1.automated.txt'
m84=$(git_main rev-parse work^^)
expect "the second review includes both fixes" file_has "$runs/84/review-merge-2.task.md" "BASE: $m84"
expect "the review covers only the fix commit" is "$(sed -n 's/^BASE: //p' "$runs/84/review-merge-1.task.md")" "$m84"
expect "...leaving out the merge's other work" file_has "$runs/84/review-merge-1.task.md" 'leave it out'
expect "...the judgment compared with the work branch" file_has "$tmp/out/84-judge-failures.stdin.txt" "suite at $(git_main rev-parse "$m84^2")"

echo "A suite fix review finds an impossible ticket"
issue 92
new_file d.txt base
cp "$tmp/answers/84-implementer.sh" "$tmp/answers/92-implementer.sh"
cat > "$tmp/answers/92-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: PASS"; else answer="VERDICT: FAIL
PROBLEMS:
- [ticket] incompatible requirements
  -> d.txt must be both empty and nonempty"; fi
S
judge '\"NewTest\"' '' 92
ask queue 92; wait_until idle
reason='the ticket is wrong: incompatible requirements -> d.txt must be both empty and nonempty'
expect "the board shows the full reason" is "$(ticket 92 't.state+" "+t.reason')" "blocked $reason"
expect "...and both problems" is "$(ticket 92 't.problems.join("|")')" 'NewTest|[ticket] incompatible requirements -> d.txt must be both empty and nonempty'
expect "the merge blocks on its first try" is "$(get "$runs/92/state.json" 's.merge.status+" "+s.merge_tries+" "+s.merge.reason')" "blocked 1 $reason"
expect "...without another fix" is "$(grep -c '^92 implementer$' "$tmp/out/calls.txt")" 2
expect "...and reports the reason" file_has "$runs/92/report.md" "Blocked: $reason"
expect "the ticket stayed off work" is "$(git_main show work:d.txt)" base
: > "$main/fails.txt"; git_main add fails.txt; commit_main 'tests pass again'

echo "Failures already on the work branch don't become a fix step"
new_file e.txt base
before_work 85 <<'S'
echo OldTest > "$FAKE_MAIN/fails.txt"; git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qm 'a test fails'
S
judge '' '\"OldTest\"' 85
ask queue 85; wait_until idle
expect "only old failures: it is merged" is "$(ticket 85 't.state')" merged
expect "...without a fix step"           is "$(get "$runs/85/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds+" "+s.steps.filter(x=>x.step.startsWith("fix")).length')" 'clean 0 0 0'
expect "...and the report says so"       file_has "$runs/85/report.md" 'The test suite still fails on it, but with nothing new.'
expect "...against the work branch"      file_has "$tmp/out/85-judge-failures.stdin.txt" "suite at $(git_main rev-parse work^2)"

echo "A failure that stays after two tries blocks the ticket and leaves the work branch as it was"
: > "$main/fails.txt"; git_main add fails.txt; commit_main 'tests pass again'
new_file f.txt base
cat > "$tmp/answers/86-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > f.txt; git add f.txt; git commit -qm "Work (#$ticket)"
  echo NewTest > "$FAKE_MAIN/fails.txt"; git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qm 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
elif [ "$call" -ge 4 ]; then
  : > fails.txt; git add fails.txt; git commit -qm "Fix after queueing again (#$ticket)"
  answer="SUMMARY: Fixed the failure.
COMMIT: $(git rev-parse HEAD)"
else
  echo "try $call" > attempts.txt; git add attempts.txt; git commit -qm "Try to fix the failure (#$ticket)"
  answer="SUMMARY: Tried to fix it.
COMMIT: $(git rev-parse HEAD)"
fi
S
judge '\"NewTest\"' '' 86
ask queue 86; wait_until idle
expect "it is blocked after two tries"   is "$(ticket 86 't.state')" blocked
expect "...saying the suite still fails" has "$(ticket 86 't.reason')" 'the test suite still fails after merging work into factory/86 with new failures after 2 tries'
expect "...with the new failure named"   has "$(ticket 86 't.problems.join()')" 'NewTest'
expect "...and the work branch is unchanged since then" is "$(git_main log -1 --format=%s work) $(git_main show work:f.txt)" 'Work (#80) base'
expect "...with nothing of the ticket on it" is "$(git_main ls-tree --name-only work attempts.txt)" ""
expect "...two tries don't count as fix rounds" is "$(get "$runs/86/state.json" 's.merge_tries+" "+s.fix_rounds')" '2 0'
expect "...and it was judged after each try" is "$(grep -c '^86 judge-failures$' "$tmp/out/calls.txt")" 3
ask queue 86; wait_until idle
expect "a blocked ticket queued again gets its tries again" is "$(ticket 86 't.state')" merged
expect "...after one fresh try"          is "$(get "$runs/86/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed 1 0'

echo "A fix review cut off by running out of usage happens when it resumes"
new_file g.txt base
cat > "$tmp/answers/87-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > g.txt; git add g.txt; git commit -qm "Work (#$ticket)"
  echo NewTest > "$FAKE_MAIN/fails.txt"; git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qm 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
else
  : > fails.txt; git add fails.txt; git commit -qm "Fix the failing test (#$ticket)"
  answer="SUMMARY: Fixed the new failure.
COMMIT: $(git rev-parse HEAD)"
fi
S
cat > "$tmp/answers/87-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then
  answer="VERDICT: PASS"
elif [ ! -f "$FAKE_OUT/87-review-out" ]; then
  touch "$FAKE_OUT/87-review-out"; FAKE_MODE=credit
else
  answer="VERDICT: PASS"
fi
S
judge '\"NewTest\"' '' 87
ask queue 87; wait_until idle
expect "the ticket ends as out of usage" is "$(ticket 87 't.state')" out_of_usage
expect "...with the fix waiting for its review" is "$(get "$runs/87/state.json" 's.merge.status+" "+s.merge.review_pending+" "+s.merge_tries+" "+s.fix_rounds')" 'out_of_usage true 1 0'
expect "...and the work branch unchanged" is "$(git_main log -1 --format=%s work) $(git_main show work:g.txt)" 'Work (#80) base'
ask resume; wait_until idle
expect "on resume the review runs and it is merged" is "$(ticket 87 't.state')" merged
expect "...the suite passes"             file_has "$runs/87/report.md" 'The test suite passed on exactly this commit.'
expect "...without fixing again"         is "$(grep -c '^87 implementer$' "$tmp/out/calls.txt")" 2
expect "...after a fix review"           file_has "$tmp/out/87-reviewer-3.stdin.txt" 'This is a fix review'
expect "...and one try in all"           is "$(get "$runs/87/state.json" 's.merge.status+" "+s.merge.review_pending+" "+s.merge_tries')" 'fixed false 1'

echo "A fix step that commits and then runs out of usage is still reviewed when it resumes"
new_file h.txt base
cat > "$tmp/answers/88-implementer.sh" <<'S'
if [ "$call" = 1 ]; then
  echo ticket > h.txt; git add h.txt; git commit -qm "Work (#$ticket)"
  echo work > "$FAKE_MAIN/h.txt"; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
  answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
else
  printf 'work\nticket\n' > h.txt; git add h.txt; git commit -q --no-edit
  FAKE_MODE=credit
fi
S
ask queue 88; wait_until idle
expect "the ticket ends as out of usage" is "$(ticket 88 't.state')" out_of_usage
expect "...the fix commit made, no try used up" is "$(get "$runs/88/state.json" 's.merge.status+" "+s.merge.review_pending+" "+s.merge_tries+" "+s.fix_rounds')" 'out_of_usage false 0 0'
expect "...and the work branch unchanged" is "$(git_main log -1 --format=%s work) $(git_main show work:h.txt)" 'Work (#80) work'
expect "...and no review of the fix yet" is "$(grep -c '^88 reviewer$' "$tmp/out/calls.txt")" 1
ask resume; wait_until idle
expect "on resume its fix is reviewed and merged" is "$(ticket 88 't.state')" merged
expect "...with the resolution kept"     is "$(git_main show work:h.txt | tr '\n' ' ')" 'work ticket '
expect "...after one try"                is "$(get "$runs/88/state.json" 's.merge.status+" "+s.merge.review_pending+" "+s.merge_tries')" 'fixed false 1'
expect "...the review is a conflict fix review" file_has "$tmp/out/88-reviewer-2.stdin.txt" 'conflict fix review'
expect "...naming the merge commit"      file_has "$tmp/out/88-reviewer-2.stdin.txt" "MERGE: $(git_main rev-parse work)"
expect "...without fixing a second time" is "$(grep -c '^88 implementer$' "$tmp/out/calls.txt")" 2

echo "A second fix try cut off by running out of usage resumes that fix, not the rejected one"
issue 95
new_file i.txt base
cat > "$tmp/answers/95-implementer.sh" <<'S'
case "$call" in
  1)
    echo ticket > i.txt; git add i.txt; git commit -qm "Work (#$ticket)"
    echo work > "$FAKE_MAIN/i.txt"; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
    answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)" ;;
  2)
    echo ticket > i.txt; git add i.txt; git commit -q --no-edit
    answer="SUMMARY: Resolved the conflict, dropping the work line.
COMMIT: $(git rev-parse HEAD)" ;;
  3)
    touch "$FAKE_OUT/95-tried"; FAKE_MODE=credit ;;
  *)
    printf 'work\nticket\n' > i.txt; git add i.txt; git commit -qm "Keep both lines (#$ticket)"
    answer="SUMMARY: Kept both lines.
COMMIT: $(git rev-parse HEAD)" ;;
esac
S
cat > "$tmp/answers/95-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then
  answer="VERDICT: PASS"
elif grep -q '^work$' i.txt; then
  answer="VERDICT: PASS"
else
  answer="VERDICT: FAIL
PROBLEMS:
- [bug] i.txt:1 the work branch's line was dropped -> keep both lines"
fi
S
ask queue 95; wait_until idle
expect "the ticket ends as out of usage" is "$(ticket 95 't.state')" out_of_usage
expect "...with its second fix still pending" is "$(get "$runs/95/state.json" 's.merge.status+" "+s.merge.review_pending+" "+s.merge.fix_pending+" "+s.merge_tries+" "+s.merge.attempt')" 'out_of_usage false true 1 2'
ask resume; wait_until idle
expect "on resume that fix runs and it is merged" is "$(ticket 95 't.state')" merged
expect "...keeping both sides" is "$(git_main show work:i.txt | tr '\n' ' ')" 'work ticket '
expect "...after two tries" is "$(get "$runs/95/state.json" 's.merge.status+" "+s.merge.fix_pending+" "+s.merge_tries')" 'fixed false 2'
expect "...and its review names the rejected problem" file_has "$tmp/out/95-reviewer-3.stdin.txt" "the work branch's line was dropped"
expect "...with four worker calls in all" is "$(grep -c '^95 implementer$' "$tmp/out/calls.txt") $(grep -c '^95 reviewer$' "$tmp/out/calls.txt")" '4 3'

echo "A fix accepted on its second try leaves fresh tries for a later merge problem"
issue 96
new_file j.txt base
cat > "$tmp/answers/96-implementer.sh" <<'S'
case "$call" in
  1)
    echo ticket > j.txt; git add j.txt; git commit -qm "Work (#$ticket)"
    echo work > "$FAKE_MAIN/j.txt"; echo NewTest > "$FAKE_MAIN/fails.txt"
    git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qam 'Work (#80)'
    answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)" ;;
  2)
    echo ticket > j.txt; git add j.txt; git commit -q --no-edit
    answer="SUMMARY: Resolved the conflict, dropping the work line.
COMMIT: $(git rev-parse HEAD)" ;;
  3)
    printf 'work\nticket\n' > j.txt; git add j.txt; git commit -qm "Keep both lines (#$ticket)"
    answer="SUMMARY: Kept both lines.
COMMIT: $(git rev-parse HEAD)" ;;
  *)
    : > fails.txt; git add fails.txt; git commit -qm "Fix the failing test (#$ticket)"
    answer="SUMMARY: Fixed the new failure.
COMMIT: $(git rev-parse HEAD)" ;;
esac
S
cat > "$tmp/answers/96-reviewer.sh" <<'S'
if [ "$call" = 2 ]; then
  answer="VERDICT: FAIL
PROBLEMS:
- [bug] j.txt:1 the work branch's line was dropped -> keep both lines"
else
  answer="VERDICT: PASS"
fi
S
judge '\"NewTest\"' '' 96
ask queue 96; wait_until idle
expect "the conflict fix and then the new failure fix both happen" is "$(ticket 96 't.state')" merged
expect "...keeping both sides" is "$(git_main show work:j.txt | tr '\n' ' ')" 'work ticket '
expect "...and clearing the failing test" is "$(git_main show work:fails.txt | wc -c | tr -d ' ')" 0
expect "...with one try for the new problem" is "$(get "$runs/96/state.json" 's.merge.status+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed 1 0'
expect "...after four worker calls" is "$(grep -c '^96 implementer$' "$tmp/out/calls.txt") $(grep -c '^96 reviewer$' "$tmp/out/calls.txt")" '4 4'
expect "...and a fix step for the new failure" file_has "$runs/96/fix-merge-1.task.md" 'NewTest'

finish
