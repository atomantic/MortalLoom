import Foundation
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "iCloud")

/// Watches for iCloud file changes and reloads DataStore when the remote file updates.
@MainActor @Observable
final class ICloudMonitor {
    static let shared = ICloudMonitor()

    private var query: NSMetadataQuery?
    private var debounceTask: Task<Void, Never>?

    private var availabilityTask: Task<Void, Never>?
    private let availability: @MainActor () async -> Bool
    private let debounceInterval: TimeInterval
    private let reload: @MainActor () async -> Bool

    private(set) var isSyncing = false
    private(set) var isICloud = false

    /// True while the iCloud metadata query is running (between `start()` and
    /// `stop()`). Lets callers — and tests — observe the monitor's lifecycle
    /// state without reaching into the private query handle.
    var isMonitoring: Bool { query != nil }

    init(debounceInterval: TimeInterval = 2.0,
         availability: (@MainActor () async -> Bool)? = nil,
         reload: (@MainActor () async -> Bool)? = nil) {
        self.debounceInterval = debounceInterval
        self.availability = availability ?? { await DataStore.shared.hasCloudContainer() }
        self.reload = reload ?? { await DataStore.shared.reloadIfNeeded() }
    }

    func start() {
        guard query == nil else { return }

        refreshAvailability()
        NotificationCenter.default.addObserver(
            self, selector: #selector(identityDidReset),
            name: .cloudIdentityDidReset, object: nil
        )

        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        // A rename or a completed sibling download can be the only event.
        // DataStore restricts recovery to numbered files next to the main one.
        // A delayed genome upload can arrive after the deletion marker.
        q.predicate = NSCompoundPredicate(orPredicateWithSubpredicates:
            ["MortalLoom.json", "MortalLoom *.json", "genome-raw.txt", "genome-raw *.txt"].map {
                NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, $0)
            })

        NotificationCenter.default.addObserver(
            self, selector: #selector(queryDidFinishGathering),
            name: .NSMetadataQueryDidFinishGathering, object: q
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(queryDidUpdate),
            name: .NSMetadataQueryDidUpdate, object: q
        )
        // Proactive sync when app returns to foreground — covers the case where
        // NSMetadataQuery notifications were missed while the app was sleeping.
        #if os(iOS)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil
        )
        #else
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterForeground),
            name: NSApplication.willBecomeActiveNotification, object: nil
        )
        #endif

        q.start()
        query = q
        logger.info("☁️ iCloud monitor started")
    }

    private func refreshAvailability() {
        availabilityTask?.cancel()
        availabilityTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let available = await availability()
            guard !Task.isCancelled else { return }
            isICloud = available
        }
    }

    @objc private func identityDidReset(_ notification: Notification) {
        stop()
        start()
        scheduleReload()
    }

    func stop() {
        query?.stop()
        query = nil
        availabilityTask?.cancel()
        isICloud = false
        debounceTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// Manual sync — force reload from iCloud.
    func syncNow() async {
        logger.info("☁️ manual sync triggered")
        await applyReloadIfNeeded()
    }

    /// A metadata change isn't guaranteed when the container becomes ready.
    /// The foreground view owns this task and cancels it on sync or dismissal.
    func retryWhileWaiting(initialDelay: Duration = .seconds(1)) async {
        var delay = initialDelay
        while !Task.isCancelled {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            if !isSyncing { await applyReloadIfNeeded() }
            delay = min(delay * 2, .seconds(30))
        }
    }

    @objc private func queryDidFinishGathering(_ notification: Notification) {
        query?.enableUpdates()
        logger.info("☁️ initial iCloud gather complete")
        // Trigger an initial reload in case the cloud file is newer than local.
        // This covers the case where the app was reinstalled or updated and the
        // iCloud file has data that wasn't available when DataStore.load() ran.
        Task { @MainActor in
            await applyReloadIfNeeded()
        }
    }

    @objc private func queryDidUpdate(_ notification: Notification) {
        logger.info("☁️ iCloud file changed, scheduling reload")
        scheduleReload()
    }

    @objc private func appDidEnterForeground(_ notification: Notification) {
        logger.info("☁️ app foregrounded — scheduling proactive iCloud sync")
        scheduleReload()
    }

    func scheduleReload() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(debounceInterval))
            guard !Task.isCancelled else { return }

            // Exact revision comparison handles our own writes; don't
            // drop a real concurrent cloud event during a cooldown window.
            await applyReloadIfNeeded()
        }
    }

    private func applyReloadIfNeeded() async {
        isSyncing = true
        defer { isSyncing = false }
        if isMonitoring { refreshAvailability() }
        let didChange = await reload()
        if didChange {
            // One notification per sync. A full reload refreshes the profile too,
            // so `.dataDidSync` alone is a sufficient signal — posting
            // `.profileDidChange` as a companion made the three screens that
            // observe BOTH (Overview, Goals, LifeCalendar) reload and re-run
            // their engines twice for every sync (#31). The lone profile-only
            // observer (Settings countdown mode) now listens to `.dataDidSync`
            // as well, so nothing loses its sync refresh.
            NotificationCenter.default.post(name: .dataDidSync, object: nil)
            logger.info("☁️ sync: data updated from iCloud")
        }
    }
}
