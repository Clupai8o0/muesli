import AppKit
import Foundation
import MuesliCore
import Testing
import TelemetryDeck
@testable import MuesliNativeApp

@Suite("Dictation cancel never loses a take", .serialized)
struct DictationCancelRecoveryTests {
    private static let disabledTelemetry: Void = {
        let config = TelemetryDeck.Config(appID: "00000000-0000-0000-0000-000000000000")
        config.analyticsDisabled = true
        TelemetryDeck.initialize(config: config)
    }()

    @Test("Only explicit cancels abandon a transcription; only long takes are kept")
    func policies() {
        #expect(DictationStartAdmissionPolicy.shouldIgnoreCancel(
            source: .hotkey, ignoresBlockedStartCleanup: true, isCancellingTranscription: true))
        #expect(!DictationStartAdmissionPolicy.shouldIgnoreCancel(
            source: .explicit, ignoresBlockedStartCleanup: true, isCancellingTranscription: true))
        #expect(DictationStartAdmissionPolicy.shouldIgnoreCancel(
            source: .explicit, ignoresBlockedStartCleanup: true, isCancellingTranscription: false))
        #expect(!DictationStartAdmissionPolicy.shouldIgnoreCancel(
            source: .hotkey, ignoresBlockedStartCleanup: false, isCancellingTranscription: false))
        #expect(!DictationCancelRecoveryPolicy.shouldKeep(recordedSeconds: 1.9, isTestMode: false))
        #expect(DictationCancelRecoveryPolicy.shouldKeep(recordedSeconds: 2, isTestMode: false))
        #expect(!DictationCancelRecoveryPolicy.shouldKeep(recordedSeconds: 30, isTestMode: true))
    }

    #if DEBUG
    private struct Fixture {
        let directory: URL
        let store: DictationStore
        let controller: MuesliController
        let recorder: FakeDictationRecorder
        let manager: DictationAudioSessionManager
        let managerQueue: DispatchQueue
        let eventQueue: DispatchQueue

        var recovery: DictationRecoveryStore {
            DictationRecoveryStore(directory: directory.appendingPathComponent("Dictation Recovery", isDirectory: true))
        }

        func flush() async {
            managerQueue.sync {}
            eventQueue.sync {}
            for _ in 0..<5 { await Task.yield() }
        }
    }

    @MainActor
    private func makeFixture(recordedSeconds: TimeInterval) throws -> Fixture {
        _ = NSApplication.shared
        _ = Self.disabledTelemetry
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let configStore = ConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.soundEnabled = false
        config.enableScreenContext = false
        // Voice-note output saves to history without needing paste permissions.
        config.onboardingUseCase = OnboardingUseCase.voiceNotes.rawValue
        configStore.save(config)
        let route = FakeDictationRoute(routeKind: .headphoneLike, preferredInputDeviceID: nil)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore,
            audioDuckingController: FakeDuckingManager(), dictationAudioRoutingController: route,
            downloadedBackendOptions: { [] })
        controller.testingPermissionSnapshot = .init(microphone: true, accessibility: false,
            inputMonitoring: false, systemAudio: false, screenRecording: false)
        controller.testingIndicator.presentsWindows = false
        let recorder = FakeDictationRecorder()
        recorder.stopURL = try WavWriter.writeTemporaryWAV(samples: Array(repeating: 0.25, count: 16_000))
        // Audio began flowing this long before the cancel.
        recorder.onStart = { [weak recorder] in
            recorder?.onFirstCapturedAudioBuffer?(Date(timeIntervalSinceNow: -recordedSeconds))
        }
        let managerQueue = DispatchQueue(label: "cancel-recovery.manager")
        let eventQueue = DispatchQueue(label: "cancel-recovery.events")
        let manager = DictationAudioSessionManager(recorder: recorder, duckingController: FakeDuckingManager(),
            routingController: route, queue: managerQueue, eventQueue: eventQueue)
        let monitor = HotkeyMonitorTests.ManualHotkeyScheduler().makeMonitor()
        controller.testingInstallDictationCapture(manager, meeting: nil, hotkey: monitor)
        return Fixture(directory: directory, store: store, controller: controller, recorder: recorder,
                       manager: manager, managerQueue: managerQueue, eventQueue: eventQueue)
    }

    @MainActor
    private func startRecording(_ fixture: Fixture) async throws {
        fixture.controller.dictationTestCallback = { _ in } // Admission only; cleared before output.
        fixture.controller.testingDictationAction("start")
        await fixture.flush()
        for _ in 0..<200 where fixture.controller.appState.dictationState != .recording {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(fixture.controller.appState.dictationState == .recording)
        fixture.controller.dictationTestCallback = nil
    }

    @MainActor
    private func waitForRecoveries(_ fixture: Fixture, count: Int) async throws -> [FailedDictation] {
        // An unreadable recovery folder (the copy-failure case) lists as empty.
        for _ in 0..<400 {
            let records = (try? fixture.recovery.recordings()) ?? []
            if records.count >= count { return records }
            try await Task.sleep(for: .milliseconds(5))
        }
        return (try? fixture.recovery.recordings()) ?? []
    }

    @Test("Cancelling a long recording keeps it for recovery; a short one is discarded",
          arguments: ["cancel", "hotkey-cancel", "short-cancel", "stop-then-cancel", "copy-fails",
                      "meeting-start", "short-meeting-start"])
    @MainActor
    func cancelWhileRecording(scenario: String) async throws {
        let short = scenario.hasPrefix("short-")
        let recordedSeconds: TimeInterval = short ? 1 : 5
        let fixture = try makeFixture(recordedSeconds: recordedSeconds)
        let originalWAV = try #require(fixture.recorder.stopURL)
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
            try? FileManager.default.removeItem(at: originalWAV)
        }
        var alerts: [String] = []
        let board = NSPasteboard(name: .init("muesli-cancel-recovery-\(UUID())"))
        defer { board.releaseGlobally() }
        fixture.controller.dictationOutputTestHooks = .init(pasteboard: board, presentedAlert: { alerts.append($0) })
        if scenario == "copy-fails" {
            // A file where the recovery folder belongs makes every copy fail.
            try Data().write(to: fixture.recovery.directory)
        }
        try await startRecording(fixture)
        if scenario == "stop-then-cancel" {
            // Cancel after the key is released but before the recorder reports its WAV.
            fixture.eventQueue.suspend()
            fixture.controller.testingDictationAction("stop")
            fixture.managerQueue.sync {}
            fixture.controller.testingDictationAction("cancel")
            #expect(fixture.controller.clearDictationHistory() == nil,
                    "Clear History waits until the cancelled take is kept")
            #expect(alerts.count == 1)
            alerts.removeAll()
            fixture.eventQueue.resume()
        } else if scenario.hasSuffix("meeting-start") {
            // A meeting starting mid-take cuts the dictation short the same way.
            fixture.controller.testingDictationAction("meeting-restart")
        } else {
            fixture.controller.testingDictationAction(scenario == "hotkey-cancel" ? "hotkey-cancel" : "cancel")
        }
        await fixture.flush()
        let kept = !short && scenario != "copy-fails"
        let records = try await waitForRecoveries(fixture, count: kept ? 1 : 0)

        #expect(fixture.controller.appState.dictationState == .idle)
        #expect(!fixture.manager.hasActiveSession)
        #expect(try fixture.store.recentDictations().isEmpty, "A cancel never transcribes or pastes")
        #expect(fixture.recorder.stopCalls == (short ? 0 : 1))
        #expect(fixture.recorder.cancelCalls == (short ? 1 : 0))
        #expect(records.count == (kept ? 1 : 0))
        if kept {
            let record = try #require(records.first)
            #expect(record.failureMessage == DictationCancelRecoveryPolicy.failureMessage)
            #expect(record.durationSeconds >= DictationCancelRecoveryPolicy.minimumRecordedSeconds)
            #expect(try fixture.recovery.validatedAudioURL(for: record).path.hasPrefix(fixture.directory.path))
            for _ in 0..<200 where FileManager.default.fileExists(atPath: originalWAV.path) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!FileManager.default.fileExists(atPath: originalWAV.path),
                    "The temporary WAV is removed once its copy is kept")
        }
        if scenario == "copy-fails" {
            for _ in 0..<200 where alerts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            #expect(alerts.count == 1, "The user is told where the kept original is")
            #expect(FileManager.default.fileExists(atPath: originalWAV.path), "A failed copy keeps the original")
            try? FileManager.default.removeItem(at: fixture.recovery.directory)
        }

        // The next take still completes normally.
        fixture.recorder.stopURL = try WavWriter.writeTemporaryWAV(samples: Array(repeating: 0.25, count: 16_000))
        await fixture.controller.transcriptionCoordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            .init(text: "Next take.", segments: [])
        })
        try await startRecording(fixture)
        fixture.controller.testingDictationAction("stop")
        await fixture.flush()
        for _ in 0..<400 where try fixture.store.recentDictations().isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try fixture.store.recentDictations().map(\.rawText) == ["Next take."])
    }

    @Test("A dictation-key tap while transcribing keeps the take; the cancel button keeps its recording",
          arguments: ["hotkey-cancel", "cancel"])
    @MainActor
    func cancelWhileTranscribing(action: String) async throws {
        let fixture = try makeFixture(recordedSeconds: 5)
        defer {
            try? FileManager.default.removeItem(at: fixture.directory)
            if let url = fixture.recorder.stopURL { try? FileManager.default.removeItem(at: url) }
        }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await fixture.controller.transcriptionCoordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            for await _ in gate.stream { break }
            return .init(text: "Earlier take.", segments: [])
        })
        try await startRecording(fixture)
        fixture.controller.testingDictationAction("stop")
        await fixture.flush()
        for _ in 0..<200 where fixture.controller.appState.dictationState != .transcribing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(fixture.controller.appState.dictationState == .transcribing)

        // A press refused while transcribing is released early: the monitor reports a cancel.
        fixture.controller.testingDictationAction("arm")
        fixture.controller.testingDictationAction(action)
        gate.continuation.yield(())
        gate.continuation.finish()
        for _ in 0..<400 where fixture.controller.appState.dictationState != .idle {
            try await Task.sleep(for: .milliseconds(5))
        }
        let explicit = action == "cancel"
        if !explicit {
            for _ in 0..<400 where try fixture.store.recentDictations().isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let records = try await waitForRecoveries(fixture, count: explicit ? 1 : 0)

        #expect(try fixture.store.recentDictations().map(\.rawText) == (explicit ? [] : ["Earlier take."]))
        #expect(records.count == (explicit ? 1 : 0))
        #expect(records.first?.failureMessage == (explicit ? DictationCancelRecoveryPolicy.failureMessage : nil))
    }
    #endif
}
