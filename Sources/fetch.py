#!/usr/bin/env python3
"""Read remaining quota for Claude, Codex and Gemini (Antigravity).

Prints one JSON object on stdout. Every source is the vendor's own CLI asking its own
server for plan limits; none of them starts a model turn, so a refresh spends no quota.
This script reads no credentials, keychain items or cookies; each CLI uses its own sign-in.

  Claude  `claude --print` + a stream-json `get_usage` control request, run with hooks,
          MCP servers and session saving off.
  Codex   `codex app-server` JSON-RPC `account/rateLimits/read`
          (fallback: the quota fields of the last token_count event in Codex's session logs).
  Gemini  `agy usage --json` (fallback: `agy usage` text).

Per-provider output fields:
  weeklyLeft (int %), weeklyUsed (float %, precise), resetsAt (epoch seconds),
  windowDays, fiveHourLeft, extras [{label, left}], notes [str], source, measuredAt,
  freeResets (int, Codex full-reset credits on hand), credits (str, paid or extra usage),
  error (str), errorKind (not_installed | signed_out | offline | timeout | failed).
"""
import concurrent.futures
import datetime as dt
import glob
import json
import math
import os
import queue
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

HOME = os.path.expanduser("~")
LOCAL_BIN = os.path.join(HOME, ".local", "bin")
WORK_DIR = os.path.join(HOME, "Library", "Caches", "HowCooked", "cwd")
SIGNED_OUT = ("not logged in", "not signed in", "please log in", "please sign in", "login required",
              "unauthenticated", "unauthorized", "no credentials", "not authenticated",
              "authentication required", "token has expired", "session expired", "run claude login",
              "codex login")
# Connection failures as the CLIs word them (Node, Go and Rust). Checked before SIGNED_OUT: offline,
# a token refresh fails too, and a CLI may then also ask you to sign in.
OFFLINE = ("enotfound", "eai_again", "econnrefused", "econnreset", "etimedout", "enetunreach", "ehostunreach",
           "getaddrinfo", "no such host", "dial tcp", "network is unreachable", "host is unreachable",
           "connection refused", "connection reset", "could not resolve host", "failed to lookup address",
           "dns error", "not connected to the internet", "internet connection appears to be offline")
# Claude Code answers get_usage without plan limits both on an API-key login and, it seems, when it
# can't reach its servers; its answer doesn't say which.
NO_PLAN_LIMITS = "no plan limits in Claude's answer (offline, or not a subscription login?)"


class ProviderError(Exception):
    def __init__(self, kind, message):
        super().__init__(message)
        self.kind = kind


# ---------------------------------------------------------------- finding the CLIs

def node_version(bin_dir):
    """Sort key for ~/.nvm/versions/node/v22.1.0/bin: (22, 1, 0)."""
    name = os.path.basename(os.path.dirname(bin_dir)).lstrip("v")
    return tuple(int(x) if x.isdigit() else 0 for x in name.split("."))


def search_dirs():
    """Where installers put CLIs. GUI apps don't get the shell's PATH, so look in the usual places."""
    nvm = sorted(glob.glob(os.path.join(HOME, ".nvm/versions/node/*/bin")), key=node_version, reverse=True)
    user = [os.path.join(HOME, d) for d in (".volta/bin", ".bun/bin", ".npm-global/bin",
                                            ".local/share/mise/shims", ".asdf/shims")]
    return [LOCAL_BIN, *nvm, *user, "/opt/homebrew/bin", "/usr/local/bin",
            *os.environ.get("PATH", "").split(":")]


def which(name):
    for d in search_dirs():
        p = os.path.join(d, name)
        if d.startswith("/") and os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


# The desktop apps carry their own copies of the CLIs, so people who only use the apps are covered too:
# the Claude app downloads Claude Code for its Code tab, and the ChatGPT app ships codex.
def app_copies(pattern):
    """Executable copies matching pattern, newest version first."""
    found = [p for p in glob.glob(pattern) if os.access(p, os.X_OK)]
    return sorted(found, key=lambda p: tuple(int(x) if x.isdigit() else 0
                                             for x in re.split(r"[./]", p.split("/claude-code/")[-1])), reverse=True)


CLAUDE_IN_APP = app_copies(os.path.join(HOME, "Library/Application Support/Claude/claude-code/*/*/claude.app/Contents/MacOS/claude"))
CODEX_IN_APPS = [os.path.join(d, "ChatGPT.app/Contents/Resources/codex-cli/bin")
                 for d in ("/Applications", os.path.join(HOME, "Applications"))]

