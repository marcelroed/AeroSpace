@testable import AppBundle
import AppKit
import Common
import Testing

// The AX quirks of the placements, through FakePlatform: it runs AxApp's code (PlacementState) against its windows
@Suite(.aeroSpaceGlobalState)
struct PlacementTest {
    @Test
    func aParkedWindowKeepsOnePixelOnTheMonitorButZoomDoesNot() {
        let workspace = setUpTree("h_tiles(1)", workspace: "a") // Not shown: its windows park
        let zoom = AppInfo(pid: 1, bundleId: KnownBundleId.zoom.rawValue, name: "zoom.us", execPath: nil, bundlePath: nil)
        fake.windows[2] = FakeWindow(app: zoom, rect: rect(100, 100, 400, 300), title: "2")
        _ = Window(id: 2, zoom, parent: workspace.existingRootTilingContainer.orDie(), weight: 1, index: nil)
        testWindow(1).rect = rect(100, 100, 400, 300)

        fake.apply(placements())

        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 1920, y: 1080)) // #527
    }

    /// A popup follows the workspace of its window server parent. Chromium keeps a bubble that opens while its window is
    /// parked at the screen's edge, where it would show on every workspace: it parks, and it goes back where it was before
    /// its parent unparks. So does a popup of that popup. A child window that its parent's park took off-screen stays
    /// there, and a popup without a parent (e.g. picture in picture) stays where it is
    @Test
    func aPopupFollowsTheWorkspaceOfItsParent() {
        let workspace = setUpTree("h_tiles(1) macos_popup(2 3 4 5)", workspace: "a") // Not shown: its windows park
        fake.parents = [2: 1, 3: 1, 5: 2]
        testWindow(1).rect = rect(100, 100, 400, 300)
        testWindow(2).rect = rect(1500, 900, 300, 150) // On screen
        testWindow(3).rect = rect(2100, 1200, 100, 50) // Off-screen along with its parent
        testWindow(4).rect = rect(500, 500, 300, 200) // No parent
        testWindow(5).rect = rect(1600, 950, 100, 50) // A popup of popup 2

        fake.apply(placements())

        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(testWindow(3).rect?.topLeftCorner, CGPoint(x: 2100, y: 1200))
        expectEqual(testWindow(4).rect?.topLeftCorner, CGPoint(x: 500, y: 500))
        expectEqual(testWindow(5).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(fake.calls(of: .park).map(\.windowId), [1, 2, 3, 5]) // The popups after their parents

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())

        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 1500, y: 900))
        expectEqual(testWindow(3).rect?.topLeftCorner, CGPoint(x: 2100, y: 1200))
        expectEqual(testWindow(4).rect?.topLeftCorner, CGPoint(x: 500, y: 500))
        expectEqual(testWindow(5).rect?.topLeftCorner, CGPoint(x: 1600, y: 950))
        // The popups before their parent: an AppKit child window moves along with its parent
        expectEqual(writes(), [2, 5, 1])

        fake.resetCalls()
        fake.apply(placements())
        expectEqual(fake.calls(of: .axRead).filter { $0.windowId != 1 }, []) // An unparked popup costs no AX call
    }

    /// A floating child window (e.g. an AppKit child window, a wxWidgets dialog) moves along with its parent. It parks
    /// before its parent, while it's where the user put it: after its parent's park, AppKit would keep a titled one at
    /// the screen's edge, and it would remember that. It unparks after its parent, which takes it along
    @Test
    func aFloatingChildWindowParksBeforeItsParentAndUnparksAfterIt() {
        let workspace = setUpTree("h_tiles(1) floating(4 2 3)", workspace: "a") // The child 4 before its parent 3
        fake.parents = [2: 1, 4: 3]
        fake.movesWithParent = [2, 4]
        testWindow(1).rect = rect(100, 100, 400, 300)
        testWindow(2).rect = rect(150, 150, 200, 100)
        testWindow(3).rect = rect(600, 300, 400, 300)
        testWindow(4).rect = rect(650, 350, 200, 100)

        fake.apply(placements())

        expectEqual(fake.calls(of: .park).map(\.windowId), [4, 2, 1, 3]) // The children before their parents
        expectEqual(writes(), [4, 2, 1, 3])

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())

        // The parents take their children along, then the children go back. Each in MRU order: 3 was bound last
        expectEqual(writes(), [3, 1, 2, 4])
        expectEqual(testWindow(3).rect?.topLeftCorner, CGPoint(x: 600, y: 300))
        expectEqual(testWindow(4).rect?.topLeftCorner, CGPoint(x: 650, y: 350))
        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 150, y: 150))
    }

    /// An app places its windows one after another, and a slow one (Finder: ~100 ms per window that moves to another
    /// monitor) would show the window that the user looks at last. The most recently used window goes first
    @Test
    func theMostRecentlyUsedWindowIsPlacedFirst() {
        setUpTree("v_accordion(1 2 *3 4)")
        #expect(testWindow(2).focusWindow())

        fake.apply(placements())

        expectEqual(writes(), [2, 3, 4, 1])
    }

    /// A child window that shows only because its parent's park took it to the screen's edge (AppKit keeps a titled one
    /// 40 points on screen) and that was parked already stays parked where it was before
    @Test
    func aParkedChildWindowThatItsParentsParkTookToTheEdgeParksAgain() {
        setUpTree("h_tiles(1) floating(2)", workspace: "a")
        fake.parents = [2: 1]
        testWindow(1).rect = rect(100, 100, 400, 300)
        testWindow(2).rect = rect(150, 150, 200, 100)
        fake.apply(placements())
        testWindow(2).rect = rect(1880, 1050, 200, 100) // AppKit moved it back on screen

        fake.resetCalls()
        fake.apply(placements())
        expectEqual(writes(), [2])
        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
    }

    /// The popup of a hidden app's window stays: macOS hides it with the app
    /// 1Password's popups (e.g. its always-on-top mini window) show on every workspace: they don't follow their parent
    @Test
    func aPopupOf1PasswordStaysOnEveryWorkspace() {
        setUpTree("h_tiles(1)", workspace: "a") // Not shown: its windows park
        let onePassword = AppInfo(pid: 1, bundleId: KnownBundleId._1password.rawValue, name: "1Password", execPath: nil, bundlePath: nil)
        fake.windows[2] = FakeWindow(app: onePassword, rect: rect(1500, 900, 400, 500), title: "2")
        _ = Window(id: 2, onePassword, parent: macosPopupWindowsContainer, weight: 1, index: nil)
        fake.parents = [2: 1]

        fake.apply(placements())

        expectEqual(fake.calls(of: .park).map(\.windowId), [1])
        expectEqual(fake.windows[2]?.rect?.topLeftCorner, CGPoint(x: 1500, y: 900))
    }

    @Test
    func aPopupOfAHiddenAppsWindowStays() {
        setUpTree("macos_hidden(1) macos_popup(2)", workspace: "a")
        fake.parents = [2: 1]
        testWindow(2).rect = rect(1500, 900, 300, 150)

        fake.apply(placements())

        expectEqual(fake.calls(of: .park).map(\.windowId), [1])
        expectEqual(testWindow(2).rect?.topLeftCorner, CGPoint(x: 1500, y: 900))
    }

    @Test
    func theBottomLeftCornerReadsTheSizeAgainWhenTheWindowParksAgain() {
        fake.windows[1] = FakeWindow(app: testApp, rect: rect(100, 100, 400, 300), title: "1")
        let target = parkTarget(.bottomLeftCorner, testMonitor)
        fake.apply([.park(1, target)])
        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 1 - 400, y: 1079))

        fake.windows[1]?.rect = rect(1 - 400, 1079, 600, 300) // The app made the window wider
        fake.apply([.park(1, target)])

        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 1 - 600, y: 1079))
    }

    /// A parked window is in its corner when its x is. macOS clamps the y of some apps' parked windows (Helium), and the
    /// next layouts must not write them again
    @Test
    func aParkedWindowIsInItsCornerWhenItsXIs() {
        let target = parkTarget(.bottomRightCorner, testMonitor)
        let rows: [(name: String, afterThePark: Rect, isWritten: Bool)] = [
            ("y clamped by macOS", rect(1919, 1046, 400, 300), false),
            ("x moved by the app", rect(1880, 1079, 400, 300), true),
        ]
        for row in rows {
            fake.windows[1] = FakeWindow(app: testApp, rect: rect(100, 100, 400, 300), title: "1")
            fake.apply([.park(1, target)])
            fake.windows[1]?.rect = row.afterThePark
            fake.resetCalls()

            fake.apply([.park(1, target)])

            let writes: [PlatformCall] = row.isWritten ? [.frame(1, topLeft: CGPoint(x: 1919, y: 1079), size: nil)] : []
            expectEqual(fake.calls, [.park(1, target), .axRead(1)] + writes, "\(row.name)")
        }
    }

    /// A park records the x it wrote: AxApp's shown job waits until the window server shows the unparked window away from
    /// it. A re-park that moves the window records the new x. A park that turned stale before its write records none:
    /// nothing waits then
    @Test
    func aParkRecordsTheXItWrote() {
        let monitors = NonEmptyArray(testMonitor, [rightTestMonitor])
        let park: Placement = .park(1, parkTarget(.bottomRightCorner, testMonitor, monitors))
        fake.windows[1] = FakeWindow(app: testApp, rect: rect(100, 100, 400, 300), title: "1")
        fake.apply([park])
        let first: CGFloat? = fake.windows[1]?.placement.cornerX
        fake.apply([.park(1, parkTarget(.bottomRightCorner, rightTestMonitor, monitors))]) // Its workspace moved to the right
        let second: CGFloat? = fake.windows[1]?.placement.cornerX
        expectEqual([first, second], [1919, 3839])

        var state = PlacementState(lastFloatingSize: nil)
        state.apply(park, to: StaleAfter(calls: 1), trustsLastSeen: false) // Stale at its write
        #expect(state.isParked)
        expectEqual(state.cornerX, nil)
    }

    /// The park remembers where the window was relative to the monitor it was on (#1492), and only once: the second park
    /// doesn't remember the corner (90a7c672). The unpark puts it at the same relative position on its workspace's monitor
    @Test
    func aParkRemembersThePositionOnceAndTheUnparkPutsItThereOnTheWorkspacesMonitor() {
        let monitors = NonEmptyArray(testMonitor, [rightTestMonitor])
        fake.windows[1] = FakeWindow(app: testApp, rect: rect(1920 + 192, 108, 400, 300), title: "1")
        let target = parkTarget(.bottomRightCorner, rightTestMonitor, monitors)
        fake.apply([.park(1, target)])
        fake.windows[1]?.rect = rect(3000, 900, 400, 300) // The app moved the parked window
        fake.apply([.park(1, target)])
        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 3839, y: 1079))

        fake.apply([.floating(1, FloatingTarget(monitor: testMonitor, monitors: monitors, isShown: true))])

        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 192, y: 108))
        #expect(!fake.isParked(1))
    }

    @Test
    func anUnparkedWindowFitsOnTheMonitorAtItsLastFloatingSize() {
        fake.windows[1] = FakeWindow(app: testApp, rect: rect(1728, 972, 400, 300), title: "1") // At 90 % of the monitor
        fake.apply([.park(1, parkTarget(.bottomRightCorner, testMonitor, isFloating: true))])

        fake.apply([.floating(1, FloatingTarget(monitor: testMonitor, monitors: NonEmptyArray(testMonitor), isShown: true))])

        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 1920 - 400, y: 1080 - 300)) // #1519
    }

    @Test
    func aFloatingWindowOnAnotherMonitorMovesToTheSameRelativePositionOnItsWorkspacesMonitor() {
        let monitors = NonEmptyArray(testMonitor, [rightTestMonitor])
        fake.windows[1] = FakeWindow(app: testApp, rect: rect(1920 + 192, 108, 400, 300), title: "1")
        let target = FloatingTarget(monitor: testMonitor, monitors: monitors, isShown: true)

        fake.apply([.floating(1, target)])
        expectEqual(fake.windows[1]?.rect?.topLeftCorner, CGPoint(x: 192, y: 108))

        fake.resetCalls()
        fake.apply([.floating(1, target)])
        expectEqual(fake.calls(of: .frame), []) // On its workspace's monitor, the window stays
    }

    /// A hidden app's window parked with its workspace stays parked while the workspace is shown, so that it goes back
    /// where it was once the app is unhidden
    @Test
    func aHiddenAppsWindowGoesBackWhereItWasOnceTheAppIsUnhidden() {
        let workspace = setUpTree("h_tiles() floating(1)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300)
        #expect(Workspace.get(byName: "b").focusWorkspace())
        world.platform.apply(placements())
        testWindow(1).move(to: workspace.containerCreatingIfNeeded(.macosHiddenApp)) // cmd-h

        #expect(workspace.focusWorkspace())
        world.platform.apply(placements())
        #expect(fake.isParked(1))

        testWindow(1).move(to: workspace.containerCreatingIfNeeded(.floating)) // Unhidden
        world.platform.apply(placements())
        expectEqual(testWindow(1).rect, rect(100, 100, 400, 300))
    }

    /// A macOS fullscreen window parked with its workspace: the park remembered its fullscreen frame. Once the workspace is
    /// shown, it's no longer parked, so that it stays where macOS puts it when the fullscreen ends
    @Test
    func aMacosFullscreenWindowIsNoLongerParkedOnceItsWorkspaceIsShown() {
        let workspace = setUpTree("h_tiles() macos_fullscreen(1)", workspace: "a")
        testWindow(1).rect = rect(0, 0, 1920, 1080)
        #expect(Workspace.get(byName: "b").focusWorkspace())
        world.platform.apply(placements())
        #expect(workspace.focusWorkspace())
        world.platform.apply(placements())

        testWindow(1).move(to: workspace.containerCreatingIfNeeded(.floating)) // The fullscreen ended
        testWindow(1).rect = rect(100, 100, 400, 300)
        world.platform.apply(placements())

        #expect(!fake.isParked(1))
        expectEqual(testWindow(1).rect, rect(100, 100, 400, 300))
    }

    /// A tile is read before its write, so that a tile at its frame isn't written again. A tile last seen at another frame
    /// than the layout's (by the last placement here, or by a read like the drag's in ResizeWithMouseTest), or parked, is
    /// written without the read
    @Test
    func aTileThatTheLayoutMovedIsWrittenWithoutARead() {
        let window = FakeWindow(app: testApp, rect: rect(0, 0, 400, 300), title: "1")
        fake.windows[1] = window
        let (left, right) = (rect(0, 0, 400, 300), rect(400, 0, 400, 300))
        func place(_ frame: Rect) -> [PlatformCall] {
            fake.resetCalls()
            fake.apply([.frame(1, topLeft: frame.topLeftCorner, size: frame.size)])
            return fake.calls
        }
        let write: (Rect) -> PlatformCall = { .frame(1, topLeft: $0.topLeftCorner, size: $0.size) }

        expectEqual(place(left), [.axRead(1)], "at its frame")
        expectEqual(place(right), [write(right)], "moved by the layout from where a read found it")
        expectEqual(place(left), [write(left)], "moved by the layout from where a write put it")
        expectEqual(place(left), [.axRead(1)], "at the same frame: the app may have moved it")
        fake.apply([.park(1, parkTarget(.bottomRightCorner, testMonitor))])
        expectEqual(place(left), [write(left)], "parked")
    }

    /// A trusting batch doesn't read a window that the last park sent to the bottom right corner's x: a parks job that
    /// writes nothing doesn't wait for the shown jobs either. A window that the app moved meanwhile stays there until P4.
    /// The bottom left corner's x depends on the size, which only a read tells. A park to another corner (e.g., a monitor
    /// was added on the right), or after a park whose write turned stale, reads and writes
    @Test
    func aTrustingBatchDoesntReadAWindowParkedInTheBottomRightCorner() {
        let monitors = NonEmptyArray(testMonitor, [rightTestMonitor])
        let bottomRight = parkTarget(.bottomRightCorner, testMonitor, monitors)
        let bottomLeft = parkTarget(.bottomLeftCorner, testMonitor, monitors)
        let otherMonitor = parkTarget(.bottomRightCorner, rightTestMonitor, monitors)
        let movedByTheApp = rect(1880, 1079, 400, 300)
        let rows: [(name: String, first: ParkTarget, movedTo: Rect?, next: ParkTarget, trusts: Bool, calls: [PlatformCall])] = [
            ("in its corner", bottomRight, nil, bottomRight, true, []),
            ("moved by the app", bottomRight, movedByTheApp, bottomRight, true, []),
            ("moved by the app, in P4", bottomRight, movedByTheApp, bottomRight, false, [.axRead(1), .frame(1, topLeft: CGPoint(x: 1919, y: 1079), size: nil)]),
            ("in the bottom left corner", bottomLeft, nil, bottomLeft, true, [.axRead(1)]),
            ("to the bottom left corner", bottomRight, nil, bottomLeft, true, [.axRead(1), .frame(1, topLeft: CGPoint(x: -399, y: 1079), size: nil)]),
            ("to another monitor's corner", bottomRight, nil, otherMonitor, true, [.axRead(1), .frame(1, topLeft: CGPoint(x: 3839, y: 1079), size: nil)]),
        ]
        for row in rows {
            fake.windows[1] = FakeWindow(app: testApp, rect: rect(100, 100, 400, 300), title: "1")
            fake.apply([.park(1, row.first)])
            if let movedTo = row.movedTo { fake.windows[1]?.rect = movedTo }
            fake.resetCalls()

            fake.apply([.park(1, row.next)], focus: nil, trustsLastSeen: row.trusts)

            expectEqual(fake.calls, [.park(1, row.next)] + row.calls, "\(row.name)")
        }

        var state = PlacementState(lastFloatingSize: nil)
        state.apply(.park(1, bottomRight), to: StaleAfter(calls: 1), trustsLastSeen: false) // Stale at its write
        let current = StaleAfter(calls: 100)
        state.apply(.park(1, bottomRight), to: current, trustsLastSeen: true)
        expectEqual(current.log.items, ["rect", "setFrame"], "after a park whose write turned stale")
    }

    /// A placement made stale by a newer write of the window stops before its next AX call. An unpark that didn't write the
    /// position leaves the window parked, so the next placement unparks it. Termination stops them the same way
    @Test
    func aStalePlacementStopsBeforeItsNextAxCallAndAStaleUnparkKeepsTheWindowParked() {
        var state = PlacementState(lastFloatingSize: nil)
        let target = FloatingTarget(monitor: testMonitor, monitors: NonEmptyArray(testMonitor), isShown: true)
        state.apply(.park(1, parkTarget(.bottomRightCorner, testMonitor)), to: StaleAfter(calls: 100), trustsLastSeen: false)

        let stale = StaleAfter(calls: 0)
        state.apply(.park(1, parkTarget(.bottomRightCorner, testMonitor)), to: stale, trustsLastSeen: false)
        state.apply(.frame(1, topLeft: .zero, size: CGSize(width: 400, height: 300)), to: stale, trustsLastSeen: false)
        state.apply(.floating(1, target), to: stale, trustsLastSeen: false)
        expectEqual(stale.log.items, [])

        let staleAtTheWrite = StaleAfter(calls: 1)
        state.apply(.floating(1, target), to: staleAtTheWrite, trustsLastSeen: false)
        expectEqual(staleAtTheWrite.log.items, [])
        #expect(state.isParked)

        let current = StaleAfter(calls: 100)
        state.apply(.floating(1, target), to: current, trustsLastSeen: false)
        #expect(!state.isParked)
        expectEqual(current.log.items.first, "setFrame")
    }

    // MARK: The parking desktop

    /// A park on the parking desktop moves the window as it is: no AX call. A window that the window server shows there
    /// already doesn't move again. Its unpark reads the tile (AX tells the frame of a window on another desktop), and
    /// only moves it back
    @Test
    func aWindowParksOnTheParkingDesktopAsItIsAndItsUnparkOnlyMovesItBack() {
        let workspace = setUpParkingOnSpace("h_tiles(1)", workspace: "a") // Not shown: its windows park
        testWindow(1).rect = rect(100, 100, 400, 300)
        #expect(workspace.focusWorkspace())
        fake.apply(placements())
        let tile = testWindow(1).rect
        #expect(Workspace.get(byName: "b").focusWorkspace())
        fake.resetCalls()

        fake.apply(placements())

        expectEqual(fake.windows[1]?.space, secondDesktop)
        expectEqual(fake.calls.filter { $0.kind != .park }, [.moveToSpace(1, secondDesktop)])
        expectEqual(testWindow(1).rect, tile)
        #expect(!fake.isParked(1))

        fake.resetCalls()
        fake.apply(placements())
        expectEqual(fake.calls.filter { $0.kind != .park }, []) // There already

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())
        expectEqual(fake.calls, [.axRead(1), .moveToSpace(1, firstDesktop)])
        expectEqual(fake.windows[1]?.space, firstDesktop)

        fake.resetCalls()
        fake.apply(placements())
        expectEqual(fake.calls(of: .moveToSpace), []) // Back already
    }

    /// A window parked on the parking desktop whose workspace moved to another monitor meanwhile: its frame is written
    /// before it moves back, so that it shows at once where it belongs
    @Test
    func aParkedTileThatTheLayoutMovedIsWrittenBeforeItMovesBack() {
        let workspace = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300) // Not the layout's frame
        fake.apply(placements())
        expectEqual(fake.windows[1]?.space, secondDesktop)

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())

        expectEqual(fake.calls.map(\.kind), [.axRead, .frame, .moveToSpace])
        expectEqual(fake.windows[1]?.space, firstDesktop)
    }

    /// A floating window remembers its size when it parks on the parking desktop, for `layout floating`, and keeps its
    /// frame there: its unpark only moves it back
    @Test
    func aFloatingWindowParkedOnTheParkingDesktopKeepsItsFrame() {
        let workspace = setUpParkingOnSpace("h_tiles() floating(1)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300)

        fake.apply(placements())
        expectEqual(fake.windows[1]?.placement.lastFloatingSize, CGSize(width: 400, height: 300))
        expectEqual(fake.windows[1]?.space, secondDesktop)

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())
        expectEqual(fake.calls(of: .frame), [])
        expectEqual(testWindow(1).rect, rect(100, 100, 400, 300))
        expectEqual(fake.windows[1]?.space, firstDesktop)
    }

    /// A window that shows on every Space and a hidden app's window park in the corner
    @Test
    func someWindowsParkInTheCornerEvenWithTheParkingDesktop() {
        _ = setUpParkingOnSpace("h_tiles(1) floating(2) macos_hidden(3)", workspace: "a")
        for id: WindowId in [1, 2, 3] {
            testWindow(id).rect = rect(100, 100, 400, 300)
        }
        fake.windows[2]?.space = nil // On every Space

        fake.apply(placements())

        expectEqual(fake.windows[1]?.space, secondDesktop)
        for id: WindowId in [2, 3] {
            expectEqual(testWindow(id).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        }
        expectEqual(fake.windows[3]?.space, firstDesktop)
    }

    /// macOS moves the windows of an app only all together. An app with a window on a visible workspace keeps its other
    /// windows on the shown desktop, in the corner, and the other apps still park on the parking desktop
    @Test
    func anAppWithAShownWindowParksItsOtherWindowsInTheCorner() {
        let workspace = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        setUpTree("h_tiles(2)", workspace: "b") // Shown
        addWindow(3, of: otherApp, to: workspace)
        testWindow(1).rect = rect(100, 100, 400, 300)

        fake.apply(placements())

        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual([1, 2, 3].map { fake.windows[$0]?.space }, [firstDesktop, firstDesktop, secondDesktop])
    }

    /// The app's windows were all parked on the parking desktop, and one shows now: the other one is written to the corner
    /// before it comes back along with the app. Once none shows, both park on the parking desktop again
    @Test
    func aParkedAppWhoseOneWindowShowsComesBackWithTheOtherOneInTheCorner() {
        _ = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        let other = setUpTree("h_tiles(2)", workspace: "c")
        for id: WindowId in [1, 2] { testWindow(id).rect = rect(100, 100, 400, 300) }
        fake.apply(placements())
        expectEqual([1, 2].map { fake.windows[$0]?.space }, [secondDesktop, secondDesktop])

        #expect(other.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements())
        expectEqual([1, 2].map { fake.windows[$0]?.space }, [firstDesktop, firstDesktop])
        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        let callsOf1 = fake.calls.filter { call in
            switch call {
                case .frame(1, _, _), .moveToSpace(1, _): true
                default: false
            }
        }
        expectEqual(callsOf1.map(\.kind), [.frame, .moveToSpace])

        #expect(Workspace.get(byName: "b").focusWorkspace())
        fake.apply(placements())
        expectEqual([1, 2].map { fake.windows[$0]?.space }, [secondDesktop, secondDesktop])
    }

    /// A macOS fullscreen window has its own Space, and a picture in picture window shows on every workspace: parking their
    /// app would take them along
    @Test(arguments: ["h_tiles(1) macos_fullscreen(2)", "h_tiles(1) macos_popup(2)"])
    func anAppWithAWindowThatCantParkStays(_ tree: String) {
        _ = setUpParkingOnSpace(tree, workspace: "a")
        for id: WindowId in [1, 2] { testWindow(id).rect = rect(100, 100, 400, 300) }

        fake.apply(placements())

        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual([1, 2].map { fake.windows[$0]?.space }, [firstDesktop, firstDesktop])
    }

    /// Without a parking desktop (e.g. a fullscreen app's Space is active, or the user removed the second desktop), the
    /// windows park in the corner
    @Test
    func withoutAParkingDesktopTheWindowsParkInTheCorner() {
        _ = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300)
        fake.parkingSpace = nil

        fake.apply(placements())

        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(fake.calls(of: .moveToSpace), [])
    }

    /// Once the parking desktop is gone (e.g. a fullscreen app's Space is active), a window that is still on it parks in
    /// the corner, then moves back
    @Test
    func aWindowOnTheParkingDesktopComesBackOnceThereIsNoParkingDesktop() {
        _ = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300)
        fake.apply(placements())
        expectEqual(fake.windows[1]?.space, secondDesktop)

        fake.parkingSpace = nil
        fake.resetCalls()
        fake.apply(placements())

        expectEqual(fake.calls.filter { $0.kind != .park && $0.kind != .axRead }.map(\.kind), [.frame, .moveToSpace])
        expectEqual(testWindow(1).rect?.topLeftCorner, CGPoint(x: 1919, y: 1079))
        expectEqual(fake.windows[1]?.space, firstDesktop)
    }

    /// The user switched to the parking desktop (or macOS did, to activate an app whose window was parked there): it's
    /// the active desktop now, and the first one parks. The shown windows come to the active desktop, and the parked
    /// ones leave it
    @Test
    func theWindowsFollowTheActiveDesktop() {
        _ = setUpParkingOnSpace("h_tiles(1)", workspace: "a")
        addWindow(2, of: otherApp, to: setUpTree("h_tiles()", workspace: "b")) // Shown
        testWindow(1).rect = rect(100, 100, 400, 300)
        fake.apply(placements())
        expectEqual(fake.windows[1]?.space, secondDesktop)

        (fake.shownSpace, fake.parkingSpace) = (secondDesktop, firstDesktop)
        fake.apply(placements())

        expectEqual(fake.windows[1]?.space, firstDesktop)
        expectEqual(fake.windows[2]?.space, secondDesktop)
    }

    /// A trusting batch (light session L5) doesn't read a tile already at its last frame or a floating window already on
    /// its single monitor: unparking from the parking desktop costs zero AX calls, and P4 (`trustsLastSeen: false`) catches
    /// any drift right after
    @Test
    func aTrustingBatchSkipsAxReadsForTilesAndFloatingWindowsAtTheirLastFrame() {
        let workspace = setUpParkingOnSpace("h_tiles(1) floating(2)", workspace: "a")
        testWindow(1).rect = rect(100, 100, 400, 300)
        testWindow(2).rect = rect(200, 200, 300, 200)
        #expect(workspace.focusWorkspace())
        fake.apply(placements())
        let tileFrame = testWindow(1).rect
        #expect(Workspace.get(byName: "b").focusWorkspace())
        fake.apply(placements())

        #expect(workspace.focusWorkspace())
        fake.resetCalls()
        fake.apply(placements(), focus: nil, trustsLastSeen: true)
        expectEqual(fake.calls(of: .axRead), [])
        expectEqual(fake.calls(of: .frame), [])
        expectEqual(fake.calls(of: .moveToSpace), [.moveToSpace(2, firstDesktop), .moveToSpace(1, firstDesktop)])

        // An app moves the tile behind AeroSpace's back: P4 reads it and puts it back
        testWindow(1).rect = rect(50, 50, 400, 300)
        fake.resetCalls()
        fake.apply(placements(), focus: nil, trustsLastSeen: false)
        expectEqual(fake.calls(of: .axRead, 1), [.axRead(1)])
        expectEqual(testWindow(1).rect, tileFrame)
    }

    /// ``PlacementState/plan(for:trustsLastSeen:spaces:)`` identifies placements that need no AX call on the
    /// app's thread: already-parked windows are no-ops, newly space-parked windows and trusting unparks at `lastFrame` are
    /// pure Space moves, and placements needing AX reads or writes stay on the app thread
    @Test
    func planIdentifiesNoopsPureSpaceMovesAndAxRequiredPlacements() {
        let frame = rect(0, 0, 1920, 1079)
        let otherFrame = rect(0, 0, 960, 1079)
        let cornerTarget = parkTarget(.bottomRightCorner, testMonitor)
        var target = cornerTarget
        target.onMacosSpace = true
        let floatingTarget = FloatingTarget(monitor: testMonitor, monitors: NonEmptyArray(testMonitor), isShown: true)
        var state = PlacementState(lastFloatingSize: frame.size)
        state.recordRead(frame)

        let shownSpaces = BatchSpaces(shown: firstDesktop, parking: secondDesktop, onParkingSpace: [])
        let parkedSpaces = BatchSpaces(shown: firstDesktop, parking: secondDesktop, onParkingSpace: [1])

        // Newly parking onto the parking desktop: pure Space move
        expectEqual(state.plan(for: .park(1, target), trustsLastSeen: true, spaces: shownSpaces), .moveToSpace(secondDesktop, parks: true))
        expectEqual(state.plan(for: .park(1, cornerTarget), trustsLastSeen: true, spaces: shownSpaces), .accessibility)
        expectEqual(state.plan(for: .park(1, target), trustsLastSeen: true, spaces: .none), .accessibility)

        var floatingPark = parkTarget(.bottomRightCorner, testMonitor, isFloating: true)
        floatingPark.onMacosSpace = true
        expectEqual(
            state.plan(for: .park(1, floatingPark), trustsLastSeen: true, spaces: shownSpaces),
            .moveToSpace(secondDesktop, parks: true, rememberSize: true),
        )

        // Already parked on the parking desktop, even during a full refresh
        state.recordSpaceMove(to: secondDesktop)
        expectEqual(state.plan(for: .park(1, target), trustsLastSeen: false, spaces: parkedSpaces), .noop)

        // Unparking back to the active desktop at the same frame: pure Space move on trusting batch, AX read on P4
        expectEqual(
            state.plan(for: .frame(1, topLeft: frame.topLeftCorner, size: frame.size), trustsLastSeen: true, spaces: parkedSpaces),
            .moveToSpace(firstDesktop, parks: false),
        )
        expectEqual(
            state.plan(for: .frame(1, topLeft: frame.topLeftCorner, size: frame.size), trustsLastSeen: false, spaces: parkedSpaces),
            .accessibility,
        )
        expectEqual(
            state.plan(for: .frame(1, topLeft: otherFrame.topLeftCorner, size: otherFrame.size), trustsLastSeen: true, spaces: parkedSpaces),
            .accessibility,
        )
        expectEqual(
            state.plan(for: .floating(1, floatingTarget), trustsLastSeen: true, spaces: parkedSpaces),
            .moveToSpace(firstDesktop, parks: false),
        )

        // Already on the active desktop at the same frame: no-op on trusting batch
        state.recordSpaceMove(to: firstDesktop)
        expectEqual(
            state.plan(for: .frame(1, topLeft: frame.topLeftCorner, size: frame.size), trustsLastSeen: true, spaces: shownSpaces),
            .noop,
        )
    }

    private func parkTarget(
        _ corner: OptimalHideCorner,
        _ monitor: MonitorInfo,
        _ monitors: NonEmptyArray<MonitorInfo>? = nil,
        isFloating: Bool = false,
    ) -> ParkTarget {
        ParkTarget(corner: corner, monitor: monitor, monitors: monitors ?? NonEmptyArray(monitor), isFloating: isFloating, isZoom: false, followsParent: false)
    }
}

