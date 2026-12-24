import AudioGraphTestSupport
import AVFoundation
import CoreAudio
import Foundation
import Testing
import os
@testable import MuesliNativeApp

@Suite("RouteAwareMeetingMicRecorder", .serialized)
struct RouteAwareMeetingMicRecorderTests {
    @Test("promotion requires successful startup AND audio in either order", arguments: [true, false])
    func startupAndAudioRequired(audioFirst: Bool) throws {
        let old = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let candidate = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.start-gate.lifecycle")
        let worker = DispatchQueue(label: "test.start-gate.worker")
        let cleanup = DispatchQueue(label: "test.start-gate.cleanup")
        let route = DefaultInputRoute(defaultInputDeviceID: 82)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        candidate.onStart = {
            if audioFirst { candidate.emit([2, 3], at: 100) }
            entered.signal()
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
        defer { release.signal(); candidate.onStart = nil }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: old, appScopedRecorder: candidate,
            routeSnapshotProvider: { route.snapshot() },
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let delivered = OSAllocatedUnfairLock(initialState: [Int16]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0 += audio.samples } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }
        try recorder.start()
        recorder.preferredInputDeviceID = 91
        #expect(entered.wait(timeout: .now() + 5) == .success)
        lifecycle.sync {}
        old.emit([1], at: 99)
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(recorder.activeInputDeviceID == 82)
        #expect(delivered.withLock { $0 } == [1])
        #expect(outcomes.withLock { $0 }.isEmpty)
        #expect(!old.invalidatedForTeardown)
        release.signal()
        worker.sync {}; lifecycle.sync {}
        if !audioFirst {
            #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
            #expect(outcomes.withLock { $0 }.isEmpty)
            candidate.emit([2, 3], at: 100)
            lifecycle.sync {}
        }
        recorder.drainAcceptedAudio(); cleanup.sync {}
        candidate.emit([4], at: 102)
        old.emit([99], at: 103)
        #expect(delivered.withLock { $0 } == [1, 2, 3, 4])
        #expect(outcomes.withLock { $0 } == [.promoted])
        #expect(old.stopCalls == 1)
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
        #expect(recorder.activeInputDeviceID == 91)
        _ = recorder.stop()
        recorder.waitForQuiescence()
    }

    @Test("failed startup cannot promote early or late audio", arguments: [true, false])
    func failedStartupRejectsAudio(audioBeforeFailure: Bool) throws {
        let old = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let candidate = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.start-failure.lifecycle")
        let worker = DispatchQueue(label: "test.start-failure.worker")
        let cleanup = DispatchQueue(label: "test.start-failure.cleanup")
        let route = DefaultInputRoute(defaultInputDeviceID: 82)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        candidate.startError = NSError(domain: "test.startup", code: 1)
        candidate.onStart = {
            if audioBeforeFailure { candidate.emit([2], at: 100) }
            entered.signal()
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
        defer { release.signal(); candidate.onStart = nil }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: old, appScopedRecorder: candidate,
            routeSnapshotProvider: { route.snapshot() },
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let delivered = OSAllocatedUnfairLock(initialState: [Int16]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0 += audio.samples } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }
        try recorder.start()
        recorder.preferredInputDeviceID = 91
        #expect(entered.wait(timeout: .now() + 5) == .success)
        lifecycle.sync {} // Process early-audio promotion while start is still blocked.
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(!old.invalidatedForTeardown)
        release.signal()
        worker.sync {}; lifecycle.sync {}; cleanup.sync {}
        candidate.emit([3], at: 101) // Even a late callback from failed hardware must be rejected.
        lifecycle.sync {}
        recorder.drainAcceptedAudio()
        old.emit([7], at: 102)
        #expect(delivered.withLock { $0 } == [7])
        #expect(outcomes.withLock { $0 } == [.failed])
        #expect(recorder.activeInputDeviceID == 82)
        #expect(old.stopCalls == 0)
        #expect(!old.invalidatedForTeardown)
        #expect(candidate.cancelCalls == 1)
        _ = recorder.stop()
        recorder.waitForQuiescence()
    }

    @Test("pending startup/audio cannot cross pause, stop, discard or timeout",
          arguments: ["pause", "stop", "discard", "timeout"], [true, false])
    func startupGateRespectsBoundaries(ending: String, audioFirst: Bool) throws {
        let old = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let candidate = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let next = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.start-boundary.lifecycle")
        let worker = DispatchQueue(label: "test.start-boundary.worker")
        let cleanup = DispatchQueue(label: "test.start-boundary.cleanup")
        let timeouts = ManualMeetingMicHandoffTimeoutScheduler()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        candidate.onStart = {
            if audioFirst { candidate.emit([2], at: 100) }
            entered.signal()
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
        defer { release.signal(); candidate.onStart = nil }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: old, appScopedRecorder: candidate,
            appScopedRecorderFactory: { next },
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: timeouts.schedule
        )
        let delivered = OSAllocatedUnfairLock(initialState: [Int16]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0 += audio.samples } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }
        try recorder.start()
        old.emit([1], at: 99)
        recorder.preferredInputDeviceID = 91
        #expect(entered.wait(timeout: .now() + 5) == .success)
        lifecycle.sync {}
        if !audioFirst { release.signal(); worker.sync {}; lifecycle.sync {} }
        switch ending {
        case "pause": recorder.pause()
        case "stop": recorder.invalidateForTeardown(); _ = recorder.stop()
        case "discard": recorder.cancel()
        default: lifecycle.sync { #expect(timeouts.fireNext()) }
        }
        if audioFirst { release.signal() }
        worker.sync {}; lifecycle.sync {}; cleanup.sync {}
        candidate.emit([99], at: 101)
        lifecycle.sync {}
        recorder.waitForQuiescence()
        #expect(delivered.withLock { $0 } == [1])
        #expect(!outcomes.withLock { $0 }.contains(.promoted))
        #expect(candidate.invalidatedForTeardown)
        if ending == "pause" {
            recorder.resume()
            worker.sync {}; lifecycle.sync {}
            next.emit([4], at: 102)
            lifecycle.sync {}; recorder.drainAcceptedAudio(); cleanup.sync {}
            #expect(delivered.withLock { $0 } == [1, 4])
            #expect(outcomes.withLock { $0 } == [.promoted])
        } else if ending == "timeout" {
            #expect(outcomes.withLock { $0 } == [.timedOut])
            old.emit([5], at: 102)
            #expect(delivered.withLock { $0 } == [1, 5])
            #expect(!old.invalidatedForTeardown)
        }
        if ending == "pause" || ending == "timeout" { _ = recorder.stop() }
        recorder.waitForQuiescence()
    }

