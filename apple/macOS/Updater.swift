import Foundation
import Observation
import Sparkle

/// Updates through Sparkle, from the GitHub releases. The stable channel
/// reads the latest release's appcast; the beta channel the copy that the
/// Update channels workflow keeps of the newest release, pre-releases
/// included. Each update is signed with the EdDSA key whose public half is
/// in Info.plist (SUPublicEDKey); a build without that key doesn't update.
@MainActor
@Observable
final class Updater: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    nonisolated static let stableFeed = "https://github.com/360-geo/hopp/releases/latest/download/appcast.xml"
    nonisolated static let betaFeed = "https://github.com/360-geo/hopp/releases/download/beta-channel/appcast.xml"

    /// The version that's downloaded and waits to be installed, if one does.
    private(set) var readyVersion: String?
    /// Whether Hopp can update now: not during a call.
    @ObservationIgnored var canRestart: () -> Bool = { true }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var installNow: (() -> Void)?
    @ObservationIgnored private let settings: MacSettings

    init(settings: MacSettings) {
        self.settings = settings
        super.init()
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        guard !key.isEmpty else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
        )
        controller.updater.automaticallyChecksForUpdates = true
        controller.updater.automaticallyDownloadsUpdates = settings.automaticUpdates
        controller.startUpdater()
        self.controller = controller
    }

    var canCheck: Bool { controller != nil }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// Settings changed: the channel, or updating by itself.
    func settingsChanged() {
        guard let updater = controller?.updater else { return }
        updater.automaticallyDownloadsUpdates = settings.automaticUpdates
        updater.checkForUpdatesInBackground()
    }

    /// Installs the update that's ready, and opens the new Hopp.
    func restartToUpdate() {
        installNow?()
    }

    /// A call ended: an update that waited for it goes in now.
    func callEnded() {
        if settings.automaticUpdates, readyVersion != nil { restartToUpdate() }
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.bool(forKey: "betaUpdates") ? Self.betaFeed : Self.stableFeed
    }

    /// Downloaded on its own: install it now if we're free and may, else
    /// once the call is over, or when the user says so.
    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        let version = item.displayVersionString
        MainActor.assumeIsolated {
            installNow = immediateInstallationBlock
            readyVersion = version
            if settings.automaticUpdates, canRestart() { immediateInstallationBlock() }
        }
        return true
    }

    // MARK: SPUStandardUserDriverDelegate

    /// A menu bar app: Sparkle shows a found update without stealing focus.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}
