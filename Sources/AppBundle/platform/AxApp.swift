import AppKit
import Common
import Synchronization

/// One app's AX state, isolated to the app's own thread (``AxThreadExecutor``). Every AX call of the app and every
/// notification of its observers runs there, so a hung app blocks only its own thread, with one bounded exception: a
/// layout's parks wait for every app's shown placements before they move a window, until ``ShownJobs/deadline``.
/// ``LivePlatform`` keeps one per app.
/// - Reads are isolated synchronous methods. LivePlatform awaits them (`run`), or makes them abandonable (`call`).
/// - Writes are `post`s: FIFO and never awaited. Each closure that runs here is `@Sendable` with an `isolated AxApp`
///   parameter: a closure that inherits `@MainActor` traps on this thread.
/// - No `await` in its methods: later posts would run in the middle, out of order. No `Task`: it would run off this
///   thread. Nothing spins the run loop: an observer callback would enter the actor in the middle of a method.
actor AxApp {
    nonisolated let pid: pid_t
    nonisolated let placements = WindowPlacements()
    /// A cancelled caller can return while the app's thread is still inside an AX listing.
    private nonisolated let listing = Mutex<ListingState>(.idle)
    private let executor: AxThreadExecutor
    /// Creating it makes no AX call
    let element: AXUIElement
    private var subscription: AxSubscription? = nil
    private var windows: [UInt32: AxWindow] = [:]

    nonisolated func skipIfListing() -> Bool {
        listing.withLock { $0.skipIfRunning() }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe executor.asUnownedSerialExecutor() }

    /// Starts the app's thread. Subscribe before use
    init(pid: pid_t, threadName: String) {
        self.pid = pid
        self.executor = AxThreadExecutor(threadName: threadName)
        self.element = AXUIElementCreateApplication(pid)
    }

    /// Runs on the app's thread once the last reference is gone. Pending posts retain the actor, so they all ran before.
    /// Destroys the AX objects in today's order (9c5fa1aa, dd6b927a): the app's subscription, the windows with theirs,
    /// then (with the actor's storage) the app element
    isolated deinit {
        subscription = nil
        windows = [:]
        executor.shutdown() // Only here: a job enqueued after it would never run
    }

    // MARK: Calls from the main actor

    /// FIFO with every other post and awaited call. For writes: the caller never waits
    nonisolated func post(_ body: @escaping @Sendable (isolated AxApp) -> Void) {
        executor.enqueueRaw { @Sendable [self] in
            self.assumeIsolated { body($0) }
        }
    }

    /// An awaited read that waits for the app, however long it takes. nil without running `body` once termination
    /// started: the restore job waits behind it
    func run<T: Sendable>(_ body: @Sendable (isolated AxApp) -> T?) -> T? {
        if isTerminatingNow() { return nil }
        return body(self)
    }

    /// An awaited read that the caller can abandon, so that a hung app can't hold a refresh. On cancellation it
    /// throws right away. The body is skipped if it hasn't started yet; otherwise it runs to the end here and its result
    /// is dropped. The body can poll `isAbandoned` to stop early, but must then leave the actor's state unchanged.
    /// Termination abandons it too: the restore job waits behind it
    nonisolated func call<T: Sendable>(
        _ body: @escaping @Sendable (isolated AxApp, _ isAbandoned: () -> Bool) -> T,
    ) async throws(CancellationError) -> T {
        try checkCancellation()
        let outcome: FirstOutcome<Result<T, CancellationError>> = FirstOutcome()
        post { app in
            if outcome.isResolved { return } // Cancelled before the body started: skip the AX calls
            if isTerminatingNow() {
                outcome.resolve(.failure(CancellationError()))
            } else {
                let value = body(app) { outcome.isResolved || isTerminatingNow() }
                outcome.resolve(isTerminatingNow() ? .failure(CancellationError()) : .success(value))
            }
        }
        return try await outcome.wait(onCancel: .failure(CancellationError())).get()
    }

    /// For termination, which can't await: posts `body` and waits at most `timeout` for it. false if it timed out (RB-76).
    /// Not on the app's own thread: the job would wait behind the caller
    nonisolated func postAndWait(timeout: DispatchTimeInterval, _ body: @escaping @Sendable (isolated AxApp) -> Void) -> Bool {
        let isDone = DispatchSemaphore(value: 0)
        post { app in
            body(app)
            isDone.signal()
        }
        return isDone.wait(timeout: .now() + timeout) == .success
    }

    nonisolated var isCurrentThread: Bool { executor.isCurrentThread }

    /// Posts a write of one window that runs even if a newer write of the window is posted: an attribute write, a close or
    /// ``restoreFloatingSize(_:)``. It makes the window's pending placements stale (latest wins, 0f1b849d): such a write
    /// cancels a pending placement, never the reverse
    nonisolated func postWindowWrite(_ windowId: UInt32, _ body: @escaping @Sendable (isolated AxApp) -> Void) {
        let generation = placements.beginAxWrite(windowId)
        post { app in
            body(app)
            app.placements.endAxWrite(windowId, generation)
        }
    }

    /// Posts one job for the app's placements of a batch, in the batch's order. Each placement is its window's latest
    /// write until a newer write of the window is posted (as ``postWindowWrite(_:_:)``), and it stops, also between its AX
    /// calls, once it's stale or termination starts. The batch's jobs wait for each other, see ``ShownJobs``
    nonisolated func postPlacements(_ placements: [Placement], _ job: PlacementJob, trustsLastSeen: Bool, spaces: BatchSpaces) {
        let generations = placements.map { self.placements.beginAxWrite($0.windowId.raw) }
        if case .shown(let shownJobs, _, _, _) = job {
            shownJobs.posted()
        }
        post { app in app.place(placements, generations, job, trustsLastSeen: trustsLastSeen, spaces: spaces) }
    }

    // MARK: Isolated: AX calls

    /// Registration keeps the app iff this succeeds
    func subscribe() -> Bool {
        subscription = AxSubscription.subscribe(element, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification], self)
        return subscription != nil
    }

    func window(_ windowId: UInt32) -> AXUIElement? { windows[windowId]?.ax }

    var windowIds: [UInt32] { Array(windows.keys) }

    /// The refresh's read: drops the dead windows, registers the new ones, returns the ids of the alive ones in the app's
    /// order (then the alive ones it didn't list). nil if the app didn't answer (the AX timeout of a hung app): then nothing
    /// changes. Commits nothing if the caller abandons it (the result is dropped then)
    func refreshWindows(isLockScreen: Bool, _ isAbandoned: () -> Bool) -> [UInt32]? {
        listing.withLock { $0 = .running }
        let known = windows
        let (error, elements) = element.getWithError(Ax.windowElementsAttr)
        let rawElements = elements ?? []
        defer {
            // Retire the listing and consume any skipped request together, even if cancellation arrived
            // during the last AX call. Compare with the windows from before this listing.
            if listing.withLock({ $0.finish() }), error != .cannotComplete,
               listingChanged(rawElements, since: known, isLockScreen: isLockScreen)
            {
                Task.startUnstructured { @MainActor in world.sessions.scheduleHeavy(.lateListing) }
            }
        }
        if error == .cannotComplete { return nil }
        if isAbandoned() { return [] }
        let listed: [WindowIdAndAxUiElement] = rawElements.compactMap { ax in windowId(of: ax).map { ($0, ax) } }
        var alive = windows
        // Second line of defence against lock screen (964e5b11). See the first line of defence: closedWindowsCache
        // Second and third lines of defence are technically needed only to avoid potential flickering
        if !isLockScreen {
            var isBusy = false
            // A window that a park moved to the parking desktop isn't listed: the window server tells that it's alive
            let spaces = MacosSpaces.shared
            for (id, window) in alive {
                if isAbandoned() { return [] }
                // Liveness via _AXUIElementGetWindow, not the unreliable kAXUIElementDestroyedNotification (405dec8b).
                // A listed (CFEqual) element is alive: the app has just listed it
                if isBusy || listed.contains(where: { $0.ax == window.ax }) || spaces?.isParked(id) == true { continue }
                let (error, windowId) = window.ax.containingWindowIdWithError()
                // A timeout is no evidence that the window is gone, and the next call would wait as long
                if error == .cannotComplete {
                    isBusy = true
                } else if windowId == nil {
                    alive[id] = nil
                }
            }
        }
        var order: [UInt32] = []
        var newPlacements: [UInt32: PlacementState] = [:]
        for (id, ax) in listed {
            if isAbandoned() { return [] }
            if alive[id] == nil {
                guard let (window, state) = registerWindow(ax) else { continue }
                alive[id] = window
                newPlacements[id] = state
            }
            if !order.contains(id) { order.append(id) }
        }
        if isAbandoned() { return [] }
        windows = alive // The dropped windows (and their subscriptions) are released here, on this thread (9c5fa1aa)
        for id in known.keys where alive[id] == nil { placements.remove(id) }
        for (id, state) in newPlacements { placements[id] = state }
        let listedIds = Set(order)
        return order + alive.keys.filter { !listedIds.contains($0) }.sorted()
    }

    /// Compare AX identities without asking the app again. A parked window can be alive but absent from AXWindows.
    private func listingChanged(_ elements: [AXUIElement], since known: [UInt32: AxWindow], isLockScreen: Bool) -> Bool {
        if elements.contains(where: { ax in !known.values.contains { $0.ax == ax } }) { return true }
        return !isLockScreen && known.contains { id, window in
            !elements.contains { $0 == window.ax } && MacosSpaces.shared?.isParked(id) != true
        }
    }

    /// The app's focused window. An app that activates while its windows are all on the parking desktop (cmd-tab, a click
    /// on its Dock icon) focuses none of them: AX reports no focused window, and Finder reports its desktop. Its focused
    /// window is then its front window there, as if they had parked in a corner: the window that it focused last. But
    /// Finder's desktop is its focus after a click on it (`isClickActivation`). It may also focus one of them as it
    /// activates (e.g. System Settings, the sheet in front of its window), until macOS takes the focus away from a window
    /// on another desktop: that window is `.parked` too. A `.parked` focus is the window that a sheet belongs to, not the
    /// sheet. nil after an AX timeout: it tells nothing
    func focusedWindow(isClickActivation: Bool) -> FocusedWindowRead? {
        let (error, focused) = element.getWithError(Ax.focusedWindowElementAttr)
        if let focused, let windowId = windowId(of: focused) {
            if windows[windowId] == nil {
                guard let (window, state) = registerWindow(focused) else { return nil }
                windows[windowId] = window
                placements[windowId] = state
            }
            let isAway = MacosSpaces.shared?.isAway(windowId, amongParked: windows.keys) == true
            return isAway ? .parked(topLevelWindow(windowId)) : .window(windowId)
        }
        if error == .cannotComplete || focused != nil && isClickActivation { return nil }
        return MacosSpaces.shared?.frontParkedWindow(among: windows.keys).map { .parked(topLevelWindow($0)) }
    }

    /// The app's window that a window belongs to through its window server parents (a sheet's window), or the window
    private func topLevelWindow(_ windowId: UInt32) -> UInt32 {
        var windowId = windowId
        for _ in 0 ..< 8 { // The bound guards against a cycle
            guard let parent = windowServerParents([windowId])[windowId], windows[parent] != nil else { break }
            windowId = parent
        }
        return windowId
    }

    /// The id of a window element that the app listed or focused. A registered window's element is CFEqual to it (pid and
    /// token, compared without IPC), so only a new element costs an `_AXUIElementGetWindow`, which asks the app. An element
    /// keeps its id while it's registered. nil: not a window (e.g. Finder's desktop)
    private func windowId(of ax: AXUIElement) -> UInt32? {
        windows.first { $0.value.ax == ax }?.key ?? ax.containingWindowId()
    }

    /// The window's next `.frame` placement trusts what it found, see ``PlacementState/recordRead(_:)``
    func rect(_ windowId: UInt32) -> Rect? {
        guard let ax = windows[windowId]?.ax else { return nil }
        let rect = axRect(ax)
        placements.recordRead(windowId, rect)
        return rect
    }

    /// The native states of the windows that are registered. It stops after an AX timeout: the app is busy, each further
    /// read would wait as long, and a timed-out read tells nothing. The windows from there are missing, and so
    /// is a window whose read failed otherwise (e.g. it closed after the listing): a failed read tells nothing either
    func nativeFacts(_ windowIds: [UInt32], _ isAbandoned: () -> Bool) -> [(UInt32, NativeFacts)] {
        var result: [(UInt32, NativeFacts)] = []
        loop: for windowId in windowIds {
            if isAbandoned() { break }
            switch nativeFacts(of: windowId) {
                case .facts(let facts): result.append((windowId, facts))
                case .closed: continue
                case .noAnswer: break loop
            }
        }
        return result
    }

    /// The native states of one window that is registered
    func nativeFacts(of windowId: UInt32) -> NativeFactsRead {
        guard let window = windows[windowId]?.ax else { return .closed }
        // One IPC instead of two. A failed attribute comes back as an AXValue error, which the getters map to nil
        // like a failed get
        let (error, values) = window.getMultiple([Ax.isFullscreenAttr.key, Ax.minimizedAttr.key])
        if error == .cannotComplete { return .noAnswer }
        if error == .invalidUIElement { return .closed }
        let isFullscreen: Bool
        let isMinimized: Bool
        if error == .success, let values, values.count == 2 {
            isFullscreen = Ax.isFullscreenAttr.getter(values[0]) == true
            isMinimized = Ax.minimizedAttr.getter(values[1]) == true
        } else { // An app that can't answer both at once: one read per attribute
            let fullscreenRead = window.getWithError(Ax.isFullscreenAttr)
            if fullscreenRead.error == .cannotComplete { return .noAnswer }
            guard let fullscreen = fact(fullscreenRead) else { return .closed }
            let minimizedRead = window.getWithError(Ax.minimizedAttr)
            if minimizedRead.error == .cannotComplete { return .noAnswer }
            guard let minimized = fact(minimizedRead) else { return .closed }
            (isFullscreen, isMinimized) = (fullscreen, minimized)
        }
        return .facts(NativeFacts(isFullscreen: isFullscreen, isMinimized: !isFullscreen && isMinimized))
    }

    /// Runs a job of ``postPlacements(_:_:trustsLastSeen:spaces:)``, in the order that
    /// ``LivePlatform/apply(_:focus:trustsLastSeen:)`` states. A shown job turns the animations back on only after it lets
    /// the parks go: the parks don't wait for that, and a move that the app makes late is still a jump
    private func place(_ placements: [Placement], _ generations: [UInt64], _ job: PlacementJob, trustsLastSeen: Bool, spaces: BatchSpaces) {
        let beforeFirstWrite: (() -> Void)? = if case .parks(let shownJobs) = job { shownJobs.wait } else { nil }
        let moves: SpaceMoveBatch? = switch job {
            case .shown(_, _, let moves, _): moves
            case .spaceParks(let moves): moves
            case .parks: nil // After the shown jobs: the batch's moves went
        }
        let animations = AnimationsOff(element, beforeFirstWrite: beforeFirstWrite)
        var unparkedTiles: [UnparkedTile] = []
        var broughtBack: [SpaceMove] = []
        for (placement, generation) in zip(placements, generations) {
            let windowId = placement.windowId.raw
            guard let registered = windows[windowId], var state = self.placements[windowId] else { continue }
            let isCurrent = { @Sendable [self] in self.placements.isCurrent(windowId, generation) }
            let window = AxPlacementWindow(
                windowId: windowId, pid: pid, ax: registered.ax, animations: animations, moves: moves, isCurrentNow: isCurrent,
            )
            // A tile whose park wrote its corner's x. That x, not a window server call: one here would delay the write
            // (p99 4 ms, up to 36 ms during a switch)
            let cornerX: CGFloat? = if case .frame = placement { state.cornerX } else { nil }
            state.apply(placement, to: window, trustsLastSeen: trustsLastSeen, spaces: spaces)
            self.placements[windowId] = state
            if let cornerX, window.didWritePosition {
                unparkedTiles.append(UnparkedTile(windowId: windowId, cornerX: cornerX, isCurrent: isCurrent))
            }
            if let space = window.didMoveBackTo {
                broughtBack.append(SpaceMove(windowId: windowId, pid: pid, space: space, isCurrent: isCurrent))
            }
        }
        moves?.ready()
        if case .shown(let shownJobs, let focus, _, let extraBroughtBack) = job {
            moves?.waitForArrival(broughtBack + extraBroughtBack)
            focus?(self)
            waitUntilOnScreen(unparkedTiles, until: min(.now() + onScreenWaitLimit, shownJobs.deadline))
            shownJobs.ended()
        }
        animations.restore()
        for (placement, generation) in zip(placements, generations) {
            self.placements.endAxWrite(placement.windowId.raw, generation)
        }
    }

    /// `layout tiling`, `enable on`, and fast space parks of floating windows: the size of the window now is its floating size
    func rememberFloatingSize(_ windowId: UInt32) {
        guard let ax = windows[windowId]?.ax, !isTerminatingNow(), let size = axRect(ax)?.size else { return }
        placements.recordFloatingSize(windowId, size)
    }

    /// `layout floating`, see ``PlacementState/restoreFloatingSize(to:)``
    func restoreFloatingSize(_ windowId: UInt32) {
        guard let ax = windows[windowId]?.ax, let state = placements[windowId] else { return }
        let animations = AnimationsOff(element)
        defer { animations.restore() }
        let window = AxPlacementWindow(windowId: windowId, pid: pid, ax: ax, animations: animations) { @Sendable in !isTerminatingNow() }
        state.restoreFloatingSize(to: window)
    }

    /// Termination: moves the window to the frame that `monitors` computes from its current rect and last floating size
    func restore(_ windowId: UInt32, _ monitors: TerminationMonitors) {
        guard let registered = windows[windowId] else { return }
        let lastFloatingSize = placements[windowId]?.lastFloatingSize
        let animations = AnimationsOff(element)
        defer { animations.restore() }
        let window = AxPlacementWindow(windowId: windowId, pid: pid, ax: registered.ax, animations: animations) { @Sendable in true }
        let frame = monitors.restoreFrame(windowRect: window.rect(), lastFloatingSize)
        window.setFrame(topLeft: frame.topLeft, size: frame.size)
    }

    /// The slow path of the native focus (#101, LivePlatform's `decideNativeFocus(_:)` picks it)
    func focus(_ windowId: UInt32, _ nsApp: NSRunningApplication) {
        guard let window = windows[windowId]?.ax else { return }
        // Raise firstly to make sure that by the time we activate the app, the window would be already on top
        window.set(Ax.isMainAttr, true)
        window.perform(kAXRaiseAction)
        nsApp.activateForNativeFocus()
    }

    /// On success, unregisters the window
    func close(_ windowId: UInt32) {
        guard let closeButton = windows[windowId]?.ax.get(Ax.closeButtonAttr) else { return }
        if closeButton.cast.perform(kAXPressAction) {
            windows[windowId] = nil
            placements.remove(windowId)
        }
    }

    /// Stage the subscription and initial placement together until the caller commits its listing.
    private func registerWindow(_ ax: AXUIElement) -> (AxWindow, PlacementState)? {
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }
        let notifications: [String] = [
            kAXUIElementDestroyedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXMovedNotification,
            kAXResizedNotification,
        ]
        guard let subscription = AxSubscription.subscribe(ax, notifications, self) else { return nil }
        return (AxWindow(ax: ax, subscription: subscription), PlacementState(lastFloatingSize: ax.get(Ax.sizeAttr)))
    }
}

