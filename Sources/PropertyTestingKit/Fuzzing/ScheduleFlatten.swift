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

import FuzzCore
import Dependencies
import Foundation

// MARK: - Schedule-byte mutator

/// Builds a `Mutator` over schedule bytes, used as the element-0 mutator of the
/// extended input pack when schedule fuzzing. Generation and mutation delegate
/// to `ScheduleByteMutator`, so schedule bytes are generated/mutated by the same
/// engine machinery as user inputs.
private func makeScheduleByteMutator(seeds: [[UInt8]]) -> Mutator<[UInt8]> {
    Mutator<[UInt8]>(
        seeds: seeds,
        mutate: { bytes, rng in ScheduleByteMutator.mutate(bytes, using: &rng) },
        generate: { rng in ScheduleByteMutator.generate(using: &rng) }
    )
}

// MARK: - Flattened-pack schedule fuzzing
//
// When schedule fuzzing is enabled, the engine runs over an *extended* input
// pack `([UInt8], repeat each Input)` whose leading element is the schedule
// bytes. This keeps the schedule bytes a first-class input element: generated,
// mutated, stored, and persisted by the same machinery as user inputs. The
// helpers here bridge between the user's pack `(repeat each Input)` and the
// engine's extended pack at the public boundary.

/// Split a schedule input without projecting a member from a mixed tuple.
/// Swift 6.3 can iterate over the full pack, but cannot extract its pack tail.
private func splitScheduleInput<each Extended, each Input>(
    _ extended: (repeat each Extended),
    inputTypes: repeat (each Input).Type
) -> (bytes: [UInt8], input: (repeat each Input)) {
    var values: [Any] = []
    for value in repeat each extended {
        values.append(value)
    }
    var iterator = values.makeIterator()
    let bytes = nextTupleElement([UInt8].self, from: &iterator)
    let input = (repeat nextTupleElement(each inputTypes, from: &iterator))
    return (bytes, input)
}

func peelScheduleResult<each Extended: Codable & Sendable, each Input: Codable & Sendable>(
    _ result: FuzzResult<repeat each Extended>,
    inputTypes: repeat (each Input).Type
) -> FuzzResult<repeat each Input> {
    let failures = result.failures.map { failure in
        let extended = failure.input
        let split = splitScheduleInput((repeat each extended), inputTypes: repeat each inputTypes)
        return (input: split.input, error: failure.error,
                timeElapsed: failure.timeElapsed, scheduleBytes: Optional(split.bytes))
    }

    let entries = result.corpus.entries.map { entry in
        let extended = entry.input
        let split = splitScheduleInput((repeat each extended), inputTypes: repeat each inputTypes)
        let input = split.input
        return CorpusEntry<repeat each Input>(
            input: repeat each input,
            scheduleBytes: split.bytes,
            sparseCoverage: entry.sparseCoverage,
            entryType: entry.entryType,
            failure: entry.failure
        )
    }

    return FuzzResult(
        corpus: CorpusSnapshot(entries: entries),
        failures: failures,
        stats: result.stats,
        wasRegression: result.wasRegression,
        campaignStopRequested: result.campaignStopRequested
    )
}

private struct ScheduleCallbacks<each Extended: Sendable> {
    let test: @Sendable ((repeat each Extended)) async throws -> Void
    let extractBytes: @Sendable ((repeat each Extended)) -> [UInt8]?
    let makePlugins: @Sendable () -> [FuzzPlugin<repeat each Extended>]
}

private func makeScheduleCallbacks<each Extended: Sendable, each Input: Sendable>(
    extendedTypes: repeat (each Extended).Type,
    test: @escaping @Sendable ((repeat each Input)) async throws -> Void
) -> ScheduleCallbacks<repeat each Extended> {
    ScheduleCallbacks(
        test: { extended in
            let split = splitScheduleInput((repeat each extended), inputTypes: repeat (each Input).self)
            let input = split.input
            try await test((repeat each input))
        },
        extractBytes: { extended in
            for value in repeat each extended {
                return value as? [UInt8]
            }
            return nil
        },
        makePlugins: { [] }
    )
}

