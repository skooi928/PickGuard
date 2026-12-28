import Foundation
import UIKit
import CoreBluetooth
import CoreLocation
import UserNotifications
import LocalAuthentication

struct DiscoveredBLEDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
}

@MainActor
final class BLEManager: NSObject, ObservableObject {
    nonisolated static let serviceUUID    = CBUUID(string: "4fafc201-1fb5-459e-8fcc-c5c9c331914b")
    nonisolated static let statusCharUUID = CBUUID(string: "828917c1-ea55-4d4a-a66e-fd202cea0645")
    nonisolated static let cmdCharUUID    = CBUUID(string: "9a48ecba-2e92-432f-8d0a-2e5714c30101")
    private static let restoreID = "com.pickguard.central.restore"

    @Published private(set) var currentState: PickGuardState = .disconnected
    @Published private(set) var bluetoothReady = false
    @Published private(set) var isConnected = false
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredDevices: [DiscoveredBLEDevice] = []
    @Published private(set) var selectedDeviceName: String?
    @Published private(set) var selectedDeviceID: UUID?
    @Published private(set) var connectedDeviceID: UUID?
    @Published private(set) var deviceNameError: String?
    @Published private(set) var connectionError: String?
    @Published private(set) var estimatedDistance: Double?
    @Published private(set) var espRSSI: Int?
    @Published private(set) var alertLimitMeters: Double = 1.5
    @Published private(set) var calibratedTx1m: Int = -59
    @Published private(set) var homeRadiusMeters: Double = 50.0
    @Published private(set) var homeDistanceMeters: Double?
    @Published private(set) var savedHomeCoordinate: CLLocationCoordinate2D?
    @Published private(set) var espVolume: Int = 100
    @Published private(set) var sharePhoneModel =
        UserDefaults.standard.object(forKey: "pg_share_phone_model") as? Bool ?? false
    @Published private(set) var requiresAuthenticatedSilence =
        UserDefaults.standard.bool(forKey: "pg_confirmed_alarm_pending")
    @Published private(set) var authenticationError: String?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var pendingPeripheral: CBPeripheral?
    private var isSwitchingDevice = false
    private var statusCharacteristic: CBCharacteristic?
    private var cmdCharacteristic: CBCharacteristic?
    private var pendingLocation: CLLocation?
    private var pendingHomePayload: String?
    private let alarmManager: AlarmAudioManager
    private var confirmationAcknowledged =
        UserDefaults.standard.bool(forKey: "pg_confirmed_alarm_acknowledged")
    private var lastDeviceID: UUID? =
        UserDefaults.standard.string(forKey: "pg_last_device_id").flatMap(UUID.init(uuidString:))
    private var autoConnectHandled = false

    init(alarmManager: AlarmAudioManager) {
        self.alarmManager = alarmManager
        super.init()
        loadSavedSettings()
        loadSavedHome()
        if requiresAuthenticatedSilence || confirmationAcknowledged {
            currentState = .alarmConfirmed
            if requiresAuthenticatedSilence {
                alarmManager.startAlarm()
            }
        }
        self.central = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
    }

    func startScanning(resetAutoConnect: Bool = true) {
        guard central.state == .poweredOn else { return }
        if resetAutoConnect { autoConnectHandled = false }
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        isScanning = true
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func rememberLastDevice(_ peripheral: CBPeripheral) {
        lastDeviceID = peripheral.identifier
        autoConnectHandled = true
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "pg_last_device_id")
        if let name = selectedDeviceName ?? peripheral.name {
            UserDefaults.standard.set(name, forKey: "pg_last_device_name")
        }
    }

    private func autoConnectIfNeeded(to device: DiscoveredBLEDevice) {
        guard !autoConnectHandled,
              device.id == lastDeviceID,
              bluetoothReady,
              !isConnected,
              !isSwitchingDevice,
              pendingPeripheral == nil,
              currentState == .disconnected,
              !requiresAuthenticatedSilence,
              !confirmationAcknowledged else { return }
        autoConnectHandled = true
        connect(to: device)
    }

