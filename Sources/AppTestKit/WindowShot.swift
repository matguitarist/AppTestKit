import AppKit
import CoreGraphics

/// Takes a PNG of one of the app's windows with screencapture, so glass, sidebars and materials look exactly as on
/// screen. That needs Screen Recording permission for the app that started this one (the terminal, or Claude).
/// Without it, draws the view hierarchy instead, which leaves sidebars and glass blank, and says so.
///
/// Each capture prints one line tools/snap.sh and people read: "SNAPSHOT <path>", "SNAPSHOT <path> (fallback: …)",
/// "SNAPSHOT failed <path>" or "SNAPSHOT no window".
@MainActor
public enum WindowShot {
    /// What part of the screen a capture takes.
    public enum Area: Sendable, Equatable {
        /// The window alone, without its shadow.
        case window
        /// The window's area of the screen, popovers reaching past its edge included: shows an attached sheet,
        /// an alert, a popover or a menu over it. Only this app's windows: the window is taken with what is attached
        /// to it and a menu over it is added, so a terminal or another app's window over this one stays out, and so
        /// do this app's windows behind it. Where no window is, the PNG is clear.
        case screen
        /// `.screen` when a sheet is attached or a popover is open, `.window` otherwise.
        case automatic
    }

    /// How a capture went.
    public enum Outcome: Sendable, Equatable {
        /// screencapture took the window.
        case captured
        /// Drawn from the view hierarchy: no Screen Recording permission. Sidebars and glass are blank.
        case drawn
        /// Nothing was written.
        case failed
        /// There was no window to take.
        case noWindow
    }

    /// Where each line goes when a capture isn't given its own `output`: stdout. `SnapshotRun` passes its own, so
    /// nothing needs to change this.
    public static var output: @MainActor (String) -> Void = { print($0) }

    /// The line printed when a capture falls back to drawing.
    public static let fallbackNote = "(fallback: no Screen Recording permission, sidebars and glass are blank)"

    /// How long one screencapture may take before it is stopped and tried again.
    public nonisolated static let screencaptureTimeout: Duration = .seconds(10)

    /// The app's main window: the frontmost ordered window that can become main and isn't a sheet.
    public static func mainWindow() -> NSWindow? {
        NSApp.orderedWindows.first { $0.canBecomeMain && !$0.isSheet }
    }

    /// The front visible window other than `excluded`: titled, not a sheet, not a panel (a menu bar icon has a panel
    /// of its own). Settings, a log window, a second window. `where` narrows it further.
    public static func otherWindow(excluding excluded: [NSWindow?] = [mainWindow()],
                                   where matches: (NSWindow) -> Bool = { _ in true }) -> NSWindow? {
        NSApp.orderedWindows.first { window in
            window.isVisible && !window.isSheet && window.styleMask.contains(.titled) && !(window is NSPanel)
                && !excluded.contains { $0 === window } && matches(window)
        }
    }

    /// The grid probes' file next to a PNG: `page-light.png` → `page-light-layout.json`.
    public nonisolated static func layoutURL(for png: URL) -> URL {
        png.deletingLastPathComponent().appending(path: png.deletingPathExtension().lastPathComponent + "-layout.json")
    }

