import AppKit
import SwiftUI

nonisolated enum BluetoothCycleStatus: Equatable, Sendable {
    case connected
    case output
    case connecting
    case disconnected

    var label: String {
        switch self {
        case .connected: String(localized: "Connected")
        case .output: String(localized: "Output")
        case .connecting: String(localized: "Connecting…")
        case .disconnected: String(localized: "Disconnected")
        }
    }

    var tint: Color {
        switch self {
        case .connected: Theme.Colors.success
        case .output: Theme.Colors.primaryAction
        case .connecting: Theme.Colors.progress
        case .disconnected: Theme.Colors.textSecondary
        }
    }
}

nonisolated struct BluetoothCycleHUDState: Equatable, Sendable {
    let deviceName: String
    let sfSymbol: String
    let status: BluetoothCycleStatus
    let batteryText: String?
}

struct BluetoothCycleHUDView: View {
    private static let glowOpacity = 0.14
    private static let glowRadius: CGFloat = 150
    private static let rimOpacity = 0.25

    let state: BluetoothCycleHUDState
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: metrics.spacing.md) {
            deviceMark
                .accessibilityHidden(true)

            Text(state.deviceName)
                .font(metrics.typography.bar)
                .foregroundStyle(Color.primary)
                .lineLimit(1)

            Text(state.status.label)
                .font(metrics.typography.compactKeyCap.weight(.medium))
                .foregroundStyle(state.status.tint)
                .padding(.horizontal, metrics.spacing.sm)
                .padding(.vertical, metrics.spacing.xxs)
                .background(state.status.tint.opacity(0.16), in: Capsule())
                .layoutPriority(1)

            if let batteryText = state.batteryText, !batteryText.isEmpty {
                Text(batteryText)
                    .font(metrics.typography.rowTrailing.monospacedDigit())
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, metrics.spacing.xl)
        .padding(.vertical, metrics.spacing.lg)
        .frame(maxWidth: metrics.size.hudMaxWidth, alignment: .leading)
        .fixedSize()
        .background { glow }
        .background(Theme.Colors.panelScrim)
        .background(GlassEffectView())
        .clipShape(Capsule())
        .overlay { rim }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var deviceMark: some View {
        let icon = Image(systemName: state.sfSymbol)
            .font(metrics.typography.menuIcon)
            .foregroundStyle(state.status.tint)
            .frame(width: metrics.size.menuIcon, height: metrics.size.menuIcon)
        if state.status == .connecting {
            icon.symbolEffect(.pulse)
        } else {
            icon
        }
    }

    private var glow: some View {
        let tint = state.status.tint
        return GeometryReader { proxy in
            Capsule().fill(
                RadialGradient(
                    colors: [tint.opacity(Self.glowOpacity), tint.opacity(0.03), .clear],
                    center: UnitPoint(
                        x: (metrics.spacing.xl + metrics.size.menuIcon / 2) / max(proxy.size.width, 1),
                        y: 0.5),
                    startRadius: 0, endRadius: Self.glowRadius))
        }
    }

    private var rim: some View {
        let tint = state.status.tint
        return Capsule().strokeBorder(
            LinearGradient(
                colors: [tint.opacity(Self.rimOpacity), tint.opacity(0.06), .clear],
                startPoint: .leading, endPoint: .trailing),
            lineWidth: Theme.Size.hairline)
    }
}

@MainActor
final class BluetoothCycleHUDController {
    enum Placement: Equatable, Sendable {
        case bottom
        case top
    }

    nonisolated private static let topHeightFraction: CGFloat = 0.86

    private let settings: AppSettings
    private let presenter: HUDPresenter

    init(settings: AppSettings, presenter: HUDPresenter) {
        self.settings = settings
        self.presenter = presenter
    }

    convenience init(
        settings: AppSettings,
        placement: Placement = .top,
        dwell: TimeInterval = Theme.Duration.messageHUD
    ) {
        let presenter = HUDPresenter(
            anchor: Self.anchor(for: placement),
            dwell: dwell,
            screen: { [settings] in settings.openOnCursorScreen ? .underCursor : .primary })
        self.init(settings: settings, presenter: presenter)
    }

    nonisolated static func anchor(for placement: Placement) -> HUDPresenter.Anchor {
        switch placement {
        case .bottom: .edgeInset(Theme.Size.hudEdgeOffset)
        case .top: .heightFraction(topHeightFraction)
        }
    }

    func show(_ state: BluetoothCycleHUDState) {
        presenter.show(
            BluetoothCycleHUDView(state: state).environment(\.metrics, metrics),
            dwells: true)
        var announcementParts = [state.deviceName, state.status.label]
        if let batteryText = state.batteryText, !batteryText.isEmpty {
            announcementParts.append(batteryText)
        }
        AccessibilityNotification.Announcement(announcementParts.joined(separator: ", ")).post()
    }

    func dismiss() {
        presenter.dismiss()
    }

    private var metrics: InterfaceMetrics { settings.interfaceSize.metrics }
}
