import AppKit

/// Where a window goes, see ``Platform/apply(_:focus:trustsLastSeen:)``. The platform runs the placements of each app in
/// the batch's order (the shown workspaces' placements, then the parks), latest wins per window. AxApp and FakePlatform
/// decide each window's AX calls and Space moves with the same code, ``PlacementState``. Only AxApp runs the apps in
/// parallel, where the parks also wait for the other apps' shown placements (``ShownJobs``), and the Space moves of the
/// batch go together (``SpaceMoveBatch``)
nonisolated enum Placement: Equatable, Sendable {
    /// The layout's frame of a window. It's written only if the window isn't there already, see
    /// ``PlacementState/apply(_:to:trustsLastSeen:)``
    case frame(WindowId, topLeft: CGPoint, size: CGSize)
    /// A floating window of a workspace: it unparks to where it was, then it stays where it is unless it's off the
    /// workspace's monitor, see ``floatingTopLeft(current:target:)``
    case floating(WindowId, FloatingTarget)
    /// Hides the window in a corner of its workspace's monitor, or on the parking desktop, see ``ParkTarget``
    case park(WindowId, ParkTarget)
    /// A macOS fullscreen window of a shown workspace: it stays where it is, and it's no longer parked. A park of a
    /// fullscreen window remembered its fullscreen frame: an unpark after the fullscreen ends would move it to the top left
    /// corner of its monitor
    case leave(WindowId)
    /// A popup (e.g. a Chromium permission bubble) whose window server parent is a window of a shown workspace: if a park
    /// of ``ParkTarget/followsParent`` hid it, it goes back where it was then. It comes before its parent's placement: the parent
    /// takes it along when it unparks (an AppKit child window), or its app places it again (Chromium)
    case unparkPopup(WindowId)

    var parkTarget: ParkTarget? {
        if case .park(_, let target) = self { return target }
        return nil
    }

    var windowId: WindowId {
        switch self {
            case .frame(let id, _, _), .floating(let id, _), .park(let id, _), .leave(let id), .unparkPopup(let id): id
        }
    }
}

/// Where a ``Placement/floating(_:_:)`` window belongs
nonisolated struct FloatingTarget: Equatable, Sendable {
    let monitor: MonitorInfo
    /// All the monitors, to find the one the window is on
    let monitors: NonEmptyArray<MonitorInfo>
    /// The workspace is shown on `monitor`, so a window on `monitor` stays. false only while AeroSpace is disabled, which
    /// lays out every workspace
    let isShown: Bool
}

/// Where a ``Placement/park(_:_:)`` window hides: in a corner, where it keeps one pixel on the monitor, so that macOS
/// doesn't move it back. Or, if ``onMacosSpace``, on the parking desktop
nonisolated struct ParkTarget: Equatable, Sendable {
    let corner: OptimalHideCorner
    /// The workspace's monitor: the window goes to the corner of its visible rect
    let monitor: MonitorInfo
    /// All the monitors, to find the one the window is on
    let monitors: NonEmptyArray<MonitorInfo>
    /// The park remembers a floating window's size, for its unpark and `layout floating`
    let isFloating: Bool
    /// A window of Zoom keeps no pixel on the monitor: Zoom would jump off with one (#527)
    let isZoom: Bool
    /// A popup or a floating window whose window server parent is a window of the workspace: a child window moves along
    /// with its parent. A popup parks after its parent, which usually took it off-screen already. But some apps keep a
    /// popup of a parked window on screen: Chromium places a bubble that opens while its window is parked (a permission
    /// prompt, an extension popup) at the screen's edge, where it shows on every workspace. A floating child window parks
    /// before its parent (see `floatingChildDepths`). So the park moves such a window only while it shows on a monitor,
    /// and it remembers where the window was, as is: ``Placement/unparkPopup(_:)``, or the `.floating` unpark after the
    /// parent's, puts it back there
    let followsParent: Bool
    /// The window moves as is to the batch's parking desktop
    /// (``BatchSpaces/parking``), where macOS doesn't draw it, along with every other window of its app. It parks in the
    /// corner if there's none, or if it can't move there (e.g. it shows on every Space)
    var onMacosSpace: Bool = false
}

