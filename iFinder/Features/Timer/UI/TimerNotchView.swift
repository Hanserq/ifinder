import AppKit
import CoreGraphics
import Observation
import SwiftUI

/// Pure frame math for the Dynamic Island / notch timer pill (unit-testable without WindowServer).
struct TimerNotchGeometry: Equatable, Sendable {
    static let compactWingWidth: CGFloat = 76
    static let nonNotchCompactWidth: CGFloat = 136
    static let nonNotchCompactHeight: CGFloat = 32
    static let expandedWidth: CGFloat = 336
    static let cueHeight: CGFloat = 52
    static let expandedNotchHeight: CGFloat = 148
    static let expandedFloatingHeight: CGFloat = 122

    let hasHardwareNotch: Bool
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let compactFrame: CGRect
    let expandedFrame: CGRect

    func panelFrame(expanded: Bool, showingCue: Bool) -> CGRect {
        let base = expanded ? expandedFrame : compactFrame
        guard showingCue else { return base }
        let width = max(base.width, 244)
        return CGRect(
            x: base.midX - width / 2, y: base.minY - Self.cueHeight,
            width: width, height: base.height + Self.cueHeight)
    }

    static func compute(
        screenFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryLeft: CGRect?,
        auxiliaryRight: CGRect?
    ) -> TimerNotchGeometry {
        if safeAreaTop > 0,
            let left = auxiliaryLeft,
            let right = auxiliaryRight,
            right.minX > left.maxX
        {
            let notchWidth = max(140, right.minX - left.maxX)
            let notchHeight = max(30, safeAreaTop)
            let compactWidth = notchWidth + (compactWingWidth * 2)
            let compactFrame = CGRect(
                x: screenFrame.midX - compactWidth / 2,
                y: screenFrame.maxY - notchHeight,
                width: compactWidth,
                height: notchHeight)
            let expandedWidth = max(Self.expandedWidth, compactWidth + 16)
            let expandedFrame = CGRect(
                x: screenFrame.midX - expandedWidth / 2,
                y: screenFrame.maxY - expandedNotchHeight,
                width: expandedWidth,
                height: expandedNotchHeight)
            return TimerNotchGeometry(
                hasHardwareNotch: true,
                notchWidth: notchWidth,
                notchHeight: notchHeight,
                compactFrame: compactFrame,
                expandedFrame: expandedFrame)
        }

        let compactFrame = CGRect(
            x: screenFrame.midX - nonNotchCompactWidth / 2,
            y: screenFrame.maxY - nonNotchCompactHeight - 6,
            width: nonNotchCompactWidth,
            height: nonNotchCompactHeight)
        let expandedFrame = CGRect(
            x: screenFrame.midX - expandedWidth / 2,
            y: screenFrame.maxY - expandedFloatingHeight - 6,
            width: expandedWidth,
            height: expandedFloatingHeight)
        return TimerNotchGeometry(
            hasHardwareNotch: false,
            notchWidth: 0,
            notchHeight: 0,
            compactFrame: compactFrame,
            expandedFrame: expandedFrame)
    }
}

/// Sleek AMOLED black Dynamic Island / MacBook notch readout with friendly hover/click controls.
struct TimerNotchView: View {
    let service: TimerService
    let geometry: TimerNotchGeometry
    let isExpanded: Bool
    let onHoverChanged: (Bool) -> Void
    let onToggleExpanded: () -> Void

    private var accent: Color {
        if service.completionFlash != nil && service.snapshot == nil {
            return .green
        }
        guard let kind = service.snapshot?.kind else { return .orange }
        switch kind {
        case .countdown: return .orange
        case .pomodoroWork: return .red
        case .pomodoroShortBreak, .pomodoroLongBreak: return .green
        case .stopwatch: return .cyan
        }
    }

