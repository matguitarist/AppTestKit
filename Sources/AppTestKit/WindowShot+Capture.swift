import AppKit
import CoreGraphics
import ImageIO
import os
import ProcessKit
import UniformTypeIdentifiers

private enum ScreenRecordingPermission {
    static let denied = OSAllocatedUnfairLock(initialState: false)
}

extension WindowShot {
    enum AttemptResult: Sendable, Equatable {
        case captured
        case failed
        case permissionDenied
    }

    nonisolated static var hasScreenRecordingPermission: Bool {
        if ScreenRecordingPermission.denied.withLock({ $0 }) { return false }
        if !CGPreflightScreenCaptureAccess() {
            ScreenRecordingPermission.denied.withLock { $0 = true }
            return false
        }
        return true
    }

    /// Takes `window` to the PNG at `url`. Activates the app and brings the window to the front first, so it looks
    /// like a window someone is using: real accent colors and focus rings. `layout` writes the grid probes' file
    /// (`layoutURL(for:)`) with the window's content size, before the capture, on the main thread; `layoutData`
    /// returns the file's bytes instead (`GridProbes.shared.layoutData(window:)`), and the file is written off it.
    /// When both `layout` and `layoutData` are set, `layoutData` is used and `layout` is skipped once data is
    /// returned. screencapture runs off the main thread, three times at most, since the first capture of a run
    /// sometimes misses the window; Screen Recording permission denial short-circuits immediately without retries.
    /// `output` gets the line (`WindowShot.output` when not given).
    @discardableResult
    public static func capture(_ window: NSWindow, to url: URL, area: Area = .window, fallback: Bool = true,
                               layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                               layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                               output: @MainActor (String) -> Void = WindowShot.output) async -> Outcome {
        let prepared = prepare(window, to: url, area: area, layout: layout, layoutData: layoutData)
        if let bytes = prepared.layoutBytes {
            _ = await write(bytes, to: layoutURL(for: url))
        }
        let captured = await attemptCapture(canCapture: { hasScreenRecordingPermission }) {
            await Self.shoot(prepared.plan, to: url)
        }
        if captured {
            output("SNAPSHOT \(url.path)")
            return .captured
        }
        let data = fallback ? drawPNG(window) : nil
        let wrote = if let data { await write(data, to: url) } else { false }
        return finishFallback(wrote: data != nil && wrote, to: url, output: output)
    }

    /// `capture` without leaving the main thread, for a moment that can't wait: a menu open in its own tracking loop
    /// shot from a timer. Blocks while screencapture runs, and writes `layoutData`'s file on the main thread too.
    /// `output` gets the line (`WindowShot.output` when not given).
    @discardableResult
    public static func captureNow(_ window: NSWindow, to url: URL, area: Area = .window, fallback: Bool = true,
                                  layout: (@MainActor (URL, CGSize) -> Void)? = nil,
                                  layoutData: (@MainActor (CGSize) -> Data?)? = nil,
                                  output: @MainActor (String) -> Void = WindowShot.output) -> Outcome {
        let prepared = prepare(window, to: url, area: area, layout: layout, layoutData: layoutData)
        if let bytes = prepared.layoutBytes {
            try? bytes.write(to: layoutURL(for: url))
        }
        let captured = attemptCaptureSync(canCapture: { hasScreenRecordingPermission }) {
            Self.shootNow(prepared.plan, to: url)
        }
        if captured {
            output("SNAPSHOT \(url.path)")
            return .captured
        }
        let data = fallback ? drawPNG(window) : nil
        let wrote = data.map { (try? $0.write(to: url)) != nil } ?? false
        return finishFallback(wrote: wrote, to: url, output: output)
    }

    // MARK: Capture & Retry Helpers

    private static func finishFallback(wrote: Bool, to url: URL, output: @MainActor (String) -> Void) -> Outcome {
        guard wrote else {
            output("SNAPSHOT failed \(url.path)")
            return .failed
        }
        output("SNAPSHOT \(url.path) \(fallbackNote)")
        return .drawn
    }

    nonisolated static func attemptCapture(attempts: Int = 3,
                                           retryDelay: Duration = .seconds(0.5),
                                           canCapture: @Sendable () -> Bool,
                                           shoot: @Sendable () async -> AttemptResult) async -> Bool {
        guard canCapture() else { return false }
        for attempt in 1...attempts {
            switch await shoot() {
            case .captured:
                return true
            case .permissionDenied:
                return false
            case .failed:
                if attempt < attempts { try? await Task.sleep(for: retryDelay) }
            }
        }
        return false
    }

