"""Edge-case tests for fetch.py using fake CLIs (no network, no real accounts touched).

Run: /usr/bin/python3 -I tests/test_fetch.py
Each scenario puts fake `claude`, `codex` and `agy` scripts in a temp dir and points fetch.py at them.
Set HOWCOOKED_CONTRACT_OUT to also write main()'s JSON there, for the Swift decoding test.
"""
import atexit
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCES = os.path.join(os.path.dirname(HERE), "Sources")
sys.path.insert(0, SOURCES)
import fetch  # noqa: E402

failures = 0
ROOT = tempfile.mkdtemp(prefix="howcooked-tests-")
atexit.register(shutil.rmtree, ROOT, ignore_errors=True)
HANG = f"sleep 41.{os.getpid()}"  # unique, so the orphan check only sees this run's processes


def check(cond, name):
    global failures
    print(("ok   " if cond else "FAIL ") + name)
    failures += 0 if cond else 1


def iso_in(days):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() + days * 86400))


# Fixtures are written with 2030 dates for readability. fetch.py rejects resets that far off,
# so they are moved to the next few days before use.
SOON = {"2030-01-01T00:00:00": iso_in(1), "2030-01-02T00:00:00": iso_in(2), "2030-01-04T09:48:00": iso_in(4),
        "2030-01-05T06:00:00": iso_in(5), "1900000000": str(int(time.time() + 86400)),
        "1900100000": str(int(time.time() + 3 * 86400))}


def relative(text):
    for old, new in SOON.items():
        text = text.replace(old, new)
    return text


def fake(dirpath, name, body):
    path = os.path.join(dirpath, name)
    with open(path, "w") as f:
        f.write("#!/bin/bash\n" + relative(body) + "\n")
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
    return path


CLAUDE_OK = r'''cat >/dev/null; echo '{"type":"system"}'
echo '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":23,"utilization_precise":23.4,"resets_at":"2030-01-01T00:00:00+00:00"},"seven_day":{"utilization":41,"utilization_precise":40.3,"resets_at":"2030-01-05T06:00:00+00:00"}},"limits":[{"kind":"weekly_scoped","percent":50,"percent_precise":49.5,"scope":{"model":{"display_name":"Opus"}}}]}}}' '''
CODEX_INIT = '''read l1; echo '{"id":1,"result":{}}'; read l2; read l3'''
CODEX_OK = CODEX_INIT + r'''
echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":7,"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":76,"windowDurationMins":10080,"resetsAt":1900100000},"credits":{"hasCredits":true,"balance":"500.00"},"planType":"plus"},"rateLimitResetCredits":{"availableCount":2}}}' '''
AGY_OK = r'''echo '{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.754,"reset_time":"2030-01-04T09:48:00Z"},{"window":"5h","remaining_fraction":1}]},{"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}' '''


def codex_reply(result):
    return CODEX_INIT + "\necho '" + json.dumps({"id": 2, "result": result}) + "'"


def scenario(name, claude=CLAUDE_OK, codex=CODEX_OK, agy=AGY_OK, missing=(), home=None):
    d = tempfile.mkdtemp(prefix=name.replace(" ", "-") + "-", dir=ROOT)
    fetch.WORK_DIR = d
    fetch.HOME = home or d  # never fall back to the real ~/.codex logs
    fetch.CLAUDE = None if "claude" in missing else fake(d, "claude", claude)
    fetch.CODEX = None if "codex" in missing else fake(d, "codex", codex)
    fetch.AGY = None if "agy" in missing else fake(d, "agy", agy)
    out = {}
    for prov, fn in (("Claude", fetch.claude), ("Codex", fetch.codex), ("Gemini", fetch.gemini)):
        try:
            out[prov] = fn()
        except fetch.ProviderError as e:
            out[prov] = {"errorKind": e.kind, "error": str(e)}
    return out


