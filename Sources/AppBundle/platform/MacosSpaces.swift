import AppKit
import Common
import Synchronization

/// A macOS Space: a Mission Control desktop, or a fullscreen app's Space (SkyLight's `id64`)
nonisolated struct SpaceId: Hashable, Sendable, CustomStringConvertible {
    let raw: UInt64
    var description: String { raw.description }
}

/// The desktops as one read of the window server saw them, see ``MacosSpaces/snapshot()``
nonisolated struct SpacesSnapshot: Sendable {
    /// The active desktop, where the windows of the shown workspaces belong. nil while a fullscreen app's Space is active
    let shown: SpaceId?
    /// The desktop that the windows of the invisible workspaces park on: the last desktop but the active one. nil if
    /// there's none, or while a fullscreen app's Space is active
    let parking: SpaceId?
    /// Every desktop, in Mission Control's order
    let desktops: [SpaceId]
}

/// The Spaces of a placement batch, see ``PlacementState/apply(_:to:trustsLastSeen:spaces:)``
nonisolated struct BatchSpaces: Sendable {
    /// The active desktop: a window that the batch shows, or parks in a corner, moves there if it's on another Space. nil:
    /// the batch moves no window back
    let shown: SpaceId?
    /// The desktop that the batch's parks of ``ParkTarget/onMacosSpace`` move their windows to. nil: they park in a corner
    let parking: SpaceId?
    /// The windows that the window server showed on the parking desktop when the batch was made: mostly the parked ones.
    /// But after the user switched to that desktop (or macOS did, to activate an app whose window was parked there), the
    /// parking desktop is the other one, where the windows of the shown workspaces still are
    let onParkingSpace: Set<WindowId>

    static let none = BatchSpaces(shown: nil, parking: nil, onParkingSpace: [])
}

/// A window that was sent to a Space, see ``SpaceMoveBatch/waitForArrival(_:spaceOf:)``
nonisolated struct SpaceMove: Sendable {
    let windowId: UInt32
    let pid: pid_t
    let space: SpaceId
    var parks = false
    /// false once a newer write of the window is posted or termination started: nobody waits for this move then
    let isCurrent: @Sendable () -> Bool
}

