# Scheduled test cancellation

A schedule-controlled run owns a drain and starts a separate Swift task to run the test. Cancelling the caller must stop an unfinished drain and request cancellation of the test task. A test result already visible to the drain takes precedence. Cancellation takes precedence over the drain limit when no result is visible.

## Model

| Action | Swift behavior |
| --- | --- |
| `Begin` | Check cancellation, then register the session and start the test. A caller cancelled before startup can return without starting a test. [Startup](../../Sources/ScheduleControl/ScheduleController.swift#L420) |
| `Cancel`, `FinishBody`, `LimitReached` | The caller gets a cancellation request, the test publishes a result, or the drain reaches its dispatch or idle limit. |
| `ReadCompletion`, `ChooseResult` | Read completion and then cancellation. The two reads can observe different points in time. [Drain exit](../../Sources/ScheduleControl/ScheduleController.swift#L495) |
| `Close` | Close this session's queue under the registry lock. Restore the previous hook when the last session closes. |
| `Return` | Request cancellation of an unfinished test, forward the jobs taken from this session's queue, and return the selected outcome. [Teardown](../../Sources/ScheduleControl/ScheduleController.swift#L522) |

TLC checks two sessions, each with at most one pending job. The model uses one event for either kind of drain limit. It assumes the current dispatch returns or the timed wait expires. Cancellation of a Swift task is cooperative. The drain can return while the test task is still unwinding. The [routing model](../ScheduleControl/README.md) checks stale lookups and forwarding of individual jobs. The [drain progress model](../ScheduleControl/README.md) checks the dispatch and idle counters.

## Run the checks

Use TLC 1.7.4. From this directory, set `TLA2TOOLS_JAR` and run:

```sh
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/states" -config ScheduledCancellation.cfg ScheduledCancellation.tla
```

The normal configuration checks seven invariants and an eventual return after caller cancellation. TLC explored 26,569 distinct states and emptied its queue. Deadlock checking is off because both sessions can return and leave no work.

- `IgnoreCancellation.cfg` models the old drain. TLC violates `CancellationWinsOverLimit` when a cancelled caller reaches the drain limit and receives a timeout.
- `ActiveSiblingWitness.cfg` asks TLC to find a cancelled session that forwards a queued job while another session still owns the hook. TLC reaches it and violates `NoCancelledSessionWithActiveSibling` as expected.

Run `swift test --filter 'DrainConcurrencyTest|ReplayCompletionTests|ParallelEarlyCancelTest'`. The [Swift regressions](../../Tests/ScheduleControlTests/DrainConcurrencyTest.swift#L50) cover cancellation before startup and cancellation while a test is running. The suspended test used to receive the drain-limit error. The already cancelled caller used to start the test.
