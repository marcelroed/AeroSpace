import AppKit
import Carbon
import Common
import Synchronization

/// The macOS ``Platform``. It owns the AX registry: one ``AxApp`` per registered app, each on its own thread
final class LivePlatform: Platform {
    private var apps: [pid_t: LiveApp] = [:]
    /// Registrations in progress. Everyone who asks for the app meanwhile awaits the same task
    private var pendingRegistrations: [pid_t: Task<Void, Never>] = [:]
    private let registrationBackoffs = RegistrationBackoffs()
    private let listingDeadlines = ListingDeadlines(minDeadline: .milliseconds(250), maxDeadline: .seconds(1))
    nonisolated private let terminationMirror = TerminationMirror()
    private let activations = Activations()
    /// The frontmost app's window that ``focusedWindow()`` read on the parking desktop (``FocusedWindowRead/parked(_:)``).
    /// The batch that brings it back gives it the native focus. nil once AX reports a focused window again
    private var parkedFocus: (pid: pid_t, windowId: WindowId)? = nil

    // MARK: Snapshot reads

    /// Every session's snapshot (``updateMonitors(_:)``). It also publishes the monitors for termination
    func monitors() -> [MonitorInfo] {
        let screens = NSScreen.screens
        guard let mainScreen = screens.singleOrNil(where: \.isMainScreen) ?? screens.first else { return [] }
        let mainMonitorHeight = mainScreen.frame.height
        let monitors = screens.enumerated().map {
            $0.element.toMonitorInfo(
                monitorAppKitNsScreenScreensId: $0.offset + 1,
                mainMonitorHeight: mainMonitorHeight,
                isMain: $0.element.isMainScreen,
            )
        }
        if let snapshot = Monitors(monitors) {
            terminationMirror.publish(snapshot)
        }
        return monitors
    }

