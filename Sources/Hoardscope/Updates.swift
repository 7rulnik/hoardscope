import Foundation
import Observation
import Sparkle

/// In-app updates through Sparkle. The feed is appcast.xml in the GitHub repo (SUFeedURL in
/// Info.plist). Sparkle accepts an update only if it carries a valid signature for the EdDSA key in
/// Info.plist (SUPublicEDKey) and is code-signed by the same certificate as the running app. It asks
/// the user before checking automatically, so nothing goes online without consent.
@MainActor @Observable
final class Updates {
    @ObservationIgnored private let controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    @ObservationIgnored private var observation: NSKeyValueObservation?
    private(set) var isRunning = false
    private(set) var canCheck = false
    var automaticallyChecks = false {
        didSet {
            if isRunning, controller.updater.automaticallyChecksForUpdates != automaticallyChecks {
                controller.updater.automaticallyChecksForUpdates = automaticallyChecks
            }
        }
    }

    /// Starts checking (as the user allowed). Not for a bare executable without a bundle, which has
    /// no feed to check.
    func start() {
        guard !isRunning, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        controller.startUpdater()
        isRunning = true
        automaticallyChecks = controller.updater.automaticallyChecksForUpdates
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }

    /// A silent check, for testing an update end to end (`--check-updates-in-background`).
    func checkInBackground() { controller.updater.checkForUpdatesInBackground() }

    private func refresh() {
        canCheck = controller.updater.canCheckForUpdates
        automaticallyChecks = controller.updater.automaticallyChecksForUpdates
    }
}
