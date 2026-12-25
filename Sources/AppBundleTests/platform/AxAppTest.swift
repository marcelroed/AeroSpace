@testable import AppBundle
import AppKit
import Common
import Foundation
import Synchronization
import Testing

// The actor and its executor without AX: the bodies are plain closures, and nothing subscribes. Creating an AxApp creates
// an app AXUIElement, which makes no AX call. Serialized: a test sets `isTerminating`, which every AxApp reads
@Suite(.serialized)
struct AxAppTest {
    @Test
    func postsAndAwaitedCallsRunInFifoOrderOnTheAppThread() async throws {
        let app = AxApp(pid: 0, threadName: "AxAppTest")
        let log = Log<String>()
        // A second poster on another thread meanwhile. Its posts keep their own order
        DispatchQueue.global().async {
            for i in 0 ..< 5000 {
                app.post { _ in log.append("other \(i) \(Thread.current.name ?? "")") }
            }
        }
        // Like a command: a write, then a read that must see it, then a write again
        var expected: [String] = []
        for i in 0 ..< 300 {
            app.post { _ in log.append("post \(i) \(Thread.current.name ?? "")") }
            if i.isMultiple(of: 2) {
                await app.run { _ in log.append("run \(i) \(Thread.current.name ?? "")") }
                expected += ["post \(i) AxAppTest", "run \(i) AxAppTest"]
            } else {
                try await app.call { _, _ in log.append("call \(i) \(Thread.current.name ?? "")") }
                expected += ["post \(i) AxAppTest", "call \(i) AxAppTest"]
            }
        }
        try await waitUntil { log.items.count == expected.count + 5000 }
        expectEqual(log.items.filter { !$0.hasPrefix("other") }, expected)
        expectEqual(log.items.filter { $0.hasPrefix("other") }, (0 ..< 5000).map { "other \($0) AxAppTest" })
    }

    @Test
    func aRunLoopCallbackOnTheAppThreadEntersTheActor() async throws {
        let app = AxApp(pid: 0, threadName: "AxAppTest")
        await app.run { app in
            // Like the AXObserver callback: a C callback on the app's run loop, with the unretained app as its context
            var context = unsafe CFRunLoopTimerContext(
                version: 0,
                info: Unmanaged.passUnretained(app).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil,
            )
            let timer = unsafe CFRunLoopTimerCreate(nil, CFAbsoluteTimeGetCurrent() + 0.01, 0, 0, 0, enterTheActor, &context)
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        }
        try await waitUntil { timerCallbackEnteredTheActor.load(ordering: .sequentiallyConsistent) }
    }

    @Test
    func theLastReleaseOnMainRunsTheDeinitOnTheAppThread() async throws {
        // Its own pid: the test watches the retain count of the app's element
        var app: AxApp? = AxApp(pid: 99999, threadName: "AxAppTest")
        let element: ElementRef? = await app?.run { ElementRef(element: $0.element) }
        let thread: ThreadRef? = await app?.run { _ in ThreadRef(thread: Thread.current) }
        // Block the app thread with a run loop timer: unlike a post, it doesn't retain the actor
        await app?.run { _ in
            let timer = unsafe CFRunLoopTimerCreate(nil, CFAbsoluteTimeGetCurrent(), 0, 0, 0, blockTheAppThread, nil)
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        }
        try await waitUntil { isAppThreadBlocked.load(ordering: .sequentiallyConsistent) }
        let retainCount = element.map { CFGetRetainCount($0.element) }
        app = nil // The last reference, dropped on main
        // The deinit didn't run here: the actor's storage (which holds the element) is still alive
        expectEqual(element.map { CFGetRetainCount($0.element) }, retainCount)
        appThreadGate.signal()
        try await waitUntil { thread?.thread.isFinished == true }
        // It ran on the app thread after the timer, then stopped the thread
        expectEqual(element.map { CFGetRetainCount($0.element) }, retainCount.map { $0 - 1 })
    }

