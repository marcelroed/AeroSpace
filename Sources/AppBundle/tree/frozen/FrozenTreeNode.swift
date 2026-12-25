import AppKit
import Common

enum FrozenTreeNode: Sendable {
    case container(FrozenContainer)
    case window(FrozenWindow)
}

struct FrozenContainer: Sendable {
    let children: [FrozenTreeNode]
    let mruStamp: UInt64
    let layout: Layout
    let orientation: Orientation
    let weight: CGFloat

    init(_ container: TilingContainer) {
        children = container.children.map {
            switch $0 {
                case let w as Window: .window(FrozenWindow(w))
                case let c as TilingContainer: .container(FrozenContainer(c))
                default: dieT("\($0.prettyDescription) can't be a child of a tiling container")
            }
        }
        mruStamp = container.mruStamp
        layout = container.layout
        orientation = container.orientation
        weight = getWeightOrNil(container) ?? 1
    }
}

struct FrozenWindow: Sendable {
    let id: WindowId
    let mruStamp: UInt64
    let weight: CGFloat

    init(_ window: Window) {
        id = window.windowId
        // A hidden app's windows temporarily rejoin the floating ones during restore. Keep them behind shown windows
        mruStamp = (window.parent as? Container)?.kind == .macosHiddenApp ? 0 : window.mruStamp
        weight = getWeightOrNil(window) ?? 1
    }
}

private func getWeightOrNil(_ node: TreeNode) -> CGFloat? {
    ((node.parent as? TilingContainer)?.orientation).map { node.getWeight($0) }
}
