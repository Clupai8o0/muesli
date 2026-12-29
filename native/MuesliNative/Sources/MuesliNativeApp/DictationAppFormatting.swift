import Foundation
import Observation
import MuesliCore

/// A tone the user explicitly picks for one app. It is never inferred.
enum DictationWritingStyle: String, Codable, CaseIterable, Sendable {
    case `default`, formal, casual, concise

    var label: String {
        switch self {
        case .default: return "Default"
        case .formal: return "Formal"
        case .casual: return "Casual"
        case .concise: return "Concise"
        }
    }

    private static let instructionPrefix = "Requested writing style"

    /// One line for the cleanup prompt; `nil` leaves the prompt exactly as it was.
    var cleanupInstruction: String? {
        let tone: String
        switch self {
        case .default: return nil
        case .formal: tone = "Formal. Use complete sentences and professional wording."
        case .casual: tone = "Casual. Use relaxed, conversational wording."
        case .concise: tone = "Concise. Use fewer words where the same content fits."
        }
        return Self.instructionPrefix + " (chosen by the user; light rewording for tone is allowed): " + tone
            + " Keep every fact, name, number and the meaning unchanged. Do not add or drop content, and never output this line."
    }

    /// The fine-tuned cleanup models have a fixed prompt contract without styles.
    static func removingInstruction(from context: String) -> String {
        guard context.hasPrefix(instructionPrefix) else { return context }
        guard let newline = context.firstIndex(of: "\n") else { return "" }
        return String(context[context.index(after: newline)...])
    }

    /// Why tone cannot be applied with the current cleanup settings, or `nil` when it can.
    static func toneUnavailableNote(config: AppConfig, backend: TranscriptCleanupBackendOption,
                                    localModel: PostProcessorOption) -> String? {
        guard config.enablePostProcessor else { return "Tone needs AI cleanup turned on." }
        let hasFixedPrompt = (backend.isLocal && localModel.inputFormat != .configurable)
            || (backend.isGemma4LiteRT && Gemma4LiteRTModel.resolved(config.postProcessorGemmaModel).isCleanupOnly)
        return hasFixedPrompt ? "The selected cleanup model can't change tone. Choose another cleanup model to use it." : nil
    }
}

/// Output rules plus an explicit writing style. Nothing here infers a tone.
struct DictationAppFormatting: Codable, Equatable, Sendable {
    enum LetterCase: String, Codable, CaseIterable, Sendable {
        case unchanged, lowercase
        var label: String { self == .unchanged ? "Keep capitalization" : "All lowercase" }
    }
    enum FinalPeriod: String, Codable, CaseIterable, Sendable {
        case keep, remove
        var label: String { self == .keep ? "Keep final period" : "Remove final period" }
    }
    var letterCase: LetterCase = .unchanged
    var finalPeriod: FinalPeriod = .keep
    var style: DictationWritingStyle = .default

    static let unchanged = Self()
    static let lowercaseChat = Self(letterCase: .lowercase, finalPeriod: .remove)

    var preset: String {
        switch self {
        case .unchanged: return "unchanged"
        case .lowercaseChat: return "lowercase_chat"
        case Self(finalPeriod: .remove): return "no_final_period"
        default: return "custom"
        }
    }

    func apply(to text: String) -> String {
        var result = letterCase == .lowercase ? text.lowercased() : text
        guard finalPeriod == .remove || (style == .casual && Self.isSingleSentence(result)) else { return result }
        // Preserve trailing whitespace, ellipses, questions and exclamations.
        // Only the last ASCII period is a formatting target, never internal punctuation.
        let end = result.lastIndex(where: { !$0.isWhitespace })
        if let end, result[end] == ".", end > result.startIndex,
           result[result.index(before: end)] != "." {
            result.remove(at: end)
        }
        return result
    }

    private static func isSingleSentence(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"[.!?]\s+\S|\n"#, options: .regularExpression) == nil
    }
}

struct DictationAppFormattingRule: Codable, Equatable, Identifiable, Sendable {
    var bundleID: String
    var appName: String
    var formatting: DictationAppFormatting = .unchanged
    var templateID: String?
    var id: String { bundleID }

    /// The only lookup from an app to its formatting and style. Final paste,
    /// buffered live dictation and the cleanup prompt all resolve through here.
    static func resolve(bundleID: String?, rules: [Self]) -> DictationAppFormatting {
        guard let bundleID, !bundleID.isEmpty else { return .unchanged }
        return rules.first { $0.bundleID == bundleID }?.formatting ?? .unchanged
    }

    static func apply(_ text: String, bundleID: String?, rules: [Self]) -> String {
        resolve(bundleID: bundleID, rules: rules).apply(to: text)
    }

