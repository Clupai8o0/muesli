import AVFoundation
import Darwin
import Foundation
import os

/// Local-only recovery metadata stored beside retained audio until database
/// finalization succeeds. No transcript or meeting title is duplicated here.
struct MeetingRecordingRecoveryReference: Codable {
    let meetingID: Int64
    let startTime: String
    let databasePath: String
    /// Older references omit this field and retain their original behavior.
    var pendingRetentionDecision: Bool? = nil
    var previousRecordingPath: String? = nil
    var supersededRecordingPath: String? = nil
    var isSeparateContinuation: Bool? = nil
    var separateContinuationReported: Bool? = nil

    init(meetingID: Int64, startTime: String, databasePath: String, pendingRetentionDecision: Bool? = nil, previousRecordingPath: String? = nil, isSeparateContinuation: Bool? = nil, supersededRecordingPath: String? = nil) {
        self.meetingID = meetingID
        self.startTime = startTime
        self.databasePath = databasePath
        self.pendingRetentionDecision = pendingRetentionDecision
        self.previousRecordingPath = previousRecordingPath
        self.supersededRecordingPath = supersededRecordingPath
        self.isSeparateContinuation = isSeparateContinuation
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        meetingID = try values.decode(Int64.self, forKey: .meetingID)
        startTime = try values.decode(String.self, forKey: .startTime)
        databasePath = try values.decode(String.self, forKey: .databasePath)
        previousRecordingPath = try values.decodeIfPresent(String.self, forKey: .previousRecordingPath)
        supersededRecordingPath = try values.decodeIfPresent(String.self, forKey: .supersededRecordingPath)
        isSeparateContinuation = try values.decodeIfPresent(Bool.self, forKey: .isSeparateContinuation)
        separateContinuationReported = try values.decodeIfPresent(Bool.self, forKey: .separateContinuationReported)
        if !values.contains(.pendingRetentionDecision) {
            pendingRetentionDecision = nil
        } else if try values.decodeNil(forKey: .pendingRetentionDecision) {
            pendingRetentionDecision = nil
        } else {
            // A malformed optional value must not discard recovery or silently
            // assume the user approved retention; ask for a decision again.
            pendingRetentionDecision = (try? values.decode(Bool.self, forKey: .pendingRetentionDecision)) ?? true
        }
    }

    static let suffix = ".recovery.json"

    static func url(for recording: URL) -> URL {
        URL(fileURLWithPath: recording.path + suffix)
    }

    func write(beside recording: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(for: recording), options: .atomic)
    }
}

enum MeetingRecordingFileFormat: String, CaseIterable, Sendable {
    case m4a
    case wav

    var displayName: String {
        switch self {
        case .m4a:
            return "M4A (AAC, smaller)"
        case .wav:
            return "WAV (lossless)"
        }
    }

    var fileExtension: String {
        switch self {
        case .m4a:
            return "m4a"
        case .wav:
            return "wav"
        }
    }

    static func resolved(_ rawValue: String) -> MeetingRecordingFileFormat {
        MeetingRecordingFileFormat(rawValue: rawValue) ?? .m4a
    }
}

struct MeetingRecordingStopResult {
    let recordingURL: URL?
    let error: Error?
}

final class MeetingRecordingWriter: FeedbackCaptureAudioWriting {
    private final class ExportSessionBox: @unchecked Sendable {
        let session: AVAssetExportSession

        init(_ session: AVAssetExportSession) {
            self.session = session
        }
    }

    private struct State {
        var fileHandle: FileHandle?
        var fileURL: URL?
        var bytesWritten: Int = 0
        var pendingMic: [Int16] = []
        var pendingSystem: [Int16] = []
        var firstFrame: Int64?
        var writeFailure: Error?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let synchronize: (FileHandle) throws -> Void

