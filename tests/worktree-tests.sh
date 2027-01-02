#!/usr/bin/env bash
# Tests for run-step.sh in a git worktree (--runs-dir), and for ending it early. run-tests.sh runs
# this too; on its own: bash tests/worktree-tests.sh. No model calls (see fake-claude.sh).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
runner="$here/../runner/run-step.sh"
tmp="$here/.tmp-worktree"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory/engines" "$tmp/out" "$tmp/user"
# As the runner prints paths: D:/a/b on Windows, symlinks resolved elsewhere.
tmp=$(cd "$tmp" && { pwd -W 2>/dev/null || pwd -P; })
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"
tree="$main/.factory/worktrees/12" tree2="$main/.factory/worktrees/13"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_USER_DIR="$tmp/user" FAKE_OUT="$tmp/out"
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null
printf 'Do the thing for #12.\n' > "$tmp/task.md"

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 300 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
is()     { [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
file_hasnt() { ! file_has "$1" "$2"; }
commit() { git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$2"; }
# step_in <worktree> <ticket> <arguments...>
step_in() {
  local dir=$1 n=$2; shift 2
  out=$(cd "$dir" && bash "$runner" --ticket "$n" --task "$tmp/task.md" --runs-dir "$runs" "$@" 2>"$tmp/stderr.txt"); rc=$?
}
rule() { # rule <--option> <rule>: whether the comma-separated list passed with that option has the rule
  grep -A1 -xF -- "$1" "$tmp/out/args.txt" | tail -n 1 | tr ',' '\n' | grep -xF -- "$2" > /dev/null; }
no_rule() { ! rule "$@"; }

git -C "$main" init -q
git -C "$main" config core.autocrlf false
printf '.factory/worktrees/\n' > "$main/.gitignore"
printf 'committed project file\n' > "$main/.factory/project.md"
git -C "$main" add .gitignore .factory/project.md
commit "$main" one
git -C "$main" worktree add -q "$tree" -b factory/12
git -C "$main" worktree add -q "$tree2" -b factory/13
# Not committed, so the worktrees don't have these.
printf 'main folder project file\n' > "$main/.factory/project.md"
printf 'FACTORY_MODEL=main-model\nFACTORY_KEY_CMD=cat .factory/key.txt\n' > "$main/.factory/engines/local.env"
printf 'main-key\n' > "$main/.factory/key.txt"

echo "A step in a worktree keeps its files in the main folder"
sha=$(git -C "$tree" rev-parse HEAD)
counter="$tmp/suite-count"
: > "$counter"
suite="echo run >> '$counter'; echo '3 passed'; pwd; echo \"env \$A_PATH \${PSExecutionPolicyPreference-unset}\""
A_PATH=/keep/me FAKE_RATE="0.40:1000:0.20:9000" step_in "$tree" 12 --step test-1 --role test --engine local --pretest "$suite"
expect "exits 0"                         is "$rc" 0
for f in prompt.md jsonl stderr.txt result.json summary.json automated.txt; do
  expect "test-1.$f is there"            [ -f "$runs/12/test-1.$f" ]
done
expect "suite result is there"           file_has "$runs/suite/$sha.txt" '3 passed'
expect "no unfinished suite file left"   is "$(find "$runs/suite" -type f | wc -l | tr -d ' ')" 1
expect "usage sample is there"           file_has "$runs/usage.log" '12/test-1'
expect "suite ran in the worktree"       file_has "$runs/suite/$sha.txt" 'worktrees/12'
expect "suite gets the environment as is" file_has "$runs/suite/$sha.txt" 'env /keep/me unset'
expect "worktree has no runs folder"     [ ! -e "$tree/.factory/runs" ]
expect "worktree is clean"               is "$(git -C "$tree" status --short --untracked-files=all)" ""
expect "summary names the full paths"    has "$out" "\"result_file\":\"$runs/12/test-1.result.json\""
expect "...the suite output too"         has "$out" "\"automated_file\":\"$runs/12/test-1.automated.txt\""

echo "Settings come from the main folder, committed or not"
expect "project file"                    file_has "$tmp/out/stdin.txt" 'main folder project file'
expect "not the worktree's"              file_hasnt "$tmp/out/stdin.txt" 'committed project file'
expect "engine"                          file_has "$tmp/out/args.txt" 'main-model'
expect "its key command runs there"      file_has "$tmp/out/env.txt" 'main-key'
out=$(cd "$tree" && bash "$runner" --check --engine local --runs-dir "$runs" 2>"$tmp/stderr.txt")
expect "--check finds it as well"        has "$out" '"usable":true'

echo "The file tools are limited to the worktree and the run folder"
expect "prompt names the folder"         grep -qxF "    $runs/12" "$tmp/out/stdin.txt"
expect "prompt names the suite output"   file_has "$tmp/out/stdin.txt" "$runs/12/test-1.automated.txt"
expect "folder passed to claude"         grep -qxF "$runs/12" "$tmp/out/args.txt"
expect "...the only one"                 is "$(grep -cx -- '--add-dir' "$tmp/out/args.txt")" 1
expect "no rule to read any path"        no_rule --allowedTools Read
expect "test still can't edit"           rule --disallowedTools Write
expect "still reads git"                 rule --allowedTools 'Bash(git diff:*)'
step_in "$tree" 12 --step fix-1 --role fix --engine sonnet --resume sess-ok --allow 'Bash(npm test:*)'
expect "no rule to write any path"       no_rule --allowedTools Write
expect "...or edit"                      no_rule --allowedTools Edit
expect "extra allow rule kept"           rule --allowedTools 'Bash(npm test:*)'
expect "a resumed fix gets the folder"   grep -qxF "    $runs/12" "$tmp/out/stdin.txt"

echo "Suite results are shared between worktrees"
step_in "$tree2" 13 --step test-1 --role test --engine sonnet --pretest "$suite"
expect "same commit, suite not rerun"    is "$(wc -l < "$counter" | tr -d ' ')" 1
expect "copied to the other ticket"      file_has "$runs/13/test-1.automated.txt" '3 passed'
FAKE_COMMIT=1 step_in "$tree2" 13 --step implement --role implement --engine sonnet --suite "$suite"
expect "new commit runs it"              is "$(wc -l < "$counter" | tr -d ' ')" 2
expect "baseline is the shared result"   has "$out" "\"suite_baseline_file\":\"$runs/suite/$sha.txt\""

echo "The --runs-dir value"
out=$(cd "$tree" && bash "$runner" --ticket 12 --task "$tmp/task.md" --step review-1 --role review --engine local \
  --runs-dir ../../runs/ 2>"$tmp/stderr.txt"); rc=$?
expect "may be relative"                 has "$out" "\"log\":\"$runs/12/review-1.jsonl\""
if command -v cygpath >/dev/null 2>&1; then
  out=$(cd "$tree" && bash "$runner" --ticket 12 --task "$tmp/task.md" --step review-2 --role review --engine local \
    --runs-dir "$(cygpath -w "$runs")" 2>"$tmp/stderr.txt"); rc=$?
  expect "may have backslashes on Windows" has "$out" "\"log\":\"$runs/12/review-2.jsonl\""
fi
out=$(cd "$tree" && bash "$runner" --check --engine sonnet --runs-dir "$tmp/out" 2>"$tmp/stderr.txt"); rc=$?
expect "must be a .factory/runs folder"  is "$rc" 2
out=$(cd "$tree" && bash "$runner" --check --engine sonnet --runs-dir "$tmp/gone/.factory/runs" 2>"$tmp/stderr.txt"); rc=$?
expect "in a project that exists"        is "$rc" 2

echo "Ending the runner early ends the worker and everything it started"
# Each case starts a step, ends its runner in one way, and all are checked together at the end.
size() { wc -c < "$1" 2>/dev/null | tr -d ' '; }
wait_for() { local i=0; while [ ! -s "$1" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done; }
beats="beat-worker beat-child beat-script beat-native beat-nested"
commit "$tree" "no suite result here yet"
runner_pids=()
cases_started=$SECONDS
start_case() { # start_case <name> <arguments...>: its files go to $tmp/<name>/; adds to runner_pids
  local name=$1; shift
  mkdir -p "$tmp/$name"
  (cd "$tree" && FAKE_OUT="$tmp/$name" exec bash "${case_runner:-$runner}" --ticket 12 --task "$tmp/task.md" \
    --runs-dir "$runs" "$@" > "$tmp/$name/stdout.txt" 2>&1) &
  runner_pids+=("$!")
}
FAKE_MODE=tree start_case term --step fix-11 --role fix --engine sonnet
FAKE_MODE=tree start_case kill --step fix-12 --role fix --engine sonnet
# 45 s, here and for "becomes": a slow machine must get the step going before its time is up.
FAKE_MODE=tree start_case timeout --step fix-13 --role fix --engine sonnet --timeout 45s
start_case suite --step test-11 --role test --engine sonnet \
  --pretest "node '$here/fake-tree.js' '$tmp/suite/beat-child' &
    for _ in \$(seq 1 900); do printf . >> '$tmp/suite/beat-worker'; sleep 0.2; done"
# A copy of the runner that waits 3 s between starting the worker and knowing its id, to end it there.
mkdir -p "$tmp/slow"
cp -R "$here/../runner" "$here/../roles" "$here/../engines" "$tmp/slow/"
awk '{ print } /^ *(run_watched "\$@" &|coproc run_in_job .*)$/ { print "  : > \"$FAKE_OUT/starting\"; sleep 3" }' "$runner" > "$tmp/slow/runner/run-step.sh"
expect "the slow copy has its wait"      file_has "$tmp/slow/runner/run-step.sh" 'FAKE_OUT/starting'
case_runner="$tmp/slow/runner/run-step.sh"
FAKE_MODE=tree start_case start-term --step fix-16 --role fix --engine sonnet
FAKE_MODE=tree start_case start-kill --step fix-17 --role fix --engine sonnet
case_runner=""
FAKE_MODE=busy start_case busy --step fix-18 --role fix --engine sonnet
# A suite whose shell turns into another program after a while, then runs out of time.
start_case becomes --step test-12 --role test --engine sonnet --timeout 45s \
  --pretest "sleep 2.2; exec node '$here/fake-tree.js' '$tmp/becomes/beat-child'"
cases="term kill timeout busy"
if [ -r "/proc/$$/winpid" ]; then
  FAKE_MODE=tree start_case windows --step fix-14 --role fix --engine sonnet
  FAKE_MODE=tree start_case windows-tree --step fix-15 --role fix --engine sonnet
  FAKE_MODE=tree start_case job-killed --step fix-19 --role fix --engine sonnet
  FAKE_MODE=tree start_case child-first --step fix-24 --role fix --engine sonnet
  cases="$cases windows windows-tree job-killed child-first"
fi
# These three are ended while they are starting things, before the others are waited for.
i=0; while [ ! -f "$tmp/start-term/starting" ] || [ ! -f "$tmp/start-kill/starting" ]; do
  sleep 0.1; i=$((i + 1)); [ "$i" -lt 200 ] || break
done
wait_for "$tmp/busy/beat-nested"
{ # bash reports each killed job on stderr
kill -TERM "${runner_pids[4]}" "${runner_pids[6]}"
kill -KILL "${runner_pids[5]}"
wait "${runner_pids[4]}"; start_rc=$?
wait "${runner_pids[5]}"
} 2>/dev/null
expect "stopped while starting: exits 143" is "$start_rc" 143
for c in $cases; do for b in $beats; do wait_for "$tmp/$c/$b"; done; done
wait_for "$tmp/suite/beat-child"
{ # bash reports each killed job on stderr
kill -TERM "${runner_pids[0]}"
kill -KILL "${runner_pids[1]}" "${runner_pids[3]}"
if [ -r "/proc/$$/winpid" ]; then
  # From a native program, as the ticket runner will: Windows has no signals, so no trap runs.
  node -e 'process.kill(Number(process.argv[1]))' "$(cat "/proc/${runner_pids[8]}/winpid")"
  taskkill //F //T //PID "$(cat "/proc/${runner_pids[9]}/winpid")" > /dev/null 2>&1
  # The process that holds the job: the one PowerShell this runner started.
  job_of() { # job_of <runner>
    local d
    for d in /proc/[0-9]*; do
      if [ "$(cat "$d/ppid")" = "$1" ] && grep -qa step-job.ps1 "$d/cmdline"; then cat "$d/winpid"; fi
    done; }
  taskkill //F //PID "$(job_of "${runner_pids[10]}")" > /dev/null
  # taskkill //T can get to the worker well before the process that holds the job. That order, slowed down.
  powershell.exe -NoProfile -Command "\$job = $(job_of "${runner_pids[11]}")
    Get-CimInstance Win32_Process -Filter \"ParentProcessId=\$job\" | Where-Object Name -ne conhost.exe |
      ForEach-Object { Stop-Process -Force -Id \$_.ProcessId; \$_.Name }
    Start-Sleep -Milliseconds 500
    Stop-Process -Force -Id \$job, $(cat "/proc/${runner_pids[11]}/winpid")" > "$tmp/child-first/killed.txt"
fi
wait "${runner_pids[0]}"; rc=$?
wait
} 2>/dev/null
expect "a stopped runner exits 143"      is "$rc" 143
# Everything here would end by itself after 10 minutes.
expect "all ended long before they would" [ $((SECONDS - cases_started)) -lt 120 ]
sleep 8
sizes() { local f; for f in "$tmp"/*/beat-*; do printf '%s=%s\n' "${f#"$tmp"/}" "$(size "$f")"; done; }
before=$(sizes); sleep 2; after=$(sizes)
stopped() { # stopped <case> <beat>: it ran, and no longer does
  local was; was=$(printf '%s\n' "$before" | grep "^$1/$2=")
  [ -s "$tmp/$1/$2" ] && [ "$was" = "$(printf '%s\n' "$after" | grep "^$1/$2=")" ]; }
out="$after"
for c in $cases; do for b in $beats; do expect "$c: $b ended" stopped "$c" "$b"; done; done
expect "suite: its shell ended"          stopped suite beat-worker
expect "suite: its program ended"        stopped suite beat-child
# These workers may have been ended before they did anything, so having run isn't asked for.
quiet() { [ "$(printf '%s\n' "$before" | grep "^$1/")" = "$(printf '%s\n' "$after" | grep "^$1/")" ]; }
expect "becomes: its program ended"      stopped becomes beat-child
expect "start-term: nothing left running" quiet start-term
expect "start-kill: nothing left running" quiet start-kill
expect "the timeout is reported"         file_has "$tmp/timeout/stdout.txt" '"status":"timed_out"'

if [ -r "/proc/$$/winpid" ]; then
  echo "Without a Windows job object the step stops with an error"
  no_job() { # no_job <name> <seconds to answer in> <sed script for step-job.ps1> <arguments...>
    mkdir -p "$tmp/$1"
    cp -R "$here/../runner" "$here/../roles" "$here/../engines" "$tmp/$1/"
    sed -i "$3" "$tmp/$1/runner/step-job.ps1"
    sed -i "s/ job_timeout=30\$/ job_timeout=$2/" "$tmp/$1/runner/run-step.sh"
    out=$(cd "$tree" && FAKE_OUT="$tmp/$1" FAKE_COMMIT=1 bash "$tmp/$1/runner/run-step.sh" --ticket 12 --engine sonnet \
      --task "$tmp/task.md" --runs-dir "$runs" "${@:4}" 2>"$tmp/stderr.txt"); rc=$?
  }
  no_job job-fails 30 's/(job, GetCurrentProcess())/(job, IntPtr.Zero)/' --step fix-20 --role fix
  expect "job refused: exits 2"          is "$rc" 2
  expect "...says why"                   file_has "$tmp/stderr.txt" 'AssignProcessToJobObject failed: Windows error 6'
  expect "...the worker never started"   [ ! -e "$tmp/job-fails/args.txt" ]
  no_job job-slow 3 's/^.ErrorActionPreference.*/Start-Sleep 8/' --step fix-21 --role fix
  expect "no answer in time: exits 2"    is "$rc" 2
  expect "...says why"                   file_has "$tmp/stderr.txt" 'did not answer within 3s'
  no_job job-halfway 5 's/^.ErrorActionPreference.*/[Console]::Out.Write("failed: one half"); Start-Sleep 5; [Console]::Out.WriteLine(" and the other"); exit 1/' --step fix-23 --role fix
  expect "time ends halfway through the answer: all of it is read" file_has "$tmp/stderr.txt" '(one half and the other)'
  no_job job-broken 30 '1s/^/syntax error (\n/' --step test-22 --role test --pretest "touch '$tmp/job-broken/suite-ran'"
  expect "script broken: exits 2"        is "$rc" 2
  expect "...names the test suite"       file_has "$tmp/stderr.txt" 'its test suite can'
  expect "...and what PowerShell said"   file_has "$tmp/stderr.txt" 'job object (At '
  expect "...which never started"        [ ! -e "$tmp/job-broken/suite-ran" ]
  sleep 6 # past the slow one's wake-up
  expect "a late job starts nothing"     [ ! -e "$tmp/job-slow/args.txt" ]
fi

printf '\n%s worktree tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
