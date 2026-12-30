import Observation
import Sparkle

/// Keeps the app up to date. New versions are fetched quietly and take the place of this one when it quits.
/// Only copies made by `Scripts/release.sh` carry the key that updates are checked with; copies built by hand stay as they are.
@MainActor @Observable
final class Updater: NSObject {
    /// A version that is ready and waits for the app to quit.
    private(set) var ready: String?
    @ObservationIgnored private var install: (() -> Void)?
    @ObservationIgnored private var controller: SPUStandardUpdaterController?

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    static let isPossible = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil

    /// Asks once now and then regularly, as set in Info.plist.
    func start() {
        guard Self.isPossible, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    var isAutomatic: Bool {
        get { access(keyPath: \.isAutomatic); return controller.map { $0.updater.automaticallyChecksForUpdates && $0.updater.automaticallyDownloadsUpdates } ?? false }
        set {
            withMutation(keyPath: \.isAutomatic) {
                controller?.updater.automaticallyChecksForUpdates = newValue
                controller?.updater.automaticallyDownloadsUpdates = newValue
            }
        }
    }

    func check() { controller?.checkForUpdates(nil) }

    /// Quits, puts the new version in place and opens it. A recording is brought to its end first, and what is being
    /// processed goes on afterwards.
    func reopen() { install?() }
}

extension Updater: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            ready = item.displayVersionString
            self.install = install
        }
        return true
    }
}
