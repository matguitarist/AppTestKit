import AppKit

/// A snapshot run: the app started with `APP_SNAPSHOT=<folder>` shoots its pages, states and Settings tabs in light
/// and dark, prints one line per PNG, then "SNAPSHOT done <folder>", and quits. An app keeps what it shows and how
/// it gets there; this does the rest.
///
///     guard let run = SnapshotRun.requested(layout: { GridProbes.shared.write(to: $0.path, window: $1) }) else { return }
///     Task {
///         await run.start()
///         await run.shootPages(SidebarItem.allCases.map(\.rawValue)) { model.sidebar = SidebarItem(rawValue: $0)! }
///         await run.shoot("library-empty", show: { model.games = [] }, hide: { model.games = saved })
///         await run.shootSettings(tabs: SettingsTab.allCases.map(\.rawValue), open: { openSettings() },
///                                 select: { model.settingsTab = SettingsTab(rawValue: $0)! })
///         run.finish()
///     }
@MainActor
public final class SnapshotRun {
    /// What was asked for.
    public let request: SnapshotRequest
    /// How long a page gets to draw after it changes, before its capture.
    public var settle: Duration = .seconds(0.8)
    /// Writes the grid probes' file for each PNG: (layout file, window content size). The app's `GridProbes`.
    public var layout: (@MainActor (URL, CGSize) -> Void)?
    /// The grid probes' file for each PNG as bytes, given the window content size, written off the main thread:
    /// `{ GridProbes.shared.layoutData(window: $0) }`. Use it instead of `layout`, which writes on the main thread.
    public var layoutData: (@MainActor (CGSize) -> Data?)?

    /// Captures that wrote nothing ("SNAPSHOT failed …") or found no window ("SNAPSHOT no window") so far.
    public private(set) var failures = 0
    /// True once `finish` has run: later calls do nothing.
    public private(set) var isFinished = false
    /// What `finish` quits with: 0 when every capture was written, 1 otherwise.
    public var exitCode: Int32 { failures == 0 ? 0 : 1 }

    private let output: @MainActor (String) -> Void
    private let quit: @MainActor (Int32) -> Void
    private var wake: DisplayWake?
    private var savedAppearance: NSAppearance?
    private var hasSavedAppearance = false

    /// A run for `request`. `output` gets each line of the run's own; `quit` ends the app with the exit code:
    /// by default through `NSApp.terminate`, and the process exits with that code however the app quits.
    public init(request: SnapshotRequest,
                layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                output: @escaping @MainActor (String) -> Void = { print($0) },
                quit: @escaping @MainActor (Int32) -> Void = SnapshotRun.terminateApp) {
        self.request = request
        self.layout = layout
        self.layoutData = layoutData
        self.output = output
        self.quit = quit
    }

    /// A run whose `quit` doesn't take the exit code: the app's own quit decides how the process exits.
    public convenience init(request: SnapshotRequest,
                            layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                            layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                            output: @escaping @MainActor (String) -> Void = { print($0) },
                            quit: @escaping @MainActor () -> Void) {
        self.init(request: request, layout: layout, layoutData: layoutData, output: output, quit: { _ in quit() })
    }

    /// The run asked for in `env`, or nil when `APP_SNAPSHOT` isn't set. Snapshots never run against real data:
    /// without `APP_STORE` in /tmp, prints "SNAPSHOT refused: <refusal>", quits, and returns nil. In a snapshot run
    /// stdout becomes line-buffered, as in a self-test, so every line reaches the script at once and a crash keeps
    /// the lines before it.
    /// A refused run quits with 1.
    public static func requested(env: [String: String] = ProcessInfo.processInfo.environment,
                                 refusal: String = "set APP_STORE to a file in /tmp",
                                 layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                                 layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                                 output: @escaping @MainActor (String) -> Void = { print($0) },
                                 quit: @escaping @MainActor (Int32) -> Void = SnapshotRun.terminateApp) -> SnapshotRun? {
        guard let request = SnapshotRequest(env: env) else { return nil }
        SelfTest.printLinesAtOnce()
        guard TestRun.hasTestStore(env: env) else {
            output("SNAPSHOT refused: \(refusal)")
            quit(1)
            return nil
        }
        return SnapshotRun(request: request, layout: layout, layoutData: layoutData, output: output, quit: quit)
    }

    /// `requested` with a `quit` that doesn't take the exit code.
    public static func requested(env: [String: String] = ProcessInfo.processInfo.environment,
                                 refusal: String = "set APP_STORE to a file in /tmp",
                                 layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                                 layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                                 output: @escaping @MainActor (String) -> Void = { print($0) },
                                 quit: @escaping @MainActor () -> Void) -> SnapshotRun? {
        requested(env: env, refusal: refusal, layout: layout, layoutData: layoutData, output: output,
                  quit: { (_: Int32) in quit() })
    }

