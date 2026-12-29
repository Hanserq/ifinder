import AppKit
import SwiftUI

/// Keyboard focus remains a single row. Checked files are keyed by URL in File Search
/// and by catalog ID in the Vault, independent of sorting, list/grid layout and focus.
@MainActor
@Observable
final class FileBatchSelection<ID: Hashable> {
    private(set) var enabled = false
    private(set) var checked: Set<ID> = []
    private(set) var busy = false
    private(set) var total = 0
    var progress = 0
    var summary: String?
    @ObservationIgnored private var anchor: ID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored let share = FileSharePresenter()
    private(set) var shareTakingLong = false

    init() {
        share.onTakingLongChanged = { [weak self] takingLong in
            self?.shareTakingLong = takingLong
        }
    }

    func begin() {
        guard !busy else { return }
        enabled = true
        summary = nil
    }

    func clear() {
        guard !busy else { return }
        checked.removeAll()
        anchor = nil
        summary = nil
    }

    func cancel() {
        task?.cancel()
        share.cancel()
        enabled = false
        checked.removeAll()
        anchor = nil
        summary = nil
    }

    func retain(_ choices: [ID]) {
        guard !busy else { return }
        checked.formIntersection(choices)
        if let anchor, !choices.contains(anchor) { self.anchor = nil }
    }

    func selectAll(_ choices: [ID]) {
        guard !busy, !choices.isEmpty else { return }
        begin()
        checked = Set(choices)
        anchor = choices.first
    }

    func toggle(_ id: ID, among choices: [ID], range: Bool = false) {
        guard !busy, let end = choices.firstIndex(of: id) else { return }
        retain(choices)
        begin()
        if range, let anchor, let start = choices.firstIndex(of: anchor) {
            checked.formUnion(choices[min(start, end)...max(start, end)])
        } else {
            if !checked.insert(id).inserted { checked.remove(id) }
            anchor = id
        }
    }

    func click(_ id: ID, among choices: @autoclosure () -> [ID]) {
        let flags = NSEvent.modifierFlags
        guard enabled || !flags.intersection([.command, .shift]).isEmpty else { return }
        toggle(id, among: choices(), range: flags.contains(.shift))
    }

    func handleKey(_ event: NSEvent, focused: ID?, choices: [ID], browsing: Bool) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.keyCode == 53, flags.isEmpty, enabled {
            cancel()
            return true
        }
        guard browsing, !choices.isEmpty else { return false }
        let isSelectAllKey: Bool
        if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            isSelectAllKey = chars.lowercased() == "a"
        } else {
            isSelectAllKey = event.keyCode == 0
        }
        if flags == [.command], isSelectAllKey {
            selectAll(choices)
            return true
        }
        if event.keyCode == 49, flags == [.shift] || (enabled && flags.isEmpty),
            let focused, choices.contains(focused) {
            if !event.isARepeat { toggle(focused, among: choices, range: flags.contains(.shift)) }
            return true
        }
        return false
    }

    func run(_ body: @escaping @MainActor () async -> Void) {
        guard !busy, !checked.isEmpty else { return }
        busy = true
        total = checked.count
        progress = 0
        summary = nil
        task = Task { @MainActor in
            if !Task.isCancelled { await body() }
            busy = false
            total = 0
            task = nil
        }
    }

    func finish(_ successes: [ID], total: Int) {
        guard !Task.isCancelled else { return }
        checked.subtract(successes)
        if checked.isEmpty { enabled = false }
        summary = String(localized: "\(successes.count) of \(total) completed")
    }

    static func chooseDestination(_ title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = title
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Retain the picker and service delegate until the user cancels or macOS finishes
/// transferring the files. Choosing a service alone is too early to unlink its inputs.
@MainActor
final class FileSharePresenter: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    var isPresented: Bool { continuation != nil }
    private(set) var awaitingService = false
    private(set) var isTakingLong = false
    var onTakingLongChanged: ((Bool) -> Void)?
    private var activeID: UUID?
    private var picker: NSSharingServicePicker?
    private var continuation: CheckedContinuation<Bool?, Never>?
    private var service: NSSharingService?
    private var hintTask: Task<Void, Never>?
    private var windowCloseObserver: NSObjectProtocol?

    func present(_ urls: [URL], from anchor: NSView) async -> Bool? {
        guard !Task.isCancelled, !urls.isEmpty, continuation == nil, activeID == nil,
            let window = anchor.window, window.isVisible else { return false }
        let requestID = UUID()
        activeID = requestID
        let picker = NSSharingServicePicker(items: urls)
        self.picker = picker
        picker.delegate = self
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel(id: requestID)
            }
        }
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.activeID == requestID, self.isPresented else { return }
            self.isTakingLong = true
            self.onTakingLongChanged?(true)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, self.activeID == requestID else {
                    self.complete(nil, id: requestID)
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                picker.show(relativeTo: NSRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 1, height: 1),
                            of: anchor, preferredEdge: .maxX)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id: requestID) }
        }
    }

    func cancel() {
        cancel(id: activeID)
    }

    private func cancel(id: UUID?) {
        guard let id, activeID == id else { return }
        let currentPicker = picker
        currentPicker?.delegate = nil
        picker = nil
        currentPicker?.close()
        complete(nil, id: id)
    }

    private func complete(_ result: Bool?, id: UUID? = nil) {
        if let id, activeID != id { return }
        activeID = nil
        hintTask?.cancel()
        hintTask = nil
        awaitingService = false
        if isTakingLong {
            isTakingLong = false
            onTakingLongChanged?(false)
        }
        if let observer = windowCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            windowCloseObserver = nil
        }
        picker?.delegate = nil
        picker = nil
        service?.delegate = nil
        service = nil
        let pendingContinuation = continuation
        continuation = nil
        pendingContinuation?.resume(returning: result)
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        guard picker === sharingServicePicker else { return nil }
        return self
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?
    ) {
        guard picker === sharingServicePicker else { return }
        if let service {
            self.service = service
            awaitingService = true
        } else {
            complete(nil)
        }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        guard service === sharingService else { return }
        complete(true)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        guard service === sharingService else { return }
        complete(false)
    }
}

