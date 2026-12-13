// Pure logic for HowCooked: data model, merging, pace, staleness and text. No UI here, so it can be unit tested.
import Foundation

struct Extra: Codable, Equatable {
    let label: String
    let left: Int
}

struct Provider: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    var weeklyLeft: Int?
    var weeklyUsed: Double?
    var resetsAt: Double?          // epoch seconds of the weekly reset
    var windowDays: Double?
    var fiveHourLeft: Int?
    var extras: [Extra]?
    var notes: [String]?
    var source: String?
    var measuredAt: Double?        // when these numbers were read (may be older than the fetch)
    var error: String?
    var errorKind: String?         // not_installed | signed_out | offline | timeout | failed
    var freeResets: Int?           // Codex: full resets the account can use now
    var credits: String?           // paid or extra usage, as the fetcher words it ("872 credits")

    var hasData: Bool { weeklyLeft != nil }
}

struct Snapshot: Codable, Equatable {
    var fetchedAt: Double
    var providers: [Provider]
}

enum Quota {
    static let staleAfter: TimeInterval = 45 * 60
    /// The Mac's settings; demo renders pin them so README pictures don't depend on the machine.
    nonisolated(unsafe) static var displayLocale: Locale = .current
    nonisolated(unsafe) static var displayTimeZone: TimeZone = .current

    /// Combine a fresh fetch with the previous snapshot.
    /// - A provider that failed keeps its last good numbers, plus the new error, unless its weekly
    ///   window has reset since (then the old numbers are wrong, so they are dropped) or its CLI
    ///   is gone.
    /// - Model-scoped extras that the server omitted this time are kept if the window is unchanged
    ///   (Claude's scoped limits come and go between identical requests).
    static func merge(new: Snapshot, old: Snapshot?, now: Double) -> Snapshot {
        guard let old else { return new }
        let providers = new.providers.map { p -> Provider in
            guard let prev = old.providers.first(where: { $0.name == p.name }), prev.hasData else { return p }
            if !p.hasData {
                if p.errorKind == "not_installed" { return p }
                if let r = prev.resetsAt, r <= now { return p }
                var kept = prev
                kept.error = p.error
                kept.errorKind = p.errorKind
                return kept
            }
            var merged = p
            if (merged.extras ?? []).isEmpty, let prevExtras = prev.extras, !prevExtras.isEmpty,
               sameWindow(prev.resetsAt, p.resetsAt) {
                merged.extras = prevExtras
            }
            return merged
        }
        return Snapshot(fetchedAt: new.fetchedAt, providers: providers)
    }

