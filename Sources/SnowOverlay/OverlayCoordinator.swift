import AppKit
import MetalKit
import SnowEngine
import WindowSource
import simd

/// Прозрачное окно на весь экран: клики сквозь, поверх всех окон.
public final class OverlayWindow: NSWindow {
    public init(screen: NSScreen) {
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless],
                   backing: .buffered,
                   defer: false)
        self.setFrame(screen.frame, display: false)
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        // Снег поверх обычных окон, но НИЖЕ системных меню и выпадающих списков
        // (popUpMenu = 101, statusBar = 25). Иначе dropdown из меню-бара
        // прячется за снегом. Level 26 = над statusBar, под popUpMenu.
        self.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        self.animationBehavior = .none
        self.isMovable = false
        self.isReleasedWhenClosed = false
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Metal-view, отрисовывающий снег.
public final class SnowMetalView: MTKView, MTKViewDelegate {
    private let pipeline: SnowRenderPipeline
    private var simulation: SnowSimulation
    private var elapsedTime: Float = 0
    /// Время предыдущего кадра (CACurrentMediaTime) — для реального deltaTime.
    private var lastFrameAt: TimeInterval = 0
    private var startTime: TimeInterval = CACurrentMediaTime()
    private let spriteRenderer: SpriteRenderer?
    private let snowman = SnowmanAnimation()
    public var snowmanMode: Bool = true {
        didSet { snowman.enabled = snowmanMode; if !snowmanMode { snowman.reset() } }
    }

    public var acceptsCatch: Bool = false
    /// Порыв ветра от перетаскивания окна (drawable px). Затухает сам.
    public struct Gust {
        public var origin: SIMD2<Float>
        public var direction: SIMD2<Float>
        public var strength: Float
        public var radius: Float
    }
    /// Новый порыв, установленный из setLedges; в draw() переносится в активный
    /// gust с временем жизни.
    public var pendingGust: Gust?
    private var activeGust: Gust?
    private var gustSetAt: TimeInterval = 0
    /// Глушит обновление симуляции. Пауза ставит false: кадр не продвигает
    /// частицы, снег замирает на месте (а не просто прячется окно).
    public var renderingEnabled: Bool = true
    /// Прямоугольники окон (в CG top-left координатах окна-оверлея):
    /// верхняя кромка — сугроб, тело окна — сплошная преграда.
    public var ledges: [CGRect] = [] {
        didSet {
            guard ledges != oldValue else { return }
            hasLedgesChanged = true
            hasBodiesChanged = true
        }
    }
    /// Полные прямоугольники окон (тело). Снег внутри них не рисуется —
    /// иначе снег, сброшенный с закрывшегося окна, падает сквозь окно ниже.
    public var windowBodies: [CGRect] = [] {
        didSet {
            guard windowBodies != oldValue else { return }
            hasBodiesChanged = true
        }
    }
    /// Номер буфера в общем pipeline (по одному на экран).
    public let slot: Int
    private var lastMouse: CGPoint?

    public init(screen: NSScreen, pipeline: SnowRenderPipeline, simulation: SnowSimulation, spriteRenderer: SpriteRenderer? = nil, slot: Int = 0) {
        self.pipeline = pipeline
        self.simulation = simulation
        self.spriteRenderer = spriteRenderer
        self.slot = slot
        super.init(frame: screen.frame, device: pipeline.device)
        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        self.isPaused = false
        self.enableSetNeedsDisplay = false
        // 120 кадров в секунду для более плавного снега (физика в шейдере
        // использует deltaTime, поэтому скорость снега в реальном времени
        // не меняется — меняется лишь плавность). Если дисплей 60 Гц или
        // приложение не успевает — MTKView сам опустится до достижимой частоты.
        self.preferredFramesPerSecond = 120
        self.framebufferOnly = false
        self.autoResizeDrawable = true
        self.layer?.isOpaque = false
        self.delegate = self
    }

