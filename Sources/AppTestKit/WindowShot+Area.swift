import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

extension WindowShot {
    /// One of the app's windows in a screen area: its number and frame, counted from the top of the main screen.
    public struct Piece: Sendable, Equatable {
        public var number: Int
        public var frame: CGRect

        public init(number: Int, frame: CGRect) {
            self.number = number
            self.frame = frame
        }
    }

    enum AreaComposeResult: Sendable {
        case composed(Data)
        case permissionDenied
        case fallbackToRect
    }

    /// The windows a screen-area shot is made of, back to front: `target` and this app's windows in front of it
    /// that reach into `area` (its sheet, a popover, an alert, a menu). `windows` is the window server's list,
    /// front to back, as `CGWindowListCopyWindowInfo` gives it. Other apps' windows and this app's windows behind
    /// `target` are left out. `known` is the numbers of the app's own visible `NSWindow`s: a window of the app's
    /// that isn't one of them is left out too (AppKit's helper windows, such as the one a sheet animates in), unless
    /// it is a menu (menus aren't `NSWindow`s). Nil takes every window of the app's. Empty when `target` isn't on
    /// screen.
    public nonisolated static func pieces(target: Int, area: CGRect, pid: pid_t, windows: [[String: Any]],
                                          known: Set<Int>? = nil) -> [Piece] {
        var front: [Piece] = []
        for info in windows {
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            if number == target { return [Piece(number: number, frame: frame)] + front.reversed() }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let ours = known.map { $0.contains(number) || layer >= Int(CGWindowLevelForKey(.popUpMenuWindow)) } ?? true
            if ours, alpha > 0, frame.width > 1, frame.height > 1, frame.intersects(area) {
                front.append(Piece(number: number, frame: frame))
            }
        }
        return []
    }