    @Test
    func releasingTheActorStopsItsThreadAfterThePendingPosts() async throws {
        var app: AxApp? = AxApp(pid: 0, threadName: "AxAppTest")
        let thread: ThreadRef? = await app?.run { _ in ThreadRef(thread: Thread.current) }
        let gate = DispatchSemaphore(value: 0)
        let log = Log<Int>()
        app?.post { _ in gate.wait() }
        for i in 0 ..< 100 {
            app?.post { _ in log.append(i) }
        }
        app = nil // The posts retain the actor: its isolated deinit runs after them, and stops the thread
        gate.signal()
        try await waitUntil { thread?.thread.isFinished == true }
        expectEqual(log.items, Array(0 ..< 100))
    }

    @Test
    func aHungAppDoesntBlockAnotherApp() async {
        let hung = AxApp(pid: 0, threadName: "Hung")
        let healthy = AxApp(pid: 0, threadName: "Healthy")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        hung.post { _ in gate.wait() }
        expectEqual(await healthy.run { _ in 42 }, 42)
        #expect(healthy.postAndWait(timeout: .seconds(5)) { _ in })
    }

    @Test
    func anAbandonedCallReturnsAtOnceAndSkipsItsBody() async {
        let app = AxApp(pid: 0, threadName: "Hung")
        let gate = DispatchSemaphore(value: 0)
        let log = Log<String>()
        app.post { _ in gate.wait() }
        let outcome: String = await withTaskGroup(of: String.self) { group in
            group.addTask {
                do {
                    return "returned \(try await app.call { _, _ in log.append("body ran") })"
                } catch {
                    return "cancelled"
                }
            }
            try? await Task.sleep(for: .milliseconds(50)) // Most likely suspended in the call by now
            group.cancelAll()
            return await group.next() ?? ""
        }
        expectEqual(outcome, "cancelled") // While the app is still hung
        gate.signal()
        await app.run { _ in } // After the abandoned call's job
        expectEqual(log.items, [])
    }

    /// Once termination starts, a read that runs on the app's thread returns without running its body: the restore job
    /// waits behind it
    @Test
    func terminationSkipsTheBodiesOfTheReads() async {
        let app = AxApp(pid: 0, threadName: "AxAppTest")
        let log = Log<String>()
        isTerminating.store(true, ordering: .sequentiallyConsistent)
        defer { isTerminating.store(false, ordering: .sequentiallyConsistent) }

        let run: Int? = await app.run { _ in
            log.append("run")
            return 1
        }
        let call: Int? = try? await app.call { _, _ in
            log.append("call")
            return 1
        }

        expectEqual(run, nil)
        expectEqual(call, nil)
        expectEqual(log.items, [])
    }

    @Test
    func postAndWaitGivesUpOnAHungApp() { // RB-76
        let app = AxApp(pid: 0, threadName: "Hung")
        let gate = DispatchSemaphore(value: 0)
        app.post { _ in gate.wait() }
        #expect(!app.postAndWait(timeout: .milliseconds(50)) { _ in })
        gate.signal()
        #expect(app.postAndWait(timeout: .seconds(5)) { _ in })
    }

    /// Each layout parks every hidden window again, and in the steady state these parks move nothing
    @Test
    func aParksJobThatMovesNoWindowDoesntWaitForTheShownJobs() async {
        let hung = AxApp(pid: 0, threadName: "Hung")
        let parker = AxApp(pid: 0, threadName: "Parker")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        hung.post { _ in gate.wait() }
        let shownJobs = ShownJobs(deadline: .now() + .seconds(10))
        hung.postPlacements([], .shown(shownJobs, focus: nil, moves: nil), trustsLastSeen: false, spaces: .none)
        let target = ParkTarget(corner: .bottomRightCorner, monitor: testMonitor, monitors: NonEmptyArray(testMonitor), isFloating: false, isZoom: false, followsParent: false)
        parker.postPlacements([.park(1, target)], .parks(waitingFor: shownJobs), trustsLastSeen: false, spaces: .none) // The parker has no window 1

        let start: DispatchTime = .now()
        await parker.run { _ in } // After the parks job
        #expect(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds < 5_000_000_000)
    }