    /// The window drawn from its views, as PNG data. Sidebars and glass come out blank.
    public static func drawPNG(_ window: NSWindow) -> Data? {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// screencapture's arguments: the window by number, or a screen rectangle.
    public nonisolated static func arguments(windowNumber: Int, screenRect: CGRect?, primaryScreenTop: CGFloat,
                                             path: String) -> [String] {
        guard let rect = screenRect else { return ["-x", "-o", "-l", String(windowNumber), path] }
        return ["-x", "-R", rectangle(rect, primaryScreenTop: primaryScreenTop), path]
    }

    /// "x,y,w,h" for screencapture -R: AppKit counts y up from the bottom of the main screen, screencapture down
    /// from its top. Uses `floor` on the origin and `ceil` on the far edges so negative or fractional coordinates
    /// never clip a pixel.
    public nonisolated static func rectangle(_ frame: CGRect, primaryScreenTop: CGFloat) -> String {
        let rect = topLeft(frame, primaryScreenTop: primaryScreenTop)
        let x = Int(floor(rect.minX))
        let y = Int(floor(rect.minY))
        let width = Int(ceil(rect.maxX)) - x
        let height = Int(ceil(rect.maxY)) - y
        return "\(x),\(y),\(width),\(height)"
    }

    /// AppKit's frame counted from the top of the main screen, as the window server counts.
    nonisolated static func topLeft(_ frame: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    // MARK: Internal preparation

    struct ScreenScale: Sendable {
        var frame: CGRect
        var scale: CGFloat
    }

    /// The window to take, screencapture's arguments for it, and the screen area when one is taken instead.
    struct Plan: Sendable {
        var window: Int
        var arguments: [String]
        var area: CGRect?
        var known: Set<Int>
        var scale: CGFloat
        var windowScales: [Int: CGFloat]
        var screenScales: [ScreenScale]
        var attachedSheetFrame: CGRect?
        var colorSpace: CGColorSpace
    }

    /// Shows the window, prepares layout bytes (or invokes `layout` when no `layoutData` is produced), removes an
    /// older PNG, and builds the capture plan.
    static func prepare(_ window: NSWindow, to url: URL, area: Area,
                        layout: (@MainActor (URL, CGSize) -> Void)?,
                        layoutData: (@MainActor (CGSize) -> Data?)?) -> (plan: Plan, layoutBytes: Data?) {
        // Another app can hide this one while snapshots run (computer use hides apps it doesn't control).
        // A hidden window can't be captured.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        let contentSize = window.contentView?.bounds.size ?? .zero
        let bytes = layoutData?(contentSize)
        if bytes == nil {
            layout?(layoutURL(for: url), contentSize)
        }
        try? FileManager.default.removeItem(at: url)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let rect = screenRect(of: window, area: area)
        let visibleWindows = NSApp.orderedWindows.filter(\.isVisible)
        let windowScales = Dictionary(
            visibleWindows.map { ($0.windowNumber, $0.backingScaleFactor) },
            uniquingKeysWith: { first, _ in first }
        )
        let screenScales = NSScreen.screens.map {
            ScreenScale(frame: topLeft($0.frame, primaryScreenTop: top), scale: $0.backingScaleFactor)
        }
        let sheetFrame = window.attachedSheet.map { topLeft($0.frame, primaryScreenTop: top) }
        let colorSpace = window.colorSpace?.cgColorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let plan = Plan(window: window.windowNumber,
                        arguments: arguments(windowNumber: window.windowNumber, screenRect: rect,
                                             primaryScreenTop: top, path: url.path),
                        area: rect.map { topLeft($0, primaryScreenTop: top) },
                        known: Set(visibleWindows.map(\.windowNumber)),
                        scale: window.backingScaleFactor,
                        windowScales: windowScales,
                        screenScales: screenScales,
                        attachedSheetFrame: sheetFrame,
                        colorSpace: colorSpace)
        return (plan, bytes)
    }

    static func ownedPopovers(of window: NSWindow, in windows: [NSWindow]) -> [NSWindow] {
        windows.filter { candidate in
            candidate.isVisible
                && String(describing: type(of: candidate)).contains("Popover")
                && (candidate.parent === window || window.childWindows?.contains { $0 === candidate } == true)
        }
    }

    static func screenRect(windowFrame: CGRect, sheetFrame: CGRect?, popoverFrames: [CGRect],
                           area: Area, hasScreens: Bool = true) -> CGRect? {
        switch area {
        case .window: return nil
        case .automatic where sheetFrame == nil && popoverFrames.isEmpty: return nil
        case .screen, .automatic:
            guard hasScreens else { return nil }
            var rect = windowFrame
            if let sheetFrame { rect = rect.union(sheetFrame) }
            return popoverFrames.reduce(rect) { $0.union($1) }
        }
    }

    private static func screenRect(of window: NSWindow, area: Area) -> CGRect? {
        let popovers = ownedPopovers(of: window, in: NSApp.orderedWindows)
        return screenRect(windowFrame: window.frame,
                          sheetFrame: window.attachedSheet?.frame,
                          popoverFrames: popovers.map(\.frame),
                          area: area,
                          hasScreens: !NSScreen.screens.isEmpty)
    }
}
