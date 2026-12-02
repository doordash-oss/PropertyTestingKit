# PropertyTestingKit

Coverage-guided fuzz testing for Swift.

## Overview

PropertyTestingKit brings coverage-guided fuzzing to Swift Testing:

- **Coverage-guided fuzzing** - Automatically discover inputs that exercise new code paths
- **Swappable coverage strategies** - Choose how "interesting" is judged (path-, edge-, or set-novelty), or write your own
- **Corpus persistence** - Save and replay interesting inputs across test runs
- **Regression testing** - Replay saved corpus to catch regressions
- **Schedule fuzzing** - Deterministically explore concurrent task interleavings to surface order-dependent races
- **High throughput** - ~35M iterations/sec with full per-test concurrent coverage isolation

## Requirements

- macOS 26+ / iOS 26+
- Swift 6.3.3 or later

Build and test the repository with SwiftPM.

```bash
swift build
swift test
```

In Xcode, open `PropertyTestingKit.xcodeproj` and test the `PropertyTestingKit` scheme.

## Installation

### Swift Package Manager

Add PropertyTestingKit to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/doordash-oss/PropertyTestingKit.git", from: "0.0.1"),
],
targets: [
    .testTarget(
        name: "YourTests",
        dependencies: ["PropertyTestingKit"]
    ),
]
```

## Usage

### Coverage-Guided Fuzzing

The `fuzz` function automatically generates inputs that maximize code coverage:

```swift
import Testing
import PropertyTestingKit

@Test func testDatabaseQuery() async throws {
    try await fuzz(seeds: [
        ("users", 0),
        ("users", 100),
        ("orders", -1),
    ]) { table, limit in
        let query = buildQuery(table: table, limit: limit)
        let result = database.execute(query)

        // Properties that should hold for all inputs
        #expect(result.isValid || result.hasError)
        if limit < 0 {
            #expect(result.hasError, "Negative limit should error")
        }
    }
}
```

Pass each test input as a separate closure parameter. If a function takes a tuple, call it from the closure with the inputs grouped into a tuple. Swift Testing issues that reach the fuzzer become counterexamples. An inner `withKnownIssue` can handle an issue before it reaches the fuzzer.

**How it works:**
1. Starts with seed values (yours + type defaults from `MutatorProviding.defaultMutator`)
2. Runs each input and captures coverage
3. Inputs that hit new code paths are saved to the corpus
4. Mutates interesting inputs to discover more paths
5. Stops when the time limit is reached
6. Saves minimal corpus to disk for future runs

**On subsequent runs:**
- Replays saved corpus to check for crashes (regression testing)

### Coverage strategies

`fuzz(coverageStrategy:)` decides what makes an input *interesting* — i.e. worth
saving to the corpus and mutating further. Five strategies are available, from
finest-grained to coarsest:

| `CoverageStrategy` | An input is interesting when… | Notes |
|------|----------|-------|
| `.pathTrie` *(default)* | its full **ordered execution path** is new | Tracks each unique edge *sequence* in a trie, so `A→B→C` differs from `A→C→B`. O(1) per edge hit, judged from a per-edge observer. The most sensitive — separates inputs that hit the same edges in a different order. |
| `.signatureMatch` | the **exact set** of covered edges is new | Inverted-index match with no hashing, so no false positives. Order-insensitive. |
| `.hitCountBuckets` | some edge's **hit count** lands in an unseen bucket | AFL++/libFuzzer counter features: counts are classed into power-of-two buckets (1, 2, 3, 4–7, 8–15, 16–31, 32–127, 128+) per edge. Catches loops that run a meaningfully different number of times; ignores count jitter within a bucket. Subsumes `.newEdge`. |
| `.newEdge` | **any** previously-unseen edge is hit | Pure edge coverage. Coarsest — fastest, smallest corpus. |
| `.alwaysInteresting` | always | Every input is saved unconditionally. For tests that need deterministic corpus growth independent of coverage. |

```swift
@Test func testParser() async throws {
    // AFL-style: keep an input only when it reaches a brand-new edge
    try await fuzz(coverageStrategy: .newEdge) { (input: String) in
        parse(input)
    }
}
```

Finer strategies (`.pathTrie`, `.signatureMatch`) keep more inputs and explore
harder; `.newEdge` keeps the fewest and runs fastest. Reach for `.pathTrie` when
*order* matters — most notably schedule fuzzing (see below), where the same
operations interleaving differently is exactly the bug you're hunting —
`.hitCountBuckets` when loop trip counts matter (classic AFL++/libFuzzer
behavior), and `.newEdge` when you want a small corpus and maximum throughput.

**Custom strategies** are first-class — every built-in is defined through the
same public API. A strategy is *pure judgement*: its decision sees a lazy view
of the run's coverage and returns whether the input was interesting. Storage
is the engine's job; strategies never touch the corpus.

```swift
// Stateless: judge each run's covered edges directly.
let lowEdgeCount = CoverageStrategy { coverage in
    coverage.indices.count > 100
}
```

For stateful strategies, build the state inside `makeEngine` — it's called
once per parallel engine, so state never crosses engines:

```swift
let myTrie = CoverageStrategy(makeEngine: {
    let trie = PathTrie()                       // this engine's state
    return CoverageEngine(
        // The measurement half: called on EVERY hit of every edge that
        // routes to this engine. The second parameter is the first-hit
        // bit — gate on it for loop immunity, like the built-in .pathTrie.
        onEdge: { edge, isFirstHit in
            if isFirstHit { trie.advance(edge) }
        },
        onReset: { trie.reset() }               // runs between iterations
    ) { _ in                                    // the judgement half
        defer { trie.reset() }
        return trie.markTerminalIfUnique()
    }
})
```

Notes:
- `decide` only pays for the coverage snapshot if it reads it — strategies
  that judge from their own `onEdge` state (like `.pathTrie`) reject
  allocation-free.
- Custom strategies work everywhere a built-in does, including under
  `scheduleFuzzing: true`.
- Edges fired by your own `onEdge`/`decide` code are recorded but not
  re-observed, so they can live in instrumented code and take locks safely.

### Corpus Storage

The corpus is saved alongside your test files:

```
Tests/
  MyTests/
    ParserTests.swift
    Corpus/                      # Created automatically
      testParser/
        corpus.json              # Saved inputs (coverage is re-measured on replay)
