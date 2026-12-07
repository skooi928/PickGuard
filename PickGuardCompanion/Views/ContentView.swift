// Views/ContentView.swift
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var alarmManager: AlarmAudioManager
    @EnvironmentObject var bleManager: BLEManager

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // Status Card
                VStack(spacing: 12) {
                    Image(systemName: bleManager.currentState.isAlarming ? "exclamationmark.triangle.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 56))
                        .foregroundStyle(bleManager.currentState.tintColor)
                        .symbolEffect(.pulse, isActive: bleManager.currentState.isAlarming)

                    Text(bleManager.currentState.title)
                        .font(.title.bold())

                    Text(bleManager.currentState.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(bleManager.currentState.tintColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))

                // Telemetry & Settings
                List {
                    HStack {
                        Text("Bluetooth Radio")
                        Spacer()
                        Text(bleManager.bluetoothReady ? "On" : "Off")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("Signal Strength (RSSI)")
                        Spacer()
                        Text(bleManager.lastRSSI.map { "\($0) dBm" } ?? "--")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Override Low Volume on Alarm", isOn: $alarmManager.forceMaxVolume)
                }
                .listStyle(.insetGrouped)
                .frame(maxHeight: 220)

                // Manual Test / Silence Controls
                if alarmManager.isPlaying {
                    Button(role: .destructive) {
                        bleManager.manualSilence()
                    } label: {
                        Label("Silence Alarm Now", systemImage: "speaker.slash.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        alarmManager.startAlarm()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            alarmManager.stopAlarm(resumeStandby: bleManager.currentState == .armed)
                        }
                    } label: {
                        Label("Test Max-Volume Siren", systemImage: "speaker.wave.3.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("PickGuard")
        }
    }
}