# Happy path: structured sources, precise values
r = scenario("ok")
check(r["Claude"]["weeklyUsed"] == 40.3 and r["Claude"]["fiveHourLeft"] == 76, "claude: precise weekly + 5h (rounded down) from get_usage")
check(r["Claude"]["extras"] == [{"label": "Opus weekly", "left": 50}], "claude: model-scoped weekly limit")
check(r["Codex"]["weeklyUsed"] == 76 and r["Codex"]["fiveHourLeft"] == 93, "codex: weekly = 7-day window, 5h separate")
check(r["Codex"].get("freeResets") == 2, "codex: free full resets surfaced")
check(r["Codex"].get("credits") == "500 credits", "codex: paid credit balance surfaced")
check("credits" not in r["Claude"], "claude: no extra-usage line when it is off")
check(abs(r["Gemini"]["weeklyUsed"] - 24.6) < 0.01, "gemini: precise remaining_fraction")
check(r["Gemini"]["extras"] == [], "gemini: Antigravity's non-Gemini model group ignored")
check(all(r[p].get("resetsAt") for p in r) and r["Gemini"].get("fiveHourLeft") == 100,
      "reset times read for all three")
check(abs(r["Claude"]["resetsAt"] - fetch.iso_to_epoch(SOON["2030-01-05T06:00:00"] + "Z")) < 1, "claude reset time is the weekly one")

# Not installed
r = scenario("missing", missing=("claude", "codex", "agy"))
check(all(r[p]["errorKind"] == "not_installed" for p in r), "missing CLIs -> not_installed")

# Signed out
r = scenario("signed out",
             claude='cat >/dev/null; echo "Error: Not logged in. Please run /login" >&2; exit 1',
             codex=CODEX_INIT + '\necho \'{"id":2,"error":{"message":"Not signed in: run codex login"}}\'',
             agy='echo "Error: You are not logged into Antigravity." >&2; exit 1')
check(r["Claude"]["errorKind"] == "signed_out", "claude signed out detected")
check(r["Codex"]["errorKind"] == "signed_out", "codex signed out detected (no log fallback)")
check(r["Gemini"]["errorKind"] == "signed_out", "agy signed out detected")

# No connection: a network error is "offline", never "signed out", even when the CLI also asks to
# sign in (a token refresh fails offline too). Texts are real CLI errors with the network cut.
r = scenario("offline",
             claude='cat >/dev/null; echo "API Error: getaddrinfo ENOTFOUND api.anthropic.com. Please log in again" >&2; exit 1',
             agy='echo \'Error: retrieving quota summary: failed to get load code assist response: '
                 'Post "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist": dial tcp: '
                 'lookup cloudcode-pa.googleapis.com: no such host\' >&2; exit 1')
check(r["Claude"]["errorKind"] == "offline", "claude network error -> offline, not signed out")
check(r["Gemini"]["errorKind"] == "offline", "agy network error -> offline")
check(fetch.classify("dial tcp 1.2.3.4:443: connect: network is unreachable") == "offline", "go network errors -> offline")
check(fetch.classify("Error: Not logged in. Please run /login") == "signed_out", "plain sign-in errors stay signed out")
check(fetch.classify("curl: (6) Could not resolve host: api.example.com") == "offline", "unresolved host -> offline")
check(fetch.classify("Could not resolve authentication method. Please log in") != "offline",
      "auth errors that say 'could not resolve' aren't offline")

# get_usage answered without plan limits: say it may be the connection, not only the login type
no_limits = ('cat >/dev/null; echo \'{"type":"control_response","response":{"subtype":"success","request_id":"1",'
             '"response":{"rate_limits_available":false,"rate_limits":{}}}}\'')
r = scenario("no plan limits", claude=no_limits)
check(r["Claude"]["errorKind"] == "failed" and "offline" in r["Claude"]["error"],
      "claude without plan limits mentions being offline")

