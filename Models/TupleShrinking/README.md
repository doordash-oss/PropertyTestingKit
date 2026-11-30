# Tuple shrinking

A shrink starts with a tuple that reproduced a failure. Each replay uses one candidate component and the current values of all other components. The shrink has one execution limit and one deadline. When a replay reproduces the failure, the shrinker can keep its candidate. An interrupted replay consumes one attempt if it started. The shrinker keeps the last confirmed tuple when it observes cancellation.

## Model

| Action | Swift behavior |
| --- | --- |
| `StartReplay` | Check the shared budget and count one attempt. Replay the candidate component with the current values of the other components. [Tuple construction](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/AnyShrinkable.swift#L35) · [Budget check](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/TestCaseShrinker.swift#L186) |
| `CompleteReplay` | After the test returns, check for task cancellation and accept a candidate only if it reproduced the failure. A replay that throws `CancellationError` gives an unresolved result. [Replay checks](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/TestCaseShrinker.swift#L107) · [Result conversion](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/TestCaseShrinker.swift#L213) |
| `Advance` | Store the component result. Pass the same budget to the next shrinkable component. [Component loop](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/MultiComponentShrinker.swift#L60) |
| `ObserveCancellation` | The task reports cancellation at a check before or after a replay. Cancellation stays set for the rest of the shrink. [Cancellation checks](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/TestCaseShrinker.swift#L103) |
| `ObserveDeadline` | The shared time limit expires. The next attempt check stops further replays. A replay in progress can still return and confirm a failure. [Time check](../../Sources/FuzzCore/Fuzzing/TestCaseShrinker/TestCaseShrinker.swift#L186) |

The model uses small integers for component values. An attempt replaces one value with a lower value. A fixed oracle defines failure for the full candidate tuple, so accepting a reduction in one component can affect which later reductions preserve the failure. The model permits a replay to return an unresolved or interrupted result even when the oracle predicts an ordinary test result. The model also permits the shrinker to finish a component when no replay is in progress, to represent exhaustion of candidates.

The model checks that the total attempt count stays within the limit, replay starts stop after cancellation or deadline expiry, and every accepted change has a confirmed failure. An independent oracle checks that the current tuple always fails. The model does not reproduce Swift's candidate order, clock values, or the time between a cancellation signal and its observation. Each start and acceptance uses the corresponding cancellation check as its decision point. There is no guarantee that an in-flight replay returns, that the output is the smallest failing input, or that arbitrary user tests have a stable failure oracle.

## Run TLC

Set `TLA2TOOLS_JAR` to the path to `tla2tools.jar`. Run these commands from `Models/TupleShrinking`.

```sh
run_dir=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 -metadir "$run_dir/states" \
  -config TupleShrinking.cfg TupleShrinking.tla
```

TLC 1.7.4 found no errors and emptied the queue in each of these runs. `MaxRank` was 2 in all three runs.

| Components | Execution limit | Candidate limit per component | Distinct states |
| --- | --- | --- | --- |
| 2 | 2 | 2 | 252 |
| 3 | 3 | 3 | 1,236 |
| 2 | 0 | 2 | 16 |

Temporary checks reached a second component replay with an accepted first component, cancellation during a replay, deadline expiry during a replay, and completion with a confirmed reduction after cancellation.

Use the same command with each configuration below to see a counterexample.

| Configuration | Expected counterexample |
| --- | --- |
| `TupleShrinkingPerComponentCount.cfg` | The second component starts a replay after the total count reaches the limit. TLC reports `AttemptsWithinBudget`. |
| `TupleShrinkingPerComponentTimeout.cfg` | The first component's deadline expires, then a later component starts a replay. TLC reports `NoNewAttemptsAfterStop`. |
| `TupleShrinkingAcceptInterrupted.cfg` | An interrupted replay changes the current input from `<<0, 2>>` to `<<0, 0>>`, which passes the test. TLC reports `CurrentInputStillFails`. |

The [Swift regression tests](../../Tests/PropertyTestingKitTests/Fuzzing/TestCaseShrinkerTests.swift#L262) exercise the shared execution limit, deadline, and cancellation before and during a replay. The timeout test advances an injected clock. The cancellation tests set task cancellation directly or throw `CancellationError` from the replay.
