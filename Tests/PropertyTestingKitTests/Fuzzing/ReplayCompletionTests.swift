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

import Dependencies
import Foundation
import Testing
@testable import PropertyTestingKit

@Suite("Replay Completion", .timeLimit(.minutes(1)))
struct ReplayCompletionTests {
    enum Route: CaseIterable, Sendable {
        case explicit, automatic, forced, scheduledForced

        var overrides: [String: String] {
            switch self {
            case .explicit, .automatic: [:]
            case .forced, .scheduledForced: ["FUZZ_CORPUS_MODE": "regressiononly"]
            }
        }

        func run(test: @escaping @Sendable (Int) async throws -> Void) async throws -> FuzzResult<Int> {
            switch self {
            case .explicit:
                return try await regress(duration: .seconds(1)) { (input: Int) in try await test(input) }
            case .automatic:
                return try await fuzz(duration: .seconds(1), persistence: .auto) { (input: Int) in try await test(input) }
            case .forced, .scheduledForced:
                return try await fuzz(
                    duration: .seconds(1), persistence: .replace, scheduleFuzzing: self == .scheduledForced
                ) { (input: Int) in try await test(input) }
            }
        }
    }

    private struct SavedInputFailed: Error {}
    private static let start = Date(timeIntervalSince1970: 0)

    private static func corpus(_ data: Data) -> CorpusPersistenceClient {
        CorpusPersistenceClient(
            save: { _, _ in Issue.record("Replay must not write the corpus") },
            load: { _ in data },
            exists: { _ in true },
            delete: { _ in Issue.record("Replay must not delete the corpus") }
        )
    }