CLAUDE = which("claude") or next(iter(CLAUDE_IN_APP), None)
CODEX = which("codex") or next((os.path.join(d, "codex") for d in CODEX_IN_APPS
                                if os.access(os.path.join(d, "codex"), os.X_OK)), None)
AGY = which("agy")

# Only what the CLIs need: no shell profile, no unrelated secrets from the app's environment.
ENV_KEEP = ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "SHELL", "CODEX_HOME", "CLAUDE_CONFIG_DIR",
            "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "no_proxy",
            "all_proxy", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE")
ENV = {k: v for k, v in os.environ.items() if k in ENV_KEEP}
# English output keeps the signed-out and text-fallback matching reliable.
ENV.update(LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8", NO_COLOR="1", TERM="dumb")
BASE_PATH = [LOCAL_BIN, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]


def env_for(cli):
    """npm-installed CLIs are node scripts: put their own bin dir first so `node` is the one they
    were installed with, even when several node versions are installed. The other usual places
    follow, so a CLI from one installer (say ~/.bun/bin) still finds node from another (say nvm)."""
    path = ":".join(dict.fromkeys([os.path.dirname(cli), *search_dirs(), *BASE_PATH]))
    return dict(ENV, PATH=path)


# ---------------------------------------------------------------- running them

CHILDREN = set()          # live CLI processes, killed if the app stops this script
CHILDREN_LOCK = threading.Lock()


def spawn(cmd, **kw):
    """Start a CLI in its own process group so a timeout kills every child it spawned."""
    p = subprocess.Popen(cmd, cwd=WORK_DIR, env=env_for(cmd[0]), text=True, start_new_session=True, **kw)
    with CHILDREN_LOCK:
        CHILDREN.add(p)
    return p


def kill_group(p):
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    p.wait()
    with CHILDREN_LOCK:
        CHILDREN.discard(p)


def run(cmd, timeout, stdin_text=None):
    p = spawn(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        out, err = p.communicate(stdin_text, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise ProviderError("timeout", f"{os.path.basename(cmd[0])} did not answer within {timeout}s")
    finally:
        kill_group(p)  # also reaps helpers the CLI left running in its group
    return p.returncode, out, err


def on_terminate(signum, frame):
    with CHILDREN_LOCK:
        live = list(CHILDREN)
    for p in live:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    os._exit(1)


# ---------------------------------------------------------------- helpers

def classify(text, default="failed"):
    t = re.sub(r"https?://\S+", " ", text or "").lower()
    if any(h in t for h in OFFLINE):
        return "offline"
    return "signed_out" if any(h in t for h in SIGNED_OUT) else default


def last_line(text):
    lines = [l.strip() for l in (text or "").splitlines() if l.strip()]
    return lines[-1][:160] if lines else "no output"


def scrub(text):
    """Error text comes from the CLIs; keep account details and paths out of the cache and card."""
    text = text.replace(HOME, "~")
    text = re.sub(r"[\w.+-]+@[\w-]+(\.[\w-]+)+", "<email>", text)
    text = re.sub(r"https?://\S+", "<url>", text)
    text = re.sub(r"/Users/[^/\s]+", "~", text)
    return re.sub(r"\b[A-Za-z0-9_\-]{32,}\b", "<id>", text)


def pick(d, *keys):
    """First of these keys with a non-null value (precise fields can be present but null)."""
    return next((d[k] for k in keys if d.get(k) is not None), None)


def number(x, what):
    """A finite number, or a clear error instead of a made-up reading."""
    try:
        v = float(x)
    except (TypeError, ValueError):
        raise ProviderError("failed", f"no {what} in the answer (CLI version not supported?)")
    if not math.isfinite(v):
        raise ProviderError("failed", f"invalid {what} in the answer")
    return v


def pct(x, what="usage"):
    return max(0.0, min(100.0, number(x, what)))


def left_of(used):
    """Whole % left, rounded down as the vendors' own cards do (never overstate what remains)."""
    return math.floor(100 - used + 1e-9)


def epoch(x):
    """A plausible reset time in epoch seconds, else None."""
    try:
        v = float(x)
    except (TypeError, ValueError):
        return None
    if v > 1e11:  # milliseconds
        v /= 1000
    return v if math.isfinite(v) and 1.5e9 < v < time.time() + 400 * 86400 else None


def iso_to_epoch(s):
    if not isinstance(s, str) or not s:
        return None
    s = re.sub(r"[Zz]$", "+00:00", s.strip())
    # Python 3.9 accepts exactly 3 or 6 fractional digits; RFC 3339 allows any number.
    s = re.sub(r"\.(\d+)", lambda m: "." + m.group(1)[:6].ljust(6, "0"), s)
    try:
        return epoch(dt.datetime.fromisoformat(s).timestamp())  # epoch() rejects 1970 placeholders
    except ValueError:
        return None


# ---------------------------------------------------------------- Claude

CLAUDE_ISOLATION = ["--safe-mode", "--strict-mcp-config", "--no-session-persistence",
                    "--settings", '{"disableAllHooks":true}']


def claude():
    if not CLAUDE:
        raise ProviderError("not_installed", "claude CLI not found")
    req = json.dumps({"type": "control_request", "request_id": "1",
                      "request": {"subtype": "get_usage", "skip_behaviors": True}}) + "\n"
    try:
        return claude_usage(req)
    except ProviderError as e:
        if e.kind == "signed_out" and CLAUDE in CLAUDE_IN_APP:
            # Only the Claude app's copy, signed out: this person doesn't use a Claude subscription here.
            raise ProviderError("not_installed", "Claude Code isn't set up (Claude app found, not signed in)")
        raise


def claude_usage(req):
    _, out, err = run([CLAUDE, "--print", "--verbose", "--input-format=stream-json",
                       "--output-format=stream-json", *CLAUDE_ISOLATION], 45, req)
    resp = None
    for line in out.splitlines():
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if not isinstance(msg, dict) or msg.get("type") != "control_response":
            continue
        r = msg.get("response") or {}
        if r.get("request_id") not in (None, "1"):
            continue
        if r.get("subtype") != "success":
            raise ProviderError(classify(r.get("error", "")), r.get("error") or "usage request failed")
        resp = r.get("response") or {}
    if resp is None:
        # No answer to get_usage: signed out, or a CLI version that doesn't support it. There is
        # deliberately no fallback that sends text to claude, so a refresh can never start a turn.
        kind = classify(out + err)
        raise ProviderError(kind, last_line(err or out) if kind in ("signed_out", "offline")
                            else "claude didn't answer the usage request (update Claude Code?)")
    rl = resp.get("rate_limits") or {}
    if not resp.get("rate_limits_available", True) or not rl.get("seven_day"):
        raise ProviderError("failed", NO_PLAN_LIMITS)
    week = rl["seven_day"]
    used = pct(pick(week, "utilization_precise", "utilization"))
    result = {"weeklyUsed": used, "resetsAt": iso_to_epoch(week.get("resets_at")), "windowDays": 7,
              "source": "claude get_usage", "extras": [], "notes": []}
    five = rl.get("five_hour")
    if five:
        result["fiveHourLeft"] = left_of(pct(pick(five, "utilization_precise", "utilization")))
    for lim in resp.get("limits") or []:
        if lim.get("kind") == "weekly_scoped":
            scope = lim.get("scope") or {}
            name = ((scope.get("model") or {}).get("display_name")
                    or (scope.get("surface") or {}).get("display_name") or "Scoped")
            result["extras"].append({"label": f"{name} weekly",
                                     "left": left_of(pct(pick(lim, "percent_precise", "percent")))})
    plan = resp.get("subscription_type")
    if plan:
        result["notes"].append(f"Plan: {str(plan).title()}")
    extra = rl.get("extra_usage") or {}
    if extra.get("is_enabled"):
        # Units of the spend fields aren't documented, so show only whether it's on.
        result["credits"] = ("Extra usage limit reached" if extra.get("spend_limit_reached")
                             else "Extra usage on")
    return result


# ---------------------------------------------------------------- Codex

def codex():
    if not CODEX:
        raise ProviderError("not_installed", "codex CLI not found")
    try:
        return codex_app_server()
    except ProviderError as e:
        if e.kind == "signed_out" and os.path.dirname(CODEX) in CODEX_IN_APPS:
            # Only the ChatGPT app's copy, never signed in: this person doesn't use Codex.
            raise ProviderError("not_installed", "Codex isn't set up (ChatGPT app found, Codex never signed in)")
        if e.kind in ("signed_out", "not_installed"):
            raise
        logged = codex_from_logs()
        if logged:
            logged["notes"].append(f"Live read failed ({scrub(str(e))}); showing the last value from Codex's logs")
            return logged
        raise


def pump(stream, q):
    for line in stream:
        q.put(line)
    q.put(None)


def codex_app_server():
    with tempfile.TemporaryFile("w+") as errf:
        p = spawn([CODEX, "-s", "read-only", "-a", "never", "app-server"],
                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errf)
        # Read on a thread: readline() buffers ahead, so select() on the pipe can miss a reply.
        lines = queue.Queue()
        threading.Thread(target=pump, args=(p.stdout, lines), daemon=True).start()
        try:
            res = codex_exchange(p, lines)
            if res is None:
                try:
                    p.wait(timeout=1)  # let it finish writing its error
                except subprocess.TimeoutExpired:
                    pass
        finally:
            kill_group(p)
        if res is None:
            errf.seek(0)
            err = errf.read()
            raise ProviderError(classify(err), last_line(err))
    rl = res.get("rateLimits")
    if not rl:
        raise ProviderError("failed", "no rate limits returned (API-key login?)")
    out = codex_shape(rl, "usedPercent", "windowDurationMins", "resetsAt")
    out["source"] = "codex app-server"
    resets = (res.get("rateLimitResetCredits") or {}).get("availableCount")
    if isinstance(resets, int) and not isinstance(resets, bool) and resets > 0:
        out["freeResets"] = resets
    if res.get("ordinaryUsageAllowed") is False or rl.get("rateLimitReachedType"):
        out["notes"].append("Limit reached")
    return out


def codex_exchange(p, lines, timeout=40):
    """JSON-RPC handshake, then the rate-limit request. Returns its result, or None if codex exited."""
    deadline = time.monotonic() + timeout

    def send(msg):
        p.stdin.write(json.dumps(msg) + "\n")
        p.stdin.flush()

    def reply(want_id):
        while True:
            try:
                raw = lines.get(timeout=max(0.0, deadline - time.monotonic()))
            except queue.Empty:
                raise ProviderError("timeout", f"codex app-server did not answer within {timeout}s")
            if raw is None:
                return None
            try:
                msg = json.loads(raw)
            except ValueError:
                continue
            if isinstance(msg, dict) and msg.get("id") == want_id:
                if "error" in msg:
                    m = str((msg["error"] or {}).get("message", "error"))
                    raise ProviderError(classify(m), m[:160])
                return msg.get("result") or {}

    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"clientInfo": {"name": "howcooked", "version": "1"}}})
        if reply(1) is None:
            return None
        send({"jsonrpc": "2.0", "method": "initialized"})
        send({"jsonrpc": "2.0", "id": 2, "method": "account/rateLimits/read"})
    except OSError:  # codex exited before reading its input
        return None
    return reply(2)