```

Commit the `Corpus/` directory to version control for deterministic CI runs.

### Fuzzing vs. regression

There are two entry points. `fuzz(...)` explores inputs and maintains a corpus;
`regress(...)` only replays a saved corpus to verify it still passes. The split is
deliberate: regression takes none of the fuzz-only knobs (`seeds`, `coverageStrategy`,
`parallelism`), and its plugins are `AnalysisPlugin`s that can only observe (`stop` /
`recordIssue`) — so it's impossible, at compile time, to hand a replay a configuration or
a plugin that would explore or mutate the corpus.

When a deadline, cancellation, or plugin stop leaves saved inputs unchecked,
replay throws `FuzzError.incompleteReplay`. The error gives the number of saved
inputs, the number checked, and the stop reason. A test failure found during
replay takes precedence. Reaching the time limit during exploration ends the run
normally when no test fails.

`fuzz(...)` takes a `persistence:` policy controlling how it treats an existing corpus:

| `CorpusPersistence` | Behavior |
|------|----------|
| `.auto` | Replay the corpus if one exists, otherwise fuzz fresh and save (default) |
| `.replace` | Delete any existing corpus, fuzz fresh, and save |
| `.extend` | Load the existing corpus as seeds, fuzz, and save |
| `.ephemeral` | Fuzz in memory only — ignore any existing corpus and don't save (nothing touches disk) |

**Per-test control:**

```swift
@Test func testParser() async throws {
    // Force re-fuzzing even if a corpus exists
    try await fuzz(persistence: .replace) { (input: String) in
        parse(input)
    }
}

@Test func testExtendCorpus() async throws {
    // Build on the existing corpus with a longer duration
    try await fuzz(persistence: .extend, duration: .seconds(120)) { (input: String) in
        parse(input)
    }
}

@Test func testParserRegression() async throws {
    // Replay the saved corpus only — fails if any saved input now trips the test
    try await regress { (input: String) in
        parse(input)
    }
}
```

**Suite-level control via environment:**

`FUZZ_CORPUS_MODE` overrides the `persistence` argument for both plain and schedule-controlled fuzzing. Use `refuzzextend` for longer campaigns outside the standard CI run.

```bash
# Re-fuzz all tests, replacing existing corpora
FUZZ_CORPUS_MODE=refuzzreplace swift test

# Extend existing corpora with more fuzzing (2 minute duration)
FUZZ_CORPUS_MODE=refuzzextend FUZZ_DURATION=120 swift test

