import AppKit
import SwiftUI

/// What an extension's page starts from, read as it opens.
struct ExtensionPage: Identifiable {
    let item: ExtensionLibrary.Item
    let secrets: [String: String]

    var id: String { item.id }
}

/// One extension's settings: what it uses, its preferences and its switches.
struct ExtensionPageView: View {
    @Environment(\.settingsEditorDismiss) private var dismiss
    let page: ExtensionPage
    let library: ExtensionLibrary
    @Binding var appControl: Permissions.AppControlAccess
    let onUninstall: () -> Void

    @State private var record: ExtensionRecord
    @State private var secrets: [String: String]
    @State private var saving = false
    @State private var failure: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    init(
        page: ExtensionPage, library: ExtensionLibrary, appControl: Binding<Permissions.AppControlAccess>,
        onUninstall: @escaping () -> Void
    ) {
        self.page = page
        self.library = library
        _appControl = appControl
        self.onUninstall = onUninstall
        _record = State(initialValue: page.item.record)
        _secrets = State(initialValue: page.secrets)
    }

    private var manifest: ExtensionManifest { page.item.manifest }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsHairline()
            Form {
                ExtensionAboutSection(item: page.item, notice: page.item.appControlNotice(appControl))
                if !manifest.preferences.isEmpty {
                    ExtensionPreferencesSection(
                        preferences: manifest.preferences, record: $record, secrets: $secrets)
                }
                let commandsWithPreferences = manifest.commands.filter { $0.preferences?.isEmpty == false }
                ForEach(commandsWithPreferences, id: \.name) { command in
                    ExtensionPreferencesSection(
                        preferences: command.preferences ?? [], command: command,
                        record: $record, secrets: $secrets)
                }
                let commandsWithSwitches = manifest.commands.filter {
                    $0.mode == .menuBar || $0.interval != nil
                }
                if !commandsWithSwitches.isEmpty {
                    ExtensionSwitchesSection(commands: commandsWithSwitches, record: $record)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            SettingsHairline()
            footer
        }
        .frame(width: 560, height: 560)
        .settingsEditorPanelSurface()
        .task(id: saving) {
            guard saving else { return }
            await save()
            saving = false
        }
    }

    private var header: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let iconShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(alignment: .top, spacing: Theme.Spacing.lg) {
            EntryIconView(source: page.item.bundle.icon)
                .frame(width: 42, height: 42)
                .clipShape(iconShape)
                .overlay(
                    iconShape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth)
                        .allowsHitTesting(false))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(verbatim: manifest.name)
                    .font(Theme.Typography.panelTitle)
                    .lineLimit(1)
                HStack(spacing: Theme.Spacing.xs) {
                    SettingsStatusBadge(
                        title: "v\(manifest.version)", tint: .secondary, monospaced: true)
                    SettingsStatusBadge(
                        title: page.item.source.title,
                        systemImage: page.item.source.isDeveloper ? "hammer.fill" : "shippingbox.fill",
                        tint: page.item.source.isDeveloper
                            ? ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased)
                            : .secondary)
                    if let category = page.item.primaryCategory {
                        SettingsStatusBadge(title: category, tint: .secondary)
                    }
                }
                Text(verbatim: manifest.description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.dialogInset)
        .padding(.top, Theme.Spacing.dialogInset)
        .padding(.bottom, Theme.Spacing.lg)
    }

    private var footer: some View {
        HStack(spacing: Theme.Spacing.md) {
            Button("Uninstall", role: .destructive) {
                dismiss()
                onUninstall()
            }
            .buttonStyle(.modalAction(.destructive, fillsWidth: false))
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(
                        ExtensionBadgePalette.warning(
                            isDark: scheme == .dark, highContrast: contrast == .increased))
                    .lineLimit(2)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .buttonStyle(.modalAction(.cancel))
                .keyboardShortcut(.cancelAction)
            Button("Save") { saving = true }
                .disabled(saving)
                .buttonStyle(.modalAction(.primary))
                .keyboardShortcut(.defaultAction)
        }
        .padding(Theme.Spacing.dialogInset)
    }

    private func save() async {
        do {
            try await library.save(record, secrets: secrets, for: page.id)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            failure = String(localized: "The settings couldn't be saved.")
        }
    }
}

private struct ExtensionAboutSection: View {
    @Environment(\.settingsEditorDismiss) private var dismiss
    @Environment(SettingsNavigationState.self) private var navigation
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    let item: ExtensionLibrary.Item
    let notice: String?

    private var manifest: ExtensionManifest { item.manifest }
    private var isDark: Bool { scheme == .dark }
    private var highContrast: Bool { contrast == .increased }

