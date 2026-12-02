// Copyright 2026 DoorDash, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Clocks
import Dependencies
import Foundation
import Testing
@testable import PropertyTestingKit
@testable import FuzzCore
@testable import ScheduleControl

/// Guards the flattened-pack schedule design: schedule fuzzing runs the engine
/// over the extended pack `([UInt8], repeat each UserInput)`, but the user's test
/// and the returned result must see only the user's own inputs, with the schedule
/// bytes surfaced separately via `entry.scheduleBytes`.
@Suite("Flattened Schedule Pack", .timeLimit(.minutes(1)))
struct FlattenedScheduleTests {

    private struct PeelTestError: Error {}

    /// Deterministic contract test for `peelScheduleResult` — no scheduling, no
    /// timing, so it is robust under parallel test execution. Builds a result over
    /// the extended pack `([UInt8], Int, String)` and verifies the peel moves
    /// element 0 onto `scheduleBytes` while leaving the user's `(Int, String)`
    /// input intact, for both corpus entries and failures.
    @Test("peelScheduleResult moves element 0 to scheduleBytes and keeps the user input")
    func peelMovesElementZeroToScheduleBytes() throws {
        let entry = CorpusEntry<[UInt8], Int, String>(
            input: [9, 8, 7], 42, "hi",
            scheduleBytes: nil,
            sparseCoverage: SparseCoverage(indices: [1, 2]),
            entryType: .coverage,
            failure: nil
        )
        let extended = FuzzResult<[UInt8], Int, String>(
            corpus: CorpusSnapshot(entries: [entry]),
            failures: [(input: ([5, 6], 7, "bye"), error: PeelTestError(), timeElapsed: 0.25, scheduleBytes: nil)],
            stats: FuzzStats(totalInputs: 1, seeds: 0, mutations: 0, generations: 1, duration: 0.5),
            wasRegression: false
        )

        let peeled = peelScheduleResult(extended, inputTypes: Int.self, String.self)

        // Corpus entry: input peeled to (Int, String), schedule bytes surfaced.
        try #require(peeled.corpus.entries.count == 1)
        let e = peeled.corpus.entries[0]
        let (ei, es) = e.input
        #expect(ei == 42)
        #expect(es == "hi")
        #expect(e.scheduleBytes == [9, 8, 7])
        #expect(e.sparseCoverage.indices == [1, 2])

        // Failure: input peeled to (Int, String); the schedule that triggered it is
        // lifted from element 0 onto the `scheduleBytes` slot so it can be reproduced.
        try #require(peeled.failures.count == 1)
        #expect(peeled.failures[0].input.0 == 7)
        #expect(peeled.failures[0].input.1 == "bye")
        #expect(peeled.failures[0].error is PeelTestError)
        #expect(peeled.failures[0].scheduleBytes == [5, 6])

        #expect(peeled.stats.totalInputs == 1)
        #expect(peeled.wasRegression == false)
    }

    /// Round-trip contract: a corpus produced by a scheduled run must save and
    /// reload intact. During schedule fuzzing the engine runs over the extended
    /// pack `([UInt8], repeat each UserInput)` where element 0 is the schedule, and
    /// `FuzzStateMachine` also populates the entry's `scheduleBytes` field from the
    /// element-0 extractor. Persistence happens with `scheduleFuzzing: false` (to
    /// the engine, element 0 is just a normal input). The schedule must survive as
    /// element 0 and the user input must be recovered — without the schedule bytes
    /// being written twice (which corrupts the entry and makes it fail to decode).
    @Test("Scheduled corpus round-trips through save and reload")
    func scheduledCorpusRoundTrips() throws {
        let schedule: [UInt8] = [9, 8, 7, 6]
        let entry = CorpusEntry<[UInt8], Int>(
            input: schedule, 42,
            // The engine sets this from the element-0 extractor during a scheduled run.
            scheduleBytes: schedule,
            sparseCoverage: SparseCoverage(indices: [1, 2]),
            entryType: .coverage,
            failure: nil
        )
        let snapshot = CorpusSnapshot<[UInt8], Int>(entries: [entry])

        // Schedule bytes persist as input element 0 (a normal element); there is no
        // separate schedule-bytes encoding flag.
        let data = try JSONEncoder.corpusEncoder().encode(snapshot)
        let reloaded = try JSONDecoder.corpusDecoder()
            .decode(CorpusSnapshot<[UInt8], Int>.self, from: data)

        try #require(reloaded.entries.count == 1)
        let (bytes, value) = reloaded.entries[0].input
        #expect(bytes == schedule, "schedule bytes must round-trip as input element 0")
        #expect(value == 42, "user input must be recovered intact")
    }