def codex_shape(rl, used_key, window_key, reset_key):
    windows = [w for w in (rl.get("primary"), rl.get("secondary")) if w]
    if not windows:
        raise ProviderError("failed", "no usage windows reported")
    # Weekly = 7-day window; if the plan has none, use the longest window it does have.
    weekly = next((w for w in windows if w.get(window_key) == 10080), None) or \
        max(windows, key=lambda w: w.get(window_key) or 0)
    short = next((w for w in windows if w.get(window_key) == 300 and w is not weekly), None)
    mins = weekly.get(window_key) or 10080
    out = {"weeklyUsed": pct(weekly.get(used_key)), "resetsAt": epoch(weekly.get(reset_key)),
           "windowDays": mins / 1440, "extras": [], "notes": []}
    if mins != 10080:
        span = f"{mins / 60:g} hours" if mins < 1440 else f"{mins / 1440:g} days"
        out["notes"].append(f"This plan's longest window is {span}")
    if short:
        out["fiveHourLeft"] = left_of(pct(short.get(used_key)))
    cr = rl.get("credits") or {}
    if pick(cr, "hasCredits", "has_credits"):
        if cr.get("unlimited"):
            out["credits"] = "Unlimited credits"
        else:
            try:
                balance = float(str(cr.get("balance")).replace(",", ""))
            except ValueError:
                balance = 0
            if balance >= 1:
                out["credits"] = f"{math.floor(balance):,} credits"
    plan = pick(rl, "planType", "plan_type")
    if plan:
        out["notes"].append(f"Plan: {str(plan).title()}")
    return out


