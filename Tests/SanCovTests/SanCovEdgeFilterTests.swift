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

//  Tests for sancov_apply_edge_filter() which disables compiler-generated
//  edges (outlined destroyers, lazy witness table accessors, etc.).
//

import Testing
import SanCovHooks
import Darwin
import Foundation

@Suite("SanCov Edge Filter")
struct SanCovEdgeFilterTests {

    @Test("edge filtering preserves coverage and excludes resolved compiler edges")
    func filteredEdgesNotRecorded() throws {
        try #require(sancov_counters_available())
        try #require(sancov_pcs_available())
        sancov_apply_edge_filter()

        let context = try #require(sancov_begin_measurement())
        defer { sancov_end_measurement(context) }
        exerciseCode()

        var count = 0
        let indices = try #require(sancov_get_covered_indices(context, &count))
        #expect(count > 0)
        for i in 0..<count {
            let pc = sancov_get_pc(Int(indices[i]))
            var symbol = Dl_info()
            if let address = UnsafeRawPointer(bitPattern: pc), dladdr(address, &symbol) != 0,
               let name = symbol.dli_sname {
                #expect(!sancov_is_compiler_generated(name))
            }
        }
    }

    @Test("filter is idempotent")
    func filterIsIdempotent() {
        guard sancov_counters_available(), sancov_pcs_available() else {
            return
        }

        sancov_apply_edge_filter()
        let firstCount = sancov_get_filtered_count()

        sancov_apply_edge_filter()
        let secondCount = sancov_get_filtered_count()

        #expect(firstCount == secondCount,
                "Applying filter twice should produce same count: \(firstCount) vs \(secondCount)")
    }
}

// MARK: - Helpers

/// Exercise various code paths to generate coverage.
@inline(never)
private func exerciseCode() {
    // Array operations trigger outlined destroyers and lazy witness table accessors
    var array = [1, 2, 3, 4, 5]
    array.append(6)
    _ = array.map { $0 * 2 }
    _ = array.filter { $0 > 3 }
    _ = array.reduce(0, +)

    // String operations
    let strings = ["hello", "world", "test"]
    _ = strings.joined(separator: ", ")

    // Dictionary operations
    var dict: [String: Int] = [:]
    dict["a"] = 1
    dict["b"] = 2
    _ = dict.count
}
