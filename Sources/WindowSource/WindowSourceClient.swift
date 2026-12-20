import AppKit
import ApplicationServices
import CoreGraphics

/// Читает границы окон. Содержимое окон НЕ читается — только прямоугольники.
///
/// Основной путь — CGWindowListCopyWindowInfo: работает без разрешения на запись экрана
/// и даёт координаты окон в глобальных координатах экрана (Y сверху вниз).
/// ScreenCaptureKit используется только как дополнительный триггер запроса доступа.
public final class WindowSourceClient {
    public var onWindows: (([CGRect], [CGRect], GustDrag?) -> Void)?

    /// Порыв ветра от перетаскивания окна. Координаты — глобальные CG (top-left,
    /// Y вниз), направление — вектор, сила — px/с.
    public struct GustDrag {
        public var originX: CGFloat
        public var originY: CGFloat
        public var dirX: CGFloat
        public var dirY: CGFloat
        public var strength: CGFloat
    }

    private var lastActiveRect: CGRect?
    private var lastActiveAt: TimeInterval = 0
    /// Прямоугольники окон на прошлом обновлении (по индексу) — для детекта перетаскивания.
    private var lastRects: [Int: CGRect] = [:]

    private var timer: Timer?
    private var isRunning = false
    private var lastSignature: Int = 0

    public init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = 0.2
        refresh()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
    }

    /// Запросить доступ к записи экрана (для будущих фич, например живых обоев).
    public func requestPermission() {
        ScreenCaptureAccess.request()
    }

    private func refresh() {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return
        }

        var rects: [CGRect] = []
        rects.reserveCapacity(infoList.count)
        // Тело САМОГО ПЕРЕДНЕГО (активного) окна. CGWindowList отдаёт окна
        // от фронта к тылу, поэтому первое подходящее layer-0 окно — активное.
        // Снег прячем только в нём: над неактивными окнами снегу летать можно.
        var activeBody: CGRect? = nil

        // Dock и верхняя панель меню не нужны как «снежные кромки»: они забирают
        // край экрана целиком и превращают его в один гигантский сугроб.
        // Реальную док-панель вычисляем по visibleFrame ниже.
        let dockPID = dockOwnerPID()

        // Окна, которые сейчас перетаскивает или меняет размер пользователь:
        // берём их даже если CGWindowList временно не отдаёт нормальный bounds.
        let windowServerPID = windowServerProcessID()

        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t {
                if pid == getpid() || pid == dockPID { continue }
                // Окна Window Server (системные оверлеи, drag-изображение)
                // — исключаем, чтобы не получать giant rect на весь экран.
                if pid == windowServerPID { continue }
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  var rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            guard rect.width >= 120, rect.height >= 60 else { continue }
            // CGWindowList в момент перетаскивания/ресайза отдаёт «живой» размер без
            // учёта сброса содержимого окна; округляем до целых CSS-пикселей,
            // чтобы не накапливать дробные сдвиги после каждого движения.
            rect = CGRect(x: rect.minX.rounded(),
                          y: rect.minY.rounded(),
                          width: rect.width.rounded(),
                          height: rect.height.rounded())
            if activeBody == nil { activeBody = rect }
            rects.append(rect)
        }

        appendDockLedge(to: &rects, windowRects: rects)

        // Дешёвая сигнатура, чтобы не дёргать рендер без изменений.
        var hash = Hasher()
        for r in rects {
            hash.combine(Int(r.minX)); hash.combine(Int(r.minY))
            hash.combine(Int(r.width)); hash.combine(Int(r.height))
        }
        // Активное окно тоже в сигнатуру: при смене фокуса (тот же набор окон)
        // фронтальное окно меняется — сигнатура должна обновиться.
        if let a = activeBody {
            hash.combine(7); hash.combine(Int(a.minX)); hash.combine(Int(a.minY))
            hash.combine(Int(a.width)); hash.combine(Int(a.height))
        }
        let signature = hash.finalize()

        // Обнаружение перетаскивания ЛЮБОГО окна → порыв ветра.
        // Сравниваем прямоугольники окон с прошлым обновлением; берём окно,
        // сдвинувшееся сильнее всех. Так перетаскивание любого окна (не только
        // переднего) поднимает снег вокруг него.
        var gust: GustDrag? = nil
        let now = CACurrentMediaTime()
        let dt = max(0.05, now - lastActiveAt)
        var bestMove: CGFloat = 0
        var bestDx: CGFloat = 0
        var bestDy: CGFloat = 0
        var bestRect: CGRect? = nil
        // Робастное сопоставление: для каждого текущего окна ищем ближайшее
        // предыдущее по центру (индексы могут смещаться при закрытии/открытии
        // окон). Берём окно, которое сместилось сильнее всех.
        let prevRects = Array(lastRects.values)
        for r in rects where r.height > 4 {
            var nearest: CGRect? = nil
            var nearestDist = CGFloat.greatestFiniteMagnitude
            for prev in prevRects {
                // То же окно = практически тот же размер (окно не ресайзят,
                // а двигают). Это отсекает ложные пары с доком/другими окнами.
                guard abs(r.width - prev.width) < 24, abs(r.height - prev.height) < 24 else { continue }
                let d = hypot(r.midX - prev.midX, r.midY - prev.midY)
                if d < nearestDist { nearestDist = d; nearest = prev }
            }
            guard let prev = nearest else { continue }
            let dx = r.midX - prev.midX
            let dy = r.midY - prev.midY
            let move = hypot(dx, dy)
            if move > bestMove {
                bestMove = move; bestDx = dx; bestDy = dy; bestRect = r
            }
        }
        // Скорость сдвига (CSS px/с). Порог отсекает мелкие дрожания.
        let moveSpeed = bestMove / CGFloat(dt)
        if bestMove > 4, moveSpeed > 25, let br = bestRect {
            let len = max(0.001, hypot(bestDx, bestDy))
            let strength = min(2800, 700 + moveSpeed * 1.2)
            gust = GustDrag(originX: br.midX, originY: br.midY,
                            dirX: bestDx / len, dirY: bestDy / len,
                            strength: strength)
        }
        // Сохраняем текущие прямоугольники для следующего сравнения.
        var newLast: [Int: CGRect] = [:]
        for (i, r) in rects.enumerated() { newLast[i] = r }
        lastRects = newLast
        lastActiveAt = now
        lastActiveRect = activeBody

        let bodies: [CGRect] = activeBody.map { [$0] } ?? []
        // При порыве доставляем событие даже если геометрия по сигнатуре та же
        // (идёт перетаскивание — снег должен реагировать непрерывно).
        if gust == nil {
            guard signature != lastSignature else { return }
        }
        lastSignature = signature

        DispatchQueue.main.async { [weak self] in
            self?.onWindows?(rects, bodies, gust)
        }
    }
}