    func connect(to device: DiscoveredBLEDevice) {
        guard bluetoothReady,
              let target = peripheralsByID[device.id],
              !requiresAuthenticatedSilence,
              currentState != .alarmConfirmed else { return }
        guard !isConnected || currentState == .disarmed else {
            connectionError = "Disarm the current device before switching."
            return
        }

        connectionError = nil
        deviceNameError = nil
        selectedDeviceID = device.id
        selectedDeviceName = device.name
        central.stopScan()
        isScanning = false

        if peripheral?.identifier == target.identifier {
            if target.state != .connected {
                target.delegate = self
                central.connect(target, options: nil)
            }
            return
        }

        if let current = peripheral, current.state == .connected {
            pendingPeripheral = target
            isSwitchingDevice = true
            isConnected = false
            connectedDeviceID = nil
            central.cancelPeripheralConnection(current)
        } else {
            if let current = peripheral {
                central.cancelPeripheralConnection(current)
            }
            peripheral = target
            target.delegate = self
            central.connect(target, options: nil)
        }
    }

    func renameConnectedDevice(_ requestedName: String) {
        let name = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-")
        guard name.utf8.count <= 20,
              !name.isEmpty,
              name.unicodeScalars.allSatisfy({ allowedCharacters.contains($0) }) else {
            deviceNameError = "Use 1–20 letters, numbers, spaces, hyphens, or underscores."
            return
        }
        guard isConnected, let id = connectedDeviceID else {
            deviceNameError = "Connect to an ESP32-S3 device before renaming it."
            return
        }
        guard cmdCharacteristic != nil else {
            deviceNameError = "The Bluetooth connection is still being prepared. Try again shortly."
            return
        }

        deviceNameError = nil
        selectedDeviceName = name
        UserDefaults.standard.set(name, forKey: "pg_device_name_\(id.uuidString)")
        writeCommand("NAME:\(name)")
    }

    // MARK: - Remote Dashboard Controls over BLE

    func setArmed(_ arm: Bool) {
        writeCommand(arm ? "ARM:1" : "ARM:0")
    }

    func stepEspVolume(by delta: Int) {
        let next = min(max(espVolume + delta, 0), 100)
        espVolume = next
        UserDefaults.standard.set(next, forKey: "pg_esp_volume")
        writeCommand("VOL:\(next)")
    }

    func setSharePhoneModel(_ share: Bool) {
        sharePhoneModel = share
        UserDefaults.standard.set(share, forKey: "pg_share_phone_model")
        writeCommand(share ? "MODEL:\(Self.phoneModelName())" : "MODEL:")
    }

    func setAlertLimit(_ meters: Double) {
        let clamped = min(max(meters, 0.5), 20.0)
        alertLimitMeters = clamped
        UserDefaults.standard.set(clamped, forKey: "pg_alert_limit")
        writeCommand(String(format: "LIMIT:%.1f", locale: Locale(identifier: "en_US_POSIX"), clamped))
    }

    func setHomeRadius(_ meters: Double) {
        let clamped = min(max(meters, 20.0), 500.0)
        homeRadiusMeters = clamped
        UserDefaults.standard.set(clamped, forKey: "pg_home_radius")
        writeCommand(String(format: "HRAD:%.0f", locale: Locale(identifier: "en_US_POSIX"), clamped))
    }

    func calibrateAt1Meter() {
        writeCommand("CAL")
    }

    func manualSilence() {
        guard !requiresAuthenticatedSilence else { return }
        alarmManager.stopAlarm(resumeStandby: currentState == .armed)
    }

    func authenticateAndSilence() async {
        authenticationError = nil
        let context = LAContext()
        var evaluationError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evaluationError) else {
            authenticationError = evaluationError?.localizedDescription ?? "Device authentication is unavailable."
            return
        }

        do {
            guard try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Authenticate to silence the confirmed pickpocket alarm."
            ) else {
                authenticationError = "Authentication was not completed."
                return
            }

