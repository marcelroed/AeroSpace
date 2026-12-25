@testable import AppBundle
import AppKit
import Common
import Testing

@Suite(.aeroSpaceGlobalState)
struct SecureInputPanelTest {
    @Test
    func reportsOnlyAValidSecureInputOwnerOnTheConsole() {
        let key = "kCGSSessionSecureInputPID"
        let other: [String: Any] = [kCGSessionOnConsoleKey: false, key: 123]
        expectEqual(secureInputOwnerPid(in: [other, [kCGSessionOnConsoleKey: true, key: 456]]), 456)
        for value in [0, -1, Int.max] {
            expectEqual(secureInputOwnerPid(in: [other, [kCGSessionOnConsoleKey: true, key: value]]), nil)
        }
        expectEqual(secureInputOwnerPid(in: [other]), nil)
    }

    /// The panel tells the user that the hotkeys don't work. Only its need is tested: a test creates no panel
    @Test
    func thePanelIsNeededWhileSecureInputBlocksTheActiveModesBindings() {
        let binding = HotkeyBinding(.option, .h, parseCommand("focus left").cmdOrDie)
        world.config.modes = [mainModeId: Mode(bindings: [binding.descriptionWithKeyCode: binding])]
        fake.isSecureInputEnabled = true
        #expect(SecureInputPanel.isNeeded)

        world.isEnabled = false
        #expect(!SecureInputPanel.isNeeded, "AeroSpace is disabled")
        world.isEnabled = true
        world.config.modes = [mainModeId: Mode(bindings: [:])]
        #expect(!SecureInputPanel.isNeeded, "the active mode has no bindings")
    }
}
