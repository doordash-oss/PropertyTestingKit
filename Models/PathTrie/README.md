# PathTrie iteration model

This model tracks a coverage bitmap, a PathTrie cursor, and the set of terminal paths across two iterations. It models the first hit, its observer callback, and the two parts of coverage reset as separate steps.

| Model step | Swift or C code |
| --- | --- |
| `RecordFirstHit` | [The edge recorder sets the bitmap bit and classifies the hit](../../Sources/PropertyTestingKit/Coverage/EdgeObserver.swift). |
| `Deliver` | [The PathTrie observer advances the cursor for a first hit](../../Sources/PropertyTestingKit/Fuzzing/CoverageStrategies/PathTrieStrategy.swift). |
| `Judge` | [PathTrie reads the cursor and marks the path terminal](../../Sources/EdgeHooks/PathTrie.swift). |
| `ResetBitmap`, `ResetCursor` | [SanCov clears the bitmap before it calls the observer reset hook](../../Sources/SanCovHooks/SanCovHooks.c). |

The model uses one context, two edge IDs, and at most one callback in flight. It starts with hits eligible for observation and models the novelty decision before sparse coverage is collected. A repeated hit leaves the path unchanged. The model stores terminal paths as sequences, so each prefix can become terminal on its own.

## Run TLC

Set `TLA2TOOLS_JAR` to the absolute path of [tla2tools.jar from TLC 1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4). Run these commands from the repository root.

```sh
cd Models/PathTrie
model_output=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -metadir "$model_output/serialized" PathTrie.tla
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -metadir "$model_output/overlap" -config PathTrieOverlap.cfg PathTrie.tla
```

`PathTrie.cfg` models the recorder lock in the fixed implementation. Judgment waits for active callbacks. The lock covers both reset steps and each dispatched hit, including its callback. A hit belongs to the iteration whose bitmap it updates under the lock. TLC checks that each judgment sees the first hits once and in order, that every callback belongs to the current iteration, and that replay rejects an identical ordered path.

`PathTrieOverlap.cfg` models the original behavior. It is expected to fail `NoStaleCallback`. TLC records a first hit, judges the path, resets the bitmap and cursor, then delivers the old callback to the new cursor. To see the other counterexamples, copy this config and replace its invariant with one of the following.

- `FirstHitsAtJudgment` shows judgment before a recorded hit reaches the trie.
- `ReplayRejectsDuplicates` shows that a hit can enter the fresh bitmap while the reset hook still has work to do. Judgment can then see a different path for the same recorded hits.

The [Swift replay test](../../Tests/PropertyTestingKitTests/Fuzzing/PathTrieStrategyTests.swift) uses the same instrumented helper on both passes. The [recorder tests](../../Tests/PropertyTestingKitTests/Coverage/ContextRecorderTests.swift) isolate synthetic edges and force each of the three overlaps to check that the recorder blocks them.