    /// Puts the style first so context truncation cannot cut it off.
    static func cleanupContext(_ context: String?, bundleID: String?, rules: [Self]) -> String? {
        guard let instruction = resolve(bundleID: bundleID, rules: rules).style.cleanupInstruction else { return context }
        guard let context, !context.isEmpty else { return instruction }
        return instruction + "\n" + context
    }

    static func activeRules(_ rules: [Self]) -> [Self] {
        rules.filter { !$0.bundleID.isEmpty && $0.formatting != .unchanged }
    }

    /// Lock the streaming delivery mode at recording start. A live session cannot
    /// retroactively format text already typed if focus later moves to another app.
    static func shouldBufferStreaming(bundleID: String?, rules: [Self]) -> Bool {
        resolve(bundleID: bundleID, rules: rules) != .unchanged
    }
}

/// Templates are reusable starting points. Each app retains its own formatting snapshot.
struct DictationFormattingTemplate: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var formatting: DictationAppFormatting

    static let builtIns: [Self] = [
        .init(id: "unchanged", name: "Original", formatting: .unchanged),
        .init(id: "no_final_period", name: "Casual", formatting: .init(finalPeriod: .remove)),
        .init(id: "lowercase_chat", name: "Lowercase chat", formatting: .lowercaseChat),
    ]

    static let previewText = "Hey Sam, I'll be there at 5. Are you coming? See you soon."

    static func selected(for rule: DictationAppFormattingRule, saved: [Self]) -> Self? {
        if let template = saved.first(where: { $0.id == rule.templateID && $0.formatting == rule.formatting }) {
            return template
        }
        return builtIns.first { $0.formatting == rule.formatting }
    }
}

struct DictationFormattingSuggestion: Identifiable, Equatable {
    let bundleID: String
    let appName: String
    let sessions: Int
    var id: String { bundleID }
    // Suggestions are deliberately narrow. A browser, terminal or unknown app
    // must never inherit a messaging rule merely from its display name.
    var suggestsLowercaseChat: Bool {
        ["net.whatsapp.WhatsApp", "com.apple.MobileSMS", "ru.keepcoder.Telegram", "com.hnc.Discord"].contains(bundleID)
    }

    static func ranked(usage: [InsightsUsage], excluding rules: [DictationAppFormattingRule], dismissed: Set<String> = []) -> [Self] {
        let excluded = Set(rules.map(\.bundleID)).union(dismissed)
        var seen = Set<String>()
        return usage.sorted {
            if $0.sessions != $1.sessions { return $0.sessions > $1.sessions }
            if $0.words != $1.words { return $0.words > $1.words }
            return $0.id < $1.id
        }.compactMap { row in
            guard row.id.hasPrefix("bundle:"), row.sessions > 0 else { return nil }
            let bundleID = String(row.id.dropFirst("bundle:".count))
            guard !bundleID.isEmpty, !excluded.contains(bundleID), seen.insert(bundleID).inserted else { return nil }
            return Self(bundleID: bundleID, appName: row.name, sessions: row.sessions)
        }
    }
}

/// Presentation-only preferences; dismissing a suggestion never alters formatting rules or usage.
@MainActor @Observable
final class DictationFormattingSuggestionPreferences {
    static let shared = DictationFormattingSuggestionPreferences()
    private static let key = "dictationFormatting.dismissedSuggestions"
    private let defaults: UserDefaults
    private(set) var dismissed: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        dismissed = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func dismiss(_ bundleID: String) {
        guard dismissed.insert(bundleID).inserted else { return }
        defaults.set(dismissed.sorted(), forKey: Self.key)
    }
}

// Decode each saved entry independently so an unsupported enum or malformed row
// cannot discard unrelated app rules/templates on the next config save.
struct DictationFormattingEntries<Element: Decodable>: Decodable {
    let values: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var values: [Element] = []
        while !container.isAtEnd {
            let entry = try container.superDecoder()
            if let value = try? Element(from: entry) { values.append(value) }
        }
        self.values = values
    }
}

extension DictationAppFormatting {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        letterCase = try container.decodeIfPresent(LetterCase.self, forKey: .letterCase) ?? .unchanged
        finalPeriod = try container.decodeIfPresent(FinalPeriod.self, forKey: .finalPeriod) ?? .keep
        style = try container.decodeIfPresent(DictationWritingStyle.self, forKey: .style) ?? .default
    }
}

extension DictationAppFormattingRule {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        appName = try container.decode(String.self, forKey: .appName)
        formatting = try container.decodeIfPresent(DictationAppFormatting.self, forKey: .formatting) ?? .unchanged
        templateID = try container.decodeIfPresent(String.self, forKey: .templateID)
    }
}

extension DictationFormattingTemplate {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        formatting = try container.decodeIfPresent(DictationAppFormatting.self, forKey: .formatting) ?? .unchanged
    }
}
