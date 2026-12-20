import AppKit
import Common
import PrivateApi
import Synchronization

func waitForAccessibilityPermission_nonCancellable() async {
    checkIsAeroSpaceApp("Check Accessibility permission")
    let model = world.ui.trayMenuModel
    let promptOptions = axTrustedCheckOptions(prompt: true) as CFDictionary
    let pollOptions = axTrustedCheckOptions(prompt: false) as CFDictionary
    while true {
        let prompt = model.axPermissionStatus == .waitingWithPrompt
        if AXIsProcessTrustedWithOptions(prompt ? promptOptions : pollOptions) {
            model.axPermissionStatus = .granted
            return
        }
        model.axPermissionStatus = .waiting
        if prompt {
            await resetAccessibility()
            if #available(macOS 27.3, *) {
                // macOS no longer shows its own prompt.
                showAccessibilityPermissionPrompt()
            }
        }
        if model.axPermissionStatus != .waiting { continue }
        let poll = Task.startUnstructured { try? await Task.sleep(for: .seconds(1)) }
        model.axPermissionPoll = poll
        await poll.value
        model.axPermissionPoll = nil
    }
}

func axTrustedCheckOptions(prompt: Bool) -> [String: Any] {
    var options: [String: Any] = [axTrustedCheckOptionPrompt: prompt]
    // Look up the 27.3 keys at runtime so we can still build with earlier SDKs.
    if #available(macOS 27.3, *),
       let bundle = CFBundleGetBundleWithIdentifier("com.apple.ApplicationServices" as CFString)
    {
        func constant(_ name: String) -> String? {
            guard let address = unsafe CFBundleGetDataPointerForName(bundle, name as CFString) else { return nil }
            return unsafe address.load(as: CFString.self) as String
        }
        if let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
           let value = constant("kAXTrustedCheckTargetAllApplications")
        {
            options[key] = value
        }
    }
    return options
}

/// A stale grant can still refer to an old signing certificate. Finish resetting before the user grants access again.
private func resetAccessibility() async {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            let process = try? Process.run(URL(filePath: "/usr/bin/tccutil"), arguments: ["reset", "Accessibility", aeroSpaceAppId])
            process?.waitUntilExit()
            continuation.resume()
        }
    }
}

// The AX attributes are read and written on the AX app threads
nonisolated protocol ReadableAttr: Sendable {
    associatedtype T
    var getter: @Sendable (AnyObject) -> T? { get }
    var key: String { get }
}

nonisolated protocol WritableAttr: ReadableAttr, Sendable {
    var setter: @Sendable (T) -> CFTypeRef? { get }
}

// Attribute names: kAX*Attribute constants in ApplicationServices/HIServices/AXAttributeConstants.h
nonisolated enum Ax {
    struct ReadableAttrImpl<T>: ReadableAttr {
        var key: String
        var getter: @Sendable (AnyObject) -> T?
    }

    struct WritableAttrImpl<T>: WritableAttr {
        var key: String
        var getter: @Sendable (AnyObject) -> T?
        var setter: @Sendable (T) -> CFTypeRef?
    }

    private static func readableString(_ key: String) -> ReadableAttrImpl<String> {
        ReadableAttrImpl(key: key, getter: { $0 as? String })
    }

    private static func readableBool(_ key: String) -> ReadableAttrImpl<Bool> {
        ReadableAttrImpl(key: key, getter: { $0 as? Bool })
    }

    private static func writableBool(_ key: String) -> WritableAttrImpl<Bool> {
        WritableAttrImpl(key: key, getter: { $0 as? Bool }, setter: { $0 as CFTypeRef })
    }

    private static func readableAxUiElementMock(_ key: String) -> ReadableAttrImpl<any AxUiElementMock> {
        ReadableAttrImpl(key: key, getter: { axUiElementOrNil($0) })
    }

    private static func readableAxUiElement(_ key: String) -> ReadableAttrImpl<AXUIElement> {
        ReadableAttrImpl(key: key, getter: axUiElementOrNil)
    }

    private static func writableAxValue<V: BitwiseCopyable & Sendable>(_ key: String, _ type: AXValueType, _ zero: V) -> WritableAttrImpl<V> {
        WritableAttrImpl(
            key: key,
            getter: {
                // The app can return a value of any type. AXValueGetValue returns false for an AXValue of another type
                guard CFGetTypeID($0) == AXValueGetTypeID() else { return nil }
                var raw = zero
                return unsafe AXValueGetValue($0 as! AXValue, type, &raw) ? raw : nil
            },
            setter: {
                var value = $0
                return unsafe AXValueCreate(type, &value) as CFTypeRef
            },
        )
    }

    static let parentWindowRecursive = readableAxUiElement(kAXWindowAttribute)
    static let titleAttr = readableString(kAXTitleAttribute)
    static let roleAttr = readableString(kAXRoleAttribute)
    static let subroleAttr = readableString(kAXSubroleAttribute)
    static let identifierAttr = readableString(kAXIdentifierAttribute)
    static let enabledAttr = readableBool(kAXEnabledAttribute)
    static let enhancedUserInterfaceAttr = writableBool("AXEnhancedUserInterface")
    static let minimizedAttr = writableBool(kAXMinimizedAttribute)
    static let isFullscreenAttr = writableBool("AXFullScreen")
    static let isFocused = readableBool(kAXFocusedAttribute)
    static let isMainAttr = writableBool(kAXMainAttribute)
    static let sizeAttr = writableAxValue(kAXSizeAttribute, .cgSize, CGSize.zero)
    static let topLeftCornerAttr = writableAxValue(kAXPositionAttribute, .cgPoint, CGPoint.zero)
    /// Returns windows visible on all monitors
    /// If some windows are located on not active macOS Spaces then they won't be returned
    static let windowsAttr: ReadableAttrImpl<[WindowIdAndAxUiElement]> = ReadableAttrImpl(
        key: kAXWindowsAttribute,
        getter: { ($0 as? NSArray)?.compactMap { axWindowOrNil($0 as AnyObject) } ?? [] },
    )
    /// ``windowsAttr`` without the window ids: each id is an AX call, see ``AxApp/windowId(of:)``
    static let windowElementsAttr: ReadableAttrImpl<[AXUIElement]> = ReadableAttrImpl(
        key: kAXWindowsAttribute,
        getter: { ($0 as? NSArray)?.compactMap { axUiElementOrNil($0 as AnyObject) } ?? [] },
    )
    /// Classification reads the element and its window ID separately so either call can report a timeout
    static let focusedWindowAttr = readableAxUiElementMock(kAXFocusedWindowAttribute)
    static let focusedWindowElementAttr = readableAxUiElement(kAXFocusedWindowAttribute)
    static let closeButtonAttr = readableAxUiElementMock(kAXCloseButtonAttribute)
    // Note! fullscreen is not the same as "zoom" (green plus)
    static let fullscreenButtonAttr = readableAxUiElementMock(kAXFullScreenButtonAttribute)
    // green plus
    static let zoomButtonAttr = readableAxUiElementMock(kAXZoomButtonAttribute)
    static let minimizeButtonAttr = readableAxUiElementMock(kAXMinimizeButtonAttribute)
}

