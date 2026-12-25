# AppTestKit

How my Mac apps test themselves. It gathers what each app copied on its own: the `APP_STORE` guard that keeps test
runs away from real data, the self-test's PASS and FAIL lines and its exit code, and the snapshot run that shoots
every page and Settings tab in light and dark with screencapture.

- **TestRun**: the test store from `APP_STORE`, refused outside /tmp; seed data with `APP_SEED=1`.
- **SelfTest**: `check`, `skip`, `finish`; the summary line tools/selftest.sh and people read, and exit 0 or 1.
- **SnapshotRun**: `APP_SNAPSHOT` and its options, pages, states, Settings tabs, "SNAPSHOT done", and exit 1 when a
  capture failed.
- **WindowShot**: one window to one PNG, drawn from its views when Screen Recording is off.

macOS 14 or later. AppKit only.

## Add it to an app

SwiftPM (`Package.swift`):

```swift
.package(url: "https://github.com/matguitarist/AppTestKit", from: "0.4.0"),
// in the app target:
.product(name: "AppTestKit", package: "AppTestKit"),
```

XcodeGen (`project.yml`):

```yaml
packages:
  AppTestKit:
    url: https://github.com/matguitarist/AppTestKit
    from: 0.3.1
targets:
  App:
    dependencies:
      - package: AppTestKit
```

## The test store

```swift
import AppTestKit

enum Store {
    /// True in tests, snapshots and the self-test: keep secrets in memory, send no notifications.
    static var isOverridden: Bool { TestRun.isTestRun() }

    /// APP_STORE in /tmp, or the real library. Exits with 1 when APP_STORE points anywhere else.
    static var url: URL { TestRun.store() ?? folder.appending(path: "library.json") }
}

if TestRun.isSeeded() { SeedData.fill(model) }   // APP_SEED=1 with APP_STORE set
```

A store counts as in /tmp when it is a file inside /tmp or /private/tmp, after `..` and links are followed.

## The self-test

`--selftest` runs it. Checks print as they go, a line at a time even through a pipe, a summary closes the run, and
the app quits through `NSApp.terminate` with 0 or 1:

```
PASS the library opens
FAIL a game is added: 0 games
SKIP the real download: set APP_SELFTEST_INSTALL=1
SELFTEST FAIL 1 of 42 checks
```

The app keeps its checks in an extension; `check` reports to the shared run:

```swift
import AppTestKit

extension SelfTest {
    static func runIfRequested(model: AppModel) {
        run(refusal: "set APP_STORE to a file in /tmp so the test never touches the real library") {
            check("the library opens", model.library != nil, model.libraryError ?? "")
            await check("the sample containers load", within: .seconds(5)) { model.containers.count == 7 }
            await moreChecks(model)
        }   // then "SELFTEST PASS n checks" and quit
    }
}

```

The process exits with the run's code however the app quits: an `atexit` handler replaces terminate's 0, and when the
app is still running `SelfTest.quitGrace` (10 s) after terminate (a quit confirmation that cancels it), the run exits by
itself. `SelfTest.exitIfRequested()` in `applicationWillTerminate` is no longer needed; it does no harm.

- `check` returns whether it passed, so a check can guard the ones that need it:
  `guard check("a game is added", added != nil) else { return }` or `if check(…) { … }`. The result is discardable.
- `run(refusal:allowed:)` refuses ("SELFTEST refused: …", exit 1) unless `APP_STORE` is in /tmp and `allowed`
  holds, the app's own condition: a sample tree in place, a pretend backend.
- `finish(code: 1)` stops a run that can't go on, with no summary.
- `run(deadline:)` (15 minutes by default, nil for none): a run still going then prints
  "FAIL the self-test finished within 900 s: still running", is cancelled, and ends with the summary.
- `SelfTest.wait(upTo:until:)` waits for state that settles later, and stops at once when its task is cancelled.
- `SidebarFit.atSmallestSize()` shrinks the main window and says whether the sidebar's first row is still drawn below
  the toolbar: `check("the banner leaves the sidebar in place", sidebar.fits, sidebar.detail)`. Use it with the page in
  its tallest state (a banner, an error).
- In a unit test, make your own `SelfTest(output:quit:)` and read the lines and the exit code.

## Snapshots

`APP_SNAPSHOT=<folder>` shoots `<page>-light.png` and `<page>-dark.png`, each with its grid probes'
`<page>-<look>-layout.json`, then prints "SNAPSHOT done <folder>" and quits. `APP_SNAPSHOT_PAGES=library,settings`
limits the pages, `APP_SNAPSHOT_MIN=1` shrinks the main window to its smallest size first, `APP_SNAPSHOT_SIZE=1600x1000`
sizes it. The run exits with 1 when a capture printed "SNAPSHOT failed …" or "SNAPSHOT no window", or the run was
refused; 0 otherwise.

