#!/usr/bin/env bash
# run-step.sh: run one factory step as a headless Claude Code session.
#
# Usage (from anywhere inside the project's git repository):
#   run-step.sh --ticket 12 --step implement --role implement --engine sonnet --task <file> [options]
#   run-step.sh --check --engine deepseek        resolve an engine and report on it; runs nothing
#
# Required for a step:
#   --ticket <n>          GitHub issue number
#   --step <name>         name for this step's files, e.g. implement, review-1, test-2, fix-1
#   --role <role>         implement | fix | review | test (decides prompt, permissions and limits)
#   --engine <name>       an engine file name, without .env (see README.md, Engines)
#   --task <file>         markdown with this step's task: ticket text, BASE, what to test, problems
# Options:
#   --resume <id>         continue an earlier session (fix steps); the role prompt is not re-sent
#   --allow <rule>        extra allowed permission rule, repeatable, e.g. 'Bash(npm test:*)'
#   --max-turns <n>       turn limit (default per role: implement 200, fix 120, review 60, test 80)
#   --timeout <t>         wall-clock limit: 45 or 45m (minutes), 90s (seconds); the step is killed
#                         when it runs out (default per role: implement 60m, fix 40m, review 20m, test 45m)
#   --max-budget <usd>    spend limit passed to claude --max-budget-usd (API billing only)
#   --pretest <command>   test steps only: run the project's automated test command once, before the
#                         tester starts, and give the tester its output instead of having it run the
#                         suite itself. The result is reused by later steps at the same commit.
#   --suite <command>     implement and fix steps only: tell the worker not to run the full suite, and
#                         run it once after the step, if the step succeeded and made a commit. The
#                         result is reused by later steps at the same commit, and is the next step's
#                         baseline (what already failed before it).
#   --suite-timeout <t>   wall-clock limit for that run, like --timeout (default 15m)
#   --runs-dir <dir>      the main folder's .factory/runs, for a step in a git worktree (run this script
#                         from inside the worktree). Everything listed below goes there, project.md and
#                         engines are read from the .factory/ it is in, and the worker's file tools
#                         are limited to the worktree and its <ticket>/ folder there (its Bash commands
#                         are not a security boundary). The summary's paths are then absolute.
#                         Default: .factory/runs in the repository the step runs in
#   --watch               open a terminal window that shows the step live, as readable text
#                         (its thinking, messages, tool calls and results); see watch-step.sh
#
# Writes, under .factory/runs/<ticket>/ (or <runs-dir>/<ticket>/):
#   <step>.prompt.md     the full prompt that was sent
#   <step>.jsonl         the live event stream (watch it with watch-step.sh <ticket> <step>)
#   <step>.stderr.txt    claude's stderr
#   <step>.result.json   the final result event, verbatim (its "result" field is the step's answer)
#   <step>.summary.json  the one-line summary this script prints last
#   usage.log            plan usage samples from the step's log (see plan-usage.sh)
#   <step>.automated.txt with --pretest or --suite: the test command's output (first line: its exit code)
# and, under .factory/runs/suite/ (or <runs-dir>/suite/):
#   <sha>.txt            the same, kept per commit so a later step can reuse it or compare against it
#
# Ending this script early, even by force, also ends the worker and everything it started.
#
# Exit codes: 0 the step succeeded, 1 the step failed (the summary says how), 2 bad usage or setup.
#
# Environment: FACTORY_USER_DIR (default ~/.claude/factory) holds your own engines/ and config.json.
# FACTORY_CLAUDE_BIN overrides the claude command (used by the tests). FACTORY_WATCH=1 acts like --watch.

set -uo pipefail

