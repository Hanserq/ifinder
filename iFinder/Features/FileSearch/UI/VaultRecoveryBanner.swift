import AppKit
import SwiftUI

/// Show the code only during setup. Mark explicitly copied text as sensitive so our own
/// clipboard history ignores it. Never clear a newer pasteboard item.
struct VaultRecoveryBanner: View {
    let code: String
    let onSaved: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var copied = false
    @State private var copyFailed = false
    @State private var revealed = false

    private var isDark: Bool { colorScheme == .dark }
    private var highContrast: Bool { contrast == .increased }
    private var attentionTextColor: Color {
        if isDark {
            return highContrast
                ? Color(red: 1.0, green: 0.78, blue: 0.34)
                : Color(red: 1.0, green: 0.68, blue: 0.24)
        }
        return highContrast
            ? Color(red: 0.52, green: 0.25, blue: 0.0)
            : Color(red: 0.68, green: 0.36, blue: 0.0)
    }
    private var grantedTextColor: Color {
        if isDark {
            return highContrast
                ? Color(red: 0.48, green: 0.94, blue: 0.56)
                : Color(red: 0.36, green: 0.85, blue: 0.45)
        }
        return highContrast
            ? Color(red: 0.04, green: 0.38, blue: 0.14)
            : Color(red: 0.08, green: 0.50, blue: 0.20)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.sm) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.orange.opacity(isDark ? 0.20 : 0.14))
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.orange.opacity(highContrast ? 0.65 : 0.35), lineWidth: 0.5)
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Save your recovery code")
                            .font(.callout.weight(.semibold))
                        Text("Setup required")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(attentionTextColor)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(isDark ? 0.18 : 0.13), in: Capsule())
                    }
                }

                Spacer(minLength: Theme.Spacing.md)

                HStack(spacing: 6) {
                    Button(revealed ? "Hide" : "Reveal") {
                        revealed.toggle()
                    }
                    .accessibilityLabel(revealed ? "Hide recovery code" : "Reveal recovery code")
                    .accessibilityHint("Temporarily shows your recovery code inside this window.")

                    Button(copyButtonTitle) {
                        copyCode()
                    }
                    .accessibilityLabel(copyAccessibilityLabel)
                    .accessibilityHint("Copies the recovery code as concealed text and clears it after one minute.")

                    Button("I Saved It", action: onSaved)
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(!revealed && !copied)
                        .accessibilityLabel("Confirm recovery code saved")
                        .accessibilityHint(
                            revealed || copied
                                ? "Dismisses this reminder after you store the recovery code outside the vault."
                                : "Reveal or copy the recovery code first."
                        )
                }
                .controlSize(.small)
            }

            if revealed {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(verbatim: code)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                        .accessibilityLabel("Recovery code")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isDark ? Color.black.opacity(0.32) : Color.white.opacity(0.75)))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            highContrast
                                ? Color.orange.opacity(0.65)
                                : LauncherGlassStyle.innerHairline(isDark: isDark),
                            lineWidth: highContrast ? 1.0 : 0.5))
            }

            statusLine
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(bannerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange.opacity(highContrast ? 0.65 : (isDark ? 0.28 : 0.24)))
                .frame(height: highContrast ? 1.0 : 0.5)
        }
        .focusSection()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recovery code setup")
        .onDisappear {
            revealed = false
        }
    }

    private var copyButtonTitle: LocalizedStringKey {
        if copyFailed { return "Retry Copy" }
        return copied ? "Copied" : "Copy"
    }

    private var copyAccessibilityLabel: String {
        if copyFailed { return "Retry copying recovery code" }
        return copied ? "Recovery code copied" : "Copy recovery code"
    }

    @ViewBuilder
    private var statusLine: some View {
        if copyFailed {
            Label {
                Text("Couldn’t copy to the clipboard. Try again or reveal the code to save it manually.")
                    .font(.caption)
                    .foregroundStyle(attentionTextColor)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(attentionTextColor)
            }
        } else if copied {
            Label {
                Text("Paste it somewhere safe outside this Mac. The clipboard copy clears after one minute.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(grantedTextColor)
            }
        } else {
            Text("Keep this code outside the vault. You’ll need it if you lose access to your Mac’s Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var bannerBackground: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
                .overlay(Color.orange.opacity(highContrast ? 0.14 : 0.08))
        } else {
            ZStack {
                (isDark
                    ? Color(red: 0.012, green: 0.015, blue: 0.024).opacity(0.32)
                    : Color.white.opacity(0.55))
                Color.orange.opacity(highContrast ? 0.16 : (isDark ? 0.11 : 0.09))
                LinearGradient(
                    colors: [Color.white.opacity(isDark ? 0.045 : 0.14), .clear],
                    startPoint: .top, endPoint: .bottom)
            }
        }
    }

    private func copyCode() {
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(code, forType: .string)
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(type))
        }
        board.clearContents()
        guard board.writeObjects([item]) else {
            copyFailed = true
            return
        }
        copyFailed = false
        copied = true
        let count = board.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        }
    }
}
