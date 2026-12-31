#!/bin/zsh
# Stop Aparté and remove its LaunchAgent and binary. Keeps the config and log. Safe to rerun.
set -euo pipefail

source "${0:A:h}/common.sh"

check_ownership || exit 1
stop_job || exit 1
rm -f "$PLIST" "$BIN"
if is_aparte "$BIN.unsigned"; then rm "$BIN.unsigned"; fi
echo "removed Aparté from $HOME (config in ~/.config/aparte and ~/Library/Logs/aparte.log kept)"