    init(destination: URL? = nil, synchronize: @escaping (FileHandle) throws -> Void = { try $0.synchronize() }) throws {
        self.synchronize = synchronize
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let fileURL = destination ?? tempDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let fileHandle = FileHandle(forWritingAtPath: fileURL.path) else {
            throw NSError(
                domain: "MeetingRecordingWriter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not open retained meeting recording file for writing."]
            )
        }
        try fileHandle.write(contentsOf: WavWriter.header(dataSize: 0))
        lock.withLock {
            $0 = State(fileHandle: fileHandle, fileURL: fileURL)
        }
    }

    /// Sets sample zero before feedback capture's first microphone block arrives.
    func setMicrophoneOrigin(at frame: Int64) {
        lock.withLock { state in
            guard state.firstFrame == nil, state.bytesWritten == 0 else { return }
            state.firstFrame = frame
        }
    }

    /// Incremental microphone-only path; meeting mixing retains its existing defaults.
    func appendMicrophone(_ samples: [Int16], startFrame: Int64) throws {
        try lock.withLock { state in
            guard let handle = state.fileHandle else { throw ScreenVideoRecorder.error("Narration writer is closed") }
            if let failure = state.writeFailure { throw failure }
            guard !samples.isEmpty else { return }
            if state.firstFrame == nil { state.firstFrame = startFrame }
            let position = startFrame - state.firstFrame!
            let written = Int64(state.bytesWritten / 2)
            let overlap = Int(max(0, written - position))
            guard overlap < samples.count else { return }
            do {
                var gap = max(0, position - written)
                guard gap <= 16_000 * 600 else { throw ScreenVideoRecorder.error("Invalid narration clock gap") }
                while gap > 0 {
                    let count = Int(min(gap, 16_000))
                    try handle.write(contentsOf: Data(count: count * 2))
                    state.bytesWritten += count * 2; gap -= Int64(count)
                }
                let block = Array(samples.dropFirst(overlap))
                try block.withUnsafeBufferPointer { try handle.write(contentsOf: Data(buffer: $0)) }
                state.bytesWritten += block.count * 2
            } catch { state.writeFailure = error; throw error }
        }
    }

    func finishMicrophone() throws -> URL? {
        try lock.withLock { state in
            guard let result = closeFile(state: &state) else { return nil }
            if let failure = result.failure {
                // closeFile resets the handle, but cancel still owns this partial
                // file when concatenation cannot finish it successfully.
                state.fileURL = result.url
                throw failure
            }
            return result.bytes > 0 ? result.url : nil
        }
    }

    func appendMic(_ samples: [Int16]) {
        append(samples, toMic: true)
    }

    func appendSystem(_ samples: [Int16]) {
        append(samples, toMic: false)
    }

    func stopRecording() -> MeetingRecordingStopResult {
        lock.withLock { state in
            writeMixedSamples(state: &state, flushAll: true)
            let result = closeFile(state: &state)
            guard let result else { return MeetingRecordingStopResult(recordingURL: nil, error: nil) }
            if result.bytes == 0 {
                try? FileManager.default.removeItem(at: result.url)
                return MeetingRecordingStopResult(recordingURL: nil, error: result.failure)
            }
            return MeetingRecordingStopResult(recordingURL: result.url, error: result.failure)
        }
    }

    func stop() -> URL? {
        stopRecording().recordingURL
    }

