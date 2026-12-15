import Foundation
import MLX
import MuesliCore
import Testing
@testable import MuesliNativeApp

/// Phase 3 quality runner: replays recorded or synthetic dictation clips through the
/// production dictation path (`transcribeDictation`: ASR, artifact and filler cleanup,
/// optional cleanup model, custom words) and writes one JSONL row per clip and pipeline.
/// Scored against Wispr Flow by `scripts/quality-vs-flow/score.py`.
///
/// Off unless `MUESLI_QUALITY_EVAL_MANIFEST` is set. Other variables:
/// - `MUESLI_QUALITY_EVAL_OUT`: JSONL output path (default: beside the manifest).
/// - `MUESLI_QUALITY_EVAL_PIPELINES`: comma list of `none`, `lite`, `pro-qwen`, `pro-lfm` (default `none,lite`).
/// - `MUESLI_QUALITY_EVAL_BACKEND`: `parakeet-unified` (default) or `parakeet-v3`.
/// - `MUESLI_QUALITY_EVAL_DICTIONARY`: samples.json whose `dictionary` feeds custom words.
/// - `MUESLI_QUALITY_EVAL_DOWNLOAD=1`: fetch missing cleanup models (same files the Models tab installs).
@Suite(.serialized)
struct DictationQualityEvaluationTests {
    struct Clip: Decodable {
        let id: String
        let audio: String
        let voice: String?
    }

    struct Row: Encodable {
        let system = "muesli"
        let config: String
        let sample_id: String
        let voice: String?
        let output: String
        let raw_asr: String?
        let latency_s: Double?
        let audio_s: Double?
        let asr_s: Double?
        let cleanup_s: Double?
        let error: String?
    }

    init() {
        if let path = ProcessInfo.processInfo.environment["MUESLI_MLX_EVAL_METALLIB"] {
            GPU.metallib = URL(fileURLWithPath: path)
        }
    }

    static func cleanupOption(_ name: String) -> PostProcessorOption? {
        switch name {
        case "lite": return .finetunedV4
        case "pro-qwen": return .qwenV12
        case "pro-lfm": return .lfmV12
        default: return nil
        }
    }

    @Test func pipelineNamesResolveToShippedCleanupModels() {
        #expect(Self.cleanupOption("none") == nil)
        #expect(Self.cleanupOption("lite")?.id == PostProcessorOption.defaultOption.id)
        #expect(Self.cleanupOption("pro-qwen")?.id == PostProcessorOption.qwenV12.id)
        #expect(Self.cleanupOption("pro-lfm")?.id == PostProcessorOption.lfmV12.id)
    }

