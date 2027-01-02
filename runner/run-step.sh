#!/usr/bin/env bash
# run-step.sh: run one factory step as a headless Claude Code session.
#
# Usage (from anywhere inside the project's git repository):
#   run-step.sh --ticket 12 --step implement --role implement --engine sonnet --task <file> [options]
#   run-step.sh --check --engine deepseek        resolve an engine and report on it; runs nothing
#   run-step.sh --ticket 12 --step merge-1 --role suite --suite <command> [--suite-timeout <t>] [--runs-dir <dir>]
#                         only run the test suite, at the current commit: no worker, engine or task. It reuses and
#                         keeps results as below, and its short summary has the automated_* fields
#   run-step.sh --ticket 12 --step worktree-setup --role setup --suite <command> [--timeout <t>] [--runs-dir <dir>]
#                         only run a command in the worktree (worktree_setup): no worker, engine or task, and its
#                         result is not cached. Its summary has ok, automated_exit_code, automated_file and timed_out
#
# Required for a step:
#   --ticket <n>          GitHub issue number
#   --step <name>         name for this step's files, e.g. implement, review-1, test-2, fix-1
#   --role <role>         implement | fix | review | test | judge | suite | setup (decides prompt, permissions and limits)
#   --engine <name>       an engine file name, without .env (see README.md, Engines)
#   --task <file>         markdown with this step's task: ticket text, BASE, what to test, problems
# Options:
#   --resume <id>         continue an earlier session (fix steps); the role prompt is not re-sent
#   --allow <rule>        extra allowed permission rule, repeatable, e.g. 'Bash(npm test:*)'
#   --max-turns <n>       turn limit (default per role: implement 200, fix 120, review 60, test 80, judge 5)
#   --timeout <t>         wall-clock limit: 45 or 45m (minutes), 90s (seconds); the step is killed
#                         when it runs out (default per role: implement 60m, fix 40m, review 20m, test 45m,
#                         judge 5m)
#   --max-budget <usd>    spend limit passed to claude --max-budget-usd (API billing only)
#   --pretest <command>   test steps only: run the project's automated test command once, before the
#                         tester starts, and give the tester its output instead of having it run the
#                         suite itself. The result is reused by later steps at the same commit.
#   --suite <command>     implement and fix steps only: tell the worker not to run the full suite, and
#                         run it once after the step, if the step succeeded and made a commit. The
#                         result is reused by later steps at the same commit, and is the next step's
#                         baseline (what already failed before it).
#   --suite-from <sha>    with --suite: count commits made since <sha>, not only this step's own. For a
#                         step that is run again after a try that committed but didn't finish
#   --suite-timeout <t>   wall-clock limit for that run, like --timeout (default 15m)
#   --runs-dir <dir>      the main folder's .factory/runs, for a step in a git worktree (run this script
#                         from inside the worktree). Everything listed below goes there, project.md and
#                         engines are read from the .factory/ it is in, and the worker's file tools
#                         are limited to the worktree and its <ticket>/ folder there (its Bash commands
#                         are not a security boundary). The summary's paths are then absolute.
#                         Default: .factory/runs in the repository the step runs in
#   --schema <file>       judge steps only, and required there: the JSON Schema the answer must have. A
#                         judge answers one question from its task alone: it gets no tools, MCP servers
#                         or skills. The answer is "structured_output" in <step>.result.json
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
# Exit codes: 0 the step succeeded, 1 the step failed (the summary says how), 2 bad usage or setup (on
# Windows also when the worker or suite can't be put in a job object: then it isn't started).
#
# Environment: FACTORY_USER_DIR (default ~/.claude/factory) holds your own engines/ and config.json.
# FACTORY_CLAUDE_BIN overrides the claude command (used by the tests). FACTORY_WATCH=1 acts like --watch.

set -uo pipefail
export FACTORY_WORKER=1

