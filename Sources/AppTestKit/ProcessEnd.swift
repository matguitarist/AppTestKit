import AppKit
import os

/// How a test run ends the process: with the run's exit code, whatever the app's own quit does.
@MainActor
struct ProcessEnd {
    /// Makes the process exit with the code whenever it exits (an `atexit` handler).
    var arm: (Int32) -> Void
    /// Asks the app to quit: closes sheets, then `NSApp.terminate`.
    var terminate: @MainActor () -> Void
    /// Ends the process now.
    var exit: @MainActor (Int32) -> Void
    /// How long `terminate` may take.
    var grace: Duration

    static func live() -> ProcessEnd {
        ProcessEnd(arm: ExitStatus.arm, terminate: {
            for window in NSApp.windows {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
            }
            NSApp.terminate(nil)
        }, exit: { code in
            fflush(nil)
            Foundation.exit(code)
        }, grace: SelfTest.quitGrace)
    }

    /// Arms the code, asks the app to quit, and exits directly when it is still here after `grace`.
    @discardableResult
    func end(_ code: Int32) -> Task<Void, Never> {
        arm(code)
        terminate()
        let exit = exit, grace = grace
        return Task { @MainActor in
            guard (try? await Task.sleep(for: grace)) != nil else { return }
            exit(code)
        }
    }
}

/// The exit code a test run's process must end with. A normal `NSApp.terminate` calls `exit(0)`: an `atexit`
/// handler, registered once, replaces that 0 with the armed code when it isn't 0.
enum ExitStatus {
    private static let state = OSAllocatedUnfairLock(initialState: (code: Int32(0), registered: false))

    /// The armed code.
    static var code: Int32 { state.withLock { $0.code } }

    /// Arms `code` and registers the handler the first time.
    static func arm(_ code: Int32) {
        let register = state.withLock { state -> Bool in
            state.code = code
            defer { state.registered = true }
            return !state.registered
        }
        if register { atexit { ExitStatus.atExit() } }
    }

    /// The status to end with instead, or nil to let the exit go on: the armed code when it isn't 0.
    static func override(armed: Int32) -> Int32? {
        armed == 0 ? nil : armed
    }

    /// Runs as the process exits: flushes stdio and ends with the armed code. The handlers registered before this
    /// one don't run then; the app's own work belongs in `applicationWillTerminate`, which runs before.
    private static func atExit() {
        guard let status = override(armed: code) else { return }
        fflush(nil)
        _exit(status)
    }
}
