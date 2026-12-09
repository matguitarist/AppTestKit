# Fix log

## 2026-12-09 A cancelled self-test wait spun the CPU

Symptom: when the task running a self-test was cancelled, `SelfTest.wait(upTo:until:)` and
`check(_:within:_:)` kept calling the condition as fast as they could until the timeout, a core at 100 %.
Cause: `try? await Task.sleep(for:)` throws at once in a cancelled task, and `try?` dropped the error, so the loop
never slept.
Fix: `SelfTest.wait` returns as soon as its sleep throws, with whether the condition holds then.
Rule: never write `try? await Task.sleep` inside a loop: catch the error and leave the loop, or check
`Task.isCancelled`.
