#!/bin/zsh
# Runs install.sh and uninstall.sh in temporary home folders with fake launchctl, swift and
# codesign commands, so it neither starts Aparté nor touches an installed copy.
# usage: scripts/test-install.sh [case ...]
set -euo pipefail

SCRIPTS="${0:A:h}"
LABEL="com.loiic-v.aparte"
OTHER="/Users/someone/Library/LaunchAgents/$LABEL.plist"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
REAL_PATH="$PATH"
(cd "$SCRIPTS/.." && swift build -c release) # the fake swift reuses this build

mkdir "$ROOT/bin"
# $FAKE_JOB holds the lines that launchctl prints for the loaded job. No file: no job.
# LATE_JOB=3 makes another copy's job appear at the third look.
cat > "$ROOT/bin/launchctl" <<'FAKE'
#!/bin/zsh
case "$1" in
  plist) exec /bin/launchctl "$@" ;; # read-only
  print)
    echo look >> "$FAKE_CALLS.looks"
    if [[ "$(grep -c look "$FAKE_CALLS.looks")" == "${LATE_JOB:-}" ]]; then printf '\tpath = %s\n' "$OTHER" > "$FAKE_JOB"; fi
    [[ -e "$FAKE_JOB" ]] || exit 113; echo "$2 = {"; cat "$FAKE_JOB"; echo "}" ;;
  bootout) [[ -z "${BOOTOUT_FAILS:-}" ]] || exit 5; echo bootout >> "$FAKE_CALLS"; rm -f "$FAKE_JOB" ;;
  bootstrap) [[ -z "${BOOTSTRAP_FAILS:-}" ]] || exit 5; echo bootstrap >> "$FAKE_CALLS"; printf '\tpath = %s\n' "$3" > "$FAKE_JOB" ;;
  *) echo "unexpected launchctl $*" >&2; exit 1 ;;
