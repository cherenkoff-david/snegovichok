import Foundation
import ServiceManagement

/// Управление запуском при входе в систему.
public enum LoginItem {
    public static func setEnabled(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if enabled {
                    if service.status != .enabled { try service.register() }
                } else {
                    if service.status == .enabled { try service.unregister() }
                }
            } catch {
                // Игнорируем: на ungated/debug сборке может быть недоступно.
            }
        }
    }

    public static var isEnabled: Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }
}
