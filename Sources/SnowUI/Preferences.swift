import Foundation
import SnowEngine

/// Сохраняемые настройки в UserDefaults.
public final class Preferences {
    public static let shared = Preferences()

    private let store = UserDefaults.standard
    private enum Keys {
        static let density = "sneg.density"
        static let windSpeed = "sneg.windSpeed"
        static let windAngle = "sneg.windAngle"
        static let windDirection = "sneg.windDirection"
        static let paused = "sneg.paused"
        static let loginEnabled = "sneg.loginEnabled"
        static let accumulationMode = "sneg.accumulationMode"
    }

    /// Режим «котёнок лепит снеговика» — теперь дефолтный.
    public var accumulationMode: AccumulationMode {
        get {
            guard store.object(forKey: Keys.accumulationMode) != nil else { return .snowman }
            return AccumulationMode(rawValue: store.integer(forKey: Keys.accumulationMode)) ?? .snowman
        }
        set { store.set(newValue.rawValue, forKey: Keys.accumulationMode) }
    }

    public var density: SnowDensity {
        get {
            guard store.object(forKey: Keys.density) != nil else { return .light }
            return SnowDensity(rawValue: store.integer(forKey: Keys.density)) ?? .light
        }
        set { store.set(newValue.rawValue, forKey: Keys.density) }
    }

    public var wind: WindModel {
        get {
            // По умолчанию — ШТИЛЬ (скорость 0). Направление любое, роли не играет.
            let speed = store.object(forKey: Keys.windSpeed) as? Double ?? 0.0
            let angle = store.object(forKey: Keys.windAngle) as? Double ?? Double.pi / 2
            return WindModel(speed: Float(speed), angleRadians: Float(angle))
        }
        set {
            store.set(Double(newValue.speed), forKey: Keys.windSpeed)
            store.set(Double(newValue.angleRadians), forKey: Keys.windAngle)
        }
    }

    /// Текущее направление ветра в терминах UI. Для «север»/«штиль» углы
    /// отличаются, поэтому храним отдельно — это позволяет меню показывать
    /// выбранный пункт галочкой.
    public var windDirection: WindDirection {
        get {
            let raw = store.integer(forKey: Keys.windDirection)
            return WindDirection(rawValue: raw) ?? .south
        }
        set { store.set(newValue.rawValue, forKey: Keys.windDirection) }
    }

    public var isPaused: Bool {
        get { store.bool(forKey: Keys.paused) }
        set { store.set(newValue, forKey: Keys.paused) }
    }

    public var loginEnabled: Bool {
        get { store.bool(forKey: Keys.loginEnabled) }
        set { store.set(newValue, forKey: Keys.loginEnabled) }
    }

    /// Применить настройку автозапуска через SMAppService (macOS 13+).
    public func applyLoginItem() {
        LoginItem.setEnabled(loginEnabled)
    }
}
