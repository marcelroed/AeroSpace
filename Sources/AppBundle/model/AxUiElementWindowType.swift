import AppKit

nonisolated enum AxUiElementWindowType: String {
    case window
    case dialog
    /// Not even a real window
    case popup

    static func new(isWindow: Bool, isDialog: () throws -> Bool) rethrows -> AxUiElementWindowType {
        if !isWindow { return .popup }
        return try isDialog() ? .dialog : .window
    }
}

/// Missing attributes are evidence for the heuristics. A busy app that timed out tells us nothing.
nonisolated private struct AxClassificationTimeout: Error {}

// Covered by tests in ./axDumps in the repo root
nonisolated extension AxUiElementMock {
    private func read<Attr: ReadableAttr>(_ attr: Attr) throws(AxClassificationTimeout) -> Attr.T? {
        let (error, value) = getWithError(attr)
        if error == .cannotComplete { throw AxClassificationTimeout() }
        return value
    }

    private func readWindowId() throws(AxClassificationTimeout) -> CGWindowID? {
        let (error, id) = containingWindowIdWithError()
        if error == .cannotComplete { throw AxClassificationTimeout() }
        return id
    }

    // 'isDialogHeuristic' function name is referenced in the guide
    func isDialogHeuristic(_ id: KnownBundleId?) throws -> Bool {
        // Note: a lot of windows don't have title on startup. So please don't rely on the title

        if id == .iphonesimulator {
            return true
        }

        // Don't tile:
        // - Chrome cmd+f window ("AXUnknown" value)
        // - login screen (Yes fuck, it's also a window from Apple's API perspective) ("AXUnknown" value)
        // - XCode "Build succeeded" popup
        // - IntelliJ tooltips, context menus, drop downs
        // - macOS native file picker (IntelliJ -> "Open...") (kAXDialogSubrole value)
        //
        // Minimized windows or windows of a hidden app have subrole "AXDialog"
        if try read(Ax.subroleAttr) != kAXStandardWindowSubrole &&
            id != .qutebrowser // qutebrowser regular window has AXDialog subrole when decorations are disabled
        {
            return true
        }
        // Firefox: Picture in Picture window doesn't have minimize button.
        // todo. bug: when firefox shows non-native fullscreen, minimize button is disabled for all other non-fullscreen windows
        if id?.isFirefox == true, try read(Ax.minimizeButtonAttr)?.read(Ax.enabledAttr) != true {
            return true
        }
        if id == .photoBooth { return true }
        if id == .ghostty || id == .rex {
            let fullscreen = try read(Ax.fullscreenButtonAttr)
            // Rex terminals can disable both buttons when the toolbar moves. Settings has no fullscreen button,
            // even when the theme import picker disables its close button.
            if id == .rex && fullscreen == nil { return true }
            return try fullscreen?.read(Ax.enabledAttr) != true &&
                read(Ax.closeButtonAttr)?.read(Ax.enabledAttr) == true
        }
        // Heuristic: float windows without fullscreen button (such windows are not designed to be big)
        // - IntelliJ various dialogs (Rebase..., Edit commit message, Settings, Project structure)
        // - Finder copy file dialog
        // - System Settings
        // - Apple logo -> About this Mac
        // - Calculator
        // - Battle.net login dialog
        // Fullscreen button is presented but disabled:
        // - Safari -> Pinterest -> Log in with Google
        // - Kap screen recorder https://github.com/wulkano/Kap
        // - flameshot? https://github.com/nikitabobko/AeroSpace/issues/112
        // - Drata Agent https://github.com/nikitabobko/AeroSpace/issues/134
        if try read(Ax.fullscreenButtonAttr)?.read(Ax.enabledAttr) != true &&
            id != .gimp && // Gimp doesn't show fullscreen button

            // "Drag out" a tab out of Chrome window. Technically, it shouldn't be necessary, but
            // apparently there is some sort of race condition between users releasing mouse up and
            // Chrome reactivating the fullscreen button
            // todo: consider checking for fullscreen cirteria periodically (downside: will affect performance)
            id != .chrome &&

            id != .activityMonitor && // Activity Monitor doesn't show fullscreen button

            // Terminal apps and Emacs have an option to hide their title bars
            id != .alacritty && // ~/.alacritty.toml: window.decorations = "Buttonless"
            id != .kitty && // ~/.config/kitty/kitty.conf: hide_window_decorations titlebar-and-corners
            id != .wezterm &&
            id != .qutebrowser && // :set window.hide_decoration
            id != .iterm2 &&
            id != .emacs &&
            id?.isVscode != true && // "window.nativeFullScreen": false
            id != .steam
        {
            return true
        }
        return false
    }

    /// Why do we need to filter out non-windows?
    /// - "floating by default" workflow
    /// - It's annoying that the focus command treats these popups as floating windows
    func isWindowHeuristic(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) throws -> Bool {
        // E.g. 1Password's mini window and large type window: they're always on top. As popups, they stay where 1Password
        // puts them and show on every workspace
        if usesWindowLevel(id) && windowLevel != .normalWindow {
            return false
        }

        // Just don't do anything with "Ghostty Quick Terminal" windows.
        // Its position and size are managed by the Ghostty itself
        // https://github.com/nikitabobko/AeroSpace/issues/103
        // https://github.com/ghostty-org/ghostty/discussions/3512
        if id == .ghostty, try read(Ax.identifierAttr) == "com.mitchellh.ghostty.quickTerminal" {
            return false
        }

        if id == .xcode, try read(Ax.identifierAttr) == "open_quickly" {
            return false
        }

        if id == .iterm2, try read(Ax.fullscreenButtonAttr) == nil {
            return false
        }

        if activationPolicy == .accessory, id != .steam, try read(Ax.closeButtonAttr) == nil {
            return false
        }

        // Emacs child frames (posframes, corfu completion popups, etc.)
        // These are transient UI elements that should not be managed as windows.
        // https://github.com/nikitabobko/AeroSpace/issues/776
        if id == .emacs, try read(Ax.subroleAttr) == kAXFloatingWindowSubrole {
            return false
        }

        if id?.isFirefox != true {
            return try isWindowHeuristicOld(axApp: axApp)
        }

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch (AXSubrole == AXDialog)
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        // - Share window purple "pill" indicator https://github.com/nikitabobko/AeroSpace/issues/1101. Title is not empty
        // - Tooltips on links mouse hover in browsers (Chrome, Firefox)
        // - Tooltips on buttons (e.g. new tab, Extensions) mouse hover in browsers (Chrome, Firefox). Title is not empty
        // Make sure that the following AXWindow remain windows:
        // - macOS native file picker ("Open..." menu) (subrole == kAXDialogSubrole)
        // - telegram image viewer (subrole == kAXFloatingWindowSubrole)
        // - Firefox non-native video fullscreen (about:config -> full-screen-api.macos-native-full-screen -> false, subrole == AXUnknown)
        return try read(Ax.closeButtonAttr) != nil ||
            read(Ax.fullscreenButtonAttr) != nil ||
            read(Ax.zoomButtonAttr) != nil ||
            read(Ax.minimizeButtonAttr) != nil ||

            read(Ax.isFocused) == true ||  // 3 different ways to detect if the window is focused
            read(Ax.isMainAttr) == true ||
            axApp.read(Ax.focusedWindowAttr)?.readWindowId() == readWindowId() ||

            read(Ax.subroleAttr) == kAXStandardWindowSubrole
    }

    private func isWindowHeuristicOld(axApp: AxUiElementMock) throws -> Bool { // 0.18.3 hotfix
        let subrole = try read(Ax.subroleAttr)
        if subrole == kAXStandardWindowSubrole { return true }
        // Native file pickers and floating windows such as the Telegram image viewer can be real windows.
        // Finder reuses its Quick Look panel across workspaces. Keep that panel a popup.
        guard subrole == kAXDialogSubrole || subrole == kAXFloatingWindowSubrole else { return false }

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        if try read(Ax.closeButtonAttr) != nil ||
            read(Ax.fullscreenButtonAttr) != nil ||
            read(Ax.zoomButtonAttr) != nil ||
            read(Ax.minimizeButtonAttr) != nil ||
            read(Ax.isFocused) != false ||
            read(Ax.isMainAttr) != false ||
            axApp.read(Ax.focusedWindowAttr)?.readWindowId() == readWindowId()
        {
            return true
        }
        // Share window purple "pill" indicator has "Window" title https://github.com/nikitabobko/AeroSpace/issues/1101
        let title = try read(Ax.titleAttr) ?? ""
        return !title.isEmpty && title != "Window"
    }

    /// nil on an AX timeout or if the kind depends on an unknown level. The window server tells the levels of the
    /// on-screen windows only. A window that is minimized, of a hidden app or on another Space has none. Guessing would
    /// demote a picture-in-picture window to a window or a dialog, or make a window a popup (RB-85)
    func getWindowType(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) -> AxUiElementWindowType? {
        if windowLevel == nil && kindNeedsWindowLevel(id) { return nil }
        return try? AxUiElementWindowType.new(
            isWindow: isWindowHeuristic(axApp: axApp, id, activationPolicy, windowLevel),
            isDialog: { try isDialogHeuristic(id) },
        )
    }
}