# CI mode: force every fuzz test to replay-only — no exploration (fast, deterministic).
# regress(...) tests always replay regardless of this variable.
FUZZ_CORPUS_MODE=regressiononly swift test
```

### Custom Seeds

Provide domain-specific seeds to guide the fuzzer toward edge cases:

```swift
@Test func testNumberParser() async throws {
    try await fuzz(seeds: [
        "0", "-0", "+0",           // Zero variants
        String(Int.max),           // Boundary
        String(Int.min),           // Boundary
        "1.5", "1e10",             // Invalid formats
        "   42   ",                // Whitespace
    ]) { input in
        if let n = NumberParser.parse(input) {
            // Round-trip property
            #expect(NumberParser.parse(String(n)) == n)
        }
    }
}
```

### Custom Mutators

Use domain-specific mutation strategies instead of the default `MutatorProviding` conformance:

```swift
@Test func testInputValidation() async throws {
    // Single mutator with multiple strategies
    try await fuzz(using: String.mutators(.sql, .xss)) { input in
        let sanitized = sanitize(input)
        #expect(!sanitized.contains("DROP TABLE"))
        #expect(!sanitized.contains("<script>"))
    }
}

@Test func testAPIEndpoint() async throws {
    // Multiple mutators for multiple inputs
    try await fuzz(
        using: String.mutators(.urls), Int.mutators(.ports)
    ) { (url: String, port: Int) in
        let result = connect(to: url, port: port)
        #expect(result.isValid || result.hasError)
    }
}
```

**Built-in String strategies:**
- `.phoneNumbers` - Phone number formats (+1-800-555-1234, etc.)
- `.emails` - Email addresses and edge cases
- `.urls` - URLs including protocol-relative and javascript:
- `.sql` - SQL injection payloads (DROP TABLE, OR 1=1, etc.)
- `.xss` - XSS payloads (script tags, event handlers, etc.)
- `.unicode` - Unicode edge cases (emoji, RTL, zero-width, etc.)
- `.whitespace` - Various whitespace characters
- `.empty` - Empty and near-empty strings
- `.boundaries` - Length boundaries (0, 1, 255, 256, 65535)

**Built-in Int strategies:**
- `.boundaries` - Integer boundaries (0, ±1, Int.max, Int.min, etc.)
- `.ports` - Common port numbers (22, 80, 443, 8080, 65535, etc.)
- `.httpStatusCodes` - HTTP status codes (200, 404, 500, etc.)
- `.negative` - Negative values
- `.powers` - Powers of two

**Built-in Double strategies:**
- `.boundaries` - Floating point boundaries
- `.special` - NaN, infinity, ulp
- `.percentages` - Values in 0-1 range with edge cases

Strategies can be composed — mutations from all strategies are applied to seeds from all strategies, enabling cross-strategy fuzzing (e.g., SQL mutations applied to XSS seeds).

### MutatorProviding Protocol

Types conforming to `MutatorProviding` provide a default mutator for fuzzing. When no explicit mutator is passed to `fuzz()`, the type's `defaultMutator` is used automatically.

```swift
extension MyType: MutatorProviding {
    public static var defaultMutator: Mutator<MyType> {
        Mutator(
            seeds: [
                MyType(field: "default"),
                MyType(field: "edge-case"),
            ],
            mutate: { value in
                // Return variations of value
                [MyType(field: value.field.uppercased())]
            },
            generate: { rng in
                // Generate a random value
                MyType(field: String((0..<5).map { _ in
                    Character(UnicodeScalar(UInt8.random(in: 65...90, using: &rng)))
                }))
            }
        )
    }
}
```

Built-in `MutatorProviding` conformances: `Bool`, `Int`, `UInt`, `UInt8`, `Double`, `Character`, `String`, `Optional`, `Array`

The `Mutator` struct has three components:
- **`seeds`**: Starting values for fuzzing
- **`mutate`**: Takes a value and returns variations of it
- **`generate`**: Creates a fresh random value (called when the mutation queue is exhausted)

You can omit `generate` — it defaults to picking a random seed:

```swift
let mutator = Mutator<Int>(
    seeds: [0, 1, -1, Int.max],
    mutate: { [$0 + 1, $0 - 1, $0 * 2] }
)
```

### When Fuzzing Finds a Bug

When fuzzing discovers a failing input, you'll see a detailed report:

```
Fuzz test failure #1

Failing input:
{
  "userId": -9223372036854775808,
  "name": "x"
}

Error:
ValidationError: User ID cannot be negative

