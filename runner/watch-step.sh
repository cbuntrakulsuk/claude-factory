#!/usr/bin/env bash
# watch-step.sh: watch a factory step live, as readable text instead of raw JSON.
#
# Usage:
#   watch-step.sh <log.jsonl>             follow the step in this terminal
#   watch-step.sh --window <log.jsonl>    open a new terminal window (or tab) that follows it
#   watch-step.sh <ticket> <step>         the same, for .factory/runs/<ticket>/<step>.jsonl
#
# Inside herdr (the herdr app, HC_TERMINAL_ID set; or standalone herdr, HERDR_ENV=1), it opens as a pane
# in the run's herdr grid (see herdr-pane.js). Otherwise
# the window opens in Windows Terminal (all steps as tabs of one "factory" window) or mintty on
# Windows, Terminal.app on macOS, and the first terminal emulator found on Linux. It stays open after
# the step ends so you can read it. Needs node; without it, falls back to tail -f of the raw log.
# Opening a window never fails the caller: if no terminal can be opened, it prints the command to run.

set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
watcher="$script_dir/watch-step.js"

window=false
if [ "${1-}" = --window ]; then window=true; shift; fi
case "$#" in
  1) log=$1 ;;
  2) root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "watch-step: not inside a git repository" >&2; exit 2; }
     log="$root/.factory/runs/$1/$2.jsonl" ;;
  *) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
case "$log" in /*|[A-Za-z]:*) ;; *) log="$PWD/$log" ;; esac

if ! $window; then
  if command -v node >/dev/null 2>&1; then exec node "$watcher" "$log"; fi
  echo "watch-step: node not found; showing the raw event stream" >&2
  exec tail -n +1 -F "$log"
fi

# ---------------------------------------------------------------------------------------------
# A new window. Title: "#<ticket> <step>".
# ---------------------------------------------------------------------------------------------
ticket=$(basename "$(dirname "$log")")
step=$(basename "$log" .jsonl)
title="#$ticket $step"
detach() { ( "$@" >/dev/null 2>&1 & ) ; }

# Inside herdr (or with FACTORY_HERDR_ARGS or FACTORY_HERDR_APP_ARGS set, as the tests do): a pane in
# the run's herdr grid. If that fails, fall through to an ordinary window.
if { [ "${HERDR_ENV:-}" = 1 ] || [ -n "${HC_TERMINAL_ID:-}" ] || [ -n "${FACTORY_HERDR_ARGS:-}" ] ||
     [ -n "${FACTORY_HERDR_APP_ARGS:-}" ]; } && command -v node >/dev/null 2>&1 &&
   node "$script_dir/herdr-pane.js" "$log" >/dev/null; then
  exit 0
fi

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    w_watcher=$(cygpath -w "$watcher") w_log=$(cygpath -w "$log")
    if command -v wt.exe >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
      # cmd /k keeps the tab open after the watcher stops. MSYS2_ARG_CONV_EXCL stops Git Bash rewriting
      # /k into a path (K:/), which made cmd ignore the command and open an empty prompt.
      detach env MSYS2_ARG_CONV_EXCL="*" wt.exe -w factory new-tab --title "$title" --suppressApplicationTitle \
        cmd.exe /k node "$w_watcher" "$w_log"
      exit 0
    elif command -v mintty >/dev/null 2>&1; then
      detach mintty -h always -t "$title" -e /usr/bin/bash "$script_dir/watch-step.sh" "$log"
      exit 0
    fi ;;
  Darwin)
    q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
    cmd="bash $(q "$script_dir/watch-step.sh") $(q "$log")"
    cmd=${cmd//\\/\\\\}; cmd=${cmd//\"/\\\"}
    detach osascript -e "tell application \"Terminal\" to do script \"$cmd\""
    exit 0 ;;
  *)
    if [ -n "${DISPLAY-}${WAYLAND_DISPLAY-}" ]; then
      hold="bash \"\$0\" \"\$1\"; echo; read -rp 'Step finished. Press Enter to close.'"
      for term in x-terminal-emulator gnome-terminal konsole xfce4-terminal xterm; do
        command -v "$term" >/dev/null 2>&1 || continue
        if [ "$term" = gnome-terminal ]; then
          detach gnome-terminal --title="$title" -- bash -c "$hold" "$script_dir/watch-step.sh" "$log"
        else
          detach "$term" -T "$title" -e bash -c "$hold" "$script_dir/watch-step.sh" "$log"
        fi
        exit 0
      done
    fi ;;
esac

printf 'watch-step: could not open a terminal window; watch with:\n  bash "%s" "%s"\n' \
  "$script_dir/watch-step.sh" "$log" >&2
exit 0
