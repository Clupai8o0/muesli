import SwiftUI
import AVKit
import MuesliCore

struct MeetingMediaView: View {
    let meeting: MeetingRecord
    let controller: MuesliController
    let appState: AppState
    var showsStartControl = true
    @Binding var mode: String
    @Binding var playbackRequest: MeetingPlaybackRequest?
    @State private var selectedID: String?
    @State private var loadedClipID: String?
    @State private var player: AVPlayer?
    @State private var loadError: String?

    private var memory: VisualMemoryController { controller.visualMemory }
    private var clips: [VisualMemoryItem] {
        memory.items.filter { $0.meetingID == meeting.id && $0.kind == .meetingVideo }.sorted { $0.capturedAt < $1.capturedAt }
    }
    private var hasSeparateAudio: Bool {
        meeting.savedRecordingPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }
    private var selected: VisualMemoryItem? { clips.first { $0.id == selectedID } ?? clips.first }
    private var isActive: Bool { controller.activeLiveMeetingRecord()?.id == meeting.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isActive {
                HStack {
                    if memory.recordingMeetingID == meeting.id {
                        Label(memory.pauseState.isPaused ? "Screen paused" : "Recording screen", systemImage: "record.circle")
                            .foregroundStyle(memory.pauseState.isPaused ? Color.secondary : .red)
                        Text(memory.sourceName).lineLimit(1).foregroundStyle(.secondary)
                        Spacer()
                        Button(memory.pauseState.userPaused ? "Resume screen" : "Pause screen") { controller.toggleMeetingScreenPause() }
                            .disabled(memory.isFinalizing || memory.isPreparing || appState.isMeetingRecordingPaused)
                        Button("Stop screen") { controller.stopMeetingScreenRecording() }.disabled(memory.isFinalizing)
                    } else if showsStartControl {
                        Button { controller.startMeetingScreenRecording() } label: { Label("Record Screen…", systemImage: "record.circle") }
                            .disabled(memory.isPreparing || memory.isFinalizing || appState.isMeetingRecordingPaused)
                        Text("Screen capture starts only after confirmation").font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                    }
                }
            }
            if memory.isPreparing || memory.isFinalizing {
                HStack { ProgressView().controlSize(.small); Text(memory.isFinalizing ? "Saving screen recording…" : memory.isAwaitingConfirmation ? "Choose a screen to record…" : "Preparing screen recording…") }
            }
            if memory.messageMeetingID == meeting.id, memory.recordingNeedsScreenPermission {
                Button("Review permissions", action: controller.showPermissionsSettings)
            }
            if memory.messageMeetingID == meeting.id, let message = memory.message {
                HStack { Text(message).font(MuesliTheme.font(.caption)).foregroundStyle(.orange); Spacer(); Button("Dismiss") { memory.message = nil } }
            }
            if !clips.isEmpty && hasSeparateAudio {
                Picker("Media", selection: $mode) {
                    Text("Video").tag("Screen")
                    Text("Audio").tag("Audio")
                }
                .pickerStyle(.segmented).frame(width: 180)
            }
            if mode == "Screen" || !hasSeparateAudio, let selected {
                if clips.count > 1 {
                    Picker("Recording", selection: Binding(get: { selected.id }, set: { selectedID = $0 })) {
                        ForEach(Array(clips.enumerated()), id: \.element.id) { index, clip in
                            Text("Part \(index + 1) · \(clip.capturedAt.formatted(date: .omitted, time: .shortened))").tag(clip.id)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Recording")
                }
                if let player { MeetingVideoPlayerView(player: player).frame(minHeight: 220, idealHeight: 330, maxHeight: 400) }
                if let loadError { Text(loadError).foregroundStyle(.secondary) }
            } else if let path = meeting.savedRecordingPath, FileManager.default.fileExists(atPath: path) {
                MeetingRecordingPlayerView(recordingPath: path, playbackRequest: $playbackRequest)
            }
        }
        .task(id: "\(mode)-\(hasSeparateAudio)-\(selected?.id ?? "none")") {
            player?.pause(); player = nil; loadedClipID = nil; loadError = nil
            guard mode == "Screen" || !hasSeparateAudio, let item = selected, let url = memory.mediaURL(item) else { return }
            guard FileManager.default.fileExists(atPath: url.path) else { loadError = "Screen recording unavailable"; return }
            let loaded = AVPlayer(url: url)
            player = loaded
            loadedClipID = item.id
            while loaded.currentItem?.status == .unknown {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            applyVideoRequest()
        }
        .onChange(of: playbackRequest) { _, request in
            switch request?.destination {
            case .video(let clipID, _)?:
                mode = "Screen"
                selectedID = clipID
                applyVideoRequest()
            case .audio?:
                mode = "Audio"
            case nil:
                break
            }
        }
        .onDisappear { player?.pause(); player = nil; loadedClipID = nil }
        .onChange(of: clips.count) { _, count in if count > 0 && meeting.savedRecordingPath == nil { mode = "Screen" } }
    }

    /// Seeks to a clicked transcript passage once its clip is the loaded one.
    /// Until then the request stays pending and the clip's load task applies it.
    private func applyVideoRequest() {
        guard case .video(let clipID, let offset)? = playbackRequest?.destination,
              let player, loadedClipID == clipID else { return }
        switch player.currentItem?.status {
        case .readyToPlay?:
            playbackRequest = nil
            player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
        case .failed?:
            playbackRequest = nil
            loadError = "Screen recording unavailable"
        default:
            break
        }
    }
}

/// Avoid the system _AVKit_SwiftUI VideoPlayer metadata crash on macOS 26.6.2.
/// AppKit owns the transport controls while SwiftUI only hosts the native view.
struct MeetingVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