/// A window as ``PlacementState`` sees it: an AX window of AxApp, or a window of FakePlatform
nonisolated protocol PlacementWindow {
    /// false once a newer write of the window was posted or termination started: stop before the next AX call
    func isCurrent() -> Bool
    /// The position and the size, in one AX call. nil unless AX tells both
    func rect() -> Rect?
    /// Writes the size, then the position, then the size again (#143, #335), and stops once it's not current. true if it
    /// wrote the position
    @discardableResult
    func setFrame(topLeft: CGPoint?, size: CGSize?) -> Bool
    /// Asks the window server to move the window to the desktop (see ``MacosSpaces/move(_:to:parks:)``). `parks`: the move
    /// hides the window. A park's first move waits for the shown jobs, as its first write does. true if the move was
    /// sent. false if the window isn't current, or if it can't move: it's gone, or it shows on every Space
    func moveToSpace(_ space: SpaceId, parks: Bool) -> Bool
}

/// One decision for the live platform, the AX worker and the test platform. A floating window's
/// size can be read independently of its Space move.
nonisolated enum PlacementPlan: Equatable, Sendable {
    case noop
    case moveToSpace(SpaceId, parks: Bool, rememberSize: Bool = false)
    case accessibility
}

/// The state of a window's placements, which AxApp keeps per window (FakePlatform keeps the same). A placement checks the
/// state, reads the window, updates the state and writes the window in one job, so that no other placement of the window
/// runs in between (the 90a7c672 race of a park's read is gone)
nonisolated struct PlacementState {
    /// Set while the window is parked
    private var parked: Parked? = nil
    /// The size that termination and `layout floating` restore: the window's size when it was registered, then whenever
    /// a floating window parks or the size is remembered (`layout tiling`, `enable on`)
    private(set) var lastFloatingSize: CGSize?
    /// Where the window was last seen: what the platform's last read of its rect found (``recordRead(_:)``), or the
    /// frame that the last `.frame` or `.floating` placement found it at or wrote
    private var lastFrame: Rect? = nil
    /// The desktop that the window's last Space move sent it to. nil until one. A park on the parking desktop doesn't set
    /// ``parked``: the window keeps its frame there, so that its unpark only moves it back
    private var space: SpaceId? = nil

    init(lastFloatingSize: CGSize?) {
        self.lastFloatingSize = lastFloatingSize
    }

    var isParked: Bool { parked != nil }

    /// The x that the window's park wrote, while it's parked: AxApp's shown job waits until the window server shows the
    /// unparked window away from it. nil if no park write was sent: e.g., the park turned stale before it
    var cornerX: CGFloat? { parked?.cornerX }

    /// A read of the window's rect outside the placements (e.g., the drag of a tile) found it at `rect`. nil: unknown
    mutating func recordRead(_ rect: Rect?) { lastFrame = rect }

    /// The target of the latest direct move, which may still be waiting for its batch.
    mutating func recordSpaceMove(to space: SpaceId) { self.space = space }

    /// Updates ``lastFloatingSize`` after an out-of-band size read
    mutating func recordFloatingSize(_ size: CGSize) { lastFloatingSize = size }

    /// A light session can trust the cached frame because its heavy refresh verifies it afterwards.
    func plan(for placement: Placement, trustsLastSeen: Bool, spaces: BatchSpaces) -> PlacementPlan {
        switch placement {
            case .park(let id, let target):
                guard target.onMacosSpace, let parking = spaces.parking else { return .accessibility }
                if space == parking && spaces.onParkingSpace.contains(id) { return .noop }
                return .moveToSpace(parking, parks: true, rememberSize: target.isFloating && parked == nil)
            case .frame(_, let topLeft, let size):
                let frame = Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
                guard trustsLastSeen, parked == nil, lastFrame?.isAt(frame) == true else { return .accessibility }
            case .floating(_, let target):
                guard trustsLastSeen, parked == nil, canStayFloating(target) else { return .accessibility }
            case .leave, .unparkPopup:
                guard parked == nil else { return .accessibility }
        }
        guard let shown = returnSpace(for: placement.windowId, in: spaces) else { return .noop }
        return .moveToSpace(shown, parks: false)
    }

    private func canStayFloating(_ target: FloatingTarget) -> Bool {
        guard target.isShown else { return false }
        if target.monitors.count == 1 { return true }
        guard let lastFrame else { return false }
        return floatingTopLeft(current: lastFrame, target: target) == nil
    }

    /// A desktop switch can leave a window on the parking desktop even if our last move sent it elsewhere.
    private func returnSpace(for id: WindowId, in spaces: BatchSpaces) -> SpaceId? {
        guard let shown = spaces.shown else { return nil }
        if let space, space != shown { return shown }
        return spaces.onParkingSpace.contains(id) ? shown : nil
    }

    /// The AX worker plans again when its turn comes so it sees the results of earlier writes.
    mutating func apply(_ placement: Placement, to window: some PlacementWindow, trustsLastSeen: Bool, spaces: BatchSpaces = .none) {
        guard window.isCurrent() else { return }
        switch plan(for: placement, trustsLastSeen: trustsLastSeen, spaces: spaces) {
            case .noop: return
            case .moveToSpace(let target, let parks, let rememberSize):
                if rememberSize { rememberFloatingSize(of: window) }
                if window.moveToSpace(target, parks: parks) {
                    space = target
                    return
                }
                // A window on every Space still needs to park in the corner.
                guard parks, window.isCurrent() else { return }
            case .accessibility: break
        }
        applyOnMonitor(placement, to: window, trustsLastSeen: trustsLastSeen)
        // Bring the window back after its frame is in place.
        if let shown = returnSpace(for: placement.windowId, in: spaces), window.moveToSpace(shown, parks: false) {
            space = shown
        }
    }

    /// The placement's AX calls: everything but the Space moves. The window was current just before
    private mutating func applyOnMonitor(_ placement: Placement, to window: some PlacementWindow, trustsLastSeen: Bool) {
        switch placement {
            case .frame(_, let topLeft, let size):
                // A changed frame needs a write anyway. Only read when it could save a write.
                let frame = Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
                let isKnownElsewhere = parked != nil || lastFrame.map { !$0.isAt(frame) } == true
                let isThere = !isKnownElsewhere && window.rect().map { $0.isAt(frame) } == true
                if isThere || window.setFrame(topLeft: topLeft, size: size) {
                    parked = nil
                    lastFrame = frame
                }
            case .floating(_, let target):
                if let parked {
                    let topLeft = parked.followsParent // Where it was. If it's off the monitor, the check below moves it
                        ? parked.at
                        : unparkTopLeft(proportional: parked.at, monitorRect: target.monitor.rect, lastFloatingSize: lastFloatingSize)
                    // Unparked once it's written. A stale unpark leaves the window parked for the next one
                    guard window.setFrame(topLeft: topLeft, size: nil) else { return }
                    self.parked = nil
                    lastFrame = nil
                    if trustsLastSeen && canStayFloating(target) { return }
                }
                guard window.isCurrent(), let rect = window.rect() else { return }
                lastFrame = rect
                guard let topLeft = floatingTopLeft(current: rect, target: target),
                      topLeft != rect.topLeftCorner
                else { return }
                if window.setFrame(topLeft: topLeft, size: nil) {
                    lastFrame = Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: rect.width, height: rect.height)
                }
            case .park(_, let target):
                if parked == nil {
                    guard let rect = window.rect() else { return }
                    // A child window that went off-screen along with its parent stays where it is: its parent brings it back
                    if target.followsParent && !rect.showsOnAMonitor(target.monitors) { return }
                    // Remember the position only once: a repeated park would remember the corner (90a7c672)
                    parked = target.followsParent
                        ? Parked(at: rect.topLeftCorner, followsParent: true)
                        : Parked(at: proportionalPosition(of: rect, monitors: target.monitors))
                    if target.isFloating {
                        lastFloatingSize = rect.size
                    }
                    // A park that turns stale before this write (e.g., while AxApp waits for the shown jobs) leaves the
                    // window in place but marked parked, with no `cornerX`: the next placement writes it (`.floating` to
                    // where it is) or parks it
                    let topLeft = parkTopLeft(size: rect.size, target: target)
                    if window.setFrame(topLeft: topLeft, size: nil) {
                        parked?.cornerX = topLeft.x
                    }
                } else {
                    // Only the bottom right corner's x doesn't depend on the window's width, which only a read tells
                    let lastParkWroteThisCorner = target.corner == .bottomRightCorner && cornerX == parkTopLeft(size: nil, target: target).x
                    if trustsLastSeen && lastParkWroteThisCorner { return }
                    // Parked already: the window moves only if it isn't in the corner (e.g., the app moved it). Only its x
                    // tells: macOS clamps a parked window's y for some apps (Helium shows at y 1083 where AeroSpace wrote
                    // 1116, on a screen 1117 high), so that window would never be in its corner, and every layout would
                    // write it again. The bottom left corner uses the size read now: the app may have resized the window
                    let rect = window.rect()
                    let topLeft = parkTopLeft(size: rect?.size, target: target)
                    let isInCorner = rect.map { abs($0.topLeftX - topLeft.x) < 1 } == true
                    if !isInCorner && window.setFrame(topLeft: topLeft, size: nil) {
                        parked?.cornerX = topLeft.x
                    }
                }
            case .leave:
                parked = nil
            case .unparkPopup:
                guard let parked, parked.followsParent else { return }
                // A park that turned stale before its write left the popup where it was
                if parked.cornerX != nil {
                    // Unparked once it's written. A stale unpark leaves the popup parked for the next one
                    guard window.setFrame(topLeft: parked.at, size: nil) else { return }
                }
                self.parked = nil
        }
    }

    /// `layout tiling` and `enable on`: the size of the window now is its floating size
    mutating func rememberFloatingSize(of window: some PlacementWindow) {
        guard window.isCurrent(), let rect = window.rect() else { return }
        lastFloatingSize = rect.size
    }

    /// `layout floating`
    func restoreFloatingSize(to window: some PlacementWindow) {
        guard let lastFloatingSize else { return }
        window.setFrame(topLeft: nil, size: lastFloatingSize)
    }
}

