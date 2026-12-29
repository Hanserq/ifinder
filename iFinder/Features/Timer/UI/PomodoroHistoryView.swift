import SwiftUI

private enum FocusMetric: CaseIterable {
    case productivity, rest, distraction

    var title: String {
        switch self {
        case .productivity: String(localized: "Productivity")
        case .rest: String(localized: "Break")
        case .distraction: String(localized: "Distraction")
        }
    }

    var symbol: String {
        switch self {
        case .productivity: "flame.fill"
        case .rest: "cup.and.saucer.fill"
        case .distraction: "pause.fill"
        }
    }

    var tint: Color {
        switch self {
        case .productivity: .green
        case .rest: .blue
        case .distraction: .orange
        }
    }

    func seconds(_ day: PomodoroDay) -> Int {
        switch self {
        case .productivity: day.productivitySeconds
        case .rest: day.breakSeconds
        case .distraction: day.distractionSeconds
        }
    }

    func duration(_ day: PomodoroDay) -> String {
        Duration.seconds(seconds(day)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, zeroValueUnits: .show(length: 1)))
    }

    func intensity(_ day: PomodoroDay) -> Int {
        switch seconds(day) {
        case ...0: 0
        case ..<1_800: 1
        case ..<3_600: 2
        case ..<7_200: 3
        default: 4
        }
    }
}

struct PomodoroHistoryView: View {
    let service: TimerService
    let calendar: Calendar
    @State private var metric = FocusMetric.productivity
    @State private var selected: Date?
    @State private var hovered: Date?
    @State private var showingSettings = false
    @State private var today = Date.now
    @State private var yearOffset = 0
    @FocusState private var focused: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private static let side: CGFloat = 17
    private static let spacing: CGFloat = 4

    private var end: Date {
        PomodoroHistory.pageEnd(today: today, offset: yearOffset, calendar: calendar)
    }

    private var selectedDay: Date { calendar.startOfDay(for: selected ?? end) }

    var body: some View {
        let weeks = PomodoroHistory.weeks(endingAt: end, calendar: calendar)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Label("Focus History", systemImage: "chart.bar.xaxis")
                    .font(.title2.bold())
                Spacer()
                Button("Today") {
                    yearOffset = 0
                    selected = nil
                    hovered = nil
                    focused = true
                }
                Button {
                    showingSettings.toggle()
                } label: {
                    Label("Settings", systemImage: "slider.horizontal.3")
                }
                .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
                    PomodoroDefaultsView(service: service)
                }
            }
            HStack {
                dateRange(weeks: weeks)
                Spacer()
                Picker("History", selection: $metric) {
                    ForEach(FocusMetric.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
            }
            activityGrid(weeks: weeks)
            HStack(spacing: 5) {
                Text("Paused time counts as distraction.")
                Spacer()
                Text("Less")
                ForEach(0...4, id: \.self) { value in
                    tile(intensity: value, selected: false)
                        .frame(width: 12, height: 12)
                        .accessibilityHidden(true)
                }
                Text("More")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            PomodoroDayDetails(
                service: service, date: hovered ?? selectedDay,
                isToday: calendar.isDate(hovered ?? selectedDay, inSameDayAs: today))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            today = Date.now
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            today = Date.now
        }
    }

    private func dateRange(weeks: [[Date?]]) -> some View {
        let first = weeks.first?.compactMap { $0 }.first ?? end
        let range = first.formatted(.dateTime.month(.abbreviated).year())
            + " – " + end.formatted(.dateTime.month(.abbreviated).year())
        return HStack(spacing: 6) {
            Button {
                yearOffset -= 1
                selected = nil
                hovered = nil
            } label: {
                Image(systemName: "chevron.left")
            }
            .accessibilityLabel(Text("Previous year"))
            Text(range).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            Button {
                yearOffset += 1
                selected = nil
                hovered = nil
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(yearOffset >= 0)
            .accessibilityLabel(Text("Next year"))
        }
        .buttonStyle(.borderless)
    }

    private func activityGrid(weeks: [[Date?]]) -> some View {
        let days = weeks.flatMap { $0 }.compactMap { $0 }
        let labels = calendar.shortStandaloneWeekdaySymbols
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: Self.spacing) {
                Color.clear.frame(height: Self.side)
                ForEach(0..<7, id: \.self) { row in
                    Text(labels[(calendar.firstWeekday - 1 + row) % 7])
                        .frame(height: Self.side)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()
            .accessibilityHidden(true)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: Self.spacing) {
                        ForEach(weeks.indices, id: \.self) { index in
                            weekColumn(weeks[index])
                        }
                    }
                    .padding(.leading, 3)
                    .padding(.trailing, 14)
                    .padding(.bottom, 8)
                }
                .defaultScrollAnchor(.trailing)
                .focusable()
                .focused($focused)
                .onMoveCommand { direction in
                    guard let index = days.firstIndex(of: selectedDay) else { return }
                    let step: Int =
                        switch direction {
                        case .left: -7
                        case .right: 7
                        case .up: -1
                        case .down: 1
                        @unknown default: 0
                        }
                    if days.indices.contains(index + step) {
                        hovered = nil
                        selected = days[index + step]
                    }
                }
                .onChange(of: selectedDay, initial: true) { _, new in
                    proxy.scrollTo(new)
                }
            }
        }
        .frame(height: 186, alignment: .top)
    }

    private func weekColumn(_ week: [Date?]) -> some View {
        let month = week.compactMap { $0 }.first { calendar.component(.day, from: $0) == 1 }
        return VStack(spacing: Self.spacing) {
            Color.clear.frame(width: Self.side, height: Self.side)
                .overlay(alignment: .leading) {
                    if let month {
                        Text(month, format: .dateTime.month(.abbreviated))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            ForEach(week.indices, id: \.self) { index in
                if let date = week[index] {
                    dayButton(date)
                } else {
                    Color.clear.frame(width: Self.side, height: Self.side)
                }
            }
        }
    }

    private func dayButton(_ date: Date) -> some View {
        _ = service.historyRevision
        let stats = service.focusHistory.day(on: date, calendar: calendar)
        let description = date.formatted(date: .complete, time: .omitted)
            + " · " + metric.title + " " + metric.duration(stats)
        return Button {
            selected = date
            focused = true
        } label: {
            tile(intensity: metric.intensity(stats), selected: date == (hovered ?? selectedDay))
                .frame(width: Self.side, height: Self.side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            if inside { hovered = date } else if hovered == date { hovered = nil }
        }
        .accessibilityLabel(description)
        .accessibilityAddTraits(date == selectedDay ? .isSelected : [])
        .help(description)
        .id(date)
    }

    private func tile(intensity: Int, selected: Bool) -> some View {
        let color = intensity == 0 ? Color.secondary.opacity(0.14) : metric.tint.opacity(Double(intensity) / 4)
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        return shape.fill(color)
            .overlay(shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0.08)))
            .overlay(shape.inset(by: -1).stroke(.primary, lineWidth: selected ? 2 : 0))
    }
}

