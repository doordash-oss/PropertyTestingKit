# Mutation pool feature ownership

With `.featureOwnership`, an accepted input joins the mutation pool if it claims a new feature or takes one from a larger input. An equal-size input leaves the claim with the earlier owner. When a resident loses its last claim, the pool removes it before it checks capacity. A resident that leaves for capacity keeps its claims. This prevents an equal-size input from taking a feature just because its owner is out of the pool.

## Model and implementation

One engine task runs the pool. The model uses separate steps for the order inside an admission. A draw or a new admission can start after the current one finishes. The model takes resolved feature lists and sizes as inputs. It checks membership with passive policies and lets any live resident be the victim when capacity requires an eviction. A draw can select any live resident at generation ratio zero. The model uses small integer sizes and checks safety and deadlock within the configured bounds.

| Model action | Swift behavior |
| --- | --- |
| `Judge`, `Transfer` | Collect the claimable feature occurrences, then update ownership and the counts. Give an ID to each admitted input. Keep the full feature set in the model history for the checks. Model IDs start at one. [FeatureOwnershipLedger](../../Sources/PropertyTestingKit/Fuzzing/Scheduler/FeatureOwnershipLedger.swift#L51) |
| `RemoveReduceLosers` | Remove live entries that lost their last feature. An owner that already left for capacity needs no second removal. [Admission](../../Sources/PropertyTestingKit/Fuzzing/Scheduler/WeightedPoolCore.swift#L189) · [Removal](../../Sources/PropertyTestingKit/Fuzzing/Scheduler/WeightedPoolCore.swift#L258) |
| `MakeRoom`, `Insert` | Free a slot if the pool is still full. Leave the victim's ledger claims in place. Insert the new entry with the next ID. [Capacity and insertion](../../Sources/PropertyTestingKit/Fuzzing/Scheduler/WeightedPoolCore.swift#L192) |
| `Decide` | Draw from the live IDs or generate a new input if the pool is empty. [Draw decision](../../Sources/PropertyTestingKit/Fuzzing/Scheduler/WeightedPoolCore.swift#L238) |

The model checks the owner of each feature against the smallest input in the admission history. It also checks that each rejection has no available claim and that the ledger counts distinct features. At the insertion boundary it checks that the pool removed the entries that lost their claims and freed only the necessary capacity. It checks that the ledger and pool agree on IDs, residents fit within capacity, and mutation uses live IDs.

## Run TLC

Set `TLA2TOOLS_JAR` to the absolute path of [tla2tools.jar from TLC 1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4). Run these commands from the repository root.

```sh
cd Models/PoolOwnership
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/current" PoolOwnership.tla
```

TLC checked 1,532 distinct states in the default configuration with two features, three admissions, and capacities one and two. It also checked 215,328 distinct states with `FeatureCount = 3` and `MaxAdmissions = 4`. Both runs completed with empty queues and no violations. Each input can report up to three feature occurrences and has size one or two.

Separate reachability checks found a reduction that spares the other resident at capacity two, a rejected tie and a successful smaller claim against an evicted owner, and a live draw after eviction. With three features, TLC also reached an admission that removes a resident for capacity at capacity two.

Run each of these configs and look for the named invariant in the error output.

```sh
for case in CapacityFirst ForgetClaims OvercountDuplicates; do
  java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
    -metadir "$model_output/$case" -config "PoolOwnership$case.cfg" PoolOwnership.tla
done
```

| Config | Expected counterexample |
| --- | --- |
| `PoolOwnershipCapacityFirst.cfg` | `RoomForExactlyOneNewEntry`. The pool removes a resident for capacity and then removes the owner that lost its last claim. Removing that owner first would have made enough room. |
| `PoolOwnershipForgetClaims.cfg` | `ClaimsMatchHistory`. The pool removes a resident for capacity and clears its feature claim. An equal-size input can now claim that feature. |
| `PoolOwnershipOvercountDuplicates.cfg` | `CountsMatchDistinctFeatures`. A feature appears twice in the new input. Both occurrences count even though the entry has only one distinct claim. |

## Swift tests

Run `swift test --filter 'FeatureOwnership|PoolCapacity'` from the repository root. The tests cover [removal before the capacity check](../../Tests/PropertyTestingKitTests/Fuzzing/PoolCapacityTests.swift#L93), [a tie and a smaller claim after capacity eviction](../../Tests/PropertyTestingKitTests/Fuzzing/PoolCapacityTests.swift#L78), and [draw membership after reduction](../../Tests/PropertyTestingKitTests/Fuzzing/FeatureOwnershipTests.swift#L142).

The repeated-feature test starts with two distinct features and a duplicate. The first smaller input takes one feature and the second takes the other. The old owner leaves after the second transfer. [Repeated features](../../Tests/PropertyTestingKitTests/Fuzzing/FeatureOwnershipTests.swift#L71)