def codex_from_logs():
    """Quota fields from Codex's own token_count events. Other records are skipped unparsed."""
    root = os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")
    files = sorted(glob.glob(os.path.join(root, "sessions/*/*/*/*.jsonl")), key=os.path.getmtime, reverse=True)[:8]
    best = None
    for f in files:
        if os.path.islink(f):
            continue
        try:
            with open(f, errors="ignore") as fh:
                for line in fh:
                    if '"token_count"' not in line or '"rate_limits"' not in line:
                        continue
                    try:
                        d = json.loads(line)
                    except ValueError:
                        continue
                    p = d.get("payload") or {}
                    if d.get("type") != "event_msg" or p.get("type") != "token_count":
                        continue
                    rl = p.get("rate_limits")
                    if rl and (best is None or d.get("timestamp", "") > best[0]):
                        best = (d.get("timestamp", ""), rl)
        except OSError:
            continue
    if not best:
        return None
    out = codex_shape(best[1], "used_percent", "window_minutes", "resets_at")
    out["source"] = "codex session log"
    out["measuredAt"] = iso_to_epoch(best[0])
    return out


# ---------------------------------------------------------------- Gemini (Antigravity)

def gemini():
    if not AGY:
        raise ProviderError("not_installed", "agy (Antigravity CLI) not found")
    # `agy usage` reads quota without starting an agent turn. (agy still launches the MCP servers
    # in its own config for a few seconds; they exit with it.)
    _, out, err = run([AGY, "usage", "--json"], 60)
    try:
        doc = json.loads(out)
    except ValueError:
        doc = None
    groups = (((doc or {}).get("command") or {}).get("data") or {}).get("groups") if isinstance(doc, dict) else None
    if groups:
        return gemini_json(groups)
    if "\t" not in out:  # an agy without --json support: ask for the plain text
        _, out, err = run([AGY, "usage"], 60)
    return gemini_text(out, err)


