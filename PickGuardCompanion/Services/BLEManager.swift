import Foundation
import CoreBluetooth
import UserNotifications

@MainActor
final class BLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "4fafc201-1fb5-459e-8fcc-c5c9c331914b")
    static let statusCharUUID = CBUUID(string: "828917c1-ea55-4d4a-a66e-fd202cea0645")
    private static let restoreID = "com.pickguard.central.restore"

    @Published private(set) var currentState: PickGuardState = .disconnected
    @Published private(set) var bluetoothReady = false
    @Published private(set) var lastRSSI: Int?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var statusCharacteristic: CBCharacteristic?
    private var rssiTimer: Timer?
    private let alarmManager: AlarmAudioManager

    init(alarmManager: AlarmAudioManager) {
        self.alarmManager = alarmManager
        super.init()
        self.central = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
    }

    func startScanning() {
        guard central.state == .poweredOn else { return }
        // Scanning with explicit service UUID works reliably in iOS background mode
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func manualSilence() {
        alarmManager.stopAlarm()
    }

    // MARK: - State Machine Evaluation

    private func applyRemoteStateString(_ raw: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let nextState = PickGuardState(rawValue: cleaned) else { return }

        let previousState = currentState
        currentState = nextState

        if nextState.isAlarming {
            alarmManager.startAlarm()
            if !previousState.isAlarming {
                postLocalBanner(title: nextState.title, body: nextState.subtitle)
            }
        } else if nextState == .armed {
            alarmManager.startArmedStandby()
        } else {
            alarmManager.stopAllAudio()
        }
    }

    private func handleUnexpectedDisconnect() {
        let wasArmed = (currentState == .armed || currentState == .alarmDistance)
        rssiTimer?.invalidate()
        rssiTimer = nil
        lastRSSI = nil

        if wasArmed {
            currentState = .alarmLost
            alarmManager.startAlarm()
            postLocalBanner(
                title: "PickGuard Link Lost!",
                body: "Bluetooth connection dropped while armed."
            )
        } else {
            currentState = .disconnected
            alarmManager.stopAllAudio()
        }

        // Immediately queue reconnect so returning within range auto-restores link
        if let p = peripheral {
            central.connect(p, options: nil)
        } else {
            startScanning()
        }
    }

    private func startRSSIPolling(for peripheral: CBPeripheral) {
        rssiTimer?.invalidate()
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak peripheral] _ in
            peripheral?.readRSSI()
        }
    }

    private func postLocalBanner(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil // Audio is handled directly by AlarmAudioManager at max volume
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let isOn = (central.state == .poweredOn)
        Task { @MainActor in
            self.bluetoothReady = isOn
            if isOn {
                if let p = self.peripheral, p.state != .connected {
                    central.connect(p, options: nil)
                } else {
                    self.startScanning()
                }
            } else {
                self.currentState = .disconnected
                self.alarmManager.stopAllAudio()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let restored = peripherals.first else { return }
        Task { @MainActor in
            self.peripheral = restored
            restored.delegate = self
            if restored.state == .connected {
                restored.discoverServices([Self.serviceUUID])
            } else {
                central.connect(restored, options: nil)
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        guard name == "PickGuard" || advertisementData[CBAdvertisementDataServiceUUIDsKey] != nil else { return }

        Task { @MainActor in
            self.peripheral = peripheral
            peripheral.delegate = self
            central.stopScan()
            central.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            peripheral.discoverServices([Self.serviceUUID])
            self.startRSSIPolling(for: peripheral)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.handleUnexpectedDisconnect()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.statusCharUUID], for: service)
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let char = service.characteristics?.first(where: { $0.uuid == Self.statusCharUUID }) else { return }
        Task { @MainActor in
            self.statusCharacteristic = char
        }
        // Read initial state immediately AND subscribe to future NOTIFY pushes
        peripheral.readValue(for: char)
        peripheral.setNotifyValue(true, for: char)
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == Self.statusCharUUID,
              let data = characteristic.value,
              let stateStr = String(data: data, encoding: .utf8) else { return }

        Task { @MainActor in
            self.applyRemoteStateString(stateStr)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        Task { @MainActor in
            self.lastRSSI = RSSI.intValue
        }
    }
}