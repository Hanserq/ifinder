import AppKit
import CoreAudio
import Foundation
import IOBluetooth
import Observation
import os

nonisolated struct BluetoothPairedRecord: Equatable, Sendable {
    let name: String
    let address: String
    let isConnected: Bool
    let classOfDevice: UInt32?
}

nonisolated struct CoreAudioOutputRecord: Equatable, Sendable {
    let id: UInt32
    let uid: String
    let name: String
    let isDefaultOutput: Bool
    let transportType: UInt32?
}

@MainActor
protocol BluetoothSystemAdapter {
    func pairedBluetoothDevices() -> [BluetoothPairedRecord]
    func coreAudioOutputDevices() -> [CoreAudioOutputRecord]
    func setDefaultOutputDevice(id: UInt32) -> Bool
    func connectBluetoothDevice(address: String) async -> Bool
    func disconnectBluetoothDevice(address: String) async -> Bool
    func fetchBatteryOutput() async -> String?
}

/// Runs blocking Bluetooth calls off the main actor with bounded timeout, cancellation,
/// and per-key/concurrency admission so retries cannot pile up blocked GCD workers.
nonisolated final class BluetoothOperationRunner: Sendable {
    private final class CompletionBox: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<Bool, Never>?
            var result: Bool?
            var timeoutTask: Task<Void, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var isFinished: Bool {
            state.withLock { $0.result != nil }
        }

        func install(_ continuation: CheckedContinuation<Bool, Never>) -> Bool {
            let immediateResult = state.withLock { state -> Bool? in
                if let result = state.result {
                    return result
                }
                state.continuation = continuation
                return nil
            }
            if let immediateResult {
                continuation.resume(returning: immediateResult)
                return false
            }
            return true
        }

        func installTimeout(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { state -> Bool in
                if state.result != nil { return true }
                state.timeoutTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        func finish(_ value: Bool) {
            let action = state.withLock { state -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?)? in
                guard state.result == nil else { return nil }
                state.result = value
                let cont = state.continuation
                state.continuation = nil
                let timer = state.timeoutTask
                state.timeoutTask = nil
                return (cont, timer)
            }
            guard let action else { return }
            action.1?.cancel()
            action.0?.resume(returning: value)
        }
    }

    private let inFlight = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private let queue: DispatchQueue
    private let maxConcurrent: Int

    init(
        label: String = "local.hanser.ifinder.bluetooth",
        maxConcurrent: Int = 2
    ) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated, attributes: .concurrent)
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func run(
        key: String,
        timeout: Duration,
        operation: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let admitted = inFlight.withLock { keys -> Bool in
            guard !keys.contains(key), keys.count < maxConcurrent else { return false }
            keys.insert(key)
            return true
        }
        guard admitted else { return false }

        let box = CompletionBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard box.install(continuation) else {
                    release(key)
                    return
                }
                let timeoutTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    box.finish(false)
                }
                box.installTimeout(timeoutTask)
                queue.async { [self] in
                    defer { release(key) }
                    guard !box.isFinished else { return }
                    box.finish(operation())
                }
            }
        } onCancel: {
            box.finish(false)
        }
    }

    private func release(_ key: String) {
        inFlight.withLock { _ = $0.remove(key) }
    }
}

/// Live IOBluetooth + CoreAudio + on-demand `system_profiler` adapter (zero idle polling).
@MainActor
final class SystemBluetoothAdapter: BluetoothSystemAdapter {
    private static let systemProfilerURL = URL(filePath: "/usr/sbin/system_profiler")
    nonisolated static let connectionTimeout: Duration = .seconds(8)
    // Bluetooth HCI page timeout units are 0.625 ms slots (8,000 ms / 0.625 ms = 12,800).
    nonisolated static let connectionPageTimeout: BluetoothHCIPageTimeout = 12_800

    private let runner = BluetoothOperationRunner()

    func pairedBluetoothDevices() -> [BluetoothPairedRecord] {
        let rawDevices: [Any] = IOBluetoothDevice.pairedDevices() ?? []
        return rawDevices.compactMap { entry -> BluetoothPairedRecord? in
            guard let device = entry as? IOBluetoothDevice else { return nil }
            let rawAddress: String? = device.addressString
            guard let rawAddress, !rawAddress.isEmpty else { return nil }
            let address = BluetoothDeviceItem.normalizeAddress(rawAddress)
            let rawName: String? = device.nameOrAddress
            let trimmedName = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return BluetoothPairedRecord(
                name: trimmedName.isEmpty ? address : trimmedName,
                address: address,
                isConnected: device.isConnected(),
                classOfDevice: device.classOfDevice)
        }
    }

