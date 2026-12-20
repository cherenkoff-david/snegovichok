import Foundation
import simd

/// Плотность снегопада.
public enum SnowDensity: Int, CaseIterable {
    case light
    case steady
    case blizzard

    public var title: String {
        switch self {
        case .light: return "Лёгкий"
        case .steady: return "Ровный"
        case .blizzard: return "Метель"
        }
    }

    /// Базовое число частиц на эталонный экран 1920x1080 (масштабируется по площади).
    /// Удвоено, чтобы на кромках окон мог накапливаться заметно больший сугроб
    /// (котёнку нужно ~2× больше снега).
    public var particleBudget: Int {
        switch self {
        case .light: return 4_000
        case .steady: return 10_000
        case .blizzard: return 22_000
        }
    }
}

/// Параметры ветра: сила и направление.
public struct WindModel: Equatable {
    public var speed: Float
    public var angleRadians: Float

    public init(speed: Float = 0.15, angleRadians: Float = .pi / 2) {
        self.speed = speed
        self.angleRadians = angleRadians
    }

    public static let calm = WindModel(speed: 0, angleRadians: .pi / 2)

    /// Вектор скорости ветра в нормализованных единицах экрана.
    public var vector: SIMD2<Float> {
        SIMD2<Float>(cos(angleRadians), sin(angleRadians)) * speed
    }
}

/// Сторона света для ветра.
public enum WindDirection: Int, CaseIterable {
    case north, east, south, west

    public var title: String {
        switch self {
        case .north: return "С"
        case .east: return "В"
        case .south: return "Ю"
        case .west: return "З"
        }
    }

    /// Угол: север — вверх экрана (отрицательный Y), по часовой стрелке.
    public var angleRadians: Float {
        switch self {
        case .north: return -.pi / 2
        case .east: return 0
        case .south: return .pi / 2
        case .west: return .pi
        }
    }
}
