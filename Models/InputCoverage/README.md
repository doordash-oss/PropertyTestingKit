# Coverage attribution between inputs

Each fuzz worker reuses its coverage buffer and strategy state. A child task inherits a handle for the test execution that created it. When that execution finishes, the handle expires. A task can continue to run after its input ends. Its edges must stay out of this worker's later input measurements.

## Model

| Action | Production behavior |
| --- | --- |
| `Reset` | Clear the buffer and the strategy's per-input state. Issue a new handle and bind it for one test execution. [Swift execution scope](../../Sources/PropertyTestingKit/Fuzzing/CoverageStrategies/CoverageProbe.swift#L106) |
| `Spawn` | A child task inherits the test's handle. |
| `Resolve` | Look up and retain the context for the exact handle. A cached route can also retain a context and its handle. [Lookup](../../Sources/SanCovHooks/SanCovHooks.c#L624) |
| `Close` | Expire the handle under the recorder lock. The registry retains the context until the worker ends the measurement. Swift closes the scope when the test returns or throws. [Native scope](../../Sources/SanCovHooks/SanCovHooks.c#L748) |
| `Record` | Check the selected handle again under the recorder lock before writing to the buffer or calling the strategy observer. [Recorder](../../Sources/SanCovHooks/SanCovHooks.c#L1421) |

TLC tracks the input that created each child and the input that owns the buffer when an edge is recorded. It checks that these inputs match and that inherited writes only occur while the scope is open. One record represents a hit in both the bitmap and the observer. The model combines reset and open because no child can inherit the new handle before Swift installs it. It leaves out owner-task routing, Swift task identity reuse, reference counting, and C memory ordering. The [coverage lifetime model](../CoverageContext/README.md) checks context allocation and release.

## Run the checks

Use TLC 1.7.4. From this directory, set `TLA2TOOLS_JAR` and run:

```sh
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/states" -config InputCoverage.cfg InputCoverage.tla
```

TLC explored 143 distinct states for two inputs and two children. A run with three inputs and three children explored 2,557 distinct states. Both queues emptied. Deadlock checking is off because no actions are required after the last input closes.

- `CampaignHandle.cfg` shares one handle across inputs. TLC reports `OnlyOwnInputWrites` when a child from the first input records into the second.
- `TrustResolvedRoute.cfg` checks the handle at lookup only. TLC reports the same violation when a resolved route waits until after the buffer is reused.
- `PreviousRouteWitness.cfg` reaches an input where the recorder rejects an old route and records a hit from a current child.

Run `swift test --filter 'StragglerCoverageInheritanceTests|ABAInheritanceHandleTests|InheritanceTest'`. The [regression test](../../Tests/PropertyTestingKitTests/StragglerCoverageInheritanceTests.swift#L75) uses `fuzz` to release a task from input one during input two. It checks that only the child of input two reaches the strategy observer.
