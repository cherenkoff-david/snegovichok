import Foundation
import simd

/// Унифицированные данные одной частицы для GPU. Память выровнена под Metal buffer.
public struct Snowflake {
    /// Позиция в пикселях (лево- верх, ось Y вниз).
    public var position: SIMD2<Float>
    /// Скорость падения в пикселях/секунду.
    public var velocity: SIMD2<Float>
    /// Радиус в пикселях (size).
    public var radius: Float
    /// Индивидуальная фаза для покачивания/мерцания.
    public var phase: Float
    /// 1.0 если снежинка лежит на кромке окна (сугроб).
    public var stuck: Float
    /// Сколько времени снежинка уже лежит на кромке (секунды).
    public var stuckTime: Float
    /// «Жизнь» сброшенной котёнком снежинки: 1 = норма, убывает до 0 за доли
    /// секунды — такая снежинка быстро тает/испаряется и уходит с экрана.
    /// Для обычных снежинок всегда 1.
    public var fade: Float
    /// Глубина/параллакс: 0 = далеко (мелко, тускло, медленно, малый снос),
    /// 1 = близко (крупно, ярко, быстро, большой снос). Даёт объём/параллакс.
    public var depth: Float

    public init(position: SIMD2<Float> = .zero,
                velocity: SIMD2<Float> = .zero,
                radius: Float = 1,
                phase: Float = 0,
                stuck: Float = 0,
                stuckTime: Float = 0,
                fade: Float = 1,
                depth: Float = 0.5) {
        self.position = position
        self.velocity = velocity
        self.radius = radius
        self.phase = phase
        self.stuck = stuck
        self.stuckTime = stuckTime
        self.fade = fade
        self.depth = depth
    }
}

/// Uniform для compute- и render-проходов.
/// Память выровнена под Metal: поля идут в том же порядке и с теми же
/// типами, что и `struct SnowUniforms` в Shaders.metal (включая выравнивание
/// float4-полей до 16 байт).
public struct SnowUniforms {
    public var viewportSize: SIMD2<Float>
    /// Высота полосы меню-бара в drawable-пикселях — снег туда не сыплется.
    public var topInset: Float
    public var deltaTime: Float
    public var time: Float
    public var windVector: SIMD2<Float>
    public var gravity: Float
    public var collisionBias: Float
    /// 1 = снег копится шапкой без таяния (режим «снеговик»), 0 = тает.
    public var accumulateOnly: Float
    /// x = число валидных sweep-прямоугольников (0…4); yzw — выравнивание.
    public var sweepMeta: SIMD4<Float>
    /// Зоны, «выметенные» котёнком (drawable px: minX,minY,maxX,maxY).
    public var sweepRects: (
        SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
    )
    /// Порыв при перетаскивании окна: origin.xy, dir.xy.
    public var gustOriginDir: SIMD4<Float>
    /// strength, radius (drawable px), 0, 0.
    public var gustStrengthRadius: SIMD4<Float>

    public init(viewportSize: SIMD2<Float> = .zero,
                topInset: Float = 0,
                deltaTime: Float = 0,
                time: Float = 0,
                windVector: SIMD2<Float> = .zero,
                gravity: Float = 60,
                collisionBias: Float = 0,
                accumulateOnly: Float = 0) {
        self.viewportSize = viewportSize
        self.topInset = topInset
        self.deltaTime = deltaTime
        self.time = time
        self.windVector = windVector
        self.gravity = gravity
        self.collisionBias = collisionBias
        self.accumulateOnly = accumulateOnly
        self.sweepMeta = .zero
        self.sweepRects = (.zero, .zero, .zero, .zero)
        self.gustOriginDir = .zero
        self.gustStrengthRadius = .zero
    }
}

/// Прямоугольник коллизии — верхняя кромка окна, на которой копится снег.
public struct CollisionRect {
    public var minX: Float
    public var minY: Float
    public var maxX: Float
    public var maxY: Float

    public init(minX: Float, minY: Float, maxX: Float, maxY: Float) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    public func contains(_ p: SIMD2<Float>) -> Bool {
        p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY
    }
}
