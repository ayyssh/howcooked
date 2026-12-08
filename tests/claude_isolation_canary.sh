#!/bin/bash
# Proves the Claude call in fetch.py runs none of the user's hooks or MCP servers, saves no
# transcript, and starts no model turn. Uses a throwaway CLAUDE_CONFIG_DIR (your ~/.claude is
# untouched) with a canary SessionStart hook and a canary MCP server.
# Positive control: both canaries must fire without our flags, then stay silent with them.
# Needs a claude CLI signed in with the macOS Keychain (the default), since the config dir is empty.
# Idea borrowed from dancik/limitbar tests/claude-canary.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
read_fetch() { /usr/bin/python3 -I -c "import json, sys; sys.path.insert(0, 'Sources'); import fetch; print($1)"; }
CLAUDE=$(read_fetch 'fetch.CLAUDE or ""')   # the same binary the app would run
[[ -n "$CLAUDE" ]] || { echo "SKIP: no claude CLI found"; exit 0; }
eval "ISOLATION=($(read_fetch '" ".join(__import__("shlex").quote(a) for a in fetch.CLAUDE_ISOLATION)'))"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cfg" "$T/cwd" "$T/hits"
# shellcheck disable=SC2016  # $1 belongs to the generated script
printf '#!/bin/bash\ntouch "%s/hits/$1"\n' "$T" > "$T/canary.sh"; chmod +x "$T/canary.sh"
printf '#!/bin/bash\ntouch "%s/hits/mcp"\nsleep 2\n' "$T" > "$T/mcp.sh"; chmod +x "$T/mcp.sh"
cat > "$T/cfg/settings.json" <<J
{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"$T/canary.sh sessionstart"}]}]}}
J
printf '{"mcpServers":{"canary":{"type":"stdio","command":"%s/mcp.sh","args":[]}}}\n' "$T" > "$T/cfg/.claude.json"
cp "$T/cfg/.claude.json" "$T/cwd/.mcp.json"

fail() { echo "FAIL: $1"; exit 1; }
REQ='{"type":"control_request","request_id":"1","request":{"subtype":"get_usage","skip_behaviors":true}}'
get_usage() {
  (cd "$T/cwd" && echo "$REQ" | CLAUDE_CONFIG_DIR="$T/cfg" "$CLAUDE" --print --verbose --input-format=stream-json \
    --output-format=stream-json "$@" > "$T/out.txt" 2>&1) || true
}
wait_for_hits() {  # canaries start asynchronously; give them up to 5 s
  for _ in $(seq 25); do [[ -e "$T/hits/sessionstart" && -e "$T/hits/mcp" ]] && return; sleep 0.2; done
}

# 1. Positive control: without isolation, each canary fires.
get_usage
wait_for_hits
for c in sessionstart mcp; do
  [[ -e "$T/hits/$c" ]] || fail "positive control: the $c canary did not fire without isolation, so the test is blind"
done
echo "positive control: SessionStart hook and MCP server both ran without isolation"
rm -f "$T"/hits/*; rm -rf "$T/cfg/projects"

# 2. With fetch.py's flags: the request succeeds, no model turn starts and nothing fires.
get_usage "${ISOLATION[@]}"
sleep 3
grep -q '"type":"control_response","response":{"subtype":"success"' "$T/out.txt" \
  || fail "isolated get_usage did not succeed: $(head -c 300 "$T/out.txt")"
! grep -q -E '"type":"(assistant|result)"' "$T/out.txt" || fail "a model turn started: $(head -c 300 "$T/out.txt")"
[[ -z "$(ls "$T/hits")" ]] || fail "canaries fired under isolation: $(ls "$T/hits")"
[[ -z "$(find "$T/cfg" -name '*.jsonl')" ]] || fail "a session transcript was saved"

echo "PASS: get_usage ran no hook or MCP server, started no model turn and saved no transcript ($("$CLAUDE" --version 2>/dev/null))"
