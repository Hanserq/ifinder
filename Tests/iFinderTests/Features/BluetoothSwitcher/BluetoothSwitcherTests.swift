import CoreAudio
import Darwin
import Foundation
import os
import Testing

@testable import iFinder

@Suite("Bluetooth Switcher")
struct BluetoothSwitcherTests {
    // MARK: - DeviceKind

    @Test(arguments: [
        ("AirPods Pro", nil as UInt32?, false, BluetoothDeviceItem.DeviceKind.airPods),
        ("AirPods Max", nil, false, .airPods),
        ("Beats Studio Pro", nil, true, .headphones),
        ("Sony WH-1000XM5", nil, true, .headphones),
        ("Bose QuietComfort 45", nil, false, .headphones),
        ("Bose SoundLink Revolve", nil, true, .speaker),
        ("MacBook Pro Speakers", nil, true, .speaker),
        ("Studio Display Speakers", nil, true, .speaker),
        ("Magic Keyboard", nil, false, .keyboard),
        ("Magic Mouse", nil, false, .mouse),
        ("Magic Trackpad", nil, false, .trackpad),
        ("Mystery Peripheral", UInt32(0x240404), false, .headphones),
        ("Mystery Boom", UInt32(0x240414), false, .speaker),
        ("Mystery Keys", UInt32(0x002540), false, .keyboard),
        ("Mystery Pointer", UInt32(0x002580), false, .mouse),
        ("Generic Output", nil, true, .speaker),
        ("Generic Device", nil, false, .other)
    ])
    func infersDeviceKind(
        name: String,
        classOfDevice: UInt32?,
        isAudioOutput: Bool,
        expected: BluetoothDeviceItem.DeviceKind
    ) {
        #expect(
            BluetoothDeviceItem.DeviceKind.inferKind(
                name: name, classOfDevice: classOfDevice, isAudioOutput: isAudioOutput) == expected)
    }

    // MARK: - BatteryInfo & Parser

    @Test func batteryDisplayTextClampsAndOmitsMissingValues() {
        #expect(BluetoothDeviceItem.BatteryInfo(main: 85).displayText == "85%")
        #expect(BluetoothDeviceItem.BatteryInfo(main: 140).displayText == "100%")
        #expect(BluetoothDeviceItem.BatteryInfo(main: -5).displayText == "0%")
        #expect(BluetoothDeviceItem.BatteryInfo(left: 80, right: 85).displayText == "L 80% · R 85%")
        #expect(
            BluetoothDeviceItem.BatteryInfo(left: 80, right: 85, casePercent: 50).displayText
                == "L 80% · R 85% · Case 50%")
        #expect(BluetoothDeviceItem.BatteryInfo(left: -10, right: 120).displayText == "L 0% · R 100%")
        #expect(BluetoothDeviceItem.BatteryInfo(casePercent: 40).displayText == "Case 40%")
        #expect(BluetoothDeviceItem.BatteryInfo().displayText == nil)
    }

    @Test func parsesSystemProfilerJSONBatteryPayloads() {
        let json = """
            {
              "SPBluetoothDataType": [
                {
                  "device_connected": [
                    {
                      "AirPods Pro": {
                        "device_address": "AA:BB:CC:DD:EE:FF",
                        "device_batteryLevelLeft": "80%",
                        "device_batteryLevelRight": "85%",
                        "device_batteryLevelCase": "52%"
                      }
                    },
                    {
                      "Sony WH-1000XM5": {
                        "device_address": "11-22-33-44-55-66",
                        "device_batteryLevelMain": "70%"
                      }
                    },
                    {
                      "Broken Entry": {
                        "device_address": "99:88:77:66:55:44",
                        "device_batteryLevelMain": true
                      }
                    }
                  ],
                  "device_not_connected": [
                    {
                      "Magic Keyboard": {
                        "device_address": "AA-BB-CC-11-22-33",
                        "device_batteryPercent": 64
                      }
                    },
                    {
                      "No Address Headset": {
                        "device_batteryLevelMain": "45%"
                      }
                    },
                    {
                      "Missing Battery": {
                        "device_address": "00:11:22:33:44:55"
                      }
                    }
                  ]
                }
              ]
            }
            """
        let parsed = BluetoothDeviceItem.parseBatteryOutput(json)
        #expect(parsed.count == 4)
        #expect(
            parsed["aa:bb:cc:dd:ee:ff"]
                == BluetoothDeviceItem.BatteryInfo(left: 80, right: 85, casePercent: 52))
        #expect(parsed["11:22:33:44:55:66"] == BluetoothDeviceItem.BatteryInfo(main: 70))
        #expect(parsed["aa:bb:cc:11:22:33"] == BluetoothDeviceItem.BatteryInfo(main: 64))
        #expect(parsed["no address headset"] == BluetoothDeviceItem.BatteryInfo(main: 45))
        #expect(parsed["99:88:77:66:55:44"] == nil)
        #expect(parsed["00:11:22:33:44:55"] == nil)
    }

    @Test func batteryValuesDistinguishZeroAndOneFromBooleansAndRejectOverflow() {
        let parsed = BluetoothDeviceItem.parseBatteryOutput("""
            {"SPBluetoothDataType":[{"device_connected":[
              {"Earbuds":{"device_batteryLevelLeft":0,"device_batteryLevelRight":1,
                          "device_batteryLevelMain":"1e100","device_batteryLevelCase":false}}
            ]}]}
            """)
        #expect(parsed["earbuds"] == BluetoothDeviceItem.BatteryInfo(left: 0, right: 1))
    }

    @Test func parsesIORegBatteryOutput() {
        let output = """
            +-o AppleDeviceManagementHIDEventService  <class AppleDeviceManagementHIDEventService>
                "DeviceAddress" = "aa-bb-cc-dd-ee-01"
                "Product" = "Magic Mouse"
                "BatteryPercent" = 78
            +-o AppleDeviceManagementHIDEventService  <class AppleDeviceManagementHIDEventService>
                "DeviceAddress" = "aa-bb-cc-dd-ee-02"
                "Product" = "AirPods"
                "BatteryPercentLeft" = 90
                "BatteryPercentRight" = 88
                "BatteryPercentCase" = 40
            """
        let parsed = BluetoothDeviceItem.parseBatteryOutput(output)
        #expect(parsed["aa:bb:cc:dd:ee:01"] == BluetoothDeviceItem.BatteryInfo(main: 78))
        #expect(
            parsed["aa:bb:cc:dd:ee:02"]
                == BluetoothDeviceItem.BatteryInfo(left: 90, right: 88, casePercent: 40))
    }

    @Test(arguments: [
        "",
        "   ",
        "{not valid json",
        "[]",
        "{\"SPBluetoothDataType\": \"wrong-type\"}",
        "{\"SPBluetoothDataType\": [{\"device_connected\": [{\"Bad\": \"not-a-dict\"}]}]}"
    ])
    func malformedBatteryOutputReturnsEmptyWithoutCrashing(_ payload: String) {
        #expect(BluetoothDeviceItem.parseBatteryOutput(payload).isEmpty)
    }

    // MARK: - Query Matching

    @Test(arguments: [
        "bt", "BT", "  bt  ", "bt pro", "bluetooth", "Bluetooth Sony", "airpods", "AirPods Max"
    ])
    func matchesExplicitBluetoothQueries(_ query: String) {
        #expect(BluetoothDeviceItem.matches(query))
    }

    @Test(arguments: [
        "", "   ", "btn", "btc", "btcusd", "air", "airplane", "blue", "blueberry",
        "bluetoothy", "airpodspro"
    ])
    func rejectsOrdinaryWords(_ query: String) {
        #expect(!BluetoothDeviceItem.matches(query))
    }

    // MARK: - Cycling

    @Test func nextCycleDeviceOrdersDeterministicallyWrapsAndFilters() {
        let speakers = makeDevice(
            id: "audio:builtin", name: "MacBook Pro Speakers", address: nil,
            isConnected: true, isAudioOutput: true, isDefault: true, coreAudioID: 1, kind: .speaker)
        let airPods = makeDevice(
            id: "aa:bb:cc:dd:ee:01", name: "AirPods Pro", address: "aa:bb:cc:dd:ee:01",
            isConnected: true, isAudioOutput: true, coreAudioID: 2, kind: .airPods)
        let sony = makeDevice(
            id: "aa:bb:cc:dd:ee:02", name: "Sony WH-1000XM5", address: "aa:bb:cc:dd:ee:02",
            isConnected: false, isAudioOutput: false, coreAudioID: nil, kind: .headphones)
        let keyboard = makeDevice(
            id: "aa:bb:cc:dd:ee:03", name: "Magic Keyboard", address: "aa:bb:cc:dd:ee:03",
            isConnected: true, isAudioOutput: false, coreAudioID: nil, kind: .keyboard)

        let shuffled = [sony, keyboard, airPods, speakers]

        #expect(BluetoothDeviceItem.nextCycleDevice(from: [], currentID: nil) == nil)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: [airPods], currentID: "unknown")?.id == airPods.id)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: shuffled, currentID: "unknown")?.id == speakers.id)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: shuffled, currentID: speakers.id)?.id == airPods.id)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: shuffled, currentID: airPods.id)?.id == sony.id)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: shuffled, currentID: sony.id)?.id == speakers.id)
        #expect(BluetoothDeviceItem.nextCycleDevice(from: shuffled, currentID: nil)?.id == airPods.id)

        // With audioOnly = false, Magic Keyboard sits between AirPods Pro and Sony WH-1000XM5.
        #expect(
            BluetoothDeviceItem.nextCycleDevice(
                from: shuffled, currentID: airPods.id, audioOnly: false)?.id == keyboard.id)
    }

    // MARK: - Mock Adapter Switcher Tests

    @MainActor
    @Test func cyclesAudioOutputsUpdatesHUDWithBatteryAndCachesFor15Seconds() async {
        let now = LockedClock(Date(timeIntervalSinceReferenceDate: 1_000))
        let adapter = MockBluetoothAdapter(
            paired: [
                BluetoothPairedRecord(
                    name: "AirPods Pro", address: "AA-BB-CC-DD-EE-01", isConnected: true,
                    classOfDevice: nil),
                BluetoothPairedRecord(
                    name: "Sony WH-1000XM5", address: "AA-BB-CC-DD-EE-02", isConnected: false,
                    classOfDevice: nil)
            ],
            outputs: [
                CoreAudioOutputRecord(
                    id: 10, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers",
                    isDefaultOutput: true, transportType: kAudioDeviceTransportTypeBuiltIn),
                CoreAudioOutputRecord(
                    id: 20, uid: "AA-BB-CC-DD-EE-01:output", name: "AirPods Pro",
                    isDefaultOutput: false, transportType: kAudioDeviceTransportTypeBluetooth)
            ],
            batteryOutput: """
                {"SPBluetoothDataType":[{"device_connected":[{"AirPods Pro":{
                "device_address":"AA:BB:CC:DD:EE:01","device_batteryLevelLeft":"80%",
                "device_batteryLevelRight":"85%"}}]}]}
                """)

        var hudEvents: [BluetoothCycleHUDState] = []
        let switcher = BluetoothAudioSwitcher(
            adapter: adapter,
            clock: { now.current },
            retryDelay: .milliseconds(5),
            maxSwitchAttempts: 3,
            onPresentHUD: { hudEvents.append($0) })

        let entries = switcher.entries(for: "bt")
        await switcher.waitForPendingWork()
        #expect(adapter.batteryFetchCount == 1)
        #expect(entries.first?.id == BluetoothAudioSwitcher.cycleEntryID)
        #expect(entries.allSatisfy { $0.id.hasPrefix("util:bt:") })
        #expect(switcher.entries(for: "btn").isEmpty)
        #expect(switcher.entries(for: "airpods").map(\.name) == ["AirPods Pro"])

        // Within 15s TTL, battery output is served from cache.
        _ = switcher.entries(for: "bt")
        await switcher.waitForPendingWork()
        #expect(adapter.batteryFetchCount == 1)

        // Advance past 15s TTL to verify on-demand refresh.
        now.current = now.current.addingTimeInterval(16)
        _ = switcher.entries(for: "bt")
        await switcher.waitForPendingWork()
        #expect(adapter.batteryFetchCount == 2)

        // Cycle from MacBook Speakers (10) -> AirPods Pro (20).
        let first = switcher.cycleNextDevice(audioOnly: true)
        #expect(first?.name == "AirPods Pro")
        #expect(adapter.setOutputCalls == [20])
        #expect(hudEvents.last?.deviceName == "AirPods Pro")
        #expect(hudEvents.last?.status == .output)
        #expect(hudEvents.last?.batteryText == "L 80% · R 85%")

        // Cycle from AirPods Pro -> disconnected Sony WH-1000XM5 (triggers openConnection).
        let second = switcher.cycleNextDevice(audioOnly: true)
        #expect(second?.name == "Sony WH-1000XM5")
        #expect(hudEvents.last?.status == .connecting)
        await switcher.waitForPendingWork()
        #expect(adapter.connectCalls == ["aa:bb:cc:dd:ee:02"])
        #expect(hudEvents.last?.status == .disconnected)
    }

    @MainActor
    @Test func toggleConnectionConnectsSwitchesWhenReadyAndDisconnects() async throws {
        let adapter = MockBluetoothAdapter(
            paired: [
                BluetoothPairedRecord(
                    name: "AirPods Pro", address: "aa:bb:cc:dd:ee:01", isConnected: false,
                    classOfDevice: nil)
            ],
            outputs: [
                CoreAudioOutputRecord(
                    id: 10, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers",
                    isDefaultOutput: true, transportType: kAudioDeviceTransportTypeBuiltIn)
            ])
        adapter.connectAppearsAsAudioID = 30

        let switcher = BluetoothAudioSwitcher(
            adapter: adapter,
            retryDelay: .milliseconds(5),
            maxSwitchAttempts: 4)

        let disconnectedAirPods = try #require(switcher.currentDevices().first { $0.kind == .airPods })
        switcher.toggleConnection(for: disconnectedAirPods)
        #expect(switcher.lastHUDState?.status == .connecting)

        await switcher.waitForPendingWork()
        #expect(adapter.connectCalls == ["aa:bb:cc:dd:ee:01"])
        #expect(adapter.setOutputCalls == [30])
        #expect(switcher.lastHUDState?.status == .output)

        let connectedDefault = try #require(switcher.currentDevices().first { $0.kind == .airPods })
        switcher.toggleConnection(for: connectedDefault)
        await switcher.waitForPendingWork()
        #expect(adapter.disconnectCalls == ["aa:bb:cc:dd:ee:01"])
        #expect(switcher.lastHUDState?.status == .disconnected)
    }

    @Test func operationRunnerExecutesOffMainThread() async {
        let runner = BluetoothOperationRunner(label: "test.bt.offmain")
        let ranOffMain = OSAllocatedUnfairLock(initialState: false)
        let ok = await runner.run(key: "aa:bb:cc:dd:ee:01", timeout: .seconds(2)) {
            ranOffMain.withLock { $0 = pthread_main_np() == 0 }
            return true
        }
        #expect(ok)
        #expect(ranOffMain.withLock { $0 })
    }

    @Test func operationRunnerTimesOutAndPreventsWorkerPileup() async {
        let runner = BluetoothOperationRunner(label: "test.bt.timeout", maxConcurrent: 1)
        let gate = DispatchSemaphore(value: 0)
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        defer { gate.signal() }

        let timedOut = await runner.run(key: "aa:bb:cc:dd:ee:02", timeout: .milliseconds(50)) {
            invocations.withLock { $0 += 1 }
            gate.wait()
            return true
        }
        #expect(!timedOut)
        #expect(invocations.withLock { $0 } == 1)

        // While the timed-out worker is still blocked, a retry must fail fast instead of spawning another worker.
        let rejected = await runner.run(key: "aa:bb:cc:dd:ee:02", timeout: .milliseconds(50)) {
            invocations.withLock { $0 += 1 }
            return true
        }
        #expect(!rejected)
        #expect(invocations.withLock { $0 } == 1)
    }

    @Test func operationRunnerPropagatesCancellation() async {
        let runner = BluetoothOperationRunner(label: "test.bt.cancel")
        let started = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }

        let task = Task {
            await runner.run(key: "aa:bb:cc:dd:ee:03", timeout: .seconds(10)) {
                started.signal()
                gate.wait()
                return true
            }
        }
        let didStart = await Task.detached {
            Self.waitForSemaphore(started, timeout: .now() + 2)
        }.value
        #expect(didStart)

        task.cancel()
        let result = await task.value
        #expect(!result)
    }

    private nonisolated static func waitForSemaphore(
        _ semaphore: DispatchSemaphore,
        timeout: DispatchTime
    ) -> Bool {
        semaphore.wait(timeout: timeout) == .success
    }

    @Test func hudPlacementMapsToBottomInsetAndTopFraction() {
        switch BluetoothCycleHUDController.anchor(for: .bottom) {
        case .edgeInset(let inset):
            #expect(inset == Theme.Size.hudEdgeOffset)
        case .heightFraction:
            Issue.record("Expected bottom placement to use edgeInset")
        }

        switch BluetoothCycleHUDController.anchor(for: .top) {
        case .heightFraction(let fraction):
            #expect(fraction == 0.86)
        case .edgeInset:
            Issue.record("Expected top placement to use heightFraction")
        }
    }

    // MARK: - Helpers

    private func makeDevice(
        id: String,
        name: String,
        address: String?,
        isConnected: Bool,
        isAudioOutput: Bool,
        isDefault: Bool = false,
        coreAudioID: UInt32?,
        kind: BluetoothDeviceItem.DeviceKind,
        battery: BluetoothDeviceItem.BatteryInfo? = nil
    ) -> BluetoothDeviceItem {
        BluetoothDeviceItem(
            id: id,
            name: name,
            address: address,
            isConnected: isConnected,
            isPaired: address != nil,
            isAudioOutput: isAudioOutput,
            isDefaultOutput: isDefault,
            coreAudioDeviceID: coreAudioID,
            kind: kind,
            battery: battery)
    }
}

