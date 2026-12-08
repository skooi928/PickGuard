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

    @State private var draftHomeRadius: Double = 50.0
    @State private var isDraggingRadius = false

    var body: some View {
        NavigationStack {
            Form {
                // 1. Live Proximity Radar & Status Card
                Section {
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1.5)
                                .frame(width: 170, height: 170)

                            let maxMeters = 12.0
                            let activeLimit = isDraggingLimit ? draftLimit : bleManager.alertLimitMeters
                            let limitDiameter = max(24, min(170, (activeLimit / maxMeters) * 170))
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

                        Text(bleManager.estimatedDistance.map { String(format: "%.1f m", $0) } ?? "-- m")
                            .font(.system(size: 38, weight: .bold, design: .rounded))
                            .monospacedDigit()

                        HStack(spacing: 8) {
                            Circle()
                                .fill(bleManager.currentState.tintColor)
                                .frame(width: 10, height: 10)
                            Text(bleManager.currentState.title)
                                .font(.headline)
                        }

                        Text(bleManager.espRSSI.map { "Signal: \($0) dBm  •  1m Ref: \(bleManager.calibratedTx1m) dBm" } ?? "Searching for PickGuard over Bluetooth...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                // 2. Primary Arm / Disarm & Alarm Controls
                Section {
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
                        let shouldArm = (bleManager.currentState == .disarmed)
                        bleManager.setArmed(shouldArm)
                    } label: {
                        Label(
                            bleManager.currentState == .disarmed ? "Arm PickGuard" : "Disarm PickGuard",
                            systemImage: bleManager.currentState == .disarmed ? "lock.shield.fill" : "lock.open.fill"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .disabled(!bleManager.isConnected)
                }

                // 3. ESP32 Buzzer Volume Controls
                Section("ESP32 Buzzer Volume") {
                    HStack {
                        Label(
                            bleManager.espVolume == 0 ? "ESP32 Muted (Phone Only)" : "Alarm Volume",
                            systemImage: bleManager.espVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"
                        )
                        Spacer()
                        Text("\(bleManager.espVolume)%")
                            .font(.headline)
                            .monospacedDigit()
                            .foregroundStyle(bleManager.espVolume == 0 ? .orange : .secondary)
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
                        .disabled(!bleManager.isConnected || bleManager.espVolume <= 0)

                        Button {
                            bleManager.stepEspVolume(by: 20)
                        } label: {
                            Label("Increase", systemImage: "speaker.plus.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!bleManager.isConnected || bleManager.espVolume >= 100)
                    }
                }

                // 4. Proximity Threshold & Calibration
                Section("Proximity Threshold") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Alert Distance")
                            Spacer()
                            Text(String(format: "%.1f m", isDraggingLimit ? draftLimit : bleManager.alertLimitMeters))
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

                // 5. Home Geofence (Auto-Arm / Disarm)
                Section("Home Geofence (Auto-Arm / Disarm)") {
                    Button {
                        showHomeMapPicker = true
                    } label: {
                        HStack {
                            Text("Home Location")
                                .foregroundStyle(.primary)
                            Spacer()
                            if let home = bleManager.savedHomeCoordinate {
                                Text(String(format: "%.4f, %.4f", home.latitude, home.longitude))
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
                        HStack {
                            Text("Distance from Home")
                            Spacer()
                            Text("\(Int(hdist)) m (\(hdist > bleManager.homeRadiusMeters ? "Away" : "At Home"))")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Home Radius")
                            Spacer()
                            Text("\(Int(isDraggingRadius ? draftHomeRadius : bleManager.homeRadiusMeters)) m")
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

                // 6. Phone Audio & Diagnostics
                Section("Phone Alarm & GPS") {
                    Toggle("Override Low Volume on Alarm", isOn: $alarmManager.forceMaxVolume)

                    HStack {
                        Text("Phone GPS")
                        Spacer()
                        if let loc = locationManager.lastLocation {
                            Text(String(format: "%.5f, %.5f", loc.coordinate.latitude, loc.coordinate.longitude))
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
            .navigationTitle("PickGuard")
            .onChange(of: bleManager.alertLimitMeters) { _, newValue in
                if !isDraggingLimit { draftLimit = newValue }
            }
            .onChange(of: bleManager.homeRadiusMeters) { _, newValue in
                if !isDraggingRadius { draftHomeRadius = newValue }
            }
            .onAppear {
                draftLimit = bleManager.alertLimitMeters
                draftHomeRadius = bleManager.homeRadiusMeters
            }
            .sheet(isPresented: $showHomeMapPicker) {
                HomeMapPickerView()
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
    }
}