    required init(coder: NSCoder) { fatalError() }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsUpload = true
    }

    private var needsUpload = true
    private var uploadedCount = 0
    private var uploadedRevision = -1
    private var hasLedgesChanged = false
    private var hasBodiesChanged = false

    public func draw(in view: MTKView) {
        guard let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable else { return }
        let scale = Float(window?.backingScaleFactor ?? 2)
        let size = SIMD2<Float>(Float(drawableSize.width), Float(drawableSize.height))

        // Пауза: кадр не продвигает частицы. Презентуем прозрачный кадр, чтобы
        // MTKView не «залипал», но время и позиции не меняются.
        if !renderingEnabled {
            pipeline.presentClear(in: descriptor, drawable: drawable)
            motionProbeTick(size: size)
            return
        }

        // Время шага — РЕАЛЬНОЕ (от предыдущего кадра), а не «предполагаемое»
        // 1/fps. Так физика корректна на любом дисплее (60, 120 Гц) и не
        // «переускоряется», если MTKView вызывает draw чаще, чем презентует.
        let nowFrame = CACurrentMediaTime()
        let realDt: Float
        if lastFrameAt > 0 {
            realDt = Float(nowFrame - lastFrameAt)
        } else {
            realDt = 1.0 / Float(max(1, preferredFramesPerSecond))
        }
        lastFrameAt = nowFrame
        // Защита от больших скачков (сон, перетаскивание окна): не даём снегу
        // телепортироваться за один кадр.
        let dt = min(max(realDt, 1.0 / 240.0), 1.0 / 20.0)
        elapsedTime += dt

        // Полоса меню-бара: снег туда не сыплется ни на старте (seed), ни при респавне.
        let menuInset: Float = {
            guard let screen = window?.screen ?? NSScreen.screens.first else { return 0 }
            let menuGap = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
            return Float(menuGap) * scale
        }()
        if abs(menuInset - simulation.topInset) > 0.5 {
            simulation.topInset = menuInset
            needsUpload = true
        }

        simulation.prepare(for: size)

        // Частицы загружаем на GPU только при первом кадре / смене количества / размера
        // / движение окон: при новом наборе леджей частицы в буфере — это снег CPU,
        // а он не знает о перемещениях окон и перезапишет актуальную GPU-симуляцию.
        if needsUpload || uploadedCount != simulation.particles.count || uploadedRevision != simulation.revision {
            pipeline.upload(particles: simulation.particles, ledges: ledges, bodies: windowBodies, scale: scale, slot: slot)
            uploadedCount = simulation.particles.count
            uploadedRevision = simulation.revision
            needsUpload = false
            hasLedgesChanged = false
            hasBodiesChanged = false
        } else if hasLedgesChanged || hasBodiesChanged {
            // Обновили только леджи/тела окон, без перетирания частиц: их
            // положение на GPU живое и должно сохраняться между кадрами.
            if hasLedgesChanged {
                pipeline.uploadLedges(ledges: ledges, scale: scale, slot: slot)
                hasLedgesChanged = false
            }
            if hasBodiesChanged {
                pipeline.uploadBodies(bodies: windowBodies, scale: scale, slot: slot)
                hasBodiesChanged = false
            }
        }

        var uniforms = simulation.uniforms
        uniforms.viewportSize = size
        uniforms.topInset = menuInset
        uniforms.gravity = simulation.gravity
        uniforms.deltaTime = dt
        uniforms.time = elapsedTime

        // Порыв ветра: переносим новый порыв в активный и затухаем за ~0.55 с.
        // Пока перетаскивание идёт, pendingGust обновляется каждый тик — порыв
        // «держится»; после отпускания затухает плавно.
        if let pg = pendingGust {
            activeGust = pg
            gustSetAt = nowFrame
            pendingGust = nil
            if ProcessInfo.processInfo.environment["SNEG_DEBUG"] != nil {
                NSLog("gust: origin=(%.0f,%.0f) dir=(%.2f,%.2f) strength=%.0f r=%.0f",
                      pg.origin.x, pg.origin.y, pg.direction.x, pg.direction.y, pg.strength, pg.radius)
            }
        }
        if let g = activeGust {
            let ageF = Float(nowFrame - gustSetAt)
            let life: Float = 0.55
            if ageF >= life {
                activeGust = nil
            } else {
                let fadeG = 1.0 - ageF / life
                uniforms.gustOriginDir = SIMD4<Float>(g.origin.x, g.origin.y,
                                                       g.direction.x, g.direction.y)
                uniforms.gustStrengthRadius = SIMD4<Float>(g.strength * fadeG, g.radius, 0, 0)
            }
        }

        // Спрайты котёнка/снеговика готовим ДО рендера и рисуем в ТОМ ЖЕ проходе,
        // что и снег. Раньше спрайты шли отдельным render-pass с повторным
        // present и затирали уже нарисованный снег — снег «пропадал» на время
        // анимации котёнка (ровно симптом «снег исчезает и появляется анимация»).
        var stagedSprites: [SpriteVertex] = []
        if spriteRenderer != nil {
            snowman.enabled = snowmanMode
        }
        if snowmanMode, spriteRenderer != nil {
            let now = CACurrentMediaTime()
            let states = ledgeStates(size: size)
            snowman.update(ledges: states, now: now)
            stagedSprites = snowman.collectSprites(now: now, scale: scaleMult)
            // Котёнок выметает снег по пути: передаём в шейдер зоны, где
            // лежащий снег должен исчезнуть (CSS → drawable ×scale).
            let swept = snowman.sweptRects(now: now)
            var rects: [SIMD4<Float>] = []
            for r in swept {
                let mx = Float(r.minX) * scale
                let my = Float(r.minY) * scale
                let Mx = Float(r.maxX) * scale
                let My = Float(r.maxY) * scale
                rects.append(SIMD4<Float>(mx, my, Mx, My))
            }
            uniforms.sweepMeta = SIMD4<Float>(Float(min(rects.count, 4)), 0, 0, 0)
            for i in 0..<min(rects.count, 4) {
                switch i {
                case 0: uniforms.sweepRects.0 = rects[i]
                case 1: uniforms.sweepRects.1 = rects[i]
                case 2: uniforms.sweepRects.2 = rects[i]
                default: uniforms.sweepRects.3 = rects[i]
                }
            }
            if ProcessInfo.processInfo.environment["SNEG_DEBUG"] != nil, !states.isEmpty {
                NSLog("snowman: ledges=%d %@ sprites=%d swept=%d", states.count, snowman.debugInfo, stagedSprites.count, rects.count)
            }
        }

        var spritePipeline: MTLRenderPipelineState?
        var spriteBuffer: MTLBuffer?
        var spriteCount = 0
        var spriteUniforms: SpriteUniforms?
        if let spriteRenderer, !stagedSprites.isEmpty,
           let staged = spriteRenderer.stage(stagedSprites, slot: slot) {
            spritePipeline = staged.0
            spriteBuffer = staged.1
            spriteCount = staged.2
            spriteUniforms = SpriteUniforms(viewportSize: size)
        }

        pipeline.render(in: descriptor,
                        drawable: drawable,
                        uniforms: uniforms,
                        particleCount: simulation.particles.count,
                        slot: slot,
                        spriteCount: spriteCount,
                        spriteUniforms: spriteUniforms,
                        spritePipeline: spritePipeline,
                        spriteBuffer: spriteBuffer)

        motionProbeTick(size: size)
    }

    // Численная проверка движения снега: раз в секунду снимаем позиции частиц
    // с GPU и считаем среднее смещение / долю сдвинувшихся. Независимо от скриншотов.
    private var probeLast: [SIMD2<Float>] = []
    private var probeAt: TimeInterval = 0
    private var probeFrames = 0
    private func motionProbeTick(size: SIMD2<Float>) {
        guard ProcessInfo.processInfo.environment["SNEG_DEBUG"] != nil else { return }
        probeFrames += 1
        let now = CACurrentMediaTime()
        guard now - probeAt > 1.0 else { return }
        let dt = now - probeAt
        let fps = Double(probeFrames) / max(0.001, dt)
        probeFrames = 0
        probeAt = now
        let n = simulation.particles.count
        guard let rd = pipeline.readbackParticles(slot: slot, count: n), !rd.isEmpty else {
            NSLog("probe: readback nil n=%d fps=%.1f", n, fps)
            return
        }
        let cur = rd.map { $0.position }
        let melting = rd.reduce(0) { $0 + ($1.fade < 1.0 ? 1 : 0) }
        if probeLast.count == cur.count {
            var moved = 0
            var sumDx: Float = 0
            var sumDy: Float = 0
            for i in 0..<cur.count {
                let d = cur[i] - probeLast[i]
                if abs(d.x) + abs(d.y) > 0.5 { moved += 1 }
                sumDx += abs(d.x); sumDy += abs(d.y)
            }
            let frac = Double(moved) / Double(cur.count) * 100
            NSLog("probe: n=%d fps=%.1f moved=%.1f%% meandx=%.2f meandy=%.2f melting=%d gust=%.0f",
                  cur.count, fps, frac,
                  sumDx / Float(cur.count), sumDy / Float(cur.count),
                  melting, activeGust?.strength ?? 0)
        } else {
            NSLog("probe: n=%d fps=%.1f melting=%d (first sample)", cur.count, fps, melting)
        }
        probeLast = cur
    }

    private var scaleMult: Float {
        Float(window?.backingScaleFactor ?? 2)
    }

    /// Проверка «есть ли снег на кромке» через readback с GPU. Мы периодически
    /// снимаем снимок частиц (CPU-копию состояния sim), и считаем из него число
    /// `stuck`-снежинок в полосе кромки.
    private var lastReadbackParticles: [Snowflake] = []
    private var lastReadbackAt: TimeInterval = 0
    private func snowOnLedges(ledges: [CGRect], scale: Float) -> (coverage: [Float], counts: [Int]) {
        let now = CACurrentMediaTime()
        if now - lastReadbackAt > 0.5, let rb = pipeline.readbackParticles(slot: slot,
                                                                          count: simulation.particles.count) {
            lastReadbackParticles = rb
            lastReadbackAt = now
        }
        return SnowSimulation.coverageStuck(in: lastReadbackParticles, ledges: ledges, scale: scale)
    }

    /// Для каждого леджа считаем, сколько на нём снега и какую долю ширины он
    /// покрывает. Котёнок выбегает только при полном покрытии ширины.
    private func ledgeStates(size: SIMD2<Float>) -> [SnowmanAnimation.LedgeState] {
        let scale = scaleMult
        let measured = snowOnLedges(ledges: ledges, scale: scale)

        var out: [SnowmanAnimation.LedgeState] = []
        for (idx, rect) in ledges.enumerated() {
            guard rect.width >= 80 else { continue }
            let count = idx < measured.counts.count ? measured.counts[idx] : 0
            let cov = idx < measured.coverage.count ? measured.coverage[idx] : 0
            if ProcessInfo.processInfo.environment["SNEG_DEBUG_COUNTS"] != nil {
                NSLog("ledges: idx=%d w=%.0f stuck=%d coverage=%.2f", idx, rect.width, count, cov)
            }
            out.append(SnowmanAnimation.LedgeState(rect: rect, flakeCount: count, coverage: cov))
        }
        return out
    }

    // Варежка: сметаем снег под курсором.
    public override func mouseMoved(with event: NSEvent) {
        guard acceptsCatch else { return }
        let point = convert(event.locationInWindow, from: nil)
        lastMouse = point
        let scale = Float(window?.backingScaleFactor ?? 2)
        let center = SIMD2<Float>(Float(point.x) * scale, Float(bounds.height - point.y) * scale)
        simulation.sweep(at: center, radius: 70 * scale)
    }

    public override func mouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Управляет окнами-оверлеями на всех подключённых экранах.
