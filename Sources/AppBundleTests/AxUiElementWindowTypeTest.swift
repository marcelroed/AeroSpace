@testable import AppBundle
import AppKit
import Common
import Testing

@Suite
struct AxUiElementWindowTypeTest {
    @Test
    func testAxDumpsExist() throws {
        #expect(try axDumpPaths().count > 0)
    }

    // Each dump is its own test case: a malformed dump fails its case instead of crashing the whole test run
    @Test(arguments: try axDumpPaths())
    func testAxDump(_ path: String) throws {
        try checkAxDump(axDumpsDir.appending(path: path))
    }

    @Test
    func aTimeoutDefersClassificationButAMissingAttributeStillCounts() {
        let app: OrderedJson.JsonDict = [:]
        var window: OrderedJson.JsonDict = ["AXSubrole": .string(kAXStandardWindowSubrole)]
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), .dialog)
        window["Aero.testTimeout"] = .string("AXSubrole")
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), nil)
        window["Aero.testTimeout"] = .string("AXFullScreenButton")
        expectEqual(window.getWindowType(axApp: app, .rex, .regular, .normalWindow), nil)
        window["Aero.testTimeout"] = nil
        window["AXFullScreenButton"] = .dict(["Aero.testTimeout": .string("AXEnabled")])
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), nil)
        window["AXFullScreenButton"] = .dict(["AXEnabled": .bool(true)])
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), .window)
    }

    @Test
    func aFocusedWindowIdTimeoutDefersPopupDetection() {
        let window: OrderedJson.JsonDict = [
            "Aero.axWindowId": .int(1), "AXSubrole": .string(kAXDialogSubrole), "AXFocused": .bool(false), "AXMain": .bool(false),
        ]
        var app: OrderedJson.JsonDict = ["AXFocusedWindow": .dict(["Aero.testTimeout": .string("Aero.axWindowId")])]
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), nil)
        app["AXFocusedWindow"] = .dict(["Aero.axWindowId": .int(1)])
        expectEqual(window.getWindowType(axApp: app, nil, .regular, .normalWindow), .dialog)
    }
}

nonisolated private let axDumpsDir = projectRoot.appending(path: "./axDumps")

/// Paths relative to `axDumpsDir`
nonisolated private func axDumpPaths() throws -> [String] {
    try FileManager.default.subpathsOfDirectory(atPath: axDumpsDir.path())
        .filter { !axDumpsDir.appending(path: $0).isDirectory && !$0.hasSuffix(".md") }
        .sorted()
}

private func checkAxDump(_ file: URL) throws {
    let rawJson = try #require(
        try JSONSerialization.jsonObject(with: Data.init(contentsOf: file), options: [.json5Allowed]) as? [String: Any],
        "The dump isn't a JSON object",
    )
    let json = try #require(orderedJsonOrNil(rawJson)?.asDictOrNil, "The dump contains a value that OrderedJson can't represent")
    let app = try #require(json["Aero.AXApp"]?.asDictOrNil, "Aero.AXApp is missing or isn't an object")
    let appBundleId = (rawJson["Aero.App.appBundleId"] as? String).flatMap { KnownBundleId.init(rawValue: $0) }
    // A dump without a level predates the level in debug-windows. Its window was on screen: the window server knew a level
    let windowLevel = try json["Aero.windowLevel"].map { try #require(MacOsWindowLevel.fromJson($0), "Invalid Aero.windowLevel") }
        ?? .normalWindow
    let activationPolicy = try #require(
        (rawJson["Aero.App.nsApp.activationPolicy"] as? String).flatMap(NSApplication.ActivationPolicy.from(string:)),
        "Aero.App.nsApp.activationPolicy is missing or unknown",
    )
    let expectedWindowType = try #require(
        (rawJson["Aero.AxUiElementWindowType"] as? String).flatMap(AxUiElementWindowType.init(rawValue:)),
        "Aero.AxUiElementWindowType is missing or unknown",
    )
    let expectedIsDialogHeuristic = try #require(
        rawJson["Aero.AxUiElementWindowType_isDialogHeuristic"] as? Bool,
        "Aero.AxUiElementWindowType_isDialogHeuristic is missing",
    )
    expectEqual(
        json.getWindowType(axApp: app, appBundleId, activationPolicy, windowLevel),
        expectedWindowType,
        "\(file.path()):0:0: AxUiElementWindowType doesn't match",
    )
    expectEqual(
        try json.isDialogHeuristic(appBundleId),
        expectedIsDialogHeuristic,
        "\(file.path()):0:0: AxUiElementWindowType_isDialogHeuristic doesn't match",
    )
    // Off-screen, the window server tells no level. Then the kind is unknown or right, never a guess: e.g. the browsers'
    // picture-in-picture windows, Slack's huddle popups and Outlook's reminder are popups only by their levels
    if let kind = json.getWindowType(axApp: app, appBundleId, activationPolicy, nil) {
        expectEqual(kind, expectedWindowType, "\(file.path()):0:0: AxUiElementWindowType doesn't match without the window level")
    }
}

