import AppKit
import CalculatorEngine
import CoreAudio
import CoreMediaIO
import CoreWLAN
import EventKit
import ImageIO
import SwiftUI

struct NativeWidgetCard: View {
    @Environment(WidgetCoordinator.self) private var widgets
    @Environment(\.metrics) private var metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tool: NativeWidget
    let active: Bool
    let span: Int

    @AppStorage("widget.deadline") private var deadline = 0.0
    @AppStorage("widget.deadlineTitle") private var deadlineTitle = ""
    @AppStorage("widget.habitTitle") private var habitTitle = ""
    @AppStorage("widget.photoThumbnail") private var photoData = Data()

    @State private var outputName: String?
    @State private var battery: ExtensionWire.BatteryStatus?
    @State private var batteryLoaded = false
    @State private var reminders: NativeWidgetProbe.ReminderSummary = .checking
    @State private var downloads: NativeWidgetProbe.DownloadsSummary?
    @State private var storage: NativeWidgetProbe.StorageSummary?
    @State private var connection: NativeWidgetProbe.ConnectionSummary?
    @State private var sensors: NativeWidgetProbe.SensorsSummary?
    @State private var trash: NativeWidgetProbe.TrashSummary?
    @State private var photoImage: CGImage?
    @State private var decodedPhotoData: Data?
    @State private var habitRevision = 0