esac
FAKE
cat > "$ROOT/bin/swift" <<'FAKE'
#!/bin/zsh
eval "${DURING_BUILD:-}"
FAKE
printf '#!/bin/zsh\n' > "$ROOT/bin/sleep" # no waiting
cat > "$ROOT/bin/codesign" <<'FAKE'
#!/bin/zsh
[[ -z "${SIGNING_FAILS:-}" ]] || exit 1
exec /usr/bin/codesign "$@"
FAKE
chmod +x "$ROOT"/bin/*

fail() { echo "  $1" >&2; exit 1; }
install() { "$SCRIPTS/install.sh" "$@"; }
uninstall() { "$SCRIPTS/uninstall.sh"; }
files() { find "$HOME" \( -type f -o -type l \) -print0 | sort -z | xargs -0 shasum; }
# Runs a command that must fail and leave every file and the loaded job as they were.
refuses() {
  local files="$(files)" calls="$(cat "$FAKE_CALLS" 2>/dev/null)"
  if "$@"; then fail "$* succeeded"; fi
  [[ "$(files)" == "$files" ]] || fail "$* failed, but changed files"
  [[ "$(cat "$FAKE_CALLS" 2>/dev/null)" == "$calls" ]] || fail "$* failed, but changed the job"
}
installed() { [[ -x "$BIN" && "$("$BIN" version)" == <->.<->.<-> ]]; }
calls() { [[ "$(cat "$FAKE_CALLS" 2>/dev/null | xargs)" == "$1" ]] || fail "launchctl calls: $(xargs < "$FAKE_CALLS"), expected: $1"; }

test_install_reinstall_uninstall() {
  mkdir -p "$HOME/.config/aparte"
  echo '{}' > "$HOME/.config/aparte/config.json"
  install
  installed || fail "no working program"
  plutil -lint -s "$PLIST" || fail "invalid LaunchAgent plist"
  [[ "$(plutil -extract ProgramArguments.0 raw "$PLIST")" == "$BIN" ]] || fail "the LaunchAgent starts another program"
  codesign --verify --strict "$BIN" || fail "invalid signature"
  local signature="$(codesign -dv "$BIN" 2>&1)" inode="$(stat -f %i "$BIN")"
  [[ "$signature" == *"Identifier=$LABEL"$'\n'* ]] || fail "wrong signing identifier"
  install
  calls "bootstrap bootout bootstrap"
  [[ "$(stat -f %i "$BIN")" == "$inode" ]] || fail "an unchanged build replaced the program, which drops its permissions"
  uninstall
  uninstall
  [[ ! -e "$FAKE_JOB" && ! -e "$PLIST" && -z "$(ls -A "${BIN:h}")" ]] || fail "uninstall left something behind"
  [[ -e "$HOME/.config/aparte/config.json" ]] || fail "uninstall removed the config"
}

test_no_start_leaves_launchd_alone() {
  printf '\tpath = %s\n' "$OTHER" > "$FAKE_JOB"
  install --no-start
  installed || fail "no working program"
  [[ -e "$PLIST" && ! -e "$FAKE_CALLS" ]] || fail "expected the files and no launchctl change"
}

# Versions 0.1 and 0.2 kept an unsigned copy next to the program.
test_upgrades_an_older_install() {
  mkdir -p "${BIN:h}"
  cp "$SCRIPTS/../.build/release/aparte" "$BIN.unsigned"
  cp "$BIN.unsigned" "$BIN"
  codesign --force --sign - --identifier "$LABEL" "$BIN"
  local inode="$(stat -f %i "$BIN")"
  printf '\tpath = %s\n' "$PLIST" > "$FAKE_JOB"
  install
  [[ "$(stat -f %i "$BIN")" == "$inode" ]] || fail "the same build replaced the program, which drops its permissions"
  calls "bootout bootstrap"
  uninstall
  [[ -z "$(ls -A "${BIN:h}")" ]] || fail "uninstall left something behind"
}

test_keeps_an_unrelated_program() {
  mkdir -p "${BIN:h}"
  local kind
  for kind in text plist executable; do
    case $kind in
      text) echo "someone else's" > "$BIN" ;;
      plist) cp "$SCRIPTS/../Sources/aparte/Info.plist" "$BIN" ;;
      executable) cat /bin/ls "$SCRIPTS/../Sources/aparte/Info.plist" > "$BIN" ;;
    esac
    refuses install --no-start
    refuses install
    refuses uninstall
  done
}

test_keeps_a_program_that_appears_during_the_build() {
  ! DURING_BUILD='mkdir -p "${BIN:h}"; echo other > "$BIN"' install --no-start || fail "install accepted it"
  [[ "$(<"$BIN")" == other && ! -e "$PLIST" ]] || fail "install changed something"
}

test_retries_after_a_signing_failure() {
  SIGNING_FAILS=1 refuses install
  install
  installed || fail "the retry reported success without a working program"
}

test_keeps_another_copys_job() {
  local indent
  for indent in '    ' $'\t'; do
    print -r -- "${indent}path = $OTHER" > "$FAKE_JOB"
    refuses install
    refuses uninstall
  done
}

# Looks: before the build, after it, and once more right before the files change.
test_keeps_a_job_that_appears_late() {
  local look
  for look in 2 3; do
    rm -f "$FAKE_JOB" "$FAKE_CALLS.looks"
    LATE_JOB=$look refuses install
    [[ -e "$FAKE_JOB" ]] || fail "no job appeared at look $look"
  done
}

test_refuses_an_unclear_job() {
  local text
  for text in $'\tstate = running' $'\tpath = '"$PLIST"$'\n\tpath = '"$OTHER" $'\tpath = (submitted by someone)'; do
    print -r -- "$text" > "$FAKE_JOB"
    refuses install
    refuses uninstall
  done
}

test_changes_nothing_when_the_job_does_not_stop() {
  install
  codesign --force --sign - --identifier older "$BIN" # so that install has something to replace
  BOOTOUT_FAILS=1 refuses uninstall
  BOOTOUT_FAILS=1 refuses install
  uninstall
  [[ ! -e "$BIN" && ! -e "$PLIST" ]] || fail "uninstall left files behind"
}

test_says_when_launchd_does_not_start_it() {
  local out
  if out="$(BOOTSTRAP_FAILS=1 install 2>&1)"; then fail "install hid the failure"; fi
  [[ "$out" == *"installed $BIN and $PLIST, but launchd did not start Aparté"* ]] || fail "unclear message: $out"
  installed || fail "no working program"
}

# Read-only. Keeps the fake launchctl honest: a job every Mac has, and one that does not exist.
test_reads_the_real_launchctl() {
  PATH="$REAL_PATH"
  source "$SCRIPTS/common.sh"
  LABEL="com.apple.Finder" PLIST="/System/Library/LaunchAgents/com.apple.Finder.plist"
  [[ "$(job_owner)" == ours ]] || fail "Finder: $(job_owner)"
  PLIST="$HOME/other.plist"
  [[ "$(job_owner)" == /System/* ]] || fail "Finder with another plist: $(job_owner)"
  LABEL="com.loiic-v.aparte.missing"
  [[ "$(job_owner)" == none ]] || fail "missing job: $(job_owner)"
}

# Loads a harmless job for a moment, so it runs in CI only.
test_stops_a_real_job() {
  [[ -n "${CI:-}" ]] || { echo "skipped outside CI"; return 0; }
  PATH="$REAL_PATH"
  source "$SCRIPTS/common.sh"
  LABEL="com.loiic-v.aparte.test" PLIST="$HOME/test.plist"
  plutil -create xml1 "$PLIST"
  plutil -insert Label -string "$LABEL" "$PLIST"
  plutil -insert ProgramArguments -json '["/bin/sleep", "600"]' "$PLIST"
  plutil -insert RunAtLoad -bool true "$PLIST"
  launchctl bootstrap "$DOMAIN" "$PLIST"
  JOB="$(job_owner)"
  [[ $JOB == ours ]] || fail "expected our job, got: $JOB"
  stop_job
  [[ "$(job_owner)" == none ]] || fail "the job is still loaded"
}

failed=0
for name in ${@:-${(ok)functions[(I)test_*]}}; do
  dir="$ROOT/$name"
  mkdir -p "$dir/home"
  set +e # inside `if` or `||`, zsh would ignore set -e in the case
  (
    set -e
    export HOME="$dir/home" FAKE_JOB="$dir/job" FAKE_CALLS="$dir/calls" OTHER PATH="$ROOT/bin:$PATH"
    export BIN="$HOME/.local/bin/aparte" PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
    $name
  ) > "$dir/log" 2>&1
  rc=$?
  set -e
  if (( rc )); then
    echo "FAIL $name"
    sed 's/^/     /' "$dir/log"
    failed=1
  elif grep -q '^skipped' "$dir/log"; then echo "skip $name (outside CI)"
  else echo "ok   $name"; fi
done
exit $failed
