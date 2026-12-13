// HowCooked: a desktop card showing weekly quota left for Claude, Codex and Gemini (Antigravity).
// No menu bar item and no Dock icon. Right-click the card for options; open the app again to lift it.
import AppKit
import Combine
import Network
import SwiftUI

// MARK: - Settings

enum Settings {
    static let repoURL = URL(string: "https://github.com/ayyssh/howcooked")!
    static let allProviders = ["Claude", "Codex", "Gemini"]
    static let intervals = [5, 15, 30, 60]
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }

    static var refreshMinutes: Int {
        get { let v = UserDefaults.standard.integer(forKey: "refreshMinutes"); return intervals.contains(v) ? v : 5 }
        set { UserDefaults.standard.set(newValue, forKey: "refreshMinutes") }
    }
    /// Providers the user switched off. Ones whose CLI isn't installed are hidden automatically.
    static var hidden: Set<String> {
        get { demo ? [] : Set(UserDefaults.standard.stringArray(forKey: "hiddenProviders") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "hiddenProviders") }
    }
    static var shown: [String] { allProviders.filter { !hidden.contains($0) } }
    static var cardStyle: CardStyle {
        get {
            if demo { return CommandLine.arguments.contains("--rings") ? .rings : .bars }
            return CardStyle(rawValue: UserDefaults.standard.string(forKey: "cardStyle") ?? "") ?? .bars
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "cardStyle") }
    }
    /// The free resets and credits line, shown only for accounts that have some.
    static var showPerks: Bool {
        get { demo || UserDefaults.standard.object(forKey: "showPerks") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showPerks") }
    }
    /// Set for `--snapshot --demo`, so README pictures don't depend on this Mac's settings.
    static var demo = false
}

/// A refresh that failed before any provider was asked.
struct FetchError: LocalizedError {
    let message: String
    /// Setup problems (no python3, app damaged) don't fix themselves, so they are not retried.
    let retryable: Bool
    var errorDescription: String? { message }
}

/// The fetch in progress, so quitting the app can stop it (fetch.py then stops the CLIs it started).
final class RunningFetch: @unchecked Sendable {
    static let shared = RunningFetch()
    private let lock = NSLock()
    private var process: Process?

    func set(_ p: Process?) { lock.lock(); process = p; lock.unlock() }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        if let p = process, p.isRunning { p.terminate() }
    }
}

// MARK: - Store

