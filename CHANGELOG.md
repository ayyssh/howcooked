# Changelog

## [Unreleased]

- Fixed: with no internet connection, the card showed a wrong error for each tool, such as "Signed out" for Gemini or "API-key login?" for Claude. It now says "Offline", keeps the last reading on screen, and doesn't try to refresh.
- Refreshes a few seconds after the Mac reconnects, instead of waiting for the next timed refresh.
- A network error from a CLI, for example on a phone hotspot with no data or Wi-Fi that wants a login page first, now shows as "Offline" and gets a quick retry instead of "Signed out" or "API-key login?".

## [1.1.0] - 2026-12-09

- New card design: Liquid Glass on macOS 26 and later, larger "69% left" numbers, a status line with an icon ("On pace", "Runs out Sun 8 AM", "Out until reset"), and marks for each tool.
- Two styles, chosen from the right-click menu: Bars (default) and Rings.
- Follows your Mac's light or dark appearance, and stays readable on light wallpapers and with Reduce Transparency.
- Shows free resets and credits when your account has some: Codex's free full resets and credit balance, and whether Claude's extra usage is on. Hide the line from the right-click menu.
- Clearer wording: "5-hour: 81% left" instead of "5h: 81%".
- A card on the right of the screen now grows to the left, so it stays on screen.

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