/// A window at (100, 100, 400, 300) that turns stale after `calls` calls of ``isCurrent()``. It logs its AX calls
private struct StaleAfter: @MainActor PlacementWindow {
    let calls: Int
    let log = CallLog()

    func isCurrent() -> Bool {
        log.isCurrentCalls += 1
        return log.isCurrentCalls <= calls
    }

    func rect() -> Rect? {
        log.append("rect")
        return Rect(topLeftX: 100, topLeftY: 100, width: 400, height: 300)
    }

    func setFrame(topLeft: CGPoint?, size: CGSize?) -> Bool {
        guard isCurrent() else { return false }
        log.append("setFrame")
        return topLeft != nil
    }

    func moveToSpace(_ space: SpaceId, parks: Bool) -> Bool {
        guard isCurrent() else { return false }
        log.append("moveToSpace")
        return true
    }
}

private final class CallLog {
    var isCurrentCalls = 0
    var items: [String] = []

    func append(_ item: String) { items.append(item) }
}

/// The tree on workspace `workspace`, with a parking desktop. Workspace "b" is shown
@MainActor
private func setUpParkingOnSpace(_ spec: String, workspace: String) -> Workspace {
    let result = setUpTree(spec, workspace: workspace)
    (fake.shownSpace, fake.parkingSpace) = (firstDesktop, secondDesktop)
    #expect(Workspace.get(byName: "b").focusWorkspace())
    return result
}

private let otherApp = AppInfo(pid: 1, bundleId: "test.other", name: "Other", execPath: nil, bundlePath: nil)

@MainActor
private func addWindow(_ id: WindowId, of app: AppInfo, to workspace: Workspace) {
    fake.windows[id] = FakeWindow(app: app, rect: rect(100, 100, 400, 300), title: id.description)
    _ = Window(id: id, app, parent: workspace.rootTilingContainerCreatingIfNeeded(), weight: 1, index: nil)
}

/// The windows of the frame writes, in order
private func writes() -> [WindowId] {
    fake.calls.compactMap { if case .frame(let id, _, _) = $0 { id } else { nil } }
}