@MainActor
final class QuotaStore: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var loading = false
    @Published var lastError: String?
    @Published var now = Date().timeIntervalSince1970
    /// No network path. Refreshes wait for it to come back instead of reporting every CLI as failed.
    @Published var offline = false

    static let retryAfterFailure: TimeInterval = 3 * 60
    nonisolated static let fetchTimeout: TimeInterval = 150

    private var retryWork: DispatchWorkItem?
    private var retried = false          // at most one quick retry per run of failures
    private var refreshAgain = false     // a refresh was asked for while one was running
    private var networkKnown = false     // the path monitor has reported at least once
    private var reconnectWork: DispatchWorkItem?
    private let pathMonitor = NWPathMonitor()
    private let cacheURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/HowCooked", isDirectory: true)
        // Readings and plan names are nobody else's business on a shared Mac.
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir.appendingPathComponent("last.json")
    }()

    init() {
        if let data = try? Data(contentsOf: cacheURL) {
            snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        }
    }

    var isStale: Bool {
        guard let s = snapshot else { return true }
        return now - s.fetchedAt > Quota.staleAfter
    }

    /// Follow the Mac's network path. The first report starts the first refresh, so launching
    /// offline shows the last reading instead of an error per CLI; coming back online refreshes.
    func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online: online) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "HowCooked.network", qos: .utility))
    }

    private func networkChanged(online: Bool) {
        let step = Quota.networkStep(online: online, wasOffline: offline, firstReport: !networkKnown,
                                     refreshPending: reconnectWork != nil)
        networkKnown = true
        offline = !online
        reconnectWork?.cancel()
        reconnectWork = nil
        guard case .refresh(let delay) = step else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.reconnectWork = nil
            self?.refresh()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// `userAsked`: a click always tries, in case the Mac's idea of being offline is wrong (some VPNs).
    func refresh(isRetry: Bool = false, userAsked: Bool = false) {
        // Timer, wake and retries wait for the network: the reconnect handler refreshes when it's back.
        guard userAsked || (networkKnown && !offline) else { return }
        guard !loading else { refreshAgain = true; return }
        if !isRetry { retried = false }   // each new run of failures gets one quick retry
        let providers = Settings.shown
        guard !providers.isEmpty else { return }
        loading = true
        retryWork?.cancel()
        // The fetch blocks for up to fetchTimeout, so it runs on a plain background queue.
        DispatchQueue.global(qos: .utility).async {
            let result = Self.runFetcher(providers: providers)
            Task { @MainActor in self.finish(result) }
        }
    }

    private func finish(_ result: Result<Snapshot, FetchError>) {
        loading = false
        now = Date().timeIntervalSince1970
        let transient: Bool
        switch result {
        case .success(let snap):
            snapshot = Quota.merge(new: snap, old: snapshot, now: now)
            lastError = nil
            if let data = try? JSONEncoder().encode(snapshot), (try? data.write(to: cacheURL, options: .atomic)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
            }
            transient = snap.providers.contains { Quota.retriesSoon($0.errorKind) }
        case .failure(let err):
            lastError = err.message
            transient = err.retryable
        }
        if refreshAgain {
            refreshAgain = false
            refresh()
        } else if transient && !retried {
            retried = true
            let work = DispatchWorkItem { [weak self] in self?.refresh(isRetry: true) }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryAfterFailure, execute: work)
        } else if !transient {
            retried = false
        }
    }

    /// Without Apple's Command Line Tools (or Xcode), /usr/bin/python3 is a stub that pops up an
    /// install dialog, so check before running it.
    nonisolated static var hasDeveloperTools: Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    nonisolated static func runFetcher(providers: [String]) -> Result<Snapshot, FetchError> {
        guard let script = Bundle.main.path(forResource: "fetch", ofType: "py") else {
            return .failure(FetchError(message: "fetch.py is missing from the app; reinstall it", retryable: false))
        }
        guard hasDeveloperTools else {
            return .failure(FetchError(message: "python3 needs Apple's Command Line Tools: run xcode-select --install",
                                       retryable: false))
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-I", script]
        var env = ProcessInfo.processInfo.environment
        env["HOWCOOKED_PROVIDERS"] = providers.joined(separator: ",")
        proc.environment = env
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do { try proc.run() } catch {
            return .failure(FetchError(message: "couldn't start python3: \(error.localizedDescription)", retryable: false))
        }
        RunningFetch.shared.set(proc)
        defer { RunningFetch.shared.set(nil) }
        // Watchdog: the script has its own per-CLI timeouts; this catches anything else.
        // SIGTERM lets fetch.py stop the CLIs it started.
        let watchdog = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + fetchTimeout, execute: watchdog)
        // Read stderr alongside stdout so neither pipe can fill up and stall the script.
        var errData = Data()
        let errDone = DispatchGroup()
        errDone.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); errDone.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()
        proc.waitUntilExit()
        watchdog.cancel()
        guard proc.terminationReason == .exit, proc.terminationStatus == 0,
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            let why = String(decoding: errData, as: UTF8.self).split(separator: "\n").last.map { ": \($0.prefix(120))" } ?? ""
            return .failure(FetchError(message: "refresh stopped (status \(proc.terminationStatus))\(why)", retryable: true))
        }
        return .success(snap)
    }
}

// MARK: - Views

/// The card, kept current from the store. The views themselves are in Card.swift.
struct LiveCard: View {
    @ObservedObject var store: QuotaStore
    var solid = false

    var body: some View {
        CardView(model: CardModel(snapshot: store.snapshot, now: store.now, loading: store.loading,
                                  lastError: store.lastError, isStale: store.isStale, offline: store.offline,
                                  shown: Settings.shown,
                                  style: Settings.cardStyle, showPerks: Settings.showPerks, solid: solid),
                 onRefresh: { store.refresh(userAsked: true) })
    }
}

