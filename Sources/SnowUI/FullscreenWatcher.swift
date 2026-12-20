import AppKit
import CoreGraphics

/// Автоматическая пауза, когда поверх всех окон играет видео/игра в полный экран.
/// Решение основано на том, что полноэкранное окно приложения занимает почти весь экран,
/// но не принадлежит нашему приложению и не является Dock/меню-баром.
public final class FullscreenWatcher {
    public var onFullscreenChanged: ((Bool) -> Void)?
    public private(set) var isFullscreenActive = false

    private var timer: Timer?

    public init() {}

    public func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.check()
        }
        timer?.tolerance = 0.5
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        guard let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main else {
            return
        }
        let screenFrame = screen.frame

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return
        }

        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == getpid() { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            let covers = rect.width >= screenFrame.width * 0.98 && rect.height >= screenFrame.height * 0.98
            if covers {
                set(active: true)
                return
            }
        }
        set(active: false)
    }

    private func set(active: Bool) {
        guard active != isFullscreenActive else { return }
        isFullscreenActive = active
        DispatchQueue.main.async { [weak self] in
            self?.onFullscreenChanged?(active)
        }
    }
}