# Connected but no internet (a hotspot with no data): the Mac reports a network, agy fails to connect
# and Claude answers without plan limits. In the same refresh, that Claude answer is offline too.
gemini_offline = 'echo "Error: dial tcp: lookup cloudcode-pa.googleapis.com: i/o timeout" >&2; exit 1'
scenario("dead network", claude=no_limits, agy=gemini_offline)
kinds = {p["name"]: p["errorKind"] for p in fetch.collect(["Claude", "Gemini"])["providers"]}
check(kinds == {"Claude": "offline", "Gemini": "offline"}, "claude without plan limits is offline when another CLI is")
scenario("no limits, others fine", claude=no_limits)
kinds = {p["name"]: p.get("errorKind") for p in fetch.collect(["Claude", "Gemini"])["providers"]}
check(kinds == {"Claude": "failed", "Gemini": None}, "claude without plan limits stays failed when the network works")

# Hangs: must time out and kill the whole process group
t0 = time.time()
orig = fetch.run
fetch.run = lambda cmd, timeout, stdin_text=None: orig(cmd, 2, stdin_text)
try:
    r = scenario("hang", claude=f"{HANG} & {HANG}", agy=f"{HANG} & {HANG}")
finally:
    fetch.run = orig
check(r["Claude"]["errorKind"] == "timeout" and r["Gemini"]["errorKind"] == "timeout", "hung CLIs -> timeout")
check(time.time() - t0 < 15, "timeouts are enforced quickly")
time.sleep(0.5)
check(subprocess.run(["pgrep", "-f", HANG], capture_output=True).stdout == b"", "no orphaned child processes after timeout")

# Garbage / changed output formats
r = scenario("garbage", claude='cat >/dev/null; echo "{not json"; echo "Something changed"',
             codex=codex_reply({"rateLimits": {}}), agy='echo "totally new format"')
check(r["Claude"].get("errorKind") == "failed", "claude unknown output -> failed, not crash")
check("update Claude Code" in r["Claude"].get("error", ""), "claude without get_usage support says so (no text fallback)")
check(r["Gemini"].get("errorKind") == "failed", "agy unknown output -> failed, not crash")
check(r["Codex"].get("errorKind") == "failed", "codex empty rate limits -> failed, not crash")

# Codex writes several lines at once and stays open: all must be read without waiting for EOF
note = '{"method":"note","params":{}}'
week40 = json.dumps({"id": 2, "result": {"rateLimits": {"secondary": {
    "usedPercent": 40, "windowDurationMins": 10080, "resetsAt": 1900100000}}}})
r = scenario("codex one write", codex=(
    f"read l1; printf '%s\\n%s\\n' '{note}' '{{\"id\":1,\"result\":{{}}}}'; read l2; read l3\n"
    f"printf '%s\\n%s\\n' '{note}' '{week40}'\n{HANG}"))
check(r["Codex"].get("weeklyUsed") == 40, "codex lines written together are all read")

# The ChatGPT app's bundled codex, never signed in: treated as "not using Codex", not as an error
saved = fetch.CODEX_IN_APPS
try:
    signed_out = CODEX_INIT + '\necho \'{"id":2,"error":{"message":"Not signed in"}}\''
    d = tempfile.mkdtemp(dir=ROOT)
    fetch.CODEX_IN_APPS = [d]
    r = scenario("bundled codex", codex=signed_out)
    fetch.CODEX = fake(d, "codex", signed_out)
    try:
        fetch.codex()
        kind = None
    except fetch.ProviderError as e:
        kind = e.kind
finally:
    fetch.CODEX_IN_APPS = saved
check(r["Codex"]["errorKind"] == "signed_out" and kind == "not_installed",
      "codex from the ChatGPT app, never signed in: hidden; a real codex install: signed out")