Fuzz run stats:
  - Total inputs tested: 847
  - Stop reason: timeLimit
```

The failure includes:
- **Failing input**: The exact input that caused the failure (JSON-formatted for complex types)
- **Error**: The error that was thrown
- **Fuzz run stats**: Context about the fuzzing session

To reproduce the failure, the failing input is automatically saved to the corpus and will be replayed on subsequent test runs.

### Coverage Gap Detection

Find functions with incomplete test coverage using the coverage gap plugin:

```swift
@Test func testParser() async throws {
    try await fuzz(
        plugins: { [.corpusMutation(), .coverageGap()] }
    ) { (input: String) in
        parse(input)
    }
}
```

After fuzzing completes, coverage gaps are reported as test issues:

```
Coverage gap: parseNumber in Parser.swift is 75% covered (lines: 42, 47, 51)
```

This helps identify:
- Branches not exercised by the fuzzer
- Dead code or unreachable paths
- Areas needing additional seeds or mutators

See [Plugins](#plugins) for more details on the plugin system.

### Plugins

The fuzzer uses a plugin system to customize behavior:

```swift
try await fuzz(
    plugins: { [.corpusMutation(), .plateauDetector()] }
) { (input: String) in
    parse(input)
}
```

A plugin receives synchronous events (per-iteration) and async events (start, end, failure),
and can return actions (stop, queue inputs, record issues, etc.). There are two plugin types:

- **`FuzzPlugin`** — full plugins that may emit write actions (queue inputs, mutate, submit to
  the corpus). Valid only in `fuzz(...)`.
- **`AnalysisPlugin`** — observe-only plugins whose actions are limited to `stop` / `recordIssue`.
  Valid in both `regress(...)` and `fuzz(...)` (auto-lifted via `.asFuzzPlugin()`). The
  observe-only factories below (e.g. `.coverageGap()`, the stopping detectors) are
  `AnalysisPlugin`s, which is why a regression replay can never be handed a corpus-mutating plugin.

#### Built-in plugins

| Plugin | Category | Description |
|---------|----------|-------------|
| `.mutation()` | Mutation | Basic: queues mutations when new coverage is found |
| `.corpusMutation()` | Mutation | AFL-style: re-mutates random interesting inputs when queue drains (default) |
| `.energyMutation()` | Mutation | Entropic: Shannon entropy weighted selection from interesting inputs |
| `.shrinking()` | Shrinking | Delta-debugging shrink on failure to find minimal reproducer |
| `.plateauDetector()` | Stopping | Stops when coverage discovery rate drops below threshold |
| `.stadsDetector()` | Stopping | Statistical stopping using STADS methodology |
| `.saturationDetector()` | Stopping | Stops when coverage growth saturates |
| `.coverageGap()` | Analysis | Reports partially-covered functions after fuzzing completes |

#### Custom plugins

Create a custom plugin by constructing `FuzzPlugin` directly (use `AnalysisPlugin` instead if
it only observes, so it also works in `regress(...)`):

```swift
let loggingPlugin = FuzzPlugin<String>(
    id: "logger",
    handleSync: { event in
        switch event {
        case .iteration(let ctx):
            if ctx.newCoverage != nil {
                print("New coverage from: \(ctx.input)")
            }
        }
        return []
    },
    handleAsync: { event in
        switch event {
        case .start(let ctx):
            print("Fuzzing started, max duration: \(ctx.maxDuration)")
        case .end:
            print("Fuzzing complete")
        case .failureFound(let ctx):
            print("Failure: \(ctx.input)")
        }
        return []
    }
)