    @Test(arguments: Route.allCases)
    func deadlineLeavesSavedInputUnchecked(route: Route) async throws {
        // The engine checks the clock before the first input and after 1,000 inputs.
        let savedInputs = Array(1...1_001)
        let data = if route == .scheduledForced {
            Data(("[" + savedInputs.map { "[[9,8,7],\($0)]" }.joined(separator: ",") + "]").utf8)
        } else {
            try JSONEncoder().encode(savedInputs.map { [$0] })
        }
        let seen = SyncBox<[Int]>([])
        let now = SyncBox(Self.start)

        let error = await #expect(throws: FuzzError.self) {
            try await withDependencies {
                $0.dateClient = DateClient(now: { now.value })
                $0.environment = EnvironmentClient(environment: { route.overrides })
                $0.coverageCounters.isAvailable = { route == .automatic }
                $0.corpusPersistence = Self.corpus(data)
            } operation: {
                try await route.run { input in
                    seen.update { $0.append(input) }
                    now.update { $0 = Self.start.addingTimeInterval(2) }
                    if input == savedInputs.last { throw SavedInputFailed() }
                }
            }
        }
        #expect(seen.value == Array(savedInputs.dropLast()))
        if let error {
            Self.expectIncomplete(error, expected: 1_001, completed: 1_000, reason: .timeLimit)
        }
    }

    @Test func explorationReturnsNormallyAtTheDeadline() async throws {
        let result = try await withDependencies {
            $0.dateClient = .constant(Self.start)
            $0.coverageCounters.isAvailable = { true }
        } operation: {
            try await fuzz(duration: .zero, persistence: .ephemeral, parallelism: 1) { (_: Int) in
                Issue.record("The deadline expired before the first input")
            }
        }
        #expect(!result.wasRegression)
        #expect(result.stats.totalInputs == 0)
        #expect(result.stats.stopReason == .timeLimit)
    }

    @Test(arguments: [false, true])
    func pluginStopSucceedsOnlyAfterTheLastInput(stopOnLast: Bool) async throws {
        let seen = SyncBox<[Int]>([])
        let stopAt = stopOnLast ? 2 : 1
        let stopReason = FuzzStats.StopReason.custom("requested_stop")
        do {
            let result = try await withDependencies {
                $0.dateClient = .constant(Self.start)
                $0.corpusPersistence = Self.corpus(Data("[[1],[2]]".utf8))
            } operation: {
                try await regress(plugins: {
                    [AnalysisPlugin<Int>(id: "stop_at_input", handleSync: { event in
                        guard case .iteration(let context) = event, context.input == stopAt else { return [] }
                        return [.stop(.init(reason: stopReason))]
                    })]
                }) { (input: Int) in
                    seen.update { $0.append(input) }
                }
            }
            #expect(stopOnLast, "A replay that stopped at the first input returned normally")
            #expect(result.stats.totalInputs == 2)
            #expect(result.stats.stopReason == .regressionTestCompleted)
        } catch let error as FuzzError {
            #expect(!stopOnLast)
            Self.expectIncomplete(error, expected: 2, completed: 1, reason: stopReason)
        }
        #expect(seen.value == Array(1...stopAt))
    }

    @Test func cancellationDuringTheTimeCheckStopsBeforeTheFirstInput() async throws {
        let reads = SyncBox(0)
        let replay = Task {
            try await withDependencies {
                $0.dateClient = DateClient(now: {
                    reads.update { $0 += 1 }
                    // The first read sets the start time. The next checks the deadline.
                    if reads.value == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    return Self.start
                })
                $0.corpusPersistence = Self.corpus(Data("[[1]]".utf8))
            } operation: {
                try await regress { (_: Int) in
                    Issue.record("Replay started an input after the time check saw cancellation")
                }
            }
        }
        let error = await #expect(throws: FuzzError.self) { try await replay.value }
        if let error {
            Self.expectIncomplete(error, expected: 1, completed: 0, reason: .custom("cancelled"))
        }
    }

    @Test(arguments: [false, true])
    func cancellationWhileRunningTheLastInput(cancelTask: Bool) async throws {
        let seen = SyncBox<[Int]>([])
        let replay = Task {
            try await withDependencies {
                $0.dateClient = .constant(Self.start)
                $0.corpusPersistence = Self.corpus(Data("[[1],[2]]".utf8))
            } operation: {
                try await regress { (input: Int) in
                    seen.update { $0.append(input) }
                    guard input == 2 else { return }
                    if cancelTask { withUnsafeCurrentTask { $0?.cancel() } }
                    throw CancellationError()
                }
            }
        }
        let error = await #expect(throws: FuzzError.self) { try await replay.value }
        #expect(seen.value == [1, 2])
        if let error {
            Self.expectIncomplete(error, expected: 2, completed: 1, reason: .custom("cancelled"))
        }
    }

    @Test(arguments: [false, true])
    func cancellationStopsReplayAtTheNextInputBoundary(onlyOneInput: Bool) async throws {
        let seen = SyncBox<[Int]>([])
        let data = Data((onlyOneInput ? "[[1]]" : "[[1],[2]]").utf8)
        let replay = Task {
            try await withDependencies {
                $0.dateClient = .constant(Self.start)
                $0.corpusPersistence = Self.corpus(data)
            } operation: {
                try await regress { (input: Int) in
                    seen.update { $0.append(input) }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            let result = try await replay.value
            #expect(onlyOneInput, "A replay with unchecked inputs returned normally")
            #expect(result.stats.totalInputs == 1)
        } catch let error as FuzzError {
            #expect(!onlyOneInput)
            Self.expectIncomplete(error, expected: 2, completed: 1, reason: .custom("cancelled"))
        }
        #expect(seen.value == [1])
    }

    @Test func scheduledReplayCapturesAnIssueAfterTheBodyReturns() async throws {
        let route = Route.scheduledForced
        let reported = SyncBox<FuzzError?>(nil)
        let child = SyncBox<Task<Void, Never>?>(nil)

        await withKnownIssue("The replay reports the child task's failed expectation", isIntermittent: true) {
            do {
                _ = try await withDependencies {
                    $0.dateClient = .constant(Self.start)
                    $0.environment = EnvironmentClient(environment: { route.overrides })
                    $0.corpusPersistence = Self.corpus(Data("[[[],1]]".utf8))
                } operation: {
                    try await route.run { input in
                        let task = Task {
                            for _ in 0..<4 { await Task.yield() }
                            #expect(input == 2)
                        }
                        child.update { $0 = task }
                    }
                }
            } catch {
                reported.update { $0 = error as? FuzzError }
            }
            await child.value?.value
        }

        let error = try #require(reported.value)
        guard case .testFailed(_, _, _, let stats) = error else {
            Issue.record("Expected a test failure, got \(error)")
            return
        }
        #expect(stats.totalInputs == 1)
        #expect(stats.failures == 1)
    }

    @Test func confirmedFailureTakesPrecedenceOverAnEarlyStop() async throws {
        let seen = SyncBox<[Int]>([])
        let reported = SyncBox<FuzzError?>(nil)
        await withKnownIssue("The replay reports the test failure") {
            do {
                _ = try await withDependencies {
                    $0.dateClient = .constant(Self.start)
                    $0.corpusPersistence = Self.corpus(Data("[[1],[2]]".utf8))
                } operation: {
                    try await regress(plugins: { [.stopOnFirstFailure()] }) { (input: Int) in
                        seen.update { $0.append(input) }
                        throw SavedInputFailed()
                    }
                }
            } catch {
                reported.update { $0 = error as? FuzzError }
            }
        }
        let error = try #require(reported.value)
        guard case .testFailed(_, let cause, _, let stats) = error else {
            Issue.record("Expected a test failure, got \(error)")
            return
        }
        #expect(cause is SavedInputFailed)
        #expect(stats.totalInputs == 1)
        #expect(seen.value == [1])
    }

    private static func expectIncomplete(
        _ error: FuzzError, expected: Int, completed: Int, reason: FuzzStats.StopReason
    ) {
        guard case .incompleteReplay(let expectedInputs, let stats) = error else {
            Issue.record("Expected incomplete replay, got \(error)")
            return
        }
        #expect(expectedInputs == expected)
        #expect(stats.totalInputs == completed)
        #expect(stats.seeds == completed)
        #expect(stats.mutations == 0)
        #expect(stats.generations == 0)
        #expect(stats.stopReason == reason)
    }
}
