import SwiftUI

struct MoodModesSection: View {
    let service: MoodModeService
    @State private var editorTarget: EditorTarget?
    @State private var confirmingDiscardRestore = false

    private enum EditorTarget: Identifiable {
        case create
        case edit(MoodMode)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let mode): mode.id.uuidString
            }
        }
    }

    var body: some View {
        Section {
            cycleShortcutRow
            statusRow

            ForEach(service.modes) { mode in
                modeRow(mode)
            }

            if let error = service.lastError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            HStack(spacing: Theme.Spacing.sm) {
                SettingsSectionHeader(.systemActionsMoodModes)
                    .settingsSectionHeader()
                statusBadge
            }
        } footer: {
            Text("Type mood in the launcher to choose a mode. Type mood off to restore the previous settings.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .sheet(item: $editorTarget) { target in
            switch target {
            case .create:
                MoodModeEditorSheet(
                    mode: MoodMode(
                        name: "",
                        symbol: "sparkles",
                        tint: .indigo,
                        distractionAction: .hide,
                        isBuiltIn: false),
                    isNew: true,
                    onSave: { service.addMode($0) },
                    onDelete: nil)
            case .edit(let existing):
                MoodModeEditorSheet(
                    mode: existing,
                    isNew: false,
                    onSave: { service.updateMode($0) },
                    onDelete: existing.isBuiltIn ? nil : { service.deleteMode(id: existing.id) })
            }
        }
        .confirmationDialog(
            "Discard restore state?",
            isPresented: $confirmingDiscardRestore,
            titleVisibility: .visible
        ) {
            Button("Discard Restore State", role: .destructive) {
                service.discardRestoreState()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("iFinder will forget the saved pre-mode settings without changing your current system settings.")
        }
    }

    private var statusBadge: some View {
        Group {
            if let active = service.activeMode {
                SettingsStatusBadge(
                    title: String(localized: "Active: \(active.name)"),
                    systemImage: active.symbol,
                    tint: .accentColor)
            } else if service.canRestore {
                SettingsStatusBadge(
                    title: String(localized: "Restorable"),
                    systemImage: "arrow.uturn.backward",
                    tint: .orange)
            } else {
                SettingsStatusBadge(
                    title: String(localized: "Normal"),
                    systemImage: "shield",
                    tint: .secondary)
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Button {
                editorTarget = .create
            } label: {
                Label("Add Mood", systemImage: "plus")
            }

            if service.canRestore {
                Button {
                    Task { await service.restore() }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(service.isTransitioning)

                Button("Discard Restore State", role: .destructive) {
                    confirmingDiscardRestore = true
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(service.isTransitioning)
            }

            Spacer(minLength: Theme.Spacing.sm)

            Button("Reset Defaults") {
                service.resetDefaults()
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .font(.caption)
            .disabled(service.isTransitioning)
        }
    }

    private var cycleShortcutRow: some View {
        SettingsRow(
            title: "Switch Mood Shortcut",
            subtitle: String(localized: "Cycles Focus → Present → Chill → Off (supports Hyper Key)."),
            anchor: .systemActionsMoodModes
        ) {
            SettingsSymbolTile(symbol: "arrow.triangle.2.circlepath", tint: .indigo)
        } trailing: {
            ShortcutRecorder(action: .command(.cycleMoodMode))
        }
    }

    private func modeRow(_ mode: MoodMode) -> some View {
        let isActive = mode.id == service.activeOrNeutralID
        return HStack(spacing: Theme.Spacing.md) {
            SettingsSymbolTile(symbol: mode.symbol, tint: mode.tint)

            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(mode.name)
                        .lineLimit(1)
                    if isActive {
                        SettingsStatusBadge(
                            title: mode.isNeutral ? String(localized: "Normal") : String(localized: "Active"),
                            systemImage: "checkmark",
                            tint: mode.isNeutral ? .secondary : .accentColor)
                    }
                }
                Text(mode.summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: Theme.Spacing.sm)

            ShortcutRecorder(action: .moodMode(id: mode.id), isQuiet: true)

            if !mode.isNeutral {
                Button {
                    editorTarget = .edit(mode)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                }
                .buttonStyle(.plain)
                .help("Edit \(mode.name)")
                .accessibilityLabel("Edit \(mode.name)")
            }

            if mode.isNeutral {
                Button("Use") {
                    Task { await service.restore() }
                }
                .disabled(service.isTransitioning || isActive)
            } else if isActive {
                Button("Restore") {
                    Task { await service.restore() }
                }
                .disabled(service.isTransitioning)
            } else {
                Button("Activate") {
                    Task { await service.activate(modeID: mode.id) }
                }
                .disabled(service.isTransitioning)
            }
        }
    }
}

private struct MoodModeEditorSheet: View {
    private enum TriState: String, CaseIterable, Identifiable {
        case unchanged
        case on
        case off

        var id: String { rawValue }

        init(_ value: Bool?) {
            switch value {
            case nil: self = .unchanged
            case true?: self = .on
            case false?: self = .off
            }
        }

        var boolValue: Bool? {
            switch self {
            case .unchanged: nil
            case .on: true
            case .off: false
            }
        }
    }

    private enum KeepAwakeChoice: Hashable {
        case unchanged
        case stop
        case minutes(Int)
        case custom
    }

    private static let suggestedSymbols: [String] = [
        "brain.head.profile",
        "rectangle.on.rectangle.slash",
        "cup.and.saucer",
        "shield.fill",
        "moon.stars.fill",
        "sparkles",
        "lock.fill",
        "video.slash.fill",
        "mic.slash.fill",
        "laptopcomputer"
    ]

    @Environment(\.dismiss) private var dismiss

    private let originalID: UUID
    private let isBuiltIn: Bool
    private let isNew: Bool
    private let onSave: (MoodMode) -> Void
    private let onDelete: (() -> Void)?

    @State private var name: String
    @State private var symbol: String
    @State private var tintRaw: String
    @State private var desktopState: TriState
    @State private var appearance: MoodAppearance
    @State private var micState: TriState
    @State private var keepAwakeChoice: KeepAwakeChoice
    @State private var customKeepAwakeMinutes: Int
    @State private var lockPrivateVault: Bool
    @State private var distractionAction: MoodDistractionAction
    @State private var distractionBundleIDs: [String]
    @State private var newBundleID = ""
    @State private var focusShortcutName: String

    init(
        mode: MoodMode,
        isNew: Bool,
        onSave: @escaping (MoodMode) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.originalID = mode.id
        self.isBuiltIn = mode.isBuiltIn
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete

        _name = State(initialValue: mode.name)
        _symbol = State(initialValue: mode.symbol)
        _tintRaw = State(initialValue: mode.tintRaw)
        _desktopState = State(initialValue: TriState(mode.hideDesktopIcons))
        _appearance = State(initialValue: mode.appearance)
        _micState = State(initialValue: TriState(mode.muteMicrophone))
        _lockPrivateVault = State(initialValue: mode.lockPrivateVault)
        _distractionAction = State(initialValue: mode.distractionAction)
        _distractionBundleIDs = State(initialValue: mode.distractionBundleIDs)
        _focusShortcutName = State(initialValue: mode.focusShortcutName ?? "")

        switch mode.keepAwakeMinutes {
        case nil:
            _keepAwakeChoice = State(initialValue: .unchanged)
            _customKeepAwakeMinutes = State(initialValue: 45)
        case 0?:
            _keepAwakeChoice = State(initialValue: .stop)
            _customKeepAwakeMinutes = State(initialValue: 45)
        case 30?:
            _keepAwakeChoice = State(initialValue: .minutes(30))
            _customKeepAwakeMinutes = State(initialValue: 30)
        case 60?:
            _keepAwakeChoice = State(initialValue: .minutes(60))
            _customKeepAwakeMinutes = State(initialValue: 60)
        case 120?:
            _keepAwakeChoice = State(initialValue: .minutes(120))
            _customKeepAwakeMinutes = State(initialValue: 120)
        case let value?:
            _keepAwakeChoice = State(initialValue: .custom)
            _customKeepAwakeMinutes = State(initialValue: max(1, value))
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && MoodMode.isValidShortcutInput(focusShortcutName)
    }

    private var resolvedKeepAwakeMinutes: Int? {
        switch keepAwakeChoice {
        case .unchanged: nil
        case .stop: 0
        case .minutes(let value): value
        case .custom: max(1, customKeepAwakeMinutes)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsEditorHeader(
                title: isNew
                    ? LocalizedStringResource("New Mood Mode")
                    : LocalizedStringResource("Edit Mood Mode"),
                subtitle: LocalizedStringResource(
                    "Only changed settings are captured and restored when you exit this mode.")
            )
            .padding(.horizontal, Theme.Spacing.xxl)
            .padding(.top, Theme.Spacing.xl)
            .padding(.bottom, Theme.Spacing.md)

            Form {
                Section {
                    SettingsEditorField("Name") {
                        TextField("", text: $name, prompt: Text("e.g. Deep Work"))
                            .settingsEditorTextField()
                    }

                    SettingsEditorField("Icon") {
                        HStack(spacing: Theme.Spacing.sm) {
                            IconTile(
                                symbol: symbol.isEmpty ? "sparkles" : symbol,
                                tint: MoodMode.iconTint(for: tintRaw))
                                .frame(width: 28, height: 28)
                            Menu {
                                ForEach(Self.suggestedSymbols, id: \.self) { candidate in
                                    Button {
                                        symbol = candidate
                                    } label: {
                                        Label(candidate, systemImage: candidate)
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()

                            TextField("", text: $symbol, prompt: Text("SF Symbol"))
                                .settingsEditorTextField()
                        }
                    }

                    SettingsEditorField("Tint") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Theme.Spacing.xs) {
                                ForEach(MoodMode.selectableTints, id: \.raw) { option in
                                    Button {
                                        tintRaw = option.raw
                                    } label: {
                                        IconTile(symbol: symbol.isEmpty ? "sparkles" : symbol, tint: option.tint)
                                            .frame(width: 22, height: 22)
                                            .overlay {
                                                if tintRaw.lowercased() == option.raw {
                                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                        .strokeBorder(Color.primary, lineWidth: 1.5)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .help(option.label)
                                    .accessibilityLabel(option.label)
                                }
                            }
                        }
                    }
                }

                Section {
                    Picker("Desktop Icons", selection: $desktopState) {
                        Text("Unchanged").tag(TriState.unchanged)
                        Text("Hide").tag(TriState.on)
                        Text("Show").tag(TriState.off)
                    }
                    .pickerStyle(.segmented)

                    Picker("Appearance", selection: $appearance) {
                        ForEach(MoodAppearance.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Microphone", selection: $micState) {
                        Text("Unchanged").tag(TriState.unchanged)
                        Text("Mute").tag(TriState.on)
                        Text("Unmute").tag(TriState.off)
                    }
                    .pickerStyle(.segmented)

                    Picker("Keep Awake", selection: $keepAwakeChoice) {
                        Text("Unchanged").tag(KeepAwakeChoice.unchanged)
                        Text("Off (0 min)").tag(KeepAwakeChoice.stop)
                        Text("30 min").tag(KeepAwakeChoice.minutes(30))
                        Text("60 min").tag(KeepAwakeChoice.minutes(60))
                        Text("120 min").tag(KeepAwakeChoice.minutes(120))
                        Text("Custom…").tag(KeepAwakeChoice.custom)
                    }

                    if case .custom = keepAwakeChoice {
                        Stepper(
                            "Duration: \(customKeepAwakeMinutes) min",
                            value: $customKeepAwakeMinutes,
                            in: 5...480,
                            step: 5)
                    }

                    Toggle("Lock Private Vault on activation", isOn: $lockPrivateVault)
                } header: {
                    Text("Environment & Privacy")
                        .settingsSectionHeader()
                }

                Section {
                    Picker("Distraction Action", selection: $distractionAction) {
                        ForEach(MoodDistractionAction.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)

                    if distractionAction == .quit {
                        Text(
                            "Quit sends a standard terminate request. Protected system apps and iFinder are always skipped."
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: Theme.Spacing.sm) {
                        TextField(
                            "",
                            text: $newBundleID,
                            prompt: Text("com.discord.Discord"))
                            .settingsEditorTextField()
                            .onSubmit(appendBundleID)

                        Button("Add", action: appendBundleID)
                            .disabled(newBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if distractionBundleIDs.isEmpty {
                        Text("No distraction bundle IDs added yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(distractionBundleIDs, id: \.self) { bundleID in
                            HStack(spacing: Theme.Spacing.sm) {
                                Text(bundleID)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if MoodMode.isProtectedBundleID(bundleID) {
                                    SettingsStatusBadge(
                                        title: String(localized: "Protected"),
                                        systemImage: "shield.fill",
                                        tint: .orange)
                                }
                                Spacer(minLength: Theme.Spacing.sm)
                                Button {
                                    distractionBundleIDs.removeAll { $0 == bundleID }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(bundleID)")
                            }
                        }
                    }
                } header: {
                    Text("Distraction Apps")
                        .settingsSectionHeader()
                }

                Section {
                    SettingsEditorField("Focus Shortcut") {
                        TextField(
                            "",
                            text: $focusShortcutName,
                            prompt: Text("Optional Apple Shortcut name"))
                            .settingsEditorTextField()
                    }
                    if !MoodMode.isValidShortcutInput(focusShortcutName) {
                        Text(
                            "Shortcut names cannot start with '-' or contain control characters, and must be 128 characters or fewer."
                        )
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(
                            "Optional: runs an Apple Shortcut via /usr/bin/shortcuts to toggle macOS Focus or Do Not Disturb."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("macOS Focus / Do Not Disturb")
                        .settingsSectionHeader()
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            SettingsHairline()

            HStack(spacing: Theme.Spacing.sm) {
                if let onDelete {
                    Button("Delete", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    saveAndDismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(.horizontal, Theme.Spacing.xxl)
            .padding(.vertical, Theme.Spacing.lg)
        }
        .frame(width: Theme.Size.editorSheetWidth, height: 640)
        .background(SettingsDetailBackdrop())
    }

    private func appendBundleID() {
        let trimmed = newBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        distractionBundleIDs = MoodMode.sanitizedBundleIDs(distractionBundleIDs + [trimmed])
        newBundleID = ""
    }

    private func saveAndDismiss() {
        let mode = MoodMode(
            id: originalID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            symbol: symbol.trimmingCharacters(in: .whitespacesAndNewlines),
            tint: MoodMode.iconTint(for: tintRaw),
            hideDesktopIcons: desktopState.boolValue,
            appearance: appearance,
            muteMicrophone: micState.boolValue,
            keepAwakeMinutes: resolvedKeepAwakeMinutes,
            lockPrivateVault: lockPrivateVault,
            distractionAction: distractionAction,
            distractionBundleIDs: distractionBundleIDs,
            focusShortcutName: focusShortcutName,
            isBuiltIn: isBuiltIn)
        onSave(mode)
        dismiss()
    }
}