# The same for the Claude app's own copy of Claude Code
saved = fetch.CLAUDE_IN_APP
try:
    d = tempfile.mkdtemp(dir=ROOT)
    fetch.CLAUDE = fake(d, "claude", 'cat >/dev/null; echo "Not logged in" >&2; exit 1')
    fetch.CLAUDE_IN_APP = [fetch.CLAUDE]
    try:
        fetch.claude()
        kind = None
    except fetch.ProviderError as e:
        kind = e.kind
finally:
    fetch.CLAUDE_IN_APP = saved
check(kind == "not_installed", "claude from the Claude app, signed out: hidden")

# A CLI from one installer finds node from another
fetch.HOME = tempfile.mkdtemp(dir=ROOT)
os.makedirs(os.path.join(fetch.HOME, ".volta/bin"))
path = fetch.env_for("/opt/elsewhere/bin/claude")["PATH"].split(":")
check(path[0] == "/opt/elsewhere/bin" and os.path.join(fetch.HOME, ".volta/bin") in path,
      "CLI's own directory first, then the other install places")

# Codex exits before reading its input
r = scenario("codex early exit", codex='exec 0<&-; echo "error: config invalid" >&2; exit 2')
check(r["Codex"].get("errorKind") == "failed" and "config invalid" in r["Codex"].get("error", ""),
      "codex exiting early reports its error, not a crash")

# API-key / non-subscription Claude login
r = scenario("api key", claude=r'''cat >/dev/null; echo '{"type":"control_response","response":{"subtype":"success","response":{"rate_limits_available":false,"rate_limits":null}}}' ''')
check(r["Claude"]["errorKind"] == "failed" and "plan limits" in r["Claude"]["error"], "claude API-key account explained")

# Codex plan with only a weekly window, and one with only a 5h window
r = scenario("codex weekly only", codex=codex_reply({"rateLimits": {"primary": {
    "usedPercent": 30, "windowDurationMins": 10080, "resetsAt": 1900100000}}}))
