import Foundation

/// One retained recording placed on the meeting timeline. `start` is seconds from
/// the meeting start, so several clips can leave gaps between them.
struct MeetingPlaybackClip: Equatable {
    let id: String
    let start: TimeInterval
    let duration: TimeInterval
    let isAvailable: Bool
}

enum MeetingPlaybackTarget: Equatable {
    case clip(id: String, offset: TimeInterval)
    case noMedia
}

/// A resolved seek handed to the meeting's existing players, which clear it once applied.
struct MeetingPlaybackRequest: Equatable {
    enum Destination: Equatable {
        case video(clipID: String, offset: TimeInterval)
        case audio(offset: TimeInterval)
    }

    let id = UUID()
    let destination: Destination
}

struct MeetingPassageTimeline: Equatable {
    /// Wall-clock stamps count from the meeting start. Imported and re-transcribed
    /// audio is stamped from 00:00:00, which counts from the start of the file.
    let isElapsed: Bool
    /// Passage id to seconds on the timeline.
    let times: [Int: TimeInterval]
    /// Passages recorded after the first "Resumed" separator.
    let resumedIDs: Set<Int>
    /// First stamped passage of the latest resumed session, if the meeting was resumed.
    let lastSessionStart: TimeInterval?
}

enum MeetingPlaybackTimeline {
    static let day: TimeInterval = 86_400
    /// Stamps are truncated to whole seconds, so a passage can read just before its clip.
    private static let leadTolerance: TimeInterval = 1
    /// Neighbouring passages may be slightly out of order without crossing midnight.
    private static let reorderTolerance: TimeInterval = 300

    static func target(at time: TimeInterval, in clips: [MeetingPlaybackClip]) -> MeetingPlaybackTarget {
        let clip = clips.last { time >= $0.start && time < $0.start + $0.duration }
            ?? clips.first { $0.duration > 0 && time < $0.start && time >= $0.start - leadTolerance }
        guard let clip, clip.isAvailable else { return .noMedia }
        return .clip(id: clip.id, offset: max(0, time - clip.start))
    }

    /// Seconds since midnight for a stored `HH:mm:ss` stamp; nil for anything else.
    static func secondsOfDay(_ stamp: String?) -> TimeInterval? {
        guard let stamp else { return nil }
        let parts = stamp.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Int(parts[0]), (0..<24).contains(hours),
              let minutes = Int(parts[1]), (0..<60).contains(minutes),
              let seconds = Int(parts[2]), (0..<60).contains(seconds) else {
            return nil
        }
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }

    static func passages(
        in messages: [TranscriptChatMessage],
        meetingStart: Date,
        meetingDuration: TimeInterval,
        calendar: Calendar = .current
    ) -> MeetingPassageTimeline {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: meetingStart)
        let startOfMeeting = TimeInterval((parts.hour ?? 0) * 3600 + (parts.minute ?? 0) * 60 + (parts.second ?? 0))
        let firstStamp = messages.lazy.compactMap { secondsOfDay($0.timestamp) }.first ?? startOfMeeting
        let isElapsed = step(from: startOfMeeting, to: firstStamp) > meetingDuration + 60
            && firstStamp <= meetingDuration + 60

        let separator = MeetingResumePolicy.resumeSeparator.trimmingCharacters(in: .whitespacesAndNewlines)
        var times: [Int: TimeInterval] = [:]
        var resumedIDs: Set<Int> = []
        var lastSessionStart: TimeInterval?
        var isResumed = false
        var awaitsSessionStart = false
        var previousStamp = isElapsed ? 0 : startOfMeeting
        var time: TimeInterval = 0

        for message in messages {
            if message.timestamp == nil, message.text == separator {
                isResumed = true
                awaitsSessionStart = true
                continue
            }
            guard let stamp = secondsOfDay(message.timestamp) else { continue }
            time += step(from: previousStamp, to: stamp)
            previousStamp = stamp
            times[message.id] = max(0, time)
            if isResumed { resumedIDs.insert(message.id) }
            if awaitsSessionStart {
                lastSessionStart = max(0, time)
                awaitsSessionStart = false
            }
        }
        return MeetingPassageTimeline(
            isElapsed: isElapsed,
            times: times,
            resumedIDs: resumedIDs,
            lastSessionStart: lastSessionStart
        )
    }

    /// Forward distance between two times of day, wrapping past midnight.
    private static func step(from previous: TimeInterval, to next: TimeInterval) -> TimeInterval {
        let forward = (next - previous + day).truncatingRemainder(dividingBy: day)
        return forward > day - reorderTolerance ? forward - day : forward
    }
}