/// Observe the live seconds only here. The year grid refreshes at checkpoints and transitions.
private struct PomodoroDayDetails: View {
    let service: TimerService
    let date: Date
    let isToday: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(date, format: .dateTime.weekday(.wide).month(.wide).day().year())
                .font(.headline)
            if isToday, service.snapshot?.kind.isPomodoro == true {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    cards(day: service.focusDay(on: date))
                }
            } else {
                cards(day: service.focusDay(on: date))
            }
        }
    }

    private func cards(day: PomodoroDay) -> some View {
        HStack(spacing: 10) {
            ForEach(FocusMetric.allCases, id: \.self) { item in
                VStack(alignment: .leading, spacing: 5) {
                    Label(item.title, systemImage: item.symbol)
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                    Text(item.duration(day))
                        .font(.system(.title3, design: .rounded, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(item.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct PomodoroDefaultsView: View {
    let service: TimerService

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Next session").font(.headline)
            duration("Focus", \.workMinutes)
            duration("Short Break", \.shortBreakMinutes)
            duration("Long Break", \.longBreakMinutes)
            Stepper(value: binding(\.roundsBeforeLongBreak), in: PomodoroConfig.allowedRange) {
                HStack {
                    Text("Long break every")
                    Spacer()
                    Text(service.pomodoroDefaults.roundsBeforeLongBreak, format: .number)
                }
            }
            Divider()
            Button("Reset") { service.setPomodoroDefaults(.default) }
        }
        .monospacedDigit()
        .padding(18)
        .frame(width: 336)
    }

    private func duration(_ title: LocalizedStringKey, _ path: WritableKeyPath<PomodoroConfig, Int>) -> some View {
        Stepper(value: binding(path), in: PomodoroConfig.allowedRange) {
            HStack {
                Text(title)
                Spacer()
                Text("\(service.pomodoroDefaults[keyPath: path]) Minutes")
            }
        }
    }

    private func binding(_ path: WritableKeyPath<PomodoroConfig, Int>) -> Binding<Int> {
        Binding {
            service.pomodoroDefaults[keyPath: path]
        } set: { value in
            var next = service.pomodoroDefaults
            next[keyPath: path] = value
            service.setPomodoroDefaults(next)
        }
    }
}