            requiresAuthenticatedSilence = false
            UserDefaults.standard.set(false, forKey: "pg_confirmed_alarm_pending")
            confirmationAcknowledged = true
            UserDefaults.standard.set(true, forKey: "pg_confirmed_alarm_acknowledged")
            alarmManager.stopAlarm(resumeStandby: false)
            writeCommand("ACK_CONFIRMATION")
        } catch {
            authenticationError = error.localizedDescription
        }
    }

    func sendLocation(_ location: CLLocation) {
        pendingLocation = location
        let payload = String(
            format: "GPS:%.6f,%.6f,%.0f",
            locale: Locale(identifier: "en_US_POSIX"),
            location.coordinate.latitude,
            location.coordinate.longitude,
            location.timestamp.timeIntervalSince1970
        )
        writeCommand(payload)
    }

    func setHomeLocation(_ coordinate: CLLocationCoordinate2D) {
        savedHomeCoordinate = coordinate
        UserDefaults.standard.set(true, forKey: "pg_home_set")
        UserDefaults.standard.set(coordinate.latitude, forKey: "pg_home_lat")
        UserDefaults.standard.set(coordinate.longitude, forKey: "pg_home_lon")

        let payload = String(
            format: "HOME:%.6f,%.6f",
            locale: Locale(identifier: "en_US_POSIX"),
            coordinate.latitude,
            coordinate.longitude
        )
        pendingHomePayload = payload
        writeCommand(payload)
    }

    func clearHomeLocation() {
        savedHomeCoordinate = nil
        homeDistanceMeters = nil
        UserDefaults.standard.set(false, forKey: "pg_home_set")
        UserDefaults.standard.removeObject(forKey: "pg_home_lat")
        UserDefaults.standard.removeObject(forKey: "pg_home_lon")

        pendingHomePayload = "CLEAR_HOME"
        writeCommand("CLEAR_HOME")
    }

    private func loadSavedSettings() {
        let defaults = UserDefaults.standard
        if let savedLimit = defaults.object(forKey: "pg_alert_limit") as? Double {
            alertLimitMeters = min(max(savedLimit, 0.5), 20.0)
        }
        if let savedRadius = defaults.object(forKey: "pg_home_radius") as? Double {
            homeRadiusMeters = min(max(savedRadius, 20.0), 500.0)
        }
        if defaults.object(forKey: "pg_esp_volume") != nil {
            espVolume = min(max(defaults.integer(forKey: "pg_esp_volume"), 0), 100)
        }
    }

    private func pushSavedSettings() {
        let defaults = UserDefaults.standard
        var commands: [String] = []
        if let limit = defaults.object(forKey: "pg_alert_limit") as? Double {
            commands.append(String(format: "LIMIT:%.1f", locale: Locale(identifier: "en_US_POSIX"), limit))
        }
        if let radius = defaults.object(forKey: "pg_home_radius") as? Double {
            commands.append(String(format: "HRAD:%.0f", locale: Locale(identifier: "en_US_POSIX"), radius))
        }
        if defaults.object(forKey: "pg_esp_volume") != nil {
            commands.append("VOL:\(defaults.integer(forKey: "pg_esp_volume"))")
        }
        for (index, command) in commands.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(index + 1)) { [weak self] in
                self?.writeCommand(command)
            }
        }
    }

    private func loadSavedHome() {
        if UserDefaults.standard.bool(forKey: "pg_home_set") {
            let lat = UserDefaults.standard.double(forKey: "pg_home_lat")
            let lon = UserDefaults.standard.double(forKey: "pg_home_lon")
            if lat != 0.0 || lon != 0.0 {
                savedHomeCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
    }

    private static let phoneModelNames: [String: String] = [
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8",
        "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE 2",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE 3", "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
    ]

    private static func phoneModelName() -> String {
        var info = utsname()
        uname(&info)
        let identifier = withUnsafeBytes(of: &info.machine) { raw -> String in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
        return phoneModelNames[identifier] ?? identifier
    }

    private func writeCommand(_ payload: String) {
        guard let p = peripheral,
              p.state == .connected,
              let cmdChar = cmdCharacteristic,
              let data = payload.data(using: .utf8) else { return }

        let writeType: CBCharacteristicWriteType = cmdChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        p.writeValue(data, for: cmdChar, type: writeType)
        if payload == pendingHomePayload {
            pendingHomePayload = nil
        }
    }

    // MARK: - Telemetry & State Machine Parsing

    // Expected format: STATE,dist,rssi,limit,tx1m,hrad,hset,hdist,vol
    private func parseTelemetry(_ raw: String) {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        guard let stateToken = parts.first,
              let nextState = PickGuardState(rawValue: String(stateToken)) else { return }

        let previousState = currentState
        currentState = nextState

        if parts.count >= 8 {
            if let dist = Double(parts[1]), dist >= 0 {
                estimatedDistance = dist
            } else {
                estimatedDistance = nil
            }
            if let rssi = Int(parts[2]), rssi != 0 {
                espRSSI = rssi
            }
            if let lim = Double(parts[3]) {
                alertLimitMeters = lim
            }
            if let tx = Int(parts[4]) {
                calibratedTx1m = tx
            }
            if let hrad = Double(parts[5]) {
                homeRadiusMeters = hrad
            }
            let hset = (parts[6] == "1")
            if hset, let hdist = Double(parts[7]), hdist >= 0 {
                homeDistanceMeters = hdist
            } else {
                homeDistanceMeters = nil
            }
        }

        if parts.count >= 9, let vol = Int(parts[8]) {
            espVolume = vol
        }

        if nextState == .alarmConfirmed {
            if confirmationAcknowledged {
                writeCommand("ACK_CONFIRMATION")
            } else {
                requiresAuthenticatedSilence = true
                UserDefaults.standard.set(true, forKey: "pg_confirmed_alarm_pending")
                alarmManager.startAlarm()
                if !previousState.isAlarming {
                    postLocalBanner(title: nextState.title, body: nextState.subtitle)
                }
            }
        } else if requiresAuthenticatedSilence {
            currentState = .alarmConfirmed
            alarmManager.startAlarm()
        } else if nextState.isAlarming {
            if confirmationAcknowledged {
                confirmationAcknowledged = false
                UserDefaults.standard.set(false, forKey: "pg_confirmed_alarm_acknowledged")
            }
            alarmManager.startAlarm()
            if !previousState.isAlarming {
                postLocalBanner(title: nextState.title, body: nextState.subtitle)
            }
        } else {
            if confirmationAcknowledged {
                confirmationAcknowledged = false
                UserDefaults.standard.set(false, forKey: "pg_confirmed_alarm_acknowledged")
            }
            if nextState == .armed {
                alarmManager.startArmedStandby()
            } else {
                alarmManager.stopAllAudio()
            }
        }
    }

    private func handleUnexpectedDisconnect() {
        let wasArmed = (currentState == .armed || currentState == .alarmDistance)
        isConnected = false
        connectedDeviceID = nil
        estimatedDistance = nil
        espRSSI = nil
        cmdCharacteristic = nil

        if requiresAuthenticatedSilence || confirmationAcknowledged {
            currentState = .alarmConfirmed
            if requiresAuthenticatedSilence {
                alarmManager.startAlarm()
            }
        } else if wasArmed {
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

        if let p = peripheral {
            central.connect(p, options: nil)
        } else {
            startScanning(resetAutoConnect: false)
        }
    }

    private func postLocalBanner(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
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
                    self.startScanning(resetAutoConnect: false)
                }
            } else {
                self.isScanning = false
                self.isConnected = false
                self.connectedDeviceID = nil
                if self.isSwitchingDevice, let pending = self.pendingPeripheral {
                    self.peripheral = pending
                    self.pendingPeripheral = nil
                    self.isSwitchingDevice = false
                }
                if self.requiresAuthenticatedSilence {
                    self.currentState = .alarmConfirmed
                    self.alarmManager.startAlarm()
                } else {
                    self.currentState = .disconnected
                    self.alarmManager.stopAllAudio()
                }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let restored = peripherals.first else { return }
        Task { @MainActor in
            self.peripheral = restored
            restored.delegate = self
            self.selectedDeviceID = restored.identifier
            self.selectedDeviceName = UserDefaults.standard.string(
                forKey: "pg_device_name_\(restored.identifier.uuidString)"
            ) ?? restored.name ?? "PickGuard ESP32-S3"
            self.rememberLastDevice(restored)
            if restored.state == .connected {
                self.isConnected = true
                self.connectedDeviceID = restored.identifier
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
        guard let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
              serviceUUIDs.contains(Self.serviceUUID),
              let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              manufacturerData.range(of: Data("PGS3".utf8)) != nil else { return }

        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name
            ?? "PickGuard ESP32-S3"
        let rssiValue = RSSI.intValue
        Task { @MainActor in
            self.peripheralsByID[peripheral.identifier] = peripheral
            let savedName = UserDefaults.standard.string(
                forKey: "pg_device_name_\(peripheral.identifier.uuidString)"
            )
            let device = DiscoveredBLEDevice(
                id: peripheral.identifier,
                name: savedName ?? advertisedName,
                rssi: rssiValue
            )
            if let index = self.discoveredDevices.firstIndex(where: { $0.id == device.id }) {
                self.discoveredDevices[index] = device
            } else {
                self.discoveredDevices.append(device)
            }
            self.autoConnectIfNeeded(to: device)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard self.peripheral?.identifier == peripheral.identifier else {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            self.isConnected = true
            self.connectedDeviceID = peripheral.identifier
            self.connectionError = nil
            self.rememberLastDevice(peripheral)
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            if self.isSwitchingDevice, self.peripheral?.identifier == peripheral.identifier {
                self.isSwitchingDevice = false
                self.isConnected = false
                self.connectedDeviceID = nil
                self.estimatedDistance = nil
                self.espRSSI = nil
                self.statusCharacteristic = nil
                self.cmdCharacteristic = nil
                self.currentState = .disconnected
                if let next = self.pendingPeripheral {
                    self.pendingPeripheral = nil
                    self.peripheral = next
                    next.delegate = self
                    central.connect(next, options: nil)
                }
                return
            }
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            self.handleUnexpectedDisconnect()
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            self.isConnected = false
            self.connectedDeviceID = nil
            self.selectedDeviceID = nil
            self.selectedDeviceName = nil
            self.connectionError = error?.localizedDescription ?? "Could not connect to the selected device."
            self.startScanning(resetAutoConnect: false)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.statusCharUUID, Self.cmdCharUUID], for: service)
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let chars = service.characteristics else { return }
        Task { @MainActor in
            for char in chars {
                if char.uuid == Self.statusCharUUID {
                    self.statusCharacteristic = char
                    peripheral.readValue(for: char)
                    peripheral.setNotifyValue(true, for: char)
                } else if char.uuid == Self.cmdCharUUID {
                    self.cmdCharacteristic = char
                    if self.confirmationAcknowledged {
                        self.writeCommand("ACK_CONFIRMATION")
                    }
                    if let homeCmd = self.pendingHomePayload {
                        self.writeCommand(homeCmd)
                    }
                    if let loc = self.pendingLocation {
                        self.sendLocation(loc)
                    }
                    // Send the saved threshold, home radius and volume again on every connect.
                    self.pushSavedSettings()
                    // Send the phone model preference on every connection.
                    self.writeCommand(
                        self.sharePhoneModel ? "MODEL:\(Self.phoneModelName())" : "MODEL:"
                    )
                }
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == Self.statusCharUUID,
              let data = characteristic.value,
              let telemetryStr = String(data: data, encoding: .utf8) else { return }

        Task { @MainActor in
            self.parseTelemetry(telemetryStr)
        }
    }
}