# Fix log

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