try await fuzz(
    plugins: { [.corpusMutation(), loggingPlugin] }
) { (input: String) in
    parse(input)
}
```

### Schedule Fuzzing (concurrency races)

Order-dependent concurrency bugs are notoriously hard to reproduce: they depend on how the
runtime happens to interleave concurrent tasks. Pass `scheduleFuzzing: true` and the fuzzer
also explores the *interleaving order* of the tasks your test spawns — turning a rare race
into a deterministic, replayable failure.

This is inspired by **ConFuzz** (Padhiyar & Sivaramakrishnan, [_Coverage-guided Property Fuzzing
for Event-driven Programs_, PADL 2021](https://kcsrk.info/papers/confuzz_padl21.pdf)), which has
AFL mutate both program inputs *and* the concurrent schedule, using coverage feedback to drive
assertions to fail.

```swift
@Test func concurrentCounterIsConsistent() async throws {
    try await fuzz(scheduleFuzzing: true) { (workers: Int) in
        let counter = Counter()  // your type under test
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<(1 + abs(workers % 8)) {
                group.addTask { await counter.bump() }
            }
        }
        // If `Counter` has an order-dependent race, schedule fuzzing finds the
        // interleaving that violates this — and saves it for replay.
        #expect(await counter.value == 1 + abs(workers % 8))
    }
}
```

**How it works:**

Normally the Swift runtime decides when each of your concurrent tasks gets to run, and that
timing shifts from run to run — which is exactly why races are flaky and hard to reproduce.
Schedule control takes that decision away from the runtime and gives it to the fuzzer:

1. **It intercepts task scheduling.** For the tasks your test spawns (`Task {}`, task groups,
   continuations), it captures them instead of letting the runtime dispatch them freely, and
   runs them **one at a time on a single thread** — a fully serialized, deterministic drain.
2. **The schedule bytes decide who runs next.** Whenever more than one task is runnable, the
   scheduler has to choose one. That choice is driven by the fuzzed bytes: the *k*-th decision
   reads byte *k* and picks `byte % (number of runnable tasks)`. So one byte string describes
   one exact interleaving, end to end.
3. **The fuzzer searches interleavings like it searches inputs.** Mutating the bytes reorders
   *who runs when*, exploring the space of possible interleavings. A byte string that trips your
   assertions is a concrete schedule — saved to the corpus and **replayed deterministically**,
   so a once-in-a-thousand race becomes a test that fails the same way every time.

Schedule bytes are generated, saved, and replayed with the test inputs. The test
closure receives its declared inputs. A scheduled run uses one engine, the selected
mutation scheduler and coverage strategy, and an empty list of event plugins.
A scheduled input waits for the body and the `Task {}` tasks it starts to
finish. For a timer or poller, inject a clock the test can advance. Wait for
the timer to sleep before you advance the clock. Stop the poller before the
test body returns. The drain waits for its tasks to finish.

Use `ScheduleController.detached` from `ScheduleControl` to include a detached
task in the session. The helper carries the scheduler's context. Other task-local
values, including Swift Testing's assertion capture scope, follow detached task
rules. Await the task handle to check its result or error. Cancellation or a drain
limit can end a run while tasks are still active. See the [task lifetime model](Models/ScheduledTaskLifetime/README.md).

See the [TLA+ models](Models/ScheduleControl/README.md) for session routing and drain progress.
The [PathTrie model](Models/PathTrie/README.md) covers first-hit recording, reset, and replay.
For inherited routing during teardown and address reuse, see the [coverage context lifetime model](Models/CoverageContext/README.md).

### Building with Coverage

Your test target must be compiled with SanitizerCoverage flags. Add these to your `Package.swift`:

```swift
.testTarget(
    name: "MyTests",
    dependencies: ["PropertyTestingKit"],
    swiftSettings: [
        .unsafeFlags([
            "-sanitize=undefined",
            "-sanitize-coverage=edge,pc-table"
        ])
    ]
)
```

Then run tests normally:

```bash
swift test
```

Instrumentation is required: every strategy judges coverage, so an
uninstrumented binary can only ever build empty corpora. `fuzz(...)` throws
`FuzzError.coverageUnavailable` at campaign start rather than silently fuzzing
to no effect. (Replays — `regress(...)` and `FUZZ_CORPUS_MODE=regressiononly` —
run fine without instrumentation.)

## Performance

Benchmarked on Apple M3 Max (12 P-cores @ 4.05 GHz, 4 E-cores @ 2.75 GHz, 64 GB RAM):

| Configuration | Throughput | Per Core Per GHz |
|---------------|------------|------------------|
| Single `fuzz()` call | ~35M iter/sec | ~587K iter/GHz/sec |
| 8 concurrent `fuzz()` calls | ~33M iter/sec | ~554K iter/GHz/sec |
| 16 concurrent `fuzz()` calls | ~32M iter/sec | ~537K iter/GHz/sec |

## License

This project is licensed under the Apache License 2.0.
See [LICENSE](LICENSE) for details.

## Notices

See [NOTICE.txt](NOTICE.txt) for third-party components and attributions.

## Contributor License Agreement (CLA)

Contributions to this project require agreeing to the DoorDash Contributor License Agreement.
See [CONTRIBUTOR_LICENSE_AGREEMENT.md](CONTRIBUTOR_LICENSE_AGREEMENT.md).