    /// True when `page` should be shot (`APP_SNAPSHOT_PAGES`).
    public func wants(_ page: String) -> Bool { request.wants(page) }

    /// True when `name`, or its `group` ("states", "sheets"), should be shot.
    public func wants(_ name: String, in group: String?) -> Bool { request.wants(name, in: group) }

    /// True when any of these should be shot.
    public func wantsAny(_ pages: [String]) -> Bool { request.wantsAny(pages) }

    /// The PNG for `name` in `appearance`.
    public func url(_ name: String, _ appearance: Appearance) -> URL { request.url(name, appearance) }

    /// `<name>.png`, with no look in its name.
    public func url(_ name: String) -> URL { request.url(name) }

    // MARK: Steps

    /// Gets the screen ready: wakes the display and keeps it on, makes the folder, gives the window `wait` to
    /// appear, and activates the app, since a first capture of an inactive window comes out dim. Then sizes the
    /// main window: `mainFrame` first when given (the saved frame is forgotten, so every run starts the same,
    /// whatever size or tiling the person's own window was saved with), then `APP_SNAPSHOT_MIN` (the window clamps
    /// to its content's smallest size) or `APP_SNAPSHOT_SIZE`.
    public func start(wait: Duration = .seconds(1.5), mainFrame: NSRect? = nil) async {
        wake = DisplayWake()
        saveAppearanceIfNeeded()
        let folder = request.folder
        await Self.makeFolder(folder)
        NSApp.activate()
        WindowShot.mainWindow()?.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: wait)
        NSApp.activate()
        guard let main = WindowShot.mainWindow() else { return }
        main.makeKeyAndOrderFront(nil)
        if let mainFrame {
            main.setFrameAutosaveName("")
            main.setFrame(mainFrame, display: true)
            try? await Task.sleep(for: .seconds(0.5))
        }
        if let size = request.size {
            main.setContentSize(size)
            main.center()
            try? await Task.sleep(for: .seconds(0.5))
        } else if request.smallest {
            main.setContentSize(NSSize(width: 1, height: 1))
            try? await Task.sleep(for: .seconds(0.5))
        }
    }

    /// Waits `settle`, or `duration` when given.
    public func pause(_ duration: Duration? = nil) async {
        try? await Task.sleep(for: duration ?? settle)
    }

    /// Takes `<name>-<appearance>.png` of `window`, the main window when nil. Prints "SNAPSHOT no window" when
    /// there is none. A capture that fails or finds no window makes the run exit with 1.
    @discardableResult
    public func capture(_ name: String, _ appearance: Appearance, window: NSWindow? = nil,
                        area: WindowShot.Area = .window, fallback: Bool = true) async -> WindowShot.Outcome {
        await take(url(name, appearance), window: window, area: area, fallback: fallback)
    }

    /// Takes `<name>.png` of `window`, the main window when nil, in the look the app has now: a shot taken once,
    /// with no -light or -dark in its name (a confirmation over Settings, a printed page). Prints
    /// "SNAPSHOT no window" when there is none.
    @discardableResult
    public func capture(_ name: String, window: NSWindow? = nil, area: WindowShot.Area = .window,
                        fallback: Bool = true) async -> WindowShot.Outcome {
        await take(url(name), window: window, area: area, fallback: fallback)
    }

    private func take(_ url: URL, window: NSWindow?, area: WindowShot.Area, fallback: Bool) async -> WindowShot.Outcome {
        guard let window = window ?? WindowShot.mainWindow() else {
            output("SNAPSHOT no window")
            failures += 1
            return .noWindow
        }
        let outcome = await WindowShot.capture(window, to: url, area: area, fallback: fallback, layout: layout,
                                               layoutData: layoutData, output: output)
        if outcome == .failed { failures += 1 }
        return outcome
    }

    /// Counts a capture the app took itself (`WindowShot.captureNow`): a failed one, or none, makes the run exit
    /// with 1.
    public func record(_ outcome: WindowShot.Outcome) {
        if outcome == .failed || outcome == .noWindow { failures += 1 }
    }

    /// Runs `body` in each requested appearance (light and dark by default, or the single one from
    /// `APP_SNAPSHOT_APPEARANCE`), with the look applied first.
    public func forEachAppearance(_ body: @MainActor (Appearance) async -> Void) async {
        saveAppearanceIfNeeded()
        for appearance in request.appearances {
            appearance.apply()
            await body(appearance)
        }
    }

    /// Every page asked for, in light then in dark: `select` shows it, then it settles and is shot as
    /// `<page>-<appearance>.png`. `window` picks the window per page (the main one by default).
    /// `group` ("states") shoots them all when it is on `APP_SNAPSHOT_PAGES`, as well as each by its name.
    /// `settle` gives a page its own time to draw (a sheet, a page that loads pictures); nil keeps `settle`.
    public func shootPages(_ pages: [String],
                           in group: String? = nil,
                           window: @MainActor (String) -> NSWindow? = { _ in nil },
                           area: WindowShot.Area = .window,
                           settle: @MainActor (String) -> Duration? = { _ in nil },
                           select: @MainActor (String) async -> Void) async {
        let wanted = pages.filter { wants($0, in: group) }
        guard !wanted.isEmpty else { return }
        await forEachAppearance { appearance in
            for page in wanted {
                await select(page)
                await pause(settle(page))
                await capture(page, appearance, window: window(page), area: area)
            }
        }
    }

    /// One state, when asked for: in each look, `show` sets it up, it settles, it is shot as
    /// `<name>-<appearance>.png`, and `hide` puts things back. When `hide` is nil, `show` runs only once before
    /// the second appearance. For a sheet, `window` returns `WindowShot.mainWindow()?.attachedSheet`.
    /// `when` is the name `APP_SNAPSHOT_PAGES` asks for when it isn't the file's (`"progress"` for
    /// `apps-progress-light.png`); `group` ("sheets") shoots it when the group is asked for too.
    public func shoot(_ name: String,
                      when key: String? = nil,
                      in group: String? = nil,
                      window: @MainActor () -> NSWindow? = { nil },
                      area: WindowShot.Area = .window,
                      settle: Duration = .seconds(1),
                      show: @MainActor () async -> Void = {},
                      hide: (@MainActor () async -> Void)? = nil) async {
        guard wants(key ?? name, in: group) else { return }
        var isFirst = true
        await forEachAppearance { appearance in
            if hide != nil || isFirst {
                await show()
                await pause(settle)
                isFirst = false
            } else if settle > .zero {
                await pause(min(settle, .milliseconds(200)))
            }
            await capture(name, appearance, window: window(), area: area)
            if let hide {
                await hide()
                await pause(.seconds(0.6))
            }
        }
    }

    /// Every Settings tab asked for ("settings" for all, or "settings-<tab>" for individual tabs): `open` opens the
    /// window, then in each look each tab is chosen with `select` and shot as `settings-<tab>-<appearance>.png`.
    /// `window` finds the Settings window; by default the front titled window that isn't the main one, a sheet or
    /// a panel. Closes the Settings window when done.
    public func shootSettings(tabs: [String],
                              open: @MainActor () -> Void,
                              select: @MainActor (String) async -> Void,
                              window: (@MainActor () -> NSWindow?)? = nil) async {
        let wantedTabs = tabs.filter { wants("settings-\($0)", in: "settings") }
        guard !wantedTabs.isEmpty else { return }
        let main = WindowShot.mainWindow()
        open()
        await pause(.seconds(1))
        var settingsWindow: NSWindow?
        await forEachAppearance { appearance in
            for tab in wantedTabs {
                await select(tab)
                await pause()
                let settings = window?() ?? WindowShot.otherWindow(excluding: [main])
                if settingsWindow == nil { settingsWindow = settings }
                await capture("settings-\(tab)", appearance, window: settings)
            }
        }
        (settingsWindow ?? window?() ?? WindowShot.otherWindow(excluding: [main]))?.close()
    }

    /// Prints "SNAPSHOT done <folder>" and quits with `exitCode`: 1 when a capture failed or found no window.
    /// Restores the previous app appearance and is safe to call more than once.
    public func finish() {
        guard !isFinished else { return }
        isFinished = true
        if hasSavedAppearance, let app = NSApp {
            app.appearance = savedAppearance
        }
        output("SNAPSHOT done \(request.folder.path)")
        wake = nil
        quit(exitCode)
    }

    private func saveAppearanceIfNeeded() {
        guard !hasSavedAppearance, let app = NSApp else { return }
        savedAppearance = app.appearance
        hasSavedAppearance = true
    }

    /// Closes sheets, since an open sheet refuses terminate and the run would wait forever, then quits; the process
    /// exits with 0, or by itself after `SelfTest.quitGrace` if the app's quit was cancelled.
    public static func terminateApp() {
        terminateApp(0)
    }

    /// `SelfTest.terminateApp`: quits, and the process exits with `code` however the app quits.
    public static func terminateApp(_ code: Int32) {
        SelfTest.terminateApp(code)
    }

    private nonisolated static func makeFolder(_ folder: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }.value
    }
}
