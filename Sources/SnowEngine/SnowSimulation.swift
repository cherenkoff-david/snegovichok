import Foundation
import Metal
import simd

/// Управляет массивами частиц и взаимодействием с границами окон на CPU-стороне.
/// Физика вынесена в compute-шейдер, но частицы и их параметры хранятся здесь.
public final class SnowSimulation {
    public private(set) var particles: [Snowflake]
    public var density: SnowDensity = .steady {
        didSet { if oldValue != density { self.needsResize = true } }
    }
    public var wind: WindModel = WindModel()
    public var gravity: Float = 60
    /// 1 — снег копится без таяния (режим «снеговик»).
    /// Ставим в true при инициализации через `mode`.
    public var accumulateOnly: Float = 0
    /// Верхняя граница, под которую не опускается снег (полоса меню-бара),
    /// в тех же координатах, что и позиции частиц.
    public var topInset: Float = 0

    private var needsResize = false
    private var lastSize: SIMD2<Float> = .zero

    /// Счётчик изменений состава частиц — растёт каждый раз, когда массив
    /// пересобирается. Рендерер по нему понимает, что надо перезалить буфер.
    public private(set) var revision: Int = 0

    public init(density: SnowDensity = .steady, mode: AccumulationMode = .snowman) {
        self.density = density
        self.accumulateOnly = (mode == .snowman) ? 1 : 0
        self.particles = SnowSimulation.makeParticles(count: density.particleBudget, in: SIMD2<Float>(1920, 1080))
    }

