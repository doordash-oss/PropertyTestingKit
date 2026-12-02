# Schedule control models

Use TLC to check these models of [ScheduleController.swift](../../Sources/ScheduleControl/ScheduleController.swift).

| Model | Checks |
| --- | --- |
| [SessionRouting](SessionRouting.tla) | Two sessions share the hook. The last session restores the previous hook. The model checks that work cannot stay in a retired session queue, even if the hook found the session before it closed. |
| [DrainProgress](DrainProgress.tla) | The drain stops on completion, caller cancellation, or when dispatches or idle timeouts reach the limit. A completed result can take precedence if completion and cancellation race. The model allows work to stop arriving. It assumes that the drain thread can run, each dispatch returns, and timed waits can expire. |

Each job in the routing model represents one enqueue. The model treats forwarding as a transfer to the original executor. It assumes distinct session IDs and exclusive control of the hook while sessions run. The drain model tracks whether any work is pending. Swift tests cover the runtime ABI, executor behavior, and the order of scheduled jobs.

## Run the models

Use a JDK and [TLC 1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4). From the repository root, set `TLA2TOOLS_JAR` to the absolute path of the downloaded `tla2tools.jar`. Then run these commands.

```sh
cd Models/ScheduleControl
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -metadir "$model_output/routing" SessionRouting.tla
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -metadir "$model_output/drain" DrainProgress.tla
```

## Reproduce the original failures

- In a copy of `SessionRouting.cfg`, set `CloseQueues = FALSE`. TLC finds a job that stays in the retired queue. Remove the `NoStrandedJobs` invariant from that copy to check the late append as a separate action property.
- In a copy of `DrainProgress.cfg`, set `CountIdleTimeouts = FALSE` and `PendingAtLaunch = {TRUE}`. TLC finds a drain that waits after dispatch and never reaches completion or timeout.

Save the copies next to the model files or use absolute paths. Pass the applicable copy to TLC with `-config <path>`.

The [Swift regression tests](../../Tests/ScheduleControlTests/DrainConcurrencyTest.swift) check that queued work runs after teardown, that a late enqueue reaches the original executor, that a suspended job reaches the idle limit, and that caller cancellation stops an unfinished drain.
