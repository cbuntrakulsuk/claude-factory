#!/usr/bin/env bash
# Tests for scheduler.js and merge-ticket.js. run-tests.sh runs this too; on its own:
# bash tests/scheduler-tests.sh [queue|recover|merge|branch|block|usage|files]. Without a part, all run side by side, each in a
# project of its own. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

# The checks are called through expect and wait_until.
# shellcheck disable=SC2329
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
part=${1-}
if [ -z "$part" ]; then
  mkdir -p "$here/.tmp-scheduler"
  for p in queue recover merge branch block usage files; do bash "${BASH_SOURCE[0]}" "$p" > "$here/.tmp-scheduler/$p.txt" 2>&1 & pids="${pids-} $!"; done
  rc=0; for pid in $pids; do wait "$pid" || rc=1; done
  for p in queue recover merge branch block usage files; do cat "$here/.tmp-scheduler/$p.txt"; done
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
settings() { printf '{"mode":"light","max_fix_rounds":0,"test_command":%s}\n' "$1" > "$main/.factory/config.json"; }
issue() { local n; for n in "$@"; do printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$n" "$n" > "$tmp/gh/$n.json"; done; }
# before_work <ticket>: what its implementer does first, from stdin
before_work() { { cat; cat "$tmp/answers/implementer.sh"; } > "$tmp/answers/$1-implementer.sh"; }
# judge <new> <old> <ticket>: what the runner finds in a failing suite
judge() { printf 'structured="{\\"new_failures\\":[%s],\\"old_failures\\":[%s],\\"reason\\":\\"compared\\"}"\n' "$1" "$2" > "$tmp/answers/$3-judge-failures.sh"; }
# Waits for a file named <ticket>.go.
# shellcheck disable=SC2016
hold='i=0; while [ ! -f "$FAKE_ANSWERS/$ticket.go" ] && [ "$i" -lt 450 ]; do sleep 0.2; i=$((i + 1)); done'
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

if [ "$part" = queue ]; then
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
  expect "the next one waits for it"     is "$(ticket 42 't.state+" "+t.waits_for.tickets')" "waiting 41"
  ask queue 42 41
  expect "one scheduler answers"         is "$(get "$runs/scheduler.lock" 's.pid')" "$(node -pe 'JSON.parse(process.argv[1]).scheduler' "$out")"
  touch "$tmp/answers/41.go"
  expect "it ends when nothing is left"  wait_until idle
  expect "all are merged"                is "$(get "$board" 's.tickets.map(t=>t.ticket+t.state).sort().join()')" '41merged,42merged,43merged'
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
  node -e 'setTimeout(() => {}, 90000)' & other=$!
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
if $on_windows; then (cd "$tree53/held.local" && exec node -e 'setTimeout(() => {}, 90000)') & holder=$!; sleep 1; fi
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
    powershell.exe -NoProfile -Command "\$h = [IO.File]::Open('$main/zz-held.txt', 'Open', 'Read', 'Read'); Set-Content '$tmp/held' x; Start-Sleep 60" & holder=$!
    wait_until [ -f "$tmp/held" ]
    ask queue 73; wait_until idle
    ticket 73 't.state+" "+JSON.stringify(t.waits_for)'; git_main status --porcelain
    expect "git's own half-done update isn't called the user's" has "$(ticket 73 't.state+" "+t.waits_for.why')" 'merging git could only partly update'
    { kill -KILL "$holder"; wait "$holder"; } 2>/dev/null
  fi
  finish
fi

echo "A conflict, and a suite that fails after the merge"
before_work 54 <<'S'
echo ticket > shared.txt; git add shared.txt
echo main > "$FAKE_MAIN/shared.txt"; git -C "$FAKE_MAIN" commit -qam 'main changes it too'
S
ask queue 54; wait_until idle
expect "a conflict blocks"               is "$(ticket 54 't.state+": "+t.reason')" 'blocked: merging work into factory/54 conflicts in shared.txt'
expect "...with the work branch unchanged" is "$(git_main log -1 --format=%s work)" 'main changes it too'
expect "...and no merge left half done"  is "$(git -C "$main/.factory/worktrees/54" status --porcelain)" ""
expect "...and its report says so"       file_has "$runs/54/report.md" 'Blocked: merging work into factory/54 conflicts in shared.txt'
# The suite passes for the ticket, and fails once the work branch is in.
before_work 55 <<'S'
echo OldTest > "$FAKE_MAIN/fails.txt"; git -C "$FAKE_MAIN" add fails.txt; git -C "$FAKE_MAIN" commit -qm 'a test fails'
S
judge '\"NewTest\"' '' 55; judge '' '\"OldTest\"' 56
ask queue 55 56; wait_until idle
expect "a new failure blocks"            is "$(ticket 55 't.state+": "+t.reason+" "+t.problems')" 'blocked: the test suite fails after merging work into factory/55 NewTest'
expect "only old ones: it is merged"     is "$(ticket 56 't.state')" merged
expect "...and the report says so"       file_has "$runs/56/report.md" 'The test suite still fails on it, but with nothing new.'
expect "only the second one got there"   is "$(git_main log -3 --format=%s work | tr '\n' ' ')" 'Work (#56) a test fails main changes it too '
expect "the baseline is the work branch" file_has "$tmp/out/56-judge-failures.stdin.txt" "suite at $(git_main rev-parse work~1)"
# The user resolves the conflict, and queues the ticket again.
tree54="$main/.factory/worktrees/54"; judge '' '\"OldTest\"' 54
git -C "$tree54" merge -q work > /dev/null 2>&1; git -C "$tree54" checkout -q --ours shared.txt
git -C "$tree54" add shared.txt; git -C "$tree54" commit -qm resolved
ask queue 54; wait_until idle
expect "a finished ticket queued again is only merged" is "$(ticket 54 't.state') $(git_main show work:shared.txt) $(grep -c 'starting a runner for #54' "$runs/scheduler.log")" 'merged ticket 1'
finish
