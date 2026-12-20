import Foundation
import SnowEngine
import simd

/// Анимация «котёнок катит ком и лепит снеговика».
///
/// Ключевые правила:
///  • Снегопад всё время идёт независимо от режима.
///  • Эпизод привязан к кромке окна или Dock. Эпизод живой, пока кромка
///    стабильна и содержит достаточный слой снега.
///  • Когда слой снега на кромке толстый (`flakeCount >= startThreshold`),
///    по кромке бежит котёнок и катит перед собой ком.
///  • Котёнок и ком НИКОГДА не сливаются: котёнок — отдельный спрайт,
///    ком катится впереди на расстоянии ~1.5 кошачьих тел.
///  • По прибытии на правый край эпизод превращается в снеговика.
///  • При перетаскивании окна кромка сдвигается — пересчитываем координаты
///    котёнка/снеговика относительно НОВОГО положения, а не замораживаем.
public final class SnowmanAnimation {
    public struct LedgeState {
        public var rect: CGRect          // CSS-координаты (top-left) в оверлее
        public var flakeCount: Int       // индикатор толщины снега
        public var coverage: Float       // доля ширины кромки под снегом (0…1)
        public init(rect: CGRect, flakeCount: Int, coverage: Float = 1) {
            self.rect = rect
            self.flakeCount = flakeCount
            self.coverage = coverage
        }
    }

    private struct Episode {
        var startX: Float
        var endX: Float
        var y: Float
        var startedAt: TimeInterval
        var walked: Bool = false
        var finishedAt: TimeInterval?
        var ledgeWidth: Float
    }

    private let walkDuration: TimeInterval = 6.0
    private let snowmanLinger: TimeInterval = 8.0
    /// Порог появления котёнка — пропорционален ширине кромки. Нужен большой
    /// сугроб: полное покрытие (coverage >= 0.98) И толщина ~3.2 снежинки на
    /// px кромки (1111 px → ~3555, 626 px → ~2003). Значение ниже ~4500 (потолок
    /// шапки), чтобы котёнок надёжно срабатывал, а не ловил редкий пик.
    private let startRatio: Float = 3.2

    private func startRequirement(_ width: Float) -> Int {
        max(900, Int(width * startRatio))
    }

    private var episodes: [String: Episode] = [:]
    public var enabled: Bool = true {
        didSet { if !enabled { episodes.removeAll() } }
    }

    public func reset() {
        episodes.removeAll()
    }

    public var debugInfo: String {
        let running = episodes.values.filter { !$0.walked }.count
        let finished = episodes.values.filter { $0.walked }.count
        return "running=\(running) finished=\(finished)"
    }

    public func update(ledges: [LedgeState], now: TimeInterval) {
        guard enabled else { return }
        var active = Set<String>()
        for ledge in ledges {
            let key = edgeKey(for: ledge.rect)
            active.insert(key)

            if var ep = episodes[key] {
                // Геометрию кромки тянем вместе с окном: котёнок и снеговик
                // переезжают вместе с окном, без «срыва».
                ep.startX = Float(ledge.rect.minX)
                ep.endX = Float(ledge.rect.maxX)
                ep.y = Float(ledge.rect.minY)
                ep.ledgeWidth = Float(ledge.rect.width)
                episodes[key] = ep
                // ВАЖНО: уже начатый эпизод НЕ обрываем из-за падения счёта.
                // Котёнок сам выметает снег (sweep), поэтому countStuck во время
                // ходьбы падает — если по нему обрывать, эпизод «мигает» и
                // котёнок бегает бесконечно. Даём дойти до снеговика и отстоять.
                if !ep.walked, now - ep.startedAt >= walkDuration {
                    ep.walked = true
                    ep.finishedAt = now
                    episodes[key] = ep
                }
                if let fin = ep.finishedAt, now - fin > snowmanLinger {
                    episodes.removeValue(forKey: key)
                }
            } else {
                // Котёнку нужен снег по ВСЕЙ ширине окна (coverage ~1.0) и
                // достаточная толщина. Если снег лежит лишь пятном на части
                // кромки (ветер сдул, окно частично под другим окном) — котёнок
                // не выбегает, снег просто лежит.
                guard ledge.coverage >= 0.98,
                      ledge.flakeCount >= startRequirement(Float(ledge.rect.width)),
                      ledge.rect.width >= 120 else { continue }
                episodes[key] = Episode(startX: Float(ledge.rect.minX),
                                        endX: Float(ledge.rect.maxX),
                                        y: Float(ledge.rect.minY),
                                        startedAt: now,
                                        ledgeWidth: Float(ledge.rect.width))
            }
        }
        for key in episodes.keys where !active.contains(key) {
            episodes.removeValue(forKey: key)
        }
    }

    /// Зоны, которые котёнок уже «вымел» по кромке: лежащий снег в них
    /// должен исчезнуть. Возвращает прямоугольники в CSS-координатах оверлея
    /// (minX, minY, maxX, maxY) — от startX до текущей позиции котёнка,
    /// плюс полоса толщиной шапки над кромкой. Для нескольких эпизодов — по
    /// прямоугольнику на каждый идущий котёнок.
    public func sweptRects(now: TimeInterval) -> [CGRect] {
        var out: [CGRect] = []
        for (_, ep) in episodes {
            if ep.walked { continue }
            let raw = Float((now - ep.startedAt) / walkDuration)
            let t = max(0, min(1, raw))
            let kittenX = ep.startX + (ep.endX - ep.startX - 24) * t
            // Выметаем от левого края кромки до носа котёнка (с запасом вперёд
            // на полкорпуса, чтобы снег исчезал ПЕРЕД котёнком, а не под ним).
            let clearedMaxX = kittenX + 18
            guard clearedMaxX > ep.startX else { continue }
            out.append(CGRect(x: CGFloat(ep.startX),
                              y: CGFloat(ep.y - 24),   // шапка над кромкой
                              width: CGFloat(clearedMaxX - ep.startX),
                              height: 26))
        }
        return out
    }

