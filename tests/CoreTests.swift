// Unit tests for Core.swift. Run: tests/run_tests.sh
import Foundation

var failures = 0
func check(_ cond: Bool, _ name: String, line: Int = #line) {
    if cond { print("ok   \(name)") } else { failures += 1; print("FAIL \(name) (line \(line))") }
}

let now = 1_800_000_000.0
let day = 86400.0

func prov(_ name: String = "Codex", left: Int?, used: Double? = nil, resetIn: Double? = 3 * day,
          extras: [Extra]? = nil, error: String? = nil, kind: String? = nil, measured: Double? = nil) -> Provider {
    Provider(name: name, weeklyLeft: left, weeklyUsed: used ?? left.map { Double(100 - $0) },
             resetsAt: resetIn.map { now + $0 }, windowDays: 7, fiveHourLeft: nil, extras: extras,
             notes: nil, source: nil, measuredAt: measured ?? now, error: error, errorKind: kind)
}

// merge: failed provider keeps last good numbers and shows the error
do {
    let old = Snapshot(fetchedAt: now - 900, providers: [prov(left: 40)])
    let new = Snapshot(fetchedAt: now, providers: [Provider(name: "Codex", error: "timed out", errorKind: "timeout")])
    let m = Quota.merge(new: new, old: old, now: now)
    check(m.providers[0].weeklyLeft == 40, "failed provider keeps last good value")
    check(m.providers[0].errorKind == "timeout", "failed provider carries the new error")
}

// merge: but not if the window reset since the old reading
do {
    let old = Snapshot(fetchedAt: now - 900, providers: [prov(left: 10, resetIn: -60)])
    let new = Snapshot(fetchedAt: now, providers: [Provider(name: "Codex", error: "x", errorKind: "failed")])
    let m = Quota.merge(new: new, old: old, now: now)
    check(m.providers[0].weeklyLeft == nil, "stale pre-reset value is dropped on failure")
}

// merge: scoped extras retained when omitted by the server in the same window
do {
    let old = Snapshot(fetchedAt: now - 900, providers: [prov("Claude", left: 60, extras: [Extra(label: "Opus weekly", left: 50)])])
    let new = Snapshot(fetchedAt: now, providers: [prov("Claude", left: 59, extras: [])])
    let m = Quota.merge(new: new, old: old, now: now)
    check(m.providers[0].extras == [Extra(label: "Opus weekly", left: 50)], "scoped extras kept within the same window")
    check(m.providers[0].weeklyLeft == 59, "fresh weekly value wins")
    let new2 = Snapshot(fetchedAt: now, providers: [prov("Claude", left: 100, resetIn: 7 * day, extras: [])])
    let m2 = Quota.merge(new: new2, old: old, now: now)
    check((m2.providers[0].extras ?? []).isEmpty, "scoped extras dropped after a new window starts")
}

// merge: first run (no cache) and a newly added provider
do {
    let new = Snapshot(fetchedAt: now, providers: [prov(left: 30)])
    check(Quota.merge(new: new, old: nil, now: now) == new, "no previous snapshot passes through")
    let old = Snapshot(fetchedAt: now, providers: [])
    check(Quota.merge(new: new, old: old, now: now).providers[0].weeklyLeft == 30, "new provider passes through")
}

// reset detection
check(Quota.resetSinceReading(prov(left: 5, resetIn: -1), now: now), "reset in the past is detected")
check(!Quota.resetSinceReading(prov(left: 5, resetIn: 60), now: now), "reset in the future is not")
check(!Quota.resetSinceReading(prov(left: 5, resetIn: nil), now: now), "unknown reset is not treated as reset")