    private var symbolName: String {
        if service.completionFlash != nil && service.snapshot == nil {
            return "checkmark.circle.fill"
        }
        guard let snapshot = service.snapshot else { return "timer" }
        if !snapshot.isRunning { return "pause.fill" }
        switch snapshot.kind {
        case .countdown: return "timer"
        case .pomodoroWork: return "flame.fill"
        case .pomodoroShortBreak, .pomodoroLongBreak: return "cup.and.saucer.fill"
        case .stopwatch: return "stopwatch.fill"
        }
    }

    private var formattedTime: String {
        if let flash = service.completionFlash, service.snapshot == nil {
            return flash
        }
        guard let snapshot = service.snapshot else { return "" }
        if snapshot.kind == .stopwatch {
            return formatCompactStopwatch(snapshot.effectiveElapsed(at: service.currentTime))
        }
        return TimerSnapshot.formatDuration(snapshot.effectiveRemaining(at: service.currentTime))
    }

    private var progress: Double? {
        guard let snapshot = service.snapshot, snapshot.kind != .stopwatch,
            snapshot.totalDurationSeconds > 0
        else { return nil }
        let remaining = snapshot.effectiveRemaining(at: service.currentTime)
        return min(1, max(0, 1 - (remaining / snapshot.totalDurationSeconds)))
    }