    /// Draws `images`, back to front, each at its frame, into one PNG of `area` (frames and area counted from the
    /// top of the main screen). `scale` is pixels per point; `colorSpace` preserves the window's display color
    /// space (or falls back to the first image's color space, Display P3, then DeviceRGB). Nothing else shows where
    /// no window is.
    public nonisolated static func compose(_ images: [(image: CGImage, frame: CGRect)], area: CGRect,
                                           scale: CGFloat, colorSpace: CGColorSpace? = nil) -> Data? {
        let width = Int((area.width * scale).rounded()), height = Int((area.height * scale).rounded())
        let space = colorSpace
            ?? images.first?.image.colorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        for (image, frame) in images {
            // The context counts y up from the bottom; the frames count it down from the top.
            context.draw(image, in: CGRect(x: (frame.minX - area.minX) * scale, y: (area.maxY - frame.maxY) * scale,
                                           width: frame.width * scale, height: frame.height * scale))
        }
        guard let composed = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, composed, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Which of `candidates` a picture of `width` by `height` pixels covers at `scale` pixels per point: a window
    /// taken alone covers its frame, one taken with its sheet or popovers covers their union. Nil when none fits.
    public nonisolated static func coverage(width: Int, height: Int, scale: CGFloat, candidates: [CGRect]) -> CGRect? {
        candidates.first { abs($0.width * scale - CGFloat(width)) <= 2 && abs($0.height * scale - CGFloat(height)) <= 2 }
    }

    /// Candidate rects for `piece` in `coverage(...)`. Includes `target ∪ attachedSheet` and
    /// `target ∪ nonMenuChildren` for `target` so a window with both a sheet/popover and an open menu matches.
    nonisolated static func candidates(for piece: Piece, target: Int, pieces: [Piece],
                                       known: Set<Int>, attachedSheetFrame: CGRect?) -> [CGRect] {
        guard let first = pieces.first else { return [piece.frame] }
        let group = pieces.map(\.frame).reduce(first.frame) { $0.union($1) }
        var result: [CGRect] = [piece.frame]
        if piece.number == target {
            if let attachedSheetFrame {
                result.append(first.frame.union(attachedSheetFrame))
            }
            let nonMenu = pieces.filter { known.contains($0.number) }.map(\.frame)
                .reduce(first.frame) { $0.union($1) }
            result.append(nonMenu)
        }
        result.append(group)
        result.append(first.frame.union(piece.frame))
        return result
    }

    /// Backing scale factor for `piece`, checking its own NSWindow first, then the NSScreen containing/intersecting
    /// it, falling back to `target`'s scale.
    nonisolated static func scale(for piece: Piece, windowScales: [Int: CGFloat],
                                  screenScales: [ScreenScale], fallback: CGFloat) -> CGFloat {
        if let windowScale = windowScales[piece.number] {
            return windowScale
        }
        let center = CGPoint(x: piece.frame.midX, y: piece.frame.midY)
        if let containing = screenScales.first(where: { $0.frame.contains(center) }) {
            return containing.scale
        }
        if let best = screenScales.max(by: {
            let a = $0.frame.intersection(piece.frame)
            let b = $1.frame.intersection(piece.frame)
            return (a.isNull ? 0 : a.width * a.height) < (b.isNull ? 0 : b.width * b.height)
        }), !best.frame.intersection(piece.frame).isNull {
            return best.scale
        }
        return fallback
    }

    // MARK: Area Composition

    /// The screen area of this app's windows only. screencapture `-l` takes a window with the windows attached to
    /// it (its sheet, its popovers) and nothing of other apps', so the target window is taken that way and placed
    /// where its group is; a menu over it, a window of its own, is taken alone and drawn on top.
    nonisolated static func composeArea(_ area: CGRect, plan: Plan) async -> AreaComposeResult {
        guard var shot = AreaShot(area: area, plan: plan) else { return .fallbackToRect }
        defer { shot.cleanUp() }
        for piece in shot.pieces where shot.needs(piece) {
            let file = shot.file(for: piece)
            let result = await screencaptureAttempt(["-x", "-o", "-l", String(piece.number), file.path], writing: file)
            switch shot.add(piece, result: result, file: file) {
            case .continue: continue
            case .permissionDenied: return .permissionDenied
            case .abort: return .fallbackToRect
            }
        }
        return shot.composed().map(AreaComposeResult.composed) ?? .fallbackToRect
    }

    /// `composeArea` on this thread, for `captureNow`.
    nonisolated static func composeAreaNow(_ area: CGRect, plan: Plan) -> AreaComposeResult {
        guard var shot = AreaShot(area: area, plan: plan) else { return .fallbackToRect }
        defer { shot.cleanUp() }
        for piece in shot.pieces where shot.needs(piece) {
            let file = shot.file(for: piece)
            let result = screencaptureAttempt(["-x", "-o", "-l", String(piece.number), file.path], writing: file)
            switch shot.add(piece, result: result, file: file) {
            case .continue: continue
            case .permissionDenied: return .permissionDenied
            case .abort: return .fallbackToRect
            }
        }
        return shot.composed().map(AreaComposeResult.composed) ?? .fallbackToRect
    }

    /// A screen area being put together from this app's windows, one capture at a time.
    private struct AreaShot {
        enum Step { case `continue`, permissionDenied, abort }

        let area: CGRect
        let plan: Plan
        let pieces: [Piece]
        let folder: URL
        var images: [(image: CGImage, frame: CGRect)] = []

        /// Nil when the target window isn't on screen.
        init?(area: CGRect, plan: Plan) {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            let pieces = WindowShot.pieces(target: plan.window, area: area, pid: getpid(),
                                           windows: list, known: plan.known)
            guard !pieces.isEmpty else { return nil }
            self.area = area
            self.plan = plan
            self.pieces = pieces
            folder = FileManager.default.temporaryDirectory.appending(path: "AppTestKit-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        /// False for a window of the target's group: it is already in the target's picture.
        func needs(_ piece: Piece) -> Bool {
            piece.number == plan.window || !plan.known.contains(piece.number)
                || !images.contains { $0.frame.contains(piece.frame) }
        }

        func file(for piece: Piece) -> URL {
            folder.appending(path: "\(piece.number).png")
        }

        mutating func add(_ piece: Piece, result: AttemptResult, file: URL) -> Step {
            if result == .permissionDenied && piece.number == plan.window {
                return .permissionDenied
            }
            let pieceScale = WindowShot.scale(for: piece, windowScales: plan.windowScales,
                                              screenScales: plan.screenScales, fallback: plan.scale)
            let pieceCandidates = WindowShot.candidates(for: piece, target: plan.window, pieces: pieces,
                                                        known: plan.known,
                                                        attachedSheetFrame: plan.attachedSheetFrame)
            guard result == .captured,
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let frame = WindowShot.coverage(width: image.width, height: image.height,
                                                  scale: pieceScale, candidates: pieceCandidates) else {
                return piece.number == plan.window ? .abort : .continue
            }
            images.append((image, frame))
            return .continue
        }

        func composed() -> Data? {
            let whole = images.map(\.frame).reduce(area) { $0.union($1) }
            return WindowShot.compose(images, area: whole, scale: plan.scale, colorSpace: plan.colorSpace)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
