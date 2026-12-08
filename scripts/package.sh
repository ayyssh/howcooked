#!/bin/zsh
# Build and zip the app for a GitHub release: dist/HowCooked-<version>-arm64.zip (+ .sha256).
set -euo pipefail
cd "${0:A:h}/.."
./scripts/build.sh
VERSION=$(<VERSION)
mkdir -p dist
ZIP="HowCooked-$VERSION-arm64.zip"
rm -f "dist/$ZIP"
ditto -c -k --norsrc --noextattr --keepParent "build/HowCooked.app" "dist/$ZIP"
(cd dist && shasum -a 256 "$ZIP" | tee "$ZIP.sha256")  # bare filename, so `shasum -c` works anywhere
