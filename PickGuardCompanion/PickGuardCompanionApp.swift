// PickGuardCompanionApp.swift
import SwiftUI
import UserNotifications

@main
struct PickGuardCompanionApp: App {
    @StateObject private var alarmManager: AlarmAudioManager
    @StateObject private var bleManager: BLEManager

    init() {
        let alarm = AlarmAudioManager()
        _alarmManager = StateObject(wrappedValue: alarm)
        _bleManager = StateObject(wrappedValue: BLEManager(alarmManager: alarm))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(alarmManager)
                .environmentObject(bleManager)
                .onAppear {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) { _, _ in }
                }
        }
    }
}