enum FileBatchAction {
    case share, restore, move
}

struct FileBatchBar<ID: Hashable>: View {
    let selection: FileBatchSelection<ID>
    let choices: [ID]
    var vault = false
    var processed: Int?
    var onFocus: () -> Void = {}
    let perform: (FileBatchAction) -> Void

    var body: some View {
        HStack(spacing: 10) {
            if selection.busy {
                ProgressView().controlSize(.small)
                Text("\(processed ?? selection.progress) of \(max(selection.total, selection.checked.count))")
                    .monospacedDigit()
                Button("Cancel") { selection.cancel() }
                    .help(String(localized: "If a sharing service stops responding, click Cancel to stop waiting and clear temporary files."))
                if selection.shareTakingLong {
                    Text("Waiting for sharing service…")
                        .foregroundStyle(.secondary)
                }
            } else if selection.enabled {
                Text("\(selection.checked.count) selected").monospacedDigit()
                Button("Select All") { selection.selectAll(choices) }
                Button("Clear") { selection.clear() }
                Spacer(minLength: 0)
                Group {
                    Button("Share…", systemImage: "square.and.arrow.up") { perform(.share) }
                    if vault {
                        Button("Restore", systemImage: "arrow.uturn.backward") { perform(.restore) }
                    }
                    Button("Move to Folder…", systemImage: "folder") { perform(.move) }
                }
                .disabled(selection.checked.isEmpty)
                Button("Done") { selection.cancel() }
            } else if !choices.isEmpty {
                Button("Select", systemImage: "checklist") {
                    selection.begin()
                    onFocus()
                }
                .help("Command-click to select files. Shift-click to select a range.")
            }
            if let summary = selection.summary {
                Text(verbatim: summary).foregroundStyle(.secondary)
            }
            if !selection.enabled || selection.busy { Spacer(minLength: 0) }
        }
        .lineLimit(1)
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

extension View {
    @ViewBuilder
    func batchCheckbox<ID: Hashable>(
        _ selection: FileBatchSelection<ID>, id: ID?, name: String, grid: Bool, select: @escaping () -> Void
    ) -> some View {
        if selection.enabled, let id {
            let checkbox = Toggle(isOn: Binding(
                get: { selection.checked.contains(id) }, set: { _ in select() }
            )) { Text(verbatim: name) }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityLabel(Text(verbatim: name))
            .disabled(selection.busy)
            if grid {
                overlay(alignment: .topLeading) {
                    checkbox.padding(4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(5)
                }
            } else {
                HStack(spacing: 4) {
                    checkbox.padding(.leading, 6)
                    self
                }
            }
        } else {
            self
        }
    }
}