    /// pid-0 apps have no windows to write, so the parker calls what its first write calls (`AnimationsOff`)
    @Test
    func aParksJobsFirstWriteWaitsForEveryShownJobUntilTheDeadline() async throws {
        let slow = AxApp(pid: 0, threadName: "Slow")
        let hung = AxApp(pid: 0, threadName: "Hung")
        let parker = AxApp(pid: 0, threadName: "Parker")
        let slowGate = DispatchSemaphore(value: 0)
        let hungGate = DispatchSemaphore(value: 0)
        defer { hungGate.signal() }
        let log = Log<String>()

        slow.post { _ in
            slowGate.wait()
            log.append("the slow app wrote")
        }
        let shownJobs = ShownJobs(deadline: .now() + .seconds(10))
        slow.postPlacements([], .shown(shownJobs, focus: nil, moves: nil), trustsLastSeen: false, spaces: .none)
        parker.post { _ in
            shownJobs.wait()
            log.append("the parker writes")
        }
        try await Task.sleep(for: .milliseconds(50))
        expectEqual(log.items, [])
        slowGate.signal()
        try await waitUntil { log.items.count == 2 }
        expectEqual(log.items, ["the slow app wrote", "the parker writes"])

        hung.post { _ in hungGate.wait() }
        let start: DispatchTime = .now()
        let shownJobsWithAHungApp = ShownJobs(deadline: start + .milliseconds(100))
        hung.postPlacements([], .shown(shownJobsWithAHungApp, focus: nil, moves: nil), trustsLastSeen: false, spaces: .none)
        await parker.run { _ in shownJobsWithAHungApp.wait() }
        let waited = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        #expect(waited >= 100_000_000 && waited < 5_000_000_000, "waited \(waited) ns")
    }

    /// The native focus runs on its app's thread inside the app's shown job: after the app's earlier jobs, before the
    /// parks may go. A slow focus shows it: the parker would go meanwhile. pid-0 apps have no windows to write, so where
    /// the focus runs within the job (after its writes, before its on-screen wait) rests on the live measurement, see
    /// ``LivePlatform/apply(_:focus:trustsLastSeen:)``
    @Test
    func aShownJobGivesTheNativeFocusBeforeTheParksMayGo() async throws {
        let focused = AxApp(pid: 0, threadName: "Focused")
        let parker = AxApp(pid: 0, threadName: "Parker")
        let log = Log<String>()
        let shownJobs = ShownJobs(deadline: .now() + .seconds(10))

        focused.post { _ in log.append("an earlier job") }
        focused.postPlacements([], .shown(shownJobs, focus: { @Sendable _ in
            Thread.sleep(forTimeInterval: 0.05)
            log.append("the focus on \(Thread.current.name ?? "")")
        }, moves: nil), trustsLastSeen: false, spaces: .none)
        parker.post { _ in
            shownJobs.wait()
            log.append("the parks go")
        }

        try await waitUntil { log.items.count == 3 }
        expectEqual(log.items, ["an earlier job", "the focus on Focused", "the parks go"])
    }

    /// A window that comes back to the active desktop shows in front, then behind the windows it replaces: the moves of a
    /// switch go together, so that the old windows leave as the new ones come. The windows that come back go first
    @Test
    func theSpaceMovesOfABatchGoTogetherOnceEveryJobIsReady() {
        let operations = Log<SpaceMoveBatch.Operation>()
        let moves = SpaceMoveBatch(jobs: 2, deadline: .now() + .seconds(10)) { operations.append($0) }
        let (shown, parking) = (SpaceId(raw: 1), SpaceId(raw: 2))

        moves.move(SpaceMove(windowId: 10, pid: 7, space: parking, parks: true, isCurrent: { true }))
        moves.ready()
        expectEqual(operations.items, [])
        moves.move(SpaceMove(windowId: 20, pid: 7, space: shown, parks: false, isCurrent: { true }))
        moves.move(SpaceMove(windowId: 21, pid: 7, space: shown, parks: false, isCurrent: { false })) // A newer write of the window was posted
        moves.move(SpaceMove(windowId: 22, pid: 7, space: shown, parks: false, isCurrent: { true }))
        moves.ready()

        expectEqual(operations.items, [
            SpaceMoveBatch.Operation(windows: [20: 7, 22: 7], space: shown, parks: false),
            SpaceMoveBatch.Operation(windows: [10: 7], space: parking, parks: true),
        ])
        moves.waitUntilSent() // At once
        moves.move(SpaceMove(windowId: 30, pid: 7, space: parking, parks: true, isCurrent: { true })) // Late: it goes at once
        expectEqual(operations.items.last, SpaceMoveBatch.Operation(windows: [30: 7], space: parking, parks: true))
    }