die() { printf 'run-step: %s\n' "$*" >&2; exit 2; }
need_arg() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
join_by() { local sep=$1 out="" item; shift; for item in "$@"; do out="${out:+$out$sep}$item"; done; printf '%s' "$out"; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
plugin_root=$(cd "$script_dir/.." && pwd)
user_dir="${FACTORY_USER_DIR:-$HOME/.claude/factory}"
claude_bin="${FACTORY_CLAUDE_BIN:-claude}"

ticket="" step="" role="" engine="" task="" resume="" max_turns="" timeout="" budget="" pretest="" suite="" suite_timeout=15m runs_arg="" check=false watch=false
allow=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ticket)     need_arg "$@"; ticket=$2; shift 2 ;;
    --step)       need_arg "$@"; step=$2; shift 2 ;;
    --role)       need_arg "$@"; role=$2; shift 2 ;;
    --engine)     need_arg "$@"; engine=$2; shift 2 ;;
    --task)       need_arg "$@"; task=$2; shift 2 ;;
    --resume)     need_arg "$@"; resume=$2; shift 2 ;;
    --allow)      need_arg "$@"; allow+=("$2"); shift 2 ;;
    --max-turns)  need_arg "$@"; max_turns=$2; shift 2 ;;
    --timeout)    need_arg "$@"; timeout=$2; shift 2 ;;
    --max-budget) need_arg "$@"; budget=$2; shift 2 ;;
    --pretest)    need_arg "$@"; pretest=$2; shift 2 ;;
    --suite)      need_arg "$@"; suite=$2; shift 2 ;;
    --suite-timeout) need_arg "$@"; suite_timeout=$2; shift 2 ;;
    --runs-dir)   need_arg "$@"; runs_arg=$2; shift 2 ;;
    --check)      check=true; shift ;;
    --watch)      watch=true; shift ;;
    -h|--help)    sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)            die "unknown option: $1 (see --help)" ;;
  esac
done

[ -n "$engine" ] || die "--engine is required"
[[ "$engine" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "bad engine name: $engine"

root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"

# main_root holds the .factory/ that settings are read from and run files go to: this repository, or
# with --runs-dir the main folder while the step works in a worktree. runs_shown is the runs folder as
# prompts and the summary name it.
main_root=$root runs_shown=.factory/runs
if [ -n "$runs_arg" ]; then
  # A Node caller on Windows passes backslashes; everything here, the worker included, takes D:/a/b.
  command -v cygpath >/dev/null 2>&1 && runs_arg=${runs_arg//\\//}
  # The folder itself may not exist yet, but the .factory/ it goes in must.
  main_root=$(cd "$(dirname "$runs_arg")" 2>/dev/null && { pwd -W 2>/dev/null || pwd -P; }) ||
    die "--runs-dir: no such folder: $(dirname "$runs_arg")"
  case "$main_root/$(basename "$runs_arg")" in */.factory/runs) ;; *)
    die "--runs-dir must be a project's .factory/runs folder" ;; esac
  main_root=${main_root%/.factory}
  runs_shown="$main_root/.factory/runs"
fi
runs_root="$main_root/.factory/runs"
cd "$root" || die "cannot enter $root"

# ---------------------------------------------------------------------------------------------
# Engine: the first <engine>.env found in the project, then your user folder, then the plugin.
# ---------------------------------------------------------------------------------------------
engine_file=""
for dir in "$main_root/.factory/engines" "$user_dir/engines" "$plugin_root/engines"; do
  if [ -f "$dir/$engine.env" ]; then engine_file="$dir/$engine.env"; break; fi
done
[ -n "$engine_file" ] || die "engine '$engine' not found. Looked for $engine.env in .factory/engines/, $user_dir/engines/ and the plugin's engines/. Copy one from the plugin's engines/examples/."

eng_keys=() eng_vals=()
f_model="" f_key_env="" f_key_cmd="" f_key_target="ANTHROPIC_AUTH_TOKEN" f_keep="" kind="plan"
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line=${line%$'\r'}
  line="${line#"${line%%[![:space:]]*}"}"
  case "$line" in ''|'#'*) continue ;; esac
  case "$line" in 'export '*) line=${line#export } ;; esac
  key=${line%%=*} val=${line#*=}
  [ "$key" != "$line" ] || die "$engine_file:$lineno: expected NAME=value"
  [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$engine_file:$lineno: bad variable name '$key'"
  case "$val" in \"*\") val=${val#\"}; val=${val%\"} ;; \'*\') val=${val#\'}; val=${val%\'} ;; esac
  case "$key" in
    FACTORY_MODEL)      f_model=$val ;;
    FACTORY_KEY_ENV)    f_key_env=$val ;;
    FACTORY_KEY_CMD)    f_key_cmd=$val ;;
    FACTORY_KEY_TARGET) f_key_target=$val ;;
    FACTORY_KEEP_ENV)   f_keep=$val ;;
    FACTORY_*)          die "$engine_file:$lineno: unknown setting $key" ;;
    ANTHROPIC_AUTH_TOKEN|ANTHROPIC_API_KEY)
      die "$engine_file:$lineno: don't put keys in engine files; use FACTORY_KEY_ENV or FACTORY_KEY_CMD" ;;
    ANTHROPIC_*|CLAUDE_*)
      eng_keys+=("$key"); eng_vals+=("$val")
      [ "$key" = ANTHROPIC_BASE_URL ] && kind="compatible" ;;
    *) die "$engine_file:$lineno: $key is not allowed; engine files set only ANTHROPIC_*, CLAUDE_* and FACTORY_* names" ;;
  esac