    @Test func peelsUserBytesAndAnOptionalValue() throws {
        let entry = CorpusEntry<[UInt8], [UInt8], Int?>(
            input: [1, 2], [3, 4], nil,
            sparseCoverage: SparseCoverage()
        )
        let result = FuzzResult(
            corpus: CorpusSnapshot(entries: [entry]),
            failures: [],
            stats: FuzzResult<[UInt8], [UInt8], Int?>.empty.stats,
            wasRegression: true
        )

        let peeled = peelScheduleResult(result, inputTypes: [UInt8].self, Int?.self)
        let restored = try #require(peeled.corpus.entries.first)
        #expect(restored.scheduleBytes == [1, 2])
        #expect(restored.input.0 == [3, 4])
        #expect(restored.input.1 == nil)
    }

    @Test(arguments: [false, true])
    func replaysAnExistingMixedScheduleCorpus(useOverride: Bool) async throws {
        let saved = Data(#"[[[9,8,7],42,"saved"]]"#.utf8)
        let seen = SyncBox<[(Int, String)]>([])

        let result = try await withDependencies {
            $0.environment = EnvironmentClient(environment: { useOverride ? ["FUZZ_CORPUS_MODE": "auto"] : [:] })
            $0.corpusPersistence = CorpusPersistenceClient(
                save: { _, _ in Issue.record("Replay must not write the corpus") },
                load: { _ in saved },
                exists: { _ in true },
                delete: { _ in Issue.record("Replay must not delete the corpus") }
            )
        } operation: {
            try await fuzz(
                duration: .seconds(10),
                persistence: useOverride ? .replace : .auto,
                scheduleFuzzing: true
            ) { (number: Int, text: String) in
                seen.update { $0.append((number, text)) }
            }
        }

        #expect(result.wasRegression)
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.0 == 42)
        #expect(seen.value.first?.1 == "saved")
        #expect(result.corpus.entries.first?.scheduleBytes == [9, 8, 7])
    }