    /// Dispatch completes before the window server changes the window's desktop.
    @Test
    func aDirectMoveStaysCurrentUntilArrivalOrANewerWrite() throws {
        let placements = WindowPlacements()
        placements[10] = PlacementState(lastFloatingSize: nil)
        let shown = SpaceId(raw: 1)
        let parking = SpaceId(raw: 2)
        let sent = Log<SpaceMoveBatch.Operation>()
        let batch = SpaceMoveBatch(jobs: 1, deadline: .now() + .seconds(10)) { sent.append($0) }
        let move = try #require(placements.beginSpaceMove(10, pid: 7, to: shown, parks: false))
        batch.move(move)
        batch.ready()
        var polls = 0
        batch.waitForArrival([move]) { _ in
            polls += 1
            return polls == 1 ? parking : shown
        }
        expectEqual(sent.items, [SpaceMoveBatch.Operation(windows: [10: 7], space: shown, parks: false)])
        expectEqual(polls, 2)

        let next = try #require(placements.beginSpaceMove(10, pid: 7, to: parking, parks: true))
        batch.waitForArrival([move]) { _ in
            Issue.record("A superseded move should never poll the window server")
            return shown
        }
        batch.move(move) // Late and stale
        expectEqual(sent.items.count, 1)
        placements.remove(10)
        #expect(!next.isCurrent())
    }

    /// An AX job can return before the other jobs submit their moves. Its move can still be superseded.
    @Test
    func aQueuedParkCanBeSupersededAfterItsAxJobEnds() {
        let placements = WindowPlacements()
        placements[10] = PlacementState(lastFloatingSize: nil)
        let sent = Log<SpaceMoveBatch.Operation>()
        let batch = SpaceMoveBatch(jobs: 1, deadline: .now() + .seconds(10)) { sent.append($0) }
        let generation = placements.beginAxWrite(10)
        batch.move(SpaceMove(windowId: 10, pid: 7, space: SpaceId(raw: 2), parks: true) { placements.isCurrent(10, generation) })
        placements.endAxWrite(10, generation)
        #expect(placements.isCurrent(10, generation))
        _ = placements.beginAxWrite(10)
        batch.ready()
        expectEqual(sent.items, [])
    }

    /// A hung app's shown job holds the other apps' moves until the deadline only
    @Test
    func theDeadlineSendsTheSpaceMovesOfTheReadyJobs() async throws {
        let operations = Log<SpaceMoveBatch.Operation>()
        let start: DispatchTime = .now()
        let moves = SpaceMoveBatch(jobs: 2, deadline: start + .milliseconds(100)) { operations.append($0) }
        moves.move(SpaceMove(windowId: 10, pid: 7, space: SpaceId(raw: 2), parks: true, isCurrent: { true }))
        moves.ready() // The other job never is

        moves.waitUntilSent()
        let waited = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        #expect(waited >= 100_000_000 && waited < 5_000_000_000, "waited \(waited) ns")
        expectEqual(operations.items, [SpaceMoveBatch.Operation(windows: [10: 7], space: SpaceId(raw: 2), parks: true)])

        // Without a waiter, the deadline sends them too
        let unwaited = SpaceMoveBatch(jobs: 1, deadline: .now() + .milliseconds(50)) { operations.append($0) }
        unwaited.move(SpaceMove(windowId: 11, pid: 7, space: SpaceId(raw: 2), parks: true, isCurrent: { true }))
        try await waitUntil { operations.items.count == 2 }
    }

    /// A space parks job comes before its app's shown job, and doesn't wait for the shown jobs: else an app with windows
    /// on both workspaces of a switch would hold the batch's moves until the deadline
    @Test
    func aSpaceParksJobDoesntWait() async {
        let hung = AxApp(pid: 0, threadName: "Hung")
        let parker = AxApp(pid: 0, threadName: "Parker")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        hung.post { _ in gate.wait() }
        let shownJobs = ShownJobs(deadline: .now() + .seconds(10))
        let moves = SpaceMoveBatch(jobs: 2, deadline: .now() + .seconds(10)) { _ in }
        hung.postPlacements([], .shown(shownJobs, focus: nil, moves: moves), trustsLastSeen: false, spaces: .none)
        parker.postPlacements([], .spaceParks(moves), trustsLastSeen: false, spaces: .none)

        let start: DispatchTime = .now()
        await parker.run { _ in } // After the space parks job
        #expect(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds < 5_000_000_000)
    }