/// A parked window of ``PlacementState``
nonisolated private struct Parked {
    /// Where the window was, relative to the monitor it was on. If ``followsParent``, its top left corner as it was
    let at: CGPoint
    /// Parked by a park of ``ParkTarget/followsParent``
    var followsParent: Bool = false
    /// The x that the last park write sent the window to. nil until one is sent
    var cornerX: CGFloat? = nil
}

nonisolated extension Rect {
    /// Within a point of the frame: AX gives whole points, and the layout's frames have fractions
    fileprivate func isAt(_ frame: Rect) -> Bool {
        let differences: [CGFloat] = [topLeftX - frame.topLeftX, topLeftY - frame.topLeftY, width - frame.width, height - frame.height]
        return differences.allSatisfy { abs($0) < 1 }
    }

    /// More than a point of it in both directions is on a monitor. A parked window keeps only one point on its monitor
    fileprivate func showsOnAMonitor(_ monitors: NonEmptyArray<MonitorInfo>) -> Bool {
        monitors.contains { monitor in
            let rect = monitor.rect
            return min(maxX, rect.maxX) - max(minX, rect.minX) > 1 && min(maxY, rect.maxY) - max(minY, rect.minY) > 1
        }
    }
}

/// The monitor that contains `point`, or the closest one: the first one with the smallest distance
nonisolated func nearestMonitor(to point: CGPoint, in monitors: NonEmptyArray<MonitorInfo>) -> MonitorInfo {
    monitors.rest.reduce(monitors.first) { nearest, monitor in
        point.distance(toOuterFrame: monitor.rect) < point.distance(toOuterFrame: nearest.rect) ? monitor : nearest
    }
}

