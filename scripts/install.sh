#!/bin/zsh
# Build Aparté, install the binary and (re)load its LaunchAgent. Safe to rerun.
# --no-start installs the files without loading the LaunchAgent; macOS loads it at the next login.
set -euo pipefail

SCOPE=all
case "${1:-}" in
  "") ;;
  --no-start) SCOPE=files ;;
  *) echo "usage: scripts/install.sh [--no-start]" >&2; exit 64 ;;
esac

source "${0:A:h}/common.sh"
LOG="$HOME/Library/Logs/aparte.log"

if ! xcode-select -p >/dev/null 2>&1; then
  echo "error: Swift 6 is missing. Install Xcode, or run: xcode-select --install" >&2
  exit 1
fi

check_ownership $SCOPE || exit 1
cd "${0:A:h:h}"
swift build -c release
mkdir -p "${BIN:h}" "${PLIST:h}" "${LOG:h}"

# Prepare both files next to their destination, so that nothing changes until every check passed.
NEW_BIN="$(mktemp "$BIN.XXXXXX")"
NEW_PLIST="$(mktemp "$PLIST.XXXXXX")"
trap 'rm -f "$NEW_BIN" "$NEW_PLIST"' EXIT
cp .build/release/aparte "$NEW_BIN"
codesign --force --sign - --identifier "$LABEL" "$NEW_BIN"
codesign --verify --strict "$NEW_BIN"
cat > "$NEW_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$BIN</string><string>run</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardOutPath</key><string>$LOG</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
chmod 755 "$NEW_BIN"
chmod 644 "$NEW_PLIST"

check_ownership $SCOPE || exit 1 # the build takes a while: look again
[[ $SCOPE == files ]] || stop_job || exit 1

# Ad-hoc signing gives the same bytes for the same build. Automation grants are tied to that
# signature, so replace the program only when it changed.
if [[ -x "$BIN" ]] && cmp -s "$NEW_BIN" "$BIN"; then
  echo "$BIN is up to date"
else
  mv "$NEW_BIN" "$BIN"
  echo "installed $BIN"
fi
mv "$NEW_PLIST" "$PLIST"
if is_aparte "$BIN.unsigned"; then rm "$BIN.unsigned"; fi # left by versions before this one

if [[ ! -x /opt/homebrew/bin/media-control && ! -x /usr/local/bin/media-control ]]; then
  echo "optional: 'brew install media-control' lets Aparté pause apps other than Spotify, Music and Chrome tabs"
fi

if [[ $SCOPE == files ]]; then
  echo "not started; it starts at your next login, or now with scripts/install.sh"
elif launchctl bootstrap "$DOMAIN" "$PLIST"; then
  echo "loaded $LABEL; logs: $LOG"
else
  echo "error: installed $BIN and $PLIST, but launchd did not start Aparté. Run scripts/install.sh again." >&2
  exit 1
fi