    @Test(arguments: [true, false])
    func regressionOnlyOverridesScheduledReplacement(coverageAvailable: Bool) async throws {
        let saved = Data(#"[[[9,8,7],42,"saved"]]"#.utf8)
        let seen = SyncBox<[(number: Int, text: String, controlled: Bool)]>([])
        let operations = SyncBox<[String]>([])

        let result = try await withDependencies {
            $0.environment = EnvironmentClient(environment: { ["FUZZ_CORPUS_MODE": "regressiononly"] })
            $0.coverageCounters.isAvailable = { coverageAvailable }
            $0.corpusPersistence = CorpusPersistenceClient(
                save: { _, _ in operations.update { $0.append("save") } },
                load: { _ in
                    operations.update { $0.append("load") }
                    return saved
                },
                exists: { _ in true },
                delete: { _ in operations.update { $0.append("delete") } }
            )
        } operation: {
            try await fuzz(
                seeds: [(7, "fresh")],
                duration: .seconds(1),
                persistence: .replace,
                scheduleFuzzing: true
            ) { (number: Int, text: String) in
                let controlled = SessionTag.id != nil
                seen.update { $0.append((number, text, controlled)) }
            }
        }

        #expect(operations.value == ["load"])
        #expect(result.wasRegression)
        #expect(result.stats.totalInputs == 1)
        #expect(result.stats.generations == 0)
        #expect(result.stats.mutations == 0)
        #expect(result.corpus.entries.first?.scheduleBytes == [9, 8, 7])
        #expect(seen.value.count == 1)
        #expect(seen.value.first?.number == 42)
        #expect(seen.value.first?.text == "saved")
        #expect(seen.value.first?.controlled == true)
    }

    @Test(arguments: [nil, "invalid JSON", "[]"] as [String?])
    func scheduledRegressionOnlyDoesNoWorkWithoutUsableInputs(contents: String?) async throws {
        let result = try await withDependencies {
            $0.environment = EnvironmentClient(environment: { ["FUZZ_CORPUS_MODE": "regressiononly"] })
            $0.coverageCounters.isAvailable = { false }
            $0.corpusPersistence = CorpusPersistenceClient(
                save: { _, _ in Issue.record("Replay must not write the corpus") },
                load: { _ in Data(try #require(contents).utf8) },
                exists: { _ in contents != nil },
                delete: { _ in Issue.record("Replay must not delete the corpus") }
            )
        } operation: {
            try await fuzz(
                seeds: [7],
                duration: .seconds(1),
                persistence: .replace,
                scheduleFuzzing: true
            ) { (_: Int) in
                Issue.record("Replay must not run a fresh input")
            }
        }

        #expect(result.wasRegression)
        #expect(result.corpus.entries.isEmpty)
        #expect(result.stats.totalInputs == 0)
    }

    /// Integration smoke: a scheduled fuzz over a multi-element pack `(Int, String)`
    /// exercises the peel end-to-end through the engine. The user closure is typed
    /// `(Int, String)`, so a leaked `[UInt8]` schedule element would be a compile
    /// error; any entries produced must carry length-preserved schedule bytes and
    /// a `(Int, String)` input. Under heavy parallel load the scheduled run can be
    /// starved to zero iterations (as the other scheduled tests tolerate), so this
    /// asserts the per-entry contract only when entries are produced.
    @Test("Scheduled fuzz over a multi-element pack peels correctly", .timeLimit(.minutes(1)))
    func scheduledFuzzMultiElementPeel() async throws {
        try await withDependencies {
            $0.continuousClock = ImmediateClock()
        } operation: {
            let result = try await fuzz(
                using: Mutator<Int>(seeds: [1, 2, 3], mutate: { v, rng in Bool.random(using: &rng) ? v &+ 1 : v &- 1 }),
                       Mutator<String>(seeds: ["a", "bb"], mutate: { s, _ in s + "x" }),
                duration: .milliseconds(200),
                persistence: .ephemeral,
                scheduleFuzzing: true
            ) { (i: Int, s: String) in
                await withTaskGroup(of: Int.self) { group in
                    group.addTask { i }
                    group.addTask { s.count }
                    for await _ in group {}
                }
            }

            for entry in result.corpus.entries {
                #expect(
                    entry.scheduleBytes?.count == ScheduleByteMutator.defaultLength,
                    "schedule bytes should be present and length-preserving"
                )
                // Compile-enforced peel: destructuring would fail to build if the
                // [UInt8] schedule element leaked into the user pack.
                let (_, _): (Int, String) = entry.input
            }
        }
    }

    /// Custom strategies are first-class under schedule fuzzing: the strategy
    /// is non-generic, so the same value crosses into the extended-pack run —
    /// no silent fallback to a built-in.
    @Test("Scheduled fuzz runs the user's custom strategy", .timeLimit(.minutes(1)))
    func scheduledFuzzUsesCustomStrategy() async throws {
        // This is the flagship pin of the no-fallback contract, so unlike the
        // sibling scheduled tests it must not pass vacuously: retry starved
        // runs (heavy parallel load can zero out 200 ms) until iterations
        // happen, then ALWAYS assert. The time limit backstops the retries.
        //
        // Admission is pinned to `.everyDiscovery`: corpus admission is the
        // SCHEDULER's job, decoupled from the coverage strategy's decision. An
        // always-true decision only *guarantees* entries under permissive
        // admission — the default `.featureOwnership` legitimately rejects a run
        // that owns no coverage feature, and the empty body here covers zero new
        // edges under parallel load (a non-nil but empty coverage snapshot),
        // which featureOwnership correctly drops. This test pins the strategy
        // seam (decide runs, its result reaches the corpus), not the admission
        // policy — that is covered by FeatureOwnershipTests.
        for attempt in 1...20 {
            let decideRan = ObservedFlag()
            let custom = CoverageStrategy(makeEngine: {
                CoverageEngine { _ in
                    decideRan.set()
                    return true
                }
            })

            let result = try await withDependencies {
                $0.continuousClock = ImmediateClock()
            } operation: {
                try await fuzz(
                    using: Mutator<Int>(seeds: [1, 2, 3], mutate: { v, _ in v &+ 1 }),
                    duration: .milliseconds(200),
                    persistence: .ephemeral,
                    coverageStrategy: custom,
                    scheduler: MutationScheduler.weightedPool(admission: .everyDiscovery),
                    scheduleFuzzing: true
                ) { (_: Int) in }
            }
            guard result.stats.totalInputs > 0 else { continue }

            #expect(decideRan.value,
                    "the CUSTOM strategy's decide must run under schedule fuzzing")
            #expect(!result.corpus.entries.isEmpty,
                    "an always-true custom decision must produce entries")
            if attempt > 1 {
                print("scheduledFuzzUsesCustomStrategy: needed \(attempt) attempts")
            }
            return
        }
        Issue.record("scheduled run starved to zero iterations in all 20 attempts")
    }
}

/// Minimal thread-safe flag for observing strategy callbacks across the
/// engine's threads.
private final class ObservedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock()
        defer { lock.unlock() }
        flag = true
    }
}
