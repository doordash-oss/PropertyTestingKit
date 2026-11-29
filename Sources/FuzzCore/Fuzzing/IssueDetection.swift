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

import Synchronization
import Testing

/// Error thrown when a test records an issue with no underlying error.
struct IssueRecordedError: Error {}

/// Captures the first issue that reaches this scope, including issues from child tasks.
/// An inner known-issue scope can handle its own issues before they reach this scope.
private func firstIssue(in body: () async throws -> Void) async throws -> (any Error)? {
    let captured = Mutex<(any Error)?>(nil)
    var thrownError: (any Error)?

    await withKnownIssue(isIntermittent: true) {
        do {
            try await body()
        } catch {
            thrownError = error
        }
    } matching: { issue in
        captured.withLock { first in
            if first == nil {
                first = issue.error ?? IssueRecordedError()
            }
        }
        return true
    }

    if let thrownError {
        throw thrownError
    }
    return captured.withLock { $0 }
}

func hasIssues(in body: () async throws -> Void) async throws -> Bool {
    try await firstIssue(in: body) != nil
}

func captureIssue(in body: () async throws -> Void) async throws {
    if let issue = try await firstIssue(in: body) {
        throw issue
    }
}