private final class LockedClock: @unchecked Sendable {
    var current: Date
    init(_ current: Date) { self.current = current }
}

@MainActor
private final class MockBluetoothAdapter: BluetoothSystemAdapter {
    var paired: [BluetoothPairedRecord]
    var outputs: [CoreAudioOutputRecord]
    var batteryOutput: String?
    var connectAppearsAsAudioID: UInt32?

    private(set) var setOutputCalls: [UInt32] = []
    private(set) var connectCalls: [String] = []
    private(set) var disconnectCalls: [String] = []
    private(set) var batteryFetchCount = 0

    init(
        paired: [BluetoothPairedRecord],
        outputs: [CoreAudioOutputRecord],
        batteryOutput: String? = nil
    ) {
        self.paired = paired
        self.outputs = outputs
        self.batteryOutput = batteryOutput
    }

    func pairedBluetoothDevices() -> [BluetoothPairedRecord] { paired }

    func coreAudioOutputDevices() -> [CoreAudioOutputRecord] { outputs }

    func setDefaultOutputDevice(id: UInt32) -> Bool {
        setOutputCalls.append(id)
        outputs = outputs.map {
            CoreAudioOutputRecord(
                id: $0.id, uid: $0.uid, name: $0.name,
                isDefaultOutput: $0.id == id, transportType: $0.transportType)
        }
        return true
    }

