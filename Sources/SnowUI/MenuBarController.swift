import AppKit
import SnowEngine
import SnowOverlay
import WindowSource

/// Значок в строке меню и все переключатели.
public final class MenuBarController {
    public weak var coordinator: OverlayCoordinator?
    public weak var windowSource: WindowSourceClient?

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let prefs = Preferences.shared
    private let fullscreenWatcher = FullscreenWatcher()
    private var mittenMode = false

    public init() {}

    public func install() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "snowflake", accessibilityDescription: "Снеговичок")
            button.image?.isTemplate = true
        }
        rebuildMenu()

        fullscreenWatcher.onFullscreenChanged = { [weak self] active in
            guard let self else { return }
            self.coordinator?.setFullscreenSuppressed(active)
        }
        fullscreenWatcher.start()
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let title = NSMenuItem(title: "Снеговичок", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        let pauseItem = NSMenuItem(title: prefs.isPaused ? "Продолжить снег" : "Пауза",
                                   action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        pauseItem.state = prefs.isPaused ? .on : .off
        menu.addItem(pauseItem)

        menu.addItem(.separator())

        let densityItem = NSMenuItem(title: "Снегопад", action: nil, keyEquivalent: "")
        let densityMenu = NSMenu()
        for density in SnowDensity.allCases {
            let item = NSMenuItem(title: density.title, action: #selector(setDensity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = density
            item.state = prefs.density == density ? .on : .off
            densityMenu.addItem(item)
        }
        densityItem.submenu = densityMenu
        menu.addItem(densityItem)

        let modeItem = NSMenuItem(title: "Режим снега", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in AccumulationMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(setAccumulationMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            item.state = prefs.accumulationMode == mode ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let windItem = NSMenuItem(title: "Ветер", action: nil, keyEquivalent: "")
        let windMenu = NSMenu()
        let calm = NSMenuItem(title: "Штиль", action: #selector(calmWind), keyEquivalent: "")
        calm.target = self
        calm.state = prefs.wind.speed == 0 ? .on : .off
        windMenu.addItem(calm)
        windMenu.addItem(.separator())
        let currentWind = prefs.windDirection
        let hasWind = prefs.wind.speed > 0
        for dir in WindDirection.allCases {
            let item = NSMenuItem(title: dir.title, action: #selector(setWind(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = dir
            item.state = (hasWind && dir == currentWind) ? .on : .off
            windMenu.addItem(item)
        }
        windItem.submenu = windMenu
        menu.addItem(windItem)

        menu.addItem(.separator())

        let mittenItem = NSMenuItem(title: mittenMode ? "Режим варежки: вкл" : "Режим варежки",
                                    action: #selector(toggleMitten), keyEquivalent: "m")
        mittenItem.target = self
        mittenItem.state = mittenMode ? .on : .off
        menu.addItem(mittenItem)

        let clearItem = NSMenuItem(title: "Лопата — убрать всё", action: #selector(clearAll), keyEquivalent: "k")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "Запускать при входе",
                                   action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = prefs.loginEnabled ? .on : .off
        menu.addItem(loginItem)

        let screenAccess = NSMenuItem(title: "Доступ к записи экрана…",
                                      action: #selector(openScreenPermission), keyEquivalent: "")
        screenAccess.target = self
        menu.addItem(screenAccess)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Выйти", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    // MARK: - Actions

    @objc private func togglePause() {
        prefs.isPaused.toggle()
        coordinator?.isSnowing = !prefs.isPaused
        rebuildMenu()
    }

    @objc private func setAccumulationMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? AccumulationMode else { return }
        prefs.accumulationMode = mode
        coordinator?.setAccumulationMode(mode)
        rebuildMenu()
    }

    @objc private func setDensity(_ sender: NSMenuItem) {
        guard let density = sender.representedObject as? SnowDensity else { return }
        prefs.density = density
        coordinator?.setDensity(density)
        rebuildMenu()
    }

    @objc private func setWind(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? WindDirection else { return }
        // Скорость ветра всегда явная: 0.4 — заметный ветер, чтобы эффект
        // полностью менял траекторию (раньше 0.15 терялся за sway ±6 px).
        let wind = WindModel(speed: 0.4, angleRadians: dir.angleRadians)
        prefs.wind = wind
        prefs.windDirection = dir
        coordinator?.setWind(wind)
        rebuildMenu()
    }

    @objc private func calmWind() {
        let wind = WindModel.calm
        prefs.wind = wind
        coordinator?.setWind(wind)
        rebuildMenu()
    }

    @objc private func toggleMitten() {
        mittenMode.toggle()
        coordinator?.setPointerMode(mittenMode ? .catch : .passthrough)
        if mittenMode, let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "hand.point.up.left.fill", accessibilityDescription: "Режим варежки")
            button.image?.isTemplate = true
        } else if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "snowflake", accessibilityDescription: "Снеговичок")
            button.image?.isTemplate = true
        }
        rebuildMenu()
    }

    @objc private func clearAll() {
        coordinator?.clearAll()
    }

    @objc private func toggleLogin() {
        prefs.loginEnabled.toggle()
        prefs.applyLoginItem()
        rebuildMenu()
    }

    @objc private func openScreenPermission() {
        windowSource?.requestPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
