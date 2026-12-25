import AppKit
import Common

struct FrozenMonitor: Sendable {
    let topLeftCorner: CGPoint
    let visibleWorkspace: String

    init(_ monitor: MonitorInfo) {
        topLeftCorner = monitor.rect.topLeftCorner
        visibleWorkspace = monitor.activeWorkspace.name
    }
}

struct FrozenWorkspace: Sendable {
    let name: String
    let monitor: FrozenMonitor // todo drop this property, once monitor to workspace assignment migrates to TreeNode
    /// nil: the workspace had no root container
    let rootTilingNode: FrozenContainer?
    /// Followed by the macOS unconventional windows. They are restored as floating and will get fixed by normalizations
    let floatingWindows: [FrozenWindow]

    init(_ workspace: Workspace) {
        name = workspace.name
        monitor = FrozenMonitor(workspace.workspaceMonitor)
        rootTilingNode = workspace.existingRootTilingContainer.map(FrozenContainer.init)
        let kinds: [ContainerKind] = [.floating, .macosHiddenApp, .macosFullscreen]
        floatingWindows = kinds.flatMap { workspace.existingContainer($0)?.children ?? [] }.map { FrozenWindow($0 as! Window) }
    }
}

func cacheClosedWindowIfNeeded() {
    let allWs = Workspace.all
    let allWindowIds: Set<WindowId> = allWs.flatMap(\.allLeafWindowsRecursive).map(\.windowId).toSet()
    if allWindowIds.isSubset(of: world.closedWindowsCache.windowIds) {
        return // already cached
    }
    world.closedWindowsCache = FrozenWorld(
        workspaces: allWs.map { FrozenWorkspace($0) },
        monitors: world.monitors.all.map(FrozenMonitor.init),
        windowIds: allWindowIds,
    )
}

/// Restores the cached tree if any of the new windows is in it: windows that closed together (e.g. at the lock screen)
/// come back where they were. Returns the new windows that the cache knows: they skip on-window-detected
func restoreClosedWindowsCacheIfNeeded(newWindows: [Window]) -> Set<WindowId> {
    let cached = newWindows.map(\.windowId).filter(world.closedWindowsCache.windowIds.contains).toSet()
    if cached.isEmpty { return [] }
    let topLeftCornerToMonitor = Dictionary(grouping: world.monitors.all, by: { $0.rect.topLeftCorner })
    var recency: [(node: TreeNode, stamp: UInt64)] = []

    for frozenWorkspace in world.closedWindowsCache.workspaces {
        let workspace = Workspace.get(byName: frozenWorkspace.name)
        _ = topLeftCornerToMonitor[frozenWorkspace.monitor.topLeftCorner]?
            .singleOrNil()?
            .setActiveWorkspace(workspace)
        for frozenWindow in frozenWorkspace.floatingWindows {
            guard let window = Window.get(byId: frozenWindow.id) else { continue }
            window.move(to: workspace.containerCreatingIfNeeded(.floating))
            recency.append((window, frozenWindow.mruStamp))
        }
        let prevRoot = workspace.existingRootTilingContainer // Save prevRoot into a variable to avoid it being garbage collected earlier than needed
        let potentialOrphans = prevRoot?.allLeafWindowsRecursive ?? []
        prevRoot?.destroy()
        if let frozenRoot = frozenWorkspace.rootTilingNode {
            restoreTreeRecursive(frozenContainer: frozenRoot, parent: workspace, recency: &recency)
        }
        let restoredWindows = workspace.tilingWindows.toSet()
        for window in potentialOrphans where !restoredWindows.contains(window) {
            window.relayoutWindow(on: workspace, as: .window)
        }
    }

    // Every bind (including an orphan's relayout) made its window most recent. Replay the original order across
    // workspaces, since the order of an app's windows also determines where its next dialog opens. A container
    // can be more recent than all its remaining children if its most recent window closed before the snapshot
    for (node, _) in recency.sorted(by: { $0.stamp < $1.stamp }) {
        node.markAsMostRecentChild()
    }

    for monitor in world.closedWindowsCache.monitors {
        _ = topLeftCornerToMonitor[monitor.topLeftCorner]?
            .singleOrNil()?
            .setActiveWorkspace(Workspace.get(byName: monitor.visibleWorkspace))
    }
    return cached
}

private func restoreTreeRecursive(frozenContainer: FrozenContainer, parent: TreeNode, recency: inout [(node: TreeNode, stamp: UInt64)]) {
    let container = TilingContainer(
        parent: parent,
        weight: frozenContainer.weight,
        frozenContainer.orientation,
        frozenContainer.layout,
    )
    recency.append((container, frozenContainer.mruStamp))

    // Append in tree order. A window that hasn't come back yet leaves no hole in the child indices
    for child in frozenContainer.children {
        switch child {
            case .window(let w):
                guard let window = Window.get(byId: w.id) else { continue }
                window.move(to: container, weight: .value(w.weight))
                recency.append((window, w.mruStamp))
            case .container(let c):
                restoreTreeRecursive(frozenContainer: c, parent: container, recency: &recency)
        }
    }
}

// Consider the following case:
// 1. Close window
// 2. The previous step lead to caching the whole world
// 3. Change something in the layout
// 4. Lock the screen
// 5. The cache won't be updated because all alive windows are already cached
// 6. Unlock the screen
// 7. The wrong cache is used
//
// That's why we have to reset the cache every time layout changes. The layout can only be changed by running commands
// and with mouse manipulations
func resetClosedWindowsCache() {
    world.closedWindowsCache = FrozenWorld(workspaces: [], monitors: [], windowIds: [])
}