check(r["Codex"]["weeklyUsed"] == 30 and "fiveHourLeft" not in r["Codex"], "codex weekly-only plan")
r = scenario("codex 5h only", codex=codex_reply({"rateLimits": {"primary": {
    "usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1900100000}}}))
check(r["Codex"]["weeklyUsed"] == 12 and "This plan's longest window is 5 hours" in r["Codex"]["notes"]
      and abs(r["Codex"]["windowDays"] - 300 / 1440) < 1e-9, "codex 5h-only plan labelled honestly")

# Codex app-server crashes -> falls back to the session logs (token_count events only)
logdir = tempfile.mkdtemp(dir=ROOT)
os.makedirs(os.path.join(logdir, ".codex/sessions/2030/01/01"))
limits = {"primary": {"used_percent": 2, "window_minutes": 300, "resets_at": 1},
          "secondary": {"used_percent": 73, "window_minutes": 10080, "resets_at": 1900100000}}
quoted = dict(limits, secondary=dict(limits["secondary"], used_percent=1))
with open(os.path.join(logdir, ".codex/sessions/2030/01/01/rollout-x.jsonl"), "w") as f:
    f.write(relative(json.dumps({"timestamp": "2030-01-01T00:00:00Z", "type": "event_msg",
                                 "payload": {"type": "token_count", "rate_limits": limits}})) + "\n")
    f.write('{"truncated line "token_count" "rate_limits"\n')
    # A later record that merely contains the same words must not be taken for a reading.
    f.write(json.dumps({"timestamp": "2030-01-02T00:00:00Z", "type": "response_item",
                        "payload": {"type": "token_count", "rate_limits": quoted}}) + "\n")
r = scenario("codex crash", codex='echo "panic: boom" >&2; exit 3', home=logdir)
check(r["Codex"].get("source") == "codex session log" and r["Codex"]["weeklyUsed"] == 73, "codex crash -> log fallback")
check(any("Live read failed" in n for n in r["Codex"]["notes"]), "log fallback is labelled")
os.environ["CODEX_HOME"] = os.path.join(logdir, ".codex")
try:
    r = scenario("codex home", codex="exit 3")
finally:
    del os.environ["CODEX_HOME"]
check(r["Codex"].get("weeklyUsed") == 73, "log fallback honours CODEX_HOME")

# agy variants
r = scenario("agy text", agy='printf "Gemini Models\\tWeekly Limit Remaining\\t75%%\\t2030-01-04T09:48:00Z\\n"')
check(r["Gemini"].get("weeklyUsed") == 25, "agy text output fallback")
r = scenario("agy no json", agy='[ "$2" = "--json" ] && { echo "unknown flag: --json" >&2; exit 2; }\n'
             'printf "Gemini Models\\tWeekly Limit Remaining\\t75.5%%\\t2030-01-04T09:48:00Z\\n"')
check(r["Gemini"].get("weeklyUsed") == 24.5, "agy without --json: plain text, decimal percent")
r = scenario("agy two groups", agy=AGY_OK.replace(
    '{"name":"Claude and GPT models"',
    '{"name":"Gemini Flash","buckets":[{"window":"weekly","remaining_fraction":0.4,'
    '"reset_time":"2030-01-02T00:00:00Z"}]},{"name":"Claude and GPT models"'))
check(abs(r["Gemini"]["weeklyUsed"] - 60) < 0.01, "gemini: tightest of several Gemini limits")

# Utilisation over 100 or negative is clamped
r = scenario("clamp", claude=CLAUDE_OK.replace('"utilization_precise":40.3', '"utilization_precise":104.2'))
check(r["Claude"]["weeklyUsed"] == 100.0, "over-100% utilisation clamped")

# Null precise fields fall back to the rounded ones; missing numbers fail clearly
r = scenario("nulls", claude=CLAUDE_OK.replace('"utilization_precise":40.3', '"utilization_precise":null'),
             agy=AGY_OK.replace('"remaining_fraction":0.754', '"remaining_fraction":null'))
check(r["Claude"].get("weeklyUsed") == 41, "claude: null precise value uses the rounded one")
check(r["Gemini"].get("errorKind") == "failed", "gemini: null fraction is an error, not a made-up number")

# Credits: a zero balance and zero resets are not shown; unlimited is said plainly
r = scenario("credits", codex=CODEX_OK.replace('"balance":"500.00"', '"balance":"0.00"')
             .replace('"availableCount":2', '"availableCount":0'))
check("credits" not in r["Codex"] and "freeResets" not in r["Codex"], "codex: zero credits and resets hidden")
r = scenario("unlimited", codex=CODEX_OK.replace('"balance":"500.00"', '"unlimited":true'))
check(r["Codex"].get("credits") == "Unlimited credits", "codex: unlimited credits")
r = scenario("big balance", codex=CODEX_OK.replace('"balance":"500.00"', '"balance":"1,234.5"'))
check(r["Codex"].get("credits") == "1,234 credits",
      "codex: thousands separator kept")

# Claude extra usage: on, and limit reached
extra_on = CLAUDE_OK.replace('"limits":[', '"limits_x":[').replace(
    '"rate_limits":{', '"rate_limits":{"extra_usage":{"is_enabled":true,"spend_limit_reached":false},')
r = scenario("extra on", claude=extra_on)
check(r["Claude"].get("credits") == "Extra usage on", "claude: extra usage on")
r = scenario("extra capped", claude=extra_on.replace('"spend_limit_reached":false', '"spend_limit_reached":true'))
check(r["Claude"].get("credits") == "Extra usage limit reached", "claude: extra usage limit reached")

# Helpers
soon = time.strftime("%Y-%m-%dT%H:00:00", time.gmtime(time.time() + 3 * 86400))  # resets far off are rejected
check(fetch.iso_to_epoch(soon + ".123456789Z") is not None
      and fetch.iso_to_epoch(soon + ".123456789Z") == fetch.iso_to_epoch(soon + ".123456Z"),
      "nanosecond timestamps parse on Python 3.9")
check(fetch.iso_to_epoch(soon + ".5Z") is not None and fetch.iso_to_epoch(soon + ".5Z") == fetch.iso_to_epoch(soon + ".500+00:00"),
      "short fractional timestamps parse on Python 3.9")
check(fetch.iso_to_epoch("2099-01-01T00:00:00Z") is None, "implausible reset dates rejected")
check(fetch.iso_to_epoch("1970-01-01T00:00:00Z") is None and fetch.iso_to_epoch(None) is None,
      "placeholder resets ignored")
check(fetch.node_version("/x/.nvm/versions/node/v22.1.0/bin") > fetch.node_version("/x/.nvm/versions/node/v9.11.2/bin"),
      "nvm versions sort numerically")
scrubbed = fetch.scrub(f"auth failed for jo.doe+x@example.co.uk at {fetch.HOME}/cfg, see https://x.example/a?t=1 "
                       "key sk_test_abcdefghijklmnopqrstuvwxyz0123456789")
check("example.co.uk" not in scrubbed and "https" not in scrubbed and "abcdefghij" not in scrubbed
      and fetch.HOME not in scrubbed, "error text scrubbed of email, home path, URL and token")

# SIGTERM from the app (quit or watchdog) stops the CLIs too
scenario("sigterm")
hang2 = f"sleep 42.{os.getpid()}"
fetch.CLAUDE = fake(fetch.WORK_DIR, "claude", f"{hang2} & {hang2}")
code = ("import fetch, sys; fetch.WORK_DIR, fetch.HOME = sys.argv[1], sys.argv[1]; "
        "fetch.CLAUDE, fetch.CODEX, fetch.AGY = sys.argv[2:]; fetch.main()")
proc = subprocess.Popen([sys.executable, "-c", code, fetch.WORK_DIR, fetch.CLAUDE, fetch.CODEX, fetch.AGY],
                        env=dict(os.environ, HOWCOOKED_PROVIDERS="Claude", PYTHONPATH=SOURCES),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(50):
    if subprocess.run(["pgrep", "-f", hang2], capture_output=True).stdout:
        break
    time.sleep(0.1)
proc.terminate()
proc.wait(timeout=10)
time.sleep(0.5)
check(subprocess.run(["pgrep", "-f", hang2], capture_output=True).stdout == b"", "SIGTERM stops the CLIs it started")

# main(): the JSON the app decodes (also written for the Swift contract test)
scenario("contract")
env = dict(os.environ, HOWCOOKED_PROVIDERS="Claude,Gemini", PYTHONPATH=SOURCES)
code = ("import fetch, sys; fetch.WORK_DIR, fetch.HOME = sys.argv[1], sys.argv[1]; "
        "fetch.CLAUDE, fetch.CODEX, fetch.AGY = sys.argv[2:]; fetch.main()")
out = subprocess.run([sys.executable, "-c", code, fetch.WORK_DIR, fetch.CLAUDE, fetch.CODEX, fetch.AGY],
                     capture_output=True, text=True, env=env, timeout=60)
try:
    doc = json.loads(out.stdout)
    provs = doc["providers"]
except (ValueError, KeyError):
    doc, provs = None, []
check([p["name"] for p in provs] == ["Claude", "Gemini"], "main(): only the providers the app asked for, in order")
check(len(provs) == 2 and provs[0].get("weeklyLeft") == 59 and provs[1].get("weeklyLeft") == 75,
      "main(): weeklyLeft is the floor of what's left")
check(all(p.get("resetsAt") and p.get("measuredAt") for p in provs), "main(): reset and reading times included")
if doc and os.environ.get("HOWCOOKED_CONTRACT_OUT"):
    with open(os.environ["HOWCOOKED_CONTRACT_OUT"], "w") as f:
        json.dump(doc, f)

print("\nALL PASSED" if failures == 0 else f"\n{failures} FAILED")
sys.exit(1 if failures else 0)
