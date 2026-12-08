# HowCooked

**Your AI credit score.** A small card on your Mac desktop that shows how much of your weekly Claude, Codex and Gemini quota is left, and whether you'll run out before it resets.

<img src="docs/screenshot.png" width="600" alt="The HowCooked card in dark and light mode, showing weekly quota left for Claude, Codex and Gemini">

It sits on the desktop behind your windows, like a widget. There is no Dock icon and no menu bar icon. It's free and MIT-licensed, with no account, no server and no telemetry.

## What it shows

For each tool you have installed and signed in:

- **Weekly quota left**, as "69% left" and as a bar.
- **Pace.** The line under the bar says "On pace" (green) if you'll last until the reset at your current rate, or "Runs out Sun 8 AM" (orange, red within a day) if you won't. The bar takes the same colour. The tick on the bar marks where you would be if you used the quota evenly through the week.
- **When the week resets** and **the 5-hour window**, as "Resets Thu 7 AM · 5-hour: 81% left". The 5-hour figure turns orange below 25% and red below 10%.
- **Per-model limits**, such as "Opus: 55% left". If a plan's longest limit isn't weekly, the card labels it, for example "5h window".
- **Free resets and credits**, when your account has some: Codex's free full resets and credit balance, and whether Claude's extra usage is on. You can hide this line.

Choose **Bars** (the default) or **Rings** from the right-click menu. In Rings, the outer ring is the week and the inner ring is the 5-hour window. The card follows your Mac's light or dark appearance and uses Liquid Glass on macOS 26 and later (a frosted background on earlier versions, and a solid one with Reduce Transparency on).

It refreshes every 5 minutes (a refresh takes about 10 seconds), 15 seconds after the Mac wakes, and when a weekly window resets. Click the arrow to refresh now. If a refresh fails, the card keeps the last good numbers (unless the week has reset since), says so in orange, and tries once more 3 minutes later. Being signed out is not retried; the card tells you what to run instead.

## Which setups it works with

HowCooked finds the tools on its own: there is nothing to set up or sign in to. It looks in the usual install places (Homebrew, npm and nvm, Volta, mise, asdf, Bun, `~/.local/bin`), shows the tools it finds, and hides the rest.

| You use | What you see |
|---|---|
| Claude Code, Codex CLI or the Antigravity CLI (`agy`), signed in | Your quota. |
| The Claude desktop app's Code tab, without a separate Claude Code | Your Claude quota, when its copy of Claude Code is signed in. The app downloads Claude Code for that tab, and HowCooked uses it. |
| The ChatGPT desktop app's Codex, without a separate Codex CLI | Your Codex quota, when its copy of Codex is signed in. The app ships its own `codex`, and HowCooked uses it. |
| Only claude.ai or Claude chat | Nothing yet. Install Claude Code and sign in with the same account. Claude's plan limits are shared across claude.ai, the desktop app and Claude Code, so the card then covers all of them. |
| Antigravity the editor, without its CLI | Nothing yet. Install the Antigravity CLI and sign in. |
| ChatGPT chat limits, Gemini on the web, or Google's `gemini` CLI | Not supported. ChatGPT and Gemini on the web can't be read without your password or browser cookies, and the `gemini` CLI isn't supported yet. "Gemini" on the card is your Antigravity Gemini quota. |
| An API key instead of a subscription | Not shown. API keys are billed per use and have no weekly quota. |
| A tool you're signed out of | "Signed out", with the command to sign in again. |
| Several accounts | The account each CLI is signed in to. |

