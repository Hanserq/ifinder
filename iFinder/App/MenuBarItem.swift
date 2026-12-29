import AppKit
import SwiftUI

/// iFinder's own menu-bar item. It carries no feature state, so no feature can hide or reshape it.
struct MenuBarLabel: View {
    let appName: String

    private static let icon: NSImage? = {
        guard let image = NSImage(named: "MenuBarIcon")
            ?? Bundle.main.image(forResource: "MenuBarIcon")
        else { return nil }
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: 18, height: 18)
        copy.isTemplate = true
        return copy
    }()

    var body: some View {
        let timerSummary = AppCore.shared.timer.menuBarSummary
        HStack(spacing: 4) {
            Group {
                if let icon = Self.icon {
                    Image(nsImage: icon)
                        .renderingMode(.template)
                        .interpolation(.high)
                } else {
                    Image(systemName: "magnifyingglass")
                }
            }
            if let timerSummary {
                Text(verbatim: timerSummary)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
            }
        }
        .accessibilityLabel(
            timerSummary.map { Text(verbatim: "\(appName): \($0)") } ?? Text(verbatim: appName))
    }
}

enum MenuBarIndexingAction: Equatable, Sendable {
    case statusOnly
    case pause
    case resume
}

struct MenuBarIndexingItem: Equatable, Sendable {
    let title: String
    let systemImage: String
    let action: MenuBarIndexingAction
}

/// Pure formatting for the menu bar's single aggregate indexing row (never exposes filenames or paths).
enum MenuBarPresentation {
    static func indexingItem(for status: ContentIndexService.Status) -> MenuBarIndexingItem? {
        guard status.isEnabled else { return nil }
        if status.waitingForLowPower {
            return MenuBarIndexingItem(
                title: String(localized: "Indexing Paused · Low Power Mode"),
                systemImage: "battery.25percent",
                action: .statusOnly)
        }
        if status.waitingForACPower {
            return MenuBarIndexingItem(
                title: String(localized: "Indexing Waiting for Power"),
                systemImage: "bolt.slash",
                action: .statusOnly)
        }
        if status.isPaused {
            let suffix = percentSuffix(done: status.doneCount, total: status.totalCount)
            return MenuBarIndexingItem(
                title: suffix.map { String(localized: "Resume Indexing · \($0)") }
                    ?? String(localized: "Resume Indexing"),
                systemImage: "play.fill",
                action: .resume)
        }
        if status.isRunning {
            let suffix = percentSuffix(done: status.doneCount, total: status.totalCount)
            return MenuBarIndexingItem(
                title: suffix.map { String(localized: "Pause Indexing · \($0)") }
                    ?? String(localized: "Pause Indexing…"),
                systemImage: "pause.fill",
                action: .pause)
        }
        if status.lastError != nil {
            return MenuBarIndexingItem(
                title: String(localized: "Indexing Needs Attention"),
                systemImage: "exclamationmark.triangle",
                action: .statusOnly)
        }
        return MenuBarIndexingItem(
            title: String(localized: "Index Up to Date"),
            systemImage: "checkmark.circle",
            action: .statusOnly)
    }

    private static func percentSuffix(done: Int, total: Int) -> String? {
        guard total > 0, done < total else { return nil }
        let ratio = min(1, max(0, Double(done) / Double(total)))
        let percent = min(99, Int((ratio * 100).rounded()))
        return "\(percent)%"
    }
}

struct MenuBarMenu: View {
    let appName: String

    var body: some View {
        Button("Open \(appName)") {
            AppCore.shared.paletteCoordinator.showPalette(mode: .launcher)
        }
        // Read through Observation, so switching the feature off takes the row with it.
        if AppCore.shared.settings.clipboardEnabled {
            Button("Clipboard History") {
                AppCore.shared.paletteCoordinator.showPalette(mode: .clipboard)
            }
        }
        Divider()
        if let indexing = MenuBarPresentation.indexingItem(for: AppCore.shared.contentIndex.status) {
            if indexing.action == .statusOnly {
                Label(indexing.title, systemImage: indexing.systemImage)
                    .disabled(true)
            } else {
                Button {
                    AppCore.shared.contentIndex.setPaused(indexing.action == .pause)
                } label: {
                    Label(indexing.title, systemImage: indexing.systemImage)
                }
            }
        }
        // Always neutral wording: never reveals whether Private or Hidden Vault exists, is open, or holds items.
        Button {
            AppCore.shared.privateVault.lock(closingViewer: true)
        } label: {
            Label("Lock Now", systemImage: "lock")
        }
        if let snapshot = AppCore.shared.timer.snapshot {
            Divider()
            Button {
                if snapshot.isRunning {
                    AppCore.shared.timer.pause()
                } else {
                    AppCore.shared.timer.resume()
                }
            } label: {
                Label(
                    snapshot.isRunning ? String(localized: "Pause Timer") : String(localized: "Resume Timer"),
                    systemImage: snapshot.isRunning ? "pause.fill" : "play.fill")
            }
            Button {
                AppCore.shared.timer.reset()
            } label: {
                Label(String(localized: "Reset Timer"), systemImage: "arrow.counterclockwise")
            }
            Button {
                AppCore.shared.timer.stop()
            } label: {
                Label(String(localized: "Stop Timer"), systemImage: "stop.fill")
            }
        }
        Divider()
        Button("Settings…") { AppCore.shared.settingsCoordinator.showSettings() }
            .keyboardShortcut(",")
        Divider()
        // No ⌘Q: the app menu binds it to Close Settings, and two contradictory ⌘Qs is a lie.
        Button("Quit \(appName)") { NSApp.terminate(nil) }
    }
}