    /// `monitors()` reads `NSScreen.visibleFrame`, which is slow
    var hasScreens: Bool { !NSScreen.screens.isEmpty }
    func runningApps() -> [AppInfo] { apps.values.map(\.info) }
    func isHidden(_ app: AppInfo) -> Bool { apps[app.pid]?.nsApp.isHidden == true }
    var frontmostAppPid: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var isLeftMouseDown: Bool { isLeftMouseButtonDown }
    /// AppKit's y axis goes up from the main monitor's bottom, AX's goes down from its top
    var mouseLocation: CGPoint { NSEvent.mouseLocation.withYAxisFlipped }
    var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() }
    var counters: [String: Int] { axCallCounts.withLock { $0 } }
    func windowServerParents(_ ids: [WindowId]) -> [WindowId: WindowId] {
        AppBundle.windowServerParents(ids.map(\.raw)).reduce(into: [:]) { $0[WindowId(raw: $1.key)] = WindowId(raw: $1.value) }
    }

    // MARK: Observe reads

    func listWindows(waitingForEveryApp: Bool) async throws(CancellationError) -> [AppWindows] {
        let frontmostAppBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        for (_, app) in apps { // gc dead apps
            try checkCancellation()
            if app.nsApp.isTerminated {
                destroy(app)
            }
        }
        let scanOrder: [pid_t]
        let alive: [pid_t: [UInt32]?]
        do {
            (scanOrder, alive) = try await withThrowingTaskGroup(of: (pid_t, [UInt32]?).self) { group in
                var refreshedPids: Set<pid_t> = []
                var scanOrder: [pid_t] = []
                func refreshTheApp(_ nsApp: NSRunningApplication) {
                    let pid = nsApp.processIdentifier // Free right after activationPolicy, an XPC after a suspension point
                    refreshedPids.insert(pid)
                    scanOrder.append(pid)
                    group.addTask { @Sendable @MainActor [self] in
                        let windowIds = try await listingDeadlines.list(
                            pid,
                            hasDeadline: !waitingForEveryApp,
                            needsRefresh: { [self] ids in apps[pid]?.lastListedWindowIds != Set(ids) },
                        ) {
                            [self] () async throws(CancellationError) -> [UInt32]? in
                            guard let app = try await register(nsApp, pid: pid, isBulkScan: true) else { return [] }
                            return try await aliveWindowIds(app, frontmostAppBundleId: frontmostAppBundleId)
                        }
                        if let windowIds { apps[pid]?.lastListedWindowIds = Set(windowIds) }
                        return (pid, windowIds)
                    }
                }
                for (index, nsApp) in NSWorkspace.shared.runningApplications.enumerated() {
                    // Each activationPolicy read is a launchservicesd XPC, and there are hundreds of apps.
                    // Yield now and then, so that a light session (`Sessions.light`) can cancel this refresh instead of
                    // waiting for the whole loop
                    if index % 16 == 15 { await Task.yield() }
                    try checkCancellation()
                    if nsApp.activationPolicy == .regular {
                        refreshTheApp(nsApp)
                    }
                }
                for (_, app) in apps where !refreshedPids.contains(app.info.pid) {
                    try checkCancellation()
                    // "About this Mac" window, TouchID, and a lot of other utility windows
                    // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                    // apps got focused it will end up in `apps`
                    // Don't re-read activationPolicy: after a yield it can disagree with the scan, and an app that became
                    // regular in between would be refreshed by neither loop
                    refreshTheApp(app.nsApp)
                }
                var result: [pid_t: [UInt32]?] = [:]
                for try await (pid, windowIds) in group {
                    result[pid] = windowIds
                }
                return (scanOrder, result)
            }
        } catch {
            throw CancellationError() // The only error of the reads and of the registration
        }
        var result: [AppWindows] = []
        for pid in scanOrder { // The order of NSWorkspace's apps: a new window's order doesn't depend on the apps' answers
            guard let app = apps[pid], let answer = alive[pid] else { continue } // Not registered, or terminated meanwhile
            guard let rawIds = answer else {
                result.append(.noAnswer(app.info))
                continue
            }
            result.append(.listed(app.info, rawIds.map(WindowId.init(raw:))))
        }
        return result
    }

    /// Longer than an app's busy spell after it opens a window: after cmd-N in SlowApp, busy 800 ms of every 810 ms, a
    /// command waited 742-782 ms for the read, and 500 ms moved the window that had the focus before, 6 times of 6.
    /// Short against a hung app's: a switch away from it took ~3 s. Static: FakePlatform's default, so the tests pin it
    static let focusReadDeadline: Duration = .milliseconds(1500)
    var focusReadDeadline: Duration { Self.focusReadDeadline }

    /// The frontmost app's window on the parking desktop if AX reports no focused window, see
    /// ``AxApp/focusedWindow(isClickActivation:)``
    func focusedWindow() async throws(CancellationError) -> FocusedWindow? {
        guard let nsApp = NSWorkspace.shared.frontmostApplication,
              let app = try await register(nsApp),
              let ax = app.ax
        else { return nil }
        let isClickActivation = activations.isClickActivation(of: app.info.pid)
        guard let read = try await ax.call({ app, _ in app.focusedWindow(isClickActivation: isClickActivation) }) else { return nil }
        switch read {
            case .window(let raw):
                let id = WindowId(raw: raw)
                app.lastNativeFocusedWindowId = id
                parkedFocus = nil
                return FocusedWindow(app: app.info, windowId: id)
            case .parked(let raw):
                let id = WindowId(raw: raw)
                parkedFocus = (app.info.pid, id)
                return FocusedWindow(app: app.info, windowId: id, isParked: true)
        }
    }

    func classify(_ windows: [AppInfo: [WindowId]]) async throws(CancellationError) -> [WindowId: DetectedWindow] {
        if windows.isEmpty { return [:] } // An idle heavy refresh classifies nothing: no window server query
        let levels = await onScreenWindowLevels()
        try checkCancellation()
        var toClassify: [AppInfo: [WindowId]] = [:]
        for (app, ids) in windows {
            // An off-screen window whose kind depends on its level has no kind yet: no AX job for it
            let ids = kindNeedsWindowLevel(app.knownBundleId) ? ids.filter { levels[$0.raw] != nil } : ids
            if !ids.isEmpty { toClassify[app] = ids }
        }
        return try await observe(toClassify) { app in
            let classifier = app.classifier
            return { @Sendable axApp, raws, isAbandoned in
                let activationPolicy = classifier.nsApp.activationPolicy // An XPC: once per app
                return eachUntilAbandoned(raws, isAbandoned) { raw in
                    let level = levels[raw]
                    guard let window = axApp.window(raw),
                          let kind = window.getWindowType(axApp: axApp.element, classifier.appId, activationPolicy, level)
                    else { return nil }
                    return DetectedWindow(kind: kind, rect: axApp.rect(raw), level: level)
                }
            }
        }
    }

    func nativeFacts(_ windows: [AppInfo: [WindowId]]) async throws(CancellationError) -> [WindowId: NativeFacts] {
        guard !windows.isEmpty else { return [:] }
        // The desktop listing excludes minimized windows, and native fullscreen has its own Space.
        let parked = batchSpaces().onParkingSpace
        var result: [WindowId: NativeFacts] = [:]
        var toRead: [AppInfo: [WindowId]] = [:]
        for (app, ids) in windows {
            for id in ids {
                if parked.contains(id) {
                    result[id] = NativeFacts(isFullscreen: false, isMinimized: false)
                } else {
                    toRead[app, default: []].append(id)
                }
            }
        }
        guard !toRead.isEmpty else { return result }
        let read = try await observe(toRead) { _ in
            { @Sendable axApp, raws, isAbandoned in axApp.nativeFacts(raws, isAbandoned) }
        }
        return result.merging(read) { _, new in new }
    }

    func debugInfos(_ windows: [AppInfo: [WindowId]]) async throws(CancellationError) -> [WindowId: WindowDebugInfo] {
        let levels = await onScreenWindowLevels()
        try checkCancellation()
        return try await observe(windows) { app in
            let read = debugInfoRead(app, levels)
            return { @Sendable axApp, raws, isAbandoned in eachUntilAbandoned(raws, isAbandoned) { raw in read(axApp, raw) } }
        }
    }

    func observedRect(_ id: WindowId) async throws(CancellationError) -> Rect? {
        guard let ax = liveApp(of: id)?.ax else { return nil }
        let raw = id.raw
        return try await ax.call { @Sendable app, _ in app.rect(raw) }
    }

    // MARK: Single reads

    func rect(_ id: WindowId) async -> Rect? {
        await read(id) { app, raw in app.rect(raw) }
    }

    func title(_ id: WindowId) async -> String? {
        await read(id) { app, raw in app.window(raw)?.get(Ax.titleAttr) }
    }

    func facts(_ id: WindowId) async -> NativeFactsRead {
        await read(id) { app, raw in app.nativeFacts(of: raw) } ?? .closed
    }

    func kind(_ id: WindowId) async -> AxUiElementWindowType? {
        let level = await onScreenWindowLevels()[id.raw]
        guard let app = liveApp(of: id) else { return nil }
        let classifier = app.classifier
        return await read(id) { @Sendable axApp, raw in
            axApp.window(raw)?.getWindowType(axApp: axApp.element, classifier.appId, classifier.nsApp.activationPolicy, level)
        }
    }

    func windowCount(_ app: AppInfo) async -> Int? {
        guard let ax = apps[app.pid]?.ax else { return nil }
        return await ax.run { $0.element.get(Ax.windowsAttr)?.count }
    }

    func debugInfo(_ id: WindowId) async -> WindowDebugInfo? {
        let levels = await onScreenWindowLevels()
        guard let app = liveApp(of: id), let ax = app.ax else { return nil }
        let read = debugInfoRead(app, levels)
        let raw = id.raw
        return await ax.run { axApp in read(axApp, raw) }
    }

    // MARK: Effects

    /// Two jobs per app, each in the batch's order (the other docs of the sequence link here). The apps run their jobs in
    /// parallel.
    /// 1. The shown job: the app's placements on the shown workspaces, then the native focus if it's of the app's window,
    ///    then a wait of at most 100 ms (`onScreenWaitLimit`, AxApp.swift) until the window server shows the tiles that
    ///    the job unparked. Then it lets the parks go.
    /// 2. The parks job: before its first write, it waits until every app's shown job has let the parks go, at most
    ///    ``parkWaitLimit`` from the post. A window leaves for its corner only once the windows that replace it are on
    ///    screen, see ``ShownJobs``.
    ///
    /// The native focus goes right after the writes. An activation that reaches the app before them keeps its main thread
    /// busy: cmux then takes ~10 ms for the size write and ~30 ms for the position write instead of ~1 ms each, and shows
    /// ~80 ms after the command instead of ~33 ms. Not after the on-screen wait either: the focus would wait for the app's
    /// lag (cmux: ~25 ms). Without a shown job of its app, the focus runs as ``focus(_:)``. If a hung app holds its shown
    /// job, see `NativeFocus.activateIfHung()`
    ///
    /// A placement with no AX work can skip the app queue while it has no pending writes. Its move joins
    /// the same batch, and a standalone focus waits for the returning windows on a background queue.
    /// With Space moves (``batchSpaces()``), the parks on the parking desktop come first, in a job of their own that
    /// doesn't wait. Every Space move of the batch goes to the window server at once, see ``SpaceMoveBatch``: once each
    /// shown job wrote its windows (still on the parking desktop) and each space parks job asked for its moves, at most
    /// ``parkWaitLimit`` from the post. Then the shown jobs wait until the window server shows their windows on the active
    /// desktop before the native focus. A batch without a native focus that brings back the window that ``focusedWindow()``
    /// read on the parking desktop gives it one: its app is active, but focuses none of its windows
    func apply(_ batch: [Placement], focus: WindowId?, trustsLastSeen: Bool) {
        let spaces = batch.isEmpty ? .none : batchSpaces()
        var jobs = PlacementBatch(spaces: spaces, trustsLastSeen: trustsLastSeen)
        for placement in batch {
            guard let ax = liveApp(of: placement.windowId)?.ax else { continue }
            jobs.add(placement, for: ax)
        }
        let nativeFocus = if let focus {
            decideNativeFocus(focus)
        } else {
            parkedFocusToGive(spaces, batch).flatMap { decideNativeFocus($0, raises: true) }
        }
        jobs.post(focus: nativeFocus)
    }

    /// Check the original batch so a direct Space move counts even when the app has no AX job.
    private func parkedFocusToGive(_ spaces: BatchSpaces, _ batch: [Placement]) -> WindowId? {
        guard let (pid, id) = parkedFocus, spaces.onParkingSpace.contains(id),
              batch.contains(where: { $0.windowId == id && $0.parkTarget == nil }),
              liveApp(of: id)?.info.pid == pid
        else { return nil }
        parkedFocus = nil
        return frontmostAppPid == pid ? id : nil
    }

    /// The desktops of a batch (~0.25 ms). `.none` if SkyLight lacks a symbol, or with `Displays have separate Spaces` and
    /// more than one display: no window moves, they park in the corner
    private func batchSpaces() -> BatchSpaces {
        guard let spaces = MacosSpaces.shared, let snapshot = spaces.snapshot() else { return .none }
        let onParkingSpace = snapshot.parking.map { Set(spaces.windows(on: $0).map(WindowId.init(raw:))) } ?? []
        return BatchSpaces(shown: snapshot.shown, parking: snapshot.parking, onParkingSpace: onParkingSpace)
    }

    /// A FIFO read: it sees the window before the session's placements
    func rememberFloatingSize(_ id: WindowId) {
        let raw = id.raw
        liveApp(of: id)?.ax?.post { app in app.rememberFloatingSize(raw) }
    }

    /// Runs even if a placement of the window is posted after it (the layout of the same session)
    func restoreFloatingSize(_ id: WindowId) {
        let raw = id.raw
        liveApp(of: id)?.ax?.postWindowWrite(raw) { app in app.restoreFloatingSize(raw) }
    }

    func focus(_ id: WindowId) {
        decideNativeFocus(id)?.runAlone()
    }

    /// Decides the window's native focus now. nil in `--read-only` mode, or once its app is gone. `raises`: never the fast
    /// path, whose activation alone changes nothing for an app that is active already (``parkedFocus``)
    private func decideNativeFocus(_ id: WindowId, raises: Bool = false) -> NativeFocus? {
        if serverArgs.isReadOnly { return nil }
        // Bump first: a focus posted earlier for another window must not run, even if this window's app is gone
        let generation = nativeFocusGeneration.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
        guard let app = liveApp(of: id) else { return nil }
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        let activatesOnly = !raises && (!NSScreen.screensHaveSeparateSpaces || world.monitors.all.count == 1) &&
            (app.lastNativeFocusedWindowId == id || app.windowsCount == 1)
        let raw = id.raw
        return NativeFocus(app: app, activatesOnly: activatesOnly, generation: generation) { @Sendable [nsApp = app.nsApp] axApp in
            guard takeNativeFocus(generation) else { return }
            // The user activated another app since the parked focus was read (e.g. a second cmd-tab): it would take the
            // activation back
            if raises && !nsApp.isActive { return }
            if activatesOnly { nsApp.activateForNativeFocus() } else { axApp.focus(raw, nsApp) }
        }
    }

    func close(_ id: WindowId) {
        if serverArgs.isReadOnly { return }
        let raw = id.raw
        liveApp(of: id)?.ax?.postWindowWrite(raw) { app in app.close(raw) }
    }

    /// Cancels a pending placement of the window, never the reverse
    func setNative(_ id: WindowId, _ change: NativeChange) {
        let raw = id.raw
        liveApp(of: id)?.ax?.postWindowWrite(raw) { app in
            switch change {
                case .fullscreen(let value): app.window(raw)?.set(Ax.isFullscreenAttr, value)
                case .minimized(let value): app.window(raw)?.set(Ax.minimizedAttr, value)
            }
        }
    }

    func unhideApp(_ app: AppInfo) {
        apps[app.pid]?.nsApp.unhide()
    }

    func quit(_ app: AppInfo) -> Bool {
        apps[app.pid]?.nsApp.terminate() == true
    }

    func warpMouse(to point: CGPoint) -> Bool {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    func launch(_ executable: String, _ arguments: [String], environment: [String: String]) -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment
        return (try? process.run()) != nil
    }

    // MARK: Termination

    /// The AX restore first: on main, it waits for each app's pending jobs, so that no park moves a window to the parking
    /// desktop after the windows came back
    nonisolated func restoreForTermination() {
        terminationMirror.restoreWindows()
        MacosSpaces.shared?.bringBackParkedWindows(timeout: .milliseconds(300))
    }

    // MARK: The registry

    /// The app of a registered window
    private func liveApp(of id: WindowId) -> LiveApp? {
        world.windows[id].flatMap { apps[$0.app.pid] }
    }

    /// - `isBulkScan`: the refresh's scan of all apps. It skips an app whose registration failed recently (RB-113). A
    ///   single lookup (the frontmost app) always tries again: a just-launched app's focused window must not read as nil
    private func register(_ nsApp: NSRunningApplication, pid: pid_t? = nil, isBulkScan: Bool = false) async throws(CancellationError) -> LiveApp? {
        let pid = pid ?? nsApp.processIdentifier
        // Look up first (saves a bundleIdentifier XPC): the lock screen and AeroSpace itself are never registered
        if let existing = apps[pid] { return existing }
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        try checkCancellation()
        guard let registration = pendingRegistrations[pid] ?? startRegistration(nsApp, pid, isBulkScan) else { return nil }
        await registration.value // Not abandonable: it waits for the app's subscription
        try checkCancellation()
        return apps[pid]
    }

    /// nil for the bulk scan while a failed registration of the app backs off (RB-113)
    private func startRegistration(_ nsApp: NSRunningApplication, _ pid: pid_t, _ isBulkScan: Bool) -> Task<Void, Never>? {
        if isBulkScan && registrationBackoffs.isBackingOff(pid) { return nil }
        let threadName = "AxAppThread \(nsApp.idForDebug)"
        let registration = Task.startUnstructured { @MainActor [self] in
            let ax = AxApp(pid: pid, threadName: threadName)
            let isSubscribed = await ax.subscribe()
            pendingRegistrations[pid] = nil
            if isSubscribed {
                registrationBackoffs.forget(pid)
                apps[pid] = LiveApp(nsApp, ax)
                terminationMirror.register(ax)
            } else { // `ax` deinits: its thread exits
                registrationBackoffs.failed(pid)
            }
        }
        pendingRegistrations[pid] = registration
        return registration
    }

    /// nil if the app didn't answer
    private func aliveWindowIds(_ app: LiveApp, frontmostAppBundleId: String?) async throws(CancellationError) -> [UInt32]? {
        if app.nsApp.isTerminated {
            destroy(app)
            return []
        }
        guard let ax = app.ax else { return [] }
        // Don't pile another listing behind an abandoned in-flight AX call (e.g. an App-Napped app taking 1.5 s)
        if ax.skipIfListing() { return nil }
        let isLockScreen = frontmostAppBundleId == lockScreenAppBundleId
        let alive = try await ax.call { @Sendable app, isAbandoned in app.refreshWindows(isLockScreen: isLockScreen, isAbandoned) }
        if let alive { app.windowsCount = alive.count }
        return alive
    }

    private func destroy(_ app: LiveApp) {
        let pid = app.info.pid
        apps.removeValue(forKey: pid)
        terminationMirror.unregister(pid)
        app.ax = nil
    }

    /// An observe read: one abandonable call per app (see ``AxApp/call(_:)``), the apps in parallel. `read` makes the body for
    /// an app's windows on main; the body runs on the app's thread and stops between windows once the call is abandoned. A
    /// window whose app is gone, or that the body skips, is missing from the result. The caller tells each window's app: a
    /// window that isn't registered yet has no other route to it
    private func observe<T: Sendable>(
        _ windows: [AppInfo: [WindowId]],
        _ read: (LiveApp) -> ObserveBody<T>,
    ) async throws(CancellationError) -> [WindowId: T] {
        var calls: [(AxApp, [UInt32], ObserveBody<T>)] = []
        for (app, ids) in windows {
            guard let app = apps[app.pid], let ax = app.ax else { continue }
            calls.append((ax, ids.map(\.raw), read(app)))
        }
        do {
            return try await withThrowingTaskGroup(of: [(UInt32, T)].self) { group in
                for (ax, raws, body) in calls {
                    group.addTask { @Sendable in try await ax.call { @Sendable app, isAbandoned in body(app, raws, isAbandoned) } }
                }
                var result: [WindowId: T] = [:]
                for try await pairs in group {
                    for (raw, value) in pairs { result[WindowId(raw: raw)] = value }
                }
                return result
            }
        } catch {
            throw CancellationError() // The only error of the reads
        }
    }

    /// The dump of a window for `debug-windows`: what main knows about the app, captured for the app's thread
    private func debugInfoRead(_ app: LiveApp, _ levels: [UInt32: MacOsWindowLevel]) -> @Sendable (isolated AxApp, UInt32) -> WindowDebugInfo? {
        let nsApp = app.nsApp
        let appInfoDic: [String: Any] = nsApp.bundleURL.flatMap { Bundle(url: $0) }?.infoDictionary ?? [:]
        let appVersionShort = appInfoDic["CFBundleShortVersionString"] as? String
        let appVersion = appInfoDic["CFBundleVersion"] as? String
        let execUrl = nsApp.executableURL?.description
        let bundleUrl = nsApp.bundleURL?.description
        let classifier = app.classifier
        return { @Sendable axApp, raw in
            guard let window = axApp.window(raw) else { return nil }
            let windowLevel = levels[raw]
            let activationPolicy = classifier.nsApp.activationPolicy // An XPC
            return WindowDebugInfo(
                axWindow: dumpAxRecursive(window, .window),
                axApp: dumpAxRecursive(axApp.element, .app),
                windowLevel: windowLevel,
                appVersionShort: appVersionShort,
                appVersion: appVersion,
                activationPolicy: activationPolicy.prettyDescription,
                execUrl: execUrl,
                bundleUrl: bundleUrl,
                isDialog: try? window.isDialogHeuristic(classifier.appId),
                isWindow: try? window.isWindowHeuristic(axApp: axApp.element, classifier.appId, activationPolicy, windowLevel),
            )
        }
    }

    /// A read of the window's app that waits for it, see ``AxApp/run(_:)``. nil if the app is gone
    private func read<T: Sendable>(_ id: WindowId, _ body: @escaping @Sendable (isolated AxApp, UInt32) -> T?) async -> T? {
        guard let ax = liveApp(of: id)?.ax else { return nil }
        let raw = id.raw
        return await ax.run { app in body(app, raw) }
    }
}

