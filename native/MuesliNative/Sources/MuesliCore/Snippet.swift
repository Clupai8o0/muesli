import Foundation

/// A spoken cue that expands to fixed text, inserted exactly as the user wrote it.
public struct Snippet: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var cue: String
    public var expansion: String
    public var isEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case cue
        case expansion
        case isEnabled = "is_enabled"
    }

    public init(id: UUID = UUID(), cue: String, expansion: String, isEnabled: Bool = true) {
        self.id = id
        self.cue = cue
        self.expansion = expansion
        self.isEnabled = isEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        cue = try c.decode(String.self, forKey: .cue)
        expansion = try c.decode(String.self, forKey: .expansion)
        isEnabled = (try? c.decode(Bool.self, forKey: .isEnabled)) ?? true
    }
}

/// Why a snippet cannot be saved.
public enum SnippetConflict: Equatable, Sendable {
    case emptyCue
    case emptyExpansion
    case duplicateCue(String)
    case dictionaryEntry(String)

    public var message: String {
        switch self {
        case .emptyCue:
            return "Enter the phrase you will say."
        case .emptyExpansion:
            return "Enter the text to insert."
        case .duplicateCue(let cue):
            return "Another snippet already uses “\(cue)”."
        case .dictionaryEntry(let word):
            return "“\(word)” is already a dictionary entry. Choose a different cue."
        }
    }
}

/// Pure matching and expansion. Run this after every other text transformation,
/// so expansions never reach cleanup, the dictionary or per-app formatting.
public enum SnippetExpander {
    private static let punctuation = ".,!?;:…。，、！？；：।"

    /// Returns the first problem with saving `snippet`, or nil when it is safe.
    public static func conflict(
        for snippet: Snippet,
        among snippets: [Snippet],
        customWords: [CustomWord]
    ) -> SnippetConflict? {
        let key = cueKey(snippet.cue)
        guard !key.isEmpty else { return .emptyCue }
        guard !snippet.expansion.isEmpty else { return .emptyExpansion }
        if let other = snippets.first(where: { $0.id != snippet.id && cueKey($0.cue) == key }) {
            return .duplicateCue(other.cue)
        }
        if let word = customWords.first(where: { cueKey($0.word) == key }) {
            return .dictionaryEntry(word.word)
        }
        return nil
    }

    /// Replaces each enabled cue with its expansion in a single pass, so text
    /// inside an expansion is never expanded again.
    ///
    /// Punctuation the recogniser put right after a cue is dropped when the cue
    /// ends the text, or when the expansion is multi-line or already punctuated.
    /// Otherwise it belongs to the surrounding sentence and stays.
    public static func expand(_ text: String, snippets: [Snippet]) -> String {
        let candidates = snippets
            .filter(\.isEnabled)
            .map { (key: cueKey($0.cue), expansion: $0.expansion) }
            .filter { !$0.key.isEmpty && !$0.expansion.isEmpty }
            .sorted { $0.key.count > $1.key.count }
        guard !text.isEmpty, !candidates.isEmpty else { return text }

        // Longest cue first: regex alternation takes the first branch that fits.
        let cues = candidates.map { "(\(pattern(forKey: $0.key)))" }.joined(separator: "|")
        let source = "(?<![\\p{L}\\p{M}\\p{N}_])(?:\(cues))(?![\\p{L}\\p{M}\\p{N}_]|['’]\\p{L})"
            + "((?:[\(punctuation)]+(?=\\s|\\z))?)"
        guard let regex = try? NSRegularExpression(pattern: source, options: [.caseInsensitive]) else {
            return text
        }

        let original = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: original.length)) {
            guard let index = candidates.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) else {
                continue
            }
            let expansion = candidates[index].expansion
            let end = match.range.location + match.range.length
            result += original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += expansion
            let endsText = original.substring(from: end).allSatisfy(\.isWhitespace)
            let endsItself = expansion.contains(where: \.isNewline)
                || expansion.last.map { punctuation.contains($0) } == true
            if !endsText && !endsItself {
                result += original.substring(with: match.range(at: candidates.count + 1))
            }
            cursor = end
        }
        return result + original.substring(from: cursor)
    }

    /// Case, spacing, hyphens, apostrophe style and outer punctuation do not
    /// distinguish cues, because recognisers vary all of them.
    static func cueKey(_ cue: String) -> String {
        cue.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: punctuation).union(.whitespacesAndNewlines))
            .split(whereSeparator: { $0.isWhitespace || "-‐‑".contains($0) })
            .joined(separator: " ")
    }

    private static func pattern(forKey key: String) -> String {
        key.split(separator: " ")
            .map {
                NSRegularExpression.escapedPattern(for: String($0))
                    .replacingOccurrences(of: "'", with: "['’]")
            }
            .joined(separator: "[\\s\\-‐‑]+")
    }
}
