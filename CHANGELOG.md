# Changelog

## [1.0.1] - 2026-12-08

- Fixed: the refresh arrow kept spinning after a refresh finished, so the card looked like it was always loading.
- Refreshes every 5 minutes by default instead of 15. A refresh takes about 10 seconds and spends no quota.

## [1.0.0] - 2026-12-08

First public release.

- Desktop card showing weekly quota left for Claude, Codex and Gemini, with reset time, 5-hour window and per-model limits.
- Pace tick and run-out projection, measured from the time of each reading.
- Reads each vendor's own CLI, found automatically in the usual install places. No credentials are read and no quota is spent.
- Uses the copies of Claude Code and Codex that come with the Claude and ChatGPT desktop apps when the CLIs aren't installed separately.
- Claude runs with hooks, MCP servers and session saving off; a canary test proves it.
- Codex falls back to the usage events in its session logs; Gemini falls back to the text output of `agy usage`.
- Keeps the last good numbers when a refresh fails, tries once more after 3 minutes, and refreshes after wake and once at each weekly reset.
- Right-click menu: refresh, choose tools, refresh interval, move card, open at login.
- Hides tools that are not installed, and explains when none are.
- Dates and times follow your locale and time zone, including days when the clocks change.
- The cache is readable only by you, and error text is stripped of emails, paths and links.
