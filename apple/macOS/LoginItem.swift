import Foundation
import ServiceManagement

/// Opening Hopp at login, through macOS's Login Items. The desktop app used
/// the same registration, so an update from it keeps the user's choice.
@MainActor
enum LoginItem {
    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static var enabled: Bool { status == .enabled }

    static func set(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Once: a new install opens at login, as the desktop app's did. Not for
    /// development builds, which shouldn't start with the Mac.
    static func setUpOnce() {
        #if !DEBUG
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "loginItemSetUp") else { return }
        defaults.set(true, forKey: "loginItemSetUp")
        let hadDesktopApp = FileManager.default.fileExists(
            atPath: MacSettings.supportDirectory.appendingPathComponent("app_state.json").path
        )
        guard !hadDesktopApp, status == .notRegistered else { return }
        try? set(true)
        #endif
    }
}
