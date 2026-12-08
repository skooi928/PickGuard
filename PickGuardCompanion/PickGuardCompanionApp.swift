import SwiftUI
import UserNotifications

@main
struct PickGuardCompanionApp: App {
    @StateObject private var alarmManager: AlarmAudioManager
    @StateObject private var bleManager: BLEManager
    @StateObject private var locationManager: LocationManager

    init() {
        let alarm = AlarmAudioManager()
        let ble = BLEManager(alarmManager: alarm)
        let loc = LocationManager()
        loc.onLocationUpdate = { location in
            ble.sendLocation(location)
        }
        _alarmManager = StateObject(wrappedValue: alarm)
        _bleManager = StateObject(wrappedValue: ble)
        _locationManager = StateObject(wrappedValue: loc)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(alarmManager)
                .environmentObject(bleManager)
                .environmentObject(locationManager)
                .onAppear {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) { _, _ in }
                    locationManager.requestPermissionsAndStart()
                }
        }
    }
}