    static func sameWindow(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return false }
        return abs(a - b) < 3600
    }

    /// True when the numbers shown were read before the weekly reset that has since happened.
    static func resetSinceReading(_ p: Provider, now: Double) -> Bool {
        guard let r = p.resetsAt else { return false }
        return r <= now
    }

    enum Outlook: Equatable {
        case depleted             // nothing left until the reset
        case unknown              // too early in the window, or the reading is too old, to project
        case lasts                // at this rate the quota outlasts the window
        case runsOut(at: Double)  // projected time of hitting 0%
    }

    struct Pace: Equatable {
        let expectedLeft: Double   // % that would be left if usage were spread evenly over the window
        let outlook: Outlook
    }

    /// Linear pace over the weekly window. nil without a future reset time.
    /// The burn rate is taken at the time of the reading, so an older reading isn't mistaken for slow use.
    static func pace(_ p: Provider, now: Double) -> Pace? {
        guard let used = p.weeklyUsed ?? p.weeklyLeft.map({ Double(100 - $0) }),
              let reset = p.resetsAt, reset > now else { return nil }
        let window = (p.windowDays ?? 7) * 86400
        let start = reset - window
        guard window > 0, now > start else { return nil }
        let expectedLeft = 100 * (1 - min(1, (now - start) / window))
        let left = max(0, 100 - used)
        if left <= 0 { return Pace(expectedLeft: expectedLeft, outlook: .depleted) }
        if used < 1 { return Pace(expectedLeft: expectedLeft, outlook: .lasts) }
        let asOf = min(now, p.measuredAt ?? now)
        let elapsed = asOf - start
        guard now - asOf <= staleAfter, elapsed / window >= 0.05 else {
            return Pace(expectedLeft: expectedLeft, outlook: .unknown)
        }
        let runsOut = asOf + left / (used / elapsed)
        return Pace(expectedLeft: expectedLeft, outlook: runsOut < reset ? .runsOut(at: max(now, runsOut)) : .lasts)
    }

    /// "5h window" for plans whose longest limit isn't weekly; nil for the usual 7 days.
    static func windowText(_ days: Double?) -> String? {
        guard let days, abs(days - 7) > 0.01, days > 0 else { return nil }
        let hours = days * 24
        if hours < 24 { return "\(Int(hours.rounded()))h window" }
        return "\(Int(days.rounded()))-day window"
    }

    /// What a tool's row says first, in order of what matters most.
    enum Status: Equatable {
        case noData              // never read, or the old numbers were dropped
        case resetSinceReading   // the week reset after the numbers shown were read
        case out                 // nothing left until the reset
        case runsOut(at: Double)
        case onPace
        case unknown
    }

    static func status(_ p: Provider, now: Double) -> Status {
        guard p.hasData else { return .noData }
        if resetSinceReading(p, now: now) { return .resetSinceReading }
        if (p.weeklyLeft ?? 0) <= 0 { return .out }
        switch pace(p, now: now)?.outlook {
        case .depleted?: return .out
        case .runsOut(let at)?: return .runsOut(at: at)
        case .lasts?: return .onPace
        default: return .unknown
        }
    }

    static func statusText(_ s: Status, now: Double) -> String {
        switch s {
        case .noData: return "No reading yet"
        case .resetSinceReading: return "Week reset, refreshing"
        case .out: return "Out until reset"
        case .runsOut(let at): return "Runs out \(shortWhen(at, now: now))"
        case .onPace: return "On pace"
        case .unknown: return "Pace unknown"
        }
    }

    /// "2 free resets · 872 credits", or nil when the account has neither.
    static func perksText(_ p: Provider) -> String? {
        var parts: [String] = []
        if let n = p.freeResets, n > 0 { parts.append(n == 1 ? "1 free reset" : "\(n) free resets") }
        if let c = p.credits, !c.isEmpty { parts.append(c) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: text

    /// Short times for the card: "today 7 PM", "tomorrow 9:30 AM", "Thu 7 AM", "14 Dec".
    static func shortWhen(_ epoch: Double, now: Double,
                          locale: Locale = displayLocale, timeZone: TimeZone = displayTimeZone) -> String {
        var cal = Calendar.current
        cal.timeZone = timeZone
        let d = Date(timeIntervalSince1970: epoch), today = Date(timeIntervalSince1970: now)
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        // Minutes only when they aren't :00, so an hour is never rounded off.
        let clock = cal.component(.minute, from: d) == 0 ? "j" : "jmm"
        f.setLocalizedDateFormatFromTemplate(clock)
        let time = f.string(from: d)
        if cal.isDate(d, inSameDayAs: today) { return "today \(time)" }
        if cal.isDate(d, inSameDayAs: cal.date(byAdding: .day, value: 1, to: today)!) { return "tomorrow \(time)" }
        if epoch - now < 6 * 86400 {
            f.setLocalizedDateFormatFromTemplate("EEE" + clock)
            return f.string(from: d)
        }
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f.string(from: d)
    }

    /// Reset/run-out times in the user's locale and time zone: "Today at 18:30", "Mon 14 Dec, 11:30".
    static func dateText(_ epoch: Double, now: Double = Date().timeIntervalSince1970,
                         locale: Locale = displayLocale, timeZone: TimeZone = displayTimeZone) -> String {
        let d = Date(timeIntervalSince1970: epoch)
        var cal = Calendar.current
        cal.timeZone = timeZone
        let today = Date(timeIntervalSince1970: now)
        func formatter() -> DateFormatter {
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = timeZone
            return f
        }
        // Calendar days, not 86,400 s, so days of 23 or 25 hours (clock changes) still match.
        let offset = (0...1).first { cal.isDate(d, inSameDayAs: cal.date(byAdding: .day, value: $0, to: today)!) }
        if let offset {
            // Relative formatting is anchored to the real clock, so ask it for the word alone.
            let word = formatter()
            word.doesRelativeDateFormatting = true
            word.dateStyle = .medium
            let clock = formatter()
            clock.timeStyle = .short
            return "\(word.string(from: cal.date(byAdding: .day, value: offset, to: Date())!)), \(clock.string(from: d))"
        }
        let f = formatter()
        f.setLocalizedDateFormatFromTemplate("EEEdMMMjmm")
        return f.string(from: d)
    }

    static func durationText(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    static func agoText(_ epoch: Double, now: Double) -> String {
        let s = max(0, now - epoch)
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86400 { return "\(Int(s / 3600)) h ago" }
        return "\(Int(s / 86400)) d ago"
    }

    static func errorText(_ p: Provider) -> String? {
        guard let e = p.error else { return nil }
        switch p.errorKind {
        case "not_installed": return "\(p.name) CLI not found"
        case "signed_out":
            switch p.name {
            case "Claude": return "Signed out: run `claude` to log in"
            case "Codex": return "Signed out: run `codex login`"
            default: return "Signed out: run `agy` to sign in"
            }
        case "offline": return "Offline"
        case "timeout": return "Timed out, will retry"
        default: return e
        }
    }

    /// Path updates arrive in bursts while Wi-Fi joins and DNS settles; refresh once they quieten.
    static let reconnectSettle: TimeInterval = 3

    enum NetworkStep: Equatable {
        case none
        case cancelPending
        case refresh(after: TimeInterval)
    }

    /// What to do when the Mac's network path changes. The first report starts the app's first refresh.
    /// Coming back online refreshes after a short settle, and each further report while that refresh
    /// waits restarts the wait rather than dropping it.
    static func networkStep(online: Bool, wasOffline: Bool, firstReport: Bool, refreshPending: Bool) -> NetworkStep {
        guard online else { return .cancelPending }
        if firstReport { return .refresh(after: 0) }
        return wasOffline || refreshPending ? .refresh(after: reconnectSettle) : .none
    }

    /// Errors that may clear up in a few minutes (a dropped connection, a slow CLI) get a quick retry.
    /// Signed out or not installed won't change until the person acts.
    static func retriesSoon(_ errorKind: String?) -> Bool {
        ["offline", "timeout", "failed"].contains(errorKind ?? "")
    }
}

/// Fixed sample data for README screenshots (`HowCooked --snapshot out.png --demo`).
enum Demo {
    static let now = 1_800_000_000.0   // Fri 15 Jan 2027, 08:00 UTC

    static func snapshot(now: Double = Demo.now) -> Snapshot {
        let day = 86400.0
        func p(_ name: String, used: Double, resetIn: Double, five: Int, extras: [Extra] = [],
               freeResets: Int? = nil, credits: String? = nil) -> Provider {
            Provider(name: name, weeklyLeft: Int(100 - used), weeklyUsed: used, resetsAt: now + resetIn, windowDays: 7,
                     fiveHourLeft: five, extras: extras, notes: [], source: "demo", measuredAt: now,
                     freeResets: freeResets, credits: credits)
        }
        return Snapshot(fetchedAt: now, providers: [
            p("Claude", used: 31, resetIn: 4.4 * day, five: 81, extras: [Extra(label: "Opus weekly", left: 55)]),
            p("Codex", used: 71, resetIn: 2.1 * day, five: 18, freeResets: 2, credits: "872 credits"),
            p("Gemini", used: 12, resetIn: 5.6 * day, five: 100),
        ])
    }
}