/// The body of an observe read on the app's thread: the values of the windows, until `isAbandoned`
private typealias ObserveBody<T> = @Sendable (isolated AxApp, _ windows: [UInt32], _ isAbandoned: () -> Bool) -> [(UInt32, T)]

/// The values of the windows that `read` returns one for, until the call is abandoned (at cancellation or termination): a
/// batch doesn't keep a busy app's thread
nonisolated private func eachUntilAbandoned<T>(_ raws: [UInt32], _ isAbandoned: () -> Bool, _ read: (UInt32) -> T?) -> [(UInt32, T)] {
    var result: [(UInt32, T)] = []
    for raw in raws {
        if isAbandoned() { break }
        if let value = read(raw) { result.append((raw, value)) }
    }
    return result
}

/// The latest-wins slot of a native focus that runs on its app's thread: a newer focus request makes a pending one stale
nonisolated private let nativeFocusGeneration: Atomic<UInt64> = Atomic(0)

/// The once-flag of a native focus: true for its first taker (its shown job or main's fallback) while it's the latest
nonisolated private func takeNativeFocus(_ generation: UInt64) -> Bool {
    nativeFocusGeneration.compareExchange(expected: generation, desired: generation &+ 1, ordering: .sequentiallyConsistent).exchanged
}

/// Where a batch's native focus runs (``LivePlatform/apply(_:focus:trustsLastSeen:)``)
nonisolated enum NativeFocusRoute: Equatable {
    /// In the shown job of its app, right after the writes
    case shownJob(of: pid_t)
    /// Without a shown job of its app (e.g. focus follows mouse lays out nothing): as ``LivePlatform/focus(_:)``
    case alone

    init(focusedApp: pid_t, shownApps: some Collection<pid_t>) {
        self = shownApps.contains(focusedApp) ? .shownJob(of: focusedApp) : .alone
    }
}

