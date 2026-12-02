# Parallel campaign cancellation

A campaign stop tells the coordinator to cancel the sibling engines. The coordinator must still collect one result from each engine and keep every failure they recorded. An engine stop applies to one engine. A failure alone does not request a campaign stop.

## Model

The model starts with every engine registered in one task group. Each engine can have one input in progress. It keeps a failure count and a stop scope. The `returned` sequence records the order in which child results enter the group. The `collected` sequence records the results that the coordinator takes for the merge. These two steps can occur at different times.

| Action | Swift behavior |
| --- | --- |
| `StartInput` | The engine passes the loop checks for cancellation and local stops. The model marks the input as in progress at this point. [Engine loop](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L204) |
| `CompleteInput` | The execution can record a failure and a plugin can request a stop. An input in progress can finish after cancellation. [Failure recording](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L262) |
| `PublishResult` | The engine returns its failures and stop scope. The result can wait in the task group. [Engine result](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L378) |
| `CollectResult` | The coordinator takes a result in completion order. A campaign-stop result makes the coordinator signal cancellation to each engine that still runs. [Task group loop](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L448) |
| `FinishCampaign` | All child tasks have returned. The coordinator merges the collected results. [Result merge](../../Sources/PropertyTestingKit/Fuzzing/CorpusCoordinator.swift#L466) |

The checks require collection in completion order, at most one collection per engine, and cancellation of any running engine when the coordinator receives a campaign stop. At campaign completion they require every engine in the collection and compare the merged failure count with the sum of all local counts.

The model combines input completion, failure recording, and the plugin stop decision into one action. Result publication stays separate so cancellation can arrive after the engine records a failure and before it returns. Counts stand in for failure payloads. The model omits corpus data, stop-reason text, and cancellation from the caller. It checks safety. Return time depends on how soon tests and plugins respond to cancellation.

## Run TLC

Set `TLA2TOOLS_JAR` to the absolute path of `tla2tools.jar`. These commands run from the repository root. [TLC 1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)

```sh
cd Models/CampaignCancellation
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/drain" CampaignCancellation.tla
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/break" -config CampaignCancellationBreakAfterStop.cfg \
  CampaignCancellation.tla
```

The default configuration allows two engines and two failures per engine. TLC checked 1,386 distinct states with no violations. With `EngineCount = 3`, it checked 67,338 distinct states with no violations. Both runs finished with empty queues. Separate reachability checks found a queued sibling failure, a failure from a canceled sibling in the final result, an input that failed after cancellation, and a sibling that started an input after the coordinator received an engine stop.

The `break` configuration models the former loop. The loop stops collection after the first campaign stop. Swift still waits for all child tasks to return. TLC reports `NoFailuresLostAtFinish`. In the trace, the campaign-stop result enters the group first. A sibling result with one failure enters the group before collection resumes. The coordinator takes the campaign-stop result and exits the loop with the sibling result still in the group.

## Swift regression

Run `swift test --filter ParallelEarlyCancelTest`. The new test waits for the sibling to record a failure before the first engine requests a campaign stop. The sibling returns after it receives cancellation. The test checks that the merged result contains the failure once, counts both seeds, and keeps the campaign stop flag and reason. The former loop dropped the failure and the sibling seed count. [Regression test](../../Tests/PropertyTestingKitTests/Fuzzing/ParallelEarlyCancelTest.swift#L115)
