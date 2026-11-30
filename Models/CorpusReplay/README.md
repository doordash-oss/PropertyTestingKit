# Corpus replay

`FUZZ_CORPUS_MODE` selects the corpus mode for both plain and schedule-controlled fuzz calls. `regressiononly` replays the saved inputs in order, with their saved schedules when applicable. It can run without coverage instrumentation. It makes no corpus writes or deletions. If the corpus is missing, unreadable, or empty, the run executes zero inputs.

## Model

| Action | Swift behavior |
| --- | --- |
| `Resolve` | Resolve the environment override before selecting the runner. [Fuzz API](../../Sources/PropertyTestingKit/Fuzzing/FuzzAPI.swift#L189) |
| `Prepare` | Check coverage for fuzz modes. Check, load, or delete the corpus as directed by the selected mode. [Coverage check](../../Sources/PropertyTestingKit/Fuzzing/FuzzAPI.swift#L192) · [Fuzz modes](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L114) · [Forced replay](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L219) |
| `ReplayEntry` | Take a saved input from the queue and start the test with its saved schedule if present. [Replay seeds](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L276) · [Schedule extractor](../../Sources/PropertyTestingKit/Fuzzing/ScheduleFlatten.swift#L223) · [Test execution](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L223) |
| `FinishReplay` | Stop when the seed queue is empty, including for an empty corpus. [Replay stop plugin](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L299) · [Empty queue check](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzEngine.swift#L154) |
| `Explore` | Run a fuzz campaign. Save a corpus if the mode permits it and the campaign finds entries. [Campaign](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L320) |

Each initial state selects one request. It includes the call-site mode, the normalized environment value, whether the call requests schedule control, whether coverage is available, and the initial state of the corpus. A saved entry has an input identity and, for scheduled runs, a schedule identity. The execution history records both identities and whether the test used schedule control. TLC compares this history with the initial corpus and checks corpus operations against the selected policy.

The model assumes a stable corpus until the call uses it and enough time for each saved input to finish. It combines storage operations when the model has no second actor that could observe or change their order. One representative fresh input stands for exploration. The model omits the real file format, concurrent storage access, task dispatch order, cancellation, and deadlines. It checks safety and completion conditions in the bounded model.

## Run TLC

Set `TLA2TOOLS_JAR` to the path to `tla2tools.jar`. Run these commands from `Models/CorpusReplay`.

```sh
run_dir=$(mktemp -d)
for config in CorpusReplay CorpusReplayWide; do
    java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
        -metadir "$run_dir/$config" -config "$config.cfg" CorpusReplay.tla
done
```

TLC 1.7.4 passed all seven invariants and drained the state queue for both bounds.

| Configuration | Maximum saved inputs | Distinct states |
| --- | ---: | ---: |
| `CorpusReplay` | 2 | 2,228 |
| `CorpusReplayWide` | 4 | 3,272 |

Use the same TLC command with the configurations below. Each configuration expects an invariant violation. A witness negates a scenario so TLC prints the trace when it reaches that scenario.

| Configuration | Expected invariant violation | Trace |
| --- | --- | --- |
| `SkipScheduledOverride` | `ForcedReplayReadOnly` | A scheduled call keeps `.replace` and deletes a corpus even though the environment requests replay. |
| `DropSavedSchedule` | `ReplayUsesSavedPrefix` | A replay runs a saved input with schedule control disabled. |
| `ReplayAsAuto` | `ReplayUsesSavedPrefix` | A forced replay with a missing corpus falls through to fresh input. |
| `ScheduledOverrideWitness` | `NoScheduledOverrideWitness` | With `.replace` and coverage unavailable, `regressiononly` still replays both saved input and schedule pairs. |
| `EmptyReplayWitness` | `NoEmptyReplayWitness` | With `.replace` and a missing corpus, `regressiononly` completes without executing an input. |
| `ReplacementWitness` | `NoReplacementWitness` | With the environment unset, a scheduled `.replace` call can delete, explore, and save. |

## Swift verification

The scheduled replacement test failed on the old implementation. It observed a delete and fresh execution with coverage available. It received `coverageUnavailable` with coverage marked unavailable. It now checks that the call loads the corpus, executes only the saved input under schedule control, returns the saved bytes, and makes no delete or save calls. Separate cases cover missing, unreadable, and empty corpora. The scheduled `.auto` test also checks an explicit `auto` override of `.replace`. [Swift tests](../../Tests/GenericTimerPollerTests/FlattenedScheduleTests.swift#L128)

```sh
swift test
swift test -c release --filter 'FlattenedScheduleTests|CorpusCoordinatorTests'
```
