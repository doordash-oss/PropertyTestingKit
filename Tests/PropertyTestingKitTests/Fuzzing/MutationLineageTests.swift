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

//  Mutation lineage: a plugin tags `selectForMutation` with an opaque
//  `originID`; the engine carries it through the pending queue and reports it
//  back as `parentID` on every iteration that executed one of those mutants.
//  This is what lets a scheduler attribute discoveries (and execution counts)
//  to the seed that spawned them.
//

import Testing
@testable import PropertyTestingKit

@Suite("Mutation lineage")
struct MutationLineageTests {

    @Test("Full seed queue preserves queued inputs and mutation parents across growth")
    func preservesQueuedInputsAndParentsAfterFullSeeds() async throws {
        struct Execution {
            let input: Int
            let parent: Int?
        }

        let seeds = Array(1...16)
        let executions = SyncBox<[Execution]>([])
        let mutator = Mutator<Int>(seeds: [], mutate: { value, _ in value + 1 }, generate: { _ in 401 })
        let probe = FuzzPlugin<Int>(id: "queue-and-lineage", handleSync: { event in
            guard case let .iteration(context) = event else { return [] }
            executions.update { $0.append(Execution(input: context.input, parent: context.parentID)) }
            switch context.input {
            case 1: return [.queueInputs(.init(inputs: [100]))]
            case 2: return [.selectForMutation(.init(input: 200, originID: 11))]
            case 3: return [.selectForMutation(.init(input: 300, originID: 22))]
            case 401: return [.stop(.init(reason: .custom("first scheduled input")))]
            default: return []
            }
        })

        let result = try await fuzz(
            using: mutator, seeds: seeds, duration: .seconds(15), persistence: .ephemeral,
            scheduler: MutationScheduler.weightedPool(generationRatio: 1),
            parallelism: 1, plugins: { [probe] }
        ) { (_: Int) in }

        var expected = seeds.map { Execution(input: $0, parent: nil) }
        expected.append(Execution(input: 100, parent: nil))
        expected += Array(repeating: Execution(input: 201, parent: 11), count: 16)
        expected += Array(repeating: Execution(input: 301, parent: 22), count: 16)
        expected.append(Execution(input: 401, parent: nil))
        let actual = executions.value
        #expect(actual.map(\.input) == expected.map(\.input))
        #expect(actual.map(\.parent) == expected.map(\.parent))
        #expect(result.stats.seeds == seeds.count)
        #expect(result.stats.generations == 1)
    }

    @Test("originID rides the queue and returns as parentID on mutant iterations")
    func originIDReturnsAsParentID() async throws {
        let queueParents = SyncBox<Set<Int>>([])
        let tagged = SyncBox<Bool>(false)

        let probe = FuzzPlugin<Int>(id: "lineage_probe", handleSync: { event in
            switch event {
            case let .iteration(ctx):
                // Only queued bus mutants carry a non-nil parentID (the emitting
                // plugin's originID); generated and scheduler-produced inputs
                // have none.
                if let p = ctx.parentID {
                    queueParents.update { _ = $0.insert(p) }
                    return [.stop(.init(reason: .custom("lineage_observed")))]
                }
                // Tag the first discovery with a recognizable origin.
                if ctx.executionContext[CoverageProbeKey.self]?.coverage != nil, !tagged.value {
                    tagged.update { $0 = true }
                    return [.selectForMutation(.init(input: ctx.input, originID: 7))]
                }
                return []
            }
        })

        _ = try await fuzz(
            duration: .seconds(10),
            persistence: .ephemeral,
            parallelism: 1,
            plugins: { [probe] }
        ) { (input: Int) in
            blackHole(input)
        }

        #expect(queueParents.value == [7],
                "mutants of the tagged seed must report its originID as parentID")
    }
}