HowCooked will not ask for your passwords or read browser cookies to cover web-only use. That is a deliberate limit: it keeps HowCooked unable to touch your accounts. If you want web sessions covered, [CodexBar](https://github.com/steipete/CodexBar) can read them (see [Similar apps](#similar-apps)).

## How it gets the numbers

HowCooked asks each tool's own command-line program, the same way you would in a terminal. HowCooked itself never reads your passwords, tokens, Keychain or browser cookies; each CLI uses its own sign-in and makes its own network requests. Checking does not use up any quota.

| Tool | What HowCooked runs |
|---|---|
| Claude | `claude` with a single `get_usage` request: the data behind `/usage` |
| Codex | `codex app-server`, reading its [`account/rateLimits/read`](https://developers.openai.com/codex/app-server) answer |
| Gemini | `agy usage --json`, from the Antigravity CLI |

Some details worth knowing:

- **Claude runs isolated.** It starts with hooks, MCP servers and session saving turned off, so your own hooks and MCP servers do not run, and nothing appears in your Claude history. `tests/claude_isolation_canary.sh` checks this against the real CLI: a canary hook and MCP server must stay silent, no model turn may start, and no transcript may be saved.
- **Codex falls back to your logs.** If `codex app-server` fails, HowCooked reads the latest rate limits from the usage events in Codex's own session logs (`~/.codex/sessions`, or `$CODEX_HOME`) and labels the numbers as such. It reads nothing else from those files.
- **Two CLIs do a little extra on startup.** `agy` briefly starts the MCP servers in your Antigravity config and stops them when it exits. `codex app-server` may check its plugin marketplaces over the network.
- **The CLIs run in a cache folder.** All three run in `~/Library/Caches/HowCooked/cwd`, so none of your project files are in scope.
- **What is stored.** The last reading is cached in `~/Library/Caches/HowCooked/last.json`, readable only by you: percentages, reset times, plan names and short error messages, with emails, paths and links removed. Settings live in the app's preferences. Nothing leaves your Mac.

The Codex App Server protocol is documented but still marked unstable, and Claude's `get_usage` is not a documented public API. If a vendor changes them, the card shows an error for that tool, and the other tools keep working.

## Requirements

- A Mac with Apple Silicon, running macOS 14 or later.
- `/usr/bin/python3`. It comes with the Command Line Tools. If it is missing, run `xcode-select --install`.
- At least one of these, installed and signed in with a subscription:
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code), or the Claude desktop app's Code tab
  - [Codex CLI](https://github.com/openai/codex), or the ChatGPT desktop app's Codex
  - the Antigravity CLI (`agy`)

## Install

### One line

```bash
curl -fsSL https://raw.githubusercontent.com/ayyssh/howcooked/main/scripts/install.sh | bash
```

This does the following:

1. Downloads the latest release.
2. Checks it against the release's SHA-256, to catch a broken download.
3. Puts the app in `~/Applications`, replacing an older copy.
4. Opens it.

macOS doesn't quarantine files downloaded with `curl`, so there's no Gatekeeper prompt this way. [Read the script](scripts/install.sh) first if you like, or use one of the other methods.

### Manually

1. Download `HowCooked-<version>-arm64.zip` from [Releases](https://github.com/ayyssh/howcooked/releases).
2. Unzip it.
3. Move **HowCooked** to Applications.
4. The app is not notarized by Apple, so the first launch needs one extra step:
   - Right-click the app and choose **Open**, then confirm.
   - On macOS 15 and later, open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**.

### From source

```bash
git clone https://github.com/ayyssh/howcooked.git
cd howcooked
./scripts/build.sh --install
```

You need the Swift toolchain from Xcode or the Command Line Tools. There are no other dependencies.

## Using it

The card appears in the top right corner. Drag it anywhere; it stays on every Space. To bring it in front of your windows for 10 seconds, open **HowCooked** again from Spotlight or Finder.

Right-click the card for:

- **Each tool's details** at the top: plan, reset time, 5-hour window, free resets, credits, and where the numbers came from.
- **Refresh now.**
- **Show.** Choose which tools appear on the card.
- **Refresh every.** 5, 15, 30 or 60 minutes.
- **Style.** Bars or Rings.
- **Show free resets and credits.** On by default; the line appears only for accounts that have some.
- **Move card to top right.**
- **Open at login.**
- **Quit.**

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/ayyssh/howcooked/main/scripts/uninstall.sh | bash
```

Or do it by hand: quit the app, delete `HowCooked.app`, delete `~/Library/Caches/HowCooked`, and delete `~/Library/LaunchAgents/io.github.ayyssh.howcooked.plist` if you turned on **Open at login**.

## Similar apps

There are several good apps for this, each with different trade-offs. HowCooked is the small one: a desktop card for three tools, about 1,400 lines you can read in one sitting, and no access to your credentials.

| App | What it offers |
|---|---|
| [CodexBar](https://github.com/steipete/CodexBar) | Free and open source. Many providers in the menu bar and in widgets, from CLIs, local files, API keys or browser sessions, depending on the provider. |
| [LimitBar](https://github.com/dancik/limitbar) | Free and open source. The same three tools plus Grok in the menu bar, also through their CLIs only. |
| [ClaudeUsageBar](https://github.com/LouisMasson/ClaudeUsageBar) · [ClaudeBar](https://github.com/tddworks/ClaudeBar) | Open-source menu bar apps. ClaudeUsageBar focuses on Claude; ClaudeBar covers several coding tools. |
| [Fetchy](https://apps.apple.com/us/app/fetchy-ai-usage-menu-bar/id6786673900) | Menu bar app with a desktop widget and broad provider coverage. Free with in-app purchases. |
| [Burnstate](https://setapp.com/apps/burnstate) · [CUStats](https://custats.info/) | Paid. Burnstate adds live session tools; CUStats adds multiple accounts and history. |
| [ccusage](https://ccusage.com/) | A terminal tool for token use and estimated cost from local logs, rather than quota left. |

Pick another app if you want more providers, a menu bar icon, web sessions, multiple accounts, or history.

## Development

```
Sources/Core.swift        model, merge rules, pace, text (pure, unit-tested)
Sources/Card.swift        the card's views: bars, rings, provider marks, colours
Sources/HowCooked.swift   desktop panel, menu, refresh and timers
Sources/fetch.py          runs the CLIs in parallel and prints one JSON snapshot
tests/                    Swift unit tests, fetcher tests with fake CLIs, Claude isolation canary
scripts/                  build, package, install, uninstall, release notes
```

- `./tests/run_tests.sh` runs the unit tests and the fetcher edge cases, and checks that the app decodes the fetcher's output. The fetcher tests cover missing CLIs, signed-out states, hangs, garbage output and fallbacks, and need no accounts.
- `./tests/run_tests.sh --live` also runs the isolation canary against your real `claude`.
- `/usr/bin/python3 Sources/fetch.py` prints what the card would show.
- `HowCooked --snapshot out.png --demo` renders the card with sample data (add `--light` for light mode, `--rings` for the Rings style). Drop `--demo` to render it from your cached numbers. Snapshots have a solid background, since glass can only be drawn on screen.

## Credits

HowCooked's approach draws on these projects:

- [CodexBar](https://github.com/steipete/CodexBar), for its breadth of providers and its pace display.
- [LimitBar](https://github.com/dancik/limitbar), for the Claude hook-isolation canary.
- [model-quota](https://github.com/changjo/model-quota), for reading Codex through `app-server`.

The provider marks on the card are simple drawings to tell the tools apart. Claude, Codex and Gemini are trademarks of Anthropic, OpenAI and Google; HowCooked isn't affiliated with them.

## License

[MIT](LICENSE)
