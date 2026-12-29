import AppKit
import SwiftUI

struct AliasField: View {
    let key: String
    let name: String
    @Environment(AliasStore.self) private var aliases
    @Environment(HotKeyManager.self) private var hotKeys
    @Environment(AppIndex.self) private var appIndex: AppIndex?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    @State private var draft = ""
    @State private var focused = false
    @State private var edit: AliasStore.Edit?

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.menu, style: .continuous)
        let conflict = aliases.conflictingOwner(for: draft, excluding: key)
        let hasConflict = conflict != nil
        let warning = conflict.map(conflictDescription) ?? ""
        HStack(spacing: Theme.Spacing.xs) {
            ZStack(alignment: .leading) {
                if draft.isEmpty {
                    Text("Add Alias")
                        .font(Theme.Typography.keyCap)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                AliasTextField(text: $draft, focused: $focused, onCancel: revert)
                    .focusEffectDisabled()
                    .onChange(of: focused) { _, now in
                        if now {
                            edit = AliasStore.Edit(key: key, original: aliases.alias(for: key))
                        } else {
                            commit()
                        }
                    }
            }
            if hasConflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            if !draft.isEmpty {
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear alias for \(name)")
            }
        }
        .onAppear { draft = aliases.alias(for: key) ?? "" }
        // A backup import replaces the table out from under an unfocused row.
        .onChange(of: aliases.revision) { _, _ in
            if !focused { draft = aliases.alias(for: key) ?? "" }
        }
        // A reused table row hands the field another entry; unsaved text belongs to the old one.
        .onChange(of: key) { _, _ in
            commit()
            focused = false
        }
        .onDisappear { commit() }
        .padding(.horizontal, Theme.Spacing.sm + 1)
        .frame(width: Theme.Size.shortcutRecorder, height: 24)
        .background(style.controlFill, in: shape)
        .overlay(
            shape.strokeBorder(
                hasConflict ? .orange : (focused ? Color.accentColor : style.hairlineColor),
                lineWidth: (focused || hasConflict) ? 1 : style.hairlineWidth))
        .clipShape(shape)
        .help(warning)
        .accessibilityLabel("Alias for \(name)")
        .accessibilityHint(warning)
    }

    private func conflictDescription(_ owner: String) -> String {
        let title = resolvedOwnerName(owner)
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return String(localized: "Alias already used by \(title).")
        }
        return String(localized: "“\(trimmed)” is already assigned to \(title).")
    }

    private func resolvedOwnerName(_ owner: String) -> String {
        if let entry = appIndex?.apps.first(where: { $0.preferenceKey == owner }) {
            return entry.name
        }
        if let command = CommandID(rawValue: owner) {
            return command.name
        }
        if let action = HotKeyAction(entryID: owner) {
            return hotKeys.displayName(of: action)
        }
        let app = hotKeys.displayName(of: .app(bundleID: owner))
        if app != owner { return app }
        let pane = hotKeys.displayName(of: .settingsPane(bundleID: owner))
        if pane != owner { return pane }
        return Self.prettifyOwnerKey(owner)
    }

    private static func prettifyOwnerKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, UUID(uuidString: trimmed) == nil else {
            return String(localized: "another item")
        }
        let tail: String
        if let colon = trimmed.lastIndex(of: ":") {
            let suffix = String(trimmed[trimmed.index(after: colon)...])
            tail = suffix.isEmpty || UUID(uuidString: suffix) != nil
                ? String(trimmed[..<colon])
                : suffix
        } else {
            tail = trimmed
        }
        let segment = tail.split(separator: ".").last.map(String.init) ?? tail
        let readable = segment
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !readable.isEmpty else { return String(localized: "another item") }
        return readable == readable.lowercased() ? readable.localizedCapitalized : readable
    }

    private func commit() {
        if let edit { aliases.commit(draft, editing: edit) }
        edit = nil
        draft = aliases.alias(for: key) ?? ""
    }

    private func revert() {
        edit = nil
        draft = aliases.alias(for: key) ?? ""
        focused = false
    }

    private func clear() {
        aliases.setAlias("", for: key)
        edit = nil
        focused = false
        draft = ""
    }
}

extension AliasField {
    init(entry: AppEntry) {
        self.init(key: entry.preferenceKey, name: entry.name)
    }
}

private struct AliasTextField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let onCancel: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextView {
        let editor = NSTextView()
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.backgroundColor = .clear
        editor.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        editor.textContainerInset = NSSize(width: 0, height: 5.5)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.maximumNumberOfLines = 1
        editor.textContainer?.lineBreakMode = .byTruncatingTail
        editor.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        editor.setAccessibilityRole(.textField)
        return editor
    }

    func updateNSView(_ editor: NSTextView, context: Context) {
        context.coordinator.field = self
        if editor.string != text { editor.string = text }
        editor.isEditable = isEnabled
        editor.isSelectable = isEnabled
        editor.textColor = isEnabled ? .labelColor : .disabledControlTextColor
        if !focused, editor.window?.firstResponder === editor {
            editor.window?.makeFirstResponder(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var field: AliasTextField

        init(_ field: AliasTextField) {
            self.field = field
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            field.text = editor.string
        }

        func textView(
            _ textView: NSTextView, shouldChangeTextIn range: NSRange,
            replacementString: String?
        ) -> Bool {
            guard let replacementString, replacementString.contains(where: \.isNewline) else {
                return true
            }
            textView.insertText(
                String(replacementString.map { $0.isNewline ? " " : $0 }),
                replacementRange: range)
            return false
        }

        func textDidBeginEditing(_ notification: Notification) {
            field.focused = true
        }

        func textDidEndEditing(_ notification: Notification) {
            field.focused = false
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                textView.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.insertTab(_:)):
                textView.window?.recalculateKeyViewLoop()
                textView.window?.selectNextKeyView(textView)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.recalculateKeyViewLoop()
                textView.window?.selectPreviousKeyView(textView)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                field.onCancel()
                textView.window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }
    }
}
