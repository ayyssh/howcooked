// The desktop card: a Liquid Glass panel with one row per tool, as bars (default) or rings.
// Plain values in, so the same views serve the live card, snapshots and previews.
import AppKit
import SwiftUI

enum CardStyle: String, CaseIterable {
    case bars, rings
    var title: String { self == .bars ? "Bars" : "Rings" }
}

/// Everything the card shows. The live app builds it from QuotaStore.
struct CardModel {
    var snapshot: Snapshot?
    var now: Double
    var loading = false
    var lastError: String?
    var isStale = false
    var offline = false
    var shown: [String]
    var style: CardStyle = .bars
    var showPerks = true
    /// Snapshots can't draw glass or blur, so they get a solid background.
    var solid = false
}

struct CardView: View {
    let model: CardModel
    var onRefresh: () -> Void = {}

    var body: some View {
        CardShell(solid: model.solid) {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(model: model, onRefresh: onRefresh).padding(.bottom, 14)
                content
            }
        }
    }

    @ViewBuilder var content: some View {
        if model.shown.isEmpty {
            Note("All tools are hidden. Right-click the card and choose Show.")
        } else if let snap = model.snapshot {
            let rows = snap.providers.filter { model.shown.contains($0.name) && $0.errorKind != "not_installed" }
            if rows.isEmpty && !model.loading {
                Note("No supported CLI found. Install and sign in to Claude Code, Codex or the Antigravity CLI (agy), then refresh.")
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, p in
                    if i > 0 { Hairline() }
                    switch model.style {
                    case .bars: BarRow(p: p, now: model.now, showPerks: model.showPerks)
                    case .rings: RingRow(p: p, now: model.now, showPerks: model.showPerks)
                    }
                }
            }
            if let e = model.lastError, !model.loading {
                Text("Refresh failed: \(e)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(Tok.warn)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
        } else {
            Note(model.loading ? "Loading…" : (model.lastError ?? "No data yet"))
        }
    }
}

private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Shell and header

struct CardShell<Content: View>: View {
    var solid = false
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
        let opaque = solid || reduceTransparency
        let inner = content()
            .padding(16)
            .frame(width: 288, alignment: .leading)
            // A light scrim under the text keeps it readable on busy or bright wallpapers.
            .background(opaque ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(Tok.scrim), in: shape)
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26, *), cardDrawsGlass, !opaque {
                inner.glassEffect(.regular, in: shape)
            } else {
                inner
            }
            #else
            inner   // without Liquid Glass the window's own blur view sits behind this
            #endif
        }
        .overlay(shape.strokeBorder(Tok.rim, lineWidth: 0.5))
        .contentShape(shape)
    }
}

let cardRadius: CGFloat = 24

/// Liquid Glass needs macOS 26 to run and the macOS 26 SDK (Swift 6.2) to build.
/// Otherwise the window puts a blur view behind the card instead.
var cardDrawsGlass: Bool {
    #if compiler(>=6.2)
    if #available(macOS 26, *) { return true }
    #endif
    return false
}

struct CardHeader: View {
    let model: CardModel
    let onRefresh: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("HowCooked?").font(.system(size: 13, weight: .semibold, design: .rounded))
            Spacer(minLength: 8)
            Text(status)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(warn ? Tok.warn : .secondary)
                .lineLimit(1)
            // A repeatForever rotation never stops once started, so swap in a spinner instead.
            Group {
                if model.loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .onTapGesture { if !model.loading { onRefresh() } }
            .help("Refresh now")
            .accessibilityElement()
            .accessibilityLabel(model.loading ? "Refreshing" : "Refresh now")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if !model.loading { onRefresh() } }
        }
    }

    var status: String {
        if model.loading { return "Refreshing…" }
        if model.offline {
            guard let s = model.snapshot else { return "Offline" }
            return "Offline · \(Quota.agoText(s.fetchedAt, now: model.now))"
        }
        if model.lastError != nil { return "Refresh failed" }
        guard let s = model.snapshot else { return "" }
        return "Updated \(Quota.agoText(s.fetchedAt, now: model.now))"
    }

    // Offline is the Mac's state, not a fault in a reading, so it isn't drawn as a warning.
    var warn: Bool { !model.loading && !model.offline && (model.lastError != nil || (model.isStale && model.snapshot != nil)) }
}

// MARK: - One tool's state, as shown