def gemini_json(groups):
    result = {"extras": [], "notes": [], "windowDays": 7, "source": "agy usage json"}
    weekly, five = [], []
    for g in groups:
        if not str(g.get("name", "")).startswith("Gemini"):
            continue  # other groups are Antigravity's quota for third-party models, not Gemini usage
        for b in g.get("buckets") or []:
            left = 100 * number(b.get("remaining_fraction"), "remaining quota")
            if b.get("window") == "weekly":
                weekly.append((left, b))
            elif b.get("window") == "5h":
                five.append(left)
    if not weekly:
        raise ProviderError("failed", "no Gemini weekly bucket in agy's answer")
    left, bucket = min(weekly, key=lambda x: x[0])  # the tightest Gemini limit is the one that bites
    result["weeklyUsed"] = pct(100 - left)
    result["resetsAt"] = iso_to_epoch(bucket.get("reset_time"))
    if five:
        result["fiveHourLeft"] = left_of(pct(100 - min(five)))
    return result


def gemini_text(out, err):
    for row in (l.split("\t") for l in out.splitlines() if l.count("\t") >= 3):
        group, label, p, reset = row[:4]
        if group.startswith("Gemini") and label.startswith("Weekly"):
            return {"weeklyUsed": pct(100 - number(p.strip().rstrip("%"), "remaining quota")),
                    "resetsAt": iso_to_epoch(reset.strip()), "windowDays": 7,
                    "source": "agy usage text", "extras": [], "notes": []}
    raise ProviderError(classify(out + err), last_line(out + err))


# ---------------------------------------------------------------- main

PROVIDERS = {"Claude": lambda: claude(), "Codex": lambda: codex(), "Gemini": lambda: gemini()}


def collect(names):
    providers = []
    with concurrent.futures.ThreadPoolExecutor(3) as ex:
        futs = [(name, ex.submit(PROVIDERS[name])) for name in names]
        for name, f in futs:
            entry = {"name": name}
            try:
                r = f.result()
                r.setdefault("measuredAt", time.time())
                r["weeklyLeft"] = left_of(r["weeklyUsed"])
                entry.update(r)
            except ProviderError as e:
                entry.update(error=scrub(str(e))[:160], errorKind=e.kind)
            except Exception as e:  # unexpected output shape: keep the other providers
                entry.update(error=scrub(f"{type(e).__name__}: {e}")[:160], errorKind="failed")
            providers.append(entry)
    # A network that is up but passes no traffic (a hotspot with no data) gets past the app's network
    # check. If another CLI failed to connect in this same refresh, Claude's empty answer is that too.
    if any(p.get("errorKind") == "offline" for p in providers):
        for p in providers:
            if p.get("error") == NO_PLAN_LIMITS:
                p["errorKind"] = "offline"
    return {"fetchedAt": time.time(), "providers": providers}


def main():
    signal.signal(signal.SIGTERM, on_terminate)
    os.makedirs(WORK_DIR, mode=0o700, exist_ok=True)
    wanted = os.environ.get("HOWCOOKED_PROVIDERS")  # set by the app to skip providers the user hid
    names = [n for n in PROVIDERS if wanted is None or n in wanted.split(",")]
    json.dump(collect(names), sys.stdout, allow_nan=False)
    print()


if __name__ == "__main__":
    main()
