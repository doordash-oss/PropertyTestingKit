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

//  Regression test for ABA cross-measurement coverage pollution (#53/#56).
//
// A task can keep an inheritance handle after a measurement ends. The old
// implementation used a context address, which the allocator can reuse. An
// opaque handle stays distinct from the handle of every later measurement.

import Testing
import SanCovHooks
import EdgeHooks
@testable import PropertyTestingKit

/// Branchy, never-inlined work whose call sites emit sanitizer-coverage edges.
@inline(never)
private func abaHandleEdges(_ seed: Int) -> Int {
    var acc = seed
    for i in 0..<256 {
        if (acc &+ i) % 3 == 0 { acc = acc &* 31 &+ 7 }
        else if (acc &+ i) % 3 == 1 { acc = acc &- 13 }
        else { acc = acc ^ (i &<< 2) }
    }
    return acc
}

@inline(never)
private func blackholeAbaHandle<T>(_ value: T) { withUnsafePointer(to: value) { _ in } }

@Suite("ABA inheritance handle", .serialized, .timeLimit(.minutes(1)))
struct ABAInheritanceHandleTests {

    @Test("A retired inheritance handle does not pollute a new context")
    func retiredHandleDoesNotPollute() async {
        let previous = SanCovCounters.beginMeasurement()
        let staleHandle = previous.inheritanceHandle
        SanCovCounters.endMeasurement(previous)

        let ctxB = SanCovCounters.beginMeasurement()
        defer { SanCovCounters.endMeasurement(ctxB) }
        #expect(ctxB.inheritanceHandle != staleHandle)

        // Stop THIS task from self-routing into B via the per-task registry, so
        // the only path that could reach B is the inheritance handle. B stays registered under its new handle.
        sancov_remove_task_measurement_for_testing()

        let countBefore = sancov_get_covered_count_with_context(ctxB.rawContext)

        // Fire instrumented edges from a child task inheriting the stale handle,
        // as a task can after its original measurement ends.
        await CoverageInheritance.$context.withValue(staleHandle) {
            CoverageInheritance.captureKeyIfNeeded(contextBits: staleHandle)
            let child = Task {
                var acc = 0
                for i in 0..<64 { acc &+= abaHandleEdges(i) }
                blackholeAbaHandle(acc)
            }
            await child.value
        }

        let countAfter = sancov_get_covered_count_with_context(ctxB.rawContext)

        #expect(countAfter == countBefore)
    }

    @Test("A live inheritance handle still routes inherited edges")
    func liveHandleStillRoutes() async {
        let ctxB = SanCovCounters.beginMeasurement()
        defer { SanCovCounters.endMeasurement(ctxB) }

        let handle = ctxB.inheritanceHandle
        // Isolate the inheritance route (see the stale-handle test).
        sancov_remove_task_measurement_for_testing()
        let countBefore = sancov_get_covered_count_with_context(ctxB.rawContext)

        await CoverageInheritance.$context.withValue(handle) {
            CoverageInheritance.captureKeyIfNeeded(contextBits: handle)
            let child = Task {
                var acc = 0
                for i in 0..<64 { acc &+= abaHandleEdges(i) }
                blackholeAbaHandle(acc)
            }
            await child.value
        }

        let countAfter = sancov_get_covered_count_with_context(ctxB.rawContext)
        #expect(countAfter > countBefore,
                "a live inheritance handle must still route inherited edges; before=\(countBefore) after=\(countAfter)")
    }

    @Test("An input handle rollover reserves a fresh identity")
    func inputHandleRolloverDoesNotReuseIdentity() {
        let context = SanCovCounters.beginMeasurement()
        defer { SanCovCounters.endMeasurement(context) }
        let expired = context.inheritanceHandle

        // Reach the rollover without running four billion inputs.
        context.rawContext.pointee.last_inheritance_handle |= UInt64(UInt32.max)
        let fresh = SanCovCounters.beginInput(context)
        #expect(fresh >> 32 != expired >> 32)
        #expect(context.inheritanceHandle == fresh)
        SanCovCounters.endInput(context)
        #expect(context.inheritanceHandle == 0)
    }
}