    @Test("pending overflow cannot promote an already queued first-buffer event")
    func pendingOverflowBeforePromotion() throws {
        let old = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.pending-budget.lifecycle")
        let worker = DispatchQueue(label: "test.pending-budget.worker")
        let cleanup = DispatchQueue(label: "test.pending-budget.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: old, appScopedRecorder: replacement,
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var outcomes: [MeetingMicHandoffOutcome] = []
        recorder.onHandoffOutcome = { outcomes.append($0) }
        try recorder.start()
        recorder.preferredInputDeviceID = 91
        lifecycle.sync {}; worker.sync {}
        let blocked = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        lifecycle.async { blocked.signal(); _ = release.wait(timeout: .now() + 5) }
        #expect(blocked.wait(timeout: .now() + 5) == .success)
        replacement.emit(Array(repeating: 1, count: 80_000), at: 0)
        replacement.emit([2], at: 80_000)
        release.signal()
        lifecycle.sync {}; cleanup.sync {}
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(outcomes == [.failed])
        #expect(old.stopCalls == 0)
        #expect(replacement.cancelCalls == 1)
        _ = recorder.stop()
        recorder.waitForQuiescence()
    }

    @Test("replacement delivery does not wait for retirement; retired tails remain rejected", arguments: ["running", "paused", "stopped", "cancelled"])
    func handoffDrainsRetiredTail(ending: String) throws {
        let old = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.handoff-tail.lifecycle")
        let worker = DispatchQueue(label: "test.handoff-tail.worker")
        let cleanup = DispatchQueue(label: "test.handoff-tail.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: old, appScopedRecorder: replacement,
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let deliveriesLock = NSLock()
        var delivered: [Int16] = []
        recorder.onRawPCMSamples = { samples in deliveriesLock.withLock { delivered.append(contentsOf: samples.samples) } }
        let enteredStop = DispatchSemaphore(value: 0)
        let releaseStop = DispatchSemaphore(value: 0)
        old.onStop = {
            enteredStop.signal()
            #expect(releaseStop.wait(timeout: .now() + 10) == .success)
            old.emit([2, 3], at: 100)
        }
        // Even a producer violating its callback contract during cancel must
        // not inherit the accepted-tail entitlement.
        old.onCancel = { old.emit([99]) }
        defer { old.onStop = nil; old.onCancel = nil }
        try recorder.start()
        recorder.preferredInputDeviceID = 91
        lifecycle.sync {}
        worker.sync {}
        replacement.emit([1], at: 102)
        lifecycle.sync {}
        #expect(enteredStop.wait(timeout: .now() + 5) == .success)
        #expect(old.invalidatedForTeardown)
        recorder.drainAcceptedAudio()
        #expect(deliveriesLock.withLock { delivered } == [1])
        switch ending {
        case "paused": recorder.pause()
        case "stopped": recorder.invalidateForTeardown(); _ = recorder.stop()
        case "cancelled": recorder.cancel()
        default: break
        }
        releaseStop.signal()
        cleanup.sync {}
        old.emit([98])
        let expected: [Int16] = [1] // Cancel does not retract audio delivered before it.
        #expect(deliveriesLock.withLock { delivered } == expected)
        if ending == "running" || ending == "paused" { _ = recorder.stop() }
        recorder.waitForQuiescence()
    }

    @Test("Stop forwards the active child's buffered tail, then rejects late delivery")
    func stopDrainsActiveChildOnly() throws {
        let child = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: child)
        var delivered: [Int16] = []
        recorder.onRawPCMSamples = { delivered.append(contentsOf: $0.samples) }
        try recorder.start()
        child.onStop = {
            recorder.invalidateForTeardown()
            child.emit([4, 5])
        }
        defer { child.onStop = nil }
        recorder.invalidateForTeardown()
        _ = recorder.stop()
        child.emit([99])
        #expect(delivered == [4, 5])
    }

    @Test("disconnecting the consumer before teardown discards the buffered tail")
    func discardRejectsBufferedTail() throws {
        let child = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: child)
        var delivered: [Int16] = []
        recorder.onRawPCMSamples = { delivered.append(contentsOf: $0.samples) }
        try recorder.start()
        child.onStop = { child.emit([4, 5]) }
        defer { child.onStop = nil }
        recorder.invalidateForTeardown()
        recorder.onRawPCMSamples = nil
        _ = recorder.stop()
        #expect(delivered.isEmpty)
    }

    @Test("stopping releases the microphone child and its driver ownership")
    func stopReleasesChild() throws {
        weak var child: FakeMeetingMicRecorder?
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorderFactory: {
            let created = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            child = created
            return created
        })

        try recorder.start()
        #expect(child != nil)
        _ = recorder.stop()
        recorder.waitForQuiescence()