public final class OverlayCoordinator {
    public let simulation: SnowSimulation
    private var windows: [OverlayWindow] = []
    private var views: [SnowMetalView] = []
    private var simulations: [SnowSimulation] = []
    private let pipeline: SnowRenderPipeline
    private let spriteRenderer: SpriteRenderer?
    private var density: SnowDensity = .steady
    private var wind: WindModel = WindModel()

    public enum PointerMode {
        /// Клики проходят сквозь снег.
        case passthrough
        /// Варежка: оверлей ловит мышь и сметает снег.
        case `catch`
    }

    public var isSnowing: Bool = true {
        didSet { applyVisibility() }
    }

    private var fullscreenSuppressed = false
    private var pointerMode: PointerMode = .passthrough

    public init?(simulation: SnowSimulation = SnowSimulation()) {
        self.simulation = simulation
        self.density = simulation.density
        self.wind = simulation.wind
        guard let device = MTLCreateSystemDefaultDevice(),
              let pipeline = try? SnowRenderPipeline(device: device) else {
            return nil
        }
        self.pipeline = pipeline
        self.spriteRenderer = try? SpriteRenderer(device: device, commandQueue: pipeline.commandQueue, slotCount: pipeline.slotCount)
        build(for: NSScreen.screens)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    private func makeSimulation() -> SnowSimulation {
        let sim = SnowSimulation(density: density)
        sim.wind = wind
        return sim
    }

    private func build(for screens: [NSScreen]) {
        teardown(closeWindows: true)
        let sims = screens.map { _ in makeSimulation() }
        simulations = sims
        for (index, screen) in screens.enumerated() {
            let window = OverlayWindow(screen: screen)
            let view = SnowMetalView(screen: screen,
                                     pipeline: pipeline,
                                     simulation: sims[index],
                                     spriteRenderer: spriteRenderer,
                                     slot: index % max(1, pipeline.slotCount))
            view.frame = CGRect(origin: .zero, size: screen.frame.size)
            window.contentView = view
            window.orderFrontRegardless()
            windows.append(window)
            views.append(view)
        }
    }

    private func teardown(closeWindows: Bool) {
        views.forEach { $0.isPaused = true }
        views.removeAll()
        simulations.removeAll()
        if closeWindows {
            windows.forEach { $0.orderOut(nil) }
        }
        windows.removeAll()
    }

    @objc private func screensChanged() {
        build(for: NSScreen.screens)
        applyVisibility()
    }

    private func applyVisibility() {
        let active = isSnowing && !fullscreenSuppressed
        for view in views { view.renderingEnabled = active }
        for window in windows {
            if active {
                window.orderFrontRegardless()
            } else {
                window.orderOut(nil)
            }
        }
    }

    /// Режим накопления: «снеговик» (не тает) или «талый».
    public func setAccumulationMode(_ mode: AccumulationMode) {
        let flag: Float = (mode == .snowman) ? 1 : 0
        simulation.accumulateOnly = flag
        simulations.forEach { $0.accumulateOnly = flag }
        let snowmanOn = (mode == .snowman)
        for view in views { view.snowmanMode = snowmanOn }
    }

    public func setDensity(_ density: SnowDensity) {
        self.density = density
        simulation.density = density
        simulations.forEach { $0.density = density }
    }

    public func setWind(_ wind: WindModel) {
        self.wind = wind
        simulation.wind = wind
        simulations.forEach { $0.wind = wind }
    }

    public func setPointerMode(_ mode: PointerMode) {
        pointerMode = mode
        let catches = mode == .catch
        for window in windows {
            window.ignoresMouseEvents = !catches
            if catches { window.makeKeyAndOrderFront(nil) }
        }
        for view in views {
            view.acceptsCatch = catches
        }
    }

    public func setLedges(_ rects: [CGRect], activeBodies: [CGRect] = [], gust: WindowSourceClient.GustDrag? = nil) {
        // CGWindowList отдаёт глобальные координаты: origin — левый верхний угол
        // ГЛАВНОГО экрана (primary), Y растёт вниз. Шейдер работает в top-left
        // координатах своего оверлея, поэтому:
        //   1) поднимаем глобальный CG-Y к primary;
        //   2) переводим в локальный Y окна-оверлея (top-left);
        //   3) не переворачиваем по Y — шейдер тоже top-left.
        // Раньше для каждого экрана был свой `primaryFrame.maxY` — на многоэкранных
        // setup это давало сдвиг леджей на высоту другого монитора. Теперь
        // primaryMaxY один для всех экранов.
        let primaryMaxY = primaryScreenMaxY()
        for (view, window) in zip(views, windows) {
            let windowFrame = window.frame
            // Глобальный CG-Y окна-оверлея: top вниз от верхнего края главного экрана.
            // Окно-оверлей выравнивается по CSS-пикселям — округляем, чтобы не копить
            // дробные сдвиги между циклом CGWindowList и кадром.
            let overlayTopDownY = (primaryMaxY - windowFrame.maxY).rounded()
            let overlayMinX = windowFrame.minX.rounded()
            let cgWindowFrame = CGRect(x: overlayMinX,
                                       y: overlayTopDownY,
                                       width: windowFrame.width,
                                       height: windowFrame.height)
            var local: [CGRect] = []
            local.reserveCapacity(rects.count)
            for rect in rects {
                // ВАЖНО: для снега нам нужна ТОЛЬКО кромка (верх окна), а не
                // всё окно. Если оставить окно целиком, шейдер считает любую
                // снежинку внутри «погребённой» и «морозит» снег внутри окна —
                // отсюда «снег не идёт после движения окна» и котёнок в середине окна.
                // 1 CSS px = 2 drawable px (Retina) — в шейдере проверка
                // `abs(f.position.y - r.minY) < 2.0` удержит лежащих.
                let topBand = CGRect(x: rect.minX, y: rect.minY,
                                     width: rect.width, height: 2)
                let intersection = topBand.intersection(cgWindowFrame)
                if intersection.isNull || intersection.width < 40 { continue }
                local.append(CGRect(x: intersection.minX - cgWindowFrame.minX,
                                    y: intersection.minY - cgWindowFrame.minY,
                                    width: intersection.width,
                                    height: 2))
            }

            // Телом-преградой считаем ТОЛЬКО активное (переднее) окно: в нём
            // снег прячется, чтобы не загораживать содержимое. Над неактивными
            // (фоновыми) окнами снегу, сносимому ветром, летать можно.
            var bodiesLocal: [CGRect] = []
            bodiesLocal.reserveCapacity(activeBodies.count)
            for rect in activeBodies {
                guard rect.height > 4 else { continue }
                let body = rect.intersection(cgWindowFrame)
                if body.isNull || body.width < 40 || body.height < 4 { continue }
                bodiesLocal.append(CGRect(x: body.minX - cgWindowFrame.minX,
                                          y: body.minY - cgWindowFrame.minY,
                                          width: body.width,
                                          height: body.height))
            }
            view.ledges = local
            view.windowBodies = bodiesLocal
            // Порыв: глобальные CG-координаты → локальные drawable-пиксели
            // окна-оверлея этой вьюхи.
            if let g = gust {
                let scale = Float(window.backingScaleFactor)
                let originX = (Float(g.originX) - Float(cgWindowFrame.minX)) * scale
                let originY = (Float(g.originY) - Float(cgWindowFrame.minY)) * scale
                view.pendingGust = SnowMetalView.Gust(
                    origin: SIMD2<Float>(originX, originY),
                    direction: SIMD2<Float>(Float(g.dirX), Float(g.dirY)),
                    strength: Float(g.strength) * scale,
                    radius: 320 * scale)
            } else {
                view.pendingGust = nil
            }
        }
    }

    /// Верхняя граница главного экрана в NSScreen-координатах. Именно от неё
    /// CGWindowList считает Y сверху-вниз, поэтому переводим для каждого окна
    /// через один и тот же origin. В многоэкранных setup `NSScreen.screens.first`
    /// — это main screen (с меню-баром), его maxY и есть база CG.
    private func primaryScreenMaxY() -> CGFloat {
        if let main = NSScreen.main { return main.frame.maxY }
        return NSScreen.screens.first?.frame.maxY ?? 0
    }

    /// Полноэкранное видео/игра — временно останавливаем снег, не меняя пользовательскую паузу.
    public func setFullscreenSuppressed(_ suppressed: Bool) {
        fullscreenSuppressed = suppressed
        applyVisibility()
    }

    public func clearAll() {
        simulation.clear()
        simulations.forEach { $0.clear() }
    }
}