/// Where a parked window goes: one pixel inside the bottom corner of its monitor's visible rect. The bottom left corner
/// needs the window's width: without it, the window goes to the bottom right corner
nonisolated func parkTopLeft(size: CGSize?, target: ParkTarget) -> CGPoint {
    // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
    let offset: CGFloat = target.isZoom ? 0 : 1
    let rect = target.monitor.visibleRect
    if target.corner == .bottomLeftCorner, let size {
        return CGPoint(x: rect.minX + offset - size.width, y: rect.maxY - offset)
    }
    return CGPoint(x: rect.maxX - offset, y: rect.maxY - offset)
}

/// Where the window is, relative to the rect of the monitor it's on now (#1492): (0, 0) is the monitor's top left corner,
/// (1, 1) its bottom right corner
nonisolated func proportionalPosition(of rect: Rect, monitors: NonEmptyArray<MonitorInfo>) -> CGPoint {
    let monitorRect = nearestMonitor(to: rect.center, in: monitors).rect
    let offset = rect.topLeftCorner - monitorRect.topLeftCorner
    return CGPoint(x: offset.x / monitorRect.width, y: offset.y / monitorRect.height)
}

/// Where an unparked window goes: its proportional position in `monitorRect`, moved left and up to fit at its last
/// floating size
nonisolated func unparkTopLeft(proportional: CGPoint, monitorRect: Rect, lastFloatingSize: CGSize?) -> CGPoint {
    let x = monitorRect.topLeftX + monitorRect.width * proportional.x
    let y = monitorRect.topLeftY + monitorRect.height * proportional.y
    // todo we probably should replace lastFloatingSize with proper floating window sizing
    // https://github.com/nikitabobko/AeroSpace/issues/1519
    let width = lastFloatingSize?.width ?? 0
    let height = lastFloatingSize?.height ?? 0
    return CGPoint(
        x: x.coerce(in: monitorRect.minX ... max(monitorRect.minX, monitorRect.maxX - width)),
        y: y.coerce(in: monitorRect.minY ... max(monitorRect.minY, monitorRect.maxY - height)),
    )
}

/// Where a floating window at `current` moves, nil if it stays. It stays on its workspace's monitor while the workspace is
/// shown there. Otherwise, it moves from the monitor it's on to the same relative position on the workspace's monitor
/// (visible rects), clamped to fit
nonisolated func floatingTopLeft(current: Rect, target: FloatingTarget) -> CGPoint? {
    let currentMonitor = nearestMonitor(to: current.center, in: target.monitors)
    if target.isShown && currentMonitor == target.monitor { return nil }
    let currentRect = currentMonitor.visibleRect
    let targetRect = target.monitor.visibleRect
    let x = targetRect.topLeftX + (current.topLeftX - currentRect.topLeftX) / currentRect.width * targetRect.width
    let y = targetRect.topLeftY + (current.topLeftY - currentRect.topLeftY) / currentRect.height * targetRect.height
    return CGPoint(
        x: x.coerce(in: targetRect.minX ... max(targetRect.minX, targetRect.maxX - current.width)),
        y: y.coerce(in: targetRect.minY ... max(targetRect.minY, targetRect.maxY - current.height)),
    )
}