/// Run schedule-fuzzing over the flattened pack `([UInt8], repeat each Input)`.
///
/// Pass the extended pack to the corpus coordinator. Exploration can generate
/// and mutate schedules as part of the input. Forced replay uses the saved
/// schedule for each input. Both paths pass the schedule byte extractor to the
/// engine so it can call `ScheduleController.run`. The test receives only its
/// own inputs. The result exposes schedules through `CorpusEntry.scheduleBytes`.
///
/// Schedule fuzzing forces a single engine (`parallelism: 1`): the schedule
/// controller installs a process-global task-enqueue hook that cannot be shared.
///
/// - Note: custom bus plugins are not applied to scheduled runs; the
///   scheduler passes through (it drives mutation over the extended pack).
func makeScheduledRun<each Input: Codable & Sendable>(
    mutators: (repeat Mutator<each Input>),
    seeds: [(repeat each Input)],
    corpusDir: URL,
    mode: ResolvedFuzzMode,
    duration: Duration,
    verbose: Bool,
    coverageStrategy: CoverageStrategy,
    scheduler: any SchedulerFactory,
    projectPath: String?,
    sourceFileID: String,
    sourceFilePath: String,
    line: Int,
    test: @escaping @Sendable ((repeat each Input)) async throws -> Void
) -> () async -> FuzzResult<repeat each Input> {
    var scheduleSeeds: [[UInt8]] = []
    var extendedSeeds: [([UInt8], repeat each Input)] = []
    if case .fuzz = mode {
        @Dependency(\.fastRNG) var fastRNG
        var seedRng = fastRNG
        scheduleSeeds = [ScheduleByteMutator.generate(using: &seedRng)]
        // Extend each user seed with a fresh schedule as element 0.
        extendedSeeds.reserveCapacity(seeds.count)
        for seed in seeds {
            let bytes = ScheduleByteMutator.generate(using: &seedRng)
            extendedSeeds.append((bytes, repeat each seed))
        }
    }
    let scheduleByteMutator = makeScheduleByteMutator(seeds: scheduleSeeds)

    let callbacks = makeScheduleCallbacks(
        extendedTypes: [UInt8].self, repeat (each Input).self,
        test: test
    )

    // Prepare the extended pack before entering an async call. Swift 6.3
    // can free mixed-pack temporaries in the wrong order after suspension.
    return makeScheduleCampaign(
        mutators: (scheduleByteMutator, repeat each mutators),
        seeds: extendedSeeds,
        callbacks: callbacks,
        inputTypes: repeat (each Input).self,
        corpusDir: corpusDir,
        mode: mode,
        duration: duration,
        verbose: verbose,
        coverageStrategy: coverageStrategy,
        scheduler: scheduler,
        projectPath: projectPath,
        sourceFileID: sourceFileID,
        sourceFilePath: sourceFilePath,
        line: line
    )
}

private func makeScheduleCampaign<each Extended: Codable & Sendable, each Input: Codable & Sendable>(
    mutators: (repeat Mutator<each Extended>),
    seeds: [(repeat each Extended)],
    callbacks: ScheduleCallbacks<repeat each Extended>,
    inputTypes: repeat (each Input).Type,
    corpusDir: URL,
    mode: ResolvedFuzzMode,
    duration: Duration,
    verbose: Bool,
    coverageStrategy: CoverageStrategy,
    scheduler: any SchedulerFactory,
    projectPath: String?,
    sourceFileID: String,
    sourceFilePath: String,
    line: Int
) -> () async -> FuzzResult<repeat each Input> {
    {
        let result: FuzzResult<repeat each Extended>
        switch mode {
        case .fuzz(let persistence):
            result = await runFuzz(
                mutators: (repeat each mutators),
                userSeeds: seeds,
                corpusDir: corpusDir,
                persistence: persistence,
                parallelism: 1,
                duration: duration,
                verbose: verbose,
                coverageStrategy: coverageStrategy,
                scheduler: scheduler,
                projectPath: projectPath,
                sourceFileID: sourceFileID,
                sourceFilePath: sourceFilePath,
                line: line,
                scheduleBytesExtractor: callbacks.extractBytes,
                makeHandlers: callbacks.makePlugins,
                test: callbacks.test
            )
        case .forcedReplay:
            result = await runReplay(
                mutators: (repeat each mutators),
                corpusDir: corpusDir,
                duration: duration,
                verbose: verbose,
                projectPath: projectPath,
                sourceFileID: sourceFileID,
                sourceFilePath: sourceFilePath,
                line: line,
                scheduleBytesExtractor: callbacks.extractBytes,
                plugins: { [] },
                test: callbacks.test
            )
        }
        return peelScheduleResult(result, inputTypes: repeat each inputTypes)
    }
}