        #expect(child == nil)
    }

    @Test("a completed handoff releases the retired microphone child")
    func handoffReleasesRetiredChild() throws {
        weak var initial: FakeMeetingMicRecorder?
        weak var replacement: FakeMeetingMicRecorder?
        let lifecycle = DispatchQueue(label: "test.meeting-mic.release.lifecycle")
        let worker = DispatchQueue(label: "test.meeting-mic.release.worker")
        let cleanup = DispatchQueue(label: "test.meeting-mic.release.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorderFactory: {
                let created = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
                initial = created
                return created
            },
            appScopedRecorderFactory: {
                let created = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
                replacement = created
                return created
            },
            lifecycleQueue: lifecycle, handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(reason: "test", requiresNonZeroSamples: false)) == .initiated)
        worker.sync {}
        replacement?.emit([1, 2])
        lifecycle.sync {}
        cleanup.sync {}

        #expect(initial == nil)
        #expect(replacement != nil)
        _ = recorder.stop()
        recorder.waitForQuiescence()
        #expect(replacement == nil)
    }

    @Test("stopping releases a pending child before its scheduled timeout")
    func stopReleasesPendingChildBeforeTimeout() throws {
        weak var candidate: FakeMeetingMicRecorder?
        let timeouts = ManualMeetingMicHandoffTimeoutScheduler()
        let worker = DispatchQueue(label: "test.meeting-mic.pending-release.worker")
        let cleanup = DispatchQueue(label: "test.meeting-mic.pending-release.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: FakeMeetingMicRecorder(kind: .systemDefaultStreaming),
            appScopedRecorderFactory: {
                let created = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
                candidate = created
                return created
            },
            handoffWorkerQueue: worker, cleanupQueue: cleanup,
            handoffTimeoutScheduler: timeouts.schedule
        )
        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(reason: "test", requiresNonZeroSamples: false)) == .initiated)
        worker.sync {}
        #expect(candidate != nil)

        _ = recorder.stop()
        cleanup.sync {}
        #expect(candidate == nil)
        // An outstanding deadline is harmless and need not own the driver.
        #expect(timeouts.fireNext())
    }

    @Test("default input uses system default recorder")
    func defaultInputUsesSystemDefaultRecorder() throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: system, appScopedRecorder: appScoped)

        try recorder.prepare()
        try recorder.start()

        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(system.prepareCalls == 1)
        #expect(system.startCalls == 1)
        #expect(appScoped.prepareCalls == 0)
        #expect(appScoped.startCalls == 0)
    }

    @Test("preferred input uses app scoped recorder")
    func preferredInputUsesAppScopedRecorder() throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: system, appScopedRecorder: appScoped)

        recorder.preferredInputDeviceID = 82
        try recorder.prepare()
        try recorder.start()

        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
        #expect(system.prepareCalls == 0)
        #expect(system.startCalls == 0)
        #expect(appScoped.prepareCalls == 1)
        #expect(appScoped.startCalls == 1)
        #expect(appScoped.preferredInputDeviceID == 82)
    }

    @Test("callbacks from inactive recorder are ignored")
    func callbacksFromInactiveRecorderAreIgnored() throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: system, appScopedRecorder: appScoped)
        var forwardedSamples: [[Int16]] = []
        var failureCount = 0
        recorder.onRawPCMSamples = { forwardedSamples.append($0.samples) }
        recorder.onRecordingFailed = { _ in failureCount += 1 }

        try recorder.start()
        appScoped.emit([1, 2, 3])
        appScoped.onRecordingFailed?(NSError(domain: "RouteAwareMeetingMicRecorderTests", code: 1))
        system.emit([4, 5])

        #expect(forwardedSamples == [[4, 5]])
        #expect(failureCount == 0)
    }

    @Test("lifecycle delegates to active recorder and cancels inactive recorder on stop")
    func lifecycleDelegatesToActiveRecorderAndCancelsInactiveRecorderOnStop() throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let inactiveCancelled = DispatchSemaphore(value: 0)
        system.onCancel = { inactiveCancelled.signal() }
        let recorder = RouteAwareMeetingMicRecorder(systemDefaultRecorder: system, appScopedRecorder: appScoped)
        recorder.preferredInputDeviceID = 91

        try recorder.start()
        recorder.pause()
        recorder.resume()
        _ = recorder.stop()

        #expect(appScoped.startCalls == 1)
        #expect(appScoped.pauseCalls == 1)
        #expect(appScoped.resumeCalls == 1)
        #expect(appScoped.stopCalls == 1)
        #expect(inactiveCancelled.wait(timeout: .now() + 5) == .success)
    }

    @Test("diagnostics include active recorder kind and route snapshot")
    func diagnosticsIncludeActiveRecorderKindAndRouteSnapshot() throws {
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let route = MeetingMicRouteDiagnosticsSnapshot(
            outputRouteKind: "headphone-like",
            outputIsAmbiguousBluetooth: false,
            selectedInputDeviceUID: "built-in",
            selectedInputDeviceResolved: true,
            preferredInputDeviceID: 82,
            preferredInputDeviceName: "MacBook Microphone",
            defaultInputDeviceID: 90,
            defaultInputDeviceName: "Headset Mic",
            builtInInputDeviceID: 82,
            systemDefaultInputIsBuiltIn: false
        )
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: FakeMeetingMicRecorder(kind: .systemDefaultStreaming),
            appScopedRecorder: appScoped,
            routeSnapshotProvider: { route }
        )
        recorder.preferredInputDeviceID = 82
        try recorder.start()

        let diagnostics = recorder.diagnosticsSnapshot()

        #expect(diagnostics.recorderKind == .appScopedAudioQueue)
        #expect(diagnostics.preferredInputDeviceID == 82)
        #expect(diagnostics.route == route)
    }

    @Test("live route change keeps old recorder until replacement produces audio")
    func liveRouteChangeWaitsForFirstBuffer() async throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: appScoped,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { appScoped.startCalls == 1 }

        system.emit([1])
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(system.stopCalls == 0)

        appScoped.emit([2])
        try await waitUntil { recorder.activeRecorderKindForDebug() == .appScoped }
        try await waitUntil { samples == [[1], [2]] }

        // Audio promotion precedes retirement on the separate cleanup queue.
        try await waitUntil { system.stopCalls == 1 && system.cancelCalls == 1 }
        #expect(samples == [[1], [2]])
        #expect(system.stopCalls == 1)
        #expect(system.cancelCalls == 1)
    }

    @Test("failed live route change preserves current capture")
    func failedLiveRouteChangePreservesCurrentCapture() async throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        appScoped.startError = NSError(domain: "test", code: 1)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: appScoped,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { appScoped.cancelCalls == 1 }
        system.emit([7])

        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        #expect(system.stopCalls == 0)
        #expect(samples == [[7]])
    }

    @Test("active recorder failure rebuilds the same route and recovers on first buffer")
    func activeFailureRebuildsSameRoute() async throws {
        let failed = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: failed,
            appScopedRecorder: FakeMeetingMicRecorder(kind: .appScopedAudioQueue),
            systemDefaultRecorderFactory: { replacement },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var failures = 0
        var samples: [[Int16]] = []
        recorder.onRecordingFailed = { _ in failures += 1 }
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        failed.onRecordingFailed?(NSError(domain: "test", code: 2))

        try await waitUntil { replacement.startCalls == 1 }
        #expect(recorder.isTerminallyFailedForDebug())
        #expect(failures == 1)

        replacement.emit([8, 9])
        try await waitUntil { !recorder.isTerminallyFailedForDebug() }
        try await waitUntil { samples == [[8, 9]] }

        #expect(samples == [[8, 9]])
        // The retired child is stopped on the async cleanup queue after
        // promotion; wait for it rather than asserting synchronously (flakes
        // under CI load otherwise).
        try await waitUntil { failed.stopCalls == 1 }
    }

    @Test("same route can retry after a terminal recovery failure")
    func sameRouteRetriesAfterTerminalFailure() async throws {
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let failedReplacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        failedReplacement.startError = NSError(domain: "test", code: 3)
        let recoveredReplacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var replacements = [failedReplacement, recoveredReplacement]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: FakeMeetingMicRecorder(kind: .appScopedAudioQueue),
            systemDefaultRecorderFactory: { replacements.removeFirst() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )

        try recorder.start()
        initial.onRecordingFailed?(NSError(domain: "test", code: 2))
        try await waitUntil { failedReplacement.cancelCalls == 1 }

        #expect(recorder.isTerminallyFailedForDebug())
        recorder.preferredInputDeviceID = nil
        try await waitUntil { recoveredReplacement.startCalls == 1 }
        recoveredReplacement.emit([3, 2, 0])
        try await waitUntil { !recorder.isTerminallyFailedForDebug() }
        try await waitUntil { initial.stopCalls == 1 }

        #expect(recoveredReplacement.startCalls == 1)
        #expect(initial.stopCalls == 1)
    }

    @Test("discard returns while a replacement start is blocked")
    func discardDoesNotWaitForBlockedReplacementStart() throws {
        let startEntered = DispatchSemaphore(value: 0)
        let allowStart = DispatchSemaphore(value: 0)
        let replacementCancelled = DispatchSemaphore(value: 0)
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        replacement.onStart = {
            startEntered.signal()
            _ = allowStart.wait(timeout: .now() + 10)
        }
        replacement.onCancel = { replacementCancelled.signal() }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: replacement,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var deliveredSamples: [[Int16]] = []
        recorder.onRawPCMSamples = { deliveredSamples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        #expect(startEntered.wait(timeout: .now() + 5) == .success)

        let startedAt = Date()
        recorder.cancel()
        let elapsed = Date().timeIntervalSince(startedAt)
        allowStart.signal()

        #expect(elapsed < 0.2)
        #expect(replacementCancelled.wait(timeout: .now() + 5) == .success)
        replacement.emit([4, 2])
        #expect(deliveredSamples.isEmpty)
    }

    @Test("stop returns while a replacement start is blocked")
    func stopDoesNotWaitForBlockedReplacementStart() throws {
        let startEntered = DispatchSemaphore(value: 0)
        let allowStart = DispatchSemaphore(value: 0)
        let replacementCancelled = DispatchSemaphore(value: 0)
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        replacement.onStart = {
            startEntered.signal()
            _ = allowStart.wait(timeout: .now() + 10)
        }
        replacement.onCancel = { replacementCancelled.signal() }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: replacement,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )

        try recorder.start()
        recorder.preferredInputDeviceID = 93
        #expect(startEntered.wait(timeout: .now() + 5) == .success)

        let startedAt = Date()
        _ = recorder.stop()
        let elapsed = Date().timeIntervalSince(startedAt)
        allowStart.signal()

        #expect(elapsed < 0.2)
        #expect(system.stopCalls == 1)
        #expect(replacementCancelled.wait(timeout: .now() + 5) == .success)
    }

    @Test("handoff timeout runs while replacement start is blocked")
    func handoffTimeoutBoundsBlockedReplacementStart() throws {
        let timeoutScheduler = ManualMeetingMicHandoffTimeoutScheduler()
        let startEntered = DispatchSemaphore(value: 0)
        let allowStart = DispatchSemaphore(value: 0)
        let replacementCancelled = DispatchSemaphore(value: 0)
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        replacement.onStart = {
            startEntered.signal()
            _ = allowStart.wait(timeout: .now() + 10)
        }
        replacement.onCancel = { replacementCancelled.signal() }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: replacement,
            handoffTimeout: 0.05,
            handoffTimeoutScheduler: timeoutScheduler.schedule
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 92
        #expect(startEntered.wait(timeout: .now() + 5) == .success)
        #expect(timeoutScheduler.fireNext())
        #expect(replacementCancelled.wait(timeout: .now() + 5) == .success)

        system.emit([7])
        allowStart.signal()
        replacement.emit([9])

        #expect(samples == [[7]])
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
    }

    @Test("rapid route changes reject late callbacks from superseded recorders")
    func rapidRouteChangesRejectSupersededCallbacks() async throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let first = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let second = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        var replacements = [first, second]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorderFactory: { replacements.removeFirst() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { first.startCalls == 1 }
        recorder.preferredInputDeviceID = 92
        try await waitUntil { first.cancelCalls == 1 && second.startCalls == 1 }

        first.emit([1])
        system.emit([2])
        second.emit([3])
        try await waitUntil { recorder.diagnosticsSnapshot().preferredInputDeviceID == 92 }
        try await waitUntil { system.stopCalls == 1 }
        first.emit([4])

        #expect(samples == [[2], [3]])
        #expect(system.stopCalls == 1)
    }

    @Test("pause cancels a pending handoff and resume starts a fresh replacement")
    func pauseDuringPendingHandoffStartsFreshReplacementOnResume() async throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let pendingBeforePause = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let replacementAfterResume = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: pendingBeforePause,
            appScopedRecorderFactory: { replacementAfterResume },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { pendingBeforePause.startCalls == 1 }

        recorder.pause()
        try await waitUntil { pendingBeforePause.cancelCalls == 1 }
        pendingBeforePause.emit([1])
        recorder.resume()
        try await waitUntil { replacementAfterResume.startCalls == 1 }
        pendingBeforePause.emit([2])
        replacementAfterResume.emit([3])
        try await waitUntil { recorder.activeRecorderKindForDebug() == .appScoped }
        try await waitUntil { samples == [[3]] }

        #expect(samples == [[3]])
        #expect(system.pauseCalls == 1)
        #expect(system.resumeCalls == 1)
    }

    @Test("a pending handoff can recover an active recorder failure")
    func activeFailureUsesPendingHandoffForRecovery() async throws {
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let pending = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: pending,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var failures = 0
        var samples: [[Int16]] = []
        recorder.onRecordingFailed = { _ in failures += 1 }
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { pending.startCalls == 1 }
        system.onRecordingFailed?(NSError(domain: "test", code: 4))

        #expect(recorder.isTerminallyFailedForDebug())
        pending.emit([8])
        try await waitUntil { !recorder.isTerminallyFailedForDebug() }
        try await waitUntil { samples == [[8]] }

        #expect(failures == 1)
        #expect(samples == [[8]])
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
    }

    @Test("stop remains correct when first-buffer promotion is already queued")
    func stopRacingQueuedFirstBufferPromotion() throws {
        let lifecycleQueue = DispatchQueue(label: "test.route-aware-meeting.stop-first-buffer-race")
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let pending = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let oldStopEntered = DispatchSemaphore(value: 0)
        let releaseOldStop = DispatchSemaphore(value: 0)
        system.onStop = {
            oldStopEntered.signal()
            #expect(releaseOldStop.wait(timeout: .now() + 5) == .success)
        }
        defer { releaseOldStop.signal(); system.onStop = nil }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: pending,
            lifecycleQueue: lifecycleQueue,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        lifecycleQueue.sync {}

        var queueIsSuspended = true
        lifecycleQueue.suspend()
        defer {
            if queueIsSuspended { lifecycleQueue.resume() }
        }
        pending.emit([9])
        let stopReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = recorder.stop()
            stopReturned.signal()
        }
        #expect(stopReturned.wait(timeout: .now() + 0.02) == .timedOut)

        lifecycleQueue.resume()
        queueIsSuspended = false
        #expect(stopReturned.wait(timeout: .now() + 5) == .success)
        pending.emit([10])

        #expect(oldStopEntered.wait(timeout: .now() + 5) == .success)
        recorder.drainAcceptedAudio()
        #expect(samples == [[9]]) // Replacement delivery no longer waits for old native stop.
        // Stop deliberately does not wait for the retired graph. Production
        // joins native quiescence separately before closing the session sink.
        let quiesced = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            recorder.waitForQuiescence()
            quiesced.signal()
        }
        #expect(quiesced.wait(timeout: .now() + 0.02) == .timedOut)
        releaseOldStop.signal()
        #expect(quiesced.wait(timeout: .now() + 5) == .success)

        #expect(samples == [[9]])
        #expect(pending.stopCalls == 1)
        #expect(pending.cancelCalls == 1)
    }

    @Test("discard remains correct when first-buffer promotion is already queued")
    func discardRacingQueuedFirstBufferPromotion() throws {
        let lifecycleQueue = DispatchQueue(label: "test.route-aware-meeting.discard-first-buffer-race")
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let pending = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let oldStopEntered = DispatchSemaphore(value: 0)
        let releaseOldStop = DispatchSemaphore(value: 0)
        system.onStop = {
            oldStopEntered.signal()
            #expect(releaseOldStop.wait(timeout: .now() + 5) == .success)
        }
        defer { releaseOldStop.signal(); system.onStop = nil }
        let pendingCancelled = DispatchSemaphore(value: 0)
        pending.onCancel = { pendingCancelled.signal() }
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: pending,
            lifecycleQueue: lifecycleQueue,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        let deliveryEntered = DispatchSemaphore(value: 0)
        let releaseDelivery = DispatchSemaphore(value: 0)
        let initialReturned = DispatchSemaphore(value: 0)
        recorder.onRawPCMSamples = {
            if $0.samples == [0] {
                deliveryEntered.signal()
                #expect(releaseDelivery.wait(timeout: .now() + 5) == .success)
            } else { samples.append($0.samples) }
        }
        defer { releaseDelivery.signal() }

        try recorder.start()
        DispatchQueue.global().async { system.emit([0]); initialReturned.signal() }
        #expect(deliveryEntered.wait(timeout: .now() + 5) == .success)
        recorder.preferredInputDeviceID = 91
        lifecycleQueue.sync {}

        var queueIsSuspended = true
        lifecycleQueue.suspend()
        defer {
            if queueIsSuspended { lifecycleQueue.resume() }
        }
        pending.emit([9])
        let discardReturned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            recorder.cancel()
            discardReturned.signal()
        }
        #expect(discardReturned.wait(timeout: .now() + 0.02) == .timedOut)

        lifecycleQueue.resume()
        queueIsSuspended = false
        #expect(discardReturned.wait(timeout: .now() + 5) == .success)
        #expect(oldStopEntered.wait(timeout: .now() + 5) == .success)
        releaseDelivery.signal()
        #expect(initialReturned.wait(timeout: .now() + 5) == .success)
        releaseOldStop.signal()
        recorder.waitForQuiescence()
        #expect(pendingCancelled.wait(timeout: .now() + 5) == .success)
        pending.emit([10])

        #expect(samples.isEmpty) // Discard cancels queued activation, not just late native callbacks.
    }

    @Test("repeated handoff timeouts cannot promote stale recorders")
    func repeatedTimeoutsRecoverWithoutPromotingStaleRecorders() async throws {
        let timeoutScheduler = ManualMeetingMicHandoffTimeoutScheduler()
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let first = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let second = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recovered = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        var replacements = [first, second, recovered]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorderFactory: { replacements.removeFirst() },
            handoffTimeout: 0.2,
            handoffTimeoutScheduler: timeoutScheduler.schedule
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        recorder.preferredInputDeviceID = 91
        try await waitUntil { first.startCalls == 1 }
        #expect(timeoutScheduler.fireNext())
        try await waitUntil { first.cancelCalls == 1 }
        recorder.preferredInputDeviceID = 92
        try await waitUntil { second.startCalls == 1 }
        #expect(timeoutScheduler.fireNext())
        try await waitUntil { second.cancelCalls == 1 }
        recorder.preferredInputDeviceID = 93
        try await waitUntil { recovered.startCalls == 1 }

        first.emit([1])
        second.emit([2])
        system.emit([3])
        recovered.emit([4])
        try await waitUntil { recorder.diagnosticsSnapshot().preferredInputDeviceID == 93 }
        try await waitUntil { samples == [[3], [4]] }

        #expect(samples == [[3], [4]])
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
    }

    @Test("failed configuration-change restart marks the recorder inactive")
    func failedConfigurationChangeRestartMarksRecorderInactive() {
        var state = StreamingMicRecorderRunState()

        state.markStarted()
        #expect(state.isRunning)
        state.markConfigurationChangeRestartFailed()

        #expect(!state.isRunning)
    }

    @Test("health-triggered recovery switches the default route to the alternate backend")
    func healthTriggeredRecoveryPromotesOnFirstBuffer() async throws {
        let degraded = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: degraded,
            appScopedRecorder: replacement,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var samples: [[Int16]] = []
        recorder.onRawPCMSamples = { samples.append($0.samples) }

        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(
            reason: "system_audio_active_with_zero_mic",
            requiresNonZeroSamples: true
        )) == .initiated)
        try await waitUntil { replacement.startCalls == 1 }
        #expect(replacement.preferredInputDeviceID == nil)

        // No samples yet: the degraded graph remains active and un-retired.
        #expect(degraded.stopCalls == 0)

        // An all-zero callback is not evidence that an all-zero failure has
        // recovered, so it must not replace the active graph.
        replacement.emit([0, 0, 0])
        try await Task.sleep(for: .milliseconds(50))
        #expect(degraded.stopCalls == 0)
        #expect(samples.isEmpty)

        replacement.emit([4, 5, 6])
        try await waitUntil { samples == [[4, 5, 6]] }
        try await waitUntil { degraded.stopCalls == 1 && degraded.cancelCalls == 1 }
        #expect(degraded.stopCalls == 1)
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
    }

    @Test("health-triggered recovery is a no-op when not recording")
    func healthRecoveryIgnoredWhenNotRunning() {
        var factoryCalls = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: FakeMeetingMicRecorder(kind: .systemDefaultStreaming),
            appScopedRecorder: FakeMeetingMicRecorder(kind: .appScopedAudioQueue),
            systemDefaultRecorderFactory: {
                factoryCalls += 1
                return FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )

        #expect(recorder.requestHealthRecovery(.init(
            reason: "system_audio_active_without_mic_callbacks",
            requiresNonZeroSamples: false
        )) == .unavailable)
        #expect(factoryCalls == 0)
    }

    @Test("a second health recovery request does not stack behind a pending handoff")
    func healthRecoveryDoesNotStackPendingHandoffs() async throws {
        let degraded = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: degraded,
            appScopedRecorder: replacement,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )

        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(reason: "first", requiresNonZeroSamples: false)) == .initiated)
        #expect(recorder.requestHealthRecovery(.init(reason: "second", requiresNonZeroSamples: false)) == .busy)
        try await waitUntil { replacement.startCalls == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(replacement.startCalls == 1)
    }

    @Test("handoff outcome reports promotion and candidate failure")
    func handoffOutcomeReportsPromotionAndFailure() async throws {
        let failingReplacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        failingReplacement.startError = NSError(domain: "test", code: 7)
        let goodReplacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        var replacements = [failingReplacement, goodReplacement]
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: replacements.removeFirst(),
            appScopedRecorderFactory: { replacements.removeFirst() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        var outcomes: [MeetingMicHandoffOutcome] = []
        recorder.onHandoffOutcome = { outcomes.append($0) }

        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(reason: "first attempt", requiresNonZeroSamples: false)) == .initiated)
        try await waitUntil { failingReplacement.cancelCalls == 1 }
        try await waitUntil { outcomes == [.failed] }

        #expect(recorder.requestHealthRecovery(.init(reason: "second attempt", requiresNonZeroSamples: false)) == .initiated)
        try await waitUntil { goodReplacement.startCalls == 1 }
        goodReplacement.emit([1, 2])
        try await waitUntil { outcomes == [.failed, .promoted] }
        try await waitUntil { initial.stopCalls == 1 }
    }

    @Test("stop while a recovery candidate is queued never starts the candidate")
    func stopWithQueuedRecoveryNeverStartsCandidate() throws {
        let prepareStarted = DispatchSemaphore(value: 0)
        let allowPrepare = DispatchSemaphore(value: 0)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let candidate = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        candidate.onPrepareStarted = { prepareStarted.signal() }
        candidate.prepareGate = allowPrepare
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: candidate,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )

        try recorder.start()
        #expect(recorder.requestHealthRecovery(.init(reason: "queued then stopped", requiresNonZeroSamples: false)) == .initiated)
        #expect(prepareStarted.wait(timeout: .now() + 2) == .success)

        // Tear down while the worker is blocked inside candidate.prepare().
        _ = recorder.stop()

        // Teardown must poison the candidate synchronously — before the worker
        // is even released — so no interleaving can start capture afterwards.
        #expect(candidate.invalidatedForTeardown)
        allowPrepare.signal()

        // The worker must not proceed to start() after teardown cleared the
        // pending candidate — capture must never begin after meeting end.
        let quiesced = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { quiesced.signal() }
        #expect(quiesced.wait(timeout: .now() + 2) == .success)
        #expect(candidate.startCalls == 0)
        #expect(candidate.cancelCalls >= 1)
    }


    @Test("timed-out graph retains capacity until native start and cleanup return")
    func timedOutGraphRetainsCapacity() async throws {
        let timeouts = ManualMeetingMicHandoffTimeoutScheduler()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let active = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let candidate = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        candidate.onStart = {
            entered.signal()
            #expect(release.wait(timeout: .now() + 3) == .success)
        }
        candidate.onCancel = { cancelled.signal() }
        let next = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: active, appScopedRecorder: candidate,
            appScopedRecorderFactory: { next }, handoffTimeoutScheduler: timeouts.schedule
        )
        try recorder.start()
        recorder.preferredInputDeviceID = 91
        #expect(entered.wait(timeout: .now() + 1) == .success)
        #expect(timeouts.fireNext())
        #expect(candidate.invalidatedForTeardown)
        #expect(cancelled.wait(timeout: .now() + 1) == .success)
        recorder.preferredInputDeviceID = 92
        // Cleanup has returned, but the old start is still inside its driver.
        try await Task.sleep(for: .milliseconds(30))
        #expect(next.prepareCalls == 0)
        release.signal()
        try await waitUntil { next.startCalls == 1 }
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("a system default change hands off the unchosen microphone even though its preference stays nil")
    func systemDefaultChangeHandsOffUnchosenMicrophone() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacement },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let samples = OSAllocatedUnfairLock(initialState: [[Int16]]())
        recorder.onRawPCMSamples = { audio in samples.withLock { $0.append(audio.samples) } }
        try recorder.start()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil

        try await waitUntil { replacement.startCalls == 1 }
        initial.emit([1])
        replacement.emit([2])
        try await waitUntil { initial.stopCalls == 1 }
        try await waitUntil { samples.withLock { $0.count == 2 } }
        #expect(samples.withLock { $0 } == [[1], [2]])
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("repeating the same default input does not restart the unchosen microphone")
    func unchangedDefaultInputDoesNotRestart() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                created += 1
                return FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        // Inventory and output events re-notify the controller's unchanged preference.
        for _ in 0..<5 { recorder.preferredInputDeviceID = nil }
        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(50))

        #expect(created == 0)
        #expect(initial.stopCalls == 0)
        #expect(initial.cancelCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("repeated notifications for one new default input start a single handoff")
    func repeatedNotificationsForOneDefaultChangeStartOneHandoff() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                created += 1
                return replacement
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        route.defaultInputDeviceID = 91
        for _ in 0..<5 { recorder.preferredInputDeviceID = nil }

        try await waitUntil { replacement.startCalls == 1 }
        replacement.emit([3])
        try await waitUntil { initial.stopCalls == 1 }
        // Settled: more notifications for the default that is already captured stay quiet.
        for _ in 0..<5 { recorder.preferredInputDeviceID = nil }
        recorder.waitForQuiescence()

        #expect(created == 1)
        #expect(replacement.startCalls == 1)
        #expect(replacement.cancelCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("a default change while a handoff is pending retargets to the newest default")
    func defaultChangeDuringPendingHandoffRetargets() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let first = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let second = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var replacements = [first, second]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacements.removeFirst() },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil
        try await waitUntil { first.startCalls == 1 }
        route.defaultInputDeviceID = 92
        recorder.preferredInputDeviceID = nil

        try await waitUntil { second.startCalls == 1 }
        second.emit([4])
        try await waitUntil { initial.stopCalls == 1 }
        #expect(first.cancelCalls == 1)
        #expect(first.stopCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("a system default change while paused hands off on resume")
    func defaultChangeWhilePausedHandsOffOnResume() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacement },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()
        recorder.pause()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil
        recorder.waitForQuiescence()
        #expect(replacement.startCalls == 0)

        recorder.resume()
        try await waitUntil { replacement.startCalls == 1 }
        replacement.emit([5])
        try await waitUntil { initial.stopCalls == 1 }
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("a system default change between prepare and start hands off once capture is live")
    func defaultChangeBetweenPrepareAndStartHandsOffOnStart() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacement },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.prepare()

        // AirPods connect while system audio is starting: the recorder is not live yet.
        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil
        recorder.waitForQuiescence()
        #expect(replacement.startCalls == 0)

        try recorder.start()
        try await waitUntil { replacement.startCalls == 1 }
        replacement.emit([6])
        try await waitUntil { initial.stopCalls == 1 }
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("start and resume read the default only after capture is live")
    func defaultIsSnapshottedAfterTheLifecycleGoesLive() async throws {
        // A route notification that lands while the recorder is not live is ignored, so a snapshot
        // taken before the transition can be stale by the time it is compared.
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let observedLive = LockedLiveObservations()
        var recorderRef: RouteAwareMeetingMicRecorder?
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            routeSnapshotProvider: {
                if initial.startCalls == 1 || observedLive.isResuming {
                    observedLive.record(recorderRef?.isLiveForDebug() ?? false)
                }
                return route.snapshot()
            },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        recorderRef = recorder
        try recorder.start()
        #expect(observedLive.values.contains(true), "no default snapshot was taken once capture was live")
        #expect(!observedLive.values.contains(false), "a default snapshot was taken before capture was live: \(observedLive.values)")

        recorder.pause()
        observedLive.isResuming = true
        observedLive.reset()
        recorder.resume()
        #expect(observedLive.values.contains(true))
        #expect(!observedLive.values.contains(false), "resume snapshotted the default before going live: \(observedLive.values)")
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("an unchanged default between prepare and start does not hand off")
    func unchangedDefaultBetweenPrepareAndStartStaysQuiet() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacement },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.prepare()
        try recorder.start()
        recorder.waitForQuiescence()
        #expect(replacement.startCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("pausing before the replacement delivers audio still hands off on resume")
    func pauseBeforeReplacementAudioStillHandsOffOnResume() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let abandoned = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var replacements = [abandoned, replacement]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacements.removeFirst() },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil
        try await waitUntil { abandoned.startCalls == 1 }
        // The candidate has started but not produced audio when the user pauses.
        recorder.pause()
        try await waitUntil { abandoned.cancelCalls == 1 }
        recorder.preferredInputDeviceID = nil
        #expect(replacement.startCalls == 0)

        recorder.resume()
        try await waitUntil { replacement.startCalls == 1 }
        replacement.emit([6])
        try await waitUntil { initial.stopCalls == 1 }
        #expect(recorder.activeRecorderKindForDebug() == .systemDefault)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("a failed default-input handoff is retried by the next notification")
    func failedDefaultInputHandoffIsRetried() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let failing = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        failing.startError = NSError(domain: "test", code: 7)
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var replacements = [failing, replacement]
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: { replacements.removeFirst() },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = nil
        try await waitUntil { failing.cancelCalls == 1 }
        recorder.waitForQuiescence()
        // The old graph is still the one capturing, so the same default is still unserved.
        recorder.preferredInputDeviceID = nil

        try await waitUntil { replacement.startCalls == 1 }
        replacement.emit([7])
        try await waitUntil { initial.stopCalls == 1 }
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("resuming with an unchanged default input does not restart the microphone")
    func resumeWithUnchangedDefaultInputDoesNotRestart() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                created += 1
                return FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()
        recorder.pause()
        recorder.preferredInputDeviceID = nil
        recorder.resume()
        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(50))

        #expect(created == 0)
        #expect(initial.stopCalls == 0)
        #expect(initial.resumeCalls == 1)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("an explicitly chosen microphone ignores system default changes")
    func chosenMicrophoneIgnoresSystemDefaultChange() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let system = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let appScoped = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: system,
            appScopedRecorder: appScoped,
            systemDefaultRecorderFactory: {
                created += 1
                return FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            appScopedRecorderFactory: {
                created += 1
                return FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        recorder.preferredInputDeviceID = 82
        try recorder.start()

        route.defaultInputDeviceID = 91
        recorder.preferredInputDeviceID = 82
        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(50))

        #expect(created == 0)
        #expect(appScoped.stopCalls == 0)
        #expect(appScoped.cancelCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("an unknown default input never triggers a handoff")
    func unknownDefaultInputDoesNotTriggerHandoff() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                created += 1
                return FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        try recorder.start()

        route.defaultInputDeviceID = nil
        recorder.preferredInputDeviceID = nil
        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(50))

        #expect(created == 0)
        #expect(initial.stopCalls == 0)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("same-device engine configuration change hands off without restarting child in place")
    func sameDeviceConfigurationChangeHandsOffWithoutChildRestart() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initialEngine = MuesliFaultInjectingAudioEngine()
        let directory = "muesli-meeting-mic-config-change-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.temporaryDirectory.appendingPathComponent(directory)
            )
        }
        let initial = RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
            directoryName: directory,
            configChangeSettleDelay: 0,
            makeEngine: { initialEngine }
        )
        let replacement = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        var created = 0
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                created += 1
                return replacement
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let delivered = OSAllocatedUnfairLock(initialState: [[Int16]]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0.append(audio.samples) } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }

        try recorder.start()
        #expect(initialEngine.isRunning)
        #expect(initialEngine.hasInstalledTap)

        // AirPods switch A2DP -> HFP on the same AudioObjectID: defaultInputDeviceID stays 90.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: initialEngine)

        try await waitUntil { replacement.startCalls == 1 }
        #expect(created == 1)
        #expect(initialEngine.operations.filter { $0 == "start" }.count == 1)
        #expect(!initialEngine.isRunning)
        #expect(!initialEngine.hasInstalledTap)

        replacement.emit([11, 12])
        try await waitUntil { outcomes.withLock { $0 == [.promoted] } }
        try await waitUntil { delivered.withLock { $0 == [[11, 12]] } }
        recorder.waitForQuiescence()

        #expect(!recorder.isTerminallyFailedForDebug())
        #expect(recorder.activeInputDeviceID == 90)
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("configuration change on pending recovery candidate fails boundedly without a rebuild loop")
    func configurationChangeOnPendingCandidateDoesNotLoop() async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initialEngine = MuesliFaultInjectingAudioEngine()
        let candidateEngine = MuesliFaultInjectingAudioEngine()
        let directory = "muesli-meeting-mic-config-loop-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.temporaryDirectory.appendingPathComponent(directory)
            )
        }
        let initial = RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
            directoryName: directory,
            configChangeSettleDelay: 0,
            makeEngine: { initialEngine }
        )
        let candidate = RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
            directoryName: directory,
            configChangeSettleDelay: 0,
            makeEngine: { candidateEngine }
        )
        let factoryCalls = OSAllocatedUnfairLock(initialState: 0)
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            systemDefaultRecorderFactory: {
                let call = factoryCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                return call == 1 ? candidate : FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
            },
            routeSnapshotProvider: { route.snapshot() },
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }

        try recorder.start()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: initialEngine)
        try await waitUntil { candidateEngine.isRunning }
        recorder.waitForQuiescence()

        // Candidate startup itself triggers a configuration change before producing audio.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: candidateEngine)
        try await waitUntil { outcomes.withLock { $0 == [.failed] } }
        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(50))

        #expect(factoryCalls.withLock { $0 } == 1)
        #expect(initialEngine.operations.filter { $0 == "start" }.count == 1)
        #expect(candidateEngine.operations.filter { $0 == "start" }.count == 1)
        #expect(recorder.isTerminallyFailedForDebug())
        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test(
        "repeated configuration-change failures on pending candidates stay bounded across unchanged-route notifications",
        arguments: [false, true]
    )
    func repeatedConfigurationChangesOnPendingCandidatesWithUnchangedRouteNotificationsAreBounded(
        defaultMovedBeforeLoop: Bool
    ) async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let initialEngine = MuesliFaultInjectingAudioEngine()
        let healthReplacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let candidateEngines = OSAllocatedUnfairLock(initialState: [MuesliFaultInjectingAudioEngine]())
        let directory = "muesli-meeting-mic-pending-config-route-loop-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.temporaryDirectory.appendingPathComponent(directory)
            )
        }
        let initial = RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
            directoryName: directory,
            configChangeSettleDelay: 0,
            makeEngine: { initialEngine }
        )
        let lifecycle = DispatchQueue(label: "test.pending-config-route-loop.lifecycle")
        let worker = DispatchQueue(label: "test.pending-config-route-loop.worker")
        let cleanup = DispatchQueue(label: "test.pending-config-route-loop.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: healthReplacement,
            systemDefaultRecorderFactory: {
                let engine = MuesliFaultInjectingAudioEngine()
                candidateEngines.withLock { $0.append(engine) }
                return RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
                    directoryName: directory,
                    configChangeSettleDelay: 0,
                    makeEngine: { engine }
                )
            },
            routeSnapshotProvider: { route.snapshot() },
            lifecycleQueue: lifecycle,
            handoffWorkerQueue: worker,
            cleanupQueue: cleanup,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let delivered = OSAllocatedUnfairLock(initialState: [[Int16]]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0.append(audio.samples) } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }

        try recorder.start()
        #expect(initialEngine.isRunning)

        if defaultMovedBeforeLoop {
            // AirPods connect once (90 -> 91); all subsequent notifications stay on 91.
            route.defaultInputDeviceID = 91
        }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: initialEngine)
        try await waitUntil { candidateEngines.withLock { $0.first?.isRunning == true } }
        recorder.waitForQuiescence()
        lifecycle.sync {}

        for attempt in 0..<6 {
            let engines = candidateEngines.withLock { $0 }
            guard engines.count > attempt else { break }
            let candidateEngine = engines[attempt]
            try await waitUntil { candidateEngine.isRunning }

            // Unchanged-route notification while recovery is already pending must not restart it.
            recorder.preferredInputDeviceID = nil
            lifecycle.sync {}
            #expect(candidateEngines.withLock { $0.count } == attempt + 1)

            // Pending candidate fails by configuration change before producing any audio.
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: candidateEngine)
            try await waitUntil { outcomes.withLock { $0.count == attempt + 1 } }
            recorder.waitForQuiescence()
            lifecycle.sync {}; cleanup.sync {}; lifecycle.sync {}

            // Unchanged-route notifications keep arriving during HAL churn.
            recorder.preferredInputDeviceID = nil
            recorder.preferredInputDeviceID = nil
            lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
            recorder.waitForQuiescence()
        }

        for _ in 0..<5 {
            recorder.preferredInputDeviceID = nil
        }
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        recorder.waitForQuiescence()

        let engines = candidateEngines.withLock { $0 }
        let startedCandidates = engines.reduce(into: 0) { total, engine in
            total += engine.operations.filter { $0 == "start" }.count
        }
        #expect(engines.count == 3)
        #expect(startedCandidates == 3)
        #expect(outcomes.withLock { $0 } == [.failed, .failed, .failed])
        #expect(recorder.isTerminallyFailedForDebug())

        #expect(recorder.requestHealthRecovery(.init(
            reason: "system_audio_active_without_mic_callbacks",
            requiresNonZeroSamples: false
        )) == .initiated)
        worker.sync {}; lifecycle.sync {}
        #expect(healthReplacement.startCalls == 1)
        healthReplacement.emit([51, 52])
        try await waitUntil { outcomes.withLock { $0.count == 4 } }
        lifecycle.sync {}
        recorder.waitForQuiescence()
        #expect(!recorder.isTerminallyFailedForDebug())
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
        #expect(delivered.withLock { $0.last } == [51, 52])

        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test(
        "repeated configuration changes across promoted replacements are bounded and hand over to health recovery",
        arguments: [false, true]
    )
    func repeatedConfigurationChangesAcrossPromotionsAreBounded(notificationBeforeFirstBuffer: Bool) async throws {
        let route = DefaultInputRoute(defaultInputDeviceID: 90)
        let settleScheduler = ManualMeetingMicHandoffTimeoutScheduler()
        let directory = "muesli-meeting-mic-promoted-config-loop-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(
                at: FileManager.default.temporaryDirectory.appendingPathComponent(directory)
            )
        }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let makePCMBuffer: (Float) throws -> AVAudioPCMBuffer = { sample in
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
            pcm.frameLength = 64
            pcm.floatChannelData?[0].update(repeating: sample, count: 64)
            return pcm
        }

        struct ChildHarness {
            let engine: MuesliFaultInjectingAudioEngine
            let streaming: StreamingMicRecorder
        }

        let makeChildRecorder: () -> (MeetingMicRecording, ChildHarness) = {
            let engine = MuesliFaultInjectingAudioEngine()
            var capturedStreaming: StreamingMicRecorder!
            let adapter = RouteAwareMeetingMicRecorder.testing_makeSystemDefaultRecorder(
                directoryName: directory,
                configChangeSettleDelay: notificationBeforeFirstBuffer ? 1.5 : 0,
                makeEngine: { engine },
                configureRecorder: { streaming in
                    if notificationBeforeFirstBuffer {
                        streaming.testing_configChangeSettleScheduler = settleScheduler.schedule
                    }
                    capturedStreaming = streaming
                }
            )
            return (adapter, ChildHarness(engine: engine, streaming: capturedStreaming))
        }

        let (initialRecorder, initialHarness) = makeChildRecorder()
        let healthReplacement = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let replacements = OSAllocatedUnfairLock(initialState: [ChildHarness]())
        let lifecycle = DispatchQueue(label: "test.promoted-config-loop.lifecycle")
        let worker = DispatchQueue(label: "test.promoted-config-loop.worker")
        let cleanup = DispatchQueue(label: "test.promoted-config-loop.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initialRecorder,
            appScopedRecorder: healthReplacement,
            systemDefaultRecorderFactory: {
                let (candidate, harness) = makeChildRecorder()
                replacements.withLock { $0.append(harness) }
                return candidate
            },
            routeSnapshotProvider: { route.snapshot() },
            lifecycleQueue: lifecycle,
            handoffWorkerQueue: worker,
            cleanupQueue: cleanup,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler
        )
        let delivered = OSAllocatedUnfairLock(initialState: [[Int16]]())
        let outcomes = OSAllocatedUnfairLock(initialState: [MeetingMicHandoffOutcome]())
        let failures = OSAllocatedUnfairLock(initialState: [NSError]())
        recorder.onRawPCMSamples = { audio in delivered.withLock { $0.append(audio.samples) } }
        recorder.onHandoffOutcome = { outcome in outcomes.withLock { $0.append(outcome) } }
        recorder.onRecordingFailed = { error in failures.withLock { $0.append(error as NSError) } }

        try recorder.start()
        #expect(initialHarness.engine.isRunning)

        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: initialHarness.engine)
        if notificationBeforeFirstBuffer {
            try await waitUntil { settleScheduler.pendingCount == 1 }
            #expect(settleScheduler.fireNext())
        }

        var expectedFailures = 1
        var expectedPromotions = 0
        for step in 0..<6 {
            try await waitUntil { failures.withLock { $0.count == expectedFailures } }
            try await Task.sleep(for: .milliseconds(5))
            recorder.waitForQuiescence()
            lifecycle.sync {}
            worker.sync {}
            lifecycle.sync {}

            let currentReplacements = replacements.withLock { $0 }
            guard currentReplacements.count > step else {
                break
            }
            let current = currentReplacements[step]
            #expect(current.engine.isRunning)

            if notificationBeforeFirstBuffer {
                // Notification arrives while the replacement is still pending; its
                // first PCM buffer promotes it before the settle debounce expires.
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: current.engine)
                try await waitUntil { settleScheduler.pendingCount == 1 }
            }

            let pcm = try makePCMBuffer(0.25)
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: Double(step + 1)))
            current.streaming.testing_deliverInstalledTapBuffer(pcm, at: time)
            expectedPromotions += 1
            try await waitUntil { outcomes.withLock { $0.count == expectedPromotions } }
            lifecycle.sync {}
            recorder.waitForQuiescence()
            lifecycle.sync {}
            #expect(!recorder.isTerminallyFailedForDebug())

            if notificationBeforeFirstBuffer {
                #expect(settleScheduler.fireNext())
            } else {
                // Notification arrives after the replacement's first PCM buffer promoted it.
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: current.engine)
            }
            expectedFailures += 1
        }

        recorder.waitForQuiescence()
        try await Task.sleep(for: .milliseconds(30))
        lifecycle.sync {}
        worker.sync {}

        let createdCount = replacements.withLock { $0.count }
        #expect(createdCount == 3)
        #expect(outcomes.withLock { $0 } == [.promoted, .promoted, .promoted])
        let recordedFailures = failures.withLock { $0 }
        #expect(recordedFailures.count == 4)
        #expect(recordedFailures.allSatisfy {
            $0.domain == "StreamingMicRecorder" && $0.code == 12
        })
        #expect(recorder.isTerminallyFailedForDebug())

        // Unchanged default-input re-notifications during HAL churn must not bypass the exhausted budget.
        recorder.preferredInputDeviceID = nil
        lifecycle.sync {}
        worker.sync {}
        #expect(replacements.withLock { $0.count } == 3)

        // Existing health/watchdog recovery can now take over on the alternate backend.
        #expect(recorder.requestHealthRecovery(.init(
            reason: "system_audio_active_without_mic_callbacks",
            requiresNonZeroSamples: false
        )) == .initiated)
        worker.sync {}
        lifecycle.sync {}
        #expect(healthReplacement.startCalls == 1)
        healthReplacement.emit([42, 43])
        try await waitUntil { outcomes.withLock { $0.count == 4 } }
        lifecycle.sync {}
        recorder.waitForQuiescence()
        #expect(!recorder.isTerminallyFailedForDebug())
        #expect(recorder.activeRecorderKindForDebug() == .appScoped)
        #expect(delivered.withLock { $0.last } == [42, 43])

        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("configuration-change recovery budget replenishes once the recovery window elapses")
    func configurationChangeRecoveryBudgetReplenishesAfterWindow() throws {
        let clock = MutableTestClock()
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let systemReplacements = OSAllocatedUnfairLock(initialState: [FakeMeetingMicRecorder]())
        let appScopedRecovery = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.config-window.lifecycle")
        let worker = DispatchQueue(label: "test.config-window.worker")
        let cleanup = DispatchQueue(label: "test.config-window.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: appScopedRecovery,
            systemDefaultRecorderFactory: {
                let created = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
                systemReplacements.withLock { $0.append(created) }
                return created
            },
            lifecycleQueue: lifecycle,
            handoffWorkerQueue: worker,
            cleanupQueue: cleanup,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler,
            maxConfigurationChangeHandoffs: 2,
            configurationChangeRecoveryWindow: 30,
            now: { clock.now }
        )
        let configChangeError = NSError(
            domain: StreamingMicRecorder.errorDomain,
            code: StreamingMicRecorder.configurationChangeErrorCode
        )

        try recorder.start()

        // Handoff 1 at t = 0s.
        initial.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        let first = try #require(systemReplacements.withLock { $0.first })
        first.emit([1])
        lifecycle.sync {}; cleanup.sync {}
        #expect(!recorder.isTerminallyFailedForDebug())

        // Handoff 2 at t = 10s.
        clock.advance(by: 10)
        first.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        #expect(systemReplacements.withLock { $0.count } == 2)
        let second = try #require(systemReplacements.withLock { $0.last })
        second.emit([2])
        lifecycle.sync {}; cleanup.sync {}
        #expect(!recorder.isTerminallyFailedForDebug())

        // Failure 3 at t = 20s exhausts the 2-handoff / 30s budget.
        clock.advance(by: 10)
        second.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        #expect(systemReplacements.withLock { $0.count } == 2)
        #expect(recorder.isTerminallyFailedForDebug())

        // Health recovery restores capture on the alternate backend.
        #expect(recorder.requestHealthRecovery(.init(reason: "watchdog", requiresNonZeroSamples: false)) == .initiated)
        worker.sync {}; lifecycle.sync {}
        appScopedRecovery.emit([3])
        lifecycle.sync {}; cleanup.sync {}
        #expect(!recorder.isTerminallyFailedForDebug())

        // At t = 35s, t = 0s aged out (>= 30s) while t = 10s remains active (25s < 30s):
        // exactly one config-change handoff slot is available again.
        clock.advance(by: 15)
        appScopedRecovery.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        #expect(systemReplacements.withLock { $0.count } == 3)
        let third = try #require(systemReplacements.withLock { $0.last })
        third.emit([4])
        lifecycle.sync {}; cleanup.sync {}
        #expect(!recorder.isTerminallyFailedForDebug())

        // At t = 36s, both t = 10s and t = 35s are still within the 30s window, so the cap holds.
        clock.advance(by: 1)
        third.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        #expect(systemReplacements.withLock { $0.count } == 3)
        #expect(recorder.isTerminallyFailedForDebug())

        recorder.cancel()
        recorder.waitForQuiescence()
    }

    @Test("resume after budget exhaustion starts a graph, for the same or a newly chosen microphone",
          arguments: [false, true])
    func resumeAfterExhaustionRecovers(choosesMicrophoneWhilePaused: Bool) throws {
        let initial = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
        let systemReplacements = OSAllocatedUnfairLock(initialState: [FakeMeetingMicRecorder]())
        let chosen = FakeMeetingMicRecorder(kind: .appScopedAudioQueue)
        let lifecycle = DispatchQueue(label: "test.paused-choice.lifecycle")
        let worker = DispatchQueue(label: "test.paused-choice.worker")
        let cleanup = DispatchQueue(label: "test.paused-choice.cleanup")
        let recorder = RouteAwareMeetingMicRecorder(
            systemDefaultRecorder: initial,
            appScopedRecorder: chosen,
            systemDefaultRecorderFactory: {
                let created = FakeMeetingMicRecorder(kind: .systemDefaultStreaming)
                systemReplacements.withLock { $0.append(created) }
                return created
            },
            lifecycleQueue: lifecycle,
            handoffWorkerQueue: worker,
            cleanupQueue: cleanup,
            handoffTimeout: 1,
            handoffTimeoutScheduler: disabledMeetingMicHandoffTimeoutScheduler,
            maxConfigurationChangeHandoffs: 1,
            configurationChangeRecoveryWindow: 30,
            now: { Date(timeIntervalSince1970: 0) }
        )
        let configChangeError = NSError(
            domain: StreamingMicRecorder.errorDomain,
            code: StreamingMicRecorder.configurationChangeErrorCode
        )
        try recorder.start()

        // One handoff is admitted, the next failure exhausts the budget.
        initial.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        let first = try #require(systemReplacements.withLock { $0.first })
        first.emit([1])
        lifecycle.sync {}; cleanup.sync {}
        first.onRecordingFailed?(configChangeError)
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        #expect(recorder.isTerminallyFailedForDebug())
        #expect(chosen.startCalls == 0)

        // An explicit resume must start a graph, whether or not the microphone changed while paused.
        recorder.pause()
        if choosesMicrophoneWhilePaused {
            recorder.preferredInputDeviceID = 77
        }
        lifecycle.sync {}; worker.sync {}
        #expect(chosen.startCalls == 0)
        #expect(systemReplacements.withLock { $0.count } == 1)
        recorder.resume()
        lifecycle.sync {}; worker.sync {}; lifecycle.sync {}
        let replacement: FakeMeetingMicRecorder
        if choosesMicrophoneWhilePaused {
            #expect(chosen.startCalls == 1)
            replacement = chosen
        } else {
            #expect(systemReplacements.withLock { $0.count } == 2)
            replacement = try #require(systemReplacements.withLock { $0.last })
        }
        replacement.emit([9])
        lifecycle.sync {}; cleanup.sync {}
        #expect(!recorder.isTerminallyFailedForDebug())
        #expect(recorder.activeRecorderKindForDebug() == (choosesMicrophoneWhilePaused ? .appScoped : .systemDefault))

        recorder.cancel()
        recorder.waitForQuiescence()
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @escaping () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting for asynchronous recorder state")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private let disabledMeetingMicHandoffTimeoutScheduler: RouteAwareMeetingMicRecorder.HandoffTimeoutScheduler = {
    _, _ in
}

