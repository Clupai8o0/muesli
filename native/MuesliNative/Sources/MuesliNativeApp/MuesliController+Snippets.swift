import Foundation
import MuesliCore

@MainActor
extension MuesliController {
    /// Final step of dictation output. Nothing may transform the text after this.
    func expandSnippets(_ text: String) -> String {
        SnippetExpander.expand(text, snippets: config.snippets)
    }

    /// Typed streaming deltas cannot be recalled, so a cue could never be
    /// replaced. Such sessions paste once on stop while any snippet is enabled.
    var snippetsRequireBufferedStreaming: Bool {
        !isDictationTestMode && selectedBackend == .nemotron35Multilingual
            && config.snippets.contains(where: \.isEnabled)
    }

    /// Editors updated by targeted paste reject line breaks, so they fall back
    /// to a normal paste on stop when a multi-line snippet could expand.
    func snippetsPreventLiveUpdates(in bundleID: String?) -> Bool {
        LiveDictationTextTarget.transport(for: bundleID) != .axSelectedText
            && config.snippets.contains { $0.isEnabled && $0.expansion.contains(where: \.isNewline) }
    }

    /// Adds or updates a snippet. Returns the conflict when nothing was saved.
    @discardableResult
    func saveSnippet(_ snippet: Snippet) -> SnippetConflict? {
        if let conflict = SnippetExpander.conflict(
            for: snippet, among: config.snippets, customWords: config.customWords
        ) {
            return conflict
        }
        updateConfig { config in
            if let index = config.snippets.firstIndex(where: { $0.id == snippet.id }) {
                config.snippets[index] = snippet
            } else {
                config.snippets.append(snippet)
            }
        }
        return nil
    }

    func setSnippetEnabled(id: UUID, _ enabled: Bool) {
        updateConfig { config in
            guard let index = config.snippets.firstIndex(where: { $0.id == id }) else { return }
            config.snippets[index].isEnabled = enabled
        }
    }

    func removeSnippet(id: UUID) {
        updateConfig { $0.snippets.removeAll { $0.id == id } }
    }
}
