import SwiftUI

struct CompactShortcutsSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    private func isCommandEnabled(_ command: CommandID) -> Bool {
        !mainApp.status.hiddenCommands.contains(command)
    }

    private var atLimit: Bool { settings.compactBarCommands.count >= CommandID.compactBarLimit }

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        Section {
            ForEach(settings.compactBarCommands, id: \.self) { command in
                shortcut(command, style: style)
            }
            Menu {
                options(availableCommands) { command in
                    guard settings.compactBarCommands.count < CommandID.compactBarLimit,
                        !settings.compactBarCommands.contains(command)
                    else { return }
                    settings.compactBarCommands.append(command)
                }
            } label: {
                Label {
                    Text("Add Shortcut")
                        .foregroundStyle(atLimit ? .secondary : .primary)
                } icon: {
                    Image(systemName: "plus")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(atLimit ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                        .frame(width: SettingsListMetrics.iconSize, height: SettingsListMetrics.iconSize)
                }
                .labelStyle(.titleAndIcon)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(atLimit)
        } header: {
            SettingsSectionHeader(.generalCompactShortcuts)
                .settingsSectionHeader()
        } footer: {
            if settings.showWidgetsInCompactMode, !settings.widgetLayout.visible.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
                    Image(systemName: "info.circle")
                        .accessibilityHidden(true)
                    Text("Turn off “Show Widgets in Compact Mode” in Widgets to see these shortcuts.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var availableCommands: [CommandID] {
        CommandID.compactBarOptions.filter { !settings.compactBarCommands.contains($0) }
    }

    private func replacements(for command: CommandID) -> [CommandID] {
        CommandID.compactBarOptions.filter { $0 == command || !settings.compactBarCommands.contains($0) }
    }

    private func shortcut(_ command: CommandID, style: SettingsSurfaceStyle) -> some View {
        let trayShape = RoundedRectangle(cornerRadius: Theme.Radius.settingsPill, style: .continuous)
        return HStack(spacing: Theme.Spacing.md) {
            Menu {
                options(replacements(for: command)) { replace(command, with: $0) }
            } label: {
                commandLabel(command)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            if !isCommandEnabled(command) {
                SettingsStatusBadge(title: String(localized: "Off"), tint: .secondary)
            }
            Spacer(minLength: Theme.Spacing.lg)
            HStack(spacing: 0) {
                rowButton("Move Up", systemImage: "chevron.up") { move(command, by: -1) }
                    .disabled(settings.compactBarCommands.first == command)
                Rectangle()
                    .fill(style.hairlineColor)
                    .frame(width: style.hairlineWidth, height: 12)
                    .accessibilityHidden(true)
                rowButton("Move Down", systemImage: "chevron.down") { move(command, by: 1) }
                    .disabled(settings.compactBarCommands.last == command)
            }
            .background(style.controlFill.opacity(style.reduceTransparency ? 1 : 0.7), in: trayShape)
            .overlay(trayShape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
            rowButton("Remove", systemImage: "minus.circle.fill") {
                settings.compactBarCommands.removeAll { $0 == command }
            }
            .foregroundStyle(Theme.Colors.destructive)
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    /// A borderless button hits only its glyph's bounds, and a chevron's is a few points tall.
    private func rowButton(
        _ title: LocalizedStringResource, systemImage: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
            }
            .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
            .contentShape(Rectangle())
        }
        .help(Text(title))
    }

    /// An off feature stays selectable, so its slot is ready the moment the feature turns on.
    @ViewBuilder
    private func options(
        _ commands: [CommandID], select: @escaping (CommandID) -> Void
    ) -> some View {
        let off = commands.filter { !isCommandEnabled($0) }
        ForEach(commands.filter(isCommandEnabled), id: \.self) { command in
            Button {
                select(command)
            } label: {
                commandLabel(command)
            }
        }
        if !off.isEmpty {
            Section("Off") {
                ForEach(off, id: \.self) { command in
                    Button {
                        select(command)
                    } label: {
                        commandLabel(command)
                    }
                }
            }
        }
    }

    private func commandLabel(_ command: CommandID) -> some View {
        Label {
            Text(command.name)
        } icon: {
            SymbolImage(name: command.sfSymbol, size: Theme.Size.settingsRowIcon)
                .environment(\.symbolVariants, .none)
                .foregroundStyle(.secondary)
                .frame(width: SettingsListMetrics.iconSize, height: SettingsListMetrics.iconSize)
        }
        .labelStyle(.titleAndIcon)
    }

    private func replace(_ command: CommandID, with replacement: CommandID) {
        guard let index = settings.compactBarCommands.firstIndex(of: command),
            !settings.compactBarCommands.contains(replacement)
        else { return }
        settings.compactBarCommands[index] = replacement
    }

    private func move(_ command: CommandID, by step: Int) {
        guard let index = settings.compactBarCommands.firstIndex(of: command) else { return }
        let destination = index + step
        guard settings.compactBarCommands.indices.contains(destination) else { return }
        settings.compactBarCommands.swapAt(index, destination)
    }
}