/// The colour for a tool's bar or ring, and the one status line under it.
struct RowState {
    let tone: Color          // bar/ring fill
    let symbol: String
    let symbolColor: Color
    let text: String
    let left: Int?           // nil when the number shown would be wrong or unknown
    let expectedLeft: Double?
    let resetSince: Bool

    init(_ p: Provider, now: Double) {
        let status = Quota.status(p, now: now)
        resetSince = status == .resetSinceReading
        left = resetSince ? nil : p.weeklyLeft
        expectedLeft = resetSince ? nil : Quota.pace(p, now: now)?.expectedLeft
        let paceTone: (Color, String) = {
            switch status {
            case .out: return (Tok.bad, "xmark.octagon.fill")
            case .runsOut(let at): return (at - now < 86400 ? Tok.bad : Tok.warn, "exclamationmark.triangle.fill")
            case .onPace: return (Tok.good, "checkmark.circle.fill")
            default: return (Color.secondary, "circle.dashed")
            }
        }()
        tone = paceTone.0
        // An offline error is the connection, not this tool: shown calmly, without a warning sign.
        let problem = p.errorKind == "offline" ? ("wifi.slash", Color.secondary) : ("exclamationmark.triangle.fill", Tok.warn)
        // The line says the most important thing: a missing or old reading beats the pace.
        if status == .noData {
            (symbol, symbolColor) = problem
            text = Quota.errorText(p) ?? Quota.statusText(status, now: now)
        } else if resetSince {
            (symbol, symbolColor) = ("arrow.clockwise.circle.fill", Tok.good)
            text = Quota.statusText(status, now: now)
        } else if let err = Quota.errorText(p) {
            (symbol, symbolColor) = problem
            text = "\(err) · from \(Quota.agoText(p.measuredAt ?? now, now: now))"
        } else if let m = p.measuredAt, now - m > Quota.staleAfter {
            (symbol, symbolColor) = ("clock.fill", Tok.warn)
            text = "Reading from \(Quota.agoText(m, now: now))"
        } else {
            (symbol, symbolColor) = (paceTone.1, paceTone.0)
            text = Quota.statusText(status, now: now)
        }
    }
}

func fiveTint(_ f: Int) -> Color { f < 10 ? Tok.bad : f < 25 ? Tok.warn : .secondary }

struct StatusLine: View {
    let s: RowState
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: s.symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(s.symbolColor)
            Text(s.text)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Resets Thu 7 AM · 5-hour: 81% left", leaving out whatever isn't known.
/// On two lines when one would be cut off (the rings column is narrower).
struct ResetLine: View {
    let p: Provider
    let now: Double
    let resetSince: Bool
    var body: some View {
        let reset = resetSince ? nil : p.resetsAt.map { "Resets \(Quota.shortWhen($0, now: now))" }
        let five = resetSince ? nil : p.fiveHourLeft
        let resetText = reset.map { Text($0).foregroundColor(.secondary) }
        let fiveText = five.map { f in
            Text("5-hour: \(f)% left").foregroundColor(fiveTint(f)).fontWeight(f < 25 ? .semibold : .medium)
        }
        Group {
            if let resetText, let fiveText {
                ViewThatFits(in: .horizontal) {
                    (resetText + Text(" · ").foregroundColor(.secondary) + fiveText).fixedSize()
                    VStack(alignment: .leading, spacing: 4) { resetText; fiveText }
                }
            } else if let one = resetText ?? fiveText {
                one
            }
        }
        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
        .lineLimit(1)
    }
}

/// Model-scoped limits, such as Claude's Opus weekly allowance.
struct ExtrasLine: View {
    let p: Provider
    let resetSince: Bool
    var body: some View {
        let extras = resetSince ? [] : (p.extras ?? [])
        if !extras.isEmpty {
            extras.enumerated().reduce(Text("")) { acc, item in
                let (i, e) = item
                let label = e.label.replacingOccurrences(of: " weekly", with: "")
                return acc + Text(i > 0 ? " · " : "").foregroundColor(.secondary)
                    + Text("\(label): \(e.left)% left").foregroundColor(fiveTint(e.left))
            }
            .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
            .lineLimit(1)
        }
    }
}

struct PerkLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "gift.fill").font(.system(size: 10)).foregroundStyle(Tok.perk)
            Text(text).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.system(size: 11, weight: .medium, design: .rounded))
        .help("Free resets and credits. Hide them from the right-click menu.")
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5) }
}

