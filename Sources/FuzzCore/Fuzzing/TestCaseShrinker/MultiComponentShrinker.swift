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
import Dependencies
import Testing

/// Shrinker for multi-component inputs (tuples).
///
/// Uses parameter packs to shrink any number of components.
/// Components that conform to Shrinkable are shrunk; others are left unchanged.
public struct MultiComponentShrinker: Sendable {
    @Dependency(\.dateClient) var dateClient

    private let config: ShrinkConfig

    public init(config: ShrinkConfig = ShrinkConfig()) {
        self.config = config
    }

    /// Shrink a multi-component input using parameter packs.
    ///
    /// Each component is shrunk in the context of the full tuple. When testing
    /// a candidate for one component, the other components retain their current
    /// (possibly already shrunk) values. This ensures the failure condition is
    /// preserved throughout the shrinking process.
    // TODO: make this use parameter packs like we did in FuzzEngine
    public func shrink<each T: Sendable>(
        input: (repeat each T),
        test: @escaping ((repeat each T)) async -> ShrinkResult
    ) async -> (minimized: (repeat each T), stats: ShrinkStats) {
        var budget = ShrinkBudget(config: config, dateClient: dateClient)

        // Store values in a mutable array for position-based access
        var values: [Any] = []
        for element in repeat each input {
            values.append(element)
        }

        var originalSize = 0
        var minimizedSize = 0

        // Create a type-erased test function that builds tuples from the values array
        let typeErasedTest: ([Any]) async -> ShrinkResult = { testValues in
            let testTuple: (repeat each T) = buildTupleFromArray(testValues, as: (repeat each T).self)
            return await test((repeat each testTuple))
        }

        // Use one budget as each component updates the tuple.
        var position = 0
        for element in repeat each input {
            if let shrinkable = element as? AnyShrinkable {
                let sizes = await shrinkable.shrinkInContext(
                    position: position,
                    values: &values,
                    typeErasedTest: typeErasedTest,
                    budget: &budget
                )
                originalSize += sizes.original
                minimizedSize += sizes.minimized
            }
            position += 1
        }

        // Reconstruct the minimized tuple from the values array
        let minimized: (repeat each T) = buildTupleFromArray(values, as: (repeat each T).self)

        return (minimized, budget.stats(originalSize: originalSize, minimizedSize: minimizedSize))
    }

    /// Shrink a multi-component input using a void-returning test.
    ///
    /// This overload accepts tests that throw or record issues via `#expect`.
    /// A replay must produce one of these results to preserve the failure.
    /// - The test throws an error other than `CancellationError`.
    /// - The test records an issue with Swift Testing's `#expect` or `Issue.record`.
    ///
    /// - Parameters:
    ///   - input: The failing input tuple to minimize.
    ///   - test: A void-returning test function that throws or records issues on failure.
    /// - Returns: A tuple of (minimized input, statistics).
    public func shrink<each T: Sendable>(
        input: (repeat each T),
        test: @escaping ((repeat each T)) async throws -> Void
    ) async -> (minimized: (repeat each T), stats: ShrinkStats) {
        await shrink(input: (repeat each input)) { candidate in
            await tupleTestToShrinkResult(candidate: (repeat each candidate), test: test)
        }
    }

    private func buildTupleFromArray<each U: Sendable>(
        _ values: [Any],
        as type: (repeat each U).Type
    ) -> (repeat each U) {
        var iterator = values.makeIterator()
        return (repeat nextTupleElement((each U).self, from: &iterator))
    }
}

private func tupleTestToShrinkResult<each T: Sendable>(
    candidate: (repeat each T),
    test: ((repeat each T)) async throws -> Void
) async -> ShrinkResult {
    await shrinkResult { try await test((repeat each candidate)) }
}