    public static func makeParticles(count: Int, in size: SIMD2<Float>, topInset: Float = 0) -> [Snowflake] {
        var result: [Snowflake] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(randomFlake(in: size, topInset: topInset))
        }
        return result
    }

    /// Респавн только для частиц, оказавшихся «ниже» заданного индекса — используется
    /// при смене размера экрана, чтобы не «перезатирать» уже накопленную шапку.
    public static func respawnAboveBottom(count: Int, in size: SIMD2<Float>) -> [Snowflake] {
        makeParticles(count: count, in: size)
    }

    public static func randomFlake(in size: SIMD2<Float>, respawnOnly: Bool = false) -> Snowflake {
        // Верх появления = topInset (полоса меню не в счёт), низ = размер экрана.
        randomFlake(in: size, topInset: 0, respawnOnly: respawnOnly)
    }

    public static func randomFlake(in size: SIMD2<Float>, topInset: Float, respawnOnly: Bool = false) -> Snowflake {
        let top = max(0, min(topInset, size.y))
        let minY: Float = respawnOnly ? top - size.y * 0.5 : top - size.y
        let maxY: Float = respawnOnly ? top - 1 : max(top + 1, size.y)
        let p = SIMD2<Float>(Float.random(in: 0...max(1, size.x)),
                             Float.random(in: minY...maxY))
        // Глубина/параллакс: ближние (depth→1) крупнее и быстрее, дальние мельче.
        let depth = Float.random(in: 0...1)
        // радиус и «базовая» скорость привязаны к глубине для объёма.
        let r = 1.2 + depth * 2.6 + Float.random(in: 0...0.4)
        let fall = 25 + depth * 95 + Float.random(in: 0...20)
        return Snowflake(position: p,
                         velocity: SIMD2<Float>(0, fall),
                         radius: r,
                         phase: Float.random(in: 0...(2 * .pi)),
                         depth: depth)
    }

    /// Подогнать число частиц под текущую плотность, размер экрана и разрешение.
    public func prepare(for size: SIMD2<Float>) {
        // Если размер вьюпорта заметно изменился (старт, смена экрана) — раскладываем заново.
        if size.x > 1, size.y > 1 {
            let changed = abs(size.x - lastSize.x) > 1 || abs(size.y - lastSize.y) > 1
            if changed {
                let count = particles.count
                particles = SnowSimulation.makeParticles(count: count, in: size, topInset: topInset)
            }
            lastSize = size
        }

        // Плотность масштабируем по площади в drawable-пикселях, чтобы на Retina
        // (2880x1800) снега было столько же на единицу экрана, что и на 1x-мониторе.
        let area = max(1, size.x) * max(1, size.y)
        let reference: Float = 1920 * 1080
        let scaleFactor = area / reference
        let budget = max(200, Int(Float(density.particleBudget) * scaleFactor))

        if particles.count != budget {
            if particles.count < budget {
                let extra = (particles.count..<budget).map { _ in
                    SnowSimulation.randomFlake(in: size, topInset: topInset)
                }
                particles.append(contentsOf: extra)
            } else {
                particles.removeLast(particles.count - budget)
            }
            needsResize = false
            revision &+= 1
        }
    }

    public var uniforms: SnowUniforms {
        SnowUniforms(windVector: wind.vector,
                     gravity: gravity,
                     accumulateOnly: accumulateOnly)
    }

    /// Сколько снежинок реально лежит на кромках (stuck и внутри полосы леджа).
    /// Используется, чтобы решить, есть ли на кромке полноценная «шапка» снега.
    /// Возвращает массив по леджам в тех же координатах, что и `ledges` (CSS).
    public func stuckCounts(on ledges: [CGRect], scale: Float) -> [Int] {
        SnowSimulation.countStuck(in: particles, ledges: ledges, scale: scale)
    }

    /// Подсчёт лежащих снежинок на кромках (для снимка из GPU / CPU).
    public static func countStuck(in snapshot: [Snowflake], ledges: [CGRect], scale: Float) -> [Int] {
        guard !ledges.isEmpty else { return [] }
        var counts = [Int](repeating: 0, count: ledges.count)
        // Позиции частиц — в drawable-пикселях, леджи — в CSS. Умножаем леджи
        // на scale и сверяемся с `stuck`.
        let rects = ledges.map {
            (Float($0.minX) * scale,
             Float($0.minY) * scale,
             Float($0.maxX) * scale,
             Float($0.minY + $0.height) * scale)
        }
        for p in snapshot where p.stuck > 0.5 {
            let x = p.position.x
            let y = p.position.y
            for (i, r) in rects.enumerated() {
                // Для «шапки» на кромке допускаем снежинки в окне
                // [r.top - 20px, r.top + 6px] — это и есть лежащий снег.
                if x >= r.0 && x <= r.2 && y >= r.1 - 20 && y <= r.3 + 6 {
                    counts[i] += 1
                    break
                }
            }
        }
        return counts
    }

    /// Доля ширины кромки, покрытая лежащим снегом (0…1), и число лежащих.
    /// Ширина делится на колонки ~`columnWidth` drawable-px; колонка считается
    /// покрытой, если в ней есть хоть одна лежащая снежинка. Это ключ к «котёнок
    /// бежит, только если снег лежит по ВСЕЙ ширине окна».
    public static func coverageStuck(in snapshot: [Snowflake],
                                     ledges: [CGRect],
                                     scale: Float,
                                     columnWidth: Float = 8) -> (coverage: [Float], counts: [Int]) {
        guard !ledges.isEmpty else { return ([], []) }
        let rects = ledges.map {
            (Float($0.minX) * scale,
             Float($0.minY) * scale,
             Float($0.maxX) * scale,
             Float($0.minY + $0.height) * scale)
        }
        var counts = [Int](repeating: 0, count: ledges.count)
        var covered = [Int](repeating: 0, count: ledges.count)
        // Битовая карта покрытых колонок на каждый ледж.
        var cols: [[Bool]] = ledges.map { ledge in
            let w = Float(ledge.width) * scale
            let n = max(1, Int((w / columnWidth).rounded(.up)))
            return [Bool](repeating: false, count: n)
        }
        for p in snapshot where p.stuck > 0.5 {
            let x = p.position.x
            let y = p.position.y
            for (i, r) in rects.enumerated() {
                if x >= r.0 && x <= r.2 && y >= r.1 - 20 && y <= r.3 + 6 {
                    counts[i] += 1
                    let n = cols[i].count
                    let rel = (x - r.0) / max(1, (r.2 - r.0))
                    let ci = min(n - 1, max(0, Int(rel * Float(n))))
                    if !cols[i][ci] { cols[i][ci] = true; covered[i] += 1 }
                    break
                }
            }
        }
        let coverage = (0..<ledges.count).map { i -> Float in
            let n = cols[i].count
            return n > 0 ? Float(covered[i]) / Float(n) : 0
        }
        return (coverage, counts)
    }

    /// Убрать весь снег — лопата.
    public func clear() {
        for i in particles.indices {
            particles[i].position = SIMD2<Float>(-10_000, -10_000)
        }
        revision &+= 1
    }

    /// Смести снег в радиусе под курсором (варежка).
    public func sweep(at center: SIMD2<Float>, radius: Float) {
        let r2 = radius * radius
        for i in particles.indices {
            let d = particles[i].position - center
            if dot(d, d) <= r2 {
                particles[i].position = SIMD2<Float>(
                    particles[i].position.x + d.x * 0.6,
                    particles[i].position.y + d.y * 0.6
                )
                particles[i].velocity *= 0.4
            }
        }
    }
}