    var body: some View {
        Button {
            widgets.activate(.native(tool))
            if tool == .habit { habitRevision += 1 }
        } label: {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tool.title)
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint(widgets.primaryTitle(.native(tool)))
        .help(accessibilitySummary.isEmpty ? tool.title : tool.title + " · " + accessibilitySummary)
        .task(id: active ? tool : nil) {
            guard active else { return }
            await loadActiveData()
        }
        .task(id: PhotoLoadKey(active: active && tool == .photo, data: tool == .photo ? photoData : Data())) {
            guard active, tool == .photo else { return }
            await loadPhoto()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tool {
        case .focus: focusCard
        case .audio: audioCard
        case .battery: batteryCard
        case .reminders: remindersCard
        case .moods: moodsCard
        case .capture: captureCard
        case .shortcuts: shortcutsCard
        case .workspace: workspaceCard
        case .shelf: shelfCard
        case .downloads: downloadsCard
        case .pins: pinsCard
        case .countdown: countdownCard
        case .today: todayCard
        case .storage: storageCard
        case .connection: connectionCard
        case .swatches: swatchesCard
        case .daylight: daylightCard
        case .year: yearCard
        case .photo: photoCard
        case .habit: habitCard
        case .word: wordCard
        case .breathing: breathingCard
        case .sensors: sensorsCard
        case .trash: trashCard
        }
    }

    // MARK: - Cards

    @ViewBuilder
    private var focusCard: some View {
        let timer = ProcessRole.current == .main ? widgets.core.timer : nil
        if let snapshot = timer?.snapshot, !NativeWidget.isBreathing(snapshot), let now = timer?.currentTime {
            let isStopwatch = snapshot.kind == .stopwatch
            let seconds = isStopwatch ? snapshot.effectiveElapsed(at: now) : snapshot.effectiveRemaining(at: now)
            let formatted = TimerSnapshot.formatDuration(seconds)
            let fraction: Double =
                isStopwatch
                ? (seconds.truncatingRemainder(dividingBy: 60)) / 60
                : min(1, max(0, 1 - seconds / max(1, snapshot.totalDurationSeconds)))
            let tint: Color = snapshot.kind.isBreak ? .mint : (isStopwatch ? .blue : .orange)
            let round = snapshot.kind.isPomodoro
                ? " · \(snapshot.pomodoroRound)/\(max(1, snapshot.pomodoroConfig.roundsBeforeLongBreak))"
                : ""
            let stateHint: String = snapshot.isRunning
                ? (span >= 6 ? " · " + String(localized: "Pause") : "")
                : " · " + String(localized: "Paused")
            HStack(spacing: metrics.spacing.md) {
                NativeProgressRing(
                    fraction: fraction,
                    tint: tint.opacity(snapshot.isRunning ? 1 : 0.55),
                    symbol: snapshot.isRunning ? (snapshot.kind.isBreak ? "cup.and.saucer.fill" : "timer") : "pause.fill",
                    animate: active && snapshot.isRunning && !reduceMotion)
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(verbatim: formatted)
                        .font(metrics.typography.panelTitle)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(snapshot.kind.displayName + round + stateHint)
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        } else {
            let minutes = (timer?.focusToday.productivitySeconds ?? 0) / 60
            let subtitle = minutes > 0
                ? String(localized: "\(minutes)m today")
                : String(localized: "Start Pomodoro")
            HStack(spacing: metrics.spacing.md) {
                NativeProgressRing(
                    fraction: 0, tint: .orange, symbol: tool.symbol, animate: false)
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(tool.title)
                        .font(metrics.typography.bar)
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(subtitle)
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var audioCard: some View {
        let name = outputName ?? String(localized: "Audio Output")
        let lower = name.lowercased()
        let symbol =
            lower.contains("airpods") ? "airpodspro"
            : (lower.contains("headphone") || lower.contains("beats")) ? "headphones"
            : lower.contains("speaker") ? "hifispeaker.fill"
            : "speaker.wave.2.fill"
        let hint = span >= 6
            ? String(localized: "Click to switch audio output")
            : String(localized: "Switch output")
        return cardRow(symbol: symbol, tint: .blue, title: name, detail: hint)
    }

    private var batteryCard: some View {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let symbol = batterySymbol(battery)
        let tint: IconTint = (lowPower || (battery?.percentage ?? 100) <= 20) ? .orange : .mint
        let title: String
        let detail: String
        if let battery {
            title = "\(battery.percentage)%"
            if let minutes = battery.minutesRemaining {
                let hours = minutes / 60
                let remainder = minutes % 60
                let remaining = hours > 0 ? "\(hours)h \(remainder)m" : "\(remainder)m"
                detail = (battery.isCharging ? String(localized: "Charging") + " · " : "") + remaining
            } else if battery.isCharging {
                detail = String(localized: "Charging")
            } else if battery.onACPower {
                detail = String(localized: "Power Adapter")
            } else {
                detail = String(localized: "On Battery")
            }
        } else {
            title = batteryLoaded ? String(localized: "AC Power") : tool.title
            detail = lowPower ? String(localized: "Low Power Mode") : String(localized: "Battery Settings")
        }
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: symbol, tint: tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                HStack(spacing: metrics.spacing.xs) {
                    Text(title)
                        .font(metrics.typography.bar)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    if lowPower {
                        Text("Low Power")
                            .font(metrics.typography.compactKeyCap)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, metrics.spacing.xs)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }
                if span >= 6, let battery {
                    HStack(spacing: metrics.spacing.sm) {
                        NativeProgressBar(
                            fraction: Double(battery.percentage) / 100,
                            tint: lowPower || battery.percentage <= 20 ? .orange : .mint)
                            .frame(maxWidth: metrics.scaled(96))
                        Text(detail)
                            .font(metrics.typography.keyCap)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } else {
                    Text(detail)
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var remindersCard: some View {
        let title: String
        let detail: String
        switch reminders {
        case .checking:
            title = tool.title
            detail = String(localized: "Today")
        case .needsAccess:
            title = tool.title
            detail = String(localized: "Enable Reminders")
        case .count(let count):
            title = count == 0 ? String(localized: "All Clear") : String(localized: "\(count) due")
            detail = String(localized: "Today & Overdue")
        }
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(title)
                    .font(metrics.typography.bar)
                    .monospacedDigit()
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if span >= 4, case .count(let count) = reminders, count > 0 {
                countBadge(count, tint: .blue)
            }
        }
    }

    private var moodsCard: some View {
        let mode = widgets.core.moodModes.activeMode
        let title = mode?.name ?? String(localized: "Normal")
        let detail = mode != nil
            ? String(localized: "Active · Click to cycle")
            : String(localized: "Click to cycle mode")
        return cardRow(
            symbol: mode?.symbol ?? tool.symbol,
            tint: mode?.tint ?? .gray,
            title: title,
            detail: detail)
    }

    private var captureCard: some View {
        let detail = widgets.settings.notesEnabled
            ? String(localized: "Note · Scratchpad · Reminder")
            : String(localized: "Scratchpad · Reminder")
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(tool.title)
                    .font(metrics.typography.bar)
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if span >= 6 {
                HStack(spacing: metrics.spacing.xs) {
                    SymbolImage(name: "note.text", size: metrics.scaled(12))
                    SymbolImage(name: "checklist", size: metrics.scaled(12))
                    if widgets.settings.notesEnabled {
                        SymbolImage(name: "square.and.pencil", size: metrics.scaled(12))
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private var shortcutsCard: some View {
        if !widgets.settings.appleShortcutsEnabled {
            return cardRow(
                symbol: tool.symbol, tint: .gray,
                title: tool.title, detail: String(localized: "Turn on in Settings"))
        }
        if let entry = widgets.selectedShortcut {
            return cardRow(
                symbol: tool.symbol, tint: tool.tint,
                title: entry.name, detail: String(localized: "Run Shortcut"))
        }
        return cardRow(
            symbol: tool.symbol, tint: tool.tint,
            title: String(localized: "Choose a Shortcut"),
            detail: String(localized: "Open Actions menu"))
    }

    private var workspaceCard: some View {
        guard widgets.settings.windowManagementEnabled else {
            return cardRow(
                symbol: tool.symbol, tint: .gray,
                title: tool.title, detail: String(localized: "Turn on in Settings"))
        }
        let count = widgets.core.rooms.rooms.count
        let currentName = widgets.core.roomCoordinator.currentRoomID
            .flatMap { widgets.core.rooms.room(id: $0)?.name }
        let title = currentName ?? tool.title
        let countText = count == 1
            ? String(localized: "1 room")
            : String(localized: "\(count) rooms")
        let detail = span >= 6 ? countText + " · " + String(localized: "Switch") : countText
        return cardRow(symbol: tool.symbol, tint: tool.tint, title: title, detail: detail)
    }

    private var shelfCard: some View {
        let count = NativeShelf.shared.items.count
        let detail: String
        switch count {
        case 0: detail = String(localized: "Empty · Click to open")
        case 1: detail = String(localized: "1 file held")
        default: detail = String(localized: "\(count) files held")
        }
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(tool.title)
                    .font(metrics.typography.bar)
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if span >= 4, count > 0 {
                countBadge(count, tint: .blue)
            }
        }
    }

    private var downloadsCard: some View {
        let title = (downloads?.capped == false ? downloads?.newestName : nil) ?? tool.title
        let detail: String
        if let downloads {
            if downloads.count == 0 {
                detail = String(localized: "Empty")
            } else {
                let countLabel = downloads.capped ? "500+" : "\(downloads.count)"
                if !downloads.capped, span >= 6, let date = downloads.newestDate {
                    let relative = date.formatted(.relative(presentation: .numeric))
                    detail = "\(countLabel) " + String(localized: "items") + " · " + relative
                } else {
                    detail = "\(countLabel) " + String(localized: "items")
                }
            }
        } else {
            detail = String(localized: "Recent files in Downloads")
        }
        return cardRow(symbol: tool.symbol, tint: tool.tint, title: title, detail: detail)
    }

    private var pinsCard: some View {
        guard widgets.settings.clipboardEnabled else {
            return cardRow(
                symbol: tool.symbol, tint: .gray,
                title: tool.title, detail: String(localized: "Clipboard Off"))
        }
        let pinned = ProcessRole.current == .main
            ? widgets.core.clipboardStore.items.filter(\.isPinned)
            : []
        guard let first = pinned.first else {
            return cardRow(
                symbol: tool.symbol, tint: tool.tint,
                title: tool.title, detail: String(localized: "No favorites yet"))
        }
        let preview = Self.safePinPreview(first)
        let detail = "\(pinned.count) " + String(localized: "pinned")
        return cardRow(symbol: tool.symbol, tint: tool.tint, title: preview, detail: detail)
    }

    private var countdownCard: some View {
        guard deadline > 0 else {
            return cardRow(
                symbol: tool.symbol, tint: tool.tint,
                title: tool.title, detail: String(localized: "Choose a date in Settings"))
        }
        let target = Date(timeIntervalSince1970: deadline)
        let calendar = Calendar.current
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: Date()), to: calendar.startOfDay(for: target)
        ).day ?? 0
        let daysLabel: String
        if days > 0 {
            daysLabel = String(localized: "\(days)d left")
        } else if days == 0 {
            daysLabel = String(localized: "Today")
        } else {
            daysLabel = String(localized: "\(abs(days))d ago")
        }
        let title = deadlineTitle.isEmpty ? tool.title : deadlineTitle
        let dateString = target.formatted(date: .abbreviated, time: .omitted)
        let detail = span >= 6 ? daysLabel + " · " + dateString : daysLabel
        return cardRow(symbol: tool.symbol, tint: tool.tint, title: title, detail: detail)
    }

    private var todayCard: some View {
        let now = widgets.now
        let weekday = now.formatted(.dateTime.weekday(.abbreviated))
        let day = now.formatted(.dateTime.day())
        let calendarReady = widgets.settings.calendarEnabled && widgets.core.calendarStore.access == .granted
        let nextEvent = calendarReady
            ? (widgets.core.calendarCoordinator.cardedMeeting ?? widgets.core.calendarCoordinator.agenda.first)
            : nil
        let title: String
        let detail: String
        if let nextEvent {
            title = nextEvent.title
            detail = nextEvent.start.formatted(date: .omitted, time: .shortened)
        } else if calendarReady {
            title = now.formatted(.dateTime.month(.abbreviated).day().weekday(.abbreviated))
            detail = String(localized: "No more events today")
        } else {
            title = now.formatted(.dateTime.month(.abbreviated).day())
            detail = now.formatted(.dateTime.weekday(.wide))
        }
        return HStack(spacing: metrics.spacing.md) {
            VStack(spacing: 0) {
                Text(weekday.uppercased())
                    .font(.system(size: metrics.scaled(7.5), weight: .bold))
                    .foregroundStyle(.red)
                Text(day)
                    .font(.system(size: metrics.scaled(14), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
            .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            .background(Theme.Colors.controlSurface, in: RoundedRectangle(cornerRadius: metrics.radius.thumbnail, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: metrics.radius.thumbnail, style: .continuous)
                    .strokeBorder(Theme.Colors.cardStroke, lineWidth: 1)
            }
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(title)
                    .font(metrics.typography.bar)
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
    }

    private var storageCard: some View {
        let disk = storage
        let usedFraction: Double = {
            guard let disk, disk.total > 0 else { return 0 }
            return min(1, max(0, 1 - Double(disk.available) / Double(disk.total)))
        }()
        let tint: Color = usedFraction > 0.85 ? .orange : .indigo
        let availableText = disk.map {
            $0.available.formatted(.byteCount(style: .file, allowedUnits: [.gb, .tb]))
        } ?? "—"
        let totalText = disk.map {
            $0.total.formatted(.byteCount(style: .file, allowedUnits: [.gb, .tb]))
        } ?? ""
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: usedFraction > 0.85 ? .orange : tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                HStack(spacing: metrics.spacing.xs) {
                    Text(disk != nil ? availableText + " " + String(localized: "free") : tool.title)
                        .font(metrics.typography.bar)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer(minLength: 0)
                    if disk != nil && span >= 4 {
                        Text(usedFraction, format: .percent.precision(.fractionLength(0)))
                            .font(metrics.typography.keyCap)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if disk != nil {
                    NativeProgressBar(fraction: usedFraction, tint: tint)
                } else {
                    Text(tool.detail)
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                }
                if span >= 6 && !totalText.isEmpty {
                    Text(String(localized: "of \(totalText)"))
                        .font(metrics.typography.compactKeyCap)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var connectionCard: some View {
        let powerOn = connection?.powerOn ?? false
        let title: String
        let detail: String
        if let connection {
            title = connection.ssid ?? (connection.powerOn ? String(localized: "Wi-Fi On") : String(localized: "Wi-Fi Off"))
            let base = connection.ipv4 ?? (connection.powerOn ? String(localized: "No IPv4") : String(localized: "Wi-Fi Settings"))
            if span >= 6 && connection.rateMbps > 0 {
                detail = "\(base) · \(connection.rateMbps) Mbps"
            } else {
                detail = base
            }
        } else {
            title = tool.title
            detail = "IPv4"
        }
        return cardRow(
            symbol: powerOn || connection == nil ? "wifi" : "wifi.slash",
            tint: powerOn || connection == nil ? .blue : .gray,
            title: title,
            detail: detail)
    }

    @ViewBuilder
    private var swatchesCard: some View {
        let colors = widgets.core.launcherUtilities.recentColors
        if let first = colors.first {
            let hex = ColorFormat.primary(for: first).string(for: first)
            let dotLimit = span >= 6 ? 5 : 3
            HStack(spacing: metrics.spacing.md) {
                ColorSwatch(color: first, cornerRadius: metrics.radius.thumbnail)
                    .frame(width: metrics.scaled(28), height: metrics.scaled(28))
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(verbatim: hex)
                        .font(metrics.typography.bar)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    if colors.count > 1 {
                        HStack(spacing: metrics.spacing.xs) {
                            ForEach(Array(colors.prefix(dotLimit).enumerated()), id: \.offset) { _, color in
                                Circle()
                                    .fill(color.swiftUIColor)
                                    .frame(width: metrics.scaled(8), height: metrics.scaled(8))
                                    .overlay(Circle().strokeBorder(Theme.Colors.cardStroke, lineWidth: 0.75))
                            }
                        }
                    } else {
                        Text(String(localized: "Pick Color"))
                            .font(metrics.typography.rowTrailing)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
        } else {
            cardRow(
                symbol: tool.symbol, tint: tool.tint,
                title: tool.title, detail: String(localized: "Click to pick a color"))
        }
    }

    @ViewBuilder
    private var daylightCard: some View {
        if let place = widgets.settings.weatherPlace,
            let zone = TimeZone(identifier: place.zone),
            let times = NativeWidget.daylight(place, date: Date())
        {
            let sunrise = times.0
            let sunset = times.1
            let spanSeconds = max(1, sunset.timeIntervalSince(sunrise))
            let raw = Date().timeIntervalSince(sunrise) / spanSeconds
            let progress = min(1, max(0, raw))
            let isDaytime = raw >= 0 && raw <= 1
            let riseText = CalcTimeZone.clockString(sunrise, zone: zone, calendar: .current)
            let setText = CalcTimeZone.clockString(sunset, zone: zone, calendar: .current)
            HStack(spacing: metrics.spacing.md) {
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(place.city)
                        .font(metrics.typography.bar)
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(verbatim: "\(riseText) → \(setText)")
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                NativeSolarArc(progress: progress, isDaytime: isDaytime)
                    .frame(width: metrics.scaled(span >= 6 ? 96 : 56), height: metrics.scaled(30))
            }
        } else {
            cardRow(
                symbol: tool.symbol, tint: tool.tint,
                title: tool.title, detail: String(localized: "Choose a city in Settings"))
        }
    }

    private var yearCard: some View {
        let now = Date()
        let calendar = Calendar.current
        let fraction = NativeWidget.yearFraction(now, in: calendar)
        let year = calendar.component(.year, from: now)
        let dayOfYear = calendar.ordinality(of: .day, in: .year, for: now) ?? 1
        let daysInYear = calendar.range(of: .day, in: .year, for: now)?.count ?? 365
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                HStack(spacing: metrics.spacing.xs) {
                    Text(verbatim: String(year))
                        .font(metrics.typography.bar)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer(minLength: 0)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(metrics.typography.bar)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                NativeProgressBar(fraction: fraction, tint: .blue)
                if span >= 6 {
                    Text(String(localized: "Day \(dayOfYear) of \(daysInYear)"))
                        .font(metrics.typography.compactKeyCap)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var photoCard: some View {
        let shape = RoundedRectangle(cornerRadius: metrics.radius.thumbnail, style: .continuous)
        return Group {
            if let photoImage {
                HStack(spacing: metrics.spacing.md) {
                    Image(decorative: photoImage, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: span >= 6 ? .infinity : metrics.scaled(48), maxHeight: .infinity)
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(Theme.Colors.cardStroke, lineWidth: 1))
                    if span < 6 {
                        VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                            Text(tool.title)
                                .font(metrics.typography.bar)
                                .foregroundStyle(Theme.Colors.textPrimary)
                            Text(String(localized: "Manage Widgets"))
                                .font(metrics.typography.rowTrailing)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            } else {
                cardRow(
                    symbol: tool.symbol, tint: tool.tint,
                    title: tool.title, detail: String(localized: "Choose a photo in Settings"))
            }
        }
    }

    private var habitCard: some View {
        let _ = habitRevision
        let completedDays = Set(UserDefaults.standard.stringArray(forKey: "widget.habitDays") ?? [])
        let calendar = Calendar.current
        let today = Date()
        let recentKeys = (0..<7).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today).map(NativeWidget.dayKey)
        }
        let todayKey = NativeWidget.dayKey(today)
        let checkedToday = completedDays.contains(todayKey)
        let weekCount = recentKeys.count(where: completedDays.contains)
        let title = habitTitle.isEmpty ? tool.title : habitTitle
        return HStack(spacing: metrics.spacing.md) {
            NativeProgressRing(
                fraction: Double(weekCount) / 7,
                tint: checkedToday ? .mint : .secondary,
                symbol: checkedToday ? "checkmark" : "circle",
                animate: false)
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                HStack(spacing: metrics.spacing.xs) {
                    Text(title)
                        .font(metrics.typography.bar)
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer(minLength: 0)
                    Text(verbatim: "\(weekCount)/7")
                        .font(metrics.typography.keyCap)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HStack(spacing: metrics.spacing.xxs + 1) {
                    ForEach(Array(recentKeys.enumerated()), id: \.offset) { _, key in
                        let done = completedDays.contains(key)
                        let isToday = key == todayKey
                        Circle()
                            .fill(done ? Color.mint : Theme.Colors.textPrimary.opacity(0.14))
                            .frame(width: metrics.scaled(7), height: metrics.scaled(7))
                            .overlay {
                                if isToday {
                                    Circle().strokeBorder(Theme.Colors.textPrimary.opacity(0.6), lineWidth: 1)
                                }
                            }
                    }
                    if span >= 6 {
                        Text(checkedToday ? String(localized: "Checked in") : String(localized: "Click to check in"))
                            .font(metrics.typography.compactKeyCap)
                            .foregroundStyle(.secondary)
                            .padding(.leading, metrics.spacing.xs)
                    }
                }
            }
        }
    }

    private var wordCard: some View {
        let word = NativeWidget.word(on: Date()).capitalized
        let detail = span >= 6
            ? String(localized: "Daily Word") + " · " + CommandID.define.name
            : String(localized: "Daily Word")
        return HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: tool.symbol, tint: tool.tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(word)
                    .font(metrics.typography.bar.leading(.tight))
                    .fontDesign(.serif)
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var breathingCard: some View {
        let snapshot = ProcessRole.current == .main ? widgets.core.timer.snapshot : nil
        if let snapshot, NativeWidget.isBreathing(snapshot),
            let now = ProcessRole.current == .main ? widgets.core.timer.currentTime : nil
        {
            let remaining = snapshot.effectiveRemaining(at: now)
            let total = max(1, snapshot.totalDurationSeconds)
            let fraction = min(1, max(0, 1 - remaining / total))
            let formatted = TimerSnapshot.formatDuration(remaining)
            HStack(spacing: metrics.spacing.md) {
                NativeProgressRing(
                    fraction: fraction, tint: .mint, symbol: "wind",
                    animate: active && snapshot.isRunning && !reduceMotion)
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(verbatim: formatted)
                        .font(metrics.typography.panelTitle)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(snapshot.isRunning ? String(localized: "Inhale · Exhale") : String(localized: "Paused"))
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        } else {
            HStack(spacing: metrics.spacing.md) {
                NativeProgressRing(fraction: 0.25, tint: .mint, symbol: tool.symbol, animate: false)
                VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                    Text(tool.title)
                        .font(metrics.typography.bar)
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text(String(localized: "1 min · Click to begin"))
                        .font(metrics.typography.rowTrailing)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var sensorsCard: some View {
        let mic = sensors?.micActive ?? false
        let cam = sensors?.cameraActive ?? false
        let title: String
        let detail: String
        let symbol: String
        let tint: IconTint
        if let _ = sensors {
            if mic && cam {
                title = String(localized: "Mic & Camera On")
                detail = String(localized: "Active right now")
                symbol = "video.badge.plus"
                tint = .orange
            } else if cam {
                title = String(localized: "Camera Active")
                detail = String(localized: "In use right now")
                symbol = "video.fill"
                tint = .orange
            } else if mic {
                title = String(localized: "Mic Active")
                detail = String(localized: "In use right now")
                symbol = "mic.fill"
                tint = .orange
            } else {
                title = String(localized: "All Clear")
                detail = String(localized: "No mic or camera active")
                symbol = "video.badge.checkmark"
                tint = .mint
            }
        } else {
            title = tool.title
            detail = String(localized: "Checking…")
            symbol = tool.symbol
            tint = tool.tint
        }
        return cardRow(symbol: symbol, tint: tint, title: title, detail: detail)
    }

    private var trashCard: some View {
        let title: String
        let detail: String
        if let trash {
            if trash.itemCount == 0 {
                title = String(localized: "Empty")
                detail = String(localized: "Open Trash")
            } else {
                let formatted = trash.bytes.formatted(.byteCount(style: .file))
                title = trash.capped ? formatted + "+" : formatted
                detail = trash.capped
                    ? String(localized: "\(trash.itemCount)+ items")
                    : (trash.itemCount == 1
                        ? String(localized: "1 item")
                        : String(localized: "\(trash.itemCount) items"))
            }
        } else {
            title = tool.title
            detail = String(localized: "Open in Finder")
        }
        return cardRow(symbol: tool.symbol, tint: tool.tint, title: title, detail: detail)
    }

    // MARK: - Helpers

    private func cardRow(symbol: String, tint: IconTint, title: String, detail: String) -> some View {
        HStack(spacing: metrics.spacing.md) {
            IconTile(symbol: symbol, tint: tint)
                .frame(width: metrics.scaled(28), height: metrics.scaled(28))
            VStack(alignment: .leading, spacing: metrics.spacing.xxs) {
                Text(title)
                    .font(metrics.typography.bar)
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail)
                    .font(metrics.typography.rowTrailing)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
    }

    private func countBadge(_ count: Int, tint: Color) -> some View {
        Text(verbatim: "\(count)")
            .font(metrics.typography.keyCap)
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, metrics.spacing.sm)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func batterySymbol(_ battery: ExtensionWire.BatteryStatus?) -> String {
        guard let battery else { return "powerplug.fill" }
        if battery.isCharging { return "battery.100percent.bolt" }
        switch battery.percentage {
        case ..<15: return "battery.0percent"
        case ..<40: return "battery.25percent"
        case ..<65: return "battery.50percent"
        case ..<90: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var accessibilitySummary: String {
        switch tool {
        case .focus:
            if ProcessRole.current == .main, let snapshot = widgets.core.timer.snapshot {
                let now = widgets.core.timer.currentTime
                let seconds = snapshot.kind == .stopwatch
                    ? snapshot.effectiveElapsed(at: now)
                    : snapshot.effectiveRemaining(at: now)
                return TimerSnapshot.formatDuration(seconds) + " · " + snapshot.kind.displayName
            }
            return String(localized: "Idle")
        case .audio: return outputName ?? ""
        case .battery:
            guard let battery else { return batteryLoaded ? String(localized: "AC Power") : "" }
            return "\(battery.percentage)%" + (battery.isCharging ? ", " + String(localized: "Charging") : "")
        case .reminders:
            switch reminders {
            case .checking: return ""
            case .needsAccess: return String(localized: "Enable Reminders")
            case .count(let count):
                return count == 0
                    ? String(localized: "All Clear")
                    : String(localized: "\(count) due") + ", " + String(localized: "Today & Overdue")
            }
        case .moods: return widgets.core.moodModes.activeMode?.name ?? String(localized: "Normal")
        case .shortcuts: return widgets.selectedShortcut?.name ?? ""
        case .workspace:
            let count = widgets.core.rooms.rooms.count
            return count == 1 ? String(localized: "1 room") : String(localized: "\(count) rooms")
        case .shelf:
            let count = NativeShelf.shared.items.count
            return count == 1 ? String(localized: "1 file held") : String(localized: "\(count) files held")
        case .downloads:
            return downloads.map { ($0.capped ? "500+" : "\($0.count)") + " " + String(localized: "items") } ?? ""
        case .pins:
            guard widgets.settings.clipboardEnabled, ProcessRole.current == .main else {
                return String(localized: "Clipboard Off")
            }
            return "\(widgets.core.clipboardStore.items.count(where: \.isPinned)) " + String(localized: "pinned")
        case .storage:
            guard let disk = storage else { return "" }
            return disk.available.formatted(.byteCount(style: .file, allowedUnits: [.gb, .tb]))
        case .connection:
            return [connection?.ssid, connection?.ipv4].compactMap { $0 }.joined(separator: ", ")
        case .swatches:
            guard let color = widgets.core.launcherUtilities.recentColors.first else { return "" }
            return ColorFormat.primary(for: color).string(for: color)
        case .year:
            return NativeWidget.yearFraction(Date()).formatted(.percent.precision(.fractionLength(0)))
        case .habit:
            let days = Set(UserDefaults.standard.stringArray(forKey: "widget.habitDays") ?? [])
            return days.contains(NativeWidget.dayKey(Date()))
                ? String(localized: "Checked in")
                : String(localized: "Not checked in")
        case .word: return NativeWidget.word(on: Date()).capitalized
        case .capture: return widgets.settings.notesEnabled
            ? String(localized: "Note, Scratchpad, Reminder")
            : String(localized: "Scratchpad, Reminder")
        case .countdown:
            guard deadline > 0 else { return String(localized: "Not set") }
            return Date(timeIntervalSince1970: deadline).formatted(date: .abbreviated, time: .omitted)
        case .today:
            let calendarReady = widgets.settings.calendarEnabled && widgets.core.calendarStore.access == .granted
            if calendarReady,
                let next = widgets.core.calendarCoordinator.cardedMeeting ?? widgets.core.calendarCoordinator.agenda.first
            {
                return next.title
            }
            return widgets.now.formatted(date: .abbreviated, time: .omitted)
        case .daylight:
            guard let place = widgets.settings.weatherPlace,
                let zone = TimeZone(identifier: place.zone),
                let times = NativeWidget.daylight(place, date: Date())
            else { return String(localized: "No city selected") }
            let rise = CalcTimeZone.clockString(times.0, zone: zone, calendar: .current)
            let set = CalcTimeZone.clockString(times.1, zone: zone, calendar: .current)
            return "\(rise) to \(set)"
        case .photo: return photoData.isEmpty ? String(localized: "No photo") : String(localized: "Photo set")
        case .breathing: return String(localized: "1 min")
        case .sensors:
            guard let sensors else { return "" }
            if sensors.micActive && sensors.cameraActive { return String(localized: "Mic & Camera On") }
            if sensors.cameraActive { return String(localized: "Camera Active") }
            if sensors.micActive { return String(localized: "Mic Active") }
            return String(localized: "All Clear")
        case .trash:
            guard let trash else { return String(localized: "Open in Finder") }
            if trash.itemCount == 0 { return String(localized: "Empty") }
            let size = trash.bytes.formatted(.byteCount(style: .file))
            return trash.capped ? size + "+" : size
        }
    }

    private func loadActiveData() async {
        switch tool {
        case .audio:
            let name = await NativeWidgetProbe.defaultOutputName()
            guard !Task.isCancelled else { return }
            outputName = name
        case .battery:
            let status = try? await ExtensionPowerSystem.batteryStatus()
            guard !Task.isCancelled else { return }
            battery = status
            batteryLoaded = true
        case .reminders:
            let summary = await NativeWidgetProbe.remindersToday()
            guard !Task.isCancelled else { return }
            reminders = summary
        case .downloads:
            let summary = await NativeWidgetProbe.recentDownloads()
            guard !Task.isCancelled else { return }
            downloads = summary
        case .storage:
            let summary = await NativeWidgetProbe.rootStorage()
            guard !Task.isCancelled else { return }
            storage = summary
        case .connection:
            let summary = await NativeWidgetProbe.connectionSummary()
            guard !Task.isCancelled else { return }
            connection = summary
        case .sensors:
            let summary = await NativeWidgetProbe.activeSensors()
            guard !Task.isCancelled else { return }
            sensors = summary
        case .trash:
            let summary = await NativeWidgetProbe.trashSummary()
            guard !Task.isCancelled else { return }
            trash = summary
        default:
            break
        }
    }

    private func loadPhoto() async {
        if photoData.isEmpty {
            photoImage = nil
            decodedPhotoData = nil
            return
        }
        if decodedPhotoData == photoData, photoImage != nil { return }
        let data = photoData
        let decoded = await NativeWidgetProbe.thumbnail(from: data, maxPixelSize: 240)
        guard !Task.isCancelled else { return }
        photoImage = decoded
        decodedPhotoData = data
    }

    private static func safePinPreview(_ item: ClipboardItem) -> String {
        switch item.kind {
        case .image:
            return String(localized: "Image")
        case .file:
            guard let path = item.filePath else { return String(localized: "File") }
            return URL(fileURLWithPath: path).lastPathComponent
        case .text:
            guard let raw = item.text else { return String(localized: "Pinned") }
            let head = String(raw.prefix(128))
            let collapsed = head
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let limit = 28
            if collapsed.count > limit || raw.count > 128 {
                return String(collapsed.prefix(limit)) + "…"
            }
            return item.isPreviewTruncated ? collapsed + "…" : collapsed
        }
    }

    private struct PhotoLoadKey: Equatable {
        let active: Bool
        let data: Data
    }
}

// MARK: - Shapes

struct NativeProgressRing: View {
    @Environment(\.metrics) private var metrics
    let fraction: Double
    let tint: Color
    let symbol: String
    var animate = false

    var body: some View {
        let width = metrics.scaled(2.5)
        let clamped = min(1, max(0, fraction))
        return ZStack {
            Circle()
                .strokeBorder(Theme.Colors.textPrimary.opacity(0.14), lineWidth: width)
            Circle()
                .inset(by: width / 2)
                .trim(from: 0, to: clamped)
                .stroke(tint, style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(animate ? .easeOut(duration: 0.25) : nil, value: clamped)
            SymbolImage(name: symbol, size: metrics.scaled(12))
                .foregroundStyle(tint)
        }
        .frame(width: metrics.scaled(30), height: metrics.scaled(30))
        .accessibilityHidden(true)
    }
}

struct NativeProgressBar: View {
    @Environment(\.metrics) private var metrics
    let fraction: Double
    let tint: Color

    var body: some View {
        let clamped = min(1, max(0, fraction))
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.Colors.textPrimary.opacity(0.14))
                Capsule()
                    .fill(tint)
                    .frame(width: max(clamped > 0 ? metrics.scaled(4) : 0, proxy.size.width * clamped))
            }
        }
        .frame(height: metrics.scaled(4))
        .accessibilityHidden(true)
    }
}

struct NativeSolarArc: View {
    let progress: Double
    let isDaytime: Bool

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 4
            let width = max(1, size.width - inset * 2)
            let baseline = size.height - inset
            let amplitude = max(6, size.height - inset * 2.5)

            var horizon = Path()
            horizon.move(to: CGPoint(x: inset, y: baseline))
            horizon.addLine(to: CGPoint(x: inset + width, y: baseline))
            context.stroke(horizon, with: .color(.secondary.opacity(0.35)), lineWidth: 1)

            func point(at t: Double) -> CGPoint {
                CGPoint(
                    x: inset + width * CGFloat(t),
                    y: baseline - CGFloat(sin(t * .pi)) * amplitude)
            }

            var track = Path()
            let steps = 32
            for step in 0...steps {
                let p = point(at: Double(step) / Double(steps))
                if step == 0 { track.move(to: p) } else { track.addLine(to: p) }
            }
            context.stroke(track, with: .color(.orange.opacity(0.22)), lineWidth: 2)

            if isDaytime {
                let clamped = min(1, max(0, progress))
                var elapsed = Path()
                let elapsedSteps = max(1, Int((clamped * Double(steps)).rounded()))
                for step in 0...elapsedSteps {
                    let t = min(clamped, Double(step) / Double(elapsedSteps) * clamped)
                    let p = point(at: t)
                    if step == 0 { elapsed.move(to: p) } else { elapsed.addLine(to: p) }
                }
                context.stroke(
                    elapsed,
                    with: .color(.orange),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round))
                let sun = point(at: clamped)
                let rect = CGRect(x: sun.x - 3.5, y: sun.y - 3.5, width: 7, height: 7)
                context.fill(Path(ellipseIn: rect), with: .color(.orange))
            } else {
                let marker = point(at: progress <= 0 ? 0 : 1)
                let rect = CGRect(x: marker.x - 2.5, y: marker.y - 2.5, width: 5, height: 5)
                context.fill(Path(ellipseIn: rect), with: .color(.indigo.opacity(0.75)))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Off-main Probes

nonisolated enum NativeWidgetProbe {
    enum ReminderSummary: Equatable, Sendable {
        case checking
        case needsAccess
        case count(Int)
    }

    struct DownloadsSummary: Equatable, Sendable {
        let count: Int
        let capped: Bool
        let newestName: String?
        let newestDate: Date?
    }

    struct StorageSummary: Equatable, Sendable {
        let available: Int64
        let total: Int64
    }

    struct ConnectionSummary: Equatable, Sendable {
        let ssid: String?
        let powerOn: Bool
        let ipv4: String?
        let rateMbps: Int
    }

    struct SensorsSummary: Equatable, Sendable {
        let micActive: Bool
        let cameraActive: Bool
    }

    struct TrashSummary: Equatable, Sendable {
        let bytes: Int64
        let itemCount: Int
        let capped: Bool
    }

    @concurrent static func defaultOutputName() async -> String? {
        guard let device = try? AudioHardwareSystem.shared.defaultOutputDevice else { return nil }
        return try? device.name
    }

    @concurrent static func remindersToday() async -> ReminderSummary {
        guard ProcessRole.current == .main else { return .needsAccess }
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            return .needsAccess
        }
        let store = EKEventStore()
        let calendar = Calendar.current
        let startOfTomorrow = calendar.date(
            byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) ?? Date()
        let predicate = store.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: startOfTomorrow, calendars: nil)
        let count = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                let due = reminders?.count(where: { reminder in
                    guard let date = reminder.dueDateComponents.flatMap({ calendar.date(from: $0) }) else {
                        return false
                    }
                    return date < startOfTomorrow
                }) ?? 0
                continuation.resume(returning: due)
            }
        }
        return .count(count)
    }

    @concurrent static func recentDownloads() async -> DownloadsSummary? {
        let limit = 500
        return scanDownloads(limit: limit)
    }

    private static func scanDownloads(limit: Int) -> DownloadsSummary? {
        guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
            let enumerator = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants])
        else { return nil }
        var count = 0
        var capped = false
        var newestName: String?
        var newestDate: Date?
        while let url = enumerator.nextObject() as? URL {
            if count >= limit {
                capped = true
                break
            }
            count += 1
            if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            {
                if newestDate.map({ modified > $0 }) ?? true {
                    newestDate = modified
                    newestName = url.lastPathComponent
                }
            }
        }
        return DownloadsSummary(
            count: count,
            capped: capped,
            newestName: capped ? nil : newestName,
            newestDate: capped ? nil : newestDate)
    }

    @concurrent static func rootStorage() async -> StorageSummary? {
        let root = URL(fileURLWithPath: "/")
        guard let values = try? root.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ]),
            let available = values.volumeAvailableCapacityForImportantUsage,
            let total = values.volumeTotalCapacity,
            total > 0
        else { return nil }
        return StorageSummary(available: available, total: Int64(total))
    }

    @concurrent static func connectionSummary() async -> ConnectionSummary {
        let ipv4 = LauncherUtilitiesService.localIPv4()
        if let wifi = CWWiFiClient.shared().interface() {
            let powerOn = wifi.powerOn()
            let ssid = wifi.ssid()
            let rate = Int(wifi.transmitRate().rounded())
            return ConnectionSummary(ssid: ssid, powerOn: powerOn, ipv4: ipv4, rateMbps: max(0, rate))
        }
        return ConnectionSummary(ssid: nil, powerOn: ipv4 != nil, ipv4: ipv4, rateMbps: 0)
    }

    @concurrent static func activeSensors() async -> SensorsSummary {
        SensorsSummary(micActive: isAnyMicRunning(), cameraActive: isAnyCameraRunning())
    }

    private static func isAnyMicRunning() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
            dataSize > 0
        else { return false }
        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        guard deviceCount > 0 else { return false }
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs)
        guard status == noErr else { return false }

        for deviceID in deviceIDs where hasInputStreams(deviceID) {
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(
                deviceID, &runningAddress, 0, nil, &runningSize, &running) == noErr,
                running != 0
            {
                return true
            }
        }
        return false
    }

    private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
            dataSize >= UInt32(MemoryLayout<AudioBufferList>.size)
        else { return false }
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, buffer) == noErr else {
            return false
        }
        let list = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func isAnyCameraRunning() -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
            dataSize > 0
        else { return false }
        let deviceCount = Int(dataSize) / MemoryLayout<CMIODeviceID>.size
        guard deviceCount > 0 else { return false }
        var deviceIDs = [CMIODeviceID](repeating: 0, count: deviceCount)
        var dataUsed: UInt32 = 0
        guard CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, dataSize, &dataUsed, &deviceIDs) == noErr
        else { return false }

        for deviceID in deviceIDs {
            var running: UInt32 = 0
            var used: UInt32 = 0
            var runningAddress = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            if CMIOObjectGetPropertyData(
                deviceID, &runningAddress, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &used, &running) == noErr,
                running != 0
            {
                return true
            }
        }
        return false
    }

    @concurrent static func trashSummary() async -> TrashSummary? {
        let trashURL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".Trash", directoryHint: .isDirectory)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: trashURL, includingPropertiesForKeys: keys, options: [])
        else { return nil }
        if entries.isEmpty {
            return TrashSummary(bytes: 0, itemCount: 0, capped: false)
        }
        let maxEntries = 5_000
        var scanned = 0
        var totalBytes: Int64 = 0
        var capped = false
        for topItem in entries {
            if Task.isCancelled { return nil }
            let values = try? topItem.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true { continue }
            if values?.isRegularFile == true {
                totalBytes += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
                scanned += 1
                if scanned >= maxEntries { capped = true; break }
                continue
            }
            guard let enumerator = FileManager.default.enumerator(
                at: topItem, includingPropertiesForKeys: keys, options: [])
            else { continue }
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled { return nil }
                let itemValues = try? url.resourceValues(forKeys: Set(keys))
                if itemValues?.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                if itemValues?.isRegularFile == true {
                    totalBytes += Int64(itemValues?.totalFileAllocatedSize ?? itemValues?.fileSize ?? 0)
                    scanned += 1
                    if scanned >= maxEntries { capped = true; break }
                }
            }
            if capped { break }
        }
        return TrashSummary(bytes: totalBytes, itemCount: entries.count, capped: capped)
    }

    @concurrent static func thumbnail(from data: Data, maxPixelSize: Int) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary)
    }
}