/// Accessed under one lock. Either the caller joins the running listing's follow-up or it starts its own.
nonisolated enum ListingState {
    case idle, running, skipped

    mutating func skipIfRunning() -> Bool {
        if self == .idle { return false }
        self = .skipped
        return true
    }

    mutating func finish() -> Bool {
        defer { self = .idle }
        return self == .skipped
    }
}

nonisolated private struct AxWindow {
    let ax: AXUIElement
    // periphery:ignore
    let subscription: AxSubscription // Keeps the window observed
}

/// One slot per registered window. AX writes run FIFO, so once the newest one ends, all earlier
/// writes have also ended. A Space move stays current after dispatch until a newer write or removal.
/// No AX or window server calls run under this lock.
nonisolated final class WindowPlacements: Sendable {
    private struct Entry {
        var placement: PlacementState?
        var generation: UInt64 = 0
        var axPending = false
    }

    private struct State {
        var windows: [UInt32: Entry] = [:]
        var counter: UInt64 = 0

        mutating func begin(_ id: UInt32, axPending: Bool) -> UInt64 {
            counter += 1
            windows[id, default: Entry()].generation = counter
            windows[id]?.axPending = axPending
            return counter
        }
    }

    private let state = Mutex(State())

    subscript(id: UInt32) -> PlacementState? {
        get { state.withLock { $0.windows[id]?.placement } }
        set { state.withLock { $0.windows[id, default: Entry()].placement = newValue } }
    }

    func remove(_ id: UInt32) {
        state.withLock { $0.windows[id] = nil }
    }

    func recordRead(_ id: UInt32, _ rect: Rect?) {
        state.withLock { $0.windows[id]?.placement?.recordRead(rect) }
    }

    func recordFloatingSize(_ id: UInt32, _ size: CGSize) {
        state.withLock { $0.windows[id]?.placement?.recordFloatingSize(size) }
    }

    func beginAxWrite(_ id: UInt32) -> UInt64 {
        state.withLock { $0.begin(id, axPending: true) }
    }

    func endAxWrite(_ id: UInt32, _ generation: UInt64) {
        state.withLock { state in
            guard state.windows[id]?.generation == generation else { return }
            if state.windows[id]?.placement == nil {
                state.windows[id] = nil
            } else {
                state.windows[id]?.axPending = false
            }
        }
    }

    func isCurrent(_ id: UInt32, _ generation: UInt64) -> Bool {
        state.withLock { $0.windows[id]?.generation == generation } && !isTerminatingNow()
    }

    func plan(for placement: Placement, trustsLastSeen: Bool, spaces: BatchSpaces) -> PlacementPlan {
        let entry = state.withLock { $0.windows[placement.windowId.raw] }
        guard let entry, !entry.axPending, let placementState = entry.placement else { return .accessibility }
        return placementState.plan(for: placement, trustsLastSeen: trustsLastSeen, spaces: spaces)
    }

    /// Recheck eligibility after the window server lookup. Main is the sole poster of writes.
    func beginSpaceMove(_ id: UInt32, pid: pid_t, to space: SpaceId, parks: Bool) -> SpaceMove? {
        let generation: UInt64? = state.withLock { state in
            guard let entry = state.windows[id], entry.placement != nil, !entry.axPending else { return nil }
            state.windows[id]?.placement?.recordSpaceMove(to: space)
            return state.begin(id, axPending: false)
        }
        guard let generation else { return nil }
        return SpaceMove(windowId: id, pid: pid, space: space, parks: parks) { [weak self] in self?.isCurrent(id, generation) == true }
    }
}