    func connectBluetoothDevice(address: String) async -> Bool {
        let normalized = BluetoothDeviceItem.normalizeAddress(address)
        connectCalls.append(normalized)
        if let audioID = connectAppearsAsAudioID,
            let index = paired.firstIndex(where: {
                BluetoothDeviceItem.normalizeAddress($0.address) == normalized
            })
        {
            let device = paired[index]
            paired[index] = BluetoothPairedRecord(
                name: device.name, address: device.address, isConnected: true,
                classOfDevice: device.classOfDevice)
            outputs.append(
                CoreAudioOutputRecord(
                    id: audioID, uid: "\(normalized):output", name: device.name,
                    isDefaultOutput: false, transportType: kAudioDeviceTransportTypeBluetooth))
        }
        return true
    }

    func disconnectBluetoothDevice(address: String) async -> Bool {
        let normalized = BluetoothDeviceItem.normalizeAddress(address)
        disconnectCalls.append(normalized)
        if let index = paired.firstIndex(where: {
            BluetoothDeviceItem.normalizeAddress($0.address) == normalized
        }) {
            let device = paired[index]
            paired[index] = BluetoothPairedRecord(
                name: device.name, address: device.address, isConnected: false,
                classOfDevice: device.classOfDevice)
            outputs.removeAll { BluetoothDeviceItem.addressMatchesUID(normalized, uid: $0.uid) }
        }
        return true
    }

    func fetchBatteryOutput() async -> String? {
        batteryFetchCount += 1
        return batteryOutput
    }
}