    func coreAudioOutputDevices() -> [CoreAudioOutputRecord] {
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &dataSize) == noErr,
            dataSize >= UInt32(MemoryLayout<AudioDeviceID>.size)
        else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &devicesAddress, 0, nil, &dataSize, &deviceIDs)
                == noErr
        else { return [] }

        let defaultOutputID = Self.defaultOutputDeviceID()
        return deviceIDs.compactMap { deviceID -> CoreAudioOutputRecord? in
            guard Self.hasOutputStreams(deviceID: deviceID),
                let uid = Self.stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                !uid.isEmpty
            else { return nil }
            let name =
                Self.stringProperty(
                    deviceID: deviceID, selector: kAudioDevicePropertyDeviceNameCFString)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (name?.isEmpty == false) ? name! : uid
            return CoreAudioOutputRecord(
                id: deviceID,
                uid: uid,
                name: displayName,
                isDefaultOutput: deviceID == defaultOutputID,
                transportType: Self.uint32Property(
                    deviceID: deviceID, selector: kAudioDevicePropertyTransportType))
        }
    }

    func setDefaultOutputDevice(id: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(id)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID)
        return status == noErr
    }

    func connectBluetoothDevice(address: String) async -> Bool {
        let normalized = BluetoothDeviceItem.normalizeAddress(address)
        // Resolve the device inside the worker so an IOBluetoothDevice never crosses isolation domains.
        return await runner.run(key: normalized, timeout: Self.connectionTimeout) {
            guard let device = Self.bluetoothDevice(matching: normalized) else {
                return false
            }
            if device.isConnected() { return true }
            return device.openConnection(
                nil,
                withPageTimeout: Self.connectionPageTimeout,
                authenticationRequired: false) == kIOReturnSuccess || device.isConnected()
        }
    }

    func disconnectBluetoothDevice(address: String) async -> Bool {
        let normalized = BluetoothDeviceItem.normalizeAddress(address)
        return await runner.run(key: normalized, timeout: Self.connectionTimeout) {
            guard let device = Self.bluetoothDevice(matching: normalized) else {
                return false
            }
            if !device.isConnected() { return true }
            return device.closeConnection() == kIOReturnSuccess
        }
    }

    func fetchBatteryOutput() async -> String? {
        guard FileManager.default.isExecutableFile(atPath: Self.systemProfilerURL.path) else {
            return nil
        }
        guard
            let result = try? await ToolRunner.run(
                Self.systemProfilerURL, ["SPBluetoothDataType", "-json"], timeout: 5),
            result.succeeded
        else { return nil }
        return result.output
    }

    private nonisolated static func bluetoothDevice(matching address: String) -> IOBluetoothDevice? {
        let target = BluetoothDeviceItem.normalizeAddress(address)
        let rawDevices: [Any] = IOBluetoothDevice.pairedDevices() ?? []
        for entry in rawDevices {
            guard let device = entry as? IOBluetoothDevice else { continue }
            let rawAddress: String? = device.addressString
            if let rawAddress, BluetoothDeviceItem.normalizeAddress(rawAddress) == target {
                return device
            }
        }
        return nil
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr else {
            return false
        }
        return dataSize >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func stringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint32Property(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }
}

/// Zero-idle Bluetooth & CoreAudio output switcher with injectable hardware adapter for tests.
@MainActor
@Observable
final class BluetoothAudioSwitcher {
    nonisolated static let entryPrefix = "util:bt:"
    nonisolated static let cycleEntryID = "util:bt:cycle"
    nonisolated static let deviceEntryPrefix = "util:bt:device:"
    nonisolated static let batteryCacheTTL: TimeInterval = 15

    private nonisolated static let placeholderURL = URL(string: "ifinder://bluetooth")!

    private(set) var lastHUDState: BluetoothCycleHUDState?
    private(set) var batteryCache: [String: BluetoothDeviceItem.BatteryInfo] = [:]

    @ObservationIgnored private let adapter: any BluetoothSystemAdapter
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private let maxSwitchAttempts: Int
    @ObservationIgnored var onPresentHUD: ((BluetoothCycleHUDState) -> Void)?

    @ObservationIgnored private var lastSelectedDeviceID: String?
    @ObservationIgnored private var batteryFetchedAt: Date?
    @ObservationIgnored private var batteryTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSwitchTask: Task<Void, Never>?