/// The frontmost app's focused window, see ``AxApp/focusedWindow(isClickActivation:)``
nonisolated enum FocusedWindowRead: Sendable {
    /// The window that AX reports
    case window(UInt32)
    /// AX reports none: the app's front window on the parking desktop. It gets the native focus once it's back, see
    /// ``LivePlatform/apply(_:focus:trustsLastSeen:)``
    case parked(UInt32)
}

/// An app's job of a batch (``LivePlatform/apply(_:focus:trustsLastSeen:)``)
nonisolated enum PlacementJob: Sendable {
    /// The shown workspaces' placements, and the native focus of the app's window if the job carries it. With Space moves,
    /// the job sends its windows back to the active desktop with the batch's other moves, and waits for them (plus any
    /// fast-path moves of the same app in `extraBroughtBack`) before the native focus
    case shown(ShownJobs, focus: (@Sendable (isolated AxApp) -> Void)?, moves: SpaceMoveBatch?, extraBroughtBack: [SpaceMove] = [])
    /// The parks on the parking desktop (``ParkTarget/onMacosSpace``), before the app's shown job. They make no AX write:
    /// their moves go with the batch's other moves, once the shown jobs wrote. So they don't wait. Two kinds of windows park
    /// in a corner here, and their write goes at once: a window that can't move (it shows on every Space), and one that is
    /// on the parking desktop while another window of its app shows. That one comes back along with the app, so it has to
    /// be in the corner by then
    case spaceParks(SpaceMoveBatch)
    /// The other parks, which wait for the shown jobs
    case parks(waitingFor: ShownJobs)
}