die() { printf 'run-step: %s\n' "$*" >&2; exit 2; }
need_arg() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
jstr() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=$(printf '%s' "$s" | tr '\r\n\t' '   '); printf '"%s"' "$s"; }
jnum() { case "$1" in ''|null|*[!0-9.eE+-]*) printf 'null' ;; *) printf '%s' "$1" ;; esac; }
join_by() { local sep=$1 out="" item; shift; for item in "$@"; do out="${out:+$out$sep}$item"; done; printf '%s' "$out"; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
plugin_root=$(cd "$script_dir/.." && pwd)
user_dir="${FACTORY_USER_DIR:-$HOME/.claude/factory}"
claude_bin="${FACTORY_CLAUDE_BIN:-claude}"

ticket="" step="" role="" engine="" task="" resume="" max_turns="" timeout="" budget="" pretest="" suite="" suite_from="" suite_timeout=15m runs_arg="" schema="" check=false watch=false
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
    --suite-from) need_arg "$@"; suite_from=$2; shift 2 ;;
    --suite-timeout) need_arg "$@"; suite_timeout=$2; shift 2 ;;
    --runs-dir)   need_arg "$@"; runs_arg=$2; shift 2 ;;
    --schema)     need_arg "$@"; schema=$2; shift 2 ;;
    --check)      check=true; shift ;;
    --watch)      watch=true; shift ;;
    -h|--help)    sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)            die "unknown option: $1 (see --help)" ;;
  esac
done

if [ "$role" = suite ]; then
  if [ -n "$engine$task$resume$pretest$schema" ] || $check; then
    die "--role suite takes only --suite, --suite-timeout and --runs-dir"
  fi
  engine=none
fi
if [ "$role" = setup ]; then
  if [ -n "$engine$task$resume$pretest$schema$suite_from" ] || $check; then
    die "--role setup takes only --suite, --timeout and --runs-dir"
  fi
  engine=none
fi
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
case "$role" in suite|setup) engine_file=/dev/null ;; esac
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
ticket_json=$ticket
if [[ "$ticket" =~ ^docs-[a-zA-Z0-9_-]+$ && -n "$runs_arg" ]]; then
  ticket_json="\"$ticket\""
else
  [[ "$ticket" =~ ^[0-9]+$ ]] || die "--ticket must be an issue number"
fi
[[ "$step" =~ ^[a-z]+(-[a-z]+)*(-[0-9]+)?$ ]] || die "--step must look like implement, review-1 or fix-2"
case "$role" in
  implement) role_prompt=implementer; d_turns=200; d_timeout=60m ;;
  fix)       role_prompt=implementer; d_turns=120; d_timeout=40m ;;
  review)    role_prompt=reviewer;    d_turns=60;  d_timeout=20m ;;
  test)      role_prompt=tester;      d_turns=80;  d_timeout=45m ;;
  judge)     role_prompt=judge;       d_turns=5;   d_timeout=5m ;;
  suite)     role_prompt="";          d_turns=1;   d_timeout=1m; [ -n "$suite" ] || die "--role suite needs --suite" ;;
  setup)     role_prompt="";          d_turns=1;   d_timeout=15m; [ -n "$suite" ] || die "--role setup needs --suite" ;;
  *)         die "--role must be implement, fix, review, test, judge, suite or setup" ;;
esac
case "$role" in
  suite|setup) ;;
  *) { [ -n "$task" ] && [ -f "$task" ]; } || die "--task must name an existing file" ;;
