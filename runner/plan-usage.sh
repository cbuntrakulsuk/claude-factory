#!/usr/bin/env bash
# plan-usage.sh: track how much of your Claude plan's usage limits a factory run uses.
#
# Usage (from anywhere inside the project's git repository):
#   plan-usage.sh snapshot              ask Claude for the current usage now (one tiny Haiku call on your
#                                       plan sign-in, about two seconds), record it, print it as JSON
#   plan-usage.sh record <step.jsonl> [<runs dir>]
#                                       record the usage samples a step's log carries (run-step.sh does
#                                       this after every step); prints nothing. <runs dir>: the folder
#                                       usage.log is in, when it isn't this repository's .factory/runs
#   plan-usage.sh report --since <t>    usage used since epoch second <t>, per window, as JSON
#
# Claude reports utilization of two windows: the 5-hour one and the weekly (7-day) one, each with
# the time it resets. Samples go to .factory/runs/usage.log, one per line:
#   <epoch> <source> <5h utilization> <5h resets at> <7d utilization> <7d resets at>
# with "-" for a value not reported. Only steps on your Claude plan carry samples; engines with a
# base URL (DeepSeek, OpenCode, ...) don't touch the plan and report nothing.
#
# The report groups samples by reset time. Within one window utilization only grows, so the usage
# in the first window is its highest sample minus its lowest, and every later window (one that
# started during the run) counts from zero up to its highest sample. Utilization covers the whole
# account, so anything else you do on the plan meanwhile (other sessions, the orchestrator itself)
# is included.
#
# Exit codes: 0 ok, 1 no usage available (snapshot: not signed in to a plan, or the call failed),
# 2 bad usage. FACTORY_CLAUDE_BIN overrides the claude command (used by the tests).

set -uo pipefail

die() { printf 'plan-usage: %s\n' "$*" >&2; exit 2; }
claude_bin="${FACTORY_CLAUDE_BIN:-claude}"

root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
runs="$root/.factory/runs"
usage_log="$runs/usage.log"

# One sample line from one rate_limit_event line (stdin: event lines; stdout: sample lines).
to_samples() {
  local source=$1 now line w5 w7 u5 r5 u7 r7
  now=$(date +%s)
  while IFS= read -r line; do
    w5=$(printf '%s' "$line" | grep -oE '"five_hour":\{[^}]*\}')
    w7=$(printf '%s' "$line" | grep -oE '"seven_day":\{[^}]*\}')
    u5=$(printf '%s' "$w5" | grep -oE '"utilization":[0-9.eE+-]+' | head -n 1 | cut -d: -f2)
    r5=$(printf '%s' "$w5" | grep -oE '"resetsAt":[0-9]+' | head -n 1 | cut -d: -f2)
    u7=$(printf '%s' "$w7" | grep -oE '"utilization":[0-9.eE+-]+' | head -n 1 | cut -d: -f2)
    r7=$(printf '%s' "$w7" | grep -oE '"resetsAt":[0-9]+' | head -n 1 | cut -d: -f2)
    [ -n "$u5$u7" ] || continue
    printf '%s %s %s %s %s %s\n' "$now" "$source" "${u5:--}" "${r5:--}" "${u7:--}" "${r7:--}"
  done
}

record_log() {
  local log=$1 source
  [ -f "$log" ] || return 0
  source="$(basename "$(dirname "$log")")/$(basename "$log" .jsonl)"
  mkdir -p "$runs" || return 0
  grep -h '"rate_limit_event"' "$log" 2>/dev/null | to_samples "$source" >> "$usage_log"
}

clock_of() { date -d "@$1" '+%a %H:%M' 2>/dev/null || date -r "$1" '+%a %H:%M' 2>/dev/null || printf '%s' "$1"; }