    nonisolated static func attemptCaptureSync(attempts: Int = 3,
                                               retryDelay: TimeInterval = 0.5,
                                               canCapture: () -> Bool,
                                               shoot: () -> AttemptResult) -> Bool {
        guard canCapture() else { return false }
        for attempt in 1...attempts {
            switch shoot() {
            case .captured:
                return true
            case .permissionDenied:
                return false
            case .failed:
                if attempt < attempts { Thread.sleep(forTimeInterval: retryDelay) }
            }
        }
        return false
    }

    /// Takes `plan` without blocking the main thread or one of Swift's: screencapture runs through ProcessKit's
    /// async `Shell.run`, which waits on a thread of its own.
    private nonisolated static func shoot(_ plan: Plan, to url: URL) async -> AttemptResult {
        await Task.detached {
            guard let area = plan.area else {
                return await screencaptureAttempt(plan.arguments, writing: url)
            }
            switch await composeArea(area, plan: plan) {
            case .composed(let data):
                if (try? data.write(to: url)) != nil { return .captured }
                return .failed
            case .permissionDenied:
                return .permissionDenied
            case .fallbackToRect:
                return await screencaptureAttempt(plan.arguments, writing: url)
            }
        }.value
    }

    /// Takes `plan` on this thread, for `captureNow`. A screen area is made of this app's windows only, each taken
    /// alone and put together, so another app's window over this one stays out; when that can't be done, the area
    /// is taken as the screen shows it.
    private nonisolated static func shootNow(_ plan: Plan, to url: URL) -> AttemptResult {
        guard let area = plan.area else {
            return screencaptureAttempt(plan.arguments, writing: url)
        }
        switch composeAreaNow(area, plan: plan) {
        case .composed(let data):
            if (try? data.write(to: url)) != nil { return .captured }
            return .failed
        case .permissionDenied:
            return .permissionDenied
        case .fallbackToRect:
            return screencaptureAttempt(plan.arguments, writing: url)
        }
    }

    /// Runs screencapture through ProcessKit, stopped past `screencaptureTimeout`; true when it exited with 0 and
    /// left a PNG with pixels at `url`. Anything else it left there is removed, so it can't pass for a capture.
    nonisolated static func screencapture(_ arguments: [String], writing url: URL,
                                          tool: String = "/usr/sbin/screencapture") -> Bool {
        let result = try? Shell.runSync(tool, arguments, timeout: screencaptureTimeout)
        return checkCapture(succeeded: result?.succeeded == true, url: url)
    }

    /// `screencapture` without blocking a thread of Swift's: ProcessKit's async `Shell.run`, stopped past
    /// `screencaptureTimeout`. Same checks.
    nonisolated static func screencapture(_ arguments: [String], writing url: URL,
                                          tool: String = "/usr/sbin/screencapture") async -> Bool {
        let result = try? await Shell.run(tool, arguments, timeout: screencaptureTimeout)
        return checkCapture(succeeded: result?.succeeded == true, url: url)
    }

    nonisolated static func screencaptureAttempt(_ arguments: [String], writing url: URL,
                                                 tool: String = "/usr/sbin/screencapture") -> AttemptResult {
        let result = try? Shell.runSync(tool, arguments, timeout: screencaptureTimeout)
        return evaluateCapture(result, url: url)
    }

    nonisolated static func screencaptureAttempt(_ arguments: [String], writing url: URL,
                                                 tool: String = "/usr/sbin/screencapture") async -> AttemptResult {
        let result = try? await Shell.run(tool, arguments, timeout: screencaptureTimeout)
        return evaluateCapture(result, url: url)
    }

    private nonisolated static func evaluateCapture(_ result: Shell.Output?, url: URL) -> AttemptResult {
        if checkCapture(succeeded: result?.succeeded == true, url: url) {
            return .captured
        }
        if let result, isPermissionDenial(result) {
            ScreenRecordingPermission.denied.withLock { $0 = true }
            return .permissionDenied
        }
        return .failed
    }

    nonisolated static func isPermissionDenial(_ output: Shell.Output) -> Bool {
        let text = output.errorText.lowercased()
        return text.contains("screen recording")
            || text.contains("not authorized")
            || text.contains("tcc")
    }

    /// True when screencapture succeeded and `url` holds a real PNG; removes the file otherwise.
    nonisolated static func checkCapture(succeeded: Bool, url: URL) -> Bool {
        if succeeded, isPNG(at: url) { return true }
        try? FileManager.default.removeItem(at: url)
        return false
    }

    /// True when `url` is a PNG file that reads as a picture at least one pixel wide and high.
    public nonisolated static func isPNG(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return false }
        return true
    }

    private nonisolated static func write(_ data: Data, to url: URL) async -> Bool {
        await Task.detached {
            (try? data.write(to: url)) != nil
        }.value
    }
}
