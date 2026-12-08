#!/bin/bash
# Removes HowCooked, its login item, settings and cache.
set -uo pipefail
pkill -x HowCooked 2>/dev/null && sleep 1
for app in "$HOME/Applications/HowCooked.app" "/Applications/HowCooked.app"; do
  [[ -e "$app" ]] && { rm -rf "$app" || echo "Couldn't remove $app (try: sudo rm -rf \"$app\")"; }
done
rm -f "$HOME/Library/LaunchAgents/io.github.ayyssh.howcooked.plist"
rm -rf "$HOME/Library/Caches/HowCooked"
defaults delete io.github.ayyssh.howcooked 2>/dev/null
echo "HowCooked removed."
