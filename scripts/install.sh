#!/bin/bash
# Installs the latest HowCooked release into ~/Applications and opens it.
#   curl -fsSL https://raw.githubusercontent.com/ayyssh/howcooked/main/scripts/install.sh | bash
set -euo pipefail

REPO="ayyssh/howcooked"
DEST="$HOME/Applications"
APP="$DEST/HowCooked.app"

fail() { echo "$1" >&2; exit 1; }

quit_running() {
  pkill -x HowCooked 2>/dev/null || return 0
  for _ in $(seq 50); do pgrep -x HowCooked >/dev/null || return 0; sleep 0.2; done
  pkill -9 -x HowCooked 2>/dev/null || true
}

main() {
  [[ "$(uname -s)" == "Darwin" ]] || fail "HowCooked runs on macOS only."
  # hw.optional.arm64 is 1 on Apple Silicon even in a Rosetta shell, where uname -m says x86_64.
  [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == "1" ]] || fail "HowCooked needs an Apple Silicon Mac."
  (( $(sw_vers -productVersion | cut -d. -f1) >= 14 )) || fail "HowCooked needs macOS 14 or later."
  if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
    echo "Note: HowCooked needs Apple's Command Line Tools for python3. Run: xcode-select --install"
  fi

  # The latest-release URL redirects to .../releases/tag/vX.Y.Z
  local tag
  tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")
  tag=${tag##*/}
  [[ "$tag" == v* ]] || fail "Couldn't find the latest release."
  local zip="HowCooked-${tag#v}-arm64.zip"
  local url="https://github.com/$REPO/releases/download/$tag/$zip"

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  echo "Downloading $zip"
  curl -fsSL -o "$tmp/$zip" "$url"
  curl -fsSL -o "$tmp/$zip.sha256" "$url.sha256"
  (cd "$tmp" && shasum -a 256 -c "$zip.sha256" >/dev/null) || fail "Checksum mismatch, aborting."

  mkdir "$tmp/new"
  ditto -x -k "$tmp/$zip" "$tmp/new"
  if [[ ! -x "$tmp/new/HowCooked.app/Contents/MacOS/HowCooked" ]] || ! codesign -v "$tmp/new/HowCooked.app" 2>/dev/null; then
    fail "The download doesn't contain a valid HowCooked.app, aborting."
  fi

  quit_running
  mkdir -p "$DEST"
  # Keep the old copy until the new one is in place.
  [[ -e "$APP" ]] && mv "$APP" "$tmp/old.app"
  if ! mv "$tmp/new/HowCooked.app" "$APP"; then
    [[ -e "$tmp/old.app" ]] && mv "$tmp/old.app" "$APP"
    fail "Couldn't install into $DEST; the previous version is unchanged."
  fi
  open "$APP"
  echo "Installed to $APP. Right-click the card for options."
}

# Everything runs from main, so a download cut off midway runs nothing.
main "$@"
