import AppKit
import EventKit
import Observation
import SwiftUI

/// On-demand native utility windows (Reminders, Quick Event, External Drives).
/// Window controllers and state are torn down on close so closed tools retain zero memory.
@MainActor
enum NativeToolWindow {
    enum Kind: String, CaseIterable, Sendable {
        case remind, event, drives

        var title: String {
            switch self {
            case .remind: String(localized: "Reminders")
            case .event: String(localized: "Quick Event")
            case .drives: String(localized: "External Drives")
            }
        }

        var contentSize: CGSize {
            switch self {
            case .remind: CGSize(width: 440, height: 500)
            case .event: CGSize(width: 430, height: 420)
            case .drives: CGSize(width: 460, height: 360)
            }
        }

        var minimumSize: CGSize {
            switch self {
            case .remind: CGSize(width: 340, height: 340)
            case .event: CGSize(width: 360, height: 360)
            case .drives: CGSize(width: 360, height: 260)
            }
        }

        var autosaveName: String {
            "NativeToolWindow.\(rawValue)"
        }
    }

    private static var controllers: [Kind: AppWindowController] = [:]
    private static var inputs: [Kind: ToolInputState] = [:]

    static func open(_ kind: Kind, input: String = "", core: AppCore) {
        core.paletteCoordinator.hidePalette(restoreFocus: false)

        if let existing = controllers[kind] {
            if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inputs[kind]?.apply(input)
            }
            existing.focus()
            return
        }

        let inputState = ToolInputState(initial: input)
        inputs[kind] = inputState

        let controller = AppWindowController(
            title: kind.title,
            contentSize: kind.contentSize,
            minimumSize: kind.minimumSize,
            resizable: true,
            autosaveName: kind.autosaveName,
            activation: core.activationPolicy,
            closesOnEscape: true,
            activatesIgnoringOtherApps: true,
            onKeyDown: { event in
                guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                    event.charactersIgnoringModifiers?.lowercased() == "w",
                    let window = controllers[kind]?.nsWindow,
                    window.attachedSheet == nil
                else { return false }
                window.close()
                return true
            },
            onClose: {
                controllers[kind] = nil
                inputs[kind] = nil
            }
        )
        controllers[kind] = controller

        controller.show {
            switch kind {
            case .remind:
                RemindersToolView(inputState: inputState)
            case .event:
                QuickEventToolView(inputState: inputState)
            case .drives:
                ExternalDrivesToolView()
            }
        }
    }
}

@MainActor
@Observable
private final class ToolInputState {
    var text: String
    private(set) var revision = 0

    init(initial: String) {
        text = initial.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func apply(_ raw: String) {
        text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        revision += 1
    }
}

// MARK: - Shared Tool Chrome

private struct ToolSurfaceChrome<Content: View>: View {
    let title: String
    let symbol: String
    let headerTrailing: () -> AnyView
    @ViewBuilder let content: (SettingsSurfaceStyle) -> Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    init(
        title: String,
        symbol: String,
        @ViewBuilder headerTrailing: @escaping () -> some View = { EmptyView() },
        @ViewBuilder content: @escaping (SettingsSurfaceStyle) -> Content
    ) {
        self.title = title
        self.symbol = symbol
        self.headerTrailing = { AnyView(headerTrailing()) }
        self.content = content
    }

    private var style: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.md) {
                Spacer().frame(width: 56)
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(Theme.Typography.panelTitle)
                }
                Spacer()
                headerTrailing()
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.md)

            Rectangle()
                .fill(style.hairlineColor)
                .frame(height: style.hairlineWidth)
                .accessibilityHidden(true)

            content(style)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(style.detailBackgroundColor)
    }
}

