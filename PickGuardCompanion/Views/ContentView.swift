import SwiftUI
import CoreLocation

struct ContentView: View {
    @EnvironmentObject var alarmManager: AlarmAudioManager
    @EnvironmentObject var bleManager: BLEManager
    @EnvironmentObject var locationManager: LocationManager

    @State private var showHomeMapPicker = false
    @State private var showCalibrateAlert = false

    @State private var draftLimit: Double = 1.5
    @State private var isDraggingLimit = false

    @State private var draftDeviceName: String = ""
    @State private var draftWifiSsid: String = ""
    @State private var draftWifiPassword: String = ""

    @State private var draftHomeRadius: Double = 50.0
    @State private var isDraggingRadius = false

    var body: some View {
        TabView {
            guardTab
                .tabItem { Label("Guard", systemImage: "shield.fill") }
            settingsTab
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
        .onChange(of: bleManager.alertLimitMeters) { newValue in
            if !isDraggingLimit { draftLimit = newValue }
        }
        .onChange(of: bleManager.homeRadiusMeters) { newValue in
            if !isDraggingRadius { draftHomeRadius = newValue }
        }
        .onChange(of: bleManager.selectedDeviceName) { newValue in
            if let newValue { draftDeviceName = newValue }
        }
        .onAppear {
            draftLimit = bleManager.alertLimitMeters
            draftHomeRadius = bleManager.homeRadiusMeters
            draftDeviceName = bleManager.selectedDeviceName ?? ""
            draftWifiSsid = bleManager.savedWifiSsid
            draftWifiPassword = bleManager.savedWifiPassword
        }
        .sheet(isPresented: $showHomeMapPicker) {
            HomeMapPickerView()
        }
        .overlay {
            if bleManager.requiresAuthenticatedSilence {
                authenticatedSilenceView
            }
        }
        .alert("Calibrate at 1 Metre", isPresented: $showCalibrateAlert) {
            Button("Calibrate Now") {
                bleManager.calibrateAt1Meter()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hold your iPhone exactly 1 metre away from the PickGuard ESP32 for 5 seconds, then tap Calibrate Now.")
        }
    }

    // MARK: - Tabs

    private var guardTab: some View {
        NavigationStack {
            Form {
                deviceSection
                radarSection
                controlsSection
            }
            .navigationTitle("PickGuard")
        }
    }

    private var settingsTab: some View {
        NavigationStack {
            Form {
                volumeSection
                thresholdSection
                geofenceSection
                wifiSection
                diagnosticsSection
            }
            .navigationTitle("Settings")
        }
    }

    private var authenticatedSilenceView: some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.orange)

            Text("Pickpocketing Confirmed")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)

            Text("The phone alarm will continue until you authenticate with Face ID or your iPhone passcode.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            Button {
                Task {
                    await bleManager.authenticateAndSilence()
                }
            } label: {
                Label("Authenticate to Silence", systemImage: "faceid")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .buttonStyle(.borderedProminent)

            if let error = bleManager.authenticationError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .background(Color.black.opacity(0.85))
        .ignoresSafeArea()
    }

    // MARK: - Sections