/// The shown jobs of a batch, which its parks wait for: a window leaves for its corner only once the windows that replace
/// it are on screen, or the desktop shows for a few frames. The apps run their jobs in parallel, so a parks job waits,
/// before its first write, until every shown job has ended or the deadline has passed. A parks job that moves no window
/// (each layout parks every hidden window again) doesn't wait
nonisolated struct ShownJobs: Sendable {
    private let group: DispatchGroup = DispatchGroup()
    /// The parks stop waiting then: a slow or hung app holds the other apps' windows in place only that long
    let deadline: DispatchTime

    /// Every shown job is posted before the parks
    func posted() { group.enter() }

    func ended() { group.leave() }

    func wait() {
        if group.wait(timeout: deadline) == .timedOut {
            signposter.emitEvent("park wait timed out")
        }
    }
}

/// The one AXObserver callback of every app. It runs on the app's thread: the observers' sources are on its run loop.
/// `refcon` is the unretained app (see AxSubscription). It maps the notification to an ``AxEvent`` and hands it to the
/// main actor, so it never touches the actor's state
nonisolated func axObserverCallback(
    _: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?,
) {
    guard let refcon = unsafe refcon else { return }
    // No strong reference, not even a temporary one: if it were the last one, the isolated deinit would run inline,
    // inside this AXObserver callout, and release the observer whose callout is on the stack. Without it, the last
    // release happens elsewhere, and the deinit runs as a job after the callout
    unsafe Unmanaged<AxApp>.fromOpaque(refcon)._withUnsafeGuaranteedRef { app in
        app.preconditionIsolated()
    }
    let event: AxEvent
    switch notification as String {
        case kAXWindowCreatedNotification: event = .windowCreated
        case kAXFocusedWindowChangedNotification: event = .focusedWindowChanged
        case kAXUIElementDestroyedNotification: event = .destroyed
        case kAXWindowMiniaturizedNotification: event = .miniaturized
        case kAXWindowDeminiaturizedNotification: event = .deminiaturized
        case kAXMovedNotification: event = .moved(windowId: element.containingWindowId().map(WindowId.init(raw:)))
        case kAXResizedNotification: event = .resized(windowId: element.containingWindowId().map(WindowId.init(raw:)))
        default: return
    }
    Task.startUnstructured { @MainActor in
        await world.sessions.onAxEvent(event)
    }
}