esac
max_turns=${max_turns:-$d_turns}
[[ "$max_turns" =~ ^[0-9]+$ ]] || die "--max-turns must be a number"
timeout=${timeout:-$d_timeout}
[[ "$timeout" =~ ^([0-9]+)([sm]?)$ ]] || die "--timeout must look like 45, 45m or 90s"
timeout_s=$(( 10#${BASH_REMATCH[1]} ))
[ "${BASH_REMATCH[2]}" = s ] || timeout_s=$(( timeout_s * 60 ))
[ "$timeout_s" -gt 0 ] || die "--timeout must be more than zero"
[ -z "$budget" ] || [[ "$budget" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--max-budget must be a number"
[ -z "$pretest" ] || [ "$role" = test ] || die "--pretest is only for --role test"
[ -z "$suite" ] || [ "$role" = implement ] || [ "$role" = fix ] || [ "$role" = suite ] || [ "$role" = setup ] || die "--suite is only for --role implement, fix, suite or setup"
if [ -n "$suite_from" ]; then
  [ -n "$suite" ] || die "--suite-from needs --suite"
  suite_from=$(git rev-parse --verify --quiet "$suite_from^{commit}") || die "--suite-from must name a commit"
fi
if [ "$role" = judge ]; then
  [ -n "$schema" ] && [ -f "$schema" ] || die "--role judge needs --schema with an existing file"
  [ "${#allow[@]}" = 0 ] || die "--allow is not for --role judge, which has no tools"
elif [ -n "$schema" ]; then
  die "--schema is only for --role judge"
fi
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
  'Bash(gh release:*)' 'Bash(rm:*)' 'Bash(rmdir:*)'
  # Claude can start this skill by itself, and a worker told to implement a ticket must not queue it.
  'Skill(factory:run)' 'Skill(factory:run *)')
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
  judge|suite|setup)
    mode=default ;; # no tools at all, so no rules either (see args below)
esac
if [ -n "$runs_arg" ] && [ "$role" != judge ] && [ "$role" != suite ] && [ "$role" != setup ]; then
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
if $watch || { [ "${FACTORY_WATCH:-0}" = 1 ] && [ "$role" != suite ]; }; then
  bash "$script_dir/watch-step.sh" --window "$log" >/dev/null < /dev/null || true
fi

started=$SECONDS

# ---------------------------------------------------------------------------------------------
# Starting a child (the worker or the suite), and ending it with everything it started: when it runs
# out of time, and when this script ends early, even by force.
#
# On Windows, step-job.ps1 runs the child in a job object and Windows does the rest: when that process
# ends, so does all it started. It ends when its stdin closes, which happens by itself when this script
# is gone. If the job can't be set up, the child is not started.
#
# Elsewhere, processes are traced by parent and group, and a small watcher that the child starts before
# its real work does it if this script is killed. An id counts as ours only as long as this script is its
# parent, or with the start time we saw.
# What can still be missed there:
#   - a program that moved to a group of its own and whose parent ended before we listed it
#   - an id reused in the instant between a listing and the kill, or within the clock tick it began in
#     (a second on macOS)
#   - everything, if the watcher itself is killed too
# ---------------------------------------------------------------------------------------------
on_windows=false
if [ -r "/proc/$$/winpid" ]; then on_windows=true; fi
child_pid="" starting=false stop_code="" job_stdin="" job_stdout="" job_timeout=30

# processes: one line for each: id, parent, group, state, start time (without colons). Not used on Windows.
processes() {
  if [ -r /proc/self/stat ]; then
    # ps on Linux works out start times from the clock, and can be a second off from call to call.
    cat /proc/[0-9]*/stat 2>/dev/null | sed -n 's/^\([0-9]*\) (.*) /\1 /p' | awk '{ print $1, $3, $4, $2, $21 }'
  else
    LC_ALL=C ps -A -o pid= -o ppid= -o pgid= -o stat= -o lstart= | awk '{
      start = $5 $6 $7 $8 $9; gsub(/:/, "", start); print $1, $2, $3, $4, start }'
  fi
}
# process_of <pid>: its parent and start time, "none" if it isn't running, nothing if that can't be told.
process_of() {
  processes | awk -v pid="$1" '$1 == pid && $4 !~ /^Z/ { print $2, $5; found = 1 } END { if (NR && !found) print "none" }'
}

# end_tree <pid> <start time>: end that process and everything it started. TERM first, then KILL,
# again until nothing of it is left.
end_tree() {
  local pid=$1 seen="$1:$2" signal=TERM out targets
  for _ in 1 2 3 4 5 6; do
    # Prints what to signal (ids, and -<group> for groups one of them is in), then seen for next time.
    out=$(processes | awk -v seen="$seen" -v self="$$" '
      { group[$1] = $3 }
      $4 !~ /^Z/ { parent[$1] = $2; start[$1] = $5 }
      END {
        if (!NR) { print "unknown"; exit }
        n = split(seen, s, " ")
        for (i = 1; i <= n; i++) { split(s[i], t, ":"); if (t[1] in start && start[t[1]] == t[2]) ours[t[1]] = 1 }
        do {
          more = 0
          for (p in ours) if (group[p] != group[self]) groups[group[p]] = 1
          for (p in parent) if (!(p in ours) && (parent[p] in ours || group[p] in groups)) { ours[p] = 1; more = 1 }
        } while (more)
        for (p in ours) printf "%s ", p
        for (g in groups) printf "-%s ", g
        print ""
        for (p in ours) printf "%s:%s ", p, start[p]
      }')
    read -ra targets <<< "${out%%$'\n'*}"
    if [ "${targets[0]-}" = unknown ]; then
      targets=("$pid" "-$pid") # no listing to check against: still end what we started
    else
      seen=${out#*$'\n'}
    fi
    [ "${#targets[@]}" -gt 0 ] || break
    kill "-$signal" -- "${targets[@]}" >/dev/null 2>&1
    [ "$signal" = KILL ] || sleep 2 # to end by themselves
    signal=KILL
  done
}

# end_child: end the current child and everything it started.
end_child() {
  local found
  [ -n "$child_pid" ] || return 0
  if $on_windows; then
    [ -z "$job_stdin" ] || eval "exec $job_stdin>&-"
    job_stdin=""
    wait "$child_pid" 2>/dev/null
    rm -f "$run_dir/$step.command.sh" "$run_dir/$step.job.txt"
  else
    # Ours for certain while this script is its parent.
    for _ in 1 2 3; do
      found=$(process_of "$child_pid")
      [ -z "$found" ] || break
      sleep 1
    done
    case "$found" in
      '' | "$$ "*) end_tree "$child_pid" "${found#* }" ;;
    esac
  fi
}

child_done() { # once it has been waited for
  child_pid=""
  if $on_windows; then rm -f "$run_dir/$step.command.sh" "$run_dir/$step.job.txt"; fi
}

# pause <seconds>: wait, or less when the child ends. On Windows without starting a program: Git Bash
# leaves a stuck process behind when it is killed while it starts one.
pause() {
  if ! $on_windows; then sleep "$1"; return; fi
  read -r -t "$1" -u "$job_stdout" _ 2>/dev/null
  [ "$?" -gt 128 ] || sleep 0.2 # not a timeout: the child has just ended
}

# A signal that arrives while a child is being started waits until the child is known.
stop_early() {
  if $starting; then stop_code=${stop_code:-$1}; return; fi
  trap '' INT TERM HUP
  end_child
  exit "$1"
}
trap 'stop_early 130' INT
trap 'stop_early 143' TERM
trap 'stop_early 129' HUP

# start_child <setup> <stdin> <stdout> <stderr> <command...>: run the command in the background, in its
# own process group, after calling the function <setup> there, and set child_pid. An empty <stderr>
# joins it to stdout. Call child_done once it has been waited for.
start_child() {
  local name ready="" rest="" command_file="$run_dir/$step.command.sh" job_errors="$run_dir/$step.job.txt"
  starting=true
  set -m
  if $on_windows; then
    {
      # What run_in_job and PowerShell's -ExecutionPolicy set isn't for the child: back to what it was.
      for name in MSYS2_ENV_CONV_EXCL PSExecutionPolicyPreference; do
        if [ -n "${!name+x}" ]; then printf 'export %s=%q\n' "$name" "${!name}"; else printf 'unset %s\n' "$name"; fi
      done
      printf 'exec'
      printf ' %q' "${@:5}"
      printf ' < %q > %q' "$2" "$3"
      if [ -n "$4" ]; then printf ' 2> %q\n' "$4"; else printf ' 2>&1\n'; fi
    } > "$command_file"
    # Not `coproc { ...; }`, which Bash 3.2 can't read.
    coproc run_in_job "$1" "$command_file" 2> "$job_errors"
    child_pid=$! job_stdout=${COPROC[0]-} job_stdin=${COPROC[1]-}
  else
    run_watched "$@" &
    child_pid=$!
  fi
  set +m
  if $on_windows; then
    if [ -n "$job_stdout" ]; then
      IFS= read -r -t "$job_timeout" -u "$job_stdout" ready 2>/dev/null
      # Out of time halfway through the line: the rest of it is on its way.
      if [ "$?" -gt 128 ] && [ -n "$ready" ]; then
        IFS= read -r -t "$job_timeout" -u "$job_stdout" rest 2>/dev/null
        ready+=$rest
      fi
    fi
    ready=${ready%$'\r'}
    if [ "$ready" != ready ]; then
      ready=${ready#failed: }
      [ -n "$ready" ] || ready=$(tr -s '\r\n ' ' ' < "$job_errors" | cut -c1-300)
      end_child
      die "the ${step} step was stopped: its $([ "$1" = worker_env ] && echo worker || echo test suite) can't run without a Windows job object (${ready:-step-job.ps1 did not answer within ${job_timeout}s})"
    fi
  fi
  starting=false
  [ -z "$stop_code" ] || stop_early "$stop_code"
  if $on_windows; then
    trap '' PIPE # if the job ended just now, waiting for it tells
    printf 'g' >&"$job_stdin"
    trap - PIPE
  fi
}

run_in_job() { # <setup> <command file>, in the child, on Windows
  local runner_winpid
  read -r runner_winpid < "/proc/$$/winpid"
  "$1"
  # Git Bash rewrites variables that look like paths for a native program; the child is to get them as
  # they are.
  export MSYS2_ENV_CONV_EXCL='*'
  exec powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$script_dir/step-job.ps1" \
    -Bash "$(cygpath -w "$BASH")" -Script "$2" -Runner "$runner_winpid"
}

run_watched() { # as start_child, in the child, elsewhere
  # Bash 3.2 has no BASHPID; there, a shell started from here reports its parent.
  local self=${BASHPID:-} found start=""
  # shellcheck disable=SC2016
  [ -n "$self" ] || self=$(exec sh -c 'echo "$PPID"')
  found=$(process_of "$self")
  if [ -z "$found" ]; then
    printf 'run-step: not started: processes cannot be listed\n' > "${4:-$3}"
    exit 1
  fi
  case "$found" in "$$ "*) start=${found#* } ;; esac # known before the watcher starts, in case this script ends first
  # Started through a subshell that exits at once, in a group of its own, so killing this script's
  # group doesn't take the watcher along. While this script lives, it is the child's parent.
  set -m
  ( (
    while :; do
      found=$(process_of "$self")
      case "$found" in
        '') ;; # couldn't look; try again
        "$$ "*) start=${found#* } ;;
        none) break ;;
        *) end_tree "$self" "$start"; break ;;
      esac
      sleep 1
    done
  ) & ) > /dev/null 2>&1 < /dev/null &
  wait "$!"
  set +m
  "$1"
  if [ -n "$4" ]; then exec "${@:5}" < "$2" > "$3" 2> "$4"; else exec "${@:5}" < "$2" > "$3" 2>&1; fi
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
automated_exit="" automated_reused=false automated_timed_out=false head_sha=""
start_sha=$(git rev-parse HEAD 2>/dev/null) || start_sha=""

# run_suite <command> <deadline in $SECONDS> [cache]: writes $automated_file, sets automated_exit,
# automated_reused, automated_timed_out and head_sha. cache=false never reads or keeps a result by commit.
run_suite() {
  local cmd=$1 deadline=$2 cache_it=${3:-true} cache body pid code suite_timed_out=false
  head_sha=$(git rev-parse HEAD 2>/dev/null) || head_sha=""
  cache="$suite_dir/${head_sha:-nohead}.txt"
  if [ "$cache_it" = true ] && [ -n "$head_sha" ] && [ -f "$cache" ] && cp "$cache" "$automated_file"; then
    automated_reused=true
  else
    body="$run_dir/$step.automated.tmp"
    # Watched like the step itself, not with `timeout`: macOS has none, and on Windows it can be
    # timeout.exe, which only sleeps.
    start_child true /dev/null "$body" "" bash -c "$cmd"
    pid=$child_pid
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$SECONDS" -ge "$deadline" ]; then
        suite_timed_out=true
        end_child
        break
      fi
      pause 1
    done
    wait "$pid" 2>/dev/null
    code=$?
    child_done
    $suite_timed_out && code=124
    { printf 'exit code: %s\n' "$code"; cat "$body"; } > "$automated_file"
    rm -f "$body"
    if [ "$cache_it" = true ] && [ -n "$head_sha" ] && [ "$code" != 124 ] && [ "$code" != 137 ]; then
      mkdir -p "$suite_dir" && cp "$automated_file" "$cache.$$.tmp" && mv -f "$cache.$$.tmp" "$cache"
      rm -f "$cache.$$.tmp"
    fi
  fi
  automated_timed_out=$suite_timed_out
  automated_exit=$(head -n 1 "$automated_file" | sed 's/^exit code: //')
}

if [ "$role" = setup ]; then
  run_suite "$suite" $((SECONDS + timeout_s)) false
  ok=false
  [ "$automated_exit" != 0 ] || ok=true
  summary=$(printf '{"ok":%s,"ticket":%s,"step":"%s","role":"setup","elapsed_s":%s,"automated_exit_code":%s,"automated_file":%s,"timed_out":%s}' \
    "$ok" "$ticket_json" "$step" $((SECONDS - started)) "$(jnum "$automated_exit")" \
    "$(jstr "$run_dir_rel/$step.automated.txt")" "$automated_timed_out")
  printf '%s\n' "$summary" > "$summary_file"
  printf '%s\n' "$summary"
  $ok && exit 0 || exit 1
fi

if [ "$role" = suite ]; then
  run_suite "$suite" $((SECONDS + suite_timeout_s))
  ok=false
  [ "$automated_exit" != 0 ] || ok=true
  summary=$(printf '{"ok":%s,"ticket":%s,"step":"%s","role":"suite","commit":%s,"elapsed_s":%s,"automated_exit_code":%s,"automated_reused":%s,"automated_file":%s}' \
    "$ok" "$ticket_json" "$step" "$(jstr "$head_sha")" $((SECONDS - started)) "$(jnum "$automated_exit")" "$automated_reused" \
    "$(jstr "$run_dir_rel/$step.automated.txt")")
  printf '%s\n' "$summary" > "$summary_file"
  printf '%s\n' "$summary"
  $ok && exit 0 || exit 1
fi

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
  if [ -n "$runs_arg" ] && [ "$role" != judge ]; then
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
  --permission-mode "$mode" --max-turns "$max_turns")