/// The apps whose windows' kind depends on the window level, see ``AXUIElement/getWindowType(axApp:_:_:_:)``
nonisolated func kindNeedsWindowLevel(_ id: KnownBundleId?) -> Bool { usesWindowLevel(id) }

/// Slowly roll out windowLevel for applications for which we have the appropriate dumps
nonisolated private func usesWindowLevel(_ id: KnownBundleId?) -> Bool {
    switch id {
        case ._1password, .slack, .chrome, .braveBrowser, .screenstudio, .cleanshotx, .iterm2, .outlook, .codex, .wisprFlow, .finder: true
        case let id?: id.isFirefox
        case nil: false
    }
}

/// The CoreGraphics window layer (`kCGWindowLayer`) of an on-screen window
nonisolated enum MacOsWindowLevel: Sendable, Equatable {
    case normalWindow
    case alwaysOnTopWindow
    case unknown(windowLevel: Int)

    static func new(windowLevel: Int) -> MacOsWindowLevel {
        switch windowLevel {
            case 0: .normalWindow
            case 3: .alwaysOnTopWindow
            default: .unknown(windowLevel: windowLevel)
        }
    }

    static func fromJson(_ json: OrderedJson) -> MacOsWindowLevel? {
        switch json {
            case .string("normalWindow"): .normalWindow
            case .string("alwaysOnTopWindow"): .alwaysOnTopWindow
            case .int(let int): .new(windowLevel: Int(exactly: int).orDie())
            default: nil
        }
    }

    func toJson() -> OrderedJson {
        switch self {
            case .normalWindow: .string("normalWindow")
            case .alwaysOnTopWindow: .string("alwaysOnTopWindow")
            case .unknown(let layerNumber): .int(layerNumber)
        }
    }
}