// pace: halfway through the week, 50% used -> exactly on pace, lasts
do {
    let p = Quota.pace(prov(left: 50, resetIn: 3.5 * day), now: now)!
    check(abs(p.expectedLeft - 50) < 0.01, "expected left is 50% at mid-week")
    check(p.outlook == .lasts, "even use lasts until reset")
}
// pace: 1 day in, 40% used -> runs out well before reset
do {
    let p = Quota.pace(prov(left: 60, resetIn: 6 * day), now: now)!
    if case .runsOut(let at) = p.outlook {
        check(abs(at - (now + 1.5 * day)) < 60, "run-out time is linear (60% left at 40%/day = 1.5 days)")
    } else {
        check(false, "heavy use projects a run-out before reset")
    }
}
// pace: edge cases
check(Quota.pace(prov(left: 100, used: 0, resetIn: 3 * day), now: now)?.outlook == .lasts, "nothing used: lasts")
check(Quota.pace(prov(left: 0, resetIn: 2 * day), now: now)?.outlook == .depleted, "0% left: limit reached")
// pace from an old reading: the rate is measured at the reading, and a stale one makes no projection
do {
    // Read 1 day into the window with 40% used; shown 2 hours later.
    let p = prov(left: 60, resetIn: 6 * day - 7200, measured: now - 7200)
    check(Quota.pace(p, now: now)?.outlook == .unknown, "stale reading: no projection")
    let fresh = prov(left: 60, resetIn: 6 * day - 600, measured: now - 600)
    if case .runsOut(let at) = Quota.pace(fresh, now: now)?.outlook {
        check(abs(at - (now - 600 + 1.5 * day)) < 60, "run-out projected from the reading time")
    } else { check(false, "recent reading still projects") }
}
// non-weekly windows are labelled
check(Quota.windowText(7) == nil && Quota.windowText(nil) == nil, "weekly window needs no label")
check(Quota.windowText(300.0 / 1440) == "5h window", "5-hour window label")
check(Quota.windowText(30) == "30-day window", "monthly window label")
// merge: a CLI that was uninstalled drops its old numbers
do {
    let old = Snapshot(fetchedAt: now - 900, providers: [prov(left: 40)])
    let new = Snapshot(fetchedAt: now, providers: [Provider(name: "Codex", error: "codex CLI not found", errorKind: "not_installed")])
    check(Quota.merge(new: new, old: old, now: now).providers[0].weeklyLeft == nil, "uninstalled CLI drops old numbers")
}
check(Quota.pace(prov(left: 50, resetIn: -10), now: now) == nil, "no pace after reset")
check(Quota.pace(prov(left: 50, resetIn: nil), now: now) == nil, "no pace without reset time")
check(Quota.pace(prov(left: 99, resetIn: 6.9 * day), now: now)?.outlook == .unknown, "too early in window: no projection")
check(Quota.pace(prov(left: 40, resetIn: 6.9 * day), now: now)?.outlook == .unknown,
      "60% used in the first hours is not reported as lasting")
check(Quota.pace(prov(left: 70, resetIn: 10 * day), now: now) == nil, "reset further than window (clock skew): no pace")

// text
check(Quota.agoText(now - 5, now: now) == "just now", "ago: just now (never 'in 0 sec')")
check(Quota.agoText(now + 5, now: now) == "just now", "ago: future timestamp clamps to just now")
check(Quota.agoText(now - 600, now: now) == "10 min ago", "ago: minutes")
check(Quota.agoText(now - 7200, now: now) == "2 h ago", "ago: hours")
check(Quota.durationText(2 * day + 3 * 3600) == "2d 3h", "duration: days")
check(Quota.durationText(-5) == "0m", "duration: negative clamps")
check(Quota.errorText(Provider(name: "Codex", error: "x", errorKind: "signed_out"))!.contains("codex login"), "signed-out hint per CLI")
check(Quota.errorText(Provider(name: "Gemini", error: "x", errorKind: "not_installed")) == "Gemini CLI not found", "not installed text")
check(Quota.errorText(Provider(name: "Gemini", error: "dial tcp: no such host", errorKind: "offline")) == "Offline",
      "offline says so, not the CLI's network error")
check(Quota.retriesSoon("offline") && Quota.retriesSoon("timeout") && Quota.retriesSoon("failed"),
      "offline, timeout and failed get a quick retry")
check(!Quota.retriesSoon("signed_out") && !Quota.retriesSoon("not_installed") && !Quota.retriesSoon(nil),
      "signed out and not installed don't")
// network path reports: refresh once the connection settles, even when reports come in a burst
check(Quota.networkStep(online: true, wasOffline: false, firstReport: true, refreshPending: false) == .refresh(after: 0),
      "first report online: refresh now")
check(Quota.networkStep(online: false, wasOffline: false, firstReport: true, refreshPending: false) == .cancelPending,
      "first report offline: no refresh")
check(Quota.networkStep(online: true, wasOffline: true, firstReport: false, refreshPending: false) == .refresh(after: Quota.reconnectSettle),
      "back online: refresh after settling")
check(Quota.networkStep(online: true, wasOffline: false, firstReport: false, refreshPending: true) == .refresh(after: Quota.reconnectSettle),
      "another online report while waiting: still refreshes (restarts the wait)")
check(Quota.networkStep(online: true, wasOffline: false, firstReport: false, refreshPending: false) == .none,
      "online report with nothing pending (e.g. Wi-Fi to Ethernet): no extra refresh")
check(Quota.networkStep(online: false, wasOffline: false, firstReport: false, refreshPending: true) == .cancelPending,
      "dropped again before settling: cancel")
do {
    let good = Provider(name: "Gemini", weeklyLeft: 31, weeklyUsed: 69, resetsAt: now + day, measuredAt: now - 3600)
    let offline = Provider(name: "Gemini", error: "dial tcp", errorKind: "offline")
    let m = Quota.merge(new: Snapshot(fetchedAt: now, providers: [offline]),
                        old: Snapshot(fetchedAt: now - 3600, providers: [good]), now: now).providers[0]
    check(m.weeklyLeft == 31 && m.errorKind == "offline", "offline keeps the last good reading")
}

