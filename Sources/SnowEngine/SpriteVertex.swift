import Foundation
import simd

/// Вершина простого спрайта (котёнок, снеговик) — точка с размером и цветом.
/// Дорисовывается поверх снега без сложной геометрии.
public struct SpriteVertex {
    public var position: SIMD2<Float>
    public var color: SIMD4<Float>
    public var size: Float

    public init(position: SIMD2<Float>, color: SIMD4<Float>, size: Float) {
        self.position = position
        self.color = color
        self.size = size
    }
}

public struct SpriteUniforms {
    public var viewportSize: SIMD2<Float>
    public init(viewportSize: SIMD2<Float> = .zero) {
        self.viewportSize = viewportSize
    }
}