    var body: some View {
        let frame = isExpanded ? geometry.expandedFrame : geometry.compactFrame
        VStack(spacing: 0) {
            island.frame(width: frame.width, height: frame.height)
            if let cue = service.phaseCue {
                PomodoroDropView(cue: cue).id(cue.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var island: some View {
        ZStack(alignment: .top) {
            if isExpanded, let snapshot = service.snapshot {
                expandedIsland(snapshot: snapshot)
            } else {
                compactIsland
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(islandShape.fill(Color.black))
        .overlay(
            islandShape.stroke(Color.white.opacity(isExpanded ? 0.14 : 0.08), lineWidth: 0.75)
        )
        .clipShape(islandShape)
        .contentShape(islandShape)
        .onHover(perform: onHoverChanged)
        .onTapGesture(perform: onToggleExpanded)
        .accessibilityElement(children: .contain)
    }

    private var islandShape: UnevenRoundedRectangle {
        if geometry.hasHardwareNotch {
            let bottomRadius: CGFloat = isExpanded ? 22 : 12
            return UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: bottomRadius,
                bottomTrailingRadius: bottomRadius,
                topTrailingRadius: 0,
                style: .continuous)
        }
        let radius: CGFloat = isExpanded ? 22 : 16
        return UnevenRoundedRectangle(
            topLeadingRadius: radius,
            bottomLeadingRadius: radius,
            bottomTrailingRadius: radius,
            topTrailingRadius: radius,
            style: .continuous)
    }

    @ViewBuilder
    private var compactIsland: some View {
        if geometry.hasHardwareNotch {
            HStack(spacing: 0) {
                HStack {
                    Image(systemName: symbolName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                }
                .frame(width: TimerNotchGeometry.compactWingWidth)

                Spacer()
                    .frame(width: geometry.notchWidth)

                HStack {
                    Text(verbatim: formattedTime)
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .frame(width: TimerNotchGeometry.compactWingWidth)
            }
            .frame(height: geometry.notchHeight)
        } else {
            HStack(spacing: 8) {
                Image(systemName: symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                Text(verbatim: formattedTime)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: geometry.compactFrame.height)
        }
    }

    private func expandedIsland(snapshot: TimerSnapshot) -> some View {
        VStack(spacing: 10) {
            if geometry.hasHardwareNotch {
                Spacer()
                    .frame(height: max(geometry.notchHeight - 2, 26))
            }

            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.18))
                        .frame(width: 30, height: 30)
                    Image(systemName: symbolName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: phaseTitle(snapshot))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    if let label = snapshot.label, !label.isEmpty {
                        Text(verbatim: label)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.58))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
                if snapshot.kind.isPomodoro {
                    Button {
                        service.showFocusHistory()
                    } label: {
                        Label("Focus History", systemImage: "chart.bar.xaxis")
                            .labelStyle(.iconOnly)
                            .frame(width: 26, height: 26)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .help("Focus History")
                }

                Text(verbatim: formattedTime)
                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 16)

            if let progress {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(accent)
                            .frame(width: proxy.size.width * progress)
                    }
                }
                .frame(height: 4)
                .padding(.horizontal, 16)
            }

            HStack(spacing: 8) {
                islandButton(
                    title: snapshot.isRunning ? String(localized: "Pause") : String(localized: "Resume"),
                    systemImage: snapshot.isRunning ? "pause.fill" : "play.fill",
                    tint: snapshot.isRunning ? .orange : .green
                ) {
                    if snapshot.isRunning { service.pause() } else { service.resume() }
                }

                if snapshot.kind == .stopwatch {
                    islandButton(title: String(localized: "Reset"), systemImage: "arrow.counterclockwise", tint: .white) {
                        service.reset()
                    }
                } else {
                    islandButton(title: "+1m", systemImage: "plus", tint: .white) {
                        service.extendActive(by: 60)
                    }
                    if snapshot.kind.isPomodoro {
                        islandButton(title: String(localized: "Skip"), systemImage: "forward.end.fill", tint: .indigo) {
                            service.skipPhase()
                        }
                    } else {
                        islandButton(title: "+5m", systemImage: "plus.circle", tint: .white) {
                            service.extendActive(by: 300)
                        }
                    }
                }

                Spacer(minLength: 0)

                islandButton(title: String(localized: "Stop"), systemImage: "stop.fill", tint: .red) {
                    service.stop()
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
        .padding(.top, geometry.hasHardwareNotch ? 0 : 12)
    }

    private func islandButton(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(tint == .white ? Color.white.opacity(0.9) : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(tint == .white ? Color.white.opacity(0.11) : tint.opacity(0.18))
            )
        }
        .buttonStyle(.plain)
    }

    private func phaseTitle(_ snapshot: TimerSnapshot) -> String {
        if snapshot.kind.isPomodoro {
            return String(localized: "\(snapshot.kind.displayName) · Round \(max(1, snapshot.pomodoroRound))")
        }
        return snapshot.isRunning
            ? snapshot.kind.displayName
            : String(localized: "\(snapshot.kind.displayName) · Paused")
    }

    private func formatCompactStopwatch(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        guard let total = Int(exactly: floor(seconds + 1e-6)) else { return "00:00" }
        let hours = total / 3_600
        let mins = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Pure display selection logic for the notch timer panel (unit-testable without `NSScreen` instances).
enum TimerNotchScreenSelector {
    /// Prefers:
    /// 1. `mainIndex` when the active display has a hardware notch,
    /// 2. index `0` (primary display) when it has a hardware notch,
    /// 3. the first notched display (when the primary external display has no notch, anchoring to the
    ///    built-in MacBook display keeps the pill inside the physical notch rather than floating),
    /// 4. `mainIndex` (if valid), else index `0`, when no display has a notch.
    static func preferredIndex(mainIndex: Int?, hasNotch: [Bool]) -> Int? {
        guard !hasNotch.isEmpty else { return nil }
        if let mainIndex, hasNotch.indices.contains(mainIndex), hasNotch[mainIndex] {
            return mainIndex
        }
        if hasNotch[0] {
            return 0
        }
        if let firstNotched = hasNotch.firstIndex(of: true) {
            return firstNotched
        }
        if let mainIndex, hasNotch.indices.contains(mainIndex) {
            return mainIndex
        }
        return 0
    }
}

/// Manages the zero-idle Dynamic Island / notch timer panel. Visible only while a timer is active.
@MainActor
final class TimerNotchController {
    private let service: TimerService
    private var panel: NSPanel?
    private var hostingView: NSHostingView<TimerNotchView>?
    private var isExpanded = false
    private var collapseTask: Task<Void, Never>?
    private var isObserving = false
    private var observationGeneration = 0
    private var screenObserver: NSObjectProtocol?

    init(service: TimerService) {
        self.service = service
    }

    func start() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let generation = observationGeneration
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sync()
            }
        }
        observeService(generation: generation)
        sync()
    }

    func stop() {
        isObserving = false
        observationGeneration &+= 1
        collapseTask?.cancel()
        collapseTask = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        hostingView = nil
        isExpanded = false
    }

    private func observeService(generation: Int) {
        guard isObserving, generation == observationGeneration else { return }
        withObservationTracking {
            _ = service.snapshot
            // SwiftUI observes currentTime directly. Panel layout only needs structural changes.
            _ = service.completionFlash
            _ = service.phaseCue
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, generation == self.observationGeneration else { return }
                self.sync()
                self.observeService(generation: generation)
            }
        }
    }

    private func sync() {
        let shouldShow = service.snapshot != nil || service.completionFlash != nil
        guard shouldShow else {
            collapseTask?.cancel()
            collapseTask = nil
            isExpanded = false
            panel?.orderOut(nil)
            panel?.contentView = nil
            hostingView = nil
            panel = nil
            return
        }
        if service.snapshot == nil {
            isExpanded = false
        }
        guard let screen = targetScreen() else { return }
        let geometry = TimerNotchGeometry.compute(
            screenFrame: screen.frame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryLeft: screen.auxiliaryTopLeftArea,
            auxiliaryRight: screen.auxiliaryTopRightArea)

        let hasCue = service.phaseCue != nil
        let targetFrame = geometry.panelFrame(expanded: isExpanded, showingCue: hasCue)
        let panel = ensurePanel()
        let rootView = TimerNotchView(
            service: service,
            geometry: geometry,
            isExpanded: isExpanded,
            onHoverChanged: { [weak self] hovering in
                self?.handleHover(hovering)
            },
            onToggleExpanded: { [weak self] in
                self?.toggleExpanded()
            })

        if let hostingView {
            hostingView.rootView = rootView
        } else {
            let hosting = NSHostingView(rootView: rootView)
            panel.contentView = hosting
            hostingView = hosting
        }

        if panel.frame != targetFrame {
            let animate = panel.isVisible && !hasCue && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                && UserDefaults.standard.string(forKey: "iFinder.motionDetail") != "minimal"
            panel.setFrame(targetFrame, display: true, animate: animate)
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func handleHover(_ hovering: Bool) {
        guard service.snapshot != nil else { return }
        collapseTask?.cancel()
        collapseTask = nil
        if hovering {
            if !isExpanded {
                isExpanded = true
                sync()
            }
        } else {
            collapseTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(280))
                } catch {
                    return
                }
                guard let self, self.isExpanded else { return }
                self.isExpanded = false
                self.sync()
            }
        }
    }

    private func toggleExpanded() {
        guard service.snapshot != nil else {
            service.dismissCompletionFlash()
            return
        }
        collapseTask?.cancel()
        collapseTask = nil
        isExpanded.toggle()
        sync()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isReleasedWhenClosed = false
        self.panel = panel
        return panel
    }

    static func selectNotchScreen(from screens: [NSScreen]) -> NSScreen? {
        selectNotchScreen(from: screens, main: NSScreen.main)
    }

    static func selectNotchScreen(from screens: [NSScreen], main: NSScreen?) -> NSScreen? {
        let mainIndex = main.flatMap { active in screens.firstIndex(where: { $0 === active }) }
        let hasNotch = screens.map { $0.safeAreaInsets.top > 0 }
        guard let index = TimerNotchScreenSelector.preferredIndex(
            mainIndex: mainIndex, hasNotch: hasNotch)
        else { return nil }
        return screens[index]
    }

    private func targetScreen() -> NSScreen? {
        Self.selectNotchScreen(from: NSScreen.screens)
    }
}
