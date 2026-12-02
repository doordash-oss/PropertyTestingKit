import Testing
import Foundation
import os
import CScheduleHooks
@testable import ScheduleControl

/// Minimal test to determine if the drain loop allows concurrent job execution.
@Suite("Drain Loop Concurrency", .serialized, .timeLimit(.minutes(1)))
struct DrainConcurrencyTest {

    private func waitForSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + .seconds(3)) == .success
    }

    @Test("Cancelling the caller stops the drain")
    func cancellingCallerStopsDrain() async throws {
        let started = DispatchSemaphore(value: 0)
        let bodyCancelled = DispatchSemaphore(value: 0)
        let (work, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }

        let drain = Task {
            // Bound the test run if the drain ignores cancellation.
            try await ScheduleController.run(scheduleBytes: [], maxDrainSteps: 20) {
                started.signal()
                for await _ in work {}
                if Task.isCancelled { bodyCancelled.signal() }
            }
        }
        try #require(waitForSignal(started))
        drain.cancel()

        await #expect(throws: CancellationError.self) {
            try await drain.value
        }
        #expect(waitForSignal(bodyCancelled))
    }

    @Test("An already cancelled caller does not start a scheduled test")
    func alreadyCancelledDoesNotStartTest() async {
        let started = OSAllocatedUnfairLock(initialState: false)
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await ScheduleController.run(scheduleBytes: []) {
                started.withLock { $0 = true }
            }
        }

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(!started.withLock { $0 })
    }

    @Test("A suspended job cannot bypass the idle limit")
    func suspendedJobTimesOut() async throws {
        let limit = 8
        let parked = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let resumed = DispatchSemaphore(value: 0)

        @Sendable func resumeJob() {
            let continuation = parked.withLock {
                let continuation = $0
                $0 = nil
                return continuation
            }
            continuation?.resume()
        }

        do {
            try await ScheduleController.run(scheduleBytes: [], maxDrainSteps: limit) {
                await withCheckedContinuation { continuation in
                    parked.withLock { $0 = continuation }
                    // Let the test finish if the drain loop fails to time out.
                    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(4)) {
                        resumeJob()
                    }
                }
                resumed.signal()
            }
            Issue.record("The drain loop returned success after it reached its limit")
        } catch ScheduleControlError.drainStepLimitExceeded(let actual) {
            #expect(actual == limit)
            #expect(parked.withLock { $0 != nil })
        }

        resumeJob()
        #expect(waitForSignal(resumed))
    }

    @Test("Cancelling the caller stops an unfinished scheduled test")
    func callerCancelsUnfinishedSchedule() async {
        let handles = AsyncStream<Task<Void, any Error>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let bodyCancelled = DispatchSemaphore(value: 0)
        let run: Task<Void, any Error> = Task {
            var iterator = handles.stream.makeAsyncIterator()
            let owner = try #require(await iterator.next())
            try await ScheduleController.run(scheduleBytes: [], maxDrainSteps: 8) {
                // Request cancellation before this dispatch returns to the drain.
                owner.cancel()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    bodyCancelled.signal()
                    throw CancellationError()
                }
            }
        }
        handles.continuation.yield(run)
        handles.continuation.finish()

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(waitForSignal(bodyCancelled))
    }

    private struct BodyFailure: Error {}

    @Test("The drain joins tasks started after the body returns or throws", arguments: [false, true])
    func drainsNestedTasks(bodyThrows: Bool) async throws {
        let child = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)
        let grandchild = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)

        do {
            try await ScheduleController.run(scheduleBytes: []) {
                let sessionID = schedule_tls_get_session()
                let task = Task {
                    let childWasScheduled = schedule_tls_get_session() == sessionID
                    let nested = Task { schedule_tls_get_session() == sessionID }
                    grandchild.withLock { $0 = nested }
                    return childWasScheduled
                }
                child.withLock { $0 = task }
                if bodyThrows { throw BodyFailure() }
            }
            #expect(!bodyThrows)
        } catch is BodyFailure {
            #expect(bodyThrows)
        }

        let childTask = try #require(child.withLock { $0 })
        #expect(await childTask.value)
        let grandchildTask = try #require(grandchild.withLock { $0 })
        #expect(await grandchildTask.value)
    }

    @Test("A suspended child keeps the drain open when its queue is empty")
    func suspendedChildKeepsDrainOpen() async throws {
        let limit = 24
        let parked = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let resume = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let child = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let bodyReturned = OSAllocatedUnfairLock(initialState: false)

        let error = await #expect(throws: ScheduleControlError.self) {
            try await ScheduleController.run(scheduleBytes: [], maxDrainSteps: limit) {
                let task = Task {
                    await withCheckedContinuation { continuation in
                        resume.withLock { $0 = continuation }
                        parked.continuation.yield()
                        parked.continuation.finish()
                    }
                }
                child.withLock { $0 = task }
                // Leave the child suspended when the body returns.
                var iterator = parked.stream.makeAsyncIterator()
                await iterator.next()
                bodyReturned.withLock { $0 = true }
            }
        }

        #expect(bodyReturned.withLock { $0 })
        if case .drainStepLimitExceeded(let actual) = error {
            #expect(actual == limit)
        }

        try #require(resume.withLock { $0 }).resume()
        let childTask = try #require(child.withLock { $0 })
        await childTask.value
    }

    @TaskLocal private static var callerValue: Int?

    @Test("A managed detached task stays in the session across suspension")
    func joinsDetachedTask() async throws {
        typealias Observation = (initialSession: Int64, resumedSession: Int64, callerValue: Int?)
        let session = OSAllocatedUnfairLock(initialState: Int64(-1))
        let child = OSAllocatedUnfairLock<Task<Observation, Never>?>(initialState: nil)
        let finished = OSAllocatedUnfairLock(initialState: false)

        try await Self.$callerValue.withValue(42) {
            try await ScheduleController.run(scheduleBytes: []) {
                session.withLock { $0 = schedule_tls_get_session() }
                let task = ScheduleController.detached {
                    let initialSession = schedule_tls_get_session()
                    await withCheckedContinuation { continuation in
                        // The session dispatches this job after the detached task suspends.
                        _ = Task {
                            DispatchQueue.global().async { continuation.resume() }
                        }
                    }
                    finished.withLock { $0 = true }
                    return (initialSession: initialSession, resumedSession: schedule_tls_get_session(), callerValue: Self.callerValue)
                }
                child.withLock { $0 = task }
            }
        }

        #expect(finished.withLock { $0 })
        let task = try #require(child.withLock { $0 })
        let observation = await task.value
        let sessionID = session.withLock { $0 }
        #expect(observation.initialSession == sessionID)
        #expect(observation.resumedSession == sessionID)
        #expect(observation.callerValue == nil)
    }

    @Test("A managed detached task returns its error through its handle")
    func detachedTaskThrowsThroughHandle() async throws {
        let child = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
        let dispatched = OSAllocatedUnfairLock(initialState: false)

        try await ScheduleController.run(scheduleBytes: []) {
            let sessionID = schedule_tls_get_session()
            let task = ScheduleController.detached {
                dispatched.withLock { $0 = schedule_tls_get_session() == sessionID }
                throw BodyFailure()
            }
            child.withLock { $0 = task }
        }

        let task = try #require(child.withLock { $0 })
        await #expect(throws: BodyFailure.self) { try await task.value }
        #expect(dispatched.withLock { $0 })
    }

    private final class SessionForwardingExecutor: TaskExecutor {
        let session: SessionState
        let didEnqueue = OSAllocatedUnfairLock(initialState: false)

        init(session: SessionState) {
            self.session = session
        }

        func enqueue(_ job: consuming ExecutorJob) {
            didEnqueue.withLock { $0 = true }
            session.enqueue(UnownedJob(job))
        }
    }

    @Test("A job can arrive after its session reference retires")
    func lateEnqueueUsesOriginalExecutor() async throws {
        let captured = OSAllocatedUnfairLock<SessionState?>(initialState: nil)
        let finished = DispatchSemaphore(value: 0)

        try await ScheduleController.run(scheduleBytes: []) {
            let session = ScheduleController._currentSessionStateForTesting()
            captured.withLock { $0 = session }
        }

        // Hold the session across teardown as a routing call can do after lookup.
        let session = try #require(captured.withLock { $0 })
        let executor = SessionForwardingExecutor(session: session)
        _ = Task(executorPreference: executor) { finished.signal() }

        #expect(waitForSignal(finished))
        #expect(executor.didEnqueue.withLock { $0 })
    }

    final class SharedState: Sendable {
        let aRunning = OSAllocatedUnfairLock(initialState: false)
        let overlapDetected = OSAllocatedUnfairLock(initialState: false)
        let aThread = OSAllocatedUnfairLock(initialState: UInt64(0))
        let bThread = OSAllocatedUnfairLock(initialState: UInt64(0))
    }

    @Test("Drain loop executes jobs serially without overlap")
    func jobsDoNotOverlap() async throws {
        let state = SharedState()

        try await ScheduleController.run(
            scheduleBytes: [0, 0, 0, 0, 0, 0, 0, 0]
        ) {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    state.aThread.withLock { pthread_threadid_np(nil, &$0) }

                    state.aRunning.withLock { $0 = true }
                    // Busy work to stay "running"
                    var sum = 0
                    for i in 0..<10_000 {
                        sum += i
                    }
                    _ = sum
                    state.aRunning.withLock { $0 = false }
                }
                group.addTask {
                    state.bThread.withLock { pthread_threadid_np(nil, &$0) }

                    let aStillRunning = state.aRunning.withLock { $0 }
                    if aStillRunning {
                        state.overlapDetected.withLock { $0 = true }
                    }
                }
            }
        }

        let didOverlap = state.overlapDetected.withLock { $0 }
        let tA = state.aThread.withLock { $0 }
        let tB = state.bThread.withLock { $0 }
        let sameThread = tA == tB && tA != 0

        print("Thread A: \(tA), Thread B: \(tB), same=\(sameThread)")
        print("Overlap detected: \(didOverlap)")

        #expect(!didOverlap, "Jobs should not overlap — drain loop must execute one at a time")
    }

    @Test("Task.yield inside session does not crash")
    func taskYieldInsideSession() async throws {
        try await ScheduleController.run(
            scheduleBytes: [0, 0, 0, 0, 0, 0, 0, 0]
        ) {
            // Task.yield() re-enqueues the current task. When run via
            // runSynchronously(on: _inlineExecutor), the runtime calls
            // _InlineExecutor.enqueue. This must not crash.
            await Task.yield()
        }
    }

    @Test("Detached Task.yield inside session does not crash")
    func detachedTaskYieldInsideSession() async throws {
        // This reproduces the megaYield pattern from swift-concurrency-extras.
        // A detached task has no task locals, so session routing falls through
        // to pthread TLS. If the drain loop thread has TLS set, the detached
        // task gets incorrectly captured.
        try await ScheduleController.run(
            scheduleBytes: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        ) {
            // Simulate megaYield: detached task that yields
            await Task.detached(priority: .background) {
                await Task.yield()
            }.value
        }
    }

    @Test("Many sessions run back-to-back and all complete")
    func manySequentialSessionsComplete() async throws {
        // Repeated session setup/teardown: each ScheduleController.run installs and
        // (LIFO-)restores the global hook and drains to completion. Running many in
        // a row guards that the install/restore + drain cycle is robust across
        // sessions and none stall.
        var completed = 0
        for _ in 0..<30 {
            try await ScheduleController.run(scheduleBytes: [0, 1, 0, 1, 0, 1, 0, 1]) {
                await withTaskGroup(of: Void.self) { inner in
                    inner.addTask { var s = 0; for i in 0..<50 { s += i }; _ = s }
                    inner.addTask { var s = 0; for i in 0..<50 { s += i }; _ = s }
                }
            }
            completed += 1
        }
        #expect(completed == 30, "all sessions should complete")
    }

    @Test("Two schedule-controlled sessions run in parallel without deadlock")
    func parallelSessionsBothComplete() async throws {
        let sessionADone = OSAllocatedUnfairLock(initialState: false)
        let sessionBDone = OSAllocatedUnfairLock(initialState: false)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await ScheduleController.run(
                    scheduleBytes: [0, 0, 0, 0, 0, 0, 0, 0]
                ) {
                    await withTaskGroup(of: Void.self) { inner in
                        inner.addTask { var s = 0; for i in 0..<100 { s += i }; _ = s }
                        inner.addTask { var s = 0; for i in 0..<100 { s += i }; _ = s }
                    }
                }
                sessionADone.withLock { $0 = true }
            }
            group.addTask {
                try? await ScheduleController.run(
                    scheduleBytes: [1, 1, 1, 1, 1, 1, 1, 1]
                ) {
                    await withTaskGroup(of: Void.self) { inner in
                        inner.addTask { var s = 0; for i in 0..<100 { s += i }; _ = s }
                        inner.addTask { var s = 0; for i in 0..<100 { s += i }; _ = s }
                    }
                }
                sessionBDone.withLock { $0 = true }
            }
        }

        let aDone = sessionADone.withLock { $0 }
        let bDone = sessionBDone.withLock { $0 }
        #expect(aDone, "Session A should complete")
        #expect(bDone, "Session B should complete")
    }
}