/// A mutable stand-in for the route controller's cached snapshot: only the
/// system default input moves, as when AirPods connect mid-meeting.
private final class DefaultInputRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AudioObjectID?

    init(defaultInputDeviceID: AudioObjectID?) {
        value = defaultInputDeviceID
    }

    var defaultInputDeviceID: AudioObjectID? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    func snapshot() -> MeetingMicRouteDiagnosticsSnapshot {
        MeetingMicRouteDiagnosticsSnapshot(
            outputRouteKind: "speaker-like",
            outputIsAmbiguousBluetooth: false,
            selectedInputDeviceUID: nil,
            selectedInputDeviceResolved: true,
            preferredInputDeviceID: nil,
            preferredInputDeviceName: nil,
            defaultInputDeviceID: defaultInputDeviceID,
            defaultInputDeviceName: nil,
            builtInInputDeviceID: 82,
            systemDefaultInputIsBuiltIn: defaultInputDeviceID == 82
        )
    }
}

private final class ManualMeetingMicHandoffTimeoutScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduledWorkItems: [DispatchWorkItem] = []

    var pendingCount: Int {
        lock.withLock { scheduledWorkItems.count }
    }

    func schedule(_ delay: TimeInterval, _ workItem: DispatchWorkItem) {
        lock.withLock {
            scheduledWorkItems.append(workItem)
        }
    }

    func fireNext() -> Bool {
        let workItem = lock.withLock { () -> DispatchWorkItem? in
            guard !scheduledWorkItems.isEmpty else { return nil }
            return scheduledWorkItems.removeFirst()
        }
        guard let workItem else { return false }
        workItem.perform()
        return true
    }
}