/// A native focus that main decided, see ``LivePlatform/apply(_:focus:trustsLastSeen:)``
private struct NativeFocus {
    let app: LiveApp
    /// The fast path (#101): the activation alone focuses the window, with no AX call
    let activatesOnly: Bool
    let generation: UInt64
    /// On the app's thread, in its shown job or posted alone
    let run: @Sendable (isolated AxApp) -> Void

    /// Without a shown job, activate immediately or wait off main for the returning windows.
    func runAlone(after moves: SpaceMoveBatch? = nil, returning: [SpaceMove] = []) {
        let giveFocus = { @Sendable [nsApp = app.nsApp, ax = app.ax, activatesOnly, generation, run] in
            if activatesOnly {
                if takeNativeFocus(generation) { nsApp.activateForNativeFocus() }
            } else {
                ax?.post(run)
            }
        }
        guard let moves, !returning.isEmpty else { return giveFocus() }
        DispatchQueue.global(qos: .userInteractive).async {
            moves.waitForArrival(returning)
            giveFocus()
        }
    }

    /// In its app's shown job, which a hung app may hold up to the AX timeout while the keys go to the previous app, whose
    /// windows park: the fast path activates the app from main after ``hungAppActivationDelay``, unless the job ran the
    /// focus first. The slow path waits for the job, as at r4.2
    func activateIfHung() {
        guard activatesOnly else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + hungAppActivationDelay) { [nsApp = app.nsApp, generation] in
            if takeNativeFocus(generation) { nsApp.activateForNativeFocus() }
        }
    }
}

