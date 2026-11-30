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

import Foundation
import Testing
@testable import PropertyTestingKit

/// When several parallel engines run and one finds a counterexample (and halts
/// via a stop-on-failure plugin), the whole `fuzz` call should return as soon as
/// that first engine reports the failure — cancelling the siblings — rather than
/// waiting out the slowest engine's full time budget.
@Suite("Parallel early-cancel", .serialized)
struct ParallelEarlyCancelTest {
    struct Boom: Error {}

    @Test("first engine to find a counterexample cancels the rest")
    func cancelsSiblingsOnFirstFailure() async throws {
        // A value mutation of the small benign seeds will not stumble onto.
        let sentinel = 0x1F2E_3D4C_5B6A_79

        let stopOnFailure = FuzzPlugin<Int>(
            id: "stop_on_failure",
            handleSync: { _ in [] },
            handleAsync: { event in
                if case .failureFound = event {
                    // Campaign-scoped: cancel the siblings, not just this engine.
                    return [.stop(FuzzPluginAction<Int>.StopAction(reason: .custom("found"), scope: .campaign))]
                }
                return []
            }
        )

        // Round-robin seed split (one share per engine): engine 0 gets `sentinel`
        // and fails on its first input; engines 1–3 mutate benign seeds and would
        // otherwise run the entire budget without ever failing.
        let budget = Duration.seconds(8)
        let start = ContinuousClock.now

        // `fuzz` reports the counterexample both by throwing and by recording a
        // Swift Testing issue; `withKnownIssue` absorbs both and also asserts that
        // a failure did occur.
        await withKnownIssue("seeded counterexample is reported") {
            _ = try await fuzz(
                seeds: [sentinel, 1, 2, 3],
                duration: budget,
                persistence: .ephemeral,
                parallelism: 4,
                plugins: { [stopOnFailure] }
            ) { (x: Int) in
                if x == sentinel { throw Boom() }
            }
        }

        let elapsed = ContinuousClock.now - start

        #expect(
            elapsed < .seconds(3),
            "fuzz took \(elapsed) of an \(budget) budget — siblings were not cancelled on first failure"
        )
    }

    @Test("a campaign-scoped stop (no failure) cancels the siblings too")
    func campaignScopedStopCancelsSiblings() async throws {
        let sentinel = 0x1F2E_3D4C_5B6A_79

        // Stops the WHOLE campaign — not just its own engine — the first time it
        // sees the sentinel input, without any failure being thrown.
        let stopCampaign = FuzzPlugin<Int>(
            id: "stop_campaign_on_sentinel",
            handleSync: { event in
                switch event {
                case let .iteration(context):
                    return context.input == sentinel
                        ? [.stop(.init(reason: .custom("sentinel_seen"), scope: .campaign))]
                        : []
                }
            }
        )

        // Engine 0 gets the sentinel and stops the campaign on its first input;
        // engines 1–3 would otherwise mutate benign seeds for the full budget.
        let budget = Duration.seconds(8)
        let start = ContinuousClock.now

        let result = try await fuzz(
            seeds: [sentinel, 1, 2, 3],
            duration: budget,
            persistence: .ephemeral,
            parallelism: 4,
            plugins: { [stopCampaign] }
        ) { (_: Int) in
            // never fails
        }

        let elapsed = ContinuousClock.now - start
        #expect(
            elapsed < .seconds(3),
            "fuzz took \(elapsed) of an \(budget) budget — a campaign-scoped stop did not cancel the siblings"
        )
        #expect(result.failures.isEmpty)
    }

    @Test("a campaign stop preserves a sibling's recorded failure", .timeLimit(.minutes(1)))
    func campaignStopPreservesSiblingFailure() async {
        let stopSeed = 101
        let failureSeed = 202
        let failureRecorded = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let mutator = Mutator<Int>(
            seeds: [],
            mutate: { value, _ in value },
            generate: { _ in 0 }
        )
        let test: @Sendable (Int) async throws -> Void = { input in
            if input == failureSeed { throw Boom() }
            if input == stopSeed {
                var signal = failureRecorded.stream.makeAsyncIterator()
                _ = await signal.next()
            }
        }

        // Each engine gets one seed. The stop engine waits for the sibling to
        // record its failure. The sibling holds its result until cancellation.
        let result: FuzzResult<Int> = await runFuzz(
            mutators: mutator,
            userSeeds: [stopSeed, failureSeed],
            corpusDir: FileManager.default.temporaryDirectory,
            persistence: .ephemeral,
            parallelism: 2,
            duration: .seconds(30),
            verbose: false,
            coverageStrategy: .alwaysInteresting,
            scheduler: MutationScheduler.weightedPool(),
            projectPath: nil,
            sourceFileID: #fileID,
            sourceFilePath: #filePath,
            line: #line,
            scheduleBytesExtractor: noSchedule,
            makeHandlers: {
                [FuzzPlugin<Int>(id: "stop_with_sibling_failure", handleSync: { event in
                    guard case let .iteration(context) = event, context.input == stopSeed else { return [] }
                    return [.stop(.init(reason: .custom("stop seed"), scope: .campaign))]
                }, handleAsync: { event in
                    guard case let .failureFound(context) = event, context.input == failureSeed else { return [] }
                    failureRecorded.continuation.yield(())
                    failureRecorded.continuation.finish()
                    try? await Task.sleep(for: .seconds(5))
                    if Task.isCancelled { return [] }
                    Issue.record("The sibling did not receive campaign cancellation.")
                    return [.stop(.init(reason: .custom("failure seed"), scope: .engine))]
                })]
            },
            test: test
        )

        #expect(result.failures.map { $0.input } == [failureSeed])
        #expect(result.stats.failures == 1)
        #expect(result.stats.seeds == 2)
        #expect(result.campaignStopRequested)
        #expect(result.stats.stopReason.rawValue == "stop seed")
    }

    private func noSchedule(_ input: Int) -> [UInt8]? { nil }
}
