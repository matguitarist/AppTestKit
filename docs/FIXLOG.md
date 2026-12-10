# Fix log

## 2026-12-09 A relative APP_STORE was accepted or refused depending on the folder

Symptom: the "anything else is refused" test with "tmp/x.json" passed in ~/Developer/AppTestKit and failed in a clone
under /private/tmp; `APP_STORE=tmp/x.json` was a valid store for an app started from / (Finder) or anywhere in /tmp,
and refused from the home folder.
Cause: `TestRun.isInTemporaryFolder` built `URL(fileURLWithPath:)` from the path, which reads a relative path against
the process's working directory, so the check answered for wherever the app was started.
Fix: `TestRun.isInTemporaryFolder` refuses any path that doesn't start with "/", so `storeURL` and `store` refuse
it too. Test: "a relative APP_STORE is refused wherever the app runs from" (64 "../" then tmp/x.json, which lands in
/tmp from any folder). Every app's selftest.sh and snap.sh already pass an absolute /tmp path.
Rule: A safety check on a path takes only absolute paths: never let the working directory decide what it answers.

## 2026-12-09 Snapshot runs always exited with 0

Symptom: tools/snap.sh reported success when a page printed "SNAPSHOT failed <path>" or "SNAPSHOT no window", and when
the run printed "SNAPSHOT refused: …".
Cause: `SnapshotRun` counted nothing, and its `quit` took no exit code, so `NSApp.terminate` exited with 0.
Fix: `SnapshotRun` counts failed and missing captures (`failures`, `exitCode`, `record(_:)` for `captureNow`), and
`quit` now takes the code: `finish()` quits with 1 after a failure, a refusal quits with 1. The old `quit: () -> Void`
overloads remain.
Rule: a run a script checks must say how it went in its exit code, not only in its lines.

## 2026-12-09 A failed self-test exited 0, or never exited

Symptom: tools/selftest.sh saw exit 0 after "SELFTEST FAIL 1 of 42 checks" in an app that never called
`SelfTest.exitIfRequested()`; an app whose quit confirmation cancels terminate hung after the summary; a check that
never returned held the script forever.
Cause: `NSApp.terminate` always exits with 0, and the run trusted the app to replace that code, to let terminate go
through, and its checks to end.
Fix: `SelfTest.terminateApp` (the default `quit`, which `SnapshotRun` uses too) arms the code in an `atexit` handler
(`ExitStatus`), asks `NSApp.terminate`, and exits directly after `SelfTest.quitGrace` (10 s) if the app is still
there (`ProcessEnd`). `SelfTest.run(deadline:)` (15 minutes by default) fails "the self-test finished within …",
cancels the run and ends it.
Rule: a test mode enforces its own exit code and its own end; never rely on the app's delegate or quit flow to
report the result.

## 2026-12-09 A failed screencapture could pass for a capture

Symptom: "SNAPSHOT <path>" printed for a PNG that was empty or broken, so the run looked fine and the picture was
missing.
Cause: `WindowShot.screencapture` only checked that a file existed afterwards; it ignored screencapture's exit status
and what the file held.
Fix: it now needs exit status 0 and a file that reads as a PNG with pixels (`WindowShot.isPNG(at:)`), and removes
anything else it left, so the retry or the drawn fallback takes over.
Rule: a tool's output file counts only when the tool exited with 0 and the file reads back as what was asked for;
remove a file that doesn't, so no later step mistakes it for a result.

## 2026-12-09 Snapshot lines went to the wrong place, or came in a block at quit

Symptom: a `SnapshotRun` made with its own `output` still printed its "SNAPSHOT <path>" lines to stdout, and tests
that swapped `WindowShot.output` to read them could race each other; in an app, tools/snap.sh got every line at once
when the app quit, and a crash lost them.
Cause: `WindowShot.capture` printed through the global `WindowShot.output`, not the run's `output`; and only
`SelfTest.run` made stdout line-buffered, so a snapshot run's stdout, a pipe, stayed fully buffered.
Fix: `WindowShot.capture` and `captureNow` take an `output`, which `SnapshotRun.capture` passes; `SnapshotRun.requested`
calls `SelfTest.printLinesAtOnce()`.
Rule: a run that is given an output passes it down to everything that prints for it; never route a run's lines
through a global. Any mode whose lines a script reads makes stdout line-buffered first.

## 2026-12-09 A cancelled self-test wait spun the CPU

Symptom: when the task running a self-test was cancelled, `SelfTest.wait(upTo:until:)` and
`check(_:within:_:)` kept calling the condition as fast as they could until the timeout, a core at 100 %.
Cause: `try? await Task.sleep(for:)` throws at once in a cancelled task, and `try?` dropped the error, so the loop
never slept.
Fix: `SelfTest.wait` returns as soon as its sleep throws, with whether the condition holds then.
Rule: never write `try? await Task.sleep` inside a loop: catch the error and leave the loop, or check
`Task.isCancelled`.
