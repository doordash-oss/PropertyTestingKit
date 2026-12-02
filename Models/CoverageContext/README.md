# Coverage context lifetime model

A child task can keep a coverage handle after the parent ends the measurement. This model checks reference ownership and routing during that overlap. It starts with one active context, one child with an inherited handle, and an empty thread cache. The parent can replace the context at the same address with a different handle. The model represents that identity as a generation tag.

## Model and implementation

| Model action | C behavior |
| --- | --- |
| `Unregister`, `InvalidateAfterUnregister` | Remove the context under the registry write lock. Increment the cache epoch after releasing the lock. [Registry removal](../../Sources/SanCovHooks/SanCovHooks.c#L417) |
| `ReleaseOwner` | End the measurement and drop the owner's reference. The context stays allocated while the child lookup or cache holds a reference. [Teardown](../../Sources/SanCovHooks/SanCovHooks.c#L868) |
| `AllocateReplacement`, `RegisterReplacement`, `InvalidateAfterRegister` | Allocate a new context at the same address. Add it to the registry and then increment the epoch. [Context setup](../../Sources/SanCovHooks/SanCovHooks.c#L679) · [Registry insertion](../../Sources/SanCovHooks/SanCovHooks.c#L404) |
| `BeginLookup`, `UseCachedRoute` | Read the epoch at the start of a lookup. Use the saved route for the same task when the cache epoch matches. [Cache fast path](../../Sources/SanCovHooks/SanCovHooks.c#L1058) |
| `CheckRegistration`, `ResolveRetainedContext` | Look up the exact handle and take a temporary reference under one read lock. The model allows this identity check to occur after the retain. Install the cache reference or fall back, then release the temporary reference. [Lookup and retain](../../Sources/SanCovHooks/SanCovHooks.c#L624) · [Cache update](../../Sources/SanCovHooks/SanCovHooks.c#L1163) |
| `DropCache` | Release the cache reference when the worker moves to other work and drops its saved route. [Thread-local reference update](../../Sources/SanCovHooks/SanCovHooks.c#L613) |

## Run TLC

Set `TLA2TOOLS_JAR` to the absolute path of [tla2tools.jar from TLC 1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4). Run these commands from the repository root.

```sh
cd Models/CoverageContext
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
  -metadir "$model_output/current" CoverageContext.tla
```

The default config checked 118 distinct states with no violations. TLC checks that all references name a live allocation. It also checks that a new lookup after teardown skips the ended context, and that the child's handle cannot select the replacement. A lookup that started before teardown can still finish on a context it retained. In a separate reachability check, TLC reached a live route, an in-flight lookup and a cached reference that each keep the context alive past teardown, and a fallback after address reuse.

Each broken config removes one protection. Run each check below and look for the named invariant in its error output.

```sh
for case in SplitRetain StaleCache ReusedAddress; do
  java -cp "$TLA2TOOLS_JAR" tlc2.TLC -workers 1 \
    -metadir "$model_output/$case" -config "CoverageContext$case.cfg" CoverageContext.tla
done
```

| Config | Expected counterexample |
| --- | --- |
| `CoverageContextSplitRetain.cfg` | `NoRetainAfterFree`. The child finds the context in the registry. The parent removes it and releases the last reference. The child then tries to retain it. |
| `CoverageContextStaleCache.cfg` | `FreshLookupsAvoidEndedContext`. A lookup that started before teardown installs a valid reference with its old epoch. A fresh lookup reuses that route when it skips the epoch comparison. |
| `CoverageContextReusedAddress.cfg` | `InheritedHandleMatchesContext`. The child finds a live context at the old address and routes to it when it skips the generation comparison. |

The existing Swift tests check the [teardown race](../../Tests/PropertyTestingKitTests/ActiveContextRegistryStressTests.swift#L100), [an inherited route after teardown](../../Tests/PropertyTestingKitTests/StragglerCoverageInheritanceTests.swift#L74), and [the success and failure cases for generation validation](../../Tests/PropertyTestingKitTests/Coverage/ABAInheritanceHandleTests.swift#L66).

## Scope

The model takes the child's inherited handle as input. It leaves out Swift task-local storage internals, task ID reuse, explicit schedule-control targets, observer reentry, and allocator details. Two distinct generations represent two allocations. Handle allocation and C memory ordering are outside the model. The [input coverage model](../InputCoverage/README.md) checks what happens when one measurement stays alive across an input change. The epoch snapshot reflects the completed parent actions in the modeled order. TLC checks safety and deadlock in this instance. The model sets no fairness or progress requirement.