/// The window's position and size in one AX call. An app that can't answer both at once gets a read of each
nonisolated private func axRect(_ window: AXUIElement) -> Rect? {
    let (error, values) = window.getMultiple([Ax.topLeftCornerAttr.key, Ax.sizeAttr.key], stopOnError: true)
    let topLeft: CGPoint?
    let size: CGSize?
    if error == .success {
        guard let values, values.count == 2 else { return nil } // A stopped batch has no complete frame
        // A failed attribute comes back as an AXValue error, which the getters map to nil
        (topLeft, size) = (Ax.topLeftCornerAttr.getter(values[0]), Ax.sizeAttr.getter(values[1]))
    } else if error == .cannotComplete || error == .invalidUIElement {
        return nil // The AX timeout of a busy app (each further read would wait as long), or a closed window
    } else {
        (topLeft, size) = (window.get(Ax.topLeftCornerAttr), window.get(Ax.sizeAttr))
    }
    guard let topLeft, let size else { return nil }
    return Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
}

/// Termination started: the restore job waits behind the app's jobs, so they stop before their next AX call
nonisolated private func isTerminatingNow() -> Bool { isTerminating.load(ordering: .sequentiallyConsistent) }

/// A tile that a shown job unparked, which the parks wait for (``waitUntilOnScreen(_:until:windowServerX:)``)
nonisolated struct UnparkedTile {
    let windowId: UInt32
    /// The x that the window's park wrote (``PlacementState/cornerX``)
    let cornerX: CGFloat
    /// false once a newer write of the window is posted or termination started: nobody waits for this write then
    let isCurrent: () -> Bool
}

