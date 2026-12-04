import CoreGraphics

/// How the IDE splits its window (VS Code / Cursor desktop on any iPhone or iPad shape): computed from the window
/// size alone, so a rotation, Split View or Stage Manager resize simply plans again.
/// - The activity bar is a rail on the left when the window is wide or in landscape, a bar at the bottom on a
///   portrait phone.
/// - From `dockMinWidth` the explorer sits beside the editor (open files keep it open); below, it is a drawer over the
///   editor.
/// - The editor keeps at least `editorMinWidth`: the explorer gives up width first, then the agent panel turns into a
///   drawer.
/// - The status bar is left out on short windows (landscape phones), where every row counts.
struct IDELayoutPlan: Equatable {
    static let railWidth: CGFloat = 50
    static let dockMinWidth: CGFloat = 700
    static let editorMinWidth: CGFloat = 300
    static let explorerMinWidth: CGFloat = 200
    static let explorerMaxWidth: CGFloat = 420
    static let explorerDefaultWidth: CGFloat = 260
    /// The drag handle beside the docked explorer.
    static let explorerHandleWidth: CGFloat = 12
    /// The agent panel's drag bar (`resizableSplitBar`).
    static let agentHandleWidth: CGFloat = 22
    static let agentMinWidth: CGFloat = 240
    static let agentSideBySideMinWidth: CGFloat = 680
    static let statusBarMinHeight: CGFloat = 500

    var usesRail: Bool
    var explorerDocks: Bool
    var explorerWidth: CGFloat
    var agentSideBySide: Bool
    var agentWidth: CGFloat
    var showsStatusBar: Bool

    /// - Parameters:
    ///   - size: the window's content size.
    ///   - regularWidth: the horizontal size class is regular (iPad, large phones in landscape).
    ///   - dockExplorer: the user's setting (on by default).
    ///   - explorerOpen, agentOpen: what is shown now.
    ///   - explorerPreferredWidth: the width the user dragged the docked explorer to.
    ///   - agentRatio: the agent panel's share of the window (the user's drag).
    init(size: CGSize, regularWidth: Bool, dockExplorer: Bool, explorerOpen: Bool, explorerPreferredWidth: CGFloat,
         agentOpen: Bool, agentRatio: CGFloat) {
        let width = max(size.width, 0)
        usesRail = regularWidth || size.width > size.height
        let rail = usesRail ? Self.railWidth : 0
        explorerDocks = dockExplorer && width >= Self.dockMinWidth
        // The explorer never takes the editor's minimum, nor more than 42 % of the window.
        let explorerRoom = width - rail - Self.explorerHandleWidth - Self.editorMinWidth
        let explorerCap = min(Self.explorerMaxWidth, width * 0.42, max(explorerRoom, Self.explorerMinWidth))
        explorerWidth = min(max(explorerPreferredWidth, Self.explorerMinWidth), max(explorerCap, Self.explorerMinWidth)).rounded()
        let docked = explorerDocks && explorerOpen ? explorerWidth + Self.explorerHandleWidth : 0
        // The agent shares what is left with the editor; when the editor would get less than its minimum the agent
        // becomes a drawer instead.
        let left = width - rail - docked
        let wantedAgent = min(max(width * agentRatio, Self.agentMinWidth), max(Self.agentMinWidth, width * 0.65))
        let agentCap = left - Self.agentHandleWidth - Self.editorMinWidth
        agentSideBySide = agentOpen && width >= Self.agentSideBySideMinWidth && agentCap >= Self.agentMinWidth
        agentWidth = agentSideBySide ? min(wantedAgent, agentCap).rounded() : wantedAgent.rounded()
        showsStatusBar = usesRail && size.height >= Self.statusBarMinHeight
    }

    /// Width left for the editor column.
    func editorWidth(in size: CGSize, explorerOpen: Bool) -> CGFloat {
        size.width - (usesRail ? Self.railWidth : 0)
            - (explorerDocks && explorerOpen ? explorerWidth + Self.explorerHandleWidth : 0)
            - (agentSideBySide ? agentWidth + Self.agentHandleWidth : 0)
    }
}