// dates follow the given locale and time zone
do {
    let utc = TimeZone(identifier: "UTC")!
    let en = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE")
    let noon = 1_800_014_400.0  // a Friday, 12:00 UTC
    check(Quota.dateText(noon + 3600, now: noon, locale: en, timeZone: utc).hasPrefix("Today"), "date: today, English")
    check(Quota.dateText(noon + 3600, now: noon, locale: de, timeZone: utc).hasPrefix("Heute"), "date: today, German")
    check(Quota.dateText(noon + day, now: noon, locale: en, timeZone: utc).hasPrefix("Tomorrow"), "date: tomorrow")
    check(Quota.dateText(noon + 3 * day, now: noon, locale: en, timeZone: utc).contains("Mon"), "date: weekday later on")
    let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    check(Quota.dateText(noon + 10 * 3600, now: noon, locale: en, timeZone: utc).hasPrefix("Today") &&
          Quota.dateText(noon + 10 * 3600, now: noon, locale: en, timeZone: tokyo).hasPrefix("Tomorrow"),
          "date: day boundaries follow the time zone")
    // New York's clocks go forward on 14 Mar 2027: that day has 23 hours.
    let ny = TimeZone(identifier: "America/New_York")!
    let iso = ISO8601DateFormatter()
    let lateEve = iso.date(from: "2027-03-14T04:30:00Z")!.timeIntervalSince1970   // 13 Mar, 23:30 local
    let nextNight = iso.date(from: "2027-03-15T03:00:00Z")!.timeIntervalSince1970 // 14 Mar, 23:00 local
    check(Quota.dateText(nextNight, now: lateEve, locale: en, timeZone: ny).hasPrefix("Tomorrow"),
          "date: tomorrow across a clock change")
}

// status: what each row says first
do {
    check(Quota.status(Provider(name: "Codex", error: "x", errorKind: "timeout"), now: now) == .noData, "status: no data")
    check(Quota.status(prov(left: 40, resetIn: -60), now: now) == .resetSinceReading, "status: week reset since reading")
    check(Quota.status(prov(left: 0, resetIn: 2 * day), now: now) == .out, "status: out")
    check(Quota.status(prov(left: 50, resetIn: 3.5 * day), now: now) == .onPace, "status: on pace")
    if case .runsOut = Quota.status(prov(left: 60, resetIn: 6 * day), now: now) {} else { check(false, "status: runs out") }
    check(Quota.status(prov(left: 99, resetIn: 6.9 * day), now: now) == .unknown, "status: too early to tell")
    check(Quota.statusText(.onPace, now: now) == "On pace", "status text")
}

// perks: free resets and credits, only when there are some
do {
    var p = prov(left: 40)
    check(Quota.perksText(p) == nil, "perks: none")
    p.freeResets = 1
    check(Quota.perksText(p) == "1 free reset", "perks: one reset, singular")
    p.freeResets = 2; p.credits = "872 credits"
    check(Quota.perksText(p) == "2 free resets · 872 credits", "perks: resets and credits")
    p.freeResets = 0; p.credits = "Extra usage on"
    check(Quota.perksText(p) == "Extra usage on", "perks: zero resets hidden")
}

// short times on the card
do {
    let utc = TimeZone(identifier: "UTC")!, en = Locale(identifier: "en_US")
    let noon = 1_800_014_400.0  // a Friday, 12:00 UTC
    // Formatters put a narrow or plain no-break space before AM/PM, and some macOS versions
    // add a comma after the weekday; compare without those.
    func short(_ t: Double) -> String {
        Quota.shortWhen(t, now: noon, locale: en, timeZone: utc)
            .replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: ",", with: "")
    }
    check(short(noon + 7 * 3600) == "today 7 PM", "short: today, whole hour")
    check(short(noon + day - 1800) == "tomorrow 11:30 AM", "short: minutes kept")
    check(short(noon + 3 * day - 5 * 3600) == "Mon 7 AM", "short: weekday (got \(short(noon + 3 * day - 5 * 3600)))")
    check(Quota.shortWhen(noon + 10 * day, now: noon, locale: en, timeZone: utc) == "25 Jan" ||
          Quota.shortWhen(noon + 10 * day, now: noon, locale: en, timeZone: utc) == "Jan 25", "short: date later on")
}

// The JSON fetch.py prints decodes into the app's model (written by test_fetch.py)
if let path = ProcessInfo.processInfo.environment["HOWCOOKED_CONTRACT_IN"] {
    let snap = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
    check(snap?.providers.map(\.name) == ["Claude", "Gemini"]
          && snap?.providers.allSatisfy({ $0.hasData && $0.resetsAt != nil && $0.measuredAt != nil }) == true,
          "fetch.py output decodes as a Snapshot")
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
