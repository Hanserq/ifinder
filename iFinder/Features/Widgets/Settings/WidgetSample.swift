import SwiftUI

struct WidgetSample: View {
    @Environment(ExtensionCoordinator.self) private var extensions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    let kind: LauncherWidget
    var compact = false
    var span = 3

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        Group {
            if compact {
                VStack(spacing: 4) {
                    IconTile(symbol: kind.symbol, tint: kind.tint).frame(width: 22, height: 22)
                    Text(kind.title(in: extensions)).font(.caption)
                }
            } else if kind.isGraph {
                WidgetGraph(kind: kind, points: Self.samples, span: span)
            } else {
                sample
            }
        }
        .lineLimit(1)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64)
        .background(style.controlFill, in: shape)
        .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var sample: some View {
        switch kind {
        case .native(let card):
            nativeSample(card)
        case .extensionCommand:
            example(String(localized: "Design review"), String(localized: "Reading list"))
        case .aiUsage:
            UsageIndicator(
                reading: .init(
                    provider: .claude,
                    window: .init(
                        id: "five_hour", title: PlanUsage.windowTitle(minutes: 300), usedPercent: 38,
                        duration: PlanUsage.fiveHours, resetsAt: nil),
                    status: nil),
                style: .single)
        case .worldClocks:
            VStack(spacing: 3) {
                clock("London", time: "09:00")
                clock("Tokyo", time: "18:00")
                clock("New York", time: "04:00")
            }
            .font(.callout)
        case .weather:
            HStack {
                SymbolImage(name: kind.symbol, size: 27).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(verbatim: "Dhaka").font(Theme.Typography.bar)
                    Text(verbatim: "24 °C").font(Theme.Typography.panelTitle)
                }
                Spacer(minLength: 0)
            }
        case .flightTracker:
            if let number = FlightNumber(rawValue: "BA282") {
                let now = Date(timeIntervalSince1970: 1_797_386_400)
                let route = FlightRoute(
                    status: "inFlight",
                    origin: .init(iata: "LAX", timeZone: "America/Los_Angeles"),
                    destination: .init(iata: "LHR", timeZone: "Europe/London"),
                    scheduledDeparture: now.addingTimeInterval(-14400),
                    scheduledArrival: now.addingTimeInterval(22500))
                FlightContent(
                    flight: FlightSummary(
                        route: route, number: number, now: now, calendar: .current, locale: .current),
                    span: span)
            }
        case .agenda: example("15:20", String(localized: "Design review"))
        case .notes: example(String(localized: "Weekend plans"), String(localized: "Reading list"))
        case .chatSessions: example(String(localized: "Design review"), String(localized: "Replying"))
        case .nowPlaying:
            PlaybackContent(
                track: .init(
                    target: .init(player: .music, pid: 0), title: "Nocturne", artist: "Frédéric Chopin",
                    playing: true, position: 28, duration: 100, observed: .distantPast),
                active: false, span: span
            ) { _ in }
        case .cpu, .network, .memory: EmptyView()
        }
    }

    /// Static, permission-free gallery previews for all 24 native widgets.
    @ViewBuilder
    private func nativeSample(_ card: NativeWidget) -> some View {
        switch card {
        case .focus:
            HStack(spacing: 9) {
                NativeProgressRing(fraction: 0.65, tint: .orange, symbol: card.symbol)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "25:00").font(.callout.weight(.semibold)).monospacedDigit()
                    Text(String(localized: "Focus") + " · 1/4").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        case .breathing:
            HStack(spacing: 9) {
                NativeProgressRing(fraction: 0.35, tint: .mint, symbol: card.symbol)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.callout.weight(.medium))
                    Text(verbatim: "01:00").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        case .battery:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "82%  ·  5h 10m").font(.callout.weight(.medium)).monospacedDigit()
                    NativeProgressBar(fraction: 0.82, tint: .mint)
                }
                Spacer(minLength: 0)
            }
        case .storage:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "127 GB").font(.callout.weight(.medium)).monospacedDigit()
                    NativeProgressBar(fraction: 0.62, tint: .indigo)
                }
                Spacer(minLength: 0)
            }
        case .year:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(card.title).font(.callout.weight(.medium))
                        Spacer(minLength: 4)
                        Text(verbatim: "68%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    NativeProgressBar(fraction: 0.68, tint: .blue)
                }
            }
        case .swatches:
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(red: 1, green: 0.42, blue: 0.21))
                    .frame(width: 26, height: 26)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Theme.Colors.cardStroke, lineWidth: 1))
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "#FF6B35").font(.callout.weight(.medium)).monospacedDigit()
                    HStack(spacing: 4) {
                        Circle().fill(Color(red: 1, green: 0.42, blue: 0.21)).frame(width: 7, height: 7)
                        Circle().fill(Color(red: 0.23, green: 0.51, blue: 0.96)).frame(width: 7, height: 7)
                        Circle().fill(Color(red: 0.16, green: 0.72, blue: 0.53)).frame(width: 7, height: 7)
                    }
                }
                Spacer(minLength: 0)
            }
        case .daylight:
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.callout.weight(.medium))
                    Text(verbatim: "06:08 → 18:22").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                NativeSolarArc(progress: 0.58, isDaytime: true)
                    .frame(width: 54, height: 28)
            }
        case .habit:
            HStack(spacing: 9) {
                NativeProgressRing(fraction: 5.0 / 7.0, tint: .mint, symbol: "checkmark")
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(card.title).font(.callout.weight(.medium))
                        Spacer(minLength: 4)
                        Text(verbatim: "5/7").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 3) {
                        ForEach(0..<7, id: \.self) { index in
                            Circle()
                                .fill(index < 5 ? Color.mint : Theme.Colors.textPrimary.opacity(0.14))
                                .frame(width: 6, height: 6)
                        }
                    }
                }
            }
        case .today:
            HStack(spacing: 9) {
                VStack(spacing: 0) {
                    Text(Calendar.current.shortWeekdaySymbols[2].uppercased()).font(.system(size: 7, weight: .bold)).foregroundStyle(.red)
                    Text(verbatim: "29").font(.system(size: 13, weight: .semibold, design: .rounded))
                }
                .frame(width: 26, height: 26)
                .background(
                    Theme.Colors.controlSurface,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Theme.Colors.cardStroke, lineWidth: 1))
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Design review")).font(.callout.weight(.medium))
                    Text(verbatim: "15:20").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        case .word:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Serendipity").font(.callout.weight(.medium)).fontDesign(.serif)
                    Text(card.title).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        case .sensors:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.callout.weight(.medium))
                    Text(card.sample).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        case .trash:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.callout.weight(.medium))
                    Text(verbatim: card.sample).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        default:
            HStack(spacing: 9) {
                IconTile(symbol: card.symbol, tint: card.tint).frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.callout.weight(.medium))
                    Text(card.sample).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func example(_ first: String, _ second: String) -> some View {
        HStack {
            IconTile(symbol: kind.symbol, tint: kind.tint).frame(width: 28, height: 28)
            lines(first, second)
        }
    }

    private func lines(_ first: String, _ second: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(first).fontWeight(.medium)
            Text(second).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func clock(_ name: String, time: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(time).monospacedDigit()
        }
    }

    private static let samples: [WidgetMetrics] = {
        let start = ContinuousClock.now
        var previous: WidgetCounters?
        var busy: UInt32 = 0
        var download: UInt64 = 0
        var upload: UInt64 = 0
        return (0...WidgetHistory.seconds).map { second in
            let t = Double(second)
            let pulse = pow(sin(t / 7), 8)
            busy += UInt32(20 + 12 * sin(t) + 58 * pulse)
            download += UInt64(350_000 + 320_000 * sin(2 * t) + 3_000_000 * pulse)
            upload += UInt64(170_000 + 130_000 * cos(3 * t) + 2_000_000 * pow(cos(t / 5), 8))
            let total: UInt64 = 16 << 30
            let used = UInt64(Double(total) * (0.47 + t / 290 + 0.04 * cos(t / 2)))
            let current = WidgetCounters(
                time: start + .seconds(second),
                cpu: .init(user: busy, system: 0, idle: UInt32((second + 1) * 100) - busy, nice: 0),
                memory: .init(used: used, total: total), links: [1: .init(received: download, sent: upload)])
            defer { previous = current }
            return WidgetMetrics(current, since: previous)
        }
    }()
}
