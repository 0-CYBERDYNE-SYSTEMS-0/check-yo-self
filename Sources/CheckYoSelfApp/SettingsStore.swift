import Foundation
import CheckYoSelfCore

@MainActor
final class SettingsStore {
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let checkSchedule = "checkyoself.checkSchedule"
        static let holdDuration = "checkyoself.holdDuration"
        static let alertStyle = "checkyoself.alertStyle"
        static let alertAppearance = "checkyoself.alertAppearance"
        static let sensitivity = "checkyoself.sensitivity"
        static let baseline = "checkyoself.baseline"
        static let liveMeterDrawer = "checkyoself.liveMeterDrawer"
    }

    var checkSchedule: CheckSchedule {
        get {
            guard let raw = defaults.string(forKey: Keys.checkSchedule),
                  let schedule = CheckSchedule(rawValue: raw) else {
                return .smartPulse
            }
            return schedule
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.checkSchedule) }
    }

    var holdDuration: HoldDuration {
        get {
            guard let raw = defaults.string(forKey: Keys.holdDuration),
                  let hold = HoldDuration(rawValue: raw) else {
                return .balanced
            }
            return hold
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.holdDuration) }
    }

    var alertStyle: AlertStyle {
        get {
            guard let raw = defaults.string(forKey: Keys.alertStyle),
                  let style = AlertStyle(rawValue: raw) else {
                return .edgeVignette
            }
            return style
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.alertStyle) }
    }

    var alertAppearance: AlertAppearance {
        get {
            guard let data = defaults.data(forKey: Keys.alertAppearance),
                  let decoded = try? JSONDecoder().decode(AlertAppearance.self, from: data) else {
                return AlertAppearance()
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.alertAppearance)
            }
        }
    }

    var sensitivity: SensitivityPreset {
        get {
            guard let raw = defaults.string(forKey: Keys.sensitivity),
                  let preset = SensitivityPreset(rawValue: raw) else {
                return .normal
            }
            return preset
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.sensitivity) }
    }

    var liveMeterDrawer: LiveMeterDrawer {
        get {
            guard let raw = defaults.string(forKey: Keys.liveMeterDrawer),
                  let drawer = LiveMeterDrawer(rawValue: raw) else {
                return .none
            }
            return drawer
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.liveMeterDrawer) }
    }

    var baseline: CalibrationBaseline? {
        get {
            guard let data = defaults.data(forKey: Keys.baseline) else { return nil }
            return try? JSONDecoder().decode(CalibrationBaseline.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.baseline)
            } else {
                defaults.removeObject(forKey: Keys.baseline)
            }
        }
    }
}