/// How long the parks of a batch wait for the apps that show windows, from the batch's post: a slow or hung app doesn't
/// hold the other apps' windows in place for long. A parks job holds its app's thread while it waits, so the limit stays
/// - below the listing deadlines' 250 ms minimum (``ListingDeadlines``): the parking apps' listings of the refresh after a
///   switch queue behind it, and a missed one costs another refresh;
/// - well below termination's 2 s per AX call (RB-76): the restore job queues behind a waiting parks job once;
/// - at or above the shown jobs' 100 ms wait for the window server (`onScreenWaitLimit`, AxApp.swift), which this deadline
///   cuts short: no park waits for it then
nonisolated private let parkWaitLimit: DispatchTimeInterval = .milliseconds(200)

/// How long a native focus waits in its app's shown job before main activates the app (``NativeFocus/activateIfHung()``).
/// Longer than a slow app's shown job: an activation that reaches a busy app before its writes can cost it one more busy
/// period before the window moves. With the parks' 200 ms instead, an app busy 400 ms of every 410 ms showed its window
/// at ~790 ms instead of ~400 ms, and the desktop for ~570 ms instead of ~180 ms
nonisolated private let hungAppActivationDelay: DispatchTimeInterval = .seconds(1)

/// Keep the per-app AX queues separate from Space moves, which preserve the layout's order across apps.
private struct PlacementBatch {
    let spaces: BatchSpaces
    let trustsLastSeen: Bool
    private var apps: [pid_t: AppPlacements] = [:]
    private var directMoves: [SpaceMove] = []

