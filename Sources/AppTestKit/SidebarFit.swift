import AppKit

/// Whether a window's sidebar is where it belongs: its first row drawn, below the toolbar and inside the window.
/// A page taller than the window pushes the sidebar's rows under the toolbar, or out of sight, while the window and
/// its split view keep their normal size, so only the rows show it.
///
///     let sidebar = await SidebarFit.atSmallestSize()
///     check("the banner leaves the sidebar in place", sidebar.fits, sidebar.detail)
@MainActor
public struct SidebarFit {
    public let fits: Bool
    /// What was measured, for the check's detail.
    public let detail: String

    /// Shrinks the window to its smallest size, waits for the layout, measures, and puts the size back.
    public static func atSmallestSize(of window: NSWindow? = WindowShot.mainWindow(),
                                      settle: Duration = .seconds(1)) async -> SidebarFit {
        guard let window else { return SidebarFit(window: nil) }
        let frame = window.frame
        defer { window.setFrame(frame, display: true) }
        window.setContentSize(window.contentMinSize)
        try? await Task.sleep(for: settle)
        return SidebarFit(window: window)
    }

    /// Measures the window as it is. The sidebar is its leftmost list with rows.
    public init(window: NSWindow?) {
        guard let window, let content = window.contentView else {
            (fits, detail) = (false, "no window")
            return
        }
        let lists = Self.tables(in: content).filter { $0.numberOfRows > 0 }
        guard let list = lists.min(by: { Self.left($0) < Self.left($1) }) else {
            (fits, detail) = (false, "no list in the window")
            return
        }
        let row = list.convert(list.rect(ofRow: 0), to: nil)
        let area = window.contentLayoutRect
        let isDrawn = list.rowView(atRow: 0, makeIfNecessary: false) != nil && !list.visibleRect.isEmpty
        fits = isDrawn && row.minY >= area.minY && row.maxY <= area.maxY
        detail = "first row \(row.minY) to \(row.maxY) in \(area.minY) to \(area.maxY), \(isDrawn ? "drawn" : "not drawn")"
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables)
    }

    private static func left(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).minX }
}