struct NameLabel: View {
    let p: Provider
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(p.name).font(.system(size: 13, weight: .semibold, design: .rounded))
            if let w = Quota.windowText(p.windowDays) {
                Text(w).font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
            }
        }
    }
}

/// "69% left": the word is always there, so nobody reads the number as used.
struct LeftLabel: View {
    let left: Int?
    var size: CGFloat
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(left.map { "\($0)%" } ?? "—")
                .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
            if left != nil {
                Text("left").font(.system(size: 11, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
            }
        }
    }
}

private func accessibilitySummary(_ p: Provider, _ s: RowState, showPerks: Bool) -> String {
    var parts = ["\(p.name): " + (s.left.map { "\($0)% left this week" } ?? "no current reading"), s.text]
    if !s.resetSince, let f = p.fiveHourLeft { parts.append("5-hour: \(f)% left") }
    if showPerks, let perk = Quota.perksText(p) { parts.append(perk) }
    return parts.joined(separator: ". ")
}

// MARK: - Bars

struct WeeklyBar: View {
    let s: RowState
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Tok.track)
                if let left = s.left, left > 0 {
                    Capsule().fill(s.tone).frame(width: max(6, g.size.width * CGFloat(left) / 100))
                }
                if let expected = s.expectedLeft {
                    // Where you'd be if usage were spread evenly over the week.
                    Capsule().fill(Color.primary.opacity(0.85))
                        .frame(width: 2, height: 10)
                        .shadow(color: .black.opacity(0.25), radius: 1)
                        .offset(x: max(0, g.size.width * CGFloat(expected) / 100 - 1))
                }
            }
            .animation(.easeOut(duration: 0.4), value: s.left)
        }
        .frame(height: 6)
        .help("The tick marks where you'd be with even use across the week")
    }
}

struct BarRow: View {
    let p: Provider
    let now: Double
    let showPerks: Bool
    var body: some View {
        let s = RowState(p, now: now)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 7) {
                ProviderMark(name: p.name, size: 17)
                NameLabel(p: p)
                Spacer(minLength: 8)
                LeftLabel(left: s.left, size: 20)
            }
            WeeklyBar(s: s)
            StatusLine(s: s)
            ResetLine(p: p, now: now, resetSince: s.resetSince)
            ExtrasLine(p: p, resetSince: s.resetSince)
            if showPerks, let perk = Quota.perksText(p) { PerkLine(text: perk) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(p, s, showPerks: showPerks))
    }
}

// MARK: - Rings

struct Ring: View {
    let fraction: Double
    let color: Color
    let width: CGFloat
    var body: some View {
        ZStack {
            Circle().stroke(Tok.track, lineWidth: width)
            if fraction > 0 {
                Circle().trim(from: 0, to: max(0.02, min(1, fraction)))
                    .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .animation(.easeOut(duration: 0.4), value: fraction)
    }
}

struct RingRow: View {
    let p: Provider
    let now: Double
    let showPerks: Bool
    var body: some View {
        let s = RowState(p, now: now)
        let five = s.resetSince ? nil : p.fiveHourLeft
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                // Outer: the week. Inner: the 5-hour window, when the plan has one.
                Ring(fraction: Double(s.left ?? 0) / 100, color: s.tone, width: 5)
                    .frame(width: 48, height: 48)
                if let five {
                    Ring(fraction: Double(five) / 100, color: five < 25 ? fiveTint(five) : Color.primary.opacity(0.55), width: 3.5)
                        .frame(width: 33, height: 33)
                }
                ProviderMark(name: p.name, size: 15)
            }
            .help("Outer ring: this week. Inner ring: the 5-hour window.")
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    NameLabel(p: p)
                    Spacer(minLength: 8)
                    LeftLabel(left: s.left, size: 17)
                }
                StatusLine(s: s)
                ResetLine(p: p, now: now, resetSince: s.resetSince)
                ExtrasLine(p: p, resetSince: s.resetSince)
                if showPerks, let perk = Quota.perksText(p) { PerkLine(text: perk) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(p, s, showPerks: showPerks))
    }
}

// MARK: - Provider marks: our own drawings, made to be recognisable (not the vendors' artwork)

