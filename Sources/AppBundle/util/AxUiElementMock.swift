import AppKit

/// An AX element whose attributes can be read. Despite the name, it's not test-only: ``AXUIElement`` conforms in
/// production, and unit tests use elements parsed from JSON dumps
nonisolated protocol AxUiElementMock {
    func getWithError<Attr: ReadableAttr>(_ attr: Attr) -> (error: AXError, value: Attr.T?)
    func containingWindowIdWithError() -> (error: AXError, windowId: CGWindowID?)
}

nonisolated extension AxUiElementMock {
    var cast: AXUIElement { self as! AXUIElement }
}