    private func closeFile(state: inout State) -> (url: URL, bytes: Int, failure: Error?)? {
        guard let handle = state.fileHandle, let url = state.fileURL else { return nil }
        defer { state = State() }
        var failure: Error?
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: WavWriter.header(dataSize: UInt32(state.bytesWritten)))
            try synchronize(handle)
        } catch {
            failure = error
        }
        do {
            try handle.close()
        } catch {
            failure = failure ?? error
        }
        return (url, state.bytesWritten, failure ?? state.writeFailure)
    }

    func markPauseBoundary() {
        lock.withLock { state in
            writeMixedSamples(state: &state, flushAll: true)
        }
    }

    func cancel() {
        let tempURL = lock.withLock { state -> URL? in
            state.fileHandle?.closeFile()
            let fileURL = state.fileURL
            state = State()
            return fileURL
        }
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    @concurrent
    static func persistTemporaryRecordingAsync(
        from tempURL: URL,
        meetingTitle: String,
        startedAt: Date,
        supportDirectory: URL,
        fileFormat: MeetingRecordingFileFormat = .m4a,
        appendingTo previousRecordingURL: URL? = nil,
        preservingSource: Bool = false,
        synchronize: @Sendable (URL) throws -> Void = { try MeetingRecordingWriter.synchronizeRecording(at: $0) }
    ) async throws -> URL {
        // A durable continuation may already be compressed. Concatenation's
        // bounded decoder validates both clips without modifying either source.
        if !preservingSource || previousRecordingURL == nil {
            _ = try WavWriter.repairIncrementalWAV(at: tempURL)
            guard let source = try? AVAudioFile(forReading: tempURL),
                  source.length > 0,
                  source.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
                throw NSError(
                    domain: "MeetingRecordingWriter",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Could not validate the retained meeting WAV file."]
                )
            }
        }

        let sourceURL = try previousRecordingURL.map {
            try concatenateRecordings([$0, tempURL])
        } ?? tempURL
        defer {
            if sourceURL != tempURL { try? FileManager.default.removeItem(at: sourceURL) }
        }

        let recordingsDirectory = supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(
            at: recordingsDirectory,
            withIntermediateDirectories: true
        )

        let destinationURL = recordingsDirectory.appendingPathComponent(
            "\(UUID().uuidString)-\(fileNamePrefix(for: startedAt, title: meetingTitle)).\(fileFormat.fileExtension)"
        )
        switch fileFormat {
        case .m4a:
            let temporaryURL = destinationURL.deletingPathExtension().appendingPathExtension("partial.m4a")
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            do {
                try await transcodeWAVToM4AAsync(sourceURL: sourceURL, destinationURL: temporaryURL)
                try synchronize(temporaryURL)
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                throw error
            }
        case .wav:
            try synchronize(sourceURL)
            if preservingSource && sourceURL == tempURL {
                try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            } else {
                try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
            }
        }
        if !preservingSource && (sourceURL != tempURL || fileFormat == .m4a) {
            try? FileManager.default.removeItem(at: tempURL)
        }
        return destinationURL
    }

    /// Do not retire source clips until the replacement has reached the drive.
    static func synchronizeRecording(at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 { return }
        // Network and some external volumes do not implement F_FULLFSYNC; fall back to
        // fsync there, as SQLite does, rather than failing every retained save.
        let fullSyncError = errno
        guard fullSyncError == ENOTSUP || fullSyncError == EINVAL || fullSyncError == ENOTTY,
              fsync(handle.fileDescriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: fullSyncError == ENOTSUP || fullSyncError == EINVAL
                || fullSyncError == ENOTTY ? errno : fullSyncError) ?? .EIO)
        }
    }

    /// Decode WAV or compressed clips one second at a time, resampled to the
    /// writer's 16 kHz mono format, without holding a whole-call buffer in memory.
    /// Uses AVFoundation only so this file stays self-contained.
    private static func concatenateRecordings(_ urls: [URL]) throws -> URL {
        let writer = try MeetingRecordingWriter()
        defer { writer.cancel() }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var frame: Int64 = 0
        for url in urls {
            let file = try AVAudioFile(forReading: url)
            let source = file.processingFormat
            guard file.length > 0,
                  let converter = AVAudioConverter(from: source, to: target),
                  let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(source.sampleRate)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            converter.downmix = true
            let outputCapacity = AVAudioFrameCount(16_000 * 2)
            var inputDone = false
            while true {
                try Task.checkCancellation()
                guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outputCapacity) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                var readError: Error?
                let status = converter.convert(to: output, error: nil) { _, inputStatus in
                    // AVAudioFile throws eofErr rather than returning an empty read.
                    if inputDone || file.framePosition >= file.length {
                        inputDone = true
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    do {
                        try file.read(into: input)
                    } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == -39 {
                        // Compressed files can decode a little short of their stated length.
                        inputDone = true
                        inputStatus.pointee = .endOfStream
                        return nil
                    } catch {
                        readError = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    if input.frameLength == 0 {
                        inputDone = true
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return input
                }
                if let readError { throw readError }
                guard status != .error else { throw CocoaError(.fileReadCorruptFile) }
                let count = Int(output.frameLength)
                if count > 0, let channel = output.int16ChannelData {
                    guard frame + Int64(count) <= Int64(UInt32.max - 36) / 2 else {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    try writer.appendMicrophone(Array(UnsafeBufferPointer(start: channel[0], count: count)),
                                                startFrame: frame)
                    frame += Int64(count)
                }
                if status == .endOfStream { break }
            }
        }
        guard let result = try writer.finishMicrophone() else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private func append(_ samples: [Int16], toMic: Bool) {
        guard !samples.isEmpty else { return }
        lock.withLock { state in
            if toMic {
                state.pendingMic.append(contentsOf: samples)
            } else {
                state.pendingSystem.append(contentsOf: samples)
            }
            writeMixedSamples(state: &state, flushAll: false)
        }
    }

    private func writeMixedSamples(state: inout State, flushAll: Bool) {
        let availableCount = flushAll
            ? max(state.pendingMic.count, state.pendingSystem.count)
            : min(state.pendingMic.count, state.pendingSystem.count)
        guard availableCount > 0 else { return }

        let mixedSamples = Self.mix(
            mic: Array(state.pendingMic.prefix(availableCount)),
            system: Array(state.pendingSystem.prefix(availableCount))
        )
        state.pendingMic.removeFirst(min(availableCount, state.pendingMic.count))
        state.pendingSystem.removeFirst(min(availableCount, state.pendingSystem.count))

        let pcmData = mixedSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        state.fileHandle?.write(pcmData)
        state.bytesWritten += pcmData.count
    }

    private static func fileNamePrefix(for date: Date, title: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let timestamp = formatter.string(from: date)

        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let normalized = title.unicodeScalars.map { allowed.contains($0) ? String($0) : " " }.joined()
        let slug = normalized
            .split(whereSeparator: \.isWhitespace)
            .prefix(6)
            .joined(separator: "-")
            .lowercased()

        return slug.isEmpty ? timestamp : "\(timestamp)-\(slug)"
    }

    private static func mix(mic: [Int16], system: [Int16]) -> [Int16] {
        let maxCount = max(mic.count, system.count)
        var output = [Int16]()
        output.reserveCapacity(maxCount)

        for index in 0..<maxCount {
            let hasMic = index < mic.count
            let hasSystem = index < system.count
            let micValue = hasMic ? Int(mic[index]) : 0
            let systemValue = hasSystem ? Int(system[index]) : 0
            let contributors = (hasMic ? 1 : 0) + (hasSystem ? 1 : 0)
            let averaged = contributors == 0 ? 0 : (micValue + systemValue) / contributors
            output.append(Int16(clamping: averaged))
        }

        return output
    }

    private static func transcodeWAVToM4AAsync(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let exportSession = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw NSError(
                domain: "MeetingRecordingWriter",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not create M4A export session for meeting recording."]
            )
        }

        exportSession.outputURL = destinationURL
        exportSession.outputFileType = .m4a
        let exportSessionBox = ExportSessionBox(exportSession)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exportSessionBox.session.exportAsynchronously {
                guard exportSessionBox.session.status == .completed else {
                    continuation.resume(throwing: exportSessionBox.session.error ?? NSError(
                        domain: "MeetingRecordingWriter",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Could not export meeting recording as M4A."]
                    ))
                    return
                }
                continuation.resume(returning: ())
            }
        }
    }

}