done < "$engine_file"

case "$f_key_target" in ANTHROPIC_AUTH_TOKEN|ANTHROPIC_API_KEY) ;; *)
  die "$engine_file: FACTORY_KEY_TARGET must be ANTHROPIC_AUTH_TOKEN or ANTHROPIC_API_KEY" ;; esac

# The key is read now, before the inherited environment is cleared below.
token="" key_status="none" key_problem=""
if [ -n "$f_key_cmd" ]; then
  if token=$(cd "$main_root" && bash -c "$f_key_cmd" 2>/dev/null); then
    token=$(printf '%s' "$token" | tr -d '\r\n')
  else
    token=""
  fi
  if [ -n "$token" ]; then key_status="ok"; else key_status="missing"; key_problem="FACTORY_KEY_CMD printed no key"; fi
elif [ -n "$f_key_env" ]; then
  [[ "$f_key_env" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$engine_file: bad FACTORY_KEY_ENV name '$f_key_env'"
  eval "token=\${$f_key_env-}"
  if [ -n "$token" ]; then key_status="ok"; else key_status="missing"; key_problem="environment variable $f_key_env is empty"; fi
elif [ "$kind" = compatible ]; then
  key_status="missing"; key_problem="a compatible engine needs FACTORY_KEY_ENV or FACTORY_KEY_CMD"
fi

if $check; then
  version=$("$claude_bin" --version 2>/dev/null | head -n 1) || version=""
  model=$f_model
  for i in ${eng_keys[@]+"${!eng_keys[@]}"}; do [ "${eng_keys[$i]}" = ANTHROPIC_MODEL ] && model=${eng_vals[$i]}; done
  usable=true problem=$key_problem
  [ "$key_status" = missing ] && usable=false
  if [ -z "$version" ]; then usable=false; problem="${problem:+$problem; }claude CLI not found ($claude_bin)"; fi
  printf '{"engine":"%s","usable":%s,"kind":"%s","file":"%s","model":"%s","key":"%s","problem":"%s","claude":"%s"}\n' \
    "$engine" "$usable" "$kind" "$engine_file" "${model:-default}" "$key_status" "$problem" "${version:-missing}"
  $usable && exit 0 || exit 1
fi

[ "$key_status" = missing ] && die "engine '$engine': $key_problem"

# ---------------------------------------------------------------------------------------------
# Step arguments
# ---------------------------------------------------------------------------------------------
[[ "$ticket" =~ ^[0-9]+$ ]] || die "--ticket must be an issue number"
[[ "$step" =~ ^[a-z]+(-[0-9]+)?$ ]] || die "--step must look like implement, review-1 or fix-2"
case "$role" in
  implement) role_prompt=implementer; d_turns=200; d_timeout=60m ;;
  fix)       role_prompt=implementer; d_turns=120; d_timeout=40m ;;
  review)    role_prompt=reviewer;    d_turns=60;  d_timeout=20m ;;
  test)      role_prompt=tester;      d_turns=80;  d_timeout=45m ;;
  *)         die "--role must be implement, fix, review or test" ;;
