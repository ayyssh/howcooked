#!/bin/zsh
# Runs all HowCooked tests. Pass --live to also run the Claude isolation canary (uses the real claude CLI).
set -euo pipefail
cd "${0:A:h}/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "== fetch.py edge cases"
HOWCOOKED_CONTRACT_OUT="$T/contract.json" /usr/bin/python3 -I tests/test_fetch.py
echo "\n== Swift core (and decoding fetch.py's output)"
cp tests/CoreTests.swift "$T/main.swift"   # top-level test code must live in main.swift
swiftc -target arm64-apple-macos14 -o "$T/coretests" Sources/Core.swift "$T/main.swift"
HOWCOOKED_CONTRACT_IN="$T/contract.json" "$T/coretests"
if [[ "${1:-}" == "--live" ]]; then
  echo "\n== Claude isolation canary"
  ./tests/claude_isolation_canary.sh
fi