if [ "$role" = judge ]; then
  args+=(--tools "" --strict-mcp-config --disable-slash-commands --json-schema "$(cat "$schema")")
else
  args+=(--allowedTools "$(join_by , "${allowed[@]}")" --disallowedTools "$(join_by , "${denied[@]}")")
  [ -n "$runs_arg" ] && args+=(--add-dir "$run_dir")
fi
[ -n "$f_model" ] && args+=(--model "$f_model")
[ -n "$resume" ] && args+=(--resume "$resume")
[ -n "$budget" ] && args+=(--max-budget-usd "$budget")

# ---------------------------------------------------------------------------------------------
# Launch. A step started from inside Claude Code (the desktop app, an IDE, another session)
# inherits that session's CLAUDE*/ANTHROPIC* variables, which would override the engine's
# endpoint, key and account. Clear them for the child only, keeping CLAUDE_CONFIG_DIR (where the
# CLI's own sign-in lives) and anything the engine lists in FACTORY_KEEP_ENV.
# ---------------------------------------------------------------------------------------------
worker_env() {
  local keep=" CLAUDE_CONFIG_DIR $f_keep " name i
  while IFS= read -r name; do
    case "$keep" in *" $name "*) ;; *) unset "$name" ;; esac
  done < <( { compgen -e 2>/dev/null || env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'; } |
            grep -E '^(CLAUDE|ANTHROPIC)|^USE_(LOCAL|STAGING)_OAUTH$')
  for i in ${eng_keys[@]+"${!eng_keys[@]}"}; do export "${eng_keys[$i]}=${eng_vals[$i]}"; done
  [ -n "$token" ] && export "$f_key_target=$token"
  return 0
}