    public func collectSprites(now: TimeInterval, scale: Float) -> [SpriteVertex] {
        var out: [SpriteVertex] = []
        for (_, ep) in episodes {
            if ep.walked {
                // Снеговик прижат к правому краю кромки, «на краю док/окна».
                appendSnowman(atX: ep.endX * scale, y: ep.y * scale, to: &out, scale: scale)
            } else {
                let raw = Float((now - ep.startedAt) / walkDuration)
                let t = max(0, min(1, raw))
                let kittenX = (ep.startX + (ep.endX - ep.startX - 24) * t) * scale
                let ballX = kittenX + 24 * scale  // ком впереди котёнка
                let y = ep.y * scale
                appendKitten(atX: kittenX, y: y, t: t, to: &out, scale: scale)
                let ballRadius = (4 + t * 10) * scale
                out.append(SpriteVertex(position: SIMD2<Float>(ballX, y - ballRadius),
                                        color: SIMD4<Float>(0.97, 0.99, 1.0, 1.0),
                                        size: ballRadius * 2.2))
            }
        }
        return out
    }

    // MARK: - Private

    private func edgeKey(for rect: CGRect) -> String {
        // Тождество определяется шириной кромки. Перетаскивание окна меняет minX,
        // но не ширину — эпизод остаётся живым (позиция пересчитывается в update()).
        // Док и окно имеют разную ширину, так что между собой не конфликтуют.
        "w\(Int(rect.width.rounded()))_h\(Int(rect.height.rounded()))"
    }

    private func appendSnowman(atX: Float, y: Float, to out: inout [SpriteVertex], scale: Float) {
        let baseR: Float = 12 * scale
        let midR: Float = 9 * scale
        let headR: Float = 7 * scale
        let baseY = y - baseR
        let midY = baseY - baseR - midR * 0.55
        let headY = midY - midR - headR * 0.55
        out.append(SpriteVertex(position: SIMD2<Float>(atX, baseY),
                                color: SIMD4<Float>(0.97, 0.99, 1.0, 1.0),
                                size: baseR * 2.2))
        out.append(SpriteVertex(position: SIMD2<Float>(atX, midY),
                                color: SIMD4<Float>(0.98, 0.99, 1.0, 1.0),
                                size: midR * 2.2))
        out.append(SpriteVertex(position: SIMD2<Float>(atX, headY),
                                color: SIMD4<Float>(0.99, 1.0, 1.0, 1.0),
                                size: headR * 2.2))
        out.append(SpriteVertex(position: SIMD2<Float>(atX + headR * 1.5, headY),
                                color: SIMD4<Float>(1.0, 0.55, 0.15, 1.0),
                                size: headR * 0.7))
        out.append(SpriteVertex(position: SIMD2<Float>(atX - headR * 0.35, headY - headR * 0.1),
                                color: SIMD4<Float>(0.1, 0.1, 0.15, 1.0),
                                size: headR * 0.28))
        out.append(SpriteVertex(position: SIMD2<Float>(atX + headR * 0.1, headY - headR * 0.1),
                                color: SIMD4<Float>(0.1, 0.1, 0.15, 1.0),
                                size: headR * 0.28))
    }

    private func appendKitten(atX: Float, y: Float, t: Float, to out: inout [SpriteVertex], scale: Float) {
        let bodyR: Float = 5.5 * scale
        out.append(SpriteVertex(position: SIMD2<Float>(atX, y - bodyR),
                                color: SIMD4<Float>(0.98, 0.82, 0.55, 1.0),
                                size: bodyR * 2.0))
        let headX = atX + bodyR * 0.8
        let headY = y - bodyR * 1.6
        out.append(SpriteVertex(position: SIMD2<Float>(headX, headY),
                                color: SIMD4<Float>(0.98, 0.82, 0.55, 1.0),
                                size: bodyR * 1.5))
        out.append(SpriteVertex(position: SIMD2<Float>(headX - bodyR * 0.5, headY - bodyR * 0.55),
                                color: SIMD4<Float>(0.98, 0.82, 0.55, 1.0),
                                size: bodyR * 0.55))
        out.append(SpriteVertex(position: SIMD2<Float>(headX + bodyR * 0.3, headY - bodyR * 0.6),
                                color: SIMD4<Float>(0.98, 0.82, 0.55, 1.0),
                                size: bodyR * 0.55))
        let tailPhase = sin(t * 24.0) * 0.6
        out.append(SpriteVertex(position: SIMD2<Float>(atX - bodyR * 1.2, y - bodyR * 1.1 - tailPhase * bodyR),
                                color: SIMD4<Float>(0.98, 0.82, 0.55, 1.0),
                                size: bodyR * 0.5))
        out.append(SpriteVertex(position: SIMD2<Float>(headX + bodyR * 0.2, headY + bodyR * 0.05),
                                color: SIMD4<Float>(0.1, 0.1, 0.15, 1.0),
                                size: bodyR * 0.22))
        out.append(SpriteVertex(position: SIMD2<Float>(headX + bodyR * 0.55, headY + bodyR * 0.05),
                                color: SIMD4<Float>(0.1, 0.1, 0.15, 1.0),
                                size: bodyR * 0.22))
    }
}