/// An app can answer the AX writes of a window before it moves the window on screen: cmux moves it ~25 ms later. The parks
/// that wait for the shown job (``ShownJobs``) would uncover the desktop in between, so the job waits until the window
/// server shows each tile it unparked a point or more off the x that its park wrote, until `deadline`. The x is enough:
/// - the app's animations are off (``AnimationsOff``), so the move is one jump to where the app puts the window, which may
///   be a bit off the target;
/// - macOS clamps a parked window's y for some apps, but not its x: the window server shows it at the x that the park
///   wrote. If macOS clamped the x too (some multi-monitor setup?), the wait would end at once: the desktop might show for
///   a few frames, but the switch would never be slower
nonisolated func waitUntilOnScreen(
    _ tiles: [UnparkedTile],
    until deadline: DispatchTime,
    windowServerX: (UInt32) -> CGFloat? = windowServerX,
) {
    var pending = tiles
    while true {
        pending.removeAll { tile in
            guard tile.isCurrent(), let x = windowServerX(tile.windowId) else { return true } // Or it closed
            return abs(x - tile.cornerX) >= 1
        }
        if pending.isEmpty { return }
        if DispatchTime.now() >= deadline {
            signposter.emitEvent("on-screen wait timed out", "windows: \(pending.map(\.windowId).description)")
            return
        }
        Thread.sleep(forTimeInterval: 0.001)
    }
}

