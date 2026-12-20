import AppKit
import SnowOverlay
import SnowEngine
import SnowUI
import WindowSource

/// Точка входа приложения Snegovichok.
@main
struct SnowMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: OverlayCoordinator?
    private var menuBar: MenuBarController?
    private var windowSource: WindowSourceClient?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let prefs = Preferences.shared
        let sim = SnowSimulation(density: prefs.density, mode: prefs.accumulationMode)
        sim.wind = prefs.wind

        let source = WindowSourceClient()
        windowSource = source

        guard let coordinator = OverlayCoordinator(simulation: sim) else {
            NSLog("Snegovichok: Metal недоступен")
            NSApp.terminate(nil)
            return
        }
        self.coordinator = coordinator
        coordinator.isSnowing = !prefs.isPaused
        coordinator.setAccumulationMode(prefs.accumulationMode)

        source.onWindows = { [weak coordinator] rects, activeBodies, gust in
            coordinator?.setLedges(rects, activeBodies: activeBodies, gust: gust)
        }
        source.start()

        let menu = MenuBarController()
        menu.coordinator = coordinator
        menu.windowSource = source
        menuBar = menu
        menu.install()

        prefs.applyLoginItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowSource?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