final class FakeMeetingMicRecorder: MeetingMicRecording {
    private static let clock = OSAllocatedUnfairLock(initialState: Int64(1_000))
    var preferredInputDeviceID: AudioObjectID?
    var onRawPCMSamples: ((MicrophoneCaptureAudio) -> Void)?
    func emit(_ samples: [Int16], at frame: Int64? = nil, admitted: Bool = false) {
        let start = frame ?? Self.clock.withLock { value in
            defer { value += Int64(samples.count) }
            return value
        }
        onRawPCMSamples?(MicrophoneCaptureAudio(samples: samples,
            startFrame: start, admitted: admitted))
    }
    var onRecordingFailed: ((Error) -> Void)?
    var onHandoffOutcome: ((MeetingMicHandoffOutcome) -> Void)?

    let kind: MeetingMicRecorderKind
    var prepareCalls = 0
    var startCalls = 0
    var pauseCalls = 0
    var resumeCalls = 0
    var stopCalls = 0
    var cancelCalls = 0
    var startError: Error?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onPrepareStarted: (() -> Void)?
    var prepareGate: DispatchSemaphore?
    var invalidatedForTeardown = false

    init(kind: MeetingMicRecorderKind) {
        self.kind = kind
    }

    func prepare() throws {
        prepareCalls += 1
        onPrepareStarted?()
        prepareGate?.wait()
    }