// MARK: - Desktop card window

final class DesktopPanel: NSPanel {
    override var canBecomeKey: Bool { false }
}

// MARK: - App

@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static func main() {
        // `HowCooked --snapshot out.png` renders the card from cached data and exits (for previews).
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            _ = NSApplication.shared
            Settings.demo = CommandLine.arguments.contains("--demo")
            let store = QuotaStore()
            if Settings.demo {
                Quota.displayLocale = Locale(identifier: "en_US")
                Quota.displayTimeZone = TimeZone(identifier: "UTC")!
                store.snapshot = Demo.snapshot()
                store.now = Demo.now
            }
            // ImageRenderer can't draw glass, so snapshots use the solid card. `--light` for light mode.
            let light = CommandLine.arguments.contains("--light")
            NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            let view = LiveCard(store: store, solid: true)
                .padding(12)
                .environment(\.colorScheme, light ? .light : .dark)
            let r = ImageRenderer(content: view)
            r.scale = 2
            guard let img = r.nsImage, let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
                  (try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))) != nil else {
                FileHandle.standardError.write(Data("HowCooked: couldn't write the snapshot\n".utf8))
                exit(1)
            }
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate   // a weak reference: keep the delegate alive while the app runs
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    static let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)

    let store = QuotaStore()
    let cardMenu = NSMenu()
    var panel: DesktopPanel?
    var host: NSHostingView<LiveCard>?
    var refreshTimer: Timer?
    var tickTimer: Timer?
    var lowerWork: DispatchWorkItem?
    var lastRefreshRequest = Date.distantPast
    var lastResetHandled = 0.0          // newest weekly reset already refreshed for
    var storeWatch: AnyCancellable?

    func applicationDidFinishLaunching(_ note: Notification) {
        cardMenu.delegate = self
        if LoginItem.isEnabled { try? LoginItem.setEnabled(true) }   // follow the app if it was moved
        openCard()
        // Resize the card as soon as its content changes (rows, errors and pace lines come and go).
        storeWatch = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { Task { @MainActor in self?.fitPanel() } }
        }
        store.watchNetwork()   // its first report starts the first refresh
        lastRefreshRequest = Date()

        startRefreshTimer()
        // Keep "updated x min ago", countdowns and pace current between refreshes.
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.store.now = Date().timeIntervalSince1970
                // A weekly window ended since the last reading: fetch the new numbers, once per reset.
                if let s = self.store.snapshot, let r = s.providers.compactMap({ p -> Double? in
                       guard let r = p.resetsAt, Quota.resetSinceReading(p, now: self.store.now), r > s.fetchedAt else { return nil }
                       return r }).max(),
                   r > self.lastResetHandled, self.periodicRefresh() {
                    self.lastResetHandled = r
                }
                self.fitPanel()
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        // After sleep the network needs a moment; refresh shortly after wake.
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { Task { @MainActor in self?.periodicRefresh() } }
        }
        for name in [Notification.Name.NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.store.now = Date().timeIntervalSince1970 }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keepOnScreen() }
        }
    }

    func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(Settings.refreshMinutes * 60), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.periodicRefresh() }
        }
    }

    /// Timer, wake and reset triggers share this; skips if a refresh ran in the last 2 minutes.
    @discardableResult func periodicRefresh() -> Bool {
        guard Date().timeIntervalSince(lastRefreshRequest) > 120 else { return false }
        lastRefreshRequest = Date()
        store.refresh()
        return true
    }

    func applicationWillTerminate(_ note: Notification) { RunningFetch.shared.stop() }

    // Right-click menu, rebuilt each time it opens so it shows current details.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date().timeIntervalSince1970
        for p in store.snapshot?.providers ?? [] where Settings.shown.contains(p.name) && p.errorKind != "not_installed" {
            let reset = Quota.resetSinceReading(p, now: now)
            let window = Quota.windowText(p.windowDays).map { "this \($0)" } ?? "this week"
            let status = reset ? "reset, waiting for a fresh reading" : p.weeklyLeft.map { "\($0)% left \(window)" } ?? "unavailable"
            let head = NSMenuItem(title: "\(p.name): \(status)", action: nil, keyEquivalent: "")
            head.attributedTitle = NSAttributedString(string: head.title,
                                                      attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
            menu.addItem(head)
            var lines: [String] = []
            if let r = p.resetsAt, !reset { lines.append("Resets \(Quota.dateText(r, now: now))") }
            if !reset {
                if let f = p.fiveHourLeft { lines.append("5-hour: \(f)% left") }
                lines += (p.extras ?? []).map { "\($0.label): \($0.left)% left" }
            }
            if let n = p.freeResets, n > 0 { lines.append(n == 1 ? "1 free full reset available" : "\(n) free full resets available") }
            if let c = p.credits { lines.append(c) }
            lines += p.notes ?? []
            if let e = Quota.errorText(p) { lines.append("Last refresh: \(e)") }
            if let s = p.source, let m = p.measuredAt { lines.append("Source: \(s), \(Quota.agoText(m, now: now))") }
            for l in lines { menu.addItem(NSMenuItem(title: "   " + l, action: nil, keyEquivalent: "")) }
            menu.addItem(.separator())
        }
        let refresh = NSMenuItem(title: store.loading ? "Refreshing…" : "Refresh now",
                                 action: #selector(refreshNow), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !store.loading
        menu.addItem(refresh)
        let show = NSMenuItem(title: "Show", action: nil, keyEquivalent: "")
        let showMenu = NSMenu()
        for name in Settings.allProviders {
            let notInstalled = store.snapshot?.providers.first { $0.name == name }?.errorKind == "not_installed"
            let item = NSMenuItem(title: notInstalled ? "\(name) (CLI not installed)" : name,
                                  action: #selector(toggleProvider(_:)), keyEquivalent: "")
            item.representedObject = name
            item.state = Settings.hidden.contains(name) || notInstalled ? .off : .on
            item.target = self
            item.isEnabled = !notInstalled
            showMenu.addItem(item)
        }
        show.submenu = showMenu
        menu.addItem(show)
        let every = NSMenuItem(title: "Refresh every", action: nil, keyEquivalent: "")
        let everyMenu = NSMenu()
        for m in Settings.intervals {
            let item = NSMenuItem(title: "\(m) minutes", action: #selector(setInterval(_:)), keyEquivalent: "")
            item.tag = m
            item.state = m == Settings.refreshMinutes ? .on : .off
            item.target = self
            everyMenu.addItem(item)
        }
        every.submenu = everyMenu
        menu.addItem(every)
        let style = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        for s in CardStyle.allCases {
            let item = NSMenuItem(title: s.title, action: #selector(setStyle(_:)), keyEquivalent: "")
            item.representedObject = s.rawValue
            item.state = s == Settings.cardStyle ? .on : .off
            item.target = self
            styleMenu.addItem(item)
        }
        style.submenu = styleMenu
        menu.addItem(style)
        let perks = NSMenuItem(title: "Show free resets and credits", action: #selector(togglePerks), keyEquivalent: "")
        perks.state = Settings.showPerks ? .on : .off
        perks.target = self
        menu.addItem(perks)
        let reset = NSMenuItem(title: "Move card to top right", action: #selector(resetPosition), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        let login = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = LoginItem.isEnabled ? .on : .off
        login.target = self
        menu.addItem(login)
        menu.addItem(.separator())
        let about = NSMenuItem(title: "HowCooked \(Settings.version) on GitHub", action: #selector(openRepo), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: "Quit HowCooked", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }

    @objc func refreshNow() { lastRefreshRequest = Date(); store.refresh(userAsked: true) }
    @objc func toggleLogin() {
        do { try LoginItem.setEnabled(!LoginItem.isEnabled) } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
    @objc func resetPosition() { placeDefault() }
    @objc func openRepo() { NSWorkspace.shared.open(Settings.repoURL) }
    @objc func setInterval(_ sender: NSMenuItem) { Settings.refreshMinutes = sender.tag; startRefreshTimer() }
    @objc func setStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let s = CardStyle(rawValue: raw) else { return }
        Settings.cardStyle = s
        store.objectWillChange.send()
    }
    @objc func togglePerks() {
        Settings.showPerks.toggle()
        store.objectWillChange.send()
    }
    @objc func toggleProvider(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        var h = Settings.hidden
        if h.contains(name) { h.remove(name) } else { h.insert(name) }
        Settings.hidden = h
        store.objectWillChange.send()
        refreshNow()
    }

    // Opening the app again (Spotlight, Finder) lifts the card above your windows for 10 seconds
    // and refreshes it, then it drops back to the desktop.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let panel else { openCard(); return false }
        keepOnScreen()
        panel.level = .floating
        panel.orderFrontRegardless()
        refreshNow()
        lowerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.panel?.level = AppDelegate.desktopLevel }
        lowerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        return false
    }

    func openCard() {
        if panel != nil { return }
        let host = NSHostingView(rootView: LiveCard(store: store))
        let size = host.fittingSize
        let p = DesktopPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        if cardDrawsGlass {
            // The card draws its own Liquid Glass; the window is just a clear frame for it.
            p.contentView = host
        } else {
            // Older macOS (or an older SDK): a blur view behind the card, masked to its rounded shape.
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.state = .active
            blur.blendingMode = .behindWindow
            blur.maskImage = Self.roundedMask(radius: cardRadius)
            host.translatesAutoresizingMaskIntoConstraints = false
            blur.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
                host.topAnchor.constraint(equalTo: blur.topAnchor),
                host.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            ])
            p.contentView = blur
            blur.menu = cardMenu
        }
        host.menu = cardMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        // Sit on the desktop, below normal windows, on every Space, like a widget.
        p.level = Self.desktopLevel
        // fullScreenAuxiliary lets the 10-second lift show over a full-screen app too.
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        if !p.setFrameUsingName("HowCookedCard") { placeDefault(p) }
        p.setFrameAutosaveName("HowCookedCard")
        p.orderFrontRegardless()
        panel = p
        self.host = host
        keepOnScreen()
    }

    static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.set()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    /// Resize to fit the content (rows grow when errors or pace lines appear), keeping the top edge fixed.
    func fitPanel() {
        guard let panel, let host else { return }
        let size = host.fittingSize
        guard abs(size.height - panel.frame.height) > 0.5 || abs(size.width - panel.frame.width) > 0.5 else { return }
        var f = panel.frame
        f.origin.y += f.height - size.height
        // A card parked on the right of its screen grows to the left, so it stays on screen.
        if let screen = panel.screen ?? NSScreen.main, f.midX > screen.frame.midX {
            f.origin.x += f.width - size.width
        }
        f.size = size
        panel.setFrame(f, display: true)
        panel.invalidateShadow()
    }

    func placeDefault(_ p: NSPanel? = nil) {
        guard let p = p ?? panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        p.setFrameTopLeftPoint(NSPoint(x: vf.maxX - p.frame.width - 24, y: vf.maxY - 24))
    }

    /// If the saved spot is no longer on any screen (monitor unplugged, resolution change), move it back.
    func keepOnScreen() {
        guard let panel else { return }
        fitPanel()
        // Some of the card must be on a screen; the inset stays below half the size, or the rect would be empty.
        let f = panel.frame
        let core = f.insetBy(dx: min(40, f.width / 4), dy: min(40, f.height / 4))
        let visible = NSScreen.screens.contains { $0.visibleFrame.intersects(core) }
        if !visible { placeDefault() }
    }
}

// MARK: - Open at login (per-user LaunchAgent)

enum LoginItem {
    static let label = Bundle.main.bundleIdentifier ?? "howcooked"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func setEnabled(_ on: Bool) throws {
        guard on else {
            if isEnabled { try FileManager.default.removeItem(at: plistURL) }
            return
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
            "RunAtLoad": true,
        ]
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: plistURL, options: .atomic)
    }
}