    @Test func replayManifestThroughDictationPipeline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard #available(macOS 15, *), let manifestPath = env["MUESLI_QUALITY_EVAL_MANIFEST"] else { return }
        let manifestURL = URL(fileURLWithPath: manifestPath)
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: manifestURL))
        let outURL = URL(fileURLWithPath: env["MUESLI_QUALITY_EVAL_OUT"]
            ?? manifestURL.deletingLastPathComponent().appendingPathComponent("muesli.jsonl").path)
        let backendName = env["MUESLI_QUALITY_EVAL_BACKEND"] ?? "parakeet-unified"
        let backend: BackendOption = backendName == "parakeet-v3" ? .parakeetMultilingual : .parakeetUnified
        let pipelines = (env["MUESLI_QUALITY_EVAL_PIPELINES"] ?? "none,lite").split(separator: ",").map(String.init)
        let customWords = try Self.customWords(env["MUESLI_QUALITY_EVAL_DICTIONARY"])

        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        defer { try? out.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        for pipeline in pipelines {
            let option = Self.cleanupOption(pipeline)
            if let option, !option.isDownloaded {
                guard env["MUESLI_QUALITY_EVAL_DOWNLOAD"] == "1" else {
                    print("QUALITY skip \(pipeline): \(option.id) not downloaded (set MUESLI_QUALITY_EVAL_DOWNLOAD=1)")
                    continue
                }
                try await Self.download(option)
            }
            let coordinator = TranscriptionCoordinator()
            let config = AppConfig()
            if let option {
                await coordinator.configurePostProcessor(backend: .local, option: option,
                    systemPrompt: config.postProcessorSystemPrompt, config: config)
            }
            let cleanup = option?.isCompatible(with: backend) == true
            try await coordinator.preloadRequired(backend: backend, enablePostProcessor: cleanup, includeMeetingHelpers: false)
            // Warm both models once so every timed clip sees resident weights, as in daily use.
            if let first = clips.first {
                _ = try? await coordinator.transcribeDictation(at: URL(fileURLWithPath: first.audio), backend: backend,
                    enablePostProcessor: cleanup, customWords: customWords)
            }
            let label = "\(backendName)+\(pipeline)" + (customWords.isEmpty ? "" : "+dict")
            var latencies: [Double] = []
            for clip in clips {
                let url = URL(fileURLWithPath: clip.audio)
                let audioSeconds = Self.duration(url)
                let start = ProcessInfo.processInfo.systemUptime
                var row: Row
                do {
                    let result = try await coordinator.transcribeDictation(at: url, backend: backend,
                        enablePostProcessor: cleanup, customWords: customWords)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    latencies.append(elapsed)
                    // With no cleanup model and no dictionary the output is the recogniser text after
                    // deterministic artifact/filler removal: the closest public stand-in for raw ASR.
                    let rawASR: String? = option == nil && customWords.isEmpty ? result.text : nil
                    row = Row(config: label, sample_id: clip.id, voice: clip.voice, output: result.text, raw_asr: rawASR,
                              latency_s: elapsed, audio_s: audioSeconds, asr_s: nil, cleanup_s: nil, error: nil)
                } catch {
                    row = Row(config: label, sample_id: clip.id, voice: clip.voice, output: "", raw_asr: nil,
                              latency_s: nil, audio_s: audioSeconds, asr_s: nil, cleanup_s: nil, error: "\(error)")
                }
                out.write(try encoder.encode(row))
                out.write(Data("\n".utf8))
            }
            let sorted = latencies.sorted()
            if !sorted.isEmpty {
                print("QUALITY \(label) n=\(sorted.count) p50=\(sorted[sorted.count / 2]) max=\(sorted.last!)")
            }
            if let option {
                await coordinator.waitForLocalPostProcessorLoads(modelDirectory: option.cacheDirectory)
            }
        }
        print("QUALITY results -> \(outURL.path)")
    }

    static func customWords(_ path: String?) throws -> [[String: Any]] {
        guard let path else { return [] }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
        return json?["dictionary"] as? [[String: Any]] ?? []
    }

    static func duration(_ url: URL) -> Double? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, url.pathExtension.lowercased() == "wav" else { return nil }
        // 16 kHz mono 16-bit clips from make_tts.py / flow_import.py: 44-byte header.
        return max(0, Double(size.int64Value - 44) / 32_000)
    }

    /// Same install steps as the Models tab, without the UI state.
    static func download(_ option: PostProcessorOption) async throws {
        print("QUALITY downloading \(option.id)")
        if let slot = option.cleanupSlot {
            let release = slot.bundled
            let live = option.cacheDirectory
            let staging = try CleanupModelInstallation.prepareStaging(for: release, liveDirectory: live,
                installed: option.installedRelease)
            try await ModelDownloadCoordinator.shared.download(release.artifact.manifest(id: option.id), to: staging) { _ in }
            try CleanupModelInstallation.commit(release, staging: staging, liveDirectory: live)
        } else {
            let manifest = ModelDownloadManifest(id: option.id, version: "main",
                files: [ModelDownloadFile(relativePath: option.filename, remoteURL: option.downloadURL)], maximumConcurrency: 1)
            try await ModelDownloadCoordinator.shared.download(manifest, to: option.cacheDirectory) { _ in }
        }
    }
}