    /// LivePlatform's routing of a batch's native focus. Without a shown job of its app, it must still run: focus follows
    /// mouse lays out nothing
    @Test
    func theNativeFocusRunsInItsAppsShownJobOrAlone() {
        let rows: [(name: String, shownApps: [pid_t], route: NativeFocusRoute)] = [
            ("its app shows a window", [1, 2], .shownJob(of: 2)),
            ("its app's windows only park", [1], .alone),
            ("focus follows mouse", [], .alone),
        ]
        for row in rows {
            expectEqual(NativeFocusRoute(focusedApp: 2, shownApps: row.shownApps), row.route, "\(row.name)")
        }
    }

    @Test
    func theWaitForAnUnparkedTileEndsOnceItLeftItsCornerClosedOrWasWrittenAgain() {
        let cornerX: CGFloat = 1919
        // The window server's x of the window, one per lookup, the last one repeated
        let rows: [(name: String, shown: [CGFloat?], isCurrent: Bool, lookups: Int)] = [
            ("left its corner", [cornerX, cornerX, 0], true, 3),
            ("put a bit off its frame by the app", [cornerX, 2], true, 2),
            ("closed", [cornerX, nil], true, 2),
            ("written again, or termination started", [cornerX], false, 0),
        ]
        for row in rows {
            var lookups = 0
            let start: DispatchTime = .now()
            let unparked = UnparkedTile(windowId: 1, cornerX: cornerX, isCurrent: { row.isCurrent })
            waitUntilOnScreen([unparked], until: .now() + .seconds(10)) { _ in
                defer { lookups += 1 }
                return row.shown[min(lookups, row.shown.count - 1)]
            }
            expectEqual(lookups, row.lookups, "\(row.name)")
            #expect(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds < 5_000_000_000, "\(row.name)")
        }

        let start: DispatchTime = .now()
        let neverMoves = UnparkedTile(windowId: 1, cornerX: cornerX, isCurrent: { true })
        waitUntilOnScreen([neverMoves], until: start + .milliseconds(50)) { _ in cornerX }
        #expect(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds >= 50_000_000, "gives up at the deadline")
    }

    @Test
    func aWindowWriteMakesTheEarlierWritesOfTheSameWindowStale() {
        let generations = WindowPlacements()
        let placementOf1 = generations.beginAxWrite(1)
        let placementOf2 = generations.beginAxWrite(2)
        let attributeOf1 = generations.beginAxWrite(1)
        expectEqual(
            [generations.isCurrent(1, placementOf1), generations.isCurrent(2, placementOf2), generations.isCurrent(1, attributeOf1)],
            [false, true, true],
        )
        generations.endAxWrite(1, placementOf1) // A stale write's end keeps the newer write
        #expect(generations.isCurrent(1, attributeOf1))
        generations.endAxWrite(1, attributeOf1) // The last write's end forgets the window
        let newer = generations.beginAxWrite(1)
        expectEqual([generations.isCurrent(1, attributeOf1), generations.isCurrent(1, newer)], [false, true])
    }

    @Test
    func directMovesRespectQueuedAxWrites() throws {
        let placements = WindowPlacements()
        placements[1] = PlacementState(lastFloatingSize: nil)
        let space = SpaceId(raw: 2)
        let fast = try #require(placements.beginSpaceMove(1, pid: 7, to: space, parks: true))
        let ax1 = placements.beginAxWrite(1)
        let ax2 = placements.beginAxWrite(1)
        #expect(!fast.isCurrent())
        placements.endAxWrite(1, ax1)
        #expect(placements.beginSpaceMove(1, pid: 7, to: space, parks: true) == nil)
        expectEqual(placements.plan(for: .leave(1), trustsLastSeen: true, spaces: .none), .accessibility)
        placements.endAxWrite(1, ax2)
        expectEqual(placements.plan(for: .leave(1), trustsLastSeen: true, spaces: .none), .noop)
        #expect(placements.beginSpaceMove(1, pid: 7, to: space, parks: true) != nil)
    }