start_child worker_env "$prompt_file" "$log" "$err" "$claude_bin" "${args[@]}"
pid=$child_pid
timed_out=false
while kill -0 "$pid" 2>/dev/null; do
  if [ $((SECONDS - started)) -ge "$timeout_s" ]; then
    timed_out=true
    end_child
    # Not before: a worker still starting would empty the file as it opens it.
    printf 'run-step: timed out after %ss; stopped the step\n' "$timeout_s" >> "$err"
    break
  fi
  pause 2
done
wait "$pid" 2>/dev/null
exit_code=$?
child_done

# The suite after an implement or fix step: only when the step finished and HEAD has moved (since
# --suite-from, when given), so a failed step (which is rerun) or one that committed nothing spends no
# time on it.
if [ -n "$suite" ] && ! $timed_out && [ "$exit_code" = 0 ] &&
   [ "$(git rev-parse HEAD 2>/dev/null)" != "${suite_from:-$start_sha}" ] &&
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
  "$ok" "$status" "$ticket_json" "$step" "$role" "$engine" "$(jopt "$session_id")" "$(jnum "$cost")" \
  "$(jnum "$duration_ms")" "$elapsed" "$(jnum "$num_turns")" "$(jopt "$subtype")" "$(jnum "$api_status")" \
  "$exit_code" "$([ -n "$result_line" ] && jstr "$run_dir_rel/$step.result.json" || printf 'null')" \
  "$(jstr "$run_dir_rel/$step.jsonl")" "$(jnum "$automated_exit")" \
  "$([ -n "$automated_exit" ] && jstr "$run_dir_rel/$step.automated.txt" || printf 'null')" \
  "$([ -n "$suite" ] && [ -n "$start_sha" ] && [ -f "$suite_dir/$start_sha.txt" ] && jstr "$suite_dir_rel/$start_sha.txt" || printf 'null')")
printf '%s\n' "$summary" > "$summary_file"
printf '%s\n' "$summary"
$ok && exit 0 || exit 1