    init(spaces: BatchSpaces, trustsLastSeen: Bool) {
        self.spaces = spaces
        self.trustsLastSeen = trustsLastSeen
    }

    mutating func add(_ placement: Placement, for ax: AxApp) {
        let plan = ax.placements.plan(for: placement, trustsLastSeen: trustsLastSeen, spaces: spaces)
        switch plan {
            case .noop: return
            case .moveToSpace(let target, let parks, let rememberSize):
                let id = placement.windowId.raw
                guard MacosSpaces.shared?.space(of: id) != nil else {
                    // A window on every Space can only park in a corner.
                    if var corner = placement.parkTarget {
                        corner.onMacosSpace = false
                        apps[ax.pid, default: AppPlacements(ax: ax)].corners.append(.park(placement.windowId, corner))
                    }
                    return
                }
                if let move = ax.placements.beginSpaceMove(id, pid: ax.pid, to: target, parks: parks) {
                    directMoves.append(move)
                    if !parks { apps[ax.pid, default: AppPlacements(ax: ax)].broughtBack.append(move) }
                    if rememberSize { ax.post { $0.rememberFloatingSize(id) } }
                    return
                }
            case .accessibility: break
        }
        apps[ax.pid, default: AppPlacements(ax: ax)].enqueue(placement, spaces: spaces)
    }

