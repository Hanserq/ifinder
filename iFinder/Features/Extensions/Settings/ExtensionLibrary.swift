import Foundation
import SwiftUI

/// WCAG-tuned badge and status tints matching `PermissionsSettingsView` across dark/light/high-contrast.
enum ExtensionBadgePalette {
    static func success(isDark: Bool, highContrast: Bool) -> Color {
        if isDark {
            return highContrast
                ? Color(red: 0.48, green: 0.94, blue: 0.56)
                : Color(red: 0.36, green: 0.85, blue: 0.45)
        }
        return highContrast
            ? Color(red: 0.04, green: 0.38, blue: 0.14)
            : Color(red: 0.08, green: 0.50, blue: 0.20)
    }

    static func warning(isDark: Bool, highContrast: Bool) -> Color {
        if isDark {
            return highContrast
                ? Color(red: 1.0, green: 0.78, blue: 0.34)
                : Color(red: 1.0, green: 0.68, blue: 0.24)
        }
        return highContrast
            ? Color(red: 0.52, green: 0.25, blue: 0.0)
            : Color(red: 0.68, green: 0.36, blue: 0.0)
    }

    static func network(isDark: Bool, highContrast: Bool) -> Color {
        if isDark {
            return highContrast
                ? Color(red: 0.54, green: 0.88, blue: 1.0)
                : Color(red: 0.38, green: 0.82, blue: 1.0)
        }
        return highContrast
            ? Color(red: 0.0, green: 0.32, blue: 0.50)
            : Color(red: 0.0, green: 0.42, blue: 0.62)
    }
}

/// The installed extensions as Settings shows them, and the changes it asks of the main app.
@MainActor
struct ExtensionLibrary {
    struct Item: Identifiable {
        enum Source: Equatable, Sendable {
            case store
            #if DEBUG
                case developer
            #endif

            var title: String {
                switch self {
                case .store: "Store"
                #if DEBUG
                    case .developer: "Local Dev"
                #endif
                }
            }

            var detailTitle: String {
                switch self {
                case .store: "Store Bundle"
                #if DEBUG
                    case .developer: "Local Developer Bundle (unverified)"
                #endif
                }
            }

            var isDeveloper: Bool {
                #if DEBUG
                    self == .developer
                #else
                    false
                #endif
            }
        }

        struct PermissionBadge: Identifiable, Equatable, Sendable {
            enum Tone: Equatable, Sendable {
                case neutral
                case network
                case sensitive
            }

            let id: String
            let title: String
            let systemImage: String
            let tone: Tone
        }

        let bundle: ExtensionBundle
        let record: ExtensionRecord

        var id: String { bundle.id }
        var manifest: ExtensionManifest { bundle.manifest }

        var source: Source {
            switch bundle.origin {
            case .store: .store
            #if DEBUG
                case .developer: .developer
            #endif
            }
        }

        var categories: [String] {
            manifest.categories
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        var primaryCategory: String? { categories.first }

        var commandCount: Int { manifest.commands.count }

        var activeMenuBarCount: Int {
            record.shownMenuBarCommands(of: manifest).count
        }

        var activeBackgroundRefreshCount: Int {
            record.refreshIntervals(of: manifest).count
        }

        var hasActiveBackgroundWork: Bool {
            activeMenuBarCount > 0 || activeBackgroundRefreshCount > 0
        }

        var usesNetwork: Bool {
            manifest.permissions.contains(.network)
        }

        var automationTargetCount: Int {
            manifest.automationTargets?.count ?? 0
        }

        var permissionBadges: [PermissionBadge] {
            var badges = manifest.permissions.map(Self.badge(for:))
            if automationTargetCount > 0 {
                badges.append(
                    PermissionBadge(
                        id: "automation-targets",
                        title: automationTargetCount == 1
                            ? "Automation (1)" : "Automation (\(automationTargetCount))",
                        systemImage: "gearshape.2",
                        tone: .sensitive))
            }
            return badges
        }

        static func symbolName(for permission: ExtensionPermission) -> String {
            switch permission {
            case .network: "network"
            case .accessibility: "accessibility"
            case .paste: "doc.on.clipboard"
            case .clipboardRead: "clipboard"
            case .screenCapture: "rectangle.dashed.badge.record"
            case .fileAccess: "folder"
            case .notifications: "bell.badge"
            case .openApplications: "app.badge"
            case .powerAssertions: "cup.and.saucer"
            case .powerTelemetry: "battery.100"
            case .audioOutput: "speaker.wave.2"
            case .reminders: "checklist"
            case .processControl: "cpu"
            }
        }

        static func badge(for permission: ExtensionPermission) -> PermissionBadge {
            let title: String
            let tone: PermissionBadge.Tone
            switch permission {
            case .network: (title, tone) = ("Network", .network)
            case .accessibility: (title, tone) = ("Accessibility", .sensitive)
            case .paste: (title, tone) = ("Paste", .sensitive)
            case .clipboardRead: (title, tone) = ("Clipboard", .neutral)
            case .screenCapture: (title, tone) = ("Screen", .sensitive)
            case .fileAccess: (title, tone) = ("Files", .neutral)
            case .notifications: (title, tone) = ("Alerts", .neutral)
            case .openApplications: (title, tone) = ("Apps", .neutral)
            case .powerAssertions: (title, tone) = ("Awake", .neutral)
            case .powerTelemetry: (title, tone) = ("Battery", .neutral)
            case .audioOutput: (title, tone) = ("Audio", .neutral)
            case .reminders: (title, tone) = ("Reminders", .neutral)
            case .processControl: (title, tone) = ("Processes", .sensitive)
            }
            return PermissionBadge(
                id: permission.rawValue,
                title: title,
                systemImage: symbolName(for: permission),
                tone: tone)
        }

        func appControlNotice(_ access: Permissions.AppControlAccess) -> String? {
            guard manifest.permissions.contains(where: \.needsAccessibility) else { return nil }
            switch access {
            case .granted: return nil
            case .notGranted: return Permissions.appControlRequired
            case .limited, .unverified: return "\(Permissions.appControlName) · \(access.title.resolved())"
            }
        }
    }

    let coordinator: ExtensionCoordinator
    let mainApp: MainAppLink

    /// Whether the main app has delivered installed extension records yet.
    var isLoaded: Bool {
        mainApp.status.extensions != nil
    }

    /// Empty until the main app has sent the records.
    var items: [Item] {
        guard let records = mainApp.status.extensions else { return [] }
        return coordinator.bundles.values
            .map { Item(bundle: $0, record: records[$0.id] ?? ExtensionRecord()) }
            .sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
    }

    /// Read from the Keychain, which Settings shares with the main app.
    func secrets(of item: Item) throws -> [String: String] {
        guard item.manifest.hasSecrets else { return [:] }
        return try KeychainSecretStore.extensionSecrets.values(for: item.id)
    }

    func save(_ record: ExtensionRecord, secrets: [String: String], for id: String) async throws {
        try await mainApp.callExtensions(.save(id: id, record: record, secrets: secrets))
    }

    func uninstall(_ id: String) async throws {
        try await mainApp.callExtensions(.uninstall(id: id))
        coordinator.refresh()
    }
}
