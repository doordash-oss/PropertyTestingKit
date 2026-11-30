# Pending fuzz inputs and mutation lineage

Each worker has a FIFO queue of inputs and a parallel queue of parent IDs. Seeds and inputs from `queueInputs` have no parent ID. A mutation burst carries the `originID` of the action that created it. The worker asks its scheduler for an input when the pending queue is empty.

## Model

| Action | Swift behavior |
| --- | --- |
| `Init` | Initialize the input buffer from the seeds and fill the parent buffer with empty IDs. [Seed setup](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L157) |
| `QueueBatch` | Append inputs and parent IDs together. Grow a full buffer by copying its live values in read order. [Plugin actions](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L452) · [Ring buffer](../../Sources/FuzzCore/Fuzzing/FuzzEngine/SimpleRingBuffer.swift#L105) |
| `TakePending` | Remove one input and its parent ID in queue order. [Input selection](../../Sources/FuzzCore/Fuzzing/FuzzEngine/FuzzStateMachine.swift#L224) |
| `AskScheduler` | Select an input through the worker's scheduler after the queue is empty. |
| `Finish`, `Stop` | Complete the current input or stop the worker. The model tracks delivery at selection time. |

An independent sequence records each batch as input and parent pairs. TLC compares the rings to this sequence and checks the pair delivered to the test. It also checks write bounds and that the scheduler waits until the queue is empty. Slot zero is the first ring position. The model includes one extra slot to represent an out-of-bounds write as a checked state.

The normal configuration starts with two seeds in a two-slot buffer and uses at most six input identities. A wider run starts with four seeds and uses at most eight identities. Each model batch adds one or two inputs. The model leaves out actual seed values, schedule bytes, coverage, and mutation choices. Stop and exhaustion of the finite input IDs can end the run, so deadlock checking is off.

## Run the checks

Use TLC 1.7.4. From this directory, set `TLA2TOOLS_JAR` and run:

```sh
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/states" -config PendingInputs.cfg PendingInputs.tla
```

TLC explored 9,728 distinct states in the normal configuration and 13,162 in the wider run. Both queues emptied.

- `UnwrappedTail.cfg` uses the old seed initializer. TLC reports `NoOutOfBoundsWrite` after removing one input from a full queue and then appending one input without growing the buffer.
- `LostParent.cfg` drops the mutation's parent ID. TLC reports `CorrectDelivery` when the worker takes that mutation.
- `WrapGrowthWitness.cfg` reaches a run that wraps the queue, grows it, and then asks the scheduler for a new input.

Run `swift test --filter MutationLineageTests`. The [regression test](../../Tests/PropertyTestingKitTests/Fuzzing/MutationLineageTests.swift#L28) starts with 16 seeds. It appends one input after the first seed and then queues two mutation bursts with separate parent IDs. The old buffer delivered the first seed again in place of the appended input. The test also checks that the scheduler runs only after the queue drains.