    init(
        adapter: (any BluetoothSystemAdapter)? = nil,
        clock: @escaping () -> Date = Date.init,
        retryDelay: Duration = .milliseconds(500),
        maxSwitchAttempts: Int = 6,
        onPresentHUD: ((BluetoothCycleHUDState) -> Void)? = nil
    ) {
        self.adapter = adapter ?? SystemBluetoothAdapter()
        self.clock = clock
        self.retryDelay = retryDelay
        self.maxSwitchAttempts = maxSwitchAttempts
        self.onPresentHUD = onPresentHUD
    }

    nonisolated static func isBluetoothEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix(entryPrefix)
    }

    func update(query: String, enabled: Bool) {
        guard enabled, BluetoothDeviceItem.matches(query) else {
            reset()
            return
        }
        refreshBatteryIfNeeded()
    }

    func reset() {
        batteryTask?.cancel()
        batteryTask = nil
    }

    func currentDevices() -> [BluetoothDeviceItem] {
        let paired = adapter.pairedBluetoothDevices()
        let audioOutputs = adapter.coreAudioOutputDevices()
        var matchedAudioIDs = Set<UInt32>()
        var items: [BluetoothDeviceItem] = []

        for bt in paired {
            let normalizedAddress = BluetoothDeviceItem.normalizeAddress(bt.address)
            let audioMatch = findMatchingAudioOutput(
                for: bt, normalizedAddress: normalizedAddress, in: audioOutputs,
                excluding: matchedAudioIDs)
            if let audioMatch {
                matchedAudioIDs.insert(audioMatch.id)
            }
            let kind = BluetoothDeviceItem.DeviceKind.inferKind(
                name: bt.name,
                classOfDevice: bt.classOfDevice,
                isAudioOutput: audioMatch != nil)
            let battery =
                batteryCache[normalizedAddress]
                ?? batteryCache[bt.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
            items.append(
                BluetoothDeviceItem(
                    id: normalizedAddress,
                    name: bt.name,
                    address: normalizedAddress,
                    isConnected: bt.isConnected || audioMatch != nil,
                    isPaired: true,
                    isAudioOutput: audioMatch != nil,
                    isDefaultOutput: audioMatch?.isDefaultOutput ?? false,
                    coreAudioDeviceID: audioMatch?.id,
                    kind: kind,
                    battery: battery))
        }

        for audio in audioOutputs where !matchedAudioIDs.contains(audio.id) {
            let kind = BluetoothDeviceItem.DeviceKind.inferKind(
                name: audio.name,
                classOfDevice: nil,
                isAudioOutput: true)
            items.append(
                BluetoothDeviceItem(
                    id: "audio:\(audio.uid)",
                    name: audio.name,
                    address: nil,
                    isConnected: true,
                    isPaired: false,
                    isAudioOutput: true,
                    isDefaultOutput: audio.isDefaultOutput,
                    coreAudioDeviceID: audio.id,
                    kind: kind,
                    battery: nil))
        }

        return BluetoothDeviceItem.orderedCycleCandidates(from: items, audioOnly: false)
    }

    @discardableResult
    func cycleNextDevice(audioOnly: Bool = true) -> BluetoothDeviceItem? {
        pendingSwitchTask?.cancel()
        pendingSwitchTask = nil
        refreshBatteryIfNeeded()

        let devices = currentDevices()
        let activeID = devices.first(where: \.isDefaultOutput)?.id ?? lastSelectedDeviceID
        guard
            let next = BluetoothDeviceItem.nextCycleDevice(
                from: devices, currentID: activeID, audioOnly: audioOnly)
        else { return nil }

        activateDevice(next)
        return next
    }

    func toggleConnection(for item: BluetoothDeviceItem) {
        pendingSwitchTask?.cancel()
        pendingSwitchTask = nil

        if !item.isConnected, let address = item.address {
            connectAndSwitchIfAudio(item, address: address)
            return
        }
        if let coreAudioID = item.coreAudioDeviceID, !item.isDefaultOutput {
            selectOutput(item, coreAudioID: coreAudioID)
            return
        }
        if let address = item.address, item.isConnected {
            disconnectDevice(item, address: address)
            return
        }
        if let coreAudioID = item.coreAudioDeviceID {
            selectOutput(item, coreAudioID: coreAudioID)
        }
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let parsed = BluetoothDeviceItem.parseQuery(rawQuery) else { return [] }
        refreshBatteryIfNeeded()

        let allDevices = currentDevices()
        let filtered = allDevices.filter { device in
            if parsed.airPodsOnly && device.kind != .airPods {
                return false
            }
            if !parsed.filter.isEmpty {
                let nameMatch = device.name.lowercased().contains(parsed.filter)
                let addressMatch = device.address?.contains(parsed.filter) ?? false
                if !nameMatch && !addressMatch { return false }
            }
            return true
        }

        var rows: [AppEntry] = []
        let audioCandidates = allDevices.filter(\.isEligibleForAudioCycle)
        if !parsed.airPodsOnly && parsed.filter.isEmpty && audioCandidates.count >= 2 {
            let currentName = audioCandidates.first(where: \.isDefaultOutput)?.name
            let subtitle =
                currentName.map { "Current: \($0) · Switch to next output" }
                ?? "Switch to next Bluetooth or audio output"
            rows.append(
                AppEntry(
                    id: Self.cycleEntryID,
                    name: String(localized: "Cycle Audio Output"),
                    url: Self.placeholderURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: subtitle,
                    iconOverride: .tile(symbol: "arrow.triangle.2.circlepath", tint: .blue)))
        }

        for device in filtered {
            var subtitleParts = [device.statusText]
            if let batteryText = device.battery?.displayText {
                subtitleParts.append(batteryText)
            }
            let tint: IconTint = device.isDefaultOutput ? .blue : (device.isConnected ? .cyan : .gray)
            rows.append(
                AppEntry(
                    id: "\(Self.deviceEntryPrefix)\(device.id)",
                    name: device.name,
                    url: Self.placeholderURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: subtitleParts.joined(separator: " · "),
                    iconOverride: .tile(symbol: device.kind.sfSymbol, tint: tint)))
        }
        return rows
    }

    func actionTitle(for entry: AppEntry) -> String {
        if entry.id == Self.cycleEntryID {
            return String(localized: "Cycle Output")
        }
        guard let item = deviceItem(for: entry) else {
            return String(localized: "Connect")
        }
        if !item.isConnected {
            return String(localized: "Connect")
        }
        if item.coreAudioDeviceID != nil && !item.isDefaultOutput {
            return String(localized: "Set Output")
        }
        if item.address != nil {
            return String(localized: "Disconnect")
        }
        return String(localized: "Set Output")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id == Self.cycleEntryID {
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            cycleNextDevice(audioOnly: true)
            return
        }
        guard let item = deviceItem(for: entry) else { return }
        core.paletteCoordinator.hidePalette(restoreFocus: true)
        toggleConnection(for: item)
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        if entry.id == Self.cycleEntryID {
            return PopoverMenuContent(
                header: entry.name,
                items: [
                    PopoverMenuItem(
                        title: String(localized: "Cycle Audio Output"),
                        systemImage: "arrow.triangle.2.circlepath",
                        shortcut: "↵"
                    ) {
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                        self.cycleNextDevice(audioOnly: true)
                    }
                ])
        }
        guard let item = deviceItem(for: entry) else { return nil }
        var items: [PopoverMenuItem] = []
        if !item.isConnected, let address = item.address {
            items.append(
                PopoverMenuItem(
                    title: String(localized: "Connect"),
                    systemImage: "wave.3.right",
                    shortcut: "↵"
                ) {
                    core.paletteCoordinator.hidePalette(restoreFocus: true)
                    self.connectAndSwitchIfAudio(item, address: address)
                })
        } else {
            if let coreAudioID = item.coreAudioDeviceID, !item.isDefaultOutput {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Set Output"),
                        systemImage: "speaker.wave.2.fill",
                        shortcut: "↵"
                    ) {
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                        self.selectOutput(item, coreAudioID: coreAudioID)
                    })
            }
            if let address = item.address, item.isConnected {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Disconnect"),
                        systemImage: "xmark.circle",
                        isDestructive: true
                    ) {
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                        self.disconnectDevice(item, address: address)
                    })
            }
        }
        if let address = item.address {
            items.append(
                PopoverMenuItem(
                    title: String(localized: "Copy Address"),
                    systemImage: "doc.on.doc"
                ) {
                    Paster.copyPlainText(address)
                    core.showMessage(String(localized: "Copied \(address)"))
                })
        }
        return items.isEmpty ? nil : PopoverMenuContent(header: item.name, items: items)
    }

    func refreshBatteryIfNeeded() {
        if let fetchedAt = batteryFetchedAt,
            clock().timeIntervalSince(fetchedAt) < Self.batteryCacheTTL
        {
            return
        }
        guard batteryTask == nil else { return }
        batteryTask = Task { [weak self] in
            guard let self else { return }
            let output = await adapter.fetchBatteryOutput()
            guard !Task.isCancelled else { return }
            if let output {
                batteryCache = BluetoothDeviceItem.parseBatteryOutput(output)
                batteryFetchedAt = clock()
            }
            batteryTask = nil
        }
    }

    /// Awaited by unit tests that verify asynchronous battery loading or audio-ready polling.
    func waitForPendingWork() async {
        await batteryTask?.value
        await pendingSwitchTask?.value
    }

    private func activateDevice(_ item: BluetoothDeviceItem) {
        if let coreAudioID = item.coreAudioDeviceID {
            selectOutput(item, coreAudioID: coreAudioID)
            return
        }
        if let address = item.address, !item.isConnected {
            connectAndSwitchIfAudio(item, address: address)
            return
        }
        lastSelectedDeviceID = item.id
        presentHUD(item: item, status: item.isConnected ? .connected : .disconnected)
    }

    private func selectOutput(_ item: BluetoothDeviceItem, coreAudioID: UInt32) {
        pendingSwitchTask?.cancel()
        pendingSwitchTask = nil
        let switched = adapter.setDefaultOutputDevice(id: coreAudioID)
        if switched {
            lastSelectedDeviceID = item.id
            presentHUD(item: item, status: .output)
        } else {
            presentHUD(item: item, status: item.isConnected ? .connected : .disconnected)
        }
    }

    private func connectAndSwitchIfAudio(_ item: BluetoothDeviceItem, address: String) {
        pendingSwitchTask?.cancel()
        presentHUD(item: item, status: .connecting)
        let normalizedAddress = BluetoothDeviceItem.normalizeAddress(address)
        let targetName = item.name
        let delay = retryDelay
        let attempts = maxSwitchAttempts
        pendingSwitchTask = Task { [weak self, adapter] in
            guard !Task.isCancelled else { return }
            let started = await adapter.connectBluetoothDevice(address: address)
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.pendingSwitchTask = nil }
            }
            guard started else {
                presentHUD(item: item, status: .disconnected)
                return
            }
            lastSelectedDeviceID = item.id
            guard item.isEligibleForAudioCycle else {
                presentHUD(item: item, status: .connected)
                return
            }
            for _ in 0..<attempts {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                let outputs = adapter.coreAudioOutputDevices()
                let match = outputs.first {
                    BluetoothDeviceItem.addressMatchesUID(normalizedAddress, uid: $0.uid)
                        || (Self.isBluetoothTransport($0.transportType)
                            && $0.name.localizedCaseInsensitiveCompare(targetName) == .orderedSame)
                }
                if let match {
                    let switched = adapter.setDefaultOutputDevice(id: match.id)
                    presentHUD(item: item, status: switched ? .output : .connected)
                    return
                }
            }
            let stillConnected = adapter.pairedBluetoothDevices().first {
                BluetoothDeviceItem.normalizeAddress($0.address) == normalizedAddress
            }?.isConnected ?? false
            presentHUD(item: item, status: stillConnected ? .connected : .disconnected)
        }
    }

    private func disconnectDevice(_ item: BluetoothDeviceItem, address: String) {
        pendingSwitchTask?.cancel()
        pendingSwitchTask = Task { [weak self, adapter] in
            guard !Task.isCancelled else { return }
            let disconnected = await adapter.disconnectBluetoothDevice(address: address)
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.pendingSwitchTask = nil }
            }
            if disconnected {
                lastSelectedDeviceID = nil
                presentHUD(item: item, status: .disconnected)
            } else {
                presentHUD(item: item, status: item.isDefaultOutput ? .output : .connected)
            }
        }
    }

    private func presentHUD(item: BluetoothDeviceItem, status: BluetoothCycleStatus) {
        let state = BluetoothCycleHUDState(
            deviceName: item.name,
            sfSymbol: item.kind.sfSymbol,
            status: status,
            batteryText: item.battery?.displayText)
        lastHUDState = state
        onPresentHUD?(state)
    }

    private func deviceItem(for entry: AppEntry) -> BluetoothDeviceItem? {
        guard entry.id.hasPrefix(Self.deviceEntryPrefix) else { return nil }
        let id = String(entry.id.dropFirst(Self.deviceEntryPrefix.count))
        return currentDevices().first { $0.id == id }
    }

    private func findMatchingAudioOutput(
        for paired: BluetoothPairedRecord,
        normalizedAddress: String,
        in outputs: [CoreAudioOutputRecord],
        excluding matchedIDs: Set<UInt32>
    ) -> CoreAudioOutputRecord? {
        if let byUID = outputs.first(where: {
            !matchedIDs.contains($0.id)
                && BluetoothDeviceItem.addressMatchesUID(normalizedAddress, uid: $0.uid)
        }) {
            return byUID
        }
        return outputs.first {
            !matchedIDs.contains($0.id)
                && Self.isBluetoothTransport($0.transportType)
                && $0.name.localizedCaseInsensitiveCompare(paired.name) == .orderedSame
        }
    }

    private static func isBluetoothTransport(_ transportType: UInt32?) -> Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
}