```swift
import AppTestKit

enum Snapshot {
    static func runIfRequested(model: AppModel, openSettings: OpenSettingsAction) {
        // Refuses ("SNAPSHOT refused: …") and quits without APP_STORE in /tmp.
        // layoutData: the grid probes' file is written off the main thread (layout: writes it on the main thread).
        guard let run = SnapshotRun.requested(layoutData: { GridProbes.shared.layoutData(window: $0) }) else { return }
        Task {
            await run.start()   // wakes the display, waits for the window, applies APP_SNAPSHOT_MIN or _SIZE
            await run.shootPages(SidebarItem.allCases.map(\.rawValue)) { model.sidebar = SidebarItem(rawValue: $0)! }
            await run.shoot("library-empty", show: { model.games = [] }, hide: { model.games = saved })
            await run.shoot("launch-error", window: { WindowShot.mainWindow()?.attachedSheet },
                            show: { model.launchError = sample }, hide: { model.launchError = nil })
            await run.shootSettings(tabs: SettingsTab.allCases.map(\.rawValue), open: { openSettings() },
                                    select: { model.settingsTab = SettingsTab(rawValue: $0)! })
            run.finish()
        }
    }
}
```

Groups, keys, settle times and shots taken once:

```swift
// Every state shoots with APP_SNAPSHOT_PAGES=states, and each one by its own name too.
await run.shootPages(states.map(\.name), in: "states", settle: { $0.hasPrefix("guide-") ? .seconds(2) : nil }) { name in
    states.first { $0.name == name }?.show(model)
}
await run.shoot("repair-new-sheet", in: "sheets", window: { WindowShot.mainWindow()?.attachedSheet },
                show: { model.sheet = .newRepair }, hide: { model.sheet = nil })
// apps-progress-light.png, asked for as "progress".
await run.shoot("apps-progress", when: "progress", show: { model.progress = sample }, hide: { model.progress = nil })
// settings-sync-server-stop.png, in the look the app has now: no -light or -dark.
await run.capture("settings-sync-server-stop", window: WindowShot.otherWindow())
```

- `in group:` shoots a page or state when its group ("states", "sheets") is on `APP_SNAPSHOT_PAGES`, as well as when
  its own name is. `run.wants(name, in: group)` asks the same.
- `when:` is the name `APP_SNAPSHOT_PAGES` asks for when it isn't the file's.
- `shootPages(settle:)` gives a page its own time to draw; nil keeps `run.settle`.
- `run.capture(name, window:)` with no look writes `<name>.png`; `run.url(name)` is its path.
- Write `window:`, `show:` and `select:` closures inline, or pass a function's name. A closure kept in a `let` first
  doesn't compile under Swift 6 ("converting non-Sendable function value to '@MainActor @Sendable () -> NSWindow?'
  may introduce data races"): wrap it, `window: { pick() }`, or give the `let` the type `@MainActor () -> NSWindow?`.
- `run.start(mainFrame:)` puts the main window at a fixed frame first and forgets its saved one, so every run starts
  the same whatever the person's own window was.
- `run.forEachAppearance { look in … }` and `run.capture(name, look, window:, area:)` for anything the helpers don't
  cover: a window of its own, a tall page, a panel.
- `area: .screen` takes the window's area of the screen, so an alert sheet, a popover or a menu over it shows;
  `.automatic` does that only when a sheet or popover is open. Only the app's own windows are in it: a terminal or
  another app's window over this one stays out, and where no window is, the PNG is clear.
- `WindowShot.captureNow` blocks the main thread, for a menu shot from a timer while it is open. Pass it
  `output:` and `layoutData:` from the run, and give its outcome to `run.record(_:)` so a failure counts in the
  exit code.
- `SnapshotRun(quit:)` and `requested(quit:)` take `(Int32) -> Void`, the exit code; a `quit` with no argument
  still works, and then the app's own quit decides how the process exits.

screencapture runs through [ProcessKit](https://github.com/matguitarist/ProcessKit)'s async `Shell.run`, off the main
thread, and is stopped after `WindowShot.screencaptureTimeout` (10 s), so a capture that hangs is tried again instead of
holding the run. A capture counts only when screencapture exits with 0 and leaves a real PNG (`WindowShot.isPNG(at:)`).

Captures need Screen Recording permission for the app that started this one (the terminal, or Claude). Without it, the
window is drawn from its views and the line says "(fallback: no Screen Recording permission, sidebars and glass are
blank)".

## License

MIT
