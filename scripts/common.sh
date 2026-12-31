# Sourced by install.sh and uninstall.sh: where Aparté lives, and who owns what is already there.
# Call the checks with "|| exit 1": when set -e stops inside a function, zsh skips the EXIT trap.
LABEL="com.loiic-v.aparte"
BIN="$HOME/.local/bin/aparte"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

# Every Aparté build embeds its Info.plist, which tells it apart from another program of that name.
# `launchctl plist` reads it from executables only.
is_aparte() {
  [[ "$(launchctl plist "$1" 2>/dev/null)" == *"\"CFBundleIdentifier\" = \"$LABEL\";"* ]]
}

# launchd keys jobs by label, not by file. Prints "none", "ours", "unknown" or the other copy's plist.
job_owner() {
  local out rc=0
  out="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null)" || rc=$?
  (( rc != 113 )) || { echo none; return; } # 113: no such job
  local plists=("${(@f)$(awk 'sub(/^[[:space:]]+path = /, "")' <<< "$out")}")
  if (( rc != 0 || ${#plists} != 1 )) || [[ "$plists[1]" != /* ]]; then echo unknown
  elif [[ "${plists[1]:A}" == "${PLIST:A}" ]]; then echo ours
  else echo "$plists[1]"; fi
}

# Succeeds when the program and the job are free or ours, and sets JOB to "none" or "ours".
# Otherwise says why and fails. With "files", checks the program only.
check_ownership() {
  if [[ -e "$BIN" || -L "$BIN" ]] && ! is_aparte "$BIN"; then
    echo "error: $BIN is another program. Move it away first." >&2
    return 1
  fi
  [[ "${1:-}" != files ]] || return 0
  JOB="$(job_owner)"
  case "$JOB" in
    none|ours) ;;
    unknown) echo "error: cannot tell which copy of $LABEL launchd runs. Log in to this Mac's desktop, then retry." >&2; return 1 ;;
    *) echo "error: $LABEL runs from $JOB. Uninstall that copy first." >&2; return 1 ;;
  esac
}

# Call after check_ownership. Unloads our job, and fails unless launchd has let the label go.
stop_job() {
  [[ $JOB != ours ]] || launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  # bootout is asynchronous.
  for _ in {1..50}; do
    JOB="$(job_owner)"
    [[ $JOB != none ]] || return 0
    sleep 0.1
  done
  echo "error: launchd still runs $LABEL, so nothing was changed." >&2
  echo "To see which copy it runs: launchctl print $DOMAIN/$LABEL" >&2
  return 1
}