/// From the shown job's last write. The parks' deadline cuts it short (see ``LivePlatform``'s `parkWaitLimit`)
nonisolated let onScreenWaitLimit: DispatchTimeInterval = .milliseconds(100)

/// The window's x as the window server shows it. nil once the window is gone
nonisolated private func windowServerX(_ windowId: UInt32) -> CGFloat? {
    guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, windowId) as? [NSDictionary])?.first,
          let bounds = info[kCGWindowBounds] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: bounds)
    else { return nil }
    return rect.origin.x
}

/// A window of the app for ``PlacementState``, on the app's thread
nonisolated private final class AxPlacementWindow: PlacementWindow {
    let windowId: UInt32
    let pid: pid_t
    let ax: AXUIElement
    let animations: AnimationsOff
    /// The batch's moves, which this window's move joins. nil: it moves at once
    let moves: SpaceMoveBatch?
    let isCurrentNow: @Sendable () -> Bool
    /// Whether the app took the last position write. `setFrame`'s result says only that the write was sent: a window
    /// that refuses it, an AX timeout and `--read-only` don't move
    private(set) var didWritePosition = false
    /// The desktop that a move back (not a park) sent the window to
    private(set) var didMoveBackTo: SpaceId? = nil

    init(
        windowId: UInt32,
        pid: pid_t,
        ax: AXUIElement,
        animations: AnimationsOff,
        moves: SpaceMoveBatch? = nil,
        isCurrentNow: @escaping @Sendable () -> Bool,
    ) {
        self.windowId = windowId
        self.pid = pid
        self.ax = ax
        self.animations = animations
        self.moves = moves
        self.isCurrentNow = isCurrentNow
    }

    func isCurrent() -> Bool { isCurrentNow() }
    func rect() -> Rect? { axRect(ax) }

    @discardableResult
    func setFrame(topLeft: CGPoint?, size: CGSize?) -> Bool {
        guard isCurrent() else { return false }
        animations.turnOff()
        guard isCurrent() else { return false } // A park's first write waited for the shown jobs
        // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
        //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
        if let size { ax.set(Ax.sizeAttr, size) }
        guard isCurrent(), let topLeft else { return false }
        didWritePosition = ax.set(Ax.topLeftCornerAttr, topLeft)
        if isCurrent(), let size { ax.set(Ax.sizeAttr, size) }
        return true
    }

    func moveToSpace(_ space: SpaceId, parks: Bool) -> Bool {
        guard isCurrent(), let spaces = MacosSpaces.shared else { return false }
        animations.waitForTheFirstWrite() // A parks job's first move waits for the shown jobs
        // A window that shows on every Space (or that is gone) has no one Space: it can't move
        guard isCurrent(), spaces.space(of: windowId) != nil else { return false }
        if let moves {
            moves.move(SpaceMove(windowId: windowId, pid: pid, space: space, parks: parks, isCurrent: isCurrentNow))
        } else {
            spaces.move([windowId: pid], to: space, parks: parks)
        }
        if !parks { didMoveBackTo = space }
        return true
    }
}

