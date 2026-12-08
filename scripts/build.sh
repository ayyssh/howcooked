#!/bin/zsh
# Build "HowCooked.app" into build/. Pass --install to copy it to ~/Applications and launch it.
set -euo pipefail
cd "${0:A:h}/.."
VERSION=$(<VERSION)
APP="build/HowCooked.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -target arm64-apple-macos14 \
  -o "$APP/Contents/MacOS/HowCooked" Sources/Core.swift Sources/Card.swift Sources/HowCooked.swift
cp Sources/fetch.py LICENSE "$APP/Contents/Resources/"
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP ($VERSION)"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x HowCooked 2>/dev/null || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/"HowCooked.app"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"HowCooked.app"
  echo "Installed to ~/Applications and launched"
fi