    func start() throws {
        if invalidatedForTeardown {
            throw NSError(domain: "test", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "invalidated",
            ])
        }
        startCalls += 1
        onStart?()
        if let startError { throw startError }
    }

    func pause() {
        pauseCalls += 1
    }

    func resume() {
        resumeCalls += 1
    }

    func stop() -> URL? {
        stopCalls += 1
        onStop?()
        return nil
    }

    func cancel() {
        cancelCalls += 1
        onCancel?()
    }

    func invalidateForTeardown() {
        invalidatedForTeardown = true
    }

    func currentPower() -> Float {
        -80
    }

    func diagnosticsSnapshot() -> MeetingMicRecorderDiagnosticsSnapshot {
        MeetingMicRecorderDiagnosticsSnapshot(
            recorderKind: kind,
            preferredInputDeviceID: preferredInputDeviceID,
            route: nil
        )
    }
}

private final class LockedLiveObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []
    private var resuming = false
    var values: [Bool] { lock.withLock { storage } }
    var isResuming: Bool {
        get { lock.withLock { resuming } }
        set { lock.withLock { resuming = newValue } }
    }
    func record(_ live: Bool) { lock.withLock { storage.append(live) } }
    func reset() { lock.withLock { storage.removeAll() } }
}

private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSinceReferenceDate: 1_000)) {
        current = start
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}