/// Claude: a coral starburst of 12 tapered, round-tipped rays of alternating length.
struct ClaudeMark: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        var p = Path()
        let jitter: [CGFloat] = [0, 0.04, -0.03, 0.02, -0.04, 0.03, 0.01, -0.02, 0.04, -0.01, 0.02, -0.03]
        for i in 0..<12 {
            let a = (CGFloat(i) * 30 + 8 + jitter[i] * 90) * .pi / 180
            let len = (i % 2 == 0 ? 0.96 : 0.74) * r
            let base = 0.18 * r, halfW = 0.1 * r, tipW = 0.075 * r
            func pt(_ d: CGFloat, _ off: CGFloat) -> CGPoint {
                CGPoint(x: c.x + cos(a) * d - sin(a) * off, y: c.y + sin(a) * d + cos(a) * off)
            }
            p.move(to: pt(base, -halfW))
            p.addLine(to: pt(len - tipW, -tipW))
            p.addQuadCurve(to: pt(len - tipW, tipW), control: pt(len + tipW * 0.9, 0))
            p.addLine(to: pt(base, halfW))
            p.closeSubpath()
        }
        p.addEllipse(in: CGRect(x: c.x - 0.26 * r, y: c.y - 0.26 * r, width: 0.52 * r, height: 0.52 * r))
        return p
    }
}

/// Codex (OpenAI): six interlocking rounded loops around a hexagonal opening, like a woven knot.
struct CodexMark: View {
    var w: CGFloat = 0.22, h: CGFloat = 0.46, ox: CGFloat = 0.22, oy: CGFloat = -0.12, lw: CGFloat = 0.07
    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            ZStack {
                ForEach(0..<6, id: \.self) { i in
                    RoundedRectangle(cornerRadius: s * w / 2, style: .continuous)
                        .stroke(lineWidth: s * lw)
                        .frame(width: s * w, height: s * h)
                        .offset(x: s * ox, y: s * oy)
                        .rotationEffect(.degrees(Double(i) * 60))
                }
            }
            .frame(width: s, height: s)
        }
    }
}

/// Gemini: a four-point sparkle with concave sides and a blue-to-pink gradient.
struct GeminiMark: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let ry = rect.height / 2, rx = rect.width / 2 * 0.86
        let k: CGFloat = 0.12
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y - ry))
        p.addQuadCurve(to: CGPoint(x: c.x + rx, y: c.y), control: CGPoint(x: c.x + rx * k, y: c.y - ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + ry), control: CGPoint(x: c.x + rx * k, y: c.y + ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x - rx, y: c.y), control: CGPoint(x: c.x - rx * k, y: c.y + ry * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - ry), control: CGPoint(x: c.x - rx * k, y: c.y - ry * k))
        p.closeSubpath()
        return p
    }
}

struct ProviderMark: View {
    let name: String
    var size: CGFloat = 18
    var body: some View {
        Group {
            switch name {
            case "Claude":
                ClaudeMark().fill(Color(hex: 0xD97757))
            case "Codex":
                // Thicker, more open loops at small sizes so the knot doesn't fill in.
                (size < 24 ? CodexMark(w: 0.22, h: 0.42, ox: 0.25, oy: -0.1, lw: 0.095) : CodexMark())
                    .foregroundStyle(.primary)
            default:
                GeminiMark().fill(LinearGradient(colors: [Color(hex: 0x4285F4), Color(hex: 0x9B72CB), Color(hex: 0xD96570)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Colours

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
    /// A colour with separate light- and dark-appearance values.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let h = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(red: CGFloat((h >> 16) & 0xFF) / 255, green: CGFloat((h >> 8) & 0xFF) / 255,
                           blue: CGFloat(h & 0xFF) / 255, alpha: 1)
        })
    }
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
}

/// Status colours deep enough to read on light glass, bright enough on dark.
enum Tok {
    static let good = Color.dynamic(light: 0x248A3D, dark: 0x32D74B)
    static let warn = Color.dynamic(light: 0xC24E00, dark: 0xFF8A3D)
    static let bad = Color.dynamic(light: 0xD70015, dark: 0xFF453A)
    static let perk = Color.dynamic(light: 0x0B63CE, dark: 0x64B5FF)
    static let track = Color.primary.opacity(0.13)
    static let rim = Color.dynamic(light: NSColor.black.withAlphaComponent(0.08), dark: NSColor.white.withAlphaComponent(0.22))
    static let scrim = Color.dynamic(light: NSColor.white.withAlphaComponent(0.34), dark: NSColor.black.withAlphaComponent(0.30))
}
