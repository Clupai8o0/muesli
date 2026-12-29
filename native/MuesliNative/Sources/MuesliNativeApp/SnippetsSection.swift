import SwiftUI
import MuesliCore

/// Snippet manager shown on the Dictionary screen.
struct SnippetsSection: View {
    let appState: AppState
    let controller: MuesliController

    @State private var draft: Snippet?

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Snippets")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Say a cue while dictating to insert saved text, exactly as written.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
                Spacer()
                Button {
                    draft = Snippet(cue: "", expansion: "")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("Add snippet")
                            .font(MuesliTheme.font(size: 13, weight: .medium))
                    }
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .padding(.vertical, MuesliTheme.spacing8)
                }
                .buttonStyle(.muesli(.secondary))
                .disabled(draft != nil)
            }

            if let draft, !appState.config.snippets.contains(where: { $0.id == draft.id }) {
                editor(for: draft)
            }

            if appState.config.snippets.isEmpty && draft == nil {
                Text("No snippets yet. Try a cue like “my sign off” for an email signature.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            ForEach(appState.config.snippets) { snippet in
                if draft?.id == snippet.id {
                    editor(for: snippet)
                } else {
                    row(for: snippet)
                }
            }
        }
        .padding(MuesliTheme.spacing16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private func editor(for snippet: Snippet) -> some View {
        SnippetEditor(
            snippet: snippet,
            snippets: appState.config.snippets,
            customWords: appState.config.customWords,
            onSave: { edited in
                if controller.saveSnippet(edited) == nil {
                    draft = nil
                }
            },
            onCancel: { draft = nil }
        )
        .id(snippet.id)
    }

    private func row(for snippet: Snippet) -> some View {
        HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(verbatim: snippet.cue)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(verbatim: snippet.expansion)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .lineLimit(6)
            }
            .opacity(snippet.isEnabled ? 1 : 0.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(
                "Enable \(snippet.cue)",
                isOn: Binding(
                    get: { snippet.isEnabled },
                    set: { controller.setSnippetEnabled(id: snippet.id, $0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(MuesliTheme.toggleAccent)
            DictionaryIconButton(
                systemName: "pencil",
                label: "Edit snippet",
                tint: MuesliTheme.textSecondary,
                isDisabled: draft != nil
            ) {
                draft = snippet
            }
            DictionaryIconButton(
                systemName: "trash",
                label: "Delete snippet",
                tint: MuesliTheme.recording,
                weight: .regular
            ) {
                controller.removeSnippet(id: snippet.id)
            }
        }
    }
}

private struct SnippetEditor: View {
    let snippet: Snippet
    let snippets: [Snippet]
    let customWords: [CustomWord]
    let onSave: (Snippet) -> Void
    let onCancel: () -> Void

    @State private var cue: String
    @State private var expansion: String

    init(
        snippet: Snippet,
        snippets: [Snippet],
        customWords: [CustomWord],
        onSave: @escaping (Snippet) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.snippet = snippet
        self.snippets = snippets
        self.customWords = customWords
        self.onSave = onSave
        self.onCancel = onCancel
        _cue = State(initialValue: snippet.cue)
        _expansion = State(initialValue: snippet.expansion)
    }

    /// The expansion is deliberately not trimmed: it is inserted verbatim.
    private var edited: Snippet {
        Snippet(
            id: snippet.id,
            cue: cue.trimmingCharacters(in: .whitespacesAndNewlines),
            expansion: expansion,
            isEnabled: snippet.isEnabled
        )
    }

    private var conflict: SnippetConflict? {
        SnippetExpander.conflict(for: edited, among: snippets, customWords: customWords)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            TextField("When I say", text: $cue)
                .textFieldStyle(.roundedBorder)

            fieldLabel("Insert")
            TextEditor(text: $expansion)
                .font(MuesliTheme.body())
                .scrollContentBackground(.hidden)
                .padding(MuesliTheme.spacing8)
                .frame(minHeight: 90, maxHeight: 180)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .accessibilityLabel("Text to insert")

            if !expansion.isEmpty {
                fieldLabel("Preview")
                Text(verbatim: expansion)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Preview: \(expansion)")
            }

            HStack(spacing: MuesliTheme.spacing8) {
                if let conflict {
                    Text(conflict.message)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.warningText)
                }
                Spacer()
                DictionaryIconButton(
                    systemName: "checkmark",
                    label: "Save snippet",
                    tint: conflict == nil ? MuesliTheme.accent : MuesliTheme.textTertiary,
                    isDisabled: conflict != nil
                ) {
                    onSave(edited)
                }
                DictionaryIconButton(
                    systemName: "xmark",
                    label: "Cancel",
                    tint: MuesliTheme.textTertiary,
                    action: onCancel
                )
            }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textTertiary)
    }
}
