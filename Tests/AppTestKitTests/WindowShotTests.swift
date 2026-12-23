import AppKit
import os
import Testing
@testable import AppTestKit

@Suite("Screen areas hold only this app's windows")
struct ScreenAreaTests {
    func info(_ number: Int, pid: Int32, _ frame: CGRect, alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: number), kCGWindowOwnerPID as String: NSNumber(value: pid),
         kCGWindowBounds as String: frame.dictionaryRepresentation as NSDictionary, kCGWindowAlpha as String: NSNumber(value: alpha)]
    }

    @Test("other apps' windows and this app's windows behind are left out; back to front")
    func pieces() {
        let area = CGRect(x: 100, y: 100, width: 800, height: 600)
        let list = [
            info(1, pid: 99, CGRect(x: 0, y: 0, width: 2000, height: 2000)),    // a terminal over everything
            info(2, pid: 7, CGRect(x: 300, y: 50, width: 200, height: 120)),    // a popover reaching past the top
            info(3, pid: 7, CGRect(x: 2000, y: 2000, width: 50, height: 50)),   // a window elsewhere
            info(4, pid: 7, CGRect(x: 300, y: 150, width: 400, height: 300), alpha: 0),
            info(5, pid: 7, CGRect(x: 250, y: 100, width: 500, height: 300)),   // the sheet
            info(6, pid: 7, area),                                              // the window
            info(8, pid: 7, CGRect(x: 120, y: 120, width: 400, height: 400)),   // Settings, behind
        ]
        let pieces = WindowShot.pieces(target: 6, area: area, pid: 7, windows: list)
        #expect(pieces.map(\.number) == [6, 5, 2])
        #expect(WindowShot.pieces(target: 42, area: area, pid: 7, windows: list).isEmpty)
        // A helper window AppKit keeps for a sheet isn't one of the app's NSWindows; a menu is kept all the same.
        var menu = info(9, pid: 7, CGRect(x: 400, y: 300, width: 150, height: 200))
        menu[kCGWindowLayer as String] = NSNumber(value: 101)
        #expect(WindowShot.pieces(target: 6, area: area, pid: 7, windows: [menu] + list, known: [6, 2]).map(\.number) == [6, 2, 9])
    }

    @Test("pieces are drawn at their place, the front one on top, clear where no window is")
    func compose() throws {
        func solid(_ red: UInt8, _ width: Int, _ height: Int) -> CGImage {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()!
        }
        let area = CGRect(x: 10, y: 10, width: 100, height: 50)
        let data = try #require(WindowShot.compose([(solid(100, 160, 80), CGRect(x: 10, y: 10, width: 80, height: 40)),
                                                    (solid(250, 40, 20), CGRect(x: 20, y: 10, width: 20, height: 10))],
                                                   area: area, scale: 2))
        let image = try #require(NSBitmapImageRep(data: data))
        #expect(image.pixelsWide == 200 && image.pixelsHigh == 100)
        func pixel(_ x: Int, _ y: Int) -> [Int] {
            var values = [Int](repeating: 0, count: image.samplesPerPixel)
            image.getPixel(&values, atX: x, y: y)
            return values
        }
        func red(_ x: Int, _ y: Int) -> Int { pixel(x, y)[0] }
        func alpha(_ x: Int, _ y: Int) -> Int { pixel(x, y).last ?? -1 }
        #expect(red(30, 5) > 240)        // the front piece, top left (rows count down from the top)
        #expect(abs(red(100, 50) - 100) < 20)
        #expect(alpha(190, 90) == 0)     // no window there
    }

    @Test("screencapture through ProcessKit says false when it wrote nothing")
    func failedCapture() {
        let url = URL(fileURLWithPath: "/nonexistent-AppTestKit/\(UUID()).png")
        #expect(!WindowShot.screencapture(["-x", "-l", "0", url.path], writing: url))
    }

    @Test("a capture counts only when screencapture exits with 0 and leaves a real PNG", arguments: [
        ("/usr/bin/true", "png", true), ("/usr/bin/false", "png", false),
        ("/usr/bin/true", "empty", false), ("/usr/bin/true", "garbage", false), ("/usr/bin/true", "none", false),
    ])
    func checkedCapture(tool: String, file: String, counts: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "AppTestKit-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        switch file {
        case "png": try #require(Self.tinyPNG()).write(to: url)
        case "empty": try Data().write(to: url)
        case "garbage": try Data("not a picture".utf8).write(to: url)
        default: break
        }
        #expect(WindowShot.screencapture(["-x", url.path], writing: url, tool: tool) == counts)
        // A file that doesn't count isn't left behind for the next step to mistake for a capture.
        if !counts { #expect(!FileManager.default.fileExists(atPath: url.path)) }
    }

    @Test("the async screencapture checks the same way, off Swift's threads")
    func checkedCaptureAsync() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "AppTestKit-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try #require(Self.tinyPNG()).write(to: url)
        #expect(await WindowShot.screencapture(["-x", url.path], writing: url, tool: "/usr/bin/true"))
        #expect(!(await WindowShot.screencapture(["-x", url.path], writing: url, tool: "/usr/bin/false")))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let missing = URL(fileURLWithPath: "/nonexistent-AppTestKit/\(UUID()).png")
        #expect(!(await WindowShot.screencapture(["-x", "-l", "0", missing.path], writing: missing)))
    }

    static func tinyPNG() -> Data? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        return rep?.representation(using: .png, properties: [:])
    }

    @Test("a window taken with its popover covers their union; alone, its frame")
    func coverage() {
        let window = CGRect(x: 200, y: 432, width: 600, height: 428)
        let group = window.union(CGRect(x: 127, y: 513, width: 286, height: 146))
        #expect(WindowShot.coverage(width: 1346, height: 856, scale: 2, candidates: [window, group]) == group)
        #expect(WindowShot.coverage(width: 1200, height: 856, scale: 2, candidates: [window, group]) == window)
        #expect(WindowShot.coverage(width: 500, height: 500, scale: 2, candidates: [window, group]) == nil)
    }

    @Test("an AppKit frame is counted from the top of the main screen")
    func topLeft() {
        #expect(WindowShot.topLeft(CGRect(x: 80, y: 200, width: 1080, height: 720), primaryScreenTop: 1117)
                == CGRect(x: 80, y: 197, width: 1080, height: 720))
    }

    @Test("rectangle floors origins and ceils far edges for negative and fractional coordinates")
    func rectangleCoordinates() {
        #expect(WindowShot.rectangle(CGRect(x: 80, y: 200, width: 1080, height: 720), primaryScreenTop: 1117)
                == "80,197,1080,720")
        #expect(WindowShot.rectangle(CGRect(x: -10.4, y: 100.2, width: 200.3, height: 50.6), primaryScreenTop: 1000)
                == "-11,849,201,51")
        #expect(WindowShot.rectangle(CGRect(x: 10.2, y: 1100.1, width: 100.4, height: 100.4), primaryScreenTop: 1000)
                == "10,-201,101,101")
    }

    @Test("candidates include target ∪ attachedSheet and target ∪ nonMenuChildren when a menu is also open")
    func candidatesWithSheetAndMenu() {
        let target = WindowShot.Piece(number: 6, frame: CGRect(x: 100, y: 100, width: 400, height: 300))
        let sheet = WindowShot.Piece(number: 5, frame: CGRect(x: 80, y: 120, width: 460, height: 340))
        let menu = WindowShot.Piece(number: 9, frame: CGRect(x: 420, y: 80, width: 200, height: 420))
        let pieces = [target, sheet, menu]
        let known: Set<Int> = [6, 5]
        let targetAndSheet = target.frame.union(sheet.frame)
        let candidates = WindowShot.candidates(for: target, target: 6, pieces: pieces,
                                               known: known, attachedSheetFrame: sheet.frame)
        let matched = WindowShot.coverage(width: Int(targetAndSheet.width * 2),
                                          height: Int(targetAndSheet.height * 2),
                                          scale: 2,
                                          candidates: candidates)
        #expect(matched == targetAndSheet)
    }

    @Test("per-piece scale prefers the window's scale, then its screen, then the fallback")
    func perPieceScale() {
        let screens = [
            WindowShot.ScreenScale(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2),
            WindowShot.ScreenScale(frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), scale: 1),
        ]
        let windowScales = [10: CGFloat(1)]
        let knownPiece = WindowShot.Piece(number: 10, frame: CGRect(x: 50, y: 50, width: 200, height: 100))
        let menuOn1x = WindowShot.Piece(number: 99, frame: CGRect(x: 1500, y: 100, width: 150, height: 200))
        let offscreen = WindowShot.Piece(number: 77, frame: CGRect(x: 5000, y: 5000, width: 100, height: 100))
        #expect(WindowShot.scale(for: knownPiece, windowScales: windowScales, screenScales: screens, fallback: 2) == 1)
        #expect(WindowShot.scale(for: menuOn1x, windowScales: windowScales, screenScales: screens, fallback: 2) == 1)
        #expect(WindowShot.scale(for: offscreen, windowScales: windowScales, screenScales: screens, fallback: 2) == 2)
    }

    @Test("screenRect unions attachedSheet and owned popovers, and ignores unrelated popovers")
    @MainActor
    func screenRectSheetAndPopover() {
        let win = CGRect(x: 200, y: 200, width: 300, height: 200)
        let sheet = CGRect(x: 150, y: 180, width: 420, height: 260)
        let popover = CGRect(x: 450, y: 300, width: 120, height: 100)
        #expect(WindowShot.screenRect(windowFrame: win, sheetFrame: nil, popoverFrames: [], area: .automatic) == nil)
        #expect(WindowShot.screenRect(windowFrame: win, sheetFrame: sheet, popoverFrames: [], area: .window) == nil)
        #expect(WindowShot.screenRect(windowFrame: win, sheetFrame: sheet, popoverFrames: [], area: .automatic)
                == win.union(sheet))
        #expect(WindowShot.screenRect(windowFrame: win, sheetFrame: sheet, popoverFrames: [popover], area: .screen)
                == win.union(sheet).union(popover))

        _ = NSApplication.shared
        final class FakePopoverPanel: NSPanel {}
        let parent = NSWindow(contentRect: win, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: win, styleMask: [.titled], backing: .buffered, defer: false)
        let owned = FakePopoverPanel(contentRect: popover, styleMask: [.borderless], backing: .buffered, defer: false)
        let foreign = FakePopoverPanel(contentRect: popover, styleMask: [.borderless], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        owned.isReleasedWhenClosed = false
        foreign.isReleasedWhenClosed = false
        defer { parent.close(); other.close(); owned.close(); foreign.close() }
        parent.addChildWindow(owned, ordered: .above)
        other.addChildWindow(foreign, ordered: .above)
        owned.orderFront(nil)
        foreign.orderFront(nil)
        let found = WindowShot.ownedPopovers(of: parent, in: [owned, foreign])
        #expect(found.count == 1 && found.first === owned)
    }

    @Test("capture retry loop short-circuits immediately when Screen Recording permission is missing or denied")
    func shortCircuitOnDenial() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let skipped = await WindowShot.attemptCapture(retryDelay: .zero, canCapture: { false }) {
            calls.withLock { $0 += 1 }
            return .captured
        }
        #expect(!skipped && calls.withLock { $0 } == 0)

        var syncCalls = 0
        let syncDenied = WindowShot.attemptCaptureSync(retryDelay: 0, canCapture: { true }) {
            syncCalls += 1
            return .permissionDenied
        }
        #expect(!syncDenied && syncCalls == 1)

        let retryCalls = OSAllocatedUnfairLock(initialState: 0)
        let recovered = await WindowShot.attemptCapture(retryDelay: .zero, canCapture: { true }) {
            let attempt = retryCalls.withLock { $0 += 1; return $0 }
            return attempt == 2 ? .captured : .failed
        }
        #expect(recovered && retryCalls.withLock { $0 } == 2)
    }

    @Test("compose preserves the requested display color space")
    func composeColorSpace() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        let img = try #require(ctx.makeImage())
        let data = try #require(WindowShot.compose([(img, CGRect(x: 0, y: 0, width: 10, height: 10))],
                                                   area: CGRect(x: 0, y: 0, width: 10, height: 10),
                                                   scale: 2, colorSpace: p3))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let outputImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(outputImage.colorSpace?.name == CGColorSpace.displayP3)
    }
}