extension WindowSourceClient {
    /// PID процесса Dock — чтобы не считать его полноэкранное окно обычным.
    fileprivate func dockOwnerPID() -> pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? -1
    }

    /// PID WindowServer: NSRunningApplication его не возвращает (системный процесс
    /// без бандла), поэтому ищем по имени исполняемого файла в списке процессов.
    fileprivate func windowServerProcessID() -> pid_t {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-A", "-o", "pid=,comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        do { try task.run() } catch { return -1 }
        task.waitUntilExit()
        guard let data = try? pipe.fileHandleForReading.readDataToEndOfFile(),
              let output = String(data: data, encoding: .utf8) else { return -1 }
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, parts[1].hasSuffix("WindowServer") else { continue }
            return pid_t(Int(parts[0]) ?? -1)
        }
        return -1
    }

    /// Верхняя кромка док-панели. Dock не отдаёт свою панель отдельным слоем-окном,
    /// зато NSScreen.visibleFrame уменьшен ровно на высоту дока.
    ///
    /// Ширина панели Dock меньше ширины экрана. Ширину оцениваем по числу иконок
    /// из com.apple.dock.plist и tilesize, чтобы снег ложился только на панель,
    /// а не на всю нижнюю полосу экрана. Иначе — на всю ширину.
    fileprivate func appendDockLedge(to rects: inout [CGRect], windowRects: [CGRect]) {
        // CG считает Y от верхнего края ГЛАВНОГО экрана (с меню-баром).
        let primary = NSScreen.main ?? NSScreen.screens.first
        for screen in NSScreen.screens {
            let frame = screen.frame
            let visible = screen.visibleFrame
            let bottomGap = visible.minY - frame.minY
            guard bottomGap >= 20 else { continue }

            // Ширина док-панели: динамически через Accessibility (обновляется сразу
            // после добавления/удаления иконок), фолбэк — оценка по plist.
            // persistent-apps в plist НЕ обновляются мгновенно при добавлении через
            // «Keep in Dock», а открытые (не закреплённые) приложения появляются в
            // доке сразу. Поэтому количество иконок = persistent-apps +
            // persistent-others + число НЕ закреплённых running regular-приложений.
            var panelWidth = frame.width
            var panelCenterX = frame.midX
            if let rect = dockPanelRect(in: screen) {
                // AX отдаёт глобальные CG-координаты (Y вниз от primary).
                panelWidth = rect.width
                panelCenterX = rect.midX
            }
            // CG-координаты: Y вниз от верхнего края ГЛАВНОГО экрана.
            // NSScreen.main — именно экран с меню-баром, от него считает CG.
            let primaryMaxY = primary?.frame.maxY ?? frame.maxY
            let dockTopCG = primaryMaxY - visible.minY
            // Высота 2 CSS px — тот же band-формат, что OverlayCoordinator ставит для окон.
            let panelMinX = panelCenterX - panelWidth / 2
            let panelMaxX = panelCenterX + panelWidth / 2

            // Окно, которое вертикально накрывает верхнюю кромку дока
            // (его низ опускается до dockTopCG), «закрывает» док на своём
            // X-диапазоне: снег туда не должен падать. Вычитаем такие
            // интервалы из полосы дока и оставляем только открытые участки.
            var coveredIntervals: [(CGFloat, CGFloat)] = []
            for w in windowRects {
                // Окно накрывает кромку дока, если проходит сквозь dockTopCG:
                // верх окна выше кромки, а низ — на кромке или ниже.
                guard w.minY < dockTopCG, w.maxY >= dockTopCG else { continue }
                let lo = max(panelMinX, w.minX)
                let hi = min(panelMaxX, w.maxX)
                if hi > lo { coveredIntervals.append((lo, hi)) }
            }
            coveredIntervals.sort { $0.0 < $1.0 }

            // Проходим по полосе дока слева направо, вырезая закрытые участки.
            var openSegments: [(CGFloat, CGFloat)] = []
            var cursor = panelMinX
            for (lo, hi) in coveredIntervals {
                if lo > cursor {
                    openSegments.append((cursor, min(lo, panelMaxX)))
                }
                cursor = max(cursor, hi)
                if cursor >= panelMaxX { break }
            }
            if cursor < panelMaxX {
                openSegments.append((cursor, panelMaxX))
            }

            if openSegments.isEmpty, ProcessInfo.processInfo.environment["SNEG_DEBUG_DOCK"] != nil {
                NSLog("dock: panel=[%.0f..%.0f] top=%.0f covered=%d FULLY OCCLUDED (no snow)",
                      panelMinX, panelMaxX, dockTopCG, coveredIntervals.count)
            }
            for (lo, hi) in openSegments {
                let w = hi - lo
                guard w >= 40 else { continue }
                let cgRect = CGRect(x: lo, y: dockTopCG, width: w, height: 2)
                if ProcessInfo.processInfo.environment["SNEG_DEBUG_DOCK"] != nil {
                    NSLog("dock: panel=[%.0f..%.0f] top=%.0f covered=%d openSeg=[%.0f..%.0f]",
                          panelMinX, panelMaxX, dockTopCG, coveredIntervals.count, lo, hi)
                }
                rects.append(cgRect)
            }
        }
    }

    /// Ширина панели Dock через Accessibility API — это единственный динамический
    /// источник: обновляется сразу после добавления/удаления приложений,
    /// изменения размера иконок и т.п. Возвращает CSS-координаты панели.
    fileprivate func dockPanelRectViaAccessibility(in screen: NSScreen) -> CGRect? {
        let pid = dockOwnerPID()
        guard pid > 0 else { return nil }
        // Без разрешения на Универсальный доступ AX отвечает -25211 (apiDisabled).
        // Не печатаем ошибку, просто уходим в фолбэк на plist.
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }

        // Окно Dock лежит среди детей приложения; сама панель — его ребёнок-«list».
        for appChild in children {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(appChild, kAXRoleAttribute as CFString, &roleRef)
            let role = (roleRef as? String) ?? ""

            var subRef: CFTypeRef?
            let subs: [AXUIElement]
            if role == (kAXWindowRole as String) || role == (kAXSheetRole as String) ||
               role == "AXList" || role == "AXGroup" {
                if AXUIElementCopyAttributeValue(appChild, kAXChildrenAttribute as CFString, &subRef) == .success,
                   let sub = subRef as? [AXUIElement], !sub.isEmpty {
                    subs = sub
                } else { subs = [appChild] }
            } else { subs = [appChild] }

            for list in subs {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(list, kAXPositionAttribute as CFString, &posRef) == .success,
                      AXUIElementCopyAttributeValue(list, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let pos = posRef, let size = sizeRef else { continue }
                var origin = CGPoint.zero
                var extent = CGSize.zero
                AXValueGetValue(pos as! AXValue, .cgPoint, &origin)
                AXValueGetValue(size as! AXValue, .cgSize, &extent)
                // Отбрасываем полноэкранные/пустые узлы — берём именно панель.
                guard extent.width > 40, extent.height >= 20,
                      extent.height < 200, extent.width < screen.frame.width * 0.95 else { continue }
                // AXPosition отчитывается в screen-координатах (top-left, глобально).
                return CGRect(x: origin.x, y: origin.y, width: extent.width, height: extent.height)
            }
        }
        return nil
    }

    /// Ширина видимой панели Dock в CSS-пикселях.
    /// Основной путь — Accessibility API (динамически отражает число иконок).
    /// Фолбэк — persistent-apps / persistent-others из com.apple.dock.plist.
    fileprivate func dockPanelRect(in screen: NSScreen) -> CGRect? {
        // AX даёт точный rect, но он может быть чуть шире/уже панели из-за
        // padding. Ужимаем на 4 px по краям, чтобы снег не лежал на прозрачной
        // границе (визуально «висит в воздухе»).
        if let ax = dockPanelRectViaAccessibility(in: screen) {
            return ax.insetBy(dx: 4, dy: 0)
        }
        let defaults = UserDefaults(suiteName: "com.apple.dock")
        let persistent = defaults?.array(forKey: "persistent-apps") as? [[String: Any]] ?? []
        let persistentOthers = defaults?.array(forKey: "persistent-others") as? [[String: Any]] ?? []
        let tilesize = (defaults?.object(forKey: "tilesize") as? CGFloat) ?? 64
        // persistent-apps бывают не сразу актуальны; считаем иконки как:
        //  • persistent-apps (закреплённые),
        //  • persistent-others (папки/URL/Trash),
        //  • число НЕ закреплённых открытых приложений с activationPolicy .regular.
        let pinnedBundleIDs: Set<String> = Set(persistent.compactMap { entry in
            guard let tileData = entry["tile-data"] as? [String: Any],
                  let bundle = tileData["bundle-identifier"] as? String else { return nil }
            return bundle
        })
        let runningUnpinned = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular,
                  let id = app.bundleIdentifier else { return false }
            return !pinnedBundleIDs.contains(id)
        }.count
        let iconCount = CGFloat(persistent.count + persistentOthers.count + runningUnpinned)
        // Плитки: каждая ~tilesize, отступ между иконками, плюс поля панели.
        // gapBetween ≈ 0.18 * tilesize (зависит от macOS).
        let gapBetween = max(4, tilesize * 0.18)
        let padding: CGFloat = 24
        let width = max(120, iconCount * (tilesize + gapBetween) + padding)
        return CGRect(x: screen.frame.midX - width / 2,
                      y: screen.frame.minY,
                      width: width,
                      height: max(20, screen.visibleFrame.minY - screen.frame.minY))
    }
}

/// Лёгкая обёртка над ScreenCaptureKit-разрешением без импорта всего модуля.
private enum ScreenCaptureAccess {
    static func request() {
        if #available(macOS 14.0, *) {
            _ = CGRequestScreenCaptureAccess()
        }
    }
}
