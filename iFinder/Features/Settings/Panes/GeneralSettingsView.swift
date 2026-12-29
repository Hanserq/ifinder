import SwiftUI

struct GeneralSettingsView: View {
    @Environment(AppCore.self) private var core
    @Environment(MainAppLink.self) private var mainApp
    @Environment(AppSettings.self) private var settings
    @AppStorage("iFinder.motionDetail") private var motionDetail = "balanced"
    @State private var confirmingRankingReset = false
    @State private var inputSources: [InputSourceSwitcher.Option] = []

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                SettingsRow(title: "Show Launcher", anchor: .generalGlobalShortcuts) {
                    ShortcutRecorder(action: .togglePalette)
                }
            } header: {
                SettingsSectionHeader(.generalGlobalShortcuts)
                    .settingsSectionHeader()
            }

            Section {
                Picker(selection: $settings.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.title).tag(language)
                    }
                } label: {
                    SettingsRowTitle(.generalGeneral, "Language")
                }
                Toggle(isOn: $settings.launchAtLogin) {
                    SettingsRowTitle(.generalGeneral, "Launch at login")
                }
                Toggle(isOn: $settings.showInMenuBar) {
                    SettingsRowTitle(.generalGeneral, "Show in menu bar")
                    Text("Shortcuts still work when the menu bar icon is hidden.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $settings.launcherShowsSuggestions) {
                    SettingsRowTitle(.generalGeneral, "Show suggestions")
                    Text("Shows your most-used items when the search field is empty.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker(selection: $settings.popToRootTimeout) {
                    ForEach(PopToRootTimeout.allCases) { timeout in
                        Text(timeout.title).tag(timeout)
                    }
                } label: {
                    SettingsRowTitle(.generalGeneral, "Pop to Root Search")
                    Text("After the launcher closes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker(selection: $settings.escapeKeyBehavior) {
                    ForEach(EscapeKeyBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                } label: {
                    SettingsRowTitle(.generalGeneral, "Escape Key Behavior")
                    Text("When the search field is empty.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // Empty only when TIS fails; one layout still lists, so the row stays put.
                if !inputSources.isEmpty {
                    Picker(selection: $settings.autoSwitchInputSourceID) {
                        Text("None").tag(nil as String?)
                        ForEach(inputSources) { source in
                            Text(source.title).tag(Optional(source.id))
                        }
                    } label: {
                        SettingsRowTitle(.generalGeneral, "Auto-switch input source")
                        Text("While the launcher is open.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent {
                    Button("Show Again") { mainApp.send(.showOnboarding) }
                } label: {
                    SettingsRowTitle(.generalGeneral, "Welcome guide")
                    Text("The steps iFinder showed on first launch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                SettingsSectionHeader(.generalGeneral)
                    .settingsSectionHeader()
            }

            Section {
                Picker(selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                } label: {
                    SettingsRowTitle(.generalAppearance, "Appearance")
                }
                Picker(selection: $settings.iconStyle) {
                    ForEach(IconStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                } label: {
                    SettingsRowTitle(.generalAppearance, "Icon style")
                }
                Toggle(isOn: $settings.animationsEnabled) {
                    SettingsRowTitle(.generalAppearance, "Show animations")
                }
                Picker(selection: $motionDetail) {
                    Text("Minimal").tag("minimal")
                    Text("Balanced").tag("balanced")
                    Text("Playful").tag("playful")
                } label: {
                    SettingsRowTitle(.generalAppearance, "Feedback")
                }
                LauncherGlassControls()
                InterfaceSizeRow()
                WindowModeRow()
                    .background {
                        if !settings.compactMode {
                            Color.clear.settingsAnchor(.generalCompactShortcuts)
                        }
                    }
                Toggle(isOn: $settings.openOnCursorScreen) {
                    SettingsRowTitle(.generalAppearance, "Follow the cursor across displays")
                }
                Toggle(isOn: $settings.paletteDraggable) {
                    SettingsRowTitle(.generalAppearance, "Drag to move the launcher")
                    Text("Move the launcher by dragging the search bar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                SettingsSectionHeader(.generalAppearance)
                    .settingsSectionHeader()
            }

            if settings.compactMode { CompactShortcutsSection() }

            HyperKeySettingsSection()

            Section {
                Picker(selection: $settings.calcNumberStyle) {
                    ForEach(CalcNumberStyle.allCases) { style in
                        let sample = core.regionNumberFormat.format(for: style).localized("1,234,567.89")
                        Text(verbatim: "\(style.title) (\(sample))").tag(style)
                    }
                } label: {
                    SettingsRowTitle(.generalCalculator, "Number format")
                    Text("With a decimal comma, use ; to separate arguments.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                SettingsSectionHeader(.generalCalculator)
                    .settingsSectionHeader()
            }

            Section {
                Picker(selection: $settings.rootSearchSensitivity) {
                    ForEach(SearchSensitivity.allCases) { sensitivity in
                        Text(sensitivity.title).tag(sensitivity)
                    }
                } label: {
                    SettingsRowTitle(.generalSearch, "Search sensitivity")
                    Text("A lower value allows less exact matches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent {
                    Button("Reset…", role: .destructive) {
                        confirmingRankingReset = true
                    }
                    .disabled(mainApp.status.launcherRankingIsEmpty)
                } label: {
                    SettingsRowTitle(.generalSearch, "Learned ranking")
                    Text("Learned privately from the results you pick.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                SettingsSectionHeader(.generalSearch)
                    .settingsSectionHeader()
            }

            AllowedDeepLinksSection()

            SystemHealthSection()
        }
        .settingsFormChrome()
        .settingsScrollTarget(.general)
        .confirmationDialog(
            "Reset learned launcher ranking?",
            isPresented: $confirmingRankingReset,
            titleVisibility: .visible
        ) {
            Button("Reset Ranking", role: .destructive) {
                mainApp.send(.resetLauncherRanking)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("iFinder will relearn your preferred results as you use the launcher.")
        }
        .onAppear(perform: refreshInputSources)
        .onReceive(
            DistributedNotificationCenter.default().publisher(
                for: InputSourceSwitcher.sourcesDidChange)
        ) { _ in
            refreshInputSources()
        }
    }

    private func refreshInputSources() {
        inputSources = core.inputSourceSwitcher.options(selecting: settings.autoSwitchInputSourceID)
    }
}

private struct WindowModeRow: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    private static let preview = CGSize(width: 135, height: 80)

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        SettingsRow(
            title: "Window mode",
            subtitle: String(localized: "Choose how the launcher opens."),
            subtitleLineLimit: 2, alignment: .top, anchor: .generalAppearance
        ) {
            HStack(spacing: Theme.Spacing.md) {
                WindowModeCard(
                    title: String(localized: "Compact"),
                    image: "WindowModeCompact",
                    previewSize: Self.preview,
                    selected: settings.compactMode,
                    style: style
                ) {
                    select(compact: true)
                }
                WindowModeCard(
                    title: String(localized: "Expanded"),
                    image: "WindowModeExpanded",
                    previewSize: Self.preview,
                    selected: !settings.compactMode,
                    style: style
                ) {
                    select(compact: false)
                }
            }
        }
    }

    private func select(compact: Bool) {
        guard settings.compactMode != compact else { return }
        if reduceMotion || !settings.animationsEnabled {
            settings.compactMode = compact
        } else {
            withAnimation(.easeOut(duration: Theme.Duration.settingsTabFade)) {
                settings.compactMode = compact
            }
        }
    }
}

private struct WindowModeCard: View {
    let title: String
    let image: String
    let previewSize: CGSize
    let selected: Bool
    let style: SettingsSurfaceStyle
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.barControl, style: .continuous)
        let borderWidth: CGFloat = selected ? (style.highContrast ? 2.0 : 1.5) : style.hairlineWidth
        let borderColor: Color = selected
            ? Color.accentColor
            : (isHovered ? style.cardStroke : style.hairlineColor)
        Button(action: action) {
            VStack(spacing: Theme.Spacing.xs) {
                Image(image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: previewSize.width, height: previewSize.height)
                    .clipShape(shape)
                    .saturation(selected ? 1 : 0)
                    .opacity(selected ? 1 : (isHovered ? 0.92 : 0.74))
                    .overlay {
                        shape.strokeBorder(borderColor, lineWidth: borderWidth)
                            .allowsHitTesting(false)
                    }
                    .shadow(
                        color: .black.opacity(selected ? (style.isDark ? 0.30 : 0.12) : 0),
                        radius: selected ? 4 : 0, y: selected ? 1.5 : 0)
                Text(title)
                    .font(.caption)
                    .fontWeight(selected ? .semibold : .regular)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(WindowModeButtonStyle())
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct WindowModeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PressedLabel(configuration: configuration)
    }

    private struct PressedLabel: View {
        let configuration: ButtonStyle.Configuration
        @State private var showsPressed = false

        var body: some View {
            configuration.label
                .opacity(showsPressed ? 0.7 : 1)
                .task(id: configuration.isPressed) {
                    if configuration.isPressed {
                        try? await Task.sleep(for: .milliseconds(20))
                        guard !Task.isCancelled else { return }
                        showsPressed = true
                    } else {
                        showsPressed = false
                    }
                }
        }
    }
}

/// Three glyph steps read as a legend; a true-to-scale "Aa" would look identical at 1.1.
private struct InterfaceSizeRow: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    private static let glyph: [InterfaceSize: CGFloat] = [
        .standard: 11, .large: 14, .larger: 17
    ]

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let trayShape = RoundedRectangle(cornerRadius: Theme.Radius.barControl + 2, style: .continuous)
        let trayFill: Color = style.reduceTransparency
            ? Color(nsColor: .controlBackgroundColor)
            : (style.isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.04))
        SettingsRow(
            title: "Interface size",
            subtitle: String(localized: "Resizes the launcher and its panels, but not Settings."),
            anchor: .generalAppearance
        ) {
            HStack(spacing: Theme.Spacing.xxs) {
                ForEach(InterfaceSize.allCases) { size in
                    segment(size)
                }
            }
            .padding(2)
            .background(trayFill, in: trayShape)
            .overlay(trayShape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
        }
    }

    private func segment(_ size: InterfaceSize) -> some View {
        let selected = settings.interfaceSize == size
        return Button {
            guard settings.interfaceSize != size else { return }
            if reduceMotion || !settings.animationsEnabled {
                settings.interfaceSize = size
            } else {
                withAnimation(.easeOut(duration: Theme.Duration.settingsTabFade)) {
                    settings.interfaceSize = size
                }
            }
        } label: {
            Text(verbatim: "Aa")
                .font(.system(size: Self.glyph[size] ?? 13, weight: .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .settingsOptionSegment(isSelected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(size.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(size.title)
    }
}