    private var deviceSection: some View {
        Section("Bluetooth Device") {
            if bleManager.isConnected, let name = bleManager.selectedDeviceName {
                Label("Connected to \(name)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)

                TextField("Bluetooth name", text: $draftDeviceName)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()

                Button("Change Bluetooth Name") {
                    bleManager.renameConnectedDevice(draftDeviceName)
                }
                .disabled(draftDeviceName == bleManager.selectedDeviceName)

                if let error = bleManager.deviceNameError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } else if let name = bleManager.selectedDeviceName {
                Label("Connecting to \(name)…", systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
            }

            if let error = bleManager.connectionError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if bleManager.discoveredDevices.isEmpty {
                Text(bleManager.isScanning ? "Searching for ESP32-S3 devices…" : "No ESP32-S3 devices found.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(bleManager.discoveredDevices) { device in
                    Button {
                        bleManager.connect(to: device)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name)
                                    .foregroundStyle(.primary)
                                Text("Signal: \(device.rssi) dBm")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if bleManager.connectedDeviceID == device.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else if bleManager.selectedDeviceID == device.id && !bleManager.isConnected {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(
                        !bleManager.bluetoothReady ||
                        (bleManager.isConnected && bleManager.currentState != .disarmed)
                    )
                }
            }

            Button {
                bleManager.startScanning()
            } label: {
                Label(
                    bleManager.isScanning ? "Scanning for ESP32-S3 Devices" : "Scan for ESP32-S3 Devices",
                    systemImage: "arrow.clockwise"
                )
            }
            .disabled(
                !bleManager.bluetoothReady ||
                (bleManager.isConnected && bleManager.currentState != .disarmed)
            )
        }
    }

    private var radarSection: some View {
        let maxMeters = 12.0
        let activeLimit = isDraggingLimit ? draftLimit : bleManager.alertLimitMeters
        let limitDiameter = max(24.0, min(170.0, (activeLimit / maxMeters) * 170.0))
        let distanceLabel = bleManager.estimatedDistance.map { String(format: "%.1f m", $0) } ?? "-- m"
        let signalLabel = bleManager.espRSSI.map {
            "Signal: \($0) dBm  •  1m Ref: \(bleManager.calibratedTx1m) dBm"
        } ?? "Searching for PickGuard over Bluetooth..."

        return Section {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1.5)
                        .frame(width: 170, height: 170)

                    Circle()
                        .stroke(style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                        .foregroundStyle(.orange)
                        .frame(width: limitDiameter, height: limitDiameter)

                    Circle()
                        .fill(Color.primary)
                        .frame(width: 10, height: 10)

                    if let dist = bleManager.estimatedDistance {
                        let radius = min(dist / maxMeters, 1.0) * 85.0
                        Circle()
                            .fill(dist > activeLimit ? Color.red : Color.green)
                            .frame(width: 16, height: 16)
                            .offset(x: radius * 0.707, y: -radius * 0.707)
                            .animation(.easeOut(duration: 0.35), value: dist)
                    }
                }
                .padding(.top, 6)

                Text(distanceLabel)
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                    .monospacedDigit()

                HStack(spacing: 8) {
                    Circle()
                        .fill(bleManager.currentState.tintColor)
                        .frame(width: 10, height: 10)
                    Text(bleManager.currentState.title)
                        .font(.headline)
                }

                Text(signalLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var controlsSection: some View {
        let isDisarmed = (bleManager.currentState == .disarmed)
        return Section {
            if alarmManager.isPlaying {
                Button(role: .destructive) {
                    bleManager.manualSilence()
                } label: {
                    Label("Silence Phone Alarm Now", systemImage: "speaker.slash.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
            }

            Button {
                bleManager.setArmed(isDisarmed)
            } label: {
                Label(
                    isDisarmed ? "Arm PickGuard" : "Disarm PickGuard",
                    systemImage: isDisarmed ? "lock.shield.fill" : "lock.open.fill"
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .disabled(!bleManager.isConnected)
        }
    }

    private var volumeSection: some View {
        let vol = bleManager.espVolume
        return Section("ESP32 Buzzer Volume") {
            HStack {
                Label(
                    vol == 0 ? "ESP32 Muted (Phone Only)" : "Alarm Volume",
                    systemImage: vol == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
                )
                Spacer()
                Text("\(vol)%")
                    .font(.headline)
                    .monospacedDigit()
                    .foregroundStyle(vol == 0 ? .orange : .secondary)
            }

            HStack(spacing: 12) {
                Button {
                    bleManager.stepEspVolume(by: -20)
                } label: {
                    Label("Lower", systemImage: "speaker.minus.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .disabled(!bleManager.isConnected || vol <= 0)

                Button {
                    bleManager.stepEspVolume(by: 20)
                } label: {
                    Label("Increase", systemImage: "speaker.plus.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .disabled(!bleManager.isConnected || vol >= 100)
            }
        }
    }

    private var thresholdSection: some View {
        let activeLimit = isDraggingLimit ? draftLimit : bleManager.alertLimitMeters
        let formattedLimit = String(format: "%.1f m", activeLimit)

        return Section("Proximity Threshold") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Alert Distance")
                    Spacer()
                    Text(formattedLimit)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: $draftLimit,
                    in: 0.5...10.0,
                    step: 0.5,
                    onEditingChanged: { editing in
                        isDraggingLimit = editing
                        if !editing {
                            bleManager.setAlertLimit(draftLimit)
                        }
                    }
                )
                .disabled(!bleManager.isConnected)
            }

            Button {
                showCalibrateAlert = true
            } label: {
                Label("Calibrate Signal at 1 m", systemImage: "tuningfork")
            }
            .disabled(!bleManager.isConnected)
        }
    }

    private var geofenceSection: some View {
        let activeRadius = Int(isDraggingRadius ? draftHomeRadius : bleManager.homeRadiusMeters)

        return Section("Home Geofence (Auto-Arm / Disarm)") {
            Button {
                showHomeMapPicker = true
            } label: {
                HStack {
                    Text("Home Location")
                        .foregroundStyle(.primary)
                    Spacer()
                    if let home = bleManager.savedHomeCoordinate {
                        let homeText = String(format: "%.4f, %.4f", home.latitude, home.longitude)
                        Text(homeText)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Not Set (Manual)")
                            .foregroundStyle(.blue)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if let hdist = bleManager.homeDistanceMeters {
                let zoneText = hdist > bleManager.homeRadiusMeters ? "Away" : "At Home"
                HStack {
                    Text("Distance from Home")
                    Spacer()
                    Text("\(Int(hdist)) m (\(zoneText))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Home Radius")
                    Spacer()
                    Text("\(activeRadius) m")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: $draftHomeRadius,
                    in: 20...200,
                    step: 10,
                    onEditingChanged: { editing in
                        isDraggingRadius = editing
                        if !editing {
                            bleManager.setHomeRadius(draftHomeRadius)
                        }
                    }
                )
                .disabled(!bleManager.isConnected)
            }
        }
    }

    private var wifiSection: some View {
        let statusText: String = {
            switch bleManager.espWifiState {
            case 2: return bleManager.savedWifiSsid.isEmpty ? "Connected" : "Connected to \(bleManager.savedWifiSsid)"
            case 1: return "Connecting…"
            default: return "Not set"
            }
        }()
        let statusColor: Color = {
            switch bleManager.espWifiState {
            case 2: return .green
            case 1: return .orange
            default: return .secondary
            }
        }()

        return Section("ESP32 Internet (iPhone Hotspot)") {
            TextField("Hotspot name (this iPhone's name)", text: $draftWifiSsid)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("Hotspot password", text: $draftWifiPassword)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button {
                bleManager.setWifiCredentials(ssid: draftWifiSsid, password: draftWifiPassword)
            } label: {
                Label("Send Hotspot to ESP32", systemImage: "wifi")
            }
            .disabled(
                !bleManager.isConnected ||
                draftWifiSsid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )

            HStack {
                Text("ESP32 Wi-Fi")
                Spacer()
                Text(statusText)
                    .foregroundStyle(statusColor)
            }

            if let error = bleManager.wifiError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Text("Turn on Personal Hotspot and Maximize Compatibility on this iPhone first. The ESP32 joins the hotspot over 2.4 GHz Wi-Fi. The app sends the saved hotspot to the ESP32 each time it connects.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var diagnosticsSection: some View {
        Section("Phone Alarm & GPS") {
            Toggle("Override Low Volume on Alarm", isOn: $alarmManager.forceMaxVolume)

            HStack {
                Text("Phone GPS")
                Spacer()
                if let loc = locationManager.lastLocation {
                    let gpsText = String(format: "%.5f, %.5f", loc.coordinate.latitude, loc.coordinate.longitude)
                    Text(gpsText)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text("Locating...")
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                alarmManager.startAlarm()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    alarmManager.stopAlarm(resumeStandby: bleManager.currentState == .armed)
                }
            } label: {
                Label("Test Max-Volume Phone Siren", systemImage: "speaker.wave.3.fill")
            }
        }
    }
}