/// The Space moves of a batch (``LivePlatform/apply(_:focus:trustsLastSeen:)``), which reach the window server together.
/// A window that comes to the active desktop shows in front of every window there, and ~3 ms later the window server puts
/// it back where it was in the window order: behind the windows that the user focused since it parked, such as the
/// windows of the workspace it replaces. So the windows of a workspace that came back one at a time, each after its app's
/// writes, with the parks after the native focus, made the switch flash: the new windows, the old ones again for ~20 ms,
/// then the new ones. Moves sent together show at once: the old windows leave as the new ones come.
///
/// Each job of the batch that may move a window asks for its moves (``move(_:)``), then says it's
/// ready. The moves go once every such job is ready, or at the deadline: a slow or hung app holds the other apps' moves
/// only that long. A move asked for after that goes at once
nonisolated final class SpaceMoveBatch: Sendable {
    /// The windows of one window server operation, with their app: it moves every window of the apps
    struct Operation: Equatable, Sendable {
        let windows: [UInt32: pid_t]
        let space: SpaceId
        let parks: Bool
    }

    private struct State {
        /// The jobs that haven't said ``ready()``
        var unready: Int
        var requests: [SpaceMove] = []
        var isSent = false
    }

    private let state: Mutex<State>
    /// Left once the moves are sent
    private let sent = DispatchGroup()
    private let deadline: DispatchTime
    private let perform: @Sendable (Operation) -> Void

    /// `jobs`: how many jobs say ``ready()``. `perform`: sends an operation to the window server
    init(jobs: Int, deadline: DispatchTime, perform: @escaping @Sendable (Operation) -> Void = MacosSpaces.perform) {
        state = Mutex(State(unready: jobs))
        self.deadline = deadline
        self.perform = perform
        sent.enter()
        if jobs == 0 {
            send()
        } else {
            // Strong: a job that never runs (its app quit) leaves the requests to the deadline
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: deadline) { [self] in
                send(atTheDeadline: true)
            }
        }
    }

    /// Queue the move, or send it immediately if the batch has already gone.
    func move(_ move: SpaceMove) {
        let isLate = state.withLock { state in
            if state.isSent { return true }
            state.requests.append(move)
            return false
        }
        if isLate && move.isCurrent() {
            perform(Operation(windows: [move.windowId: move.pid], space: move.space, parks: move.parks))
        }
    }

    /// The job asked for all of its moves. The last job's call sends the moves
    func ready() {
        let isLast = state.withLock { state in
            state.unready -= 1
            return state.unready == 0
        }
        if isLast { send() }
    }

    /// Waits until the moves are sent, at most until the deadline
    func waitUntilSent() {
        if sent.wait(timeout: deadline) == .timedOut {
            send(atTheDeadline: true)
        }
    }

    /// Dispatch is asynchronous. Activating the app before its windows arrive can switch macOS to
    /// the parking desktop. All focus routes wait for the same window server confirmation.
    func waitForArrival(_ moves: [SpaceMove], spaceOf: (UInt32) -> SpaceId? = { MacosSpaces.shared?.space(of: $0) }) {
        if moves.isEmpty { return }
        waitUntilSent()
        let pending = Self.waitUntilMoved(moves, until: .now() + onScreenWaitLimit, spaceOf: spaceOf)
        if !pending.isEmpty { signposter.emitEvent("space wait timed out", "windows: \(pending.description)") }
    }

    /// Waits until the window server shows each moved window on its Space, or until `deadline`. A window that is gone, or
    /// whose move isn't current, isn't waited for. The windows that it timed out for
    @discardableResult
    fileprivate static func waitUntilMoved(_ moves: [SpaceMove], until deadline: DispatchTime, spaceOf: (UInt32) -> SpaceId?) -> [UInt32] {
        var pending = moves
        while true {
            pending.removeAll { move in
                guard move.isCurrent(), let space = spaceOf(move.windowId) else { return true }
                return space == move.space
            }
            if pending.isEmpty || DispatchTime.now() >= deadline { return pending.map(\.windowId) }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    /// One operation per Space, in the order of the requests: the windows that come back first, then the parks. Sent back
    /// to back, the window server shows them in the same frame
    private func send(atTheDeadline: Bool = false) {
        let sending: (requests: [SpaceMove], unready: Int)? = state.withLock { state in
            if state.isSent { return nil }
            state.isSent = true
            defer { state.requests = [] }
            return (state.requests, state.unready)
        }
        guard let (requests, unready) = sending else { return }
        if atTheDeadline && unready > 0 {
            signposter.emitEvent("space moves sent at the deadline", "unready jobs: \(unready)")
        }
        var operations: [Operation] = []
        for parks in [false, true] {
            var spaces: [SpaceId] = []
            var windows: [SpaceId: [UInt32: pid_t]] = [:]
            for request in requests where request.parks == parks && request.isCurrent() {
                if windows[request.space] == nil { spaces.append(request.space) }
                windows[request.space, default: [:]][request.windowId] = request.pid
            }
            operations += spaces.map { Operation(windows: windows[$0] ?? [:], space: $0, parks: parks) }
        }
        for operation in operations {
            perform(operation)
        }
        sent.leave()
    }
}

/// The macOS Spaces through SkyLight, the private framework under CoreGraphics: the windows of the invisible workspaces
/// park on the last desktop, where macOS doesn't draw them. It's looked up at runtime, as ``windowServerParents(_:)``: if a
/// macOS update drops a symbol, ``shared`` is nil, and the windows park in a corner.
///
/// Since macOS 27.3, WindowManager rejects every move of another app's window ("Rejecting bridged window management
/// operation" in its log), and the window server ignores the older calls. `SLSProcessAssignToSpace` still works for any
/// process, but it takes a whole app: it moves every window of the process, the minimized and the ordered out ones too. So
/// an app parks here only if none of its windows has to stay (see ``placements()``). It doesn't move the windows that show
/// on every Space (Finder's desktop, status items). The assignment would also open the app's new windows on that Space, so
/// ``move(_:to:parks:)`` clears it right away, which leaves the windows where they are. A move is asynchronous: the windows
/// arrive 3-12 ms later. A window on another Space isn't composited, its app sees it occluded (and may stop rendering it),
/// and AX keeps answering about it, but the app's AXWindows no longer lists it.
///
/// The Dock switches to the desktop of a window that the active app orders front there ("switching to space … for
/// window … ordered on non-visible space" in its log): a click on the Dock icon of an app whose windows are all parked,
/// or an app that shows its parked window, would slide macOS to the parking desktop. AeroSpace then follows: the parking
/// desktop becomes the shown one. Two macOS settings stop the Dock: "When switching to an application, switch to a Space
/// with open windows for the application" off (`AppleSpacesSwitchOnActivate`: activations, e.g. cmd-tab) and
/// `defaults write com.apple.dock workspaces-auto-swoosh -bool false; killall Dock` (the rest, e.g. the Dock's clicks).
/// Then the app activates in place, and AeroSpace brings its workspace
@safe nonisolated final class MacosSpaces: @unchecked Sendable {
    private typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CopyWindowsWithOptionsAndTags = @convention(c) (
        Int32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>,
    ) -> Unmanaged<CFArray>?
    /// `SLSProcessAssignToSpace(connection, pid, space)`. Space 0 clears the assignment
    private typealias ProcessAssignToSpace = @convention(c) (Int32, pid_t, UInt64) -> Int32

    private let connection: Int32
    private let copyManagedDisplaySpaces: CopyManagedDisplaySpaces
    private let copySpacesForWindows: CopySpacesForWindows
    private let copyWindowsWithOptionsAndTags: CopyWindowsWithOptionsAndTags
    private let processAssignToSpace: ProcessAssignToSpace
    /// The windows that a park moved to another desktop and nothing moved back since, with their app: termination moves
    /// them back
    private let parkedWindows: Mutex<[UInt32: pid_t]> = Mutex([:])

    /// nil if a symbol is missing
    static let shared: MacosSpaces? = MacosSpaces()

    private init?() {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight"
        guard let handle = unsafe dlopen(path, RTLD_LAZY) else { return nil }
        func symbol<T>(_ name: String, _: T.Type) -> T? {
            unsafe dlsym(handle, name).map { unsafe unsafeBitCast($0, to: T.self) }
        }
        guard let mainConnectionId = symbol("SLSMainConnectionID", (@convention(c) () -> Int32).self),
              let copyManagedDisplaySpaces = unsafe symbol("SLSCopyManagedDisplaySpaces", CopyManagedDisplaySpaces.self),
              let copySpacesForWindows = unsafe symbol("SLSCopySpacesForWindows", CopySpacesForWindows.self),
              let copyWindowsWithOptionsAndTags = unsafe symbol("SLSCopyWindowsWithOptionsAndTags", CopyWindowsWithOptionsAndTags.self),
              let processAssignToSpace = symbol("SLSProcessAssignToSpace", ProcessAssignToSpace.self)
        else { return nil }
        connection = mainConnectionId()
        unsafe self.copyManagedDisplaySpaces = copyManagedDisplaySpaces
        unsafe self.copySpacesForWindows = copySpacesForWindows
        unsafe self.copyWindowsWithOptionsAndTags = copyWindowsWithOptionsAndTags
        self.processAssignToSpace = processAssignToSpace
    }

    /// The desktops (~0.13 ms). nil if each display has its own Spaces (`Displays have separate Spaces`) with more than
    /// one display: the parking supports one set of Spaces only
    func snapshot() -> SpacesSnapshot? {
        guard let displays = unsafe copyManagedDisplaySpaces(connection)?.takeRetainedValue() as? [NSDictionary],
              displays.count == 1,
              let current = (displays[0]["Current Space"] as? NSDictionary).flatMap(spaceId),
              let spaces = displays[0]["Spaces"] as? [NSDictionary]
        else { return nil }
        // Type 0 is a desktop, 4 a fullscreen app's Space
        let desktops = spaces.filter { ($0["type"] as? NSNumber)?.intValue == 0 }.compactMap(spaceId)
        let isOnDesktop = desktops.contains(current)
        return SpacesSnapshot(
            shown: isOnDesktop ? current : nil,
            parking: isOnDesktop ? desktops.last { $0 != current } : nil,
            desktops: desktops,
        )
    }

    /// The windows on the Space, of every app, also the desktop's own (~0.1 ms)
    func windows(on space: SpaceId) -> [UInt32] {
        var setTags: UInt64 = 0
        var clearTags: UInt64 = 0
        let spaces = [NSNumber(value: space.raw)] as CFArray
        // Options 0x2: the windows on the Space, the minimized ones excluded (yabai's `space_window_list`)
        guard let windows = unsafe copyWindowsWithOptionsAndTags(connection, 0, spaces, 0x2, &setTags, &clearTags)?.takeRetainedValue()
        else { return [] }
        return (windows as? [NSNumber] ?? []).map(\.uint32Value)
    }

    /// The Space of the window (~0.06 ms). nil if it's gone, or on more than one (a window on every Space)
    func space(of windowId: UInt32) -> SpaceId? {
        let windows = [NSNumber(value: windowId)] as CFArray
        // Mask 0x7: every kind of Space
        guard let spaces = unsafe copySpacesForWindows(connection, 0x7, windows)?.takeRetainedValue() as? [NSNumber],
              spaces.count == 1
        else { return nil }
        return SpaceId(raw: spaces[0].uint64Value)
    }

    /// Asks the window server to move every window of the apps of `windows` to the Space. Any thread. `parks`: the move hides
    /// the windows, so termination moves them back; otherwise it shows them. Nothing moves in `--read-only` mode
    func move(_ windows: [UInt32: pid_t], to space: SpaceId, parks: Bool) {
        if windows.isEmpty || serverArgs.isReadOnly { return }
        parkedWindows.withLock { parked in
            for (id, pid) in windows { parked[id] = parks ? pid : nil }
        }
        for pid in Set(windows.values) {
            _ = processAssignToSpace(connection, pid, space.raw)
            _ = processAssignToSpace(connection, pid, 0)
        }
    }

    /// ``SpaceMoveBatch``'s operation
    static func perform(_ operation: SpaceMoveBatch.Operation) {
        shared?.move(operation.windows, to: operation.space, parks: operation.parks)
    }

    /// Termination: moves the parked windows back to the active desktop (the first one while a fullscreen app's Space is
    /// active), and waits until they are there, at most `timeout`. Any thread: it never waits for the main thread
    func bringBackParkedWindows(timeout: DispatchTimeInterval) {
        let parked = parkedWindows.withLock(\.self)
        guard !parked.isEmpty, let snapshot = snapshot(), let target = snapshot.shown ?? snapshot.desktops.first else { return }
        move(parked, to: target, parks: false)
        let moves = parked.map { SpaceMove(windowId: $0.key, pid: $0.value, space: target, isCurrent: { true }) }
        SpaceMoveBatch.waitUntilMoved(moves, until: .now() + timeout, spaceOf: space(of:))
    }

    /// The window is on the parking desktop, where a park moved it: the window server still has it, so it's alive. AX
    /// doesn't list it there, and the refresh would ask its app otherwise (see ``AxApp/refreshWindows(isLockScreen:_:)``)
    func isParked(_ windowId: UInt32) -> Bool {
        parkedWindows.withLock { $0[windowId] != nil } && space(of: windowId) != nil
    }

    /// The window isn't on the active desktop, while one of its app's windows `ids` is parked (~0.3 ms; only the lock if
    /// none is). false while a fullscreen app's Space is active
    func isAway(_ windowId: UInt32, amongParked ids: some Sequence<UInt32>) -> Bool {
        guard parkedWindows.withLock({ parked in ids.contains { parked[$0] != nil } }), let space = space(of: windowId),
              let shown = snapshot()?.shown
        else { return false }
        return space != shown
    }

    /// The front window among an app's windows `ids` that a park moved to another desktop (~0.2 ms): the window that the
    /// app focused last, as the window server orders each desktop's windows front to back. nil if one of them is on the
    /// active desktop (the app may focus it any moment, e.g. after the user closed its focused window), or if none parked
    func frontParkedWindow(among ids: some Collection<UInt32>) -> UInt32? {
        let parked = parkedWindows.withLock { parked in Set(ids.filter { parked[$0] != nil }) }
        guard !parked.isEmpty, let snapshot = snapshot(), let shown = snapshot.shown,
              !windows(on: shown).contains(where: ids.contains)
        else { return nil }
        for desktop in snapshot.desktops where desktop != shown {
            if let front = windows(on: desktop).first(where: parked.contains) { return front }
        }
        return nil
    }

    private func spaceId(_ space: NSDictionary) -> SpaceId? {
        (space["id64"] as? NSNumber).map { SpaceId(raw: $0.uint64Value) }
    }
}

/// At startup: the windows that a killed AeroSpace left on the parking desktop come back to the active one (a quit or a
/// crash brings them back, see ``MacosSpaces/bringBackParkedWindows(timeout:)``). AX lists the windows of the active
/// Space only, so the first refresh wouldn't find them. Only the windows of regular apps at the normal level move: the
/// desktop's own windows (e.g. its wallpaper) stay
func bringBackWindowsOfLastRun() async {
    guard let spaces = MacosSpaces.shared, let snapshot = spaces.snapshot(),
          let shown = snapshot.shown, let parking = snapshot.parking
    else { return }
    let ids = Set(spaces.windows(on: parking))
    // Not CGWindowListCreateDescriptionFromArray: it takes an array of raw window ids, which Swift can't make safely
    guard !ids.isEmpty, let infos = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [NSDictionary] else { return }
    let appWindows: [(UInt32, pid_t)] = infos.compactMap { info in
        guard let id = (info[kCGWindowNumber] as? NSNumber)?.uint32Value, ids.contains(id),
              (info[kCGWindowLayer] as? NSNumber)?.intValue == 0,
              let pid = (info[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
              NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        else { return nil }
        return (id, pid)
    }
    if appWindows.isEmpty { return }
    spaces.move(Dictionary(appWindows) { first, _ in first }, to: shown, parks: false)
    let deadline = DispatchTime.now() + .milliseconds(500)
    while appWindows.contains(where: { spaces.space(of: $0.0) == parking }) && DispatchTime.now() < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