esac
[ -n "$task" ] && [ -f "$task" ] || die "--task must name an existing file"
max_turns=${max_turns:-$d_turns}
[[ "$max_turns" =~ ^[0-9]+$ ]] || die "--max-turns must be a number"
timeout=${timeout:-$d_timeout}
[[ "$timeout" =~ ^([0-9]+)([sm]?)$ ]] || die "--timeout must look like 45, 45m or 90s"
timeout_s=$(( 10#${BASH_REMATCH[1]} ))
[ "${BASH_REMATCH[2]}" = s ] || timeout_s=$(( timeout_s * 60 ))
[ "$timeout_s" -gt 0 ] || die "--timeout must be more than zero"
[ -z "$budget" ] || [[ "$budget" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--max-budget must be a number"
[ -z "$pretest" ] || [ "$role" = test ] || die "--pretest is only for --role test"
[ -z "$suite" ] || [ "$role" = implement ] || [ "$role" = fix ] || die "--suite is only for --role implement or fix"
[[ "$suite_timeout" =~ ^([0-9]+)([sm]?)$ ]] || die "--suite-timeout must look like 15, 15m or 90s"
suite_timeout_s=$(( 10#${BASH_REMATCH[1]} ))
[ "${BASH_REMATCH[2]}" = s ] || suite_timeout_s=$(( suite_timeout_s * 60 ))

# ---------------------------------------------------------------------------------------------
# Permissions. Deny rules win over allow rules, so --allow can't reopen anything denied here.
# ---------------------------------------------------------------------------------------------
read_tools=(Read Glob Grep TodoWrite
  'Bash(git status:*)' 'Bash(git diff:*)' 'Bash(git log:*)' 'Bash(git show:*)' 'Bash(git blame:*)'
  'Bash(git rev-parse:*)' 'Bash(git ls-files:*)' 'Bash(gh issue view:*)' 'Bash(gh issue list:*)'
  'Bash(ls:*)' 'Bash(cat:*)' 'Bash(head:*)' 'Bash(tail:*)' 'Bash(wc:*)' 'Bash(grep:*)')
deny_always=(
  'Bash(git push:*)' 'Bash(git checkout:*)' 'Bash(git switch:*)' 'Bash(git reset:*)' 'Bash(git rebase:*)'
  'Bash(git merge:*)' 'Bash(git stash:*)' 'Bash(git clean:*)' 'Bash(git restore:*)' 'Bash(git revert:*)'
  'Bash(git cherry-pick:*)' 'Bash(git branch:*)' 'Bash(git tag:*)' 'Bash(git config:*)' 'Bash(git remote:*)'
  'Bash(git add -A:*)' 'Bash(git add --all:*)' 'Bash(git add -u:*)' 'Bash(git add --update:*)'
  'Bash(git add .)' 'Bash(git add -- .)' 'Bash(git commit -a:*)' 'Bash(git commit --all:*)'
  'Bash(git commit --amend:*)'
  'Bash(gh pr:*)' 'Bash(gh issue edit:*)' 'Bash(gh issue close:*)' 'Bash(gh issue comment:*)'
  'Bash(gh issue create:*)' 'Bash(gh issue delete:*)' 'Bash(gh repo:*)' 'Bash(gh api:*)' 'Bash(gh label:*)'
  'Bash(gh release:*)' 'Bash(rm:*)' 'Bash(rmdir:*)')
no_write=(Edit Write NotebookEdit 'Bash(git add:*)' 'Bash(git commit:*)')

case "$role" in
  implement|fix)
    allowed=("${read_tools[@]}" Edit Write NotebookEdit Skill Agent 'Bash(git add:*)' 'Bash(git commit:*)')
    denied=("${deny_always[@]}")
    mode=acceptEdits ;;
  review)
    allowed=("${read_tools[@]}")
    denied=("${deny_always[@]}" "${no_write[@]}" Agent)
    mode=default ;;
  test)
    allowed=("${read_tools[@]}" Skill)
    denied=("${deny_always[@]}" "${no_write[@]}")
    mode=default ;;
esac
if [ -n "$runs_arg" ]; then
  # A bare Read or Edit rule allows any path, the main folder included. Without them the permission
  # mode limits the file tools to the worktree and the --add-dir folder (see args below).
  # This keeps a worker from straying; it is not a security boundary, because the Bash rules aren't
  # one. Claude Code refuses `cat` or `grep` on a path outside those folders, but not every option
  # that takes a path: `git blame --contents <file>` reads and `git diff --output=<file>` writes
  # anywhere.
  scoped=()
  for rule in "${allowed[@]}"; do
    case "$rule" in Read|Glob|Grep|Edit|Write|NotebookEdit) ;; *) scoped+=("$rule") ;; esac
  done
  allowed=("${scoped[@]}")
fi
allowed+=(${allow[@]+"${allow[@]}"})

# ---------------------------------------------------------------------------------------------
# Prompt and output files
# ---------------------------------------------------------------------------------------------
run_dir_rel="$runs_shown/$ticket"
run_dir="$runs_root/$ticket"
mkdir -p "$run_dir" || die "cannot create $run_dir"
# Run output never belongs in git, even in a project where /factory:setup hasn't written .factory/.gitignore.
[ -f "$runs_root/.gitignore" ] || printf '*\n' > "$runs_root/.gitignore"
prompt_file="$run_dir/$step.prompt.md"
log="$run_dir/$step.jsonl"
err="$run_dir/$step.stderr.txt"
result_file="$run_dir/$step.result.json"
summary_file="$run_dir/$step.summary.json"
automated_file="$run_dir/$step.automated.txt"
rm -f "$log" "$err" "$result_file" "$summary_file" "$automated_file"

# A watch window follows the log from here; it waits for the log to appear and stops at the result.
# It is started detached, so it can never hold up or fail the step.
if $watch || [ "${FACTORY_WATCH:-0}" = 1 ]; then
  bash "$script_dir/watch-step.sh" --window "$log" >/dev/null < /dev/null || true
fi

started=$SECONDS

# ---------------------------------------------------------------------------------------------
# Starting a child (the worker or the suite) and ending it with everything it started: when it runs
# out of time, and when this script is ended early. A signal is handled by the trap; one that arrives
# while a child is being started waits until the child's id is known. A forced end (kill -9, and any
# kill from a Windows program) runs no trap, so a background process watches each child and ends it
# when this script is gone. The child starts that process itself, before its real work, so it never
# works unwatched. The watcher may take a second or so to notice.
#
# On Windows the watcher is step-job.ps1, which holds the child in a job object: Windows itself then
# keeps track of all it starts. Following process ids doesn't do there. Git Bash and Windows each know
# only some of the parents, native programs take their direct children along when they end and leave
# the rest without a parent, and ids are reused fast enough to hit a program that isn't ours.
# ---------------------------------------------------------------------------------------------
on_windows=false own_group=""
if [ -r "/proc/$$/winpid" ] && command -v taskkill >/dev/null 2>&1; then on_windows=true
else own_group=$(ps -o pgid= -p "$$" | tr -d ' '); fi

# list_tree <pid>: sets tree_found to the process, its group and all their descendants that are alive.
# tree_groups carries the groups found to the next call, to trace those whose parent has ended since.
# Not used on Windows.
tree_found=() tree_groups=""
list_tree() {
  local out
  # Z: ended, and only waiting for its parent to notice.
  out=$(ps -A -o pid= -o ppid= -o pgid= -o stat= | awk -v root="$1" -v own="$own_group" -v seen="$tree_groups" '
    $4 !~ /^Z/ { ppid[$1] = $2; pgid[$1] = $3 }
    END {
      n = split(seen, g, " ")
      for (i = 1; i <= n; i++) groups[g[i]] = 1
      groups[root] = 1
      do {
        more = 0
        for (p in ppid) if (!(p in found) && (p == root || pgid[p] in groups || ppid[p] in found)) {
          found[p] = 1; more = 1
          if (pgid[p] != own) groups[pgid[p]] = 1
        }
      } while (more)
      for (p in found) printf "%s ", p
      print ""
      for (p in groups) printf "%s ", p
    }')
  read -ra tree_found <<< "${out%%$'\n'*}"
  tree_groups=${out#*$'\n'}
}

# kill_tree <pid>: end a child and everything it started.
kill_tree() {
  local pid=$1 signal=TERM round winpid=""
  if $on_windows; then
    # The stop file comes first: a child that isn't in its job yet sees it and doesn't start.
    : > "$job.stop"
    for round in {1..100}; do
      if [ ! -f "$job.ready" ] || [ ! -f "$job.stop" ]; then break; fi
      sleep 0.1
    done
    if [ -f "$job.stop" ]; then # no job, or no answer: do what can be done without
      [ -r "/proc/$pid/winpid" ] && read -r winpid < "/proc/$pid/winpid"
      [ -n "$winpid" ] && taskkill //F //T //PID "$winpid" >/dev/null 2>&1
      kill -TERM -- "-$pid" >/dev/null 2>&1
      sleep 2
    fi
    kill -KILL -- "-$pid" >/dev/null 2>&1
    rm -f "$job.stop"
    return 0
  fi
  # Listed and ended again until nothing is left: a worker can start something between the two.
  tree_groups=""
  for round in 1 2 3 4 5 6; do
    list_tree "$pid"
    [ "$round" = 1 ] || [ "${#tree_found[@]}" -gt 0 ] || break
    [ "${#tree_found[@]}" -eq 0 ] || kill "-$signal" "${tree_found[@]}" >/dev/null 2>&1
    kill "-$signal" -- "-$pid" >/dev/null 2>&1
    [ "$signal" = KILL ] || sleep 2 # to end by themselves
    signal=KILL
  done
  return 0
}

child_pid="" starting=false stop_code="" children=0 job=""
stop_early() {
  if $starting; then stop_code=${stop_code:-$1}; return; fi
  trap '' INT TERM HUP
  [ -n "$child_pid" ] && kill_tree "$child_pid"
  exit "$1"
}
trap 'stop_early 130' INT
trap 'stop_early 143' TERM
trap 'stop_early 129' HUP

# start_child <command...>: run it in the background, in its own process group, and set child_pid.
# Call child_done once it has been waited for.
start_child() {
  children=$((children + 1))
  job="$run_dir/.$step.$$.$children.job" # step-job.ps1's control files
  starting=true
  set -m
  run_watched "$@" &
  child_pid=$!
  set +m
  starting=false
  [ -z "$stop_code" ] || stop_early "$stop_code"
}
child_done() {
  child_pid=""
  if [ -f "$job.ready" ]; then : > "$job.done"; fi
}

run_watched() { # in the child
  # Bash 3.2 has no BASHPID; there, a shell started from here reports its parent.
  local self=${BASHPID:-} winpid runner_winpid
  # shellcheck disable=SC2016
  [ -n "$self" ] || self=$(exec sh -c 'echo "$PPID"')
  # Either watcher is started through a subshell that exits at once, in a group of its own, so killing
  # this script's group or Windows process tree doesn't take it along.
  if $on_windows; then
    read -r winpid < "/proc/$self/winpid"
    { read -r runner_winpid < "/proc/$$/winpid"; } 2>/dev/null || exit 1
    set -m
    # From /, so it never keeps a worktree from being removed.
    ( (
      cd / || exit
      powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$script_dir/step-job.ps1" \
        -Child "$winpid" -Runner "$runner_winpid" -Control "$job" || : > "$job.failed"
    ) & ) > /dev/null 2>&1 < /dev/null &
    wait "$!"
    set +m
    for _ in {1..300}; do
      if [ -f "$job.ready" ] || [ -f "$job.failed" ] || [ -f "$job.stop" ]; then break; fi
      sleep 0.1
    done
  fi
  if [ ! -f "$job.ready" ]; then
    set -m
    ( (
      while kill -0 "$self"; do
        kill -0 "$$" || { kill_tree "$self"; break; }
        sleep 1
      done
    ) & ) > /dev/null 2>&1 < /dev/null &
    wait "$!"
    set +m
  fi
  rm -f "$job.failed"
  if [ -f "$job.stop" ] || ! kill -0 "$$" 2>/dev/null; then exit 1; fi
  "$@"
}

# ---------------------------------------------------------------------------------------------
# The automated suite, run here rather than by a worker: before a test step (--pretest) and after an
# implement or fix step (--suite). Results are kept per commit under .factory/runs/suite/: a later
# step at the same HEAD reuses one, and the result at a step's starting commit is its baseline. A
# run that timed out is not kept. Steps in several worktrees may share the folder, so a result is
# put in place whole.
# ---------------------------------------------------------------------------------------------
suite_dir="$runs_root/suite"
suite_dir_rel="$runs_shown/suite"
automated_exit="" automated_reused=false head_sha=""
start_sha=$(git rev-parse HEAD 2>/dev/null) || start_sha=""

# run_suite <command> <deadline in $SECONDS>: writes $automated_file, sets automated_exit,
# automated_reused and head_sha.
run_suite() {
  local cmd=$1 deadline=$2 cache body pid code suite_timed_out=false
  head_sha=$(git rev-parse HEAD 2>/dev/null) || head_sha=""
  cache="$suite_dir/${head_sha:-nohead}.txt"
  if [ -n "$head_sha" ] && [ -f "$cache" ] && cp "$cache" "$automated_file"; then
    automated_reused=true
  else
    body="$run_dir/$step.automated.tmp"
    # Watched like the step itself, not with `timeout`: macOS has none, and on Windows it can be
    # timeout.exe, which only sleeps.
    start_child bash -c "$cmd" > "$body" 2>&1 < /dev/null
    pid=$child_pid
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$SECONDS" -ge "$deadline" ]; then
        suite_timed_out=true
        kill_tree "$pid"
        break
      fi
      sleep 1
    done
    wait "$pid" 2>/dev/null
    code=$?
    child_done
    $suite_timed_out && code=124
    { printf 'exit code: %s\n' "$code"; cat "$body"; } > "$automated_file"
    rm -f "$body"
    if [ -n "$head_sha" ] && [ "$code" != 124 ] && [ "$code" != 137 ]; then
      mkdir -p "$suite_dir" && cp "$automated_file" "$cache.$$.tmp" && mv -f "$cache.$$.tmp" "$cache"
      rm -f "$cache.$$.tmp"
    fi
  fi
  automated_exit=$(head -n 1 "$automated_file" | sed 's/^exit code: //')
}

[ -n "$pretest" ] && run_suite "$pretest" $((started + timeout_s))

{
  if [ -z "$resume" ]; then
    cat "$plugin_root/roles/$role_prompt.md"
    printf '\n\n# Project\n\n'
    if [ -f "$main_root/.factory/project.md" ]; then cat "$main_root/.factory/project.md"
    else printf '(This project has no .factory/project.md. Use CLAUDE.md and the repository itself.)\n'; fi
    printf '\n\n# Your task\n\n'
  fi
  cat "$task"
  if [ -n "$runs_arg" ]; then
    printf '\n\n# Run folder\n\n'
    printf 'You are working in a git worktree. This run keeps its files outside it, in:\n\n    %s\n\n' "$run_dir"
    printf "That folder already exists. Wherever these instructions say \`.factory/runs/\`, use it instead, by its\n"
    printf 'full path: read run files there, and put screenshots, other output and scratch files there. It is\n'
    printf "the only place outside the worktree you may use. Never write under the worktree's own \`.factory/runs/\`.\n"
  fi
  if [ -n "$pretest" ]; then
    reused_note=""
    $automated_reused && reused_note=", reused from an earlier step at the same commit"
    printf '\n\n# Automated tests (already run)\n\n'
    printf 'The runner already ran the automated tests for you, at commit %s:\n\n    %s\n\n' "${head_sha:-unknown}" "$pretest"
    printf "Exit code %s. The full output is in \`%s\` (its first line is the exit code)%s.\n" \
      "$automated_exit" "$run_dir_rel/$step.automated.txt" "$reused_note"
    printf 'Read that file for the automated-tests step. Do not run the full suite again: rerun a single\n'
    printf 'test (with the filter option from Testing) only if you need more detail on a failure.\n'
  fi
  if [ -n "$suite" ]; then
    printf '\n\n# Full test suite (the runner runs it)\n\n'
    printf 'Do not run the full automated suite yourself. When you finish, the runner runs it once at your\n'
    printf 'last commit:\n\n    %s\n\n' "$suite"
    printf 'and any new failure comes back to you as a problem to fix. While you work, run only the tests that\n'
    printf "cover what you changed, using the project's filter option (see Checks and Testing).\n"
  fi
} > "$prompt_file" || die "cannot write $prompt_file"

args=(-p --output-format stream-json --verbose
  --permission-mode "$mode" --max-turns "$max_turns"
  --allowedTools "$(join_by , "${allowed[@]}")"
  --disallowedTools "$(join_by , "${denied[@]}")")
[ -n "$runs_arg" ] && args+=(--add-dir "$run_dir")
[ -n "$f_model" ] && args+=(--model "$f_model")
[ -n "$resume" ] && args+=(--resume "$resume")
[ -n "$budget" ] && args+=(--max-budget-usd "$budget")

# ---------------------------------------------------------------------------------------------
# Launch. A step started from inside Claude Code (the desktop app, an IDE, another session)
# inherits that session's CLAUDE*/ANTHROPIC* variables, which would override the engine's
# endpoint, key and account. Clear them for the child only, keeping CLAUDE_CONFIG_DIR (where the
# CLI's own sign-in lives) and anything the engine lists in FACTORY_KEEP_ENV.
# ---------------------------------------------------------------------------------------------
launch() {
  local keep=" CLAUDE_CONFIG_DIR $f_keep " name i
  while IFS= read -r name; do
    case "$keep" in *" $name "*) ;; *) unset "$name" ;; esac
  done < <( { compgen -e 2>/dev/null || env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'; } |
            grep -E '^(CLAUDE|ANTHROPIC)|^USE_(LOCAL|STAGING)_OAUTH$')
  for i in ${eng_keys[@]+"${!eng_keys[@]}"}; do export "${eng_keys[$i]}=${eng_vals[$i]}"; done
  [ -n "$token" ] && export "$f_key_target=$token"
  exec "$claude_bin" "${args[@]}" < "$prompt_file" > "$log" 2> "$err"
}

start_child launch
pid=$child_pid
timed_out=false
while kill -0 "$pid" 2>/dev/null; do
  if [ $((SECONDS - started)) -ge "$timeout_s" ]; then
    timed_out=true
    printf 'run-step: timed out after %ss; stopping the step\n' "$timeout_s" >> "$err"
    kill_tree "$pid"
    break
  fi
  sleep 2
done
wait "$pid" 2>/dev/null
exit_code=$?
child_done

# The suite after an implement or fix step: only when the step finished and moved HEAD, so a failed
# step (which the orchestrator reruns) or one that committed nothing spends no time on it.
if [ -n "$suite" ] && ! $timed_out && [ "$exit_code" = 0 ] &&
   [ "$(git rev-parse HEAD 2>/dev/null)" != "$start_sha" ] &&
   grep '"type":"result"' "$log" 2>/dev/null | tail -n 1 | grep -q '"is_error":false'; then
  run_suite "$suite" $((SECONDS + suite_timeout_s))
fi
elapsed=$((SECONDS - started))
# Plan usage samples from this step, for the run's usage report (see plan-usage.sh).
bash "$script_dir/plan-usage.sh" record "$log" "$runs_root" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------------------------
# Summary. Only top-level scalars are pulled out of the result event; the answer text stays in
# <step>.result.json for the orchestrator to read.
# ---------------------------------------------------------------------------------------------
result_line=$(grep '"type":"result"' "$log" 2>/dev/null | tail -n 1)
[ -n "$result_line" ] && printf '%s\n' "$result_line" > "$result_file"

field() {
  local m
  m=$(printf '%s' "$result_line" | grep -oE "\"$1\":[[:space:]]*(\"[^\"]*\"|[^,}]*)" | head -n 1)
  m=${m#*:}
  m="${m#"${m%%[![:space:]]*}"}"
  m=${m#\"}; m=${m%\"}
  printf '%s' "$m"
}
jstr() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=$(printf '%s' "$s" | tr '\r\n\t' '   '); printf '"%s"' "$s"; }
jnum() { case "$1" in ''|null|*[!0-9.eE+-]*) printf 'null' ;; *) printf '%s' "$1" ;; esac; }
jopt() { [ -n "$1" ] && jstr "$1" || printf 'null'; }

is_error=$(field is_error)
subtype=$(field subtype)
session_id=$(field session_id)
cost=$(field total_cost_usd)
duration_ms=$(field duration_ms)
num_turns=$(field num_turns)
api_status=$(field api_error_status)

# Engine trouble is judged only on runs that errored, and from the API status first: matching
# loose words like "balance" or "credit" in ordinary output caused false engine switches before.
out_of_usage=false rate_limited=false
if [ -z "$result_line" ] || [ "$is_error" != false ]; then
  haystack="$result_line $(tail -n 40 "$err" 2>/dev/null)"
  if [ "$api_status" = 402 ] || printf '%s' "$haystack" | grep -qiE \
      'insufficient[ _-]?(balance|credit|funds|quota)|credit balance is too low|usage limit|out of (credits|usage)|quota (exceeded|exhausted)'; then
    out_of_usage=true
  elif [ "$api_status" = 429 ] || [ "$api_status" = 529 ] || printf '%s' "$haystack" | grep -qiE \
      'rate[ _-]?limit|too many requests|overloaded'; then
    rate_limited=true
  fi
fi

ok=false
if $timed_out; then status=timed_out
elif $out_of_usage; then status=out_of_usage
elif $rate_limited; then status=rate_limited
elif [ -z "$result_line" ]; then status=no_result
elif [ "$is_error" = false ] && [ "$subtype" = success ]; then status=ok; ok=true
elif [ "$subtype" = error_max_turns ]; then status=max_turns
else status=error
fi

summary=$(printf '{"ok":%s,"status":"%s","ticket":%s,"step":"%s","role":"%s","engine":"%s","session_id":%s,"cost_usd":%s,"duration_ms":%s,"elapsed_s":%s,"num_turns":%s,"subtype":%s,"api_error_status":%s,"exit_code":%s,"result_file":%s,"log":%s,"automated_exit_code":%s,"automated_file":%s,"suite_baseline_file":%s}' \
  "$ok" "$status" "$ticket" "$step" "$role" "$engine" "$(jopt "$session_id")" "$(jnum "$cost")" \
  "$(jnum "$duration_ms")" "$elapsed" "$(jnum "$num_turns")" "$(jopt "$subtype")" "$(jnum "$api_status")" \
  "$exit_code" "$([ -n "$result_line" ] && jstr "$run_dir_rel/$step.result.json" || printf 'null')" \
  "$(jstr "$run_dir_rel/$step.jsonl")" "$(jnum "$automated_exit")" \
  "$([ -n "$automated_exit" ] && jstr "$run_dir_rel/$step.automated.txt" || printf 'null')" \
  "$([ -n "$suite" ] && [ -n "$start_sha" ] && [ -f "$suite_dir/$start_sha.txt" ] && jstr "$suite_dir_rel/$start_sha.txt" || printf 'null')")
printf '%s\n' "$summary" > "$summary_file"
printf '%s\n' "$summary"
$ok && exit 0 || exit 1
