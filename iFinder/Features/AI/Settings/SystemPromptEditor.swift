import SwiftUI

/// Blurred once it has content, so opening Settings on a stream cannot spill it; empty opens plain.
struct SystemPromptEditor: View {
    @Binding var text: String

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    @State private var isRevealed: Bool

    init(text: Binding<String>) {
        _text = text
        _isRevealed = State(initialValue: text.wrappedValue.isBlank)
    }

    /// A `TextEditor` keeps caret, keyboard and selection through `.disabled`, so it goes
    private var isEditable: Bool { isEnabled && isRevealed }

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(text.isBlank ? "Nothing added" : "Added to every message")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: Theme.Spacing.lg)
                Button {
                    withAnimation(.easeOut(duration: Theme.Duration.enter)) { isRevealed.toggle() }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isRevealed ? "Hide the prompt" : "Show the prompt")
                .disabled(text.isBlank)
                .accessibilityLabel(isRevealed ? "Hide the system prompt" : "Show the system prompt")
            }
            prompt
                .padding(Theme.Spacing.sm)
                .frame(height: Theme.Size.editorTextHeight)
                .background(style.controlFill, in: shape)
                .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
        }
    }

    @ViewBuilder
    private var prompt: some View {
        if isEditable {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
        } else {
            ScrollView {
                Text(text)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Self.textInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .blur(radius: isRevealed ? 0 : Theme.Blur.redaction)
        }
    }

    /// The text container's line-fragment padding, which is where `TextEditor` starts its own text.
    private static let textInset: CGFloat = 5
}

extension String {
    fileprivate var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
