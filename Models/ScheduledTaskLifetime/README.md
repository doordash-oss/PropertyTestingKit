# Scheduled task lifetime

A scheduled run keeps its drain open until the test body and the tasks that own its lifetime value finish. Ordinary `Task {}` tasks inherit the value. `ScheduleController.detached` captures the value before it creates the detached task. A task retains the lifetime value while it waits on a continuation. A child can start another task after the body returns. When all copies of the value are gone, the drain can return the body result or throw the body error.

| Action | Swift behavior |
| --- | --- |
| `Spawn` | Swift copies the lifetime value into an unstructured `Task {}` before it starts. Structured children keep their parent scope open. For managed detached work, the helper captures the value before the first job can enter the queue. |
| `Dispatch`, `Pause`, `Resume` | The drain dispatches one runnable job. A task can yield or suspend. When it resumes, its next job can enter the session queue. |
| `Finish` | The body saves its result and releases its binding. Swift releases each child's copy when the child finishes. |
| `Return` | The last release signals completion. The drain returns the body result after completion, or stops at caller cancellation or the drain limit. |

The model has one session and two child identities, one of which is managed detached work. `Wide.cfg` adds a third child. The drain can dispatch any queued task. The model combines the return from a dispatched segment and the associated release because the drain cannot return during the dispatch. It combines the two drain limits in one event. Fairness assumes a dispatched segment returns control and the drain acts when a result or abort stays ready. The environment can leave a task suspended indefinitely.

The model covers work that owns the lifetime value and runs on the session drain. Plain `Task.detached` calls, independent executor work, job routing, and assertion capture are outside the model. Cancellation and the drain limit can end the run while tasks are live. The [cancellation model](../ScheduledCancellation/README.md) describes that cleanup. The [routing model](../ScheduleControl/README.md) covers which queue receives a job.

## Run the checks

Set `TLA2TOOLS_JAR` to the path of TLC 1.7.4. From this directory, run the following command.

```sh
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/states" -config ScheduledTaskLifetime.cfg ScheduledTaskLifetime.tla
```

TLC checked 1,408 distinct states for `ScheduledTaskLifetime.cfg` and 10,784 for `Wide.cfg`. Both checks emptied the state queue. The checks cover quiescent result publication and progress after completion, cancellation, or the drain limit. Deadlock checking is off because a returned run has no further action.

- `BodyOnly.cfg` violates `ResultIsQuiescent` when the body returns while a child is queued.
- `EmptyQueueOnly.cfg` violates `ResultIsQuiescent` when the body returns and a child suspends. The queue is empty, but the child is still live.
- `RegisterDetachedOnFirstDispatch.cfg` delays registration until the first job runs. TLC violates `ResultIsQuiescent` when the result leaves the session with the detached task still queued.
- `WakeAndSpawnWitness.cfg` reaches a passing run in which a child resumes after the body returns and then starts a managed detached task. Both finish before the drain returns. TLC reports `NoJoinAfterWakeAndSpawn` as violated.

Run `swift test --filter 'DrainConcurrencyTest|ReplayCompletionTests|scheduledPollingWithManualClock'` to check the Swift regressions. The [drain tests](../../Tests/ScheduleControlTests/DrainConcurrencyTest.swift) cover nested unstructured tasks, managed detached tasks, a body error, and a suspended child at an empty queue. The [replay test](../../Tests/PropertyTestingKitTests/Fuzzing/ReplayCompletionTests.swift) checks that an assertion in a late child counts as an input failure. The [poller test](../../Tests/GenericTimerPollerTests/GenericTimerPollerFuzzTests.swift) advances a test clock and stops the timer before the session ends.
