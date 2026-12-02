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

//  Test case shrinking / delta debugging for failure minimization.
//
//  Based on:
//  - Zeller & Hildebrandt (2002) "Delta Debugging: Simplifying and Isolating Failure-Inducing Input"
//  - MacIver & Donaldson (2020) "Test-Case Reduction via Test-Case Generation"
//
//  The key insight is that large failing inputs obscure the root cause. By systematically
//  reducing inputs while preserving the failure, we can find minimal examples that
//  make debugging much easier.
//

import Foundation
import Dependencies
import Testing

/// A delta-debugging-based test case shrinker.
///
/// Systematically reduces failing inputs by:
/// 1. Trying to remove chunks of the input
/// 2. Trying to simplify remaining elements
/// 3. Iterating until a local minimum is found
///
/// ## Usage
///
/// ```swift
/// let shrinker = TestCaseShrinker<[Int]>(config: ShrinkConfig())
/// let minimized = shrinker.shrink(
///     input: failingArray,
///     test: { candidate in
///         do {
///             try propertyTest(candidate)
///             return .pass
///         } catch {
///             return .fail  // Same error = preserve
///         }
///     }
/// )
/// ```
struct TestCaseShrinker<T: Shrinkable & Sendable>: Sendable {
    @Dependency(\.dateClient) var dateClient
    private let config: ShrinkConfig

    init(config: ShrinkConfig = ShrinkConfig()) {
        self.config = config
    }

    /// Shrink a failing input to a minimal form.
    ///
    /// - Parameters:
    ///   - input: The failing input to minimize.
    ///   - test: A function that returns `.fail` if the candidate preserves the failure.
    /// - Returns: A tuple of (minimized input, statistics).
    func shrink(
        input: T,
        test: @escaping (T) async -> ShrinkResult
    ) async -> (minimized: T, stats: ShrinkStats) {
        var budget = ShrinkBudget(config: config, dateClient: dateClient)
        let minimized = await Self.shrink(input: input, budget: &budget, test: test)
        let stats = budget.stats(
            originalSize: input.shrinkableElementCount,
            minimizedSize: minimized.shrinkableElementCount
        )
        return (minimized, stats)
    }

    static func shrink(
        input: T,
        budget: inout ShrinkBudget,
        test: (T) async -> ShrinkResult
    ) async -> T {
        let config = budget.config
        var current = input

        // Phase 1: Delta debugging - try removing chunks
        var granularity = config.initialGranularity
        var improved = true

        while improved && granularity >= config.minGranularity && budget.canContinue {
            improved = false
            let elementCount = current.shrinkableElementCount

            guard elementCount > 0 else { break }

            // Calculate chunk size
            let chunkSize = max(1, elementCount / granularity)
            var offset = 0
            while offset < current.shrinkableElementCount && budget.canContinue {
                let removeStart = offset
                let removeEnd = min(offset + chunkSize, current.shrinkableElementCount)
                let range = removeStart..<removeEnd

                if let candidate = current.candidateRemovingRange(range) {
                    guard budget.beginAttempt() else { break }
                    let result = await test(candidate)
                    guard !Task.isCancelled else { break }
                    if result == .fail {
                        current = candidate
                        improved = true
                        if config.verbose {
                            print("[Shrink] Removed range \(range), new size: \(current.shrinkableElementCount)")
                        }
                        // Try another removal at the same offset.
                        continue
                    }
                }
                offset += chunkSize
            }
            // Increase granularity if no improvement at current level
            if !improved && granularity < current.shrinkableElementCount {
                granularity *= 2
                improved = true // Try again with finer granularity
            }
        }

        // Phase 2: Try simplifying individual elements
        if budget.canContinue {
            for candidate in current.simplifiedCandidates() {
                guard budget.beginAttempt() else { break }
                let result = await test(candidate)
                guard !Task.isCancelled else { break }
                if result == .fail {
                    current = candidate
                    if config.verbose {
                        print("[Shrink] Simplified to size: \(current.shrinkableElementCount)")
                    }
                }
            }
        }
        return current
    }

    /// Shrink a failing input using a void-returning test.
    ///
    /// This overload accepts tests that throw or record issues via `#expect`.
    /// A candidate is considered to preserve the failure if:
    /// - The test throws an error other than `CancellationError`.
    /// - The test records an issue with Swift Testing's `#expect` or `Issue.record`.
    ///
    /// - Parameters:
    ///   - input: The failing input to minimize.
    ///   - test: A void-returning test function that throws or records issues on failure.
    /// - Returns: A tuple of (minimized input, statistics).
    func shrink(
        input: T,
        test: @escaping (T) async throws -> Void
    ) async -> (minimized: T, stats: ShrinkStats) {
        await shrink(input: input) { candidate in
            await shrinkResult { try await test(candidate) }
        }
    }
}

/// Tracks attempts and time across both phases and every tuple component.
struct ShrinkBudget {
    let config: ShrinkConfig
    private let dateClient: DateClient
    private let startTime: Date
    private var candidatesTested = 0
    private var timedOut = false
    private var maxExecutionsReached = false

    init(config: ShrinkConfig, dateClient: DateClient) {
        self.config = config
        self.dateClient = dateClient
        startTime = dateClient.now()
    }

    var canContinue: Bool {
        !timedOut && !maxExecutionsReached && !Task.isCancelled
    }

    mutating func beginAttempt() -> Bool {
        guard canContinue else { return false }
        if dateClient.now().timeIntervalSince(startTime) >= config.timeout {
            timedOut = true
            return false
        }
        if candidatesTested >= config.maxExecutions {
            maxExecutionsReached = true
            return false
        }
        guard !Task.isCancelled else { return false }
        candidatesTested += 1
        return true
    }

    func stats(originalSize: Int, minimizedSize: Int) -> ShrinkStats {
        ShrinkStats(
            candidatesTested: candidatesTested,
            originalSize: originalSize,
            minimizedSize: minimizedSize,
            duration: dateClient.now().timeIntervalSince(startTime),
            timedOut: timedOut,
            maxExecutionsReached: maxExecutionsReached
        )
    }
}

/// Convert errors and Swift Testing issues into a replay result.
func shrinkResult(test: () async throws -> Void) async -> ShrinkResult {
    do {
        return try await hasIssues(in: test) ? .fail : .pass
    } catch is CancellationError {
        return .unresolved
    } catch {
        return .fail
    }
}