    @Test
    func aListingConsumesSkippedRefreshesExactlyOnce() {
        var listing = ListingState.running
        expectEqual(listing.skipIfRunning(), true)
        expectEqual(listing.skipIfRunning(), true)
        expectEqual(listing.finish(), true)
        expectEqual(listing.skipIfRunning(), false) // A request arriving after completion runs its own listing
        listing = .running
        expectEqual(listing.finish(), false)
        expectEqual(listing.skipIfRunning(), false)
    }

    @Test
    func axAppThreadsRunAtUserInteractiveQos() async {
        let app = AxApp(pid: 0, threadName: "AxAppQosTest")
        let qos = await app.run { _ in Thread.current.qualityOfService }
        expectEqual(qos, .userInteractive)
    }

    @Test
    func failedRegistrationsBackOffFrom1To60Seconds() { // RB-113
        let backoffs = RegistrationBackoffs(observing: NotificationCenter())
        let failedAt: ContinuousClock.Instant = .now
        let delays: [Int] = [1, 2, 4, 8, 16, 32, 60, 60]
        for (index, delay) in delays.enumerated() {
            backoffs.failed(1, now: failedAt)
            let retryAt = failedAt + .seconds(delay)
            #expect(backoffs.isBackingOff(1, now: retryAt - .milliseconds(1)), "failure \(index + 1)")
            #expect(!backoffs.isBackingOff(1, now: retryAt), "failure \(index + 1)")
        }
        backoffs.forget(1)
        backoffs.failed(1, now: failedAt)
        #expect(!backoffs.isBackingOff(1, now: failedAt + .seconds(1)), "a forgotten app starts over at 1 s")
    }

    @Test
    func launchingActivatingOrTerminatingAnAppForgetsItsFailedRegistrations() { // RB-113
        let center = NotificationCenter()
        let backoffs = RegistrationBackoffs(observing: center)
        let app = NSRunningApplication.current
        let otherPid = app.processIdentifier + 1
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ]
        let failedAt: ContinuousClock.Instant = .now
        for name in names {
            backoffs.failed(app.processIdentifier, now: failedAt)
            backoffs.failed(otherPid, now: failedAt)
            center.post(name: name, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: app])
            #expect(!backoffs.isBackingOff(app.processIdentifier, now: failedAt), "\(name.rawValue)")
            #expect(backoffs.isBackingOff(otherPid, now: failedAt), "\(name.rawValue): another app's")
        }
    }
}

nonisolated private let timerCallbackEnteredTheActor: Atomic<Bool> = Atomic(false)

nonisolated private func enterTheActor(_: CFRunLoopTimer?, _ info: UnsafeMutableRawPointer?) {
    guard let info = unsafe info else { return }
    // Traps unless the executor tells the runtime that this thread is the actor's (isIsolatingCurrentContext)
    let windowIds = unsafe Unmanaged<AxApp>.fromOpaque(info).takeUnretainedValue().assumeIsolated { $0.windowIds }
    timerCallbackEnteredTheActor.store(windowIds.isEmpty, ordering: .sequentiallyConsistent)
}

nonisolated private let isAppThreadBlocked: Atomic<Bool> = Atomic(false)
nonisolated private let appThreadGate: DispatchSemaphore = DispatchSemaphore(value: 0)

nonisolated private func blockTheAppThread(_: CFRunLoopTimer?, _: UnsafeMutableRawPointer?) {
    isAppThreadBlocked.store(true, ordering: .sequentiallyConsistent)
    appThreadGate.wait()
}

/// `AXUIElement` isn't Sendable. The test only reads its retain count, which is thread-safe
nonisolated private struct ElementRef: @unchecked Sendable {
    let element: AXUIElement
}

/// `Thread` isn't Sendable, but `isFinished` is safe to read from any thread
nonisolated private struct ThreadRef: @unchecked Sendable {
    let thread: Thread
}

nonisolated private final class Log<T: Sendable>: Sendable {
    private let _items: Mutex<[T]> = Mutex([])
    func append(_ item: T) { _items.withLock { $0.append(item) } }
    var items: [T] { _items.withLock { $0 } }
}

private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 500 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition())
}
