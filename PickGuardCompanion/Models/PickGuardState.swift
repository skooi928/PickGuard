import SwiftUI

enum PickGuardState: String, Sendable {
    case disconnected  = "DISCONNECTED"
    case disarmed      = "DISARMED"
    case armed         = "ARMED"
    case alarmDistance = "ALARM_DISTANCE"
    case alarmLost     = "ALARM_LOST"

    var isAlarming: Bool {
        self == .alarmDistance || self == .alarmLost
    }

    var title: String {
        switch self {
        case .disconnected:  return "Disconnected"
        case .disarmed:      return "Disarmed"
        case .armed:         return "Armed & Safe"
        case .alarmDistance: return "Alarm: Too Far"
        case .alarmLost:     return "Alarm: Link Lost"
        }
    }

    var subtitle: String {
        switch self {
        case .disconnected:  return "Searching for PickGuard ESP32..."
        case .disarmed:      return "Connected. Arm from ESP32 button or web dashboard."
        case .armed:         return "Monitoring proximity. Phone will ring if separated."
        case .alarmDistance: return "Move back within range to silence automatically."
        case .alarmLost:     return "Bluetooth connection lost while armed!"
        }
    }

    var tintColor: Color {
        switch self {
        case .disconnected:  return .gray
        case .disarmed:      return .blue
        case .armed:         return .green
        case .alarmDistance: return .red
        case .alarmLost:     return .orange
        }
    }
}