private struct ToolPermissionGateView: View {
    let symbol: String
    let tint: IconTint
    let title: LocalizedStringResource
    let message: LocalizedStringResource
    let isNotDetermined: Bool
    let settingsURL: String
    let requestButtonTitle: LocalizedStringResource
    let onRequest: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.lg) {
            SettingsSymbolTile(symbol: symbol, tint: tint, scale: .feature)
            VStack(spacing: Theme.Spacing.xs) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isNotDetermined {
                Button(requestButtonTitle, action: onRequest)
                    .buttonStyle(.borderedProminent)
            } else {
                HStack(spacing: Theme.Spacing.sm) {
                    Button("Open Privacy Settings") {
                        if let url = URL(string: settingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Check Again", action: onRefresh)
                }
            }
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Reminders Tool

private struct ReminderSnapshot: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let listTitle: String
    let listID: String
    let dueDate: Date?
    let hasTime: Bool
    let isCompleted: Bool
    let isDueTodayOrOverdue: Bool
    let isOverdue: Bool
}

private struct CalendarOption: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
}

private enum ReminderFilter: String, CaseIterable {
    case all, today

    var title: LocalizedStringResource {
        switch self {
        case .all: "All Incomplete"
        case .today: "Today & Overdue"
        }
    }
}

private struct RemindersToolView: View {
    let inputState: ToolInputState
    @State private var authStatus = EKEventStore.authorizationStatus(for: .reminder)
    @State private var store: EKEventStore?
    @State private var reminders: [ReminderSnapshot] = []
    @State private var writableLists: [CalendarOption] = []
    @State private var selectedListID = ""
    @State private var filter: ReminderFilter = .all
    @State private var newTitle = ""
    @State private var includeDueDate = false
    @State private var dueDate = Self.nextHour()
    @State private var isLoading = false
    @State private var isRequesting = false
    @State private var reloadGeneration = 0
    @State private var reloadTask: Task<Void, Never>?
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @FocusState private var titleFocused: Bool

    private var visibleReminders: [ReminderSnapshot] {
        switch filter {
        case .all: reminders
        case .today: reminders.filter(\.isDueTodayOrOverdue)
        }
    }

    var body: some View {
        ToolSurfaceChrome(title: NativeToolWindow.Kind.remind.title, symbol: "checklist") {
            if authStatus == .fullAccess {
                Button {
                    scheduleReload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .help(Text("Refresh reminders"))
                .accessibilityLabel(Text("Refresh reminders"))
            }
        } content: { style in
            switch authStatus {
            case .fullAccess:
                authorizedBody(style: style)
            case .notDetermined:
                ToolPermissionGateView(
                    symbol: "checklist",
                    tint: .orange,
                    title: "Allow Reminders Access",
                    message:
                        "iFinder reads and creates reminders directly on this Mac only after you grant permission.",
                    isNotDetermined: true,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders",
                    requestButtonTitle: "Allow Reminders Access",
                    onRequest: {
                        guard !isRequesting else { return }
                        isRequesting = true
                        Task {
                            let granted = (try? await EKEventStore().requestFullAccessToReminders()) ?? false
                            isRequesting = false
                            authStatus = EKEventStore.authorizationStatus(for: .reminder)
                            if granted || authStatus == .fullAccess {
                                prepareStoreAndLoad()
                            }
                        }
                    },
                    onRefresh: refreshAuthorization
                )
            default:
                ToolPermissionGateView(
                    symbol: "checklist",
                    tint: .orange,
                    title: "Reminders Access Needed",
                    message:
                        "Enable Reminders access for iFinder in System Settings › Privacy & Security › Reminders.",
                    isNotDetermined: false,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders",
                    requestButtonTitle: "Allow Reminders Access",
                    onRequest: {},
                    onRefresh: refreshAuthorization
                )
            }
        }
        .onAppear {
            if !inputState.text.isEmpty && newTitle.isEmpty {
                newTitle = inputState.text
            }
            refreshAuthorization()
        }
        .onChange(of: inputState.revision) { _, _ in
            if !inputState.text.isEmpty {
                newTitle = inputState.text
                titleFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            guard authStatus == .fullAccess, store != nil else { return }
            scheduleReload()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let current = EKEventStore.authorizationStatus(for: .reminder)
            if current != authStatus {
                authStatus = current
                if current == .fullAccess { prepareStoreAndLoad() }
            }
        }
        .onDisappear {
            reloadTask?.cancel()
            reloadTask = nil
        }
    }

    private func authorizedBody(style: SettingsSurfaceStyle) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.sm) {
                    TextField("New Reminder…", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                        .focused($titleFocused)
                        .onSubmit { addReminder() }
                    Button("Add") { addReminder() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || writableLists.isEmpty)
                }

                HStack(spacing: Theme.Spacing.md) {
                    Toggle("Due", isOn: $includeDueDate)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                    if includeDueDate {
                        DatePicker(
                            "Due Date",
                            selection: $dueDate,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    Spacer()
                    if writableLists.count > 1 {
                        Picker("List", selection: $selectedListID) {
                            ForEach(writableLists) { list in
                                Text(verbatim: list.title).tag(list.id)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: 140)
                    }
                }

                if writableLists.isEmpty {
                    Text("No writable reminder list is available on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let feedback {
                    Label(feedback, systemImage: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? Color.orange : Color.secondary)
                }
            }
            .padding(Theme.Spacing.lg)
            .background(style.cardFill)

            Rectangle()
                .fill(style.hairlineColor)
                .frame(height: style.hairlineWidth)
                .accessibilityHidden(true)

            Picker("Filter", selection: $filter) {
                ForEach(ReminderFilter.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.sm)

            if isLoading && reminders.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleReminders.isEmpty {
                VStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(filter == .today ? "Nothing due today" : "All caught up")
                        .font(.headline)
                    Text(
                        filter == .today
                            ? "Switch to All Incomplete to see undated reminders."
                            : "Add a reminder above to get started."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(Theme.Spacing.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: Theme.Spacing.xs) {
                        ForEach(visibleReminders) { item in
                            ReminderRow(item: item, style: style) {
                                toggleComplete(item)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.bottom, Theme.Spacing.lg)
                }
            }
        }
    }

    private func refreshAuthorization() {
        authStatus = EKEventStore.authorizationStatus(for: .reminder)
        if authStatus == .fullAccess {
            prepareStoreAndLoad()
        } else {
            reloadTask?.cancel()
            reloadTask = nil
            reloadGeneration += 1
            isLoading = false
            store = nil
            reminders = []
            writableLists = []
        }
    }

    private func prepareStoreAndLoad() {
        if store == nil {
            store = EKEventStore()
        }
        scheduleReload(focusTitleAfter: true)
    }

    private func scheduleReload(focusTitleAfter: Bool = false) {
        reloadTask?.cancel()
        reloadGeneration += 1
        let generation = reloadGeneration
        reloadTask = Task {
            await reload(generation: generation)
            if focusTitleAfter, !Task.isCancelled, generation == reloadGeneration {
                titleFocused = true
            }
        }
    }

    private func reload(generation: Int) async {
        guard let store, authStatus == .fullAccess, !Task.isCancelled else { return }
        isLoading = true
        let calendars = store.calendars(for: .reminder)
        let writable = calendars
            .filter(\.allowsContentModifications)
            .map { CalendarOption(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        guard !Task.isCancelled, generation == reloadGeneration else { return }
        writableLists = writable
        if !writable.contains(where: { $0.id == selectedListID }) {
            selectedListID = store.defaultCalendarForNewReminders()?.calendarIdentifier
                ?? writable.first?.id ?? ""
        }

        let predicate = store.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: nil, calendars: nil
        )
        let fetched: [ReminderSnapshot] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { found in
                let calendar = Calendar.current
                let startOfToday = calendar.startOfDay(for: Date())
                let endOfToday = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday
                let snapshots = (found ?? []).map { reminder -> ReminderSnapshot in
                    let components = reminder.dueDateComponents
                    let dueDate = components.flatMap { calendar.date(from: $0) }
                    let hasTime = components?.hour != nil && components?.minute != nil
                    let isDueTodayOrOverdue = dueDate.map { $0 < endOfToday } ?? false
                    let isOverdue = dueDate.map { hasTime ? $0 < Date() : $0 < startOfToday } ?? false
                    return ReminderSnapshot(
                        id: reminder.calendarItemIdentifier,
                        title: reminder.title ?? "",
                        listTitle: reminder.calendar?.title ?? "",
                        listID: reminder.calendar?.calendarIdentifier ?? "",
                        dueDate: dueDate,
                        hasTime: hasTime,
                        isCompleted: reminder.isCompleted,
                        isDueTodayOrOverdue: isDueTodayOrOverdue,
                        isOverdue: isOverdue
                    )
                }
                continuation.resume(returning: snapshots)
            }
        }
        guard !Task.isCancelled, generation == reloadGeneration else { return }

        reminders = fetched.sorted { lhs, rhs in
            switch (lhs.dueDate, rhs.dueDate) {
            case (let l?, let r?):
                if l != r { return l < r }
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                break
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        isLoading = false
    }

    private func addReminder() {
        guard let store, authStatus == .fullAccess else { return }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let targetCalendar = store.calendar(withIdentifier: selectedListID)
            ?? store.defaultCalendarForNewReminders(),
            targetCalendar.allowsContentModifications
        else {
            feedback = String(localized: "No writable reminder list is available.")
            feedbackIsError = true
            return
        }

        let reminder = EKReminder(eventStore: store)
        reminder.title = trimmed
        reminder.calendar = targetCalendar
        if includeDueDate {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute], from: dueDate
            )
        }

        do {
            try store.save(reminder, commit: true)
            newTitle = ""
            feedback = String(localized: "Added to \(targetCalendar.title).")
            feedbackIsError = false
            scheduleReload()
        } catch {
            feedback = String(localized: "Couldn't save reminder: \(error.localizedDescription)")
            feedbackIsError = true
        }
    }

    private func toggleComplete(_ item: ReminderSnapshot) {
        guard let store, authStatus == .fullAccess else { return }
        guard let reminder = store.calendarItem(withIdentifier: item.id) as? EKReminder else {
            feedback = String(localized: "Reminder is no longer available.")
            feedbackIsError = true
            scheduleReload()
            return
        }
        reminder.isCompleted.toggle()
        do {
            try store.save(reminder, commit: true)
            feedback = reminder.isCompleted
                ? String(localized: "Completed \"\(item.title)\".")
                : String(localized: "Marked \"\(item.title)\" incomplete.")
            feedbackIsError = false
            scheduleReload()
        } catch {
            feedback = String(localized: "Couldn't update reminder: \(error.localizedDescription)")
            feedbackIsError = true
        }
    }

    private static func nextHour() -> Date {
        let now = Date()
        let cal = Calendar.current
        var components = cal.dateComponents([.year, .month, .day, .hour], from: now)
        components.hour = (components.hour ?? 0) + 1
        return cal.date(from: components) ?? now.addingTimeInterval(3600)
    }
}

private struct ReminderRow: View {
    let item: ReminderSnapshot
    let style: SettingsSurfaceStyle
    let onToggle: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Button(action: onToggle) {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(item.isCompleted ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                item.isCompleted
                    ? Text("Mark \(item.title) incomplete")
                    : Text("Complete \(item.title)")
            )

            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(verbatim: item.title)
                    .font(.callout.weight(.medium))
                    .strikethrough(item.isCompleted)
                    .foregroundStyle(item.isCompleted ? .secondary : .primary)
                    .lineLimit(2)

                HStack(spacing: Theme.Spacing.sm) {
                    if let dueDate = item.dueDate {
                        Text(
                            dueDate,
                            format: item.hasTime
                                ? .dateTime.month(.abbreviated).day().hour().minute()
                                : .dateTime.month(.abbreviated).day()
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(item.isOverdue ? Color.orange : .secondary)
                    }
                    if !item.listTitle.isEmpty {
                        Text(verbatim: item.listTitle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm)
        .background(style.cardFill, in: shape)
        .overlay(shape.strokeBorder(style.cardStroke, lineWidth: style.cardStrokeWidth))
    }
}

// MARK: - Quick Calendar Event Tool

private struct QuickEventToolView: View {
    let inputState: ToolInputState
    @State private var authStatus = EKEventStore.authorizationStatus(for: .event)
    @State private var store: EKEventStore?
    @State private var calendars: [CalendarOption] = []
    @State private var selectedCalendarID = ""
    @State private var title = ""
    @State private var location = ""
    @State private var notes = ""
    @State private var isAllDay = false
    @State private var startDate = Self.nextHalfHour()
    @State private var durationMinutes = 30
    @State private var isRequesting = false
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var savedEventDate: Date?
    @FocusState private var titleFocused: Bool

    private let durations = [15, 30, 45, 60, 90, 120]

    var body: some View {
        ToolSurfaceChrome(title: NativeToolWindow.Kind.event.title, symbol: "calendar.badge.plus") {
            style in
            switch authStatus {
            case .fullAccess:
                authorizedForm(style: style)
            case .notDetermined:
                ToolPermissionGateView(
                    symbol: "calendar.badge.plus",
                    tint: .red,
                    title: "Allow Calendar Access",
                    message:
                        "iFinder creates events in Apple Calendar only after you grant access and click Save Event.",
                    isNotDetermined: true,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars",
                    requestButtonTitle: "Allow Calendar Access",
                    onRequest: {
                        guard !isRequesting else { return }
                        isRequesting = true
                        Task {
                            let granted = (try? await EKEventStore().requestFullAccessToEvents()) ?? false
                            isRequesting = false
                            authStatus = EKEventStore.authorizationStatus(for: .event)
                            if granted || authStatus == .fullAccess {
                                prepareStore()
                            }
                        }
                    },
                    onRefresh: refreshAuthorization
                )
            default:
                ToolPermissionGateView(
                    symbol: "calendar.badge.plus",
                    tint: .red,
                    title: "Calendar Access Needed",
                    message:
                        "Enable Calendar access for iFinder in System Settings › Privacy & Security › Calendars.",
                    isNotDetermined: false,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars",
                    requestButtonTitle: "Allow Calendar Access",
                    onRequest: {},
                    onRefresh: refreshAuthorization
                )
            }
        }
        .onAppear {
            if !inputState.text.isEmpty && title.isEmpty {
                title = inputState.text
            }
            refreshAuthorization()
        }
        .onChange(of: inputState.revision) { _, _ in
            if !inputState.text.isEmpty {
                title = inputState.text
                titleFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let current = EKEventStore.authorizationStatus(for: .event)
            if current != authStatus {
                authStatus = current
                if current == .fullAccess { prepareStore() }
            }
        }
    }

    private func authorizedForm(style: SettingsSurfaceStyle) -> some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .focused($titleFocused)
                        .onSubmit { saveEvent() }
                    Toggle("All-day", isOn: $isAllDay)
                    DatePicker(
                        "Starts",
                        selection: $startDate,
                        displayedComponents: isAllDay ? [.date] : [.date, .hourAndMinute]
                    )
                    if !isAllDay {
                        Picker("Duration", selection: $durationMinutes) {
                            ForEach(durations, id: \.self) { mins in
                                Text(durationLabel(mins)).tag(mins)
                            }
                        }
                    }
                    if !calendars.isEmpty {
                        Picker("Calendar", selection: $selectedCalendarID) {
                            ForEach(calendars) { calendar in
                                Text(verbatim: calendar.title).tag(calendar.id)
                            }
                        }
                    }
                }

                Section {
                    TextField("Location", text: $location)
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Rectangle()
                .fill(style.hairlineColor)
                .frame(height: style.hairlineWidth)
                .accessibilityHidden(true)

            VStack(spacing: Theme.Spacing.sm) {
                if let feedback {
                    HStack(spacing: Theme.Spacing.sm) {
                        Label(
                            feedback,
                            systemImage: feedbackIsError
                                ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? Color.orange : Color.secondary)
                        Spacer()
                        if let savedEventDate, !feedbackIsError {
                            Button("Open Calendar") {
                                let seconds = savedEventDate.timeIntervalSinceReferenceDate
                                if let url = URL(string: "calshow:\(seconds)") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                HStack {
                    Text(
                        calendars.isEmpty
                            ? "No writable calendar is available on this Mac."
                            : "Saved only when you click Save Event."
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Save Event") { saveEvent() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(
                            title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || calendars.isEmpty
                        )
                }
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.md)
            .background(style.cardFill)
        }
    }

    private func durationLabel(_ minutes: Int) -> String {
        switch minutes {
        case 60: String(localized: "1 hour")
        case 90: String(localized: "1.5 hours")
        case 120: String(localized: "2 hours")
        default: String(localized: "\(minutes) min")
        }
    }

    private func refreshAuthorization() {
        authStatus = EKEventStore.authorizationStatus(for: .event)
        if authStatus == .fullAccess {
            prepareStore()
        } else {
            store = nil
            calendars = []
        }
    }

    private func prepareStore() {
        let activeStore = store ?? EKEventStore()
        store = activeStore
        let writable = activeStore.calendars(for: .event)
            .filter(\.allowsContentModifications)
            .map { CalendarOption(id: $0.calendarIdentifier, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        calendars = writable
        if !writable.contains(where: { $0.id == selectedCalendarID }) {
            selectedCalendarID = activeStore.defaultCalendarForNewEvents?.calendarIdentifier
                ?? writable.first?.id ?? ""
        }
        titleFocused = true
    }

    private func saveEvent() {
        guard let store, authStatus == .fullAccess else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        guard let calendar = store.calendar(withIdentifier: selectedCalendarID)
            ?? store.defaultCalendarForNewEvents,
            calendar.allowsContentModifications
        else {
            feedback = String(localized: "No writable calendar is available.")
            feedbackIsError = true
            return
        }

        let event = EKEvent(eventStore: store)
        event.title = trimmedTitle
        event.calendar = calendar
        event.isAllDay = isAllDay
        if isAllDay {
            let dayStart = Calendar.current.startOfDay(for: startDate)
            event.startDate = dayStart
            event.endDate = dayStart
        } else {
            event.startDate = startDate
            event.endDate = startDate.addingTimeInterval(TimeInterval(durationMinutes * 60))
        }
        let cleanLocation = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLocation.isEmpty { event.location = cleanLocation }
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNotes.isEmpty { event.notes = cleanNotes }

        do {
            try store.save(event, span: .thisEvent, commit: true)
            savedEventDate = event.startDate
            feedback = String(localized: "Saved \"\(trimmedTitle)\" to \(calendar.title).")
            feedbackIsError = false
            title = ""
            location = ""
            notes = ""
        } catch {
            feedback = String(localized: "Couldn't save event: \(error.localizedDescription)")
            feedbackIsError = true
        }
    }

    private static func nextHalfHour() -> Date {
        let now = Date()
        let cal = Calendar.current
        var components = cal.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let minute = components.minute ?? 0
        if minute < 30 {
            components.minute = 30
        } else {
            components.hour = (components.hour ?? 0) + 1
            components.minute = 0
        }
        return cal.date(from: components) ?? now.addingTimeInterval(1800)
    }
}

// MARK: - External Drives Tool

private struct DriveVolume: Identifiable, Equatable, Sendable {
    var id: String { url.path }
    let url: URL
    let name: String
    let isRemovable: Bool
    let isEjectable: Bool
    let isLocal: Bool
    let freeBytes: Int64?
    let totalBytes: Int64?

    var canEject: Bool { isEjectable || !isLocal }

    var usedFraction: Double? {
        guard let freeBytes, let totalBytes, totalBytes > 0 else { return nil }
        let used = max(0, totalBytes - freeBytes)
        return min(1, Double(used) / Double(totalBytes))
    }
}

private struct ExternalDrivesToolView: View {
    @State private var volumes: [DriveVolume] = []
    @State private var ejectingPath: String?
    @State private var confirmingEject: DriveVolume?
    @State private var reloadGeneration = 0
    @State private var reloadTask: Task<Void, Never>?
    @State private var statusMessage: String?
    @State private var statusIsError = false

    var body: some View {
        ToolSurfaceChrome(title: NativeToolWindow.Kind.drives.title, symbol: "externaldrive.fill") {
            Button {
                reloadVolumes()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.callout.weight(.medium))
            }
            .buttonStyle(.borderless)
            .help(Text("Refresh drives"))
            .accessibilityLabel(Text("Refresh drives"))
        } content: { style in
            VStack(spacing: 0) {
                if volumes.isEmpty {
                    VStack(spacing: Theme.Spacing.sm) {
                        Image(systemName: "externaldrive")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("No external drives connected")
                            .font(.headline)
                        Text("Mounted USB drives, SD cards, disk images, and network volumes appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: Theme.Spacing.sm) {
                            ForEach(volumes) { volume in
                                DriveVolumeRow(
                                    volume: volume,
                                    style: style,
                                    isEjecting: ejectingPath == volume.id,
                                    onReveal: {
                                        NSWorkspace.shared.activateFileViewerSelecting([volume.url])
                                    },
                                    onEject: { confirmingEject = volume }
                                )
                            }
                        }
                        .padding(Theme.Spacing.lg)
                    }
                }

                if let statusMessage {
                    Rectangle()
                        .fill(style.hairlineColor)
                        .frame(height: style.hairlineWidth)
                        .accessibilityHidden(true)
                    HStack(spacing: Theme.Spacing.sm) {
                        Image(
                            systemName: statusIsError
                                ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(statusIsError ? Color.orange : Color.secondary)
                        .accessibilityHidden(true)
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            self.statusMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Dismiss message"))
                    }
                    .padding(.horizontal, Theme.Spacing.xl)
                    .padding(.vertical, Theme.Spacing.sm)
                    .background(style.cardFill)
                }
            }
        }
        .onAppear { reloadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            reloadVolumes()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            reloadVolumes()
        }
        .onDisappear {
            reloadTask?.cancel()
            reloadTask = nil
        }
        .alert(
            confirmingEject.map { String(localized: "Eject \"\($0.name)\"?") } ?? "",
            isPresented: Binding(
                get: { confirmingEject != nil },
                set: { if !$0 { confirmingEject = nil } }),
            presenting: confirmingEject
        ) { volume in
            Button("Cancel", role: .cancel) { confirmingEject = nil }
            Button("Eject", role: .destructive) {
                confirmingEject = nil
                eject(volume)
            }
        } message: { _ in
            Text("Make sure no apps are using files on this volume.")
        }
    }

    private func reloadVolumes() {
        reloadTask?.cancel()
        reloadGeneration += 1
        let generation = reloadGeneration
        reloadTask = Task {
            let loaded = await Self.fetchVolumes()
            guard !Task.isCancelled, generation == reloadGeneration else { return }
            volumes = loaded
        }
    }

    @concurrent private static func fetchVolumes() async -> [DriveVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        return urls.compactMap { url -> DriveVolume? in
            if Task.isCancelled { return nil }
            let path = url.standardizedFileURL.path
            guard path != "/", !path.hasPrefix("/System/Volumes/") else { return nil }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let name = values?.volumeName ?? url.lastPathComponent
            let free = values?.volumeAvailableCapacityForImportantUsage
            let total = values?.volumeTotalCapacity.map(Int64.init)
            return DriveVolume(
                url: url,
                name: name.isEmpty ? path : name,
                isRemovable: values?.volumeIsRemovable ?? false,
                isEjectable: values?.volumeIsEjectable ?? false,
                isLocal: values?.volumeIsLocal ?? true,
                freeBytes: free,
                totalBytes: total
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func eject(_ volume: DriveVolume) {
        guard ejectingPath == nil, volume.canEject else { return }
        ejectingPath = volume.id
        statusMessage = String(localized: "Ejecting \(volume.name)…")
        statusIsError = false
        let targetURL = volume.url
        let name = volume.name

        Task {
            let errorText: String? = await Task.detached(priority: .userInitiated) {
                do {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: targetURL)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value

            ejectingPath = nil
            reloadVolumes()
            if let errorText {
                statusMessage = String(localized: "Couldn't eject \(name): \(errorText)")
                statusIsError = true
            } else {
                statusMessage = String(localized: "Ejected \(name).")
                statusIsError = false
            }
        }
    }
}

private enum DriveIconCache {
    @MainActor static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    @MainActor static func icon(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let loaded = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(loaded, forKey: key)
        return loaded
    }
}

private struct DriveVolumeRow: View {
    let volume: DriveVolume
    let style: SettingsSurfaceStyle
    let isEjecting: Bool
    let onReveal: () -> Void
    let onEject: () -> Void
    @State private var icon: NSImage?

    private var capacitySummary: String? {
        guard let free = volume.freeBytes, let total = volume.totalBytes, total > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return String(
            localized: "\(formatter.string(fromByteCount: free)) free of \(formatter.string(fromByteCount: total))"
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.settingsCard, style: .continuous)

        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.md) {
                Group {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Image(systemName: volume.isLocal ? "externaldrive.fill" : "externaldrive.connected.to.line.below.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.xs) {
                        Text(verbatim: volume.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if !volume.isLocal {
                            SettingsStatusBadge(title: String(localized: "Network"), tint: .secondary)
                        } else if volume.isRemovable {
                            SettingsStatusBadge(title: String(localized: "Removable"), tint: .secondary)
                        }
                    }
                    Text(verbatim: volume.url.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                HStack(spacing: Theme.Spacing.sm) {
                    Button("Reveal", action: onReveal)
                        .controlSize(.small)
                    Button {
                        onEject()
                    } label: {
                        if isEjecting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Eject", systemImage: "eject.fill")
                        }
                    }
                    .controlSize(.small)
                    .disabled(isEjecting || !volume.canEject)
                    .help(
                        volume.canEject
                            ? Text("Eject \(volume.name)")
                            : Text("This volume can't be ejected.")
                    )
                    .accessibilityLabel(Text("Eject \(volume.name)"))
                }
            }

            if let usedFraction = volume.usedFraction {
                ProgressView(value: usedFraction)
                    .tint(usedFraction >= 0.9 ? .orange : .accentColor)
                    .accessibilityLabel(Text("Storage used"))
                    .accessibilityValue(Text(usedFraction, format: .percent.precision(.fractionLength(0))))
            }

            if let capacitySummary {
                Text(capacitySummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Theme.Spacing.md)
        .background(style.cardFill, in: shape)
        .overlay(shape.strokeBorder(style.cardStroke, lineWidth: style.cardStrokeWidth))
        .task(id: volume.url.path) {
            icon = DriveIconCache.icon(for: volume.url.path)
        }
    }
}