nonisolated let kAXAeroSynthetic = "Aero.synthetic"

// `as! AXUIElement` doesn't check anything at runtime (it's a CoreFoundation type). Check the type ID instead. The dumps of
// the tests give their nested elements without this getter
nonisolated private func axUiElementOrNil(_ object: AnyObject) -> AXUIElement? {
    CFGetTypeID(object) == AXUIElementGetTypeID() ? (object as! AXUIElement) : nil
}

typealias WindowIdAndAxUiElement = (windowId: UInt32, ax: AXUIElement)

nonisolated private func axWindowOrNil(_ object: AnyObject) -> WindowIdAndAxUiElement? {
    guard let potentialWindow = axUiElementOrNil(object) else { return nil }
    // Filter out non-window objects (e.g. Finder's desktop)
    return potentialWindow.containingWindowId().map { ($0, potentialWindow) }
}

nonisolated extension AXUIElement: AxUiElementMock {
    func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? { getWithError(attr).value }

    /// Like ``get(_:)``, but tells why it failed: e.g. `.cannotComplete` after the AX timeout of a hung app
    func getWithError<Attr: ReadableAttr>(_ attr: Attr) -> (error: AXError, value: Attr.T?) {
        let state = signposter.beginInterval(#function, "attr: \(attr.key)")
        defer { signposter.endInterval(#function, state) }
        countAxCall("get \(attr.key)")
        var raw: AnyObject?
        let error = unsafe AXUIElementCopyAttributeValue(self, attr.key as CFString, &raw)
        return (error, error == .success ? raw.flatMap(attr.getter) : nil)
    }

    @discardableResult func set<Attr: WritableAttr>(_ attr: Attr, _ value: Attr.T) -> Bool {
        if serverArgs.isReadOnly { return false }
        let state = signposter.beginInterval(#function, "attr: \(attr.key)")
        defer { signposter.endInterval(#function, state) }
        guard let value = attr.setter(value) else { return false }
        countAxCall("set \(attr.key)")
        return AXUIElementSetAttributeValue(self, attr.key as CFString, value) == .success
    }

    func containingWindowId() -> CGWindowID? { containingWindowIdWithError().windowId }

    /// Like ``containingWindowId()``, but tells why it failed: e.g. `.cannotComplete` after the AX timeout of a busy app
    func containingWindowIdWithError() -> (error: AXError, windowId: CGWindowID?) {
        let state = signposter.beginInterval(#function)
        defer { signposter.endInterval(#function, state) }
        countAxCall("windowId")
        var cgWindowId = CGWindowID()
        let error = unsafe _AXUIElementGetWindow(self, &cgWindowId)
        return (error, error == .success && cgWindowId != kCGNullWindowID ? cgWindowId : nil)
    }
}

nonisolated extension AXUIElement {
    @discardableResult func perform(_ action: String) -> Bool {
        if serverArgs.isReadOnly { return false }
        countAxCall("perform \(action)")
        return AXUIElementPerformAction(self, action as CFString) == .success
    }

    /// One IPC for several attributes. A failed attribute comes back as an AXValue error
    func getMultiple(_ keys: [String], stopOnError: Bool = false) -> (AXError, [AnyObject]?) {
        countAxCall("getMultiple \(keys.joined(separator: ","))")
        var raw: CFArray?
        let error = unsafe AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, stopOnError ? .stopOnError : [], &raw)
        return (error, raw as? [AnyObject])
    }
}

nonisolated extension NSRunningApplication {
    /// The write of native focus. Counted with the AX calls
    func activateForNativeFocus() {
        countAxCall("activate")
        activate(options: []) // `.activateIgnoringOtherApps` has no effect since macOS 14
    }
}

/// How many AX calls AeroSpace made, per call and attribute (e.g. "set AXPosition"), for dogfooding: to see how many
/// window moves happen, read it in a debugger. It costs one lock per AX call, which is an IPC
nonisolated let axCallCounts: Mutex<[String: Int]> = Mutex([:])

nonisolated private func countAxCall(_ call: String) {
    axCallCounts.withLock { $0[call, default: 0] += 1 }
}
