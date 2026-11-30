# Replay completion

Replay checks a fixed list of saved inputs. The API returns normally when every
saved input has a verdict and none of the tests failed. If a stop leaves an
input unchecked, the API reports incomplete replay. A test failure already
found by the engine takes precedence over an incomplete replay. Exploration
has its own contract and can finish normally at the deadline.

## Model

The [corpus replay model](../CorpusReplay/README.md) checks how the API selects
and loads a replay. This model starts with that saved queue. Input positions
identify the saved inputs because replay uses the queue in order. The model
counts each start and records one verdict for each test that finishes. Taking
the final input empties the queue before that test has a verdict.

| Action | Swift behavior |
| --- | --- |
| `StartInput` | Take the next saved input from the replay queue. [Replay setup](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift) · [Engine loop](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift) |
| `FinishInput`, `AbortInput` | Count a test that passed or failed. When a test throws `CancellationError`, stop with that input uncounted. [Engine loop](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift) |
| `RequestCancellation`, `ObserveCancellation` | A task can receive cancellation while a test runs. The loop checks cancellation before taking the next input. The time check yields and checks cancellation again. [Engine loop](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift) |
| `ObserveDeadline` | Stop at a time check when the replay has used its time budget. [Time check](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift) |
| `ContinueReplay`, `PluginStop`, `Drain` | After a verdict, continue or stop. The built-in analysis plugin stops after the last input. With zero saved inputs, the engine returns without running a test. [Stop plugin](../../Sources/PropertyTestingKit/Fuzzing/Plugins/FuzzPluginHandler.swift) · [Empty queue check](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzEngine.swift) |
| `Report` | Report a test failure first. Otherwise, compare the number of completed tests with the saved corpus count. [Public API](../../Sources/PropertyTestingKit/Fuzzing/FuzzAPI.swift) |

The model uses one engine and a fixed snapshot. It permits a deadline check at
any input boundary. The Swift engine checks before its first input and then at
a configured interval. The model treats a failed assertion or a thrown test
error as a failed verdict when the engine records it. It combines stop actions
that have the same effect on the result. It omits scheduler internals, elapsed
time, failure text, and the selection of a stop reason when several plugins stop
on the same iteration. It checks safety. It makes no progress claim about tests
or plugins that suspend indefinitely.

## Run TLC

Set `TLA2TOOLS_JAR` to the path to `tla2tools.jar`. Run these commands from
`Models/ReplayCompletion`.

```sh
run_dir=$(mktemp -d)
for config in ReplayCompletion ReplayCompletionWide; do
    java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
        -metadir "$run_dir/$config" -config "$config.cfg" ReplayCompletion.tla
done
```

TLC 1.7.4 checked seven invariants and drained the state queue at both bounds.

| Configuration | Maximum saved inputs | Distinct states |
| --- | ---: | ---: |
| `ReplayCompletion` | 2 | 102 |
| `ReplayCompletionWide` | 5 | 1,374 |

The checks below use the same command with a different configuration. Each
expects the specified violation. A witness uses an invariant that fails when
TLC reaches the scenario.

| Configuration | Expected invariant violation | Trace |
| --- | --- | --- |
| `IgnoreIncomplete` | `VerificationRequiresEveryVerdict` | A deadline ends replay before the first test. The previous result check would return normally. |
| `CountStarted` | `VerificationRequiresEveryVerdict` | The final input starts and aborts. Counting starts would let replay return normally. |
| `HideFailure` | `ConfirmedFailureReported` | A test fails and a plugin stops the replay. Reporting an incomplete replay first would hide the failure. |
| `DeadlinePrefixWitness` | `NoDeadlinePrefixWitness` | A test passes. The next time check stops replay, which reports an incomplete result. |
| `FinalInputAfterCancellationWitness` | `NoFinalInputAfterCancellationWitness` | Cancellation arrives during the final test. The test passes and replay returns normally. |
| `EmptyReplayWitness` | `NoEmptyReplayWitness` | A replay with no saved inputs returns normally. |

## Swift verification

A controlled clock leaves one of 1,001 saved inputs unchecked in `regress`,
automatic replay, plain forced replay, and scheduled forced replay. Each call
used to return normally. The test sets up the skipped input to fail and checks
that every call now reports an incomplete replay. Other cases cover early plugin
stops, cancellation at the time check and during the last input, a completed
replay with cancellation pending, a test failure followed by a stop, and
normal completion at the exploration deadline. [Swift tests](../../Tests/PropertyTestingKitTests/Fuzzing/ReplayCompletionTests.swift)

```sh
swift test
swift test -c release --filter 'ReplayCompletionTests|FlattenedScheduleTests|CorpusCoordinatorTests'
```