case "${1-}" in
  snapshot)
    mkdir -p "$runs" || die "cannot create $runs"
    [ -f "$runs/.gitignore" ] || printf '*\n' > "$runs/.gitignore"
    probe="$runs/usage-probe.jsonl"
    # Your own plan sign-in: drop the variables a parent Claude Code session passes down, as the
    # runner does, keeping CLAUDE_CONFIG_DIR (where the CLI's sign-in lives).
    (
      while IFS= read -r name; do
        [ "$name" = CLAUDE_CONFIG_DIR ] || unset "$name"
      done < <( { compgen -e 2>/dev/null || env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'; } |
                grep -E '^(CLAUDE|ANTHROPIC)|^USE_(LOCAL|STAGING)_OAUTH$')
      export FACTORY_WORKER=1 # session.js: this isn't the user's session, so it must not take their notices
      exec "$claude_bin" -p "Reply with just: ok" --output-format stream-json --verbose \
        --max-turns 1 --model haiku --tools "" < /dev/null > "$probe" 2>/dev/null
    )
    sample=$(grep -h '"rate_limit_event"' "$probe" 2>/dev/null | tail -n 1 | to_samples snapshot)
    if [ -z "$sample" ]; then
      printf '{"ok":false,"problem":"no usage reported: not signed in to a Claude plan, or the call failed"}\n'
      exit 1
    fi
    printf '%s\n' "$sample" >> "$usage_log"
    read -r at _ u5 r5 u7 r7 <<< "$sample"
    pct() { case "$1" in -) printf 'null' ;; *) awk -v u="$1" 'BEGIN { printf "%d", u * 100 + 0.5 }' ;; esac; }
    num() { case "$1" in -) printf 'null' ;; *) printf '%s' "$1" ;; esac; }
    printf '{"ok":true,"at":%s,"five_hour_pct":%s,"five_hour_resets_at":%s,"seven_day_pct":%s,"seven_day_resets_at":%s}\n' \
      "$at" "$(pct "$u5")" "$(num "$r5")" "$(pct "$u7")" "$(num "$r7")"
    ;;

  record)
    [ -n "${2-}" ] || die "record needs a step log"
    if [ -n "${3-}" ]; then runs=$3; usage_log="$runs/usage.log"; fi
    record_log "$2"
    ;;

  report)
    [ "${2-}" = --since ] && [[ "${3-}" =~ ^[0-9]+$ ]] || die "report needs --since <epoch seconds>"
    since=$3
    [ -f "$usage_log" ] || { printf '{"ok":false,"problem":"no usage samples recorded"}\n'; exit 1; }
    # Per window: start, end, used (percentage points), resets during the run, last reset time.
    window() {
      awk -v since="$since" -v uc="$1" -v rc="$2" '
        $1 >= since && $uc != "-" && $rc != "-" {
          u = $uc * 100; r = $rc
          if (!(r in hi)) { hi[r] = u; lo[r] = u; n++ ; order[n] = r }
          if (u > hi[r]) hi[r] = u
          if (u < lo[r]) lo[r] = u
        }
        END {
          if (!n) { print "none"; exit }
          # sort the window reset times, oldest first
          for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (order[j] < order[i]) { t = order[i]; order[i] = order[j]; order[j] = t }
          used = hi[order[1]] - lo[order[1]]
          for (i = 2; i <= n; i++) used += hi[order[i]]
          printf "%d %d %d %d %s\n", lo[order[1]] + 0.5, hi[order[n]] + 0.5, used + 0.5, n - 1, order[n]
        }' "$usage_log"
    }
    w5=$(window 3 4) w7=$(window 5 6)
    samples=$(awk -v since="$since" '$1 >= since' "$usage_log" | wc -l | tr -d ' ')
    json() {
      case "$1" in none) printf 'null' ;; *)
        read -r s e u k r <<< "$1"
        printf '{"start_pct":%s,"end_pct":%s,"used_pct":%s,"resets":%s,"resets_at":%s}' "$s" "$e" "$u" "$k" "$r" ;;
      esac
    }
    text() {
      case "$2" in none) printf '%s: no data' "$1" ;; *)
        read -r s e u k r <<< "$2"
        printf '%s: %s%% -> %s%%, used %s points' "$1" "$s" "$e" "$u"
        [ "$k" -gt 0 ] && printf ' (the window reset %s during the run)' "$([ "$k" = 1 ] && echo once || echo "$k times")"
        printf ', next reset %s' "$(clock_of "$r")" ;;
      esac
    }
    ok=true; [ "$w5$w7" = nonenone ] && ok=false
    printf '{"ok":%s,"since":%s,"samples":%s,"five_hour":%s,"seven_day":%s,"text":"%s; %s"}\n' \
      "$ok" "$since" "$samples" "$(json "$w5")" "$(json "$w7")" "$(text "5-hour" "$w5")" "$(text "Weekly" "$w7")"
    $ok || exit 1
    ;;

  -h|--help|'') sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; [ -n "${1-}" ] && exit 0 || exit 2 ;;
  *) die "unknown command: $1 (see --help)" ;;
esac