    var body: some View {
        Section {
            LabeledContent("Author") { Text(verbatim: manifest.author.name) }
            LabeledContent("Version") {
                Text(verbatim: manifest.version)
                    .font(.body.monospacedDigit())
            }
            LabeledContent {
                SettingsStatusBadge(
                    title: item.source.detailTitle,
                    systemImage: item.source.isDeveloper ? "hammer.fill" : "shippingbox.fill",
                    tint: item.source.isDeveloper
                        ? ExtensionBadgePalette.warning(isDark: isDark, highContrast: highContrast)
                        : .secondary)
            } label: {
                Text(verbatim: "Source")
            }
            if !item.categories.isEmpty {
                LabeledContent {
                    HStack(spacing: Theme.Spacing.xs) {
                        ForEach(item.categories, id: \.self) { category in
                            SettingsStatusBadge(title: category, tint: .secondary)
                        }
                    }
                } label: {
                    Text(verbatim: "Category")
                }
            }
            LabeledContent("Permissions") {
                VStack(alignment: .trailing, spacing: Theme.Spacing.xs) {
                    let targets = manifest.automationTargets ?? []
                    if manifest.permissions.isEmpty && targets.isEmpty {
                        SettingsStatusBadge(title: String(localized: "None"), systemImage: "lock.shield", tint: .secondary)
                    }
                    ForEach(manifest.permissions, id: \.self) { permission in
                        Label(
                            permission.title,
                            systemImage: ExtensionLibrary.Item.symbolName(for: permission)
                        )
                        .font(.callout)
                        .foregroundStyle(
                            permission == .network
                                ? ExtensionBadgePalette.network(isDark: isDark, highContrast: highContrast)
                                : Color.primary)
                    }
                    ForEach(targets, id: \.self) { bundleID in
                        HStack(spacing: Theme.Spacing.xs) {
                            Image(systemName: "gearshape.2")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("Automation for \(bundleID)")
                                .font(.callout.monospaced())
                        }
                    }
                }
            }
            if item.usesNetwork {
                HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                    Image(systemName: "network")
                        .font(.caption)
                        .foregroundStyle(
                            ExtensionBadgePalette.network(isDark: isDark, highContrast: highContrast))
                        .accessibilityHidden(true)
                    Text(
                        verbatim:
                            "This extension declares network access. Requests are made only when its commands run."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, Theme.Spacing.xxs)
            }
            if let notice {
                LabeledContent {
                    Button("Open Permissions Settings") {
                        dismiss()
                        navigation.select(.permissions)
                    }
                } label: {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(
                            ExtensionBadgePalette.warning(isDark: isDark, highContrast: highContrast))
                }
            }
        } header: {
            Text("About")
                .settingsSectionHeader()
        }
    }
}

private struct ExtensionPreferencesSection: View {
    let preferences: [ExtensionManifest.Preference]
    var command: ExtensionManifest.Command?
    @Binding var record: ExtensionRecord
    @Binding var secrets: [String: String]