/// Turns the app's animations off before the first window write, and back on in ``restore()``.
/// Some undocumented magic
/// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
///             https://github.com/rxhanson/Rectangle/pull/285
nonisolated private final class AnimationsOff {
    private let app: AXUIElement
    /// Runs once, before the first write and before the animations go off: a parks job waits there for the shown jobs,
    /// so that a parks job that moves no window doesn't wait
    private let beforeFirstWrite: (() -> Void)?
    /// nil until the first write
    private var wasEnabled: Bool? = nil
    private var didWait = false

    init(_ app: AXUIElement, beforeFirstWrite: (() -> Void)? = nil) {
        self.app = app
        self.beforeFirstWrite = beforeFirstWrite
    }

    /// Before a window's first write or Space move: a parks job waits there for the shown jobs. Once per job
    func waitForTheFirstWrite() {
        if didWait { return }
        didWait = true
        beforeFirstWrite?()
    }

    func turnOff() {
        if wasEnabled != nil { return }
        waitForTheFirstWrite()
        let wasEnabled = app.get(Ax.enhancedUserInterfaceAttr) == true
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, false)
        }
        self.wasEnabled = wasEnabled
    }

    func restore() {
        if wasEnabled == true {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
}

/// A Bool attribute as a fact about the window: a window without the attribute doesn't have the state. nil if the read
/// failed otherwise (e.g. the window closed): it tells nothing
nonisolated private func fact(_ read: (error: AXError, value: Bool?)) -> Bool? {
    switch read.error {
        case .success: read.value == true
        case .attributeUnsupported, .noValue: false
        default: nil
    }
}