    func post(focus: NativeFocus?) {
        let shownJobs = ShownJobs(deadline: .now() + parkWaitLimit)
        let shownApps = apps.values.filter { !$0.shown.isEmpty }
        let route = focus.map { NativeFocusRoute(focusedApp: $0.app.info.pid, shownApps: shownApps.map { $0.ax.pid }) }
        let moves = prepareMoves(shownCount: shownApps.count, deadline: shownJobs.deadline)
        for app in shownApps {
            let jobFocus = route == .shownJob(of: app.ax.pid) ? focus?.run : nil
            let job = PlacementJob.shown(shownJobs, focus: jobFocus, moves: moves, extraBroughtBack: app.broughtBack)
            app.ax.postPlacements(app.shown, job, trustsLastSeen: trustsLastSeen, spaces: spaces)
        }
        if !directMoves.isEmpty { moves?.ready() }
        // Every shown job must enter the group before any corner park can wait on it.
        for app in apps.values where !app.corners.isEmpty {
            app.ax.postPlacements(app.corners, .parks(waitingFor: shownJobs), trustsLastSeen: trustsLastSeen, spaces: spaces)
        }
        guard let focus, let route else { return }
        switch route {
            case .shownJob: focus.activateIfHung()
            case .alone: focus.runAlone(after: moves, returning: apps[focus.app.info.pid]?.broughtBack ?? [])
        }
    }

