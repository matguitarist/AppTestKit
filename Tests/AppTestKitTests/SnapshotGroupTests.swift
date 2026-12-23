import AppKit
import ImageIO
import Testing
@testable import AppTestKit

@Suite("Snapshot groups, keys and once-only shots")
struct SnapshotGroupTests {
    let folder = URL(fileURLWithPath: "/tmp/s", isDirectory: true)

    @Test("a group on the list shoots every page in it; a name still shoots alone")
    func groups() {
        let request = SnapshotRequest(folder: folder, pages: ["states", "repair-billing"])
        #expect(request.wants("parts-low", in: "states"))
        #expect(request.wants("repair-billing", in: "sheets"))
        #expect(!request.wants("part-edit-sheet", in: "sheets"))
        #expect(!request.wants("parts-low", in: nil))
        #expect(SnapshotRequest(folder: folder).wants("anything", in: "sheets"))
    }

    @Test("a shot taken once is <name>.png")
    func onceName() {
        let request = SnapshotRequest(folder: folder)
        #expect(request.url("settings-sync-server-stop").path == "/tmp/s/settings-sync-server-stop.png")
    }
}

@MainActor
@Suite("SnapshotRun groups, keys and settle", .serialized)
struct SnapshotRunGroupTests {
    @Test("shoot(_:when:) asks the list for its key, not its file name")
    func key() async {
        _ = NSApplication.shared
        let run = SnapshotRun(request: SnapshotRequest(folder: URL(fileURLWithPath: "/tmp/s"), pages: ["apps-progress"]),
                              output: { _ in }, quit: {})
        var shown: [String] = []
        await run.shoot("apps-progress", when: "progress", show: { shown.append("progress") })
        await run.shoot("setup-summary", in: "sheets", show: { shown.append("setup") })
        #expect(shown.isEmpty)
    }

    @Test("shootPages takes a group and a settle time per page")
    func pagesInGroup() async {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        var lines: [String] = []
        let run = SnapshotRun(request: SnapshotRequest(folder: FileManager.default.temporaryDirectory
                                  .appending(path: "AppTestKit-\(UUID())"), pages: ["states"]),
                              output: { lines.append($0) }, quit: {})
        var shown: [String] = []
        var settled: [String] = []
        await run.shootPages(["parts-low", "parts-restock"], in: "states",
                             window: { _ in nil }, settle: { settled.append($0); return .zero }) { shown.append($0) }
        await run.shootPages(["log"]) { shown.append($0) }
        #expect(shown == ["parts-low", "parts-restock", "parts-low", "parts-restock"])
        #expect(settled == shown)
        #expect(lines.count == 4)
    }

    @Test("capture without a look writes <name>.png, or says there is no window")
    func captureOnce() async {
        _ = NSApplication.shared
        var lines: [String] = []
        let run = SnapshotRun(request: SnapshotRequest(folder: URL(fileURLWithPath: "/tmp/s")), output: { lines.append($0) }, quit: {})
        #expect(run.url("board-print").path == "/tmp/s/board-print.png")
        if WindowShot.mainWindow() == nil {
            #expect(await run.capture("board-print") == .noWindow)
            #expect(lines == ["SNAPSHOT no window"])
        }
    }

    @Test("APP_SNAPSHOT_APPEARANCE runs only the requested look, and finish is idempotent and restores appearance")
    func appearanceAndFinish() async {
        _ = NSApplication.shared
        let saved = NSApp.appearance
        let initial = NSAppearance(named: .aqua)
        NSApp.appearance = initial
        defer { NSApp.appearance = saved }

        var lines: [String] = []
        var quits = 0
        let run = SnapshotRun(request: SnapshotRequest(folder: URL(fileURLWithPath: "/tmp/s"), appearance: .dark),
                              output: { lines.append($0) }, quit: { _ in quits += 1 })
        var looks: [Appearance] = []
        await run.forEachAppearance { looks.append($0) }
        #expect(looks == [.dark])
        #expect(NSApp.appearance?.name == .darkAqua)

        run.finish()
        run.finish()
        #expect(run.isFinished)
        #expect(quits == 1)
        #expect(lines == ["SNAPSHOT done /tmp/s"])
        #expect(NSApp.appearance === initial)
    }

    @Test("shoot calls show once when hide is nil, and twice when hide is provided")
    func shootShowOnce() async {
        _ = NSApplication.shared
        let saved = NSApp.appearance
        defer { NSApp.appearance = saved }

        let run = SnapshotRun(request: SnapshotRequest(folder: URL(fileURLWithPath: "/tmp/s")),
                              output: { _ in }, quit: {})
        var showOnlyCount = 0
        await run.shoot("once", settle: .zero, show: { showOnlyCount += 1 })
        #expect(showOnlyCount == 1)

        var showWithHideCount = 0
        var hideCount = 0
        await run.shoot("toggle", settle: .zero, show: { showWithHideCount += 1 }, hide: { hideCount += 1 })
        #expect(showWithHideCount == 2)
        #expect(hideCount == 2)
    }

    @Test("shootSettings filters individual settings-<tab> pages and closes the Settings window when done")
    func settingsFilterAndClose() async {
        _ = NSApplication.shared
        let saved = NSApp.appearance
        defer { NSApp.appearance = saved }

        let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
        settingsWindow.isReleasedWhenClosed = false
        defer { settingsWindow.close() }

        let folder = FileManager.default.temporaryDirectory.appending(path: "AppTestKit-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = SnapshotRun(request: SnapshotRequest(folder: folder, pages: ["settings-general", "settings-sync"]),
                              output: { _ in }, quit: {})
        run.settle = .zero
        var opened = 0
        var selected: [String] = []
        await run.shootSettings(tabs: ["general", "appearance", "sync"],
                                open: { opened += 1; settingsWindow.makeKeyAndOrderFront(nil) },
                                select: { selected.append($0) },
                                window: { settingsWindow })
        #expect(opened == 1)
        #expect(selected == ["general", "sync", "general", "sync"])
        #expect(!settingsWindow.isVisible)
        run.finish()
    }
}