    var body: some View {
        Section {
            ForEach(preferences, id: \.name) { preference in
                let key = ExtensionRecord.preferenceKey(preference.name, command: command?.name)
                if preference.kind == .checkbox {
                    Toggle(isOn: toggle(for: preference, key: key)) { label(for: preference) }
                } else {
                    LabeledContent {
                        field(for: preference, key: key)
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    } label: {
                        label(for: preference)
                    }
                }
            }
        } header: {
            if let command {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(verbatim: command.title)
                        .settingsSectionHeader()
                    SettingsStatusBadge(title: commandModeLabel(command.mode), tint: .secondary)
                }
            } else {
                Text("Preferences")
                    .settingsSectionHeader()
            }
        }
    }

    private func commandModeLabel(_ mode: ExtensionManifest.Command.Mode) -> String {
        switch mode {
        case .view: "View"
        case .noView: "Action"
        case .menuBar: "Menu Bar"
        }
    }

    private func label(for preference: ExtensionManifest.Preference) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(verbatim: preference.title)
                if preference.kind == .secret {
                    SettingsStatusBadge(title: "Keychain", systemImage: "key.fill", tint: .secondary)
                }
            }
            if let description = preference.description {
                Text(verbatim: description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func toggle(for preference: ExtensionManifest.Preference, key: String) -> Binding<Bool> {
        Binding(
            get: { record.value(of: preference, command: command?.name) == .bool(true) },
            set: { record[isOn: key] = $0 })
    }

    private func secret(_ key: String) -> Binding<String> {
        Binding(get: { secrets[key] ?? "" }, set: { secrets[key] = $0 })
    }

    @ViewBuilder
    private func field(for preference: ExtensionManifest.Preference, key: String) -> some View {
        let required = preference.isRequired ? Text("Required") : nil
        switch preference.kind {
        case .text:
            let prompt =
                if case .text(let value) = preference.defaultValue { Text(verbatim: value) } else { required }
            TextField(preference.title, text: $record[text: key], prompt: prompt)
                .settingsEditorTextField()
        case .secret:
            RevealableSecureField(title: preference.title, text: secret(key), prompt: required)
                .settingsEditorTextField()
        case .dropdown(let options):
            Picker(preference.title, selection: choice(for: preference, key: key)) {
                if preference.defaultValue == nil {
                    if preference.isRequired { Text("Required").tag("") } else { Text("None").tag("") }
                }
                ForEach(options, id: \.self) { Text(verbatim: $0).tag($0) }
            }
        case .application, .file, .folder:
            ExtensionPreferencePicker(preference: preference, record: $record, key: key)
        case .checkbox:
            EmptyView()
        }
    }

    private func choice(for preference: ExtensionManifest.Preference, key: String) -> Binding<String> {
        Binding(
            get: {
                guard case .text(let value) = record.value(of: preference, command: command?.name) else {
                    return ""
                }
                return value
            },
            set: { record[text: key] = $0 })
    }
}

private struct ExtensionPreferencePicker: View {
    let preference: ExtensionManifest.Preference
    @Binding var record: ExtensionRecord
    let key: String

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var picking = false
    @State private var applicationTitle: String?
    @State private var failure = false

    private var isApplication: Bool { preference.kind == .application }
    private var selection: String? { isApplication ? applicationTitle : record[file: key]?.title }
    private var chooseTitle: LocalizedStringResource {
        switch preference.kind {
        case .application: "Choose App…"
        case .folder: "Choose Folder…"
        default: "Choose File…"
        }
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            if let selection {
                Text(verbatim: selection)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Remove", systemImage: "xmark.circle") {
                    if isApplication {
                        record[text: key] = ""
                    } else {
                        record[file: key] = nil
                    }
                    failure = false
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(selection)")
            } else if preference.isRequired {
                Text("Required").foregroundStyle(.secondary)
            }
            if failure {
                Text("The selection couldn’t be saved.")
                    .foregroundStyle(
                        ExtensionBadgePalette.warning(
                            isDark: scheme == .dark, highContrast: contrast == .increased))
            }
            Button(chooseTitle) { picking = true }
                .accessibilityLabel(Text(verbatim: preference.title))
                .accessibilityHint(Text(chooseTitle))
        }
        .disabled(picking)
        .onChange(of: record[text: key], initial: true) { _, id in
            guard isApplication else { return }
            applicationTitle =
                if id.isEmpty {
                    nil
                } else {
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?
                        .deletingPathExtension().lastPathComponent ?? id
                }
        }
        .task(id: picking) {
            guard picking else { return }
            await pick()
            picking = false
        }
    }

    private func pick() async {
        failure = false
        do {
            if isApplication {
                guard let app = try await ExtensionFileAccess.pickApplication() else { return }
                try Task.checkCancellation()
                record[text: key] = app.value
            } else {
                let kind: ExtensionWire.FileKind = preference.kind == .folder ? .folder : .file
                guard let url = try await ExtensionFileAccess.presentPicker(kind, preference.title).first
                else {
                    return
                }
                let bookmark = try await ExtensionFileBookmark.create(for: url, kind: kind)
                try Task.checkCancellation()
                record[file: key] = .init(title: url.lastPathComponent, bookmark: bookmark)
            }
        } catch is CancellationError {
            return
        } catch {
            failure = true
        }
    }
}

private struct ExtensionSwitchesSection: View {
    let commands: [ExtensionManifest.Command]
    @Binding var record: ExtensionRecord

    var body: some View {
        Section {
            // One loop, so a menu bar command's two switches never share an identity.
            ForEach(commands, id: \.name) { command in
                if command.mode == .menuBar {
                    Toggle(
                        "Show \(command.title) in the menu bar", isOn: $record[showsInMenuBar: command.name])
                }
                if command.interval != nil {
                    Toggle(
                        "Refresh \(command.title) in the background",
                        isOn: $record[refreshes: command.name, mode: command.mode]
                    )
                    .disabled(command.mode == .menuBar && !record[showsInMenuBar: command.name])
                }
            }
        } header: {
            Text(verbatim: "Menu Bar & Background")
                .settingsSectionHeader()
        } footer: {
            Text(verbatim: "Background refresh for menu bar commands runs only while shown in the menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