/// Reports a malformed dump as an issue of the current test case. `dieT` would crash all tests
private func recordIssue<T>(_ message: String) -> T? {
    Issue.record(Comment(rawValue: message))
    return nil
}

extension OrderedJson.JsonDict: AxUiElementMock {
    public func getWithError<Attr: ReadableAttr>(_ attr: Attr) -> (error: AXError, value: Attr.T?) {
        if self["Aero.testTimeout"] == .string(attr.key) { return (.cannotComplete, nil) }
        return (.success, get(attr))
    }

    private func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? {
        guard let value = self[attr.key] else {
            return isSynthetic ? recordIssue("\(self) doesn't contain \(attr.key)") : nil
        }
        guard let value = value.rawValue else { return nil }
        // A nested element. AX gives the attribute's getter an AXUIElement, a dump gives a dictionary or a string
        if let element = axUiElementMockFromTestDump(value as AnyObject), let typed = element as? Attr.T { return typed }
        return attr.getter(value as AnyObject)
            ?? recordIssue("Value \(value) (of type \(Swift.type(of: value))) isn't convertible to \(attr.key)")
    }

    private var isSynthetic: Bool { self[kAXAeroSynthetic] != nil }

    public func containingWindowIdWithError() -> (error: AXError, windowId: CGWindowID?) {
        if self["Aero.testTimeout"] == .string("Aero.axWindowId") { return (.cannotComplete, nil) }
        guard let windowId = self["Aero.axWindowId"]?.asInt64OrNil else {
            return (.failure, recordIssue("\(self) doesn't contain Aero.axWindowId"))
        }
        return (.success, UInt32.init(exactly: windowId) ?? recordIssue("Aero.axWindowId \(windowId) isn't a window ID"))
    }
}

extension NSApplication.ActivationPolicy {
    static func from(string: String) -> NSApplication.ActivationPolicy? {
        switch string {
            case "regular": .regular
            case "accessory": .accessory
            case "prohibited": .prohibited
            default: nil
        }
    }
}

nonisolated extension URL {
    var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
}

/// nil if the value contains something that `OrderedJson` can't represent (e.g. a non-integer number), so that the test
/// of that dump fails instead of the whole test run
nonisolated private func orderedJsonOrNil(_ value: Any?) -> OrderedJson? {
    switch value {
        case let value as [String: Any?]:
            let dict = value.compactMapValues(orderedJsonOrNil)
            return dict.count == value.count ? .dict(OrderedJson.JsonDict(uniqueKeysWithValues: dict)) : nil
        case let value as [Any?]:
            let array = value.compactMap(orderedJsonOrNil)
            return array.count == value.count ? .array(array) : nil
        default:
            return OrderedJson.newScalarOrNil(value)
    }
}

/// AX elements in JSON dumps: either dictionaries or "AXUIElement(AxWindowId=…" strings. nil for any other value (a
/// malformed dump), so that the test of that dump fails instead of the whole test run
nonisolated private func axUiElementMockFromTestDump(_ a: AnyObject) -> (any AxUiElementMock)? {
    if let str = a as? String, let commaIndex = str.firstIndex(of: ",") {
        let windowId = UInt32.init(String(str.prefix(upTo: commaIndex)).removePrefix("AXUIElement(AxWindowId="))
        if let windowId {
            let dict: OrderedJson.JsonDict = ["Aero.axWindowId": .int(windowId), kAXAeroSynthetic: .bool(true)]
            return axUiElementMockFromTestDump(dict as AnyObject)
        }
    }
    if let dict = a as? OrderedJson.JsonDict { // Unbox from __SwiftValue
        return dict
    }
    return nil
}