    private func prepareMoves(shownCount: Int, deadline: DispatchTime) -> SpaceMoveBatch? {
        guard spaces.shown != nil || spaces.parking != nil else { return nil }
        let parkingApps = apps.values.filter { !$0.spaceParks.isEmpty }
        let jobs = shownCount + parkingApps.count + (directMoves.isEmpty ? 0 : 1)
        guard jobs > 0 else { return nil }
        let moves = SpaceMoveBatch(jobs: jobs, deadline: deadline)
        for move in directMoves { moves.move(move) }
        for app in parkingApps {
            app.ax.postPlacements(app.spaceParks, .spaceParks(moves), trustsLastSeen: trustsLastSeen, spaces: spaces)
        }
        return moves
    }
}

private struct AppPlacements {
    let ax: AxApp
    var shown: [Placement] = []
    var spaceParks: [Placement] = []
    var corners: [Placement] = []
    var broughtBack: [SpaceMove] = []

    mutating func enqueue(_ placement: Placement, spaces: BatchSpaces) {
        if let park = placement.parkTarget {
            if park.onMacosSpace && spaces.parking != nil || spaces.onParkingSpace.contains(placement.windowId) {
                spaceParks.append(placement)
            } else {
                corners.append(placement)
            }
        } else {
            shown.append(placement)
        }
    }
}

/// A registered app, main's side. Its AX state and calls live in ``AxApp``, on the app's own thread
private final class LiveApp {
    let info: AppInfo
    let nsApp: NSRunningApplication
    /// nil once the app is destroyed: later calls do nothing. The actor then deinits on its thread after its last job
    var ax: AxApp?
    /// Main's mirror for the native focus fast path (#101), updated by each refresh
    var windowsCount = 0
    var lastNativeFocusedWindowId: WindowId? = nil
    /// The window ids of the app's last accepted listing, so an unchanged late listing doesn't retrigger `.lateListing`
    var lastListedWindowIds: Set<UInt32>? = nil

    init(_ nsApp: NSRunningApplication, _ ax: AxApp) {
        self.nsApp = nsApp
        self.ax = ax
        info = AppInfo(
            pid: nsApp.processIdentifier,
            bundleId: nsApp.bundleIdentifier,
            name: nsApp.localizedName,
            execPath: nsApp.executableURL?.path,
            bundlePath: nsApp.bundleURL?.path,
        )
    }

    /// What the window classifier needs from main, captured for the app's thread
    var classifier: WindowClassifier { WindowClassifier(appId: info.knownBundleId, nsApp: nsApp) }
}

nonisolated private struct WindowClassifier: Sendable {
    let appId: KnownBundleId?
    /// Its activationPolicy is an XPC: read it on the app's thread
    let nsApp: NSRunningApplication
}

/// The level of every on-screen window: one query per classification. An off-screen window (minimized, of a hidden app, on
/// another Space) is missing: its level is unknown (RB-35, RB-85)
@concurrent
private nonisolated func onScreenWindowLevels() async -> [UInt32: MacOsWindowLevel] {
    let options = CGWindowListOption(arrayLiteral: .excludeDesktopElements, .optionOnScreenOnly)
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [NSDictionary] else { return [:] }
    var result: [UInt32: MacOsWindowLevel] = [:]
    for window in windows {
        guard let layer = (window[kCGWindowLayer] as? NSNumber)?.intValue,
              let windowId = (window[kCGWindowNumber] as? NSNumber)?.uint32Value
        else { continue }
        result[windowId] = .new(windowLevel: layer)
    }
    return result
}

// Note to myself: Don't use NSScreen.main, it's garbage
// 1. The name is misleading, it's supposed to be called "focusedScreen"
// 2. It's inaccurate because NSScreen.main doesn't work correctly from NSWorkspace.didActivateApplicationNotification &
//    kAXFocusedWindowChangedNotification callbacks.
extension NSScreen {
    /// ``frame`` and ``visibleFrame`` are crazy: (0, 0) is the main screen's bottom left corner, and the positive
    /// y-axis goes up. ``MonitorInfo`` normalizes them to AX's coordinates: (0, 0) is the main screen's top left corner,
    /// and the positive y-axis goes down
    fileprivate func toMonitorInfo(monitorAppKitNsScreenScreensId: Int, mainMonitorHeight: CGFloat, isMain: Bool) -> MonitorInfo {
        MonitorInfo(
            monitorAppKitNsScreenScreensId: monitorAppKitNsScreenScreensId,
            name: localizedName,
            rect: frame.monitorFrameNormalized(mainMonitorHeight: mainMonitorHeight),
            visibleRect: visibleFrame.monitorFrameNormalized(mainMonitorHeight: mainMonitorHeight),
            isMain: isMain,
        )
    }

    fileprivate var isMainScreen: Bool {
        frame.minX == 0 && frame.minY == 0
    }
}
