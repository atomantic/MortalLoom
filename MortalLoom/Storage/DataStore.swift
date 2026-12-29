import Foundation
import os

extension Notification.Name {
    static let dataDidSync = Notification.Name("dataDidSync")
    static let cloudIdentityDidReset = Notification.Name("cloudIdentityDidReset")
    static let dataStoreNeedsRecovery = Notification.Name("dataStoreNeedsRecovery")
    /// An open session started keeping edits on this device until iCloud settles.
    static let cloudWaitDidStart = Notification.Name("cloudWaitDidStart")
    static let cloudFileRecovered = Notification.Name("cloudFileRecovered")
    /// Posted (at most once per launch) when the ubiquity container *resolves to
    /// a URL* but it cannot safely accept writes. A previously loaded store
    /// can preserve edits locally if the container is unreachable. If the
    /// daemon instead reports stale data, leave both copies alone until it
    /// catches up. Surface a one-time toast rather than failing silently. Note this does
    /// NOT fire when iCloud is simply not configured — a signed-out account
    /// usually yields a nil container URL, which is a supported local-only mode,
    /// not an error worth toasting on every launch.
    static let iCloudWriteUnavailable = Notification.Name("iCloudWriteUnavailable")
    static let iCloudWriteDeferred = Notification.Name("iCloudWriteDeferred")
}

enum CloudConfig {
    static let containerID = "iCloud.net.shadowpuppet.MeatSpaceTracker"
}

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "DataStore")

extension FileManager {
    /// Modification date of the file at `url`, or nil if it can't be read.
    /// Centralizes the `attributesOfItem(...)[.modificationDate] as? Date`
    /// dance so the fragile cast lives in exactly one place.
    func modificationDate(at url: URL) -> Date? {
        try? attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    /// Returns the cloud URL if it exists and is newer than the local URL, otherwise the local URL.
    func newerOf(cloud: URL?, local: URL) -> URL {
        guard let cloud, fileExists(atPath: cloud.path) else { return local }
        let cloudDate = modificationDate(at: cloud) ?? .distantPast
        let localDate = modificationDate(at: local) ?? .distantPast
        return cloudDate >= localDate ? cloud : local
    }

    /// Applies owner-only (`0o700`) permissions and excludes an existing
    /// directory from iOS device backups (iCloud Device Backup / Finder).
    func hardenPrivateExcludedDirectory(at url: URL) throws {
        try setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableURL.setResourceValues(values)
    }

    /// Creates a private directory with owner-only (`0o700`) permissions and
    /// excludes it from iOS device backups (iCloud Device Backup / Finder).
    func createPrivateExcludedDirectory(at url: URL) throws {
        try createDirectory(at: url, withIntermediateDirectories: true,
                            attributes: [.posixPermissions: 0o700])
        try hardenPrivateExcludedDirectory(at: url)
    }

    /// Removes the item at `url` if it exists, ignoring missing-file errors.
    func removeItemIfPresent(at url: URL) throws {
        do {
            try removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    /// Lists directory contents if the directory exists, returning `nil` only
    /// for missing-directory errors so permission or I/O failures propagate.
    func contentsOfDirectoryIfPresent(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: DirectoryEnumerationOptions = []
    ) throws -> [URL]? {
        do {
            return try contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}

actor DataStore {
    static let shared = DataStore()

    // Isolated URLs let tests exercise the real load/save paths without using
    // the app sandbox or its iCloud account.
    private let fixtureURLs: (local: URL, cloud: URL?)?
    private let fixtureCloudStatus: (@Sendable () -> CloudStatus)?
    private let fixtureConflictVersions: (@Sendable () -> [ConflictVersion])?
    private let fixtureIsUploaded: (@Sendable () -> Bool)?
    private let readGenomeData: @Sendable (URL) -> Data?
    private let writeCloudData: @Sendable (Data, URL) throws -> Void
    private let renameGracePeriod: Duration
    private var missingSince: ContinuousClock.Instant?
    // Writes or clears the widget snapshot. Nil for fixture-backed stores
    // unless a test injects a recorder.
    private let widgetPublisher: (@Sendable (AppData) -> Void)?
    private let widgetClearer: (@Sendable () -> Bool)?

    enum CloudStatus: Sendable {
        case current, downloaded, notDownloaded, conflicted, uploading
    }

    /// The parts of an unresolved `NSFileVersion` this store uses.
    struct ConflictVersion {
        let url: URL
        var hasLocalContents = true
        let markResolved: () -> Void
    }

    init(fixtureURLs: (local: URL, cloud: URL?)? = nil,
         fixtureCloudStatus: (@Sendable () -> CloudStatus)? = nil,
         fixtureConflictVersions: (@Sendable () -> [ConflictVersion])? = nil,
         fixtureIsUploaded: (@Sendable () -> Bool)? = nil,
         renameGracePeriod: Duration = .seconds(5),
         readGenomeData: @escaping @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) },
         writeCloudData: @escaping @Sendable (Data, URL) throws -> Void = {
             try $0.write(to: $1, options: [.atomic, .completeFileProtectionUnlessOpen])
         },
         widgetPublisher: (@Sendable (AppData) -> Void)? = nil,
         widgetClearer: (@Sendable () -> Bool)? = nil) {
        self.fixtureURLs = fixtureURLs
        self.renameGracePeriod = renameGracePeriod
        self.readGenomeData = readGenomeData
        self.writeCloudData = writeCloudData
        if let widgetPublisher {
            self.widgetPublisher = widgetPublisher
        } else if fixtureURLs == nil {
            self.widgetPublisher = Self.publishToWidget
        } else {
            self.widgetPublisher = nil
        }
        if let widgetClearer {
            self.widgetClearer = widgetClearer
        } else if fixtureURLs == nil {
            self.widgetClearer = Self.clearWidget
        } else {
            self.widgetClearer = nil
        }
        self.fixtureCloudStatus = fixtureCloudStatus
        self.fixtureConflictVersions = fixtureConflictVersions
        self.fixtureIsUploaded = fixtureIsUploaded
        guard fixtureURLs == nil else { return }
        // The resolved ubiquity-container URL and the reachability probe are
        // cached for the session (see `cachedUbiquityURL` / `isICloudReachable`).
        // Those caches are only valid for the *current* iCloud identity, so drop
        // them when the user signs in/out or switches accounts mid-session —
        // otherwise we'd keep returning a stale container URL and skip resolving
        // the new (or now-absent) one (#31).
        NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            Task { await self?.invalidateICloudCaches() }
        }
    }

    /// Reset the cached iCloud container URL + reachability so the next access
    /// re-resolves for the current iCloud identity. Also purges in-memory data
    /// and the App Group widget snapshot so the previous account's goals do
    /// not linger after a mid-session sign-out or account switch.
    func invalidateICloudCaches() {
        resetGeneration = UUID()
        invalidateGenomeRead()
        if !sampleDataMode { data = .empty }
        genomePurgeMarker = nil
        cachedUbiquityURL = nil
        missingSince = nil
        loaded = false
        cloudWait = nil
        cloudBaseline = nil
        rawDocument = nil
        needsRecovery = false
        reviewedCloud = nil
        lastPublishedCloudBytes = nil
        isICloudReachable = nil
        didWarnICloudUnavailable = false
        clearWidgetSnapshot()
        // Clear prior-account notifications before notifying observers so any
        // subsequent reload for the new identity reconciles after cleanup.
        if fixtureURLs == nil {
            Task { @MainActor in
                await NotificationService.shared.clearGoalAndDeliveredNotifications()
                NotificationCenter.default.post(name: .cloudIdentityDidReset, object: nil)
            }
        }
    }

    func hasCloudContainer() -> Bool {
        !sampleDataMode && iCloudURL != nil
    }

    /// Asynchronous imports must finish against the same store they started
    /// with. Ordinary edits and cloud merges can still be replayed.
    private(set) var resetGeneration = UUID()
    private var data: AppData = .empty
    private var loaded = false
    private var needsRecovery = false
    private var pendingWidgetClear = false
    // Exact bytes of the cloud snapshot incorporated into the current state.
    // A timestamp can stay the same across different iCloud revisions.
    private var cloudBaseline: CloudRevision?
    private var rawDocument: Data?
    private var recoveryReason: RecoveryReason = .unreadable
    private var lastPublishedCloudBytes: Data?
    enum CloudWait: Sendable {
        case updating, missingFile, conflict
    }
    // A verified local session can be loaded while we still await iCloud.
    private var cloudWait: CloudWait? {
        didSet {
            if cloudWait == .missingFile {
                if missingSince == nil { missingSince = .now }
            } else {
                missingSince = nil
            }
        }
    }

    private enum CloudRevision: Equatable {
        case missing, present(Data)
    }

    enum DocumentSyncStatus: Sendable, Equatable {
        case localOnly, noCloudCopy, missingCloudFile, waitingForDownload, pendingUpload, recoveryRequired
        case verified(revision: String)
    }

    /// Inspect the current document without loading, merging or publishing it.
    /// A verified revision identifies the bytes seen on this device only.
    func documentSyncStatus() -> DocumentSyncStatus {
        if needsRecovery { return .recoveryRequired }
        if sampleDataMode { return .localOnly }
        if cloudWait == .missingFile { return .missingCloudFile }
        if let rawDocument, cloudBaseline != .present(rawDocument),
           let history = try? syncHistory(), history.isPendingLocal(rawDocument) {
            return .pendingUpload
        }
        if cloudWait != nil { return .waitingForDownload }
        guard let url = iCloudURL else { return .localOnly }
        switch try? cloudStatus(at: url) {
        case .conflicted:
            let conflict = try? syncHistory().flatMap { try inspectConflict(at: url, history: $0) }
            return conflict?.plan == .review ? .recoveryRequired : .waitingForDownload
        case .uploading: return .pendingUpload
        case .notDownloaded, .downloaded, nil: return .waitingForDownload
        case .current: break
        }
        guard case .present(let bytes) = cloudBaseline else {
            return cloudBaseline == .missing ? .noCloudCopy : .waitingForDownload
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return .waitingForDownload }
        return .verified(revision: String(SharedStoreDocument.signature(bytes).prefix(10)))
    }

    enum Startup: Sendable {
        case ready(AppData)
        case usingLocal(CloudWait)
        case waitingForCloud
        case needsRecovery
    }

    enum RecoveryReason: Sendable, Equatable {
        case unreadable, unexpectedReduction, divergentEdits, accountChanged, historyUnavailable, missingCloudFile
        case conflictingVersions
    }

    func currentRecoveryReason() -> RecoveryReason { recoveryReason }

    private enum FileRead {
        case missing
        case readable(AppData, Data)
        case waiting
        case conflicted
        case unavailable
    }
    /// When true, save() keeps data in memory only and NEVER writes to local
    /// or iCloud. Used by -sample-data mode so fake screenshot data cannot
    /// overwrite a real user's iCloud container. Set once at app launch via
    /// enableSampleDataMode(); there is no way to turn it back off.
    private var sampleDataMode = false

    /// Caches a *confirmed-reachable* iCloud container so the probe runs once,
    /// not on every save. `nil` until a write probes it; set to `true` only when
    /// the container's Documents dir can be created and listed. A failed probe
    /// deliberately leaves this `nil` so a later save re-probes — the container
    /// is often unreachable for a few seconds at first launch (daemon still
    /// provisioning) and we don't want to disable iCloud for the whole session
    /// over a transient early miss.
    ///
    /// `url(forUbiquityContainerIdentifier:)` returning non-nil only proves the
    /// entitlement is configured, NOT that the container is reachable — hence the
    /// real directory-listing probe. We probe *reachability* (create + list), not
    /// literal writability; the actual `write(to:)` below still has its own catch,
    /// so a directory that lists but rejects the write is still handled there.
    private var isICloudReachable: Bool?
    /// Guards `iCloudWriteUnavailable` so the failure toast fires at most once
    /// per launch instead of on every save while iCloud stays unreachable.
    private var didWarnICloudUnavailable = false
    private var hardenedSnapshotDirectories: Set<URL> = []

    /// Debug-only: switch this store into in-memory mode so writes don't
    /// touch disk or iCloud. Irreversible for the process lifetime.
    func enableSampleDataMode() {
        invalidateGenomeRead()
        sampleDataMode = true
    }

    /// Debug-only: replace the in-memory data without persisting. Paired with
    /// enableSampleDataMode() for the screenshot-capture flow.
    ///
    /// Posts `.dataDidSync` + `.profileDidChange` after replacing so any
    /// views that already called `getData()` and cached an empty result
    /// will refresh. Without this, `-sample-data` races OverviewView's
    /// first `loadData()` and the user sees the empty-state Overview
    /// even though sample data is loaded.
    func setInMemory(_ newData: AppData) {
        data = newData
        loaded = true
        Task { @MainActor in
            NotificationCenter.default.post(name: .dataDidSync, object: nil)
            NotificationCenter.default.post(name: .profileDidChange, object: nil)
        }
    }

    // MARK: - Shared path helpers (used by services to avoid duplicating path logic)

    /// The app's local Documents directory. Services that store their own files
    /// (e.g. ClinVarService) use this instead of resolving the path themselves.
    nonisolated static var localDocumentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// The iCloud ubiquity container's Documents directory, or nil when iCloud
    /// is not configured.
    ///
    /// Calls `url(forUbiquityContainerIdentifier:)` on every access (the
    /// session-level `cachedUbiquityURL` is actor-isolated and unreachable from
    /// a `nonisolated static`). Callers that perform multiple accesses in a
    /// single operation should snapshot the value once:
    /// `let cloud = DataStore.iCloudDocumentsDirectory` and reuse `cloud`.
    nonisolated static var iCloudDocumentsDirectory: URL? {
        FileManager.default.url(forUbiquityContainerIdentifier: CloudConfig.containerID)?
            .appendingPathComponent("Documents")
    }

    // File locations
    private var localURL: URL {
        fixtureURLs?.local ?? Self.localDocumentsDirectory.appendingPathComponent("MortalLoom.json")
    }

    // Resolving the ubiquity container (`url(forUbiquityContainerIdentifier:)`)
    // hits the iCloud daemon and is documented as slow — it was re-resolved on
    // every read/write access (#31). Cache the resolved container URL once.
    // Only a NON-nil result is cached: early in launch (before the iCloud
    // account loads) it can return nil, and we must keep re-resolving until the
    // container actually appears rather than latching nil for the session.
    private var cachedUbiquityURL: URL?
    private var ubiquityContainerURL: URL? {
        if let cachedUbiquityURL { return cachedUbiquityURL }
        guard let url = FileManager.default.url(forUbiquityContainerIdentifier: CloudConfig.containerID) else {
            return nil
        }
        cachedUbiquityURL = url
        return url
    }

    private var iCloudURL: URL? {
        if let fixtureURLs { return fixtureURLs.cloud }
        return ubiquityContainerURL?.appendingPathComponent("Documents/MortalLoom.json")
    }

    private var syncHistoryDirectory: URL {
        localURL.deletingLastPathComponent().appendingPathComponent("MortalLoomSyncHistory", isDirectory: true)
    }

    private var recoveryBackupsDirectory: URL {
        localURL.deletingLastPathComponent().appendingPathComponent("Recovery Backups", isDirectory: true)
    }

    private func syncHistory() throws -> StoreSyncHistory? {
        let scope: String
        if let fixtureURLs {
            guard let cloud = fixtureURLs.cloud else { return nil }
            scope = SharedStoreDocument.signature(Data(cloud.standardizedFileURL.path.utf8))
        } else {
            guard let identity = FileManager.default.ubiquityIdentityToken else { return nil }
            let token = try NSKeyedArchiver.archivedData(withRootObject: identity, requiringSecureCoding: false)
            scope = SharedStoreDocument.signature(token)
        }
        return StoreSyncHistory(
            directory: syncHistoryDirectory,
            scope: scope
        )
    }

    private var sampleGenome: String?
    private var genomeRead: Task<String?, Never>?
    private var genomeRevision = 0
    private var genomeReadSource: GenomeSource?
    private var observedGenomeFiles: [String]?

    private var localGenomeURL: URL {
        localURL.deletingLastPathComponent().appendingPathComponent("genome-raw.txt")
    }

    private var iCloudGenomeURL: URL? {
        iCloudURL?.deletingLastPathComponent().appendingPathComponent("genome-raw.txt")
    }

    /// Only the ID is queued. The DNA stays in the protected local file.
    private var pendingGenomeURL: URL {
        localURL.deletingLastPathComponent().appendingPathComponent(".MortalLoomPendingGenome")
    }

    /// Timestamp formatter for backup filenames, cached to avoid allocating a
    /// `DateFormatter` (expensive) on every `backupCurrentFile` call (#31).
    private static let backupStampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt
    }()

    /// Rolling backups of the main data file. Written before destructive
    /// operations (reset, import) so we always have an undo path. Lives in
    /// the sandbox so it survives reboots but never leaks outside the app.
    private var backupsDirectory: URL {
        localURL.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
    }

    /// Maximum number of rolling backups to keep. Older backups beyond this
    /// count are deleted on each new backup.
    private let maxBackups = 10

    /// Copy the current local data file into backups/ with a timestamped
    /// filename. Call this before any destructive mutation (reset, import,
    /// bulk replace). Prunes to the last `maxBackups` entries.
    @discardableResult
    func backupCurrentFile(reason: String) -> URL? {
        guard recoveryAccount() != nil else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: localURL.path) else {
            logger.info("💾 backup skipped — no local file yet (\(reason, privacy: .public))")
            return nil
        }

        do {
            try fm.createPrivateExcludedDirectory(at: backupsDirectory)
        } catch {
            logger.error("💾 backup dir create failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }

        let stamp = Self.backupStampFormatter.string(from: Date())
        let dest = backupsDirectory.appendingPathComponent("MortalLoom-\(stamp).\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))-\(reason).json")

        do {
            try fm.copyItem(at: localURL, to: dest)
            logger.info("💾 pre-\(reason, privacy: .public) backup: \(dest.lastPathComponent, privacy: .public)")
        } catch {
            logger.error("💾 backup copy failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }

        pruneBackups()
        return dest
    }

    /// Delete oldest backups so at most `maxBackups` remain.
    private func pruneBackups() {
        pruneDirectory(backupsDirectory, keeping: maxBackups, label: "backup")
    }

    /// Delete confirmed-empty recovery folders and prune oldest restorable
    /// recovery backup folders so at most `maxBackups` remain. Non-restorable
    /// artifact folders are kept outside the retention count so they cannot
    /// evict usable backups.
    private func pruneRecoveryBackups() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: recoveryBackupsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var usableFolders: [URL] = []
        var unusableFolders: [URL] = []
        for url in urls {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let contents = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
                continue
            }
            if contents.isEmpty {
                removePrunedItem(url, label: "empty recovery backup")
                continue
            }
            let classifications = contents.map(Self.classifyRecoveryBackupFile)
            if classifications.contains(.unreadable) {
                continue
            } else if classifications.contains(.restorable) {
                usableFolders.append(url)
            } else {
                unusableFolders.append(url)
            }
        }

        pruneSortedEntries(usableFolders, keeping: maxBackups, label: "recovery backup")
        pruneSortedEntries(unusableFolders, keeping: maxBackups, label: "non-restorable recovery backup")
    }

    private enum RecoveryBackupFileClassification {
        case restorable
        case nonRestorable
        case unreadable
    }

    private static func isRecoveryBackupFilename(_ url: URL) -> Bool {
        guard url.pathExtension == "json" else { return false }
        let name = url.deletingPathExtension().lastPathComponent
        switch name {
        case "LastVerifiedCloud", "PreviousVerifiedCloud", "Local", "iCloud":
            return true
        case let value where value.hasPrefix("ConflictingEdit-")
            || value.hasPrefix("ArchivedCloudConflict-")
            || value.hasPrefix("iCloud Conflict")
            || value.hasPrefix("ReviewedCloudCopy-")
            || value.hasPrefix("UnpublishedLocalCopy-")
            || value.hasPrefix("LocalBeforeCloudAcceptance-"):
            return true
        default:
            return false
        }
    }

    private static func classifyRecoveryBackupFile(_ url: URL) -> RecoveryBackupFileClassification {
        guard isRecoveryBackupFilename(url) else { return .nonRestorable }
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch {
            return .unreadable
        }
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            return .nonRestorable
        }
        let bytes: Data
        do {
            bytes = try Data(contentsOf: url)
        } catch {
            return .unreadable
        }
        guard (try? SharedStoreDocument.parse(bytes)) != nil,
              (try? JSONDecoder().decode(AppData.self, from: bytes)) != nil else {
            return .nonRestorable
        }
        return .restorable
    }

    private func pruneDirectory(_ directory: URL, keeping limit: Int, label: String) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        pruneSortedEntries(urls, keeping: limit, label: label)
    }

    private func pruneSortedEntries(_ urls: [URL], keeping limit: Int, label: String) {
        let sorted = urls.sorted { lhs, rhs in
            let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ld > rd // newest first
        }

        guard sorted.count > limit else { return }
        for url in sorted[limit...] {
            removePrunedItem(url, label: label)
        }
    }

    private func removePrunedItem(_ url: URL, label: String) {
        do {
            try FileManager.default.removeItem(at: url)
            logger.info("💾 pruned old \(label, privacy: .public) \(url.lastPathComponent, privacy: .public)")
        } catch {
            logger.warning("💾 failed to prune old \(label, privacy: .public) \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Permanently deletes local automatic backups, recovery backups, and
    /// archived sync snapshots (plus foreign account sync-history scopes) while
    /// keeping the active iCloud sync baseline intact. When no iCloud account
    /// is active, removes all sync-history scopes while preserving
    /// `LocalCopyOwner` if present (removing `MortalLoomSyncHistory/` entirely
    /// only when that marker is absent). The exception is a signed-out copy
    /// that can still be merged: its owner's sync state is kept.
    @discardableResult
    func purgeLocalBackupsAndRecoveryHistory() -> Bool {
        guard let account = recoveryAccount() else { return false }
        let fm = FileManager.default
        var succeeded = true

        for directory in [backupsDirectory, recoveryBackupsDirectory] {
            do {
                try fm.removeItemIfPresent(at: directory)
            } catch {
                logger.error("💾 failed to purge \(directory.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
                succeeded = false
            }
        }

        do {
            guard recoveryAccount() == account else { return false }
            if let history = account.active {
                try history.purgeArchivedSnapshots()
            } else if let owner = account.owner,
                      let localBytes = try StoreSyncHistory.existingData(at: localURL),
                      try owner.canQueueEdit(over: localBytes) {
                // An unreadable marker or copy throws, so nothing a queued
                // edit may still need is removed.
                try owner.purgeArchivedSnapshots()
            } else {
                try StoreSyncHistory.purgeAllSnapshotsPreservingOwner(in: syncHistoryDirectory)
            }
        } catch {
            logger.error("💾 failed to purge sync history snapshots: \(error.localizedDescription, privacy: .private)")
            succeeded = false
        }

        return succeeded
    }

    /// Applies owner-only (`0o700`) permissions and `isExcludedFromBackup = true`
    /// to any pre-existing local snapshot directories (for installs upgrading
    /// from versions that created them without those attributes). Tracks
    /// completion per directory so transient failures retry on a later load.
    private func hardenExistingSnapshotDirectoriesIfNeeded() {
        guard !sampleDataMode else { return }
        let fm = FileManager.default
        for directory in [backupsDirectory, recoveryBackupsDirectory, syncHistoryDirectory] {
            guard !hardenedSnapshotDirectories.contains(directory),
                  fm.fileExists(atPath: directory.path) else { continue }
            do {
                if directory == syncHistoryDirectory {
                    try StoreSyncHistory.migrateLegacyOwnerIfNeeded(in: syncHistoryDirectory)
                }
                try fm.hardenPrivateExcludedDirectory(at: directory)
                hardenedSnapshotDirectories.insert(directory)
            } catch {
                logger.warning("💾 Could not harden \(directory.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// List current backups (most recent first). Used by the Restore from
    /// Backup UI in Settings.
    func listBackups() -> [URL] {
        guard let account = recoveryAccount() else { return [] }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: backupsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), recoveryAccount() == account else { return [] }
        return urls.sorted { lhs, rhs in
            let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ld > rd
        }
    }

    /// Restore the store from a backup file. Before applying the backup we
    /// snapshot the current state (reason "pre-restore") so the restore
    /// itself is reversible — a user who picks the wrong backup can roll
    /// back one more step. Returns true on success.
    @discardableResult
    func restoreFromBackup(_ url: URL) -> Bool {
        guard let account = recoveryAccount() else { return false }
        guard let fileData = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AppData.self, from: fileData) else {
            logger.error("💾 restore failed to decode backup at \(url.lastPathComponent, privacy: .public)")
            return false
        }

        // Snapshot the current state before overwriting so the restore is
        // itself reversible. Uses a different "reason" so the user can see
        // which rolling backup was the pre-restore snapshot.
        guard recoveryAccount() == account,
              save(decoded, replacementBackupReason: "pre-restore", replacementBytes: fileData) else { return false }
        logger.info("💾 restored from backup \(url.lastPathComponent, privacy: .public) (\(decoded.alcoholDrinks.count, privacy: .private) drinks, \(decoded.nicotineEntries.count, privacy: .private) nic)")
        return true
    }

    private func cloudStatus(at resourceURL: URL) throws -> CloudStatus {
        if let fixtureURLs {
            // Plain fixture files have no ubiquitous resource attributes.
            return fixtureURLs.cloud == nil ? .current : (fixtureCloudStatus?() ?? .current)
        }
        var url = resourceURL
        url.removeAllCachedResourceValues()
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey,
                .ubiquitousItemIsUploadingKey
            ])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .current
        }
        switch values.ubiquitousItemDownloadingStatus {
        case .downloaded: return .downloaded
        case .notDownloaded: return .notDownloaded
        default: break
        }
        if values.ubiquitousItemHasUnresolvedConflicts == true
            || !(NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).isEmpty {
            return .conflicted
        }
        if values.ubiquitousItemIsUploading == true { return .uploading }
        // A real ubiquitous item with unknown freshness is not writable.
        if values.ubiquitousItemDownloadingStatus == .current { return .current }
        let exists = FileManager.default.fileExists(atPath: url.path)
        return values.isUbiquitousItem == true || exists ? .notDownloaded : .current
    }

    private func conflictVersions(at url: URL) -> [ConflictVersion] {
        if fixtureURLs != nil { return fixtureConflictVersions?() ?? [] }
        return (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
            ConflictVersion(url: version.url, hasLocalContents: version.hasLocalContents,
                            markResolved: { version.isResolved = true })
        }
    }

    private func isUploaded(at resourceURL: URL) -> Bool {
        if fixtureURLs != nil { return fixtureIsUploaded?() ?? false }
        var url = resourceURL
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [
            .ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey
        ])
        return values?.ubiquitousItemIsUploaded == true && values?.ubiquitousItemHasUnresolvedConflicts != true
    }

    /// Keep a merge base for a later conflict. Reading the file again afterwards
    /// ties the upload state to these exact bytes. A missed snapshot is safe:
    /// document lineage shows that the older one no longer fits.
    private func rememberIfUploaded(_ bytes: Data, at url: URL, history: StoreSyncHistory?) {
        guard let history, history.lastUploaded() != bytes, isUploaded(at: url),
              (try? Data(contentsOf: url)) == bytes else { return }
        do { try history.rememberUploaded(bytes) }
        catch { logger.warning("☁️ Could not keep the uploaded iCloud revision") }
    }

    private func readStoreFile(_ url: URL, cloud: Bool = false) -> FileRead {
        do {
            let status = cloud ? try cloudStatus(at: url) : .current
            if cloud {
                switch status {
                case .current: break
                case .uploading:
                    if lastPublishedCloudBytes == nil { return .waiting }
                case .downloaded, .notDownloaded:
                    if fixtureURLs == nil { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
                    return .waiting
                case .conflicted:
                    return .conflicted
                }
            }
            let bytes = try Data(contentsOf: url)
            // Rapid edits can build on exactly the revision this actor just
            // published. An upload inherited from before launch (or another
            // writer) must settle before this process edits the cloud file.
            if status == .uploading && bytes != lastPublishedCloudBytes { return .waiting }
            // A metadata update often just echoes our last write. Only reuse
            // the decoded snapshot when it represents these exact bytes, with
            // no pending local divergence. Always check freshness first.
            if cloud, loaded, cloudBaseline == .present(bytes), rawDocument == bytes {
                return .readable(data, bytes)
            }
            return .readable(try JSONDecoder().decode(AppData.self, from: bytes), bytes)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain,
               error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
                return .missing
            }
            logger.error("💾 Could not read MortalLoom data (\(error.domain, privacy: .public):\(error.code))")
            return .unavailable
        }
    }

    private func blockWritesForRecovery(_ reason: RecoveryReason = .unreadable) {
        guard !needsRecovery else { return }
        resetGeneration = UUID()
        if reason == .missingCloudFile { cloudWait = .missingFile }
        if reason == .accountChanged {
            data = .empty
            clearWidgetSnapshot()
        }
        recoveryReason = reason
        needsRecovery = true
        if fixtureURLs == nil {
            Task { @MainActor in
                NotificationCenter.default.post(name: .dataStoreNeedsRecovery, object: nil)
            }
        }
    }

    // Inspect the cloud copy even when a readable local file contains some data.
    // HealthKit-only data is valid JSON and counts as user data; neither fact
    // establishes that iCloud has downloaded the latest version of the file.
    func load() -> AppData {
        hardenExistingSnapshotDirectoriesIfNeeded()
        if pendingWidgetClear, clearWidgetSnapshot(), loaded, !needsRecovery {
            publishWidgetSnapshot()
        }
        if loaded || needsRecovery { return data }
        cloudWait = nil
        let local = readStoreFile(localURL)
        let history: StoreSyncHistory?
        do {
            history = try syncHistory()
            if let history, try !history.matchesLocalOwner() {
                blockWritesForRecovery(.accountChanged)
                return data
            }
        } catch {
            blockWritesForRecovery(.historyUnavailable)
            return data
        }

        guard let cloudURL = iCloudURL else {
            if let history {
                openWhileWaiting(.updating, local: local, history: history)
            } else {
                acceptLocal(local)
            }
            return data
        }

        switch readStoreFile(cloudURL, cloud: true) {
        case .readable(let remote, let bytes):
            if case .unavailable = local {
                blockWritesForRecovery()
                return data
            }
            rememberIfUploaded(bytes, at: cloudURL, history: history)
            let previous = history?.lastVerified()
            let localBytes: Data?
            if case .readable(_, let bytes) = local { localBytes = bytes } else { localBytes = nil }
            let reference = previous ?? localBytes
            if let reference, !acceptsRemote(remote, bytes: bytes, against: reference) { return data }
            do {
                let candidate: Data
                if let previous, let localBytes, localBytes != previous, localBytes != bytes,
                   history?.isPendingLocal(localBytes) == true {
                    candidate = try SharedStoreDocument.merge(base: previous, local: localBytes, cloud: bytes)
                } else {
                    candidate = bytes
                    if let localBytes, localBytes != previous, localBytes != bytes,
                       try !SharedStoreDocument.sameContent(localBytes, bytes) {
                        // A divergent unmarked copy is not proof of pending
                        // intent (e.g. a crash after a confirmed cloud reset).
                        // Keep it even when cloud has a newer timestamp.
                        try history?.preserveCandidate(localBytes, as: "UnpublishedLocalCopy")
                        if previous == nil,
                           history?.isPendingLocal(localBytes) == true ||
                           (FileManager.default.modificationDate(at: localURL) ?? .distantPast)
                             > (FileManager.default.modificationDate(at: cloudURL) ?? .distantPast) {
                            // We have no trustworthy common ancestor on the
                            // first run. A likely pending local change needs
                            // review, not a speculative automatic merge.
                            throw SharedStoreDocument.Conflict()
                        }
                    }
                }
                try installRemote(candidate, baseline: bytes, history: history)
                rememberNumberedCopies(beside: cloudURL, history: history)
                loaded = true
            } catch {
                blockWritesForRecovery(error is SharedStoreDocument.Conflict ? .divergentEdits : .historyUnavailable)
            }
        case .missing:
            guard ensureICloudReachable(cloudURL) else {
                openWhileWaiting(.updating, local: local, history: history)
                return data
            }
            // A rename can leave only numbered copies in the container. Don't
            // start onboarding or create a competing document in that case.
            let previous = history?.lastVerified()
            guard let siblings = try? RenamedCloudDocument.siblings(of: cloudURL) else {
                openWhileWaiting(.updating, local: local, history: history, previous: previous)
                return data
            }
            // A restored copy may be older than a file iCloud hasn't listed yet.
            if previous != nil || !siblings.isEmpty || restoredCopy(local, history: history) != nil {
                openWhileWaiting(.missingFile, local: local, history: history, previous: previous)
                if !loaded { blockWritesForRecovery(.missingCloudFile) }
                return data
            }
            cloudBaseline = .missing
            acceptLocal(local)
        case .waiting:
            openWhileWaiting(.updating, local: local, history: history)
        case .conflicted:
            switch settleConflict(at: cloudURL) {
            case .settled: rememberNumberedCopies(beside: cloudURL, history: history)
            case .waiting:
                openWhileWaiting(.conflict, local: local, history: history)
                // With no trusted copy to work from, let the user choose.
                if !loaded { blockWritesForRecovery(.conflictingVersions) }
            case .blocked: break
            }
        case .unavailable:
            blockWritesForRecovery()
        }
        return data
    }

    /// Only expose the account's exact last verified copy or an edit we
    /// explicitly queued against it. A readable partial download is not proof.
    private func openWhileWaiting(_ reason: CloudWait, local: FileRead, history: StoreSyncHistory?, previous: Data? = nil) {
        cloudWait = reason
        guard let history, let base = previous ?? history.lastVerified(),
              case .readable(_, let bytes) = local,
              bytes == base || history.isPendingLocal(bytes) else { return }
        cloudBaseline = .present(base)
        acceptLocal(local)
    }

    /// The local bytes if they were synced by this account but no record of
    /// that survives. An unreadable record counts as none, so the store fails
    /// closed rather than publishing over a file it cannot rule out.
    private func restoredCopy(_ local: FileRead, history: StoreSyncHistory?) -> Data? {
        guard let history, case .readable(_, let bytes) = local,
              (try? history.hasOwnerWithoutSyncRecord()) != false else { return nil }
        return bytes
    }

    private func acceptLocal(_ local: FileRead) {
        switch local {
        case .readable(let decoded, let bytes): data = decoded; rawDocument = bytes
        case .missing: data = .empty; rawDocument = nil
        case .waiting, .conflicted, .unavailable:
            blockWritesForRecovery()
            return
        }
        loaded = true
        publishWidgetSnapshot()
    }

    /// Rewrites or clears the widget snapshot from in-memory data. Both
    /// enqueue synchronously onto `WidgetBridge`'s serial queue in actor order
    /// so an older write can never overwrite a later reset or clear. Skipped
    /// in sample-data mode or while recovery is pending (for publishes).
    private static let publishToWidget: @Sendable (AppData) -> Void = { data in
        WidgetBridge.update(data: data)
    }

    private static let clearWidget: @Sendable () -> Bool = {
        WidgetBridge.clear()
    }

    func publishWidgetSnapshot() {
        guard let widgetPublisher, !sampleDataMode, !needsRecovery else { return }
        if pendingWidgetClear, !clearWidgetSnapshot() { return }
        widgetPublisher(data)
    }

    @discardableResult
    private func clearWidgetSnapshot() -> Bool {
        guard let widgetClearer else { return true }
        let cleared = widgetClearer()
        pendingWidgetClear = !cleared
        return cleared
    }

    func ensureLoaded(retry: Bool = false) -> Startup {
        if retry && needsRecovery {
            needsRecovery = false
            loaded = false
            cloudBaseline = nil
        }
        _ = load()
        if needsRecovery { return .needsRecovery }
        purgeRemovedGenomeCopies()
        if loaded, let cloudWait { return .usingLocal(cloudWait) }
        return loaded ? .ready(data) : .waitingForCloud
    }

    /// Pull changed iCloud bytes regardless of timestamp and retry marked
    /// edits when the cloud is current. Never initialize an unedited store.
    func reloadIfNeeded() -> Bool {
        if sampleDataMode { return false }
        let changed = reloadDocumentIfNeeded()
        if loaded, !needsRecovery, cloudWait == nil { retryPendingGenomeUpload() }
        guard loaded, !needsRecovery, data.genomeScanRecord != nil else {
            observedGenomeFiles = nil
            return changed
        }
        // The raw file and JSON have independent download schedules. A
        // file-only event must wake a page that was waiting for its DNA.
        let files = genomeFileStates
        let arrived = observedGenomeFiles.map { $0 != files } ?? false
        observedGenomeFiles = files
        return changed || arrived
    }

    private func reloadDocumentIfNeeded() -> Bool {
        // Runs after any sync below, outside its file coordination.
        defer { purgeRemovedGenomeCopies() }
        if needsRecovery {
            // A device without a trusted local session can also benefit from
            // another device repairing the name, or combining the versions of
            // a conflict. Other recovery barriers stay up.
            guard recoveryReason == .missingCloudFile || recoveryReason == .conflictingVersions,
                  let url = iCloudURL else { return false }
            if recoveryReason == .missingCloudFile, case .missing = readStoreFile(url, cloud: true) {
                attemptRenameRepair(at: url)
            }
            guard case .readable = readStoreFile(url, cloud: true) else { return false }
            needsRecovery = false
            loaded = false
        }
        let wasLoaded = loaded
        let previousWait = cloudWait
        _ = load()
        guard !needsRecovery, loaded else { return false }
        guard let cloudURL = iCloudURL else { return !wasLoaded }
        var cloud = readStoreFile(cloudURL, cloud: true)
        if case .missing = cloud, case .present = cloudBaseline {
            enterCloudWait(.missingFile)
            if attemptRenameRepair(at: cloudURL) {
                cloud = readStoreFile(cloudURL, cloud: true)
            }
        }
        switch cloud {
        case .readable(let remote, let bytes):
            // Even an unchanged revision ends a local session. Notify the UI
            // so it can dismiss the notice and resume automatic imports.
            cloudWait = nil
            rememberIfUploaded(bytes, at: cloudURL, history: try? syncHistory())
            if cloudBaseline == .present(bytes) {
                return publishPendingEditIfNeeded(against: bytes) || !wasLoaded || previousWait != nil
            }
            guard reconcileRemote(remote, bytes: bytes) else { return false }
            _ = publishPendingEditIfNeeded(against: bytes)
            return true
        case .missing:
            // Pending edits alone never authorize recreating a vanished file.
            guard cloudBaseline == .missing else {
                return !wasLoaded || previousWait == .updating
            }
            return publishPendingEditIfNeeded(against: nil) || !wasLoaded
        case .waiting:
            if cloudWait != nil { cloudWait = .updating }
            return !wasLoaded || previousWait != cloudWait
        case .conflicted:
            switch settleConflict(at: cloudURL) {
            case .settled: return true
            case .waiting:
                enterCloudWait(.conflict)
                return !wasLoaded || previousWait != cloudWait
            case .blocked: return false
            }
        case .unavailable:
            blockWritesForRecovery()
            return false
        }
    }

    /// A pending edit is a real raw local divergence from the persisted
    /// common ancestor. Publish it once iCloud is current again under the
    /// same coordinated exact-revision check as a direct edit.
    private func publishPendingEditIfNeeded(against baseline: Data?) -> Bool {
        guard let rawDocument, rawDocument != baseline,
              let history = try? syncHistory(), history.isPendingLocal(rawDocument) else { return false }
        if let baseline {
            guard (try? SharedStoreDocument.sameContent(rawDocument, baseline)) == false else { return false }
        }
        return save(data, replacementBackupReason: nil, fromMonitor: true)
    }

    private func acceptsRemote(_ remote: AppData, bytes: Data, against previous: Data) -> Bool {
        guard let earlier = try? JSONDecoder().decode(AppData.self, from: previous),
              SharedStoreDocument.suspiciousContraction(previous: earlier, incoming: remote),
              !SharedStoreDocument.isExplicitReplacement(bytes, of: previous) else { return true }
        blockWritesForRecovery(.unexpectedReduction)
        return false
    }

    private func installRemote(_ candidate: Data, baseline: Data, history: StoreSyncHistory?) throws {
        // Both parents can be valid while the combined hierarchy contains a cycle.
        guard let decoded = try? JSONDecoder().decode(AppData.self, from: candidate) else {
            throw SharedStoreDocument.Conflict()
        }
        if candidate != baseline { try history?.markPendingLocal(candidate) }
        if (try? Data(contentsOf: localURL)) != candidate {
            try candidate.write(to: localURL, options: [.atomic, .completeFileProtection])
        }
        if history?.lastVerified() != baseline { try history?.rememberCloud(baseline) }
        if candidate == baseline { try history?.clearPendingLocal() }
        // A reset from another device can arrive during mutate's first save.
        // A retry must not put the old import back into that replacement.
        if case .present(let previous) = cloudBaseline,
           SharedStoreDocument.isExplicitReplacement(baseline, of: previous) {
            resetGeneration = UUID()
        }
        data = decoded
        rawDocument = candidate
        cloudBaseline = .present(baseline)
        publishWidgetSnapshot()
    }

    private func reconcileRemote(_ remote: AppData, bytes: Data) -> Bool {
        do {
            let history = try syncHistory()
            if let history, try !history.matchesLocalOwner() {
                blockWritesForRecovery(.accountChanged)
                return false
            }
            let base: Data
            switch cloudBaseline {
            case .present(let previous): base = previous
            case .missing: base = try encode(.empty)
            case nil:
                blockWritesForRecovery(.divergentEdits)
                return false
            }
            guard acceptsRemote(remote, bytes: bytes, against: base) else { return false }
            let local = rawDocument ?? base
            let candidate = local == base ? bytes : try SharedStoreDocument.merge(base: base, local: local, cloud: bytes)
            try installRemote(candidate, baseline: bytes, history: history)
            return true
        } catch {
            blockWritesForRecovery(error is SharedStoreDocument.Conflict ? .divergentEdits : .historyUnavailable)
            return false
        }
    }

    private enum ConflictOutcome { case settled, waiting, blocked }
    private struct UnreadableVersion: Error {}

    private struct CloudConflict {
        let current: Data
        let others: [Data]
        let versions: [ConflictVersion]
        let pending: Data?
        let plan: SharedStoreDocument.ConflictPlan
    }

    /// Nil while iCloud is still delivering a version, or still reports a
    /// conflict that was just settled.
    private func inspectConflict(at url: URL, history: StoreSyncHistory) throws -> CloudConflict? {
        let versions = conflictVersions(at: url)
        guard !versions.isEmpty, versions.allSatisfy(\.hasLocalContents) else { return nil }
        guard let current = try? Data(contentsOf: url) else { throw UnreadableVersion() }
        let others = try versions.map { version in
            guard let bytes = try? Data(contentsOf: version.url) else { throw UnreadableVersion() }
            return bytes
        }
        var pending: Data?
        if let bytes = try? Data(contentsOf: localURL), history.isPendingLocal(bytes) { pending = bytes }
        let plan = SharedStoreDocument.conflictPlan(
            current: current, conflicts: others,
            // A pending copy matches when the app stopped between writing the
            // cloud file and recording it.
            written: history.lastVerified().map { [$0] + (pending.map { [$0] } ?? []) } ?? [],
            lastUploaded: history.lastUploaded())
        return CloudConflict(current: current, others: others, versions: versions, pending: pending, plan: plan)
    }

    private func archive(_ conflict: CloudConflict, in history: StoreSyncHistory) throws {
        try history.preserveCandidates([conflict.current] + conflict.others, as: "ArchivedCloudConflict")
    }

    private func blockForConflict(_ error: Error) {
        blockWritesForRecovery(error is SharedStoreDocument.Conflict ? .conflictingVersions
                               : error is UnreadableVersion ? .unreadable : .historyUnavailable)
    }

    /// Combine two devices' edits when this device made the offline one and the
    /// revision they started from is known. Otherwise change nothing.
    private func settleConflict(at cloudURL: URL) -> ConflictOutcome {
        do {
            guard let history = try syncHistory() else { throw SharedStoreDocument.Conflict() }
            guard try history.matchesLocalOwner() else {
                blockWritesForRecovery(.accountChanged)
                return .blocked
            }
            // Don't claim the file for writing on every retry while waiting.
            guard let conflict = try inspectConflict(at: cloudURL, history: history),
                  conflict.plan != .wait else { return .waiting }
            var result: Result<ConflictOutcome, Error> = .success(.waiting)
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: cloudURL, options: [], error: &error) { url in
                result = Result { try combineVersions(at: url, history: history) }
            }
            return try result.get()
        } catch {
            blockForConflict(error)
            return .blocked
        }
    }

    /// Call only inside a coordinated write of the cloud file.
    private func combineVersions(at url: URL, history: StoreSyncHistory) throws -> ConflictOutcome {
        guard try cloudStatus(at: url) == .conflicted,
              let conflict = try inspectConflict(at: url, history: history), conflict.plan != .wait else { return .waiting }
        try archive(conflict, in: history)
        guard case .merge(let base, let own, let other) = conflict.plan,
              let remote = try? JSONDecoder().decode(AppData.self, from: other) else { throw SharedStoreDocument.Conflict() }
        guard acceptsRemote(remote, bytes: other, against: base) else { return .blocked }

        let local: Data?
        switch readStoreFile(localURL) {
        case .readable(_, let bytes): local = bytes
        case .missing: local = nil
        default: throw UnreadableVersion()
        }
        let combined: Data
        do {
            combined = try combine(conflict, base: base, own: own, other: other, verified: history.lastVerified())
        } catch {
            if let pending = conflict.pending { try history.preserveCandidate(pending, as: "ConflictingEdit") }
            throw SharedStoreDocument.Conflict()
        }
        if let local, local != conflict.pending, local != history.lastVerified() {
            try history.preserveCandidate(local, as: "UnpublishedLocalCopy")
        }

        // The same order as a save: a durable local copy first, then the
        // verified cloud bytes. The conflict is resolved only after both.
        guard writePendingLocal(combined, history: history) else {
            return needsRecovery ? .blocked : .waiting
        }
        if combined != conflict.current {
            do {
                try writeCloudData(combined, url)
                guard try Data(contentsOf: url) == combined else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                isICloudReachable = nil
                noteICloudUnavailable()
                return .waiting
            }
        }
        lastPublishedCloudBytes = combined
        try installRemote(combined, baseline: combined, history: history)
        for version in conflict.versions { version.markResolved() }
        cloudWait = nil
        loaded = true
        logger.info("☁️ combined separate edits from two devices")
        return .settled
    }

    private func combine(_ conflict: CloudConflict, base: Data, own: Data, other: Data, verified: Data?) throws -> Data {
        let parents = [conflict.current] + conflict.others
        var combined: Data
        if base == other {
            combined = own
        } else if base == own {
            combined = other
        } else {
            // iCloud shows every device the same current version. Merging in that
            // order gives the same bytes if two devices settle this at once.
            let merged = try SharedStoreDocument.merge(base: base, local: conflict.others[0], cloud: conflict.current)
            combined = try SharedStoreDocument.recordingLineage(
                SharedStoreDocument.withoutReplacementMarker(merged), replacing: parents)
        }
        // Edits queued on this device started from its last verified revision.
        if let pending = conflict.pending, pending != own {
            guard let verified else { throw SharedStoreDocument.Conflict() }
            let merged = try SharedStoreDocument.merge(base: verified, local: pending, cloud: combined)
            combined = try SharedStoreDocument.recordingLineage(
                SharedStoreDocument.withoutReplacementMarker(merged), replacing: parents)
        }
        guard (try? JSONDecoder().decode(AppData.self, from: combined)) != nil else {
            throw SharedStoreDocument.Conflict()
        }
        return combined
    }

    private func encode(_ value: AppData) throws -> Data {
        try SharedStoreDocument.encoded(value)
    }

    @discardableResult
    func save(_ newData: AppData) -> Bool { save(newData, replacementBackupReason: nil) }

    private func save(_ newData: AppData, replacementBackupReason: String?, replacementBytes: Data? = nil,
                      replayOnReconcile: Bool = false, fromMonitor: Bool = false) -> Bool {
        guard newData.goalValidationError == nil, (100...500).contains(newData.profile.levTargetAge) else { return false }
        if sampleDataMode {
            if replacementBackupReason != nil { resetGeneration = UUID() }
            data = newData
            return true
        }

        _ = load()
        guard loaded, !needsRecovery else { return false }
        if cloudWait != nil && replacementBackupReason != nil {
            noteICloudDeferred()
            return false
        }
        if let reason = replacementBackupReason,
           FileManager.default.fileExists(atPath: localURL.path),
           backupCurrentFile(reason: reason) == nil { return false }
        var encoded: Data
        let history: StoreSyncHistory?
        do {
            history = try syncHistory()
            if let history, try !history.matchesLocalOwner() {
                blockWritesForRecovery(.accountChanged)
                return false
            }
            if replacementBackupReason != nil {
                let bytes = try SharedStoreDocument.keepingGenomeRemoval(
                    replacementBytes ?? encode(newData), at: data.genomeDataRemovedAt)
                let parent: Data?
                if case .present(let basis) = cloudBaseline { parent = basis } else { parent = nil }
                encoded = try SharedStoreDocument.explicitReplacement(bytes, predecessor: parent)
            } else if let rawDocument {
                var before = data, after = newData
                // The overlay keeps the raw rows of unchanged metrics, so don't
                // encode and parse the whole health history twice for that.
                if before.healthMetrics == after.healthMetrics {
                    before.healthMetrics = []
                    after.healthMetrics = []
                }
                let (from, to) = (try encode(before), try encode(after))
                encoded = try SharedStoreDocument.applyingNativeChange(from: from, to: to, over: rawDocument)
                // An edit that changes nothing, or undoes a queued one, isn't a
                // new revision. Comparing parses both documents, so skip it for
                // a real change to the synced copy, which can't match.
                if case .present(let base) = cloudBaseline, from == to || rawDocument != base,
                   try SharedStoreDocument.sameContent(encoded, base) {
                    encoded = base
                }
            } else {
                encoded = try encode(newData)
            }
        } catch {
            logger.error("💾 Failed to encode or protect local data; save aborted")
            if error is SharedStoreDocument.Conflict { blockWritesForRecovery(.divergentEdits) }
            return false
        }

        // Re-check and write under the same file coordination claim. A remote
        // write between the mutator's read and this claim must not be replaced
        // by a whole local snapshot, even if the new cloud file decodes cleanly.
        var savedLocally = false
        var savedToCloud = false
        var installedRemote = false
        // The watcher will see our new baseline and suppress the next event.
        // Refresh other screens even when a replacement was refused or the
        // caller retries its mutation against an already-installed revision.
        defer {
            if installedRemote && !fromMonitor && !needsRecovery {
                Task { @MainActor in
                    NotificationCenter.default.post(name: .dataDidSync, object: self)
                }
            }
        }
        let cloudURL = iCloudURL
        if cloudWait != nil {
            // Only a current, reconciled read ends this mode.
            savedLocally = queueWhileWaiting(encoded, history: history)
        } else if let cloudURL {
            if ensureICloudReachable(cloudURL) {
                let coordinator = NSFileCoordinator()
                var error: NSError?
                coordinator.coordinate(writingItemAt: cloudURL, options: [], error: &error) { url in
                    var needsRebase = false
                    var rebasedCloudBytes: Data?
                    let cloud = readStoreFile(url, cloud: true)
                    // Coordination may have waited across an account change.
                    guard let history, storeAccount()?.active == history else {
                        blockWritesForRecovery(.accountChanged)
                        return
                    }
                    switch cloud {
                    case .readable(let remote, let bytes):
                        rememberIfUploaded(bytes, at: url, history: history)
                        needsRebase = cloudBaseline != .present(bytes)
                        if needsRebase {
                            do {
                                let basis: Data
                                switch cloudBaseline {
                                case .present(let prior): basis = prior
                                case .missing: basis = try encode(.empty)
                                case nil: throw SharedStoreDocument.Conflict()
                                }
                                guard acceptsRemote(remote, bytes: bytes, against: basis) else { return }
                                if replacementBackupReason != nil {
                                    installedRemote = reconcileRemote(remote, bytes: bytes)
                                    noteICloudDeferred()
                                    return
                                }
                                if replayOnReconcile {
                                    // `mutate` discards this draft and reruns its
                                    // change on the reconciled data, so the draft
                                    // is not merged: two devices importing Health
                                    // data differ routinely. reconcileRemote still
                                    // blocks on conflicts with edits already saved
                                    // on this device.
                                    installedRemote = reconcileRemote(remote, bytes: bytes)
                                    return
                                }
                                let rebased = try SharedStoreDocument.merge(base: basis, local: encoded, cloud: bytes)
                                encoded = try SharedStoreDocument.withoutReplacementMarker(rebased)
                                rebasedCloudBytes = bytes
                            } catch {
                                do { try history.preserveCandidate(encoded, as: "ConflictingEdit") }
                                catch { blockWritesForRecovery(.historyUnavailable); return }
                                blockWritesForRecovery(.divergentEdits)
                                return
                            }
                        }
                        // Preserve the actual cloud revision as well as the
                        // local file before an explicit replacement.
                        if let reason = replacementBackupReason,
                           !backupCloudBytes(bytes, reason: reason) { return }
                        do {
                            if history.lastVerified() != bytes {
                                try history.rememberCloud(bytes)
                            }
                        } catch {
                            blockWritesForRecovery(.historyUnavailable)
                            return
                        }
                        do {
                            if try needsRebase && SharedStoreDocument.sameContent(encoded, bytes) {
                                encoded = bytes
                            } else if encoded != bytes {
                                encoded = try SharedStoreDocument.recordingLineage(encoded, replacing: [bytes])
                            }
                        } catch {
                            blockWritesForRecovery(.divergentEdits)
                            return
                        }
                    case .missing:
                        if case .present = cloudBaseline {
                            enterCloudWait(.missingFile)
                            if replacementBackupReason == nil {
                                savedLocally = queueWhileWaiting(encoded, history: history)
                            } else {
                                noteICloudDeferred()
                            }
                            return
                        }
                        guard cloudBaseline == .missing,
                              (try? RenamedCloudDocument.siblings(of: url).isEmpty) == true else {
                            blockWritesForRecovery(.missingCloudFile)
                            return
                        }
                    case .waiting:
                        noteICloudDeferred()
                        return
                    case .conflicted:
                        // The caller's draft predates the other version. Queue
                        // it here and let the next reload combine everything.
                        do {
                            if let conflict = try inspectConflict(at: url, history: history), conflict.plan == .review {
                                try archive(conflict, in: history)
                                try history.preserveCandidate(encoded, as: "ConflictingEdit")
                                throw SharedStoreDocument.Conflict()
                            }
                            enterCloudWait(.conflict)
                            if replacementBackupReason == nil {
                                savedLocally = queueWhileWaiting(encoded, history: history)
                            } else {
                                noteICloudDeferred()
                            }
                        } catch {
                            blockForConflict(error)
                        }
                        return
                    case .unavailable:
                        blockWritesForRecovery()
                        return
                    }
                    guard (try? JSONDecoder().decode(AppData.self, from: encoded)) != nil else {
                        blockWritesForRecovery(.divergentEdits)
                        return
                    }
                    if replacementBackupReason == nil {
                        guard writePendingLocal(encoded, history: history) else { return }
                        if let rebasedCloudBytes { cloudBaseline = .present(rebasedCloudBytes) }
                        installedRemote = needsRebase
                        savedLocally = true
                    }
                    do {
                        try writeCloudData(encoded, url)
                        guard try Data(contentsOf: url) == encoded else { throw CocoaError(.fileWriteUnknown) }
                        cloudBaseline = .present(encoded)
                        lastPublishedCloudBytes = encoded
                        savedToCloud = true
                        if replacementBackupReason != nil {
                            // Don't apply a destructive replacement locally
                            // if the cloud write was refused. If the device
                            // copy then fails, the verified cloud is authoritative.
                            if !writeLocal(encoded) { noteICloudUnavailable() }
                            savedLocally = true
                        }
                        do {
                            try history.rememberCloud(encoded)
                            try history.clearPendingLocal()
                        } catch {
                            // The exact preimage was already retained, but
                            // this install should not proceed without a fresh baseline.
                            blockWritesForRecovery(.historyUnavailable)
                        }
                    } catch {
                        isICloudReachable = nil
                        noteICloudUnavailable()
                    }
                }
                if error != nil { noteICloudUnavailable() }
            } else if replacementBackupReason == nil && cloudBaseline != nil {
                // Previously loaded store, now offline. Keep the edit on this
                // device without changing the baseline or attempting a push.
                savedLocally = writePendingLocal(encoded, history: history)
            }
        } else if fixtureURLs != nil || FileManager.default.ubiquityIdentityToken == nil {
            savedLocally = writeSignedOut(encoded, isReplacement: replacementBackupReason != nil)
        } else if replacementBackupReason == nil && cloudBaseline != nil {
            noteICloudUnavailable()
            savedLocally = writePendingLocal(encoded, history: history)
        }
        guard savedLocally else { return false }
        guard let committed = try? JSONDecoder().decode(AppData.self, from: encoded) else {
            blockWritesForRecovery()
            return false
        }
        data = committed
        rawDocument = encoded

        if replacementBackupReason != nil {
            resetGeneration = UUID()
            pruneBackups()
        }
        publishWidgetSnapshot()
        // The UI cannot claim a destructive import/reset completed when
        // only the local side of a configured cloud replacement was saved.
        return replacementBackupReason == nil || cloudURL == nil || savedToCloud
    }

    /// Keep an edit durable across launches without writing to iCloud.
    private func queueWhileWaiting(_ bytes: Data, history: StoreSyncHistory?) -> Bool {
        guard let history, case .present(let base) = cloudBaseline, history.lastVerified() == base else {
            noteICloudDeferred()
            return false
        }
        return writePendingLocal(bytes, history: history)
    }

    private func writePendingLocal(_ bytes: Data, history: StoreSyncHistory?) -> Bool {
        // A failed second edit must not orphan the first, still on disk. The
        // loaded copy can lag behind the disk, so put back the marker itself.
        let previous: Data?
        do { previous = try history?.pendingMarker() } catch {
            // It may still name a queued edit, so don't replace or remove it.
            blockWritesForRecovery(.historyUnavailable)
            return false
        }
        do {
            try history?.markPendingLocal(bytes)
            if writeLocal(bytes) { return true }
            try history?.restorePendingMarker(previous)
            return false
        } catch {
            try? history?.restorePendingMarker(previous)
            blockWritesForRecovery(.historyUnavailable)
            return false
        }
    }

    /// Signed out, queue an ordinary edit for the account that owns this copy,
    /// so its return merges the edit. A reset, import or restore is never
    /// queued, or the merge would carry it into iCloud as deletions.
    private func writeSignedOut(_ bytes: Data, isReplacement: Bool) -> Bool {
        do {
            guard let account = storeAccount(), account.active == nil else {
                blockWritesForRecovery(.accountChanged)
                return false
            }
            let owner = account.owner
            if !isReplacement, let owner, let rawDocument, try owner.canQueueEdit(over: rawDocument) {
                return writePendingLocal(bytes, history: owner)
            }
            guard writeLocal(bytes) else { return false }
            // A marker that survives a failed removal only matches these exact bytes.
            if isReplacement { try? owner?.clearPendingLocal() }
            return true
        } catch {
            blockWritesForRecovery(.historyUnavailable)
            return false
        }
    }

    private func writeLocal(_ bytes: Data) -> Bool {
        do {
            try bytes.write(to: localURL, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            logger.error("💾 Failed to write local data: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private func backupCloudBytes(_ bytes: Data, reason: String) -> Bool {
        do {
            try FileManager.default.createPrivateExcludedDirectory(at: backupsDirectory)
            let path = backupsDirectory.appendingPathComponent("MortalLoom-\(Self.backupStampFormatter.string(from: Date())).\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))-cloud-\(reason).json")
            try bytes.write(to: path, options: [.completeFileProtection, .withoutOverwriting])
            return true
        } catch {
            logger.error("💾 Could not preserve the existing iCloud data before replacement")
            return false
        }
    }

    // Convenience accessors
    func getData() -> AppData { load() }

    /// Atomically read-modify-write the store in a single actor hop.
    ///
    /// Unlike a `getData()` … (await) … `save()` pair — which suspends
    /// between the read and the write, letting a concurrent caller's stale
    /// snapshot clobber this one's changes (issue #28) — the closure here runs
    /// with no suspension point, so the actor serializes whole read-modify-write
    /// cycles. Callers that must `await` external work (e.g. HealthKit fetches)
    /// should do that work FIRST, then apply every resulting change inside a
    /// single `mutate`.
    ///
    /// The closure is a pure change to the supplied copy. If a newer remote
    /// revision arrived, retry once on the reconciled data, never on stale
    /// bytes. The first draft is not merged with that revision, so a form that
    /// must not overwrite a remote edit compares its snapshot in the closure.
    /// A refused commit returns nil, so a caller cannot report success.
    @discardableResult
    func mutate<R: Sendable>(ifGeneration expected: UUID? = nil,
                             _ body: @Sendable (inout AppData) -> (persist: Bool, result: R)) -> R? {
        for _ in 0..<2 {
            if let expected, expected != resetGeneration { return nil }
            var draft = load()
            guard (loaded || sampleDataMode), !needsRecovery else { return nil }
            if let expected, expected != resetGeneration { return nil }
            let baseline = cloudBaseline
            let (persist, result) = body(&draft)
            if !persist || save(draft, replacementBackupReason: nil, replayOnReconcile: true) { return result }
            if cloudBaseline == baseline { return nil }
        }
        noteICloudDeferred()
        return nil
    }

    enum ProfileSaveResult: Sendable, Equatable {
        case saved, conflict, refused
    }

    /// Commit the fields edited since the form opened, keeping any changes that
    /// arrived from HealthKit, Settings or iCloud in the meantime. The optional
    /// onboarding goal and its initial reflection belong to the same transaction.
    func saveProfile(_ draft: HealthProfile, replacing original: HealthProfile,
                     adding goal: Goal? = nil, replacingApex originalApex: Goal? = nil) -> ProfileSaveResult {
        mutate { data -> (persist: Bool, result: ProfileSaveResult) in
            guard var profile = Self.mergeDraft(draft, original: original, current: data.profile) else {
                return (false, .conflict)
            }
            profile.lifestyle.markTyped(from: original.lifestyle, to: draft.lifestyle)
            var changed = profile != data.profile
            if let goal {
                if let originalApex {
                    guard goal.id == originalApex.id, data.goals.activeApex?.id == originalApex.id,
                          let index = data.goals.firstIndex(where: { $0.id == goal.id }),
                          let merged = Self.mergeDraft(goal, original: originalApex, current: data.goals[index]) else {
                        return (false, .conflict)
                    }
                    changed = changed || merged != data.goals[index]
                    data.goals[index] = merged
                } else {
                    guard data.goals.activeApex == nil else { return (false, .conflict) }
                    data.goals.append(goal)
                    changed = true
                }
            }
            data.profile = profile
            return (changed, .saved)
        } ?? .refused
    }

    private static func mergeDraft<T: Codable & Equatable>(_ draft: T, original: T, current: T) -> T? {
        if current == original { return draft }
        guard let merged = try? SharedStoreDocument.merge(
            base: SharedStoreDocument.encoded(original),
            local: SharedStoreDocument.encoded(draft),
            cloud: SharedStoreDocument.encoded(current)
        ) else { return nil }
        return try? JSONDecoder().decode(T.self, from: merged)
    }

    @discardableResult
    func updateCountdownMode(_ mode: CountdownMode) -> Bool {
        var d = load()
        d.profile.countdownMode = mode
        return save(d)
    }

    @discardableResult
    func addAlcoholDrink(_ drink: AlcoholDrink) -> Bool {
        var d = load()
        d.alcoholDrinks.append(drink)
        return save(d)
    }

    /// One quick-add tap. The count is read and raised in a single actor hop, so
    /// a second tap made before the screen refreshes is not lost.
    @discardableResult
    func logAlcoholPreset(_ preset: AlcoholPreset, date: String) -> Bool {
        mutate { data in
            if let index = data.alcoholDrinks.firstIndex(where: {
                $0.name == preset.name && $0.oz == preset.oz && $0.abv == preset.abv && $0.date == date
            }) {
                data.alcoholDrinks[index].count += 1
            } else {
                data.alcoholDrinks.append(AlcoholDrink(name: preset.name, oz: preset.oz, abv: preset.abv, date: date))
            }
            return (true, true)
        } ?? false
    }

    @discardableResult
    func removeAlcoholDrink(id: UUID) -> Bool {
        var d = load()
        d.alcoholDrinks.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateAlcoholDrink(_ drink: AlcoholDrink, replacing original: AlcoholDrink) -> Bool {
        updateRecord(\.alcoholDrinks, drink, replacing: original)
    }

    @discardableResult
    func setAlcoholPresets(_ presets: [AlcoholPreset]) -> Bool {
        var d = load()
        d.alcoholPresets = presets
        return save(d)
    }

    @discardableResult
    func addNicotineEntry(_ entry: NicotineEntry) -> Bool {
        var d = load()
        d.nicotineEntries.append(entry)
        return save(d)
    }

    /// One quick-add tap; see `logAlcoholPreset(_:date:)`.
    @discardableResult
    func logNicotinePreset(_ preset: NicotinePreset, date: String) -> Bool {
        mutate { data in
            if let index = data.nicotineEntries.firstIndex(where: {
                $0.product == preset.name && $0.mgPerUnit == preset.mgPerUnit && $0.date == date
            }) {
                data.nicotineEntries[index].count += 1
            } else {
                data.nicotineEntries.append(NicotineEntry(product: preset.name, mgPerUnit: preset.mgPerUnit, date: date))
            }
            return (true, true)
        } ?? false
    }

    @discardableResult
    func removeNicotineEntry(id: UUID) -> Bool {
        var d = load()
        d.nicotineEntries.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateNicotineEntry(_ entry: NicotineEntry, replacing original: NicotineEntry) -> Bool {
        updateRecord(\.nicotineEntries, entry, replacing: original)
    }

    @discardableResult
    func setNicotinePresets(_ presets: [NicotinePreset]) -> Bool {
        var d = load()
        d.nicotinePresets = presets
        return save(d)
    }

    @discardableResult
    func addSaunaSession(_ session: SaunaSession) -> Bool {
        var d = load()
        d.saunaSessions.append(session)
        return save(d)
    }

    @discardableResult
    func removeSaunaSession(id: UUID) -> Bool {
        var d = load()
        d.saunaSessions.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateSaunaSession(_ session: SaunaSession, replacing original: SaunaSession) -> Bool {
        updateRecord(\.saunaSessions, session, replacing: original)
    }

    @discardableResult
    func setSaunaPresets(_ presets: [SaunaPreset]) -> Bool {
        var d = load()
        d.saunaPresets = presets
        return save(d)
    }

    @discardableResult
    func addBloodTest(_ test: BloodTest) -> Bool {
        var d = load()
        d.bloodTests.append(test)
        return save(d)
    }

    @discardableResult
    func removeBloodTest(id: UUID) -> Bool {
        var d = load()
        d.bloodTests.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateBloodTest(_ test: BloodTest, replacing original: BloodTest) -> Bool {
        updateRecord(\.bloodTests, test, replacing: original)
    }

    @discardableResult
    func addBloodDonation(_ donation: BloodDonation) -> Bool {
        var d = load()
        d.bloodDonations.append(donation)
        return save(d)
    }

    @discardableResult
    func removeBloodDonation(id: UUID) -> Bool {
        var d = load()
        d.bloodDonations.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateBloodDonation(_ donation: BloodDonation, replacing original: BloodDonation) -> Bool {
        updateRecord(\.bloodDonations, donation, replacing: original)
    }

    @discardableResult
    func addEyeExam(_ exam: EyeExam) -> Bool {
        var d = load()
        d.eyeExams.append(exam)
        return save(d)
    }

    @discardableResult
    func removeEyeExam(id: UUID) -> Bool {
        var d = load()
        d.eyeExams.removeAll { $0.id == id }
        return save(d)
    }

    @discardableResult
    func updateEyeExam(_ exam: EyeExam, replacing original: EyeExam) -> Bool {
        updateRecord(\.eyeExams, exam, replacing: original)
    }

    @discardableResult
    func addBodyEntry(_ entry: BodyEntry) -> Bool {
        var d = load()
        d.bodyEntries.append(entry)
        return save(d)
    }

    @discardableResult
    func removeBodyEntry(id: UUID, manualOnly: Bool = false) -> Bool {
        mutate { data -> (persist: Bool, result: Bool) in
            var changed = false
            for index in data.bodyEntries.indices.reversed() where data.bodyEntries[index].id == id {
                if manualOnly {
                    if data.bodyEntries[index].weightFromHealthKit != true,
                       data.bodyEntries[index].weightLbs != nil || data.bodyEntries[index].weightFromHealthKit != nil {
                        data.bodyEntries[index].weightLbs = nil
                        data.bodyEntries[index].weightFromHealthKit = nil
                        changed = true
                    }
                    if data.bodyEntries[index].bodyFatFromHealthKit != true,
                       data.bodyEntries[index].bodyFatPct != nil || data.bodyEntries[index].bodyFatFromHealthKit != nil {
                        data.bodyEntries[index].bodyFatPct = nil
                        data.bodyEntries[index].bodyFatFromHealthKit = nil
                        changed = true
                    }
                    if data.bodyEntries[index].weightLbs == nil && data.bodyEntries[index].bodyFatPct == nil {
                        data.bodyEntries.remove(at: index)
                        changed = true
                    }
                } else {
                    data.bodyEntries.remove(at: index)
                    changed = true
                }
            }
            return (changed, true)
        } ?? false
    }

    @discardableResult
    func addEpigeneticTest(_ test: EpigeneticTest) -> Bool {
        var d = load()
        d.epigeneticTests.append(test)
        return save(d)
    }

    @discardableResult
    func removeEpigeneticTest(id: UUID) -> Bool {
        var d = load()
        d.epigeneticTests.removeAll { $0.id == id }
        return save(d)
    }

    /// Upsert a health metric entry — merges fields into existing entry for the same date.
    @discardableResult
    func upsertHealthMetric(_ entry: HealthMetricEntry) -> Bool {
        var d = load()
        if let idx = d.healthMetrics.firstIndex(where: { $0.date == entry.date }) {
            d.healthMetrics[idx].mergeFields(from: entry)
        } else {
            d.healthMetrics.append(entry)
        }
        return save(d)
    }

    /// Bulk upsert health metrics (used by HealthKitSync).
    @discardableResult
    func upsertHealthMetrics(_ entries: [HealthMetricEntry]) -> Bool {
        guard !entries.isEmpty else { return true }
        var d = load()
        _ = d.upsertHealthMetrics(entries)
        return save(d)
    }

    @discardableResult
    func addBloodPressureReading(_ reading: BloodPressureReading) -> Bool {
        mutate { data -> (persist: Bool, result: Bool) in
            data.bloodPressureReadings.append(reading)
            return (true, true)
        } ?? false
    }

    @discardableResult
    func removeBloodPressureReading(id: UUID) -> Bool {
        mutate { data -> (persist: Bool, result: Bool) in
            let count = data.bloodPressureReadings.count
            data.bloodPressureReadings.removeAll { $0.id == id }
            return (data.bloodPressureReadings.count != count, true)
        } ?? false
    }

    // MARK: - Goals

    @discardableResult
    func addGoal(_ goal: Goal) -> Bool {
        var d = load()
        d.goals.append(goal)
        return save(d)
    }

    /// Apply the draft to the snapshot the form actually showed, not the
    /// actor's newest baseline. A watcher can have accepted an iCloud edit
    /// while the form still has the old goal.
    @discardableResult
    func updateGoal(_ goal: Goal, replacing original: Goal) -> Bool {
        updateRecord(\.goals, goal, replacing: original)
    }

    /// `updateGoal(_:replacing:)` for several goals in one write. Each draft is
    /// merged against the entry in `originals` with its id; if any goal can't
    /// be merged, none are saved.
    @discardableResult
    func updateGoals(_ goals: [Goal], replacing originals: [Goal]) -> Bool {
        var d = load()
        for goal in goals {
            guard let original = originals.first(where: { $0.id == goal.id }),
                  Self.applyDraft(goal, replacing: original, to: &d[keyPath: \.goals]) else {
                noteICloudDeferred()
                return false
            }
        }
        return save(d)
    }

    /// Shared three-way record update for edit forms. `original` is the value
    /// the form was opened with. A record deleted remotely is not resurrected,
    /// and fields/child rows changed remotely since `original` survive the save.
    @discardableResult
    private func updateRecord<T: Codable & Equatable & Identifiable>(
        _ keyPath: WritableKeyPath<AppData, [T]>,
        _ draft: T,
        replacing original: T
    ) -> Bool where T.ID == UUID {
        var d = load()
        guard Self.applyDraft(draft, replacing: original, to: &d[keyPath: keyPath]) else {
            noteICloudDeferred()
            return false
        }
        return save(d)
    }

    /// Three-way merge of `draft` into `records`. Leaves `records` untouched and
    /// returns `false` when the record is gone or the edits diverge.
    private static func applyDraft<T: Codable & Equatable & Identifiable>(
        _ draft: T,
        replacing original: T,
        to records: inout [T]
    ) -> Bool where T.ID == UUID {
        guard original.id == draft.id,
              let idx = records.firstIndex(where: { $0.id == draft.id }),
              let merged = mergeDraft(draft, original: original, current: records[idx]) else { return false }
        records[idx] = merged
        return true
    }

    /// `removalMarker` is `genomeDataRemovedAt` as it was when the scanned
    /// genome was read. A scan outliving a deletion is refused: task
    /// cancellation alone cannot stop a save that is already queued.
    /// `onlyIfResultsChanged` is for rescans of an unchanged genome file:
    /// nothing is written (and `true` returned) when the findings match. Matching
    /// findings from newer rules save the revision but keep the scan's date.
    @discardableResult
    func saveGenomeScanRecord(_ record: GenomeScanRecord, removalMarker: Int?,
                              replacing expected: GenomeScanRecord? = nil,
                              source: GenomeSource? = nil,
                              onlyIfResultsChanged: Bool = false) -> Bool {
        if let source, source != genomeSource() { return false }
        let original = load().genomeScanRecord
        if let expected, expected != original { return false }
        // Recheck on the reconciled revision too. A rescan must never win
        // over a different import merely because it finished more recently.
        return mutate { d in
            guard d.genomeDataRemovedAt == removalMarker,
                  d.genomeScanRecord == original else { return (false, false) }
            var updated = record
            updated.importID = original?.importID
            if onlyIfResultsChanged, let saved = original, saved.scannedAt != GenomeScanRecord.awaitingRescan {
                if saved.hasSameResults(as: record) {
                    if (saved.rulesRevision ?? 0) >= (record.rulesRevision ?? 0) { return (false, true) }
                    updated.scannedAt = saved.scannedAt
                } else if source != nil {
                    // Recounting the same file does not make it a new import.
                    guard (saved.rulesRevision ?? 0) < (record.rulesRevision ?? 0) else { return (false, false) }
                    updated.scannedAt = saved.scannedAt
                }
            }
            d.genomeScanRecord = updated
            return (true, true)
        } ?? false
    }

    @discardableResult
    func removeGoal(id: UUID) -> Bool {
        var d = load()
        d.goals.removeAll { $0.id == id }
        for (key, var state) in d.genomeActionStates where state.linkedGoalId == id {
            state.linkedGoalId = nil
            if state.status == .inProgress && state.linkedHabitId == nil {
                state.status = .pending
                state.updatedAt = DateFormatting.todayString()
            }
            d.genomeActionStates[key] = state
        }
        return save(d)
    }

    // MARK: - Habits

    @discardableResult
    func addHabit(_ habit: Habit) -> Bool {
        var d = load()
        d.habits.append(habit)
        return save(d)
    }

    @discardableResult
    func updateHabit(_ habit: Habit, replacing original: Habit) -> Bool {
        updateRecord(\.habits, habit, replacing: original)
    }

    @discardableResult
    func removeHabit(id: UUID) -> Bool {
        var d = load()
        d.habits.removeAll { $0.id == id }
        for (key, var state) in d.genomeActionStates where state.linkedHabitId == id {
            state.linkedHabitId = nil
            if state.status == .inProgress && state.linkedGoalId == nil {
                state.status = .pending
                state.updatedAt = DateFormatting.todayString()
            }
            d.genomeActionStates[key] = state
        }
        return save(d)
    }

    /// Append a completion to a habit. If the habit doesn't exist, this is a no-op.
    @discardableResult
    func logHabitCompletion(habitId: UUID, completion: HabitCompletion) -> Bool {
        var d = load()
        guard let idx = d.habits.firstIndex(where: { $0.id == habitId }) else { return false }
        d.habits[idx].completions.append(completion)
        return save(d)
    }

    /// Remove a single completion by id from a habit. Used for undo.
    @discardableResult
    func removeHabitCompletion(habitId: UUID, completionId: UUID) -> Bool {
        var d = load()
        guard let idx = d.habits.firstIndex(where: { $0.id == habitId }) else { return false }
        d.habits[idx].completions.removeAll { $0.id == completionId }
        return save(d)
    }

    // MARK: - Genome Action State

    /// Set or update the state for a single genome action. The key combines
    /// the finding's rsid (or pseudo-rsid for ClinVar/APOE) with the action ID.
    @discardableResult
    func setGenomeActionStatus(
        rsid: String,
        actionId: String,
        status: GenomeActionStatus,
        linkedHabitId: UUID? = nil,
        linkedGoalId: UUID? = nil,
        linkedVisitNoteId: UUID? = nil,
        note: String? = nil
    ) -> Bool {
        var d = load()
        let key = GenomeActionState.key(rsid: rsid, actionId: actionId)
        let existing = d.genomeActionStates[key]
        d.genomeActionStates[key] = GenomeActionState(
            key: key,
            status: status,
            updatedAt: DateFormatting.todayString(),
            note: note ?? existing?.note,
            linkedGoalId: linkedGoalId ?? existing?.linkedGoalId,
            linkedHabitId: linkedHabitId ?? existing?.linkedHabitId,
            linkedVisitNoteId: linkedVisitNoteId ?? existing?.linkedVisitNoteId
        )
        return save(d)
    }

    /// Restore a snoozed or dismissed genome finding back to active priorities
    /// in a single save. Removes the finding-level sentinel entry first, then
    /// resets only legacy per-action states that would still hide the finding
    /// (unexpired `.snoozed` actions, or `.dismissed` actions when every
    /// matched action is dismissed).
    @discardableResult
    func restoreGenomeFinding(rsid: String, actionIds: [String], now: Date = Date()) -> Bool {
        var d = load()
        let sentinelKey = GenomeActionState.sentinelKey(for: rsid)
        d.genomeActionStates.removeValue(forKey: sentinelKey)

        let today = DateFormatting.dateString(now)
        let resetAllDismissed = !actionIds.isEmpty && actionIds.allSatisfy { actionId in
            let key = GenomeActionState.key(rsid: rsid, actionId: actionId)
            return d.genomeActionStates[key]?.status == .dismissed
        }

        for actionId in actionIds {
            let key = GenomeActionState.key(rsid: rsid, actionId: actionId)
            guard let existing = d.genomeActionStates[key] else { continue }
            let isUnexpiredSnooze = existing.status == .snoozed
                && DateFormatting.daysSince(existing.updatedAt, now: now) < GenomePriorityEngine.snoozeDays
            guard isUnexpiredSnooze || (resetAllDismissed && existing.status == .dismissed) else { continue }
            d.genomeActionStates[key] = GenomeActionState(
                key: key,
                status: .pending,
                updatedAt: today,
                note: existing.note,
                linkedGoalId: existing.linkedGoalId,
                linkedHabitId: existing.linkedHabitId,
                linkedVisitNoteId: existing.linkedVisitNoteId
            )
        }
        return save(d)
    }

    /// Add a doctor visit note. When `autoDiscussPending` is true (the default,
    /// used by the detail sheet's quick "add note" form), any pending actions on
    /// the same finding are flipped to `discussed` and stamped with
    /// `linkedVisitNoteId` so the genome detail view can navigate from the action
    /// back to the conversation. Visit Mode passes `false`: it has an explicit
    /// per-action checklist, so the checkbox toggles — not the act of saving a
    /// note — are the source of truth for what was discussed, and a deliberately
    /// unchecked (pending) action must not be auto-completed.
    @discardableResult
    func addVisitNote(
        _ note: VisitNote, actionIds: [String] = [], autoDiscussPending: Bool = true
    ) -> Bool {
        var d = load()
        d.genomeVisitNotes.append(note)
        if autoDiscussPending {
            let prefix = "\(note.findingKey):"
            let sentinelKey = GenomeActionState.sentinelKey(for: note.findingKey)
            let actionKeys = actionIds.map { GenomeActionState.key(rsid: note.findingKey, actionId: $0) }
            let storedKeys = d.genomeActionStates.keys.filter { $0.hasPrefix(prefix) }
            for key in Set(actionKeys).union(storedKeys) where key != sentinelKey {
                var state = d.genomeActionStates[key] ?? GenomeActionState(key: key)
                guard state.status == .pending else { continue }
                state.status = .discussed
                state.updatedAt = DateFormatting.todayString()
                state.linkedVisitNoteId = note.id
                d.genomeActionStates[key] = state
            }
        }
        return save(d)
    }

    /// Replace an existing visit note (same `id`).
    @discardableResult
    func updateVisitNote(_ note: VisitNote, replacing original: VisitNote) -> Bool {
        updateRecord(\.genomeVisitNotes, note, replacing: original)
    }

    @discardableResult
    func removeVisitNote(id: UUID) -> Bool {
        var d = load()
        d.genomeVisitNotes.removeAll { $0.id == id }
        for (key, state) in d.genomeActionStates where state.linkedVisitNoteId == id {
            d.genomeActionStates[key]?.linkedVisitNoteId = nil
        }
        return save(d)
    }

    // MARK: - Genome File

    enum GenomeWrite: Sendable, Equatable {
        /// `failed`: no copy could be written. `superseded`: genome data was
        /// deleted after this import started, so nothing was written.
        case saved, failed, superseded
    }

    /// The first line travels with the DNA, even when iCloud renames a copy.
    /// Zero explicitly records an import before any known deletion. Only
    /// headerless files from older versions need the modification-date rule.
    private struct GenomeHeader {
        static let prefix = Data("# MortalLoom genomeDataRemovedAt=".utf8)
        static let importPrefix = Data("# MortalLoom genomeImportID=".utf8)
        static let maxLength = prefix.count + 21 + importPrefix.count + 37
        let marker: Int?
        let importID: UUID?
        let length: Int

        static func encode(_ content: String, marker: Int?, importID: UUID) -> Data {
            var bytes = prefix
            bytes.append(contentsOf: "\(marker ?? 0)\n".utf8)
            bytes.append(importPrefix)
            bytes.append(contentsOf: "\(importID.uuidString)\n".utf8)
            bytes.append(contentsOf: content.utf8)
            return bytes
        }

        init?(_ bytes: Data) {
            guard bytes.starts(with: Self.prefix) else {
                marker = nil
                importID = nil
                length = 0
                return
            }
            let field = bytes.prefix(Self.maxLength).dropFirst(Self.prefix.count)
            guard let end = field.firstIndex(of: 10),
                  let value = Int(String(decoding: field[..<end], as: UTF8.self)),
                  value < AppData.genomeRemovalMarkerLimit else { return nil }
            marker = value
            let rest = bytes.prefix(Self.maxLength).dropFirst(end + 1)
            if rest.starts(with: Self.importPrefix) {
                let id = rest.dropFirst(Self.importPrefix.count)
                guard let newline = id.firstIndex(of: 10),
                      let uuid = UUID(uuidString: String(decoding: id[..<newline], as: UTF8.self)) else { return nil }
                importID = uuid
                length = newline + 1
            } else {
                importID = nil
                length = end + 1
            }
        }

        func isRemoved(at url: URL, by removedAt: Int?) -> Bool {
            guard let removedAt else { return false }
            if let marker { return marker < removedAt }
            guard let date = FileManager.default.modificationDate(at: url) else { return true }
            return DataStore.genomeMarker(for: date) <= removedAt
        }

        /// A purge should never load a multi-megabyte genome into memory.
        static func read(at url: URL) -> Self? {
            guard RenamedCloudDocument.isRegularFile(url),
                  let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            guard let bytes = try? (file.read(upToCount: maxLength) ?? Data()) else { return nil }
            return Self(bytes)
        }
    }

    private var canAccessGenomeFiles: Bool {
        guard loaded, !needsRecovery, let account = storeAccount() else { return false }
        return iCloudURL == nil || account.active != nil
    }

    /// Snapshot for both file reads and scans. Comparing just the deletion
    /// marker misses ordinary replacements and changes of account.
    struct GenomeSource: Equatable, Sendable {
        let revision: Int
        let removedAt: Int?
        let record: GenomeScanRecord?
    }

    func genomeSource() -> GenomeSource? {
        let current = sampleDataMode ? data : load()
        guard sampleDataMode || canAccessGenomeFiles else { return nil }
        return GenomeSource(revision: genomeRevision, removedAt: current.genomeDataRemovedAt,
                            record: current.genomeScanRecord)
    }

    func genomePageState() -> (AppData, GenomeSource?, Bool) {
        let source = genomeSource()
        return (data, source, hasGenomeFile())
    }

    /// Stage the new bytes before replacing a working scan. Publish only if
    /// the same account, removal marker and original scan still own the slot.
    @discardableResult
    func saveGenomeFile(_ content: String, removalMarker: Int?, source: GenomeSource? = nil,
                        scan: GenomeScanRecord? = nil, importID: UUID = UUID()) -> GenomeWrite {
        guard let initial = genomeSource() else { return .failed }
        guard initial.removedAt == removalMarker, source == nil || initial == source else { return .superseded }
        var updated = scan ?? GenomeScanRecord(scannedAt: GenomeScanRecord.awaitingRescan,
                                               apoeHaplotype: nil, apoeStatus: nil, categoryRisks: [:])
        updated.importID = importID
        let record = updated
        if sampleDataMode {
            invalidateGenomeRead()
            sampleGenome = content
            data.genomeScanRecord = record
            return .saved
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: localGenomeURL.path) {
            guard RenamedCloudDocument.isRegularFile(localGenomeURL),
                  fm.isWritableFile(atPath: localGenomeURL.path) else { return .failed }
        }
        let bytes = GenomeHeader.encode(content, marker: removalMarker, importID: importID)
        let staged = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItemIfPresent(at: staged) }
        guard (try? bytes.write(to: staged, options: [.withoutOverwriting, .completeFileProtection])) != nil
        else { return .failed }
        let result = mutate { d -> (persist: Bool, result: GenomeWrite) in
            guard d.genomeDataRemovedAt == removalMarker, d.genomeScanRecord == initial.record
            else { return (false, .superseded) }
            d.genomeScanRecord = record
            return (true, .saved)
        }
        guard result == .saved else { return result ?? .failed }
        guard canAccessGenomeFiles, data.genomeDataRemovedAt == removalMarker,
              data.genomeScanRecord?.importID == importID else { return .superseded }
        invalidateGenomeRead()
        let localSaved = rename(staged.path, localGenomeURL.path) == 0
        if !localSaved { logger.error("🧬 Failed to write local genome file") }
        if localSaved, expectsCloudGenome {
            do {
                try Data(importID.uuidString.utf8).write(to: pendingGenomeURL, options: [.atomic, .completeFileProtection])
            } catch { noteICloudUnavailable() }
        }
        let cloudSaved = publishGenome(bytes, importID: importID)
        return localSaved || cloudSaved ? .saved : .failed
    }

    /// An import may have been saved during a local session. Wait until
    /// the corresponding document is actually published, even after relaunch.
    private func retryPendingGenomeUpload() {
        guard FileManager.default.fileExists(atPath: pendingGenomeURL.path),
              let queued = try? String(contentsOf: pendingGenomeURL, encoding: .utf8),
              canAccessGenomeFiles else { return }
        guard let importID = data.genomeScanRecord?.importID, queued == importID.uuidString else {
            try? FileManager.default.removeItemIfPresent(at: pendingGenomeURL)
            return
        }
        guard let rawDocument, cloudBaseline == .present(rawDocument),
              RenamedCloudDocument.isRegularFile(localGenomeURL),
              let bytes = try? Data(contentsOf: localGenomeURL, options: .mappedIfSafe),
              let header = GenomeHeader(bytes), header.importID == importID,
              header.marker == (data.genomeDataRemovedAt ?? 0) else { return }
        _ = publishGenome(bytes, importID: importID)
    }

    private func publishGenome(_ bytes: Data, importID: UUID) -> Bool {
        guard let account = storeAccount(), account.active != nil, let cloudURL = iCloudGenomeURL,
              let document = iCloudURL, cloudWait == nil, ensureICloudReachable(cloudURL) else { return false }
        var cloudSaved = false
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: document, options: .withoutChanges,
                                       writingItemAt: cloudURL, options: [], error: &error) { json, target in
            guard case .readable(let current, _) = readStoreFile(json, cloud: true),
                  storeAccount() == account, current.genomeDataRemovedAt == data.genomeDataRemovedAt,
                  current.genomeScanRecord?.importID == importID else { return }
            cloudSaved = (try? bytes.write(to: target, options: [.atomic, .completeFileProtectionUnlessOpen])) != nil
        }
        guard error == nil, cloudSaved else {
            noteICloudUnavailable()
            return false
        }
        try? FileManager.default.removeItemIfPresent(at: pendingGenomeURL)
        return true
    }

    /// Choose between surviving imports only. A failed deletion can leave
    /// the stale file looking newer than the valid one on the other volume.
    private static func readGenome(local: URL, cloud: URL?, source: GenomeSource,
                                   read: (URL) -> Data?) -> String? {
        func content(at url: URL) -> String? {
            guard RenamedCloudDocument.isRegularFile(url),
                  let bytes = read(url), let header = GenomeHeader(bytes),
                  header.importID == source.record?.importID,
                  !header.isRemoved(at: url, by: source.removedAt) else { return nil }
            return String(data: bytes.dropFirst(header.length), encoding: .utf8)
        }

        let fm = FileManager.default
        guard let cloud else { return content(at: local) }
        // With an untagged synced scan the local file cannot establish
        // ownership. Wait for the cloud copy instead of guessing by date.
        let legacyScan = source.record != nil && source.record?.importID == nil
        if requestGenomeDownloadIfNeeded(cloud) { return legacyScan ? nil : content(at: local) }
        let localFirst = !legacyScan && fm.newerOf(cloud: cloud, local: local) == local
        if localFirst, let current = content(at: local) { return current }
        guard fm.fileExists(atPath: cloud.path) else { return nil }
        var error: NSError?
        var result: String?
        NSFileCoordinator().coordinate(readingItemAt: cloud, options: .withoutChanges, error: &error) {
            result = content(at: $0)
        }
        if error == nil, let result { return result }
        return localFirst || legacyScan ? nil : content(at: local)
    }

    /// What a genome scan kept in memory depends on.
    struct GenomeScanStamp: Equatable, Sendable {
        let scannedAt: Date
        /// Moves when this store writes or deletes the file, or changes account.
        let revision: Int
        /// Moves when any device removes the genome data.
        let removedAt: Int?
        /// Another device's file can arrive after its scan record.
        let files: [String]
        var importID: UUID?
    }

    private var genomeFileStates: [String] {
        [localGenomeURL, iCloudGenomeURL].compactMap { $0.map(Self.fileState) }
    }

    /// Nil unless the store holds the scan made at `scannedAt` and this account
    /// may read its genome file.
    func genomeScanStamp(for scannedAt: Date) -> GenomeScanStamp? {
        let current = load()
        guard current.genomeScanRecord?.scannedAt == scannedAt,
              sampleDataMode || canAccessGenomeFiles else { return nil }
        let files = genomeFileStates
        if observedGenomeFiles == nil { observedGenomeFiles = files }
        return GenomeScanStamp(scannedAt: scannedAt, revision: genomeRevision,
                               removedAt: current.genomeDataRemovedAt, files: files,
                               importID: current.genomeScanRecord?.importID)
    }

    /// Read from the file's metadata, without opening or downloading it.
    private static func fileState(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [
            .contentModificationDateKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey])
        return "\(values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0) "
            + "\(values?.fileSize ?? 0) \(values?.ubiquitousItemDownloadingStatus?.rawValue ?? "")"
    }

    /// iCloud can stall a synchronous read even when it reports the file as
    /// current. Share one read and leave the store free to sync, edit and export.
    func loadGenomeFile() async -> String? {
        if sampleDataMode { return sampleGenome }
        guard !Task.isCancelled else { return nil }
        guard let source = genomeSource() else { return nil }
        purgeRemovedGenomeCopies()
        if observedGenomeFiles == nil { observedGenomeFiles = genomeFileStates }
        let read: Task<String?, Never>
        // Never join a read from a different import or before a deletion.
        if let genomeRead, genomeReadSource == source {
            read = genomeRead
        } else {
            let local = localGenomeURL
            let cloud = iCloudGenomeURL
            read = Task { [readGenomeData] in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        let content = Self.readGenome(local: local, cloud: cloud, source: source,
                                                      read: readGenomeData)
                        continuation.resume(returning: content)
                    }
                }
            }
            genomeRead = read
            genomeReadSource = source
        }
        let content = await read.value
        if genomeRead == read { genomeRead = nil }
        guard !Task.isCancelled, genomeSource() == source else { return nil }
        return content
    }

    /// Check the revision for every waiter, including those that resume after
    /// the first waiter has already cleared the shared task.
    private func invalidateGenomeRead() {
        genomeRevision += 1
        genomeRead = nil
        genomeReadSource = nil
        observedGenomeFiles = nil
    }

    private static func genomeCopies(beside main: URL) throws -> [URL] {
        try [main] + RenamedCloudDocument.siblings(of: main, includingPlaceholders: true)
    }

    /// The Remove control must remain available when an earlier deletion
    /// cannot be verified because the signed-in container is unavailable.
    func hasGenomeFile() -> Bool {
        if sampleDataMode { return sampleGenome != nil }
        _ = load()
        guard canAccessGenomeFiles else { return false }
        purgeRemovedGenomeCopies()
        let pending = data.genomeDataRemovedAt != nil
        let cloud = iCloudGenomeURL
        for main in [localGenomeURL, cloud].compactMap({ $0 }) {
            guard let copies = try? Self.genomeCopies(beside: main) else {
                if pending { return true }
                continue
            }
            if copies.contains(where: { url in
                [url, Self.iCloudPlaceholder(for: url)].contains { FileManager.default.fileExists(atPath: $0.path) }
            }) { return true }
        }
        return pending && cloud == nil && expectsCloudGenome
    }

    private var expectsCloudGenome: Bool {
        if let fixtureURLs { return fixtureURLs.cloud != nil }
        return FileManager.default.ubiquityIdentityToken != nil
    }

    /// Attempt every copy even if one fails. Failure to enumerate conflicts
    /// also means we cannot report a complete deletion.
    @discardableResult
    func deleteGenomeFile() -> Bool {
        if sampleDataMode { sampleGenome = nil; return true }
        guard canAccessGenomeFiles else { return false }
        invalidateGenomeRead()
        try? FileManager.default.removeItemIfPresent(at: pendingGenomeURL)
        var success = true
        func copies(_ url: URL) -> [URL] {
            guard let copies = try? Self.genomeCopies(beside: url) else {
                success = false
                return [url]
            }
            return copies
        }
        for url in copies(localGenomeURL) {
            if !removeGenomeItem(at: url) { success = false }
        }
        guard let cloud = iCloudGenomeURL else { return success && !expectsCloudGenome }
        guard ensureICloudReachable(cloud) else { return false }
        for url in copies(cloud) {
            if !removeCloudGenomeCopy(url, removedAt: data.genomeDataRemovedAt, deletePlaceholder: true) {
                success = false
            }
        }
        return success
    }

    enum GenomeRemoval: Sendable, Equatable {
        /// `refused`: the store could not be saved, so nothing was deleted.
        /// `fileRemains`: results are cleared, but a raw file survived.
        case removed, refused, fileRemains
    }

    /// Delete the raw genome file and its scan results. Visit notes and action
    /// progress are the user's own records and are kept.
    func clearGenomeData() -> GenomeRemoval {
        var d = load()
        d.genomeScanRecord = nil
        d.genomeDataRemovedAt = nextGenomeRemovalMarker()
        guard save(d) else { return .refused }
        return deleteGenomeFile() ? .removed : .fileRemains
    }

    /// Advance past the last observed deletion even if our clock is behind.
    /// Only a future-dated legacy file needs to extend the timestamp. Letting
    /// tagged files do that could exhaust the marker range with one bad clock.
    private func nextGenomeRemovalMarker() -> Int {
        let previous = data.genomeDataRemovedAt ?? 0
        var next = max(previous + 1, Self.genomeMarker(for: Date()))
        guard !sampleDataMode, canAccessGenomeFiles else { return min(next, AppData.genomeRemovalMarkerLimit - 1) }
        for main in [localGenomeURL, iCloudGenomeURL].compactMap({ $0 }) {
            for url in (try? Self.genomeCopies(beside: main)) ?? [main] {
                guard let date = FileManager.default.modificationDate(at: url),
                      Self.genomeMarker(for: date) > next else { continue }
                if main == localGenomeURL {
                    if GenomeHeader.read(at: url)?.marker != nil { continue }
                } else if Self.cloudGenomeHeader(at: url)?.marker != nil {
                    continue
                }
                next = Self.genomeMarker(for: date)
            }
        }
        return min(next, AppData.genomeRemovalMarkerLimit - 1)
    }

    private static func genomeMarker(for date: Date) -> Int {
        Int(date.timeIntervalSince1970 * 1000)
    }

    /// Finishes a deletion that failed earlier or was made on another device.
    private func purgeRemovedGenomeCopies() {
        guard !sampleDataMode, let removedAt = data.genomeDataRemovedAt, canAccessGenomeFiles else { return }
        for url in (try? Self.genomeCopies(beside: localGenomeURL)) ?? [localGenomeURL] {
            if GenomeHeader.read(at: url)?.isRemoved(at: url, by: removedAt) == true {
                _ = removeGenomeItem(at: url)
            }
        }
        guard let cloud = iCloudGenomeURL else { return }
        // An evicted or stalled iCloud file must not hold up launch, export
        // or document sync. Fixtures are ordinary files, checked inline.
        if fixtureURLs != nil {
            for url in Self.staleCloudGenomes(beside: cloud, removedAt: removedAt) {
                _ = removeCloudGenomeCopy(url, removedAt: removedAt)
            }
        } else if genomePurgeMarker != removedAt {
            genomePurgeMarker = removedAt
            Task.detached(priority: .utility) {
                let stale = Self.staleCloudGenomes(beside: cloud, removedAt: removedAt)
                await self.finishGenomePurge(stale, cloud: cloud, removedAt: removedAt)
            }
        }
    }

    private var genomePurgeMarker: Int?

    private func finishGenomePurge(_ urls: [URL], cloud: URL, removedAt: Int) {
        guard genomePurgeMarker == removedAt else { return }
        genomePurgeMarker = nil
        guard !sampleDataMode, data.genomeDataRemovedAt == removedAt,
              canAccessGenomeFiles, iCloudGenomeURL == cloud else { return }
        for url in urls {
            _ = removeCloudGenomeCopy(url, removedAt: removedAt)
        }
    }

    private static func staleCloudGenomes(beside cloud: URL, removedAt: Int) -> [URL] {
        let copies = (try? genomeCopies(beside: cloud)) ?? [cloud]
        return copies.filter { url in
            // A placeholder may be a newer import. Hydrate it for a later pass.
            if requestGenomeDownloadIfNeeded(url) { return false }
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            return cloudGenomeHeader(at: url)?.isRemoved(at: url, by: removedAt) == true
        }
    }

    private static func cloudGenomeHeader(at url: URL) -> GenomeHeader? {
        var error: NSError?
        var header: GenomeHeader?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) {
            header = GenomeHeader.read(at: $0)
        }
        return error == nil ? header : nil
    }

    private static func requestGenomeDownloadIfNeeded(_ url: URL) -> Bool {
        let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        guard FileManager.default.fileExists(atPath: iCloudPlaceholder(for: url).path)
                || status == .notDownloaded || status == .downloaded
        else { return false }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        return true
    }

    /// Where iCloud keeps the stand-in for a file not yet downloaded.
    private static func iCloudPlaceholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Recheck under coordination in case another device just replaced the
    /// stale copy with an import that saw the deletion.
    private func removeCloudGenomeCopy(_ url: URL, removedAt: Int?, deletePlaceholder: Bool = false) -> Bool {
        guard ensureICloudReachable(url) else { return false }
        var error: NSError?
        var removed = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { target in
            // A placeholder that replaced the copy since our background
            // check has unknown provenance. Only an explicit removal covers it.
            if !deletePlaceholder && Self.requestGenomeDownloadIfNeeded(target) { return }
            if let removedAt, FileManager.default.fileExists(atPath: target.path) {
                guard let header = GenomeHeader.read(at: target) else { return }
                if !header.isRemoved(at: target, by: removedAt) {
                    removed = true
                    return
                }
            }
            removed = removeGenomeItem(at: target)
        }
        return removed && error == nil
    }

    /// Deletes a file and any placeholder for it. An absent file is a success.
    private func removeGenomeItem(at url: URL) -> Bool {
        var removed = true
        for item in [url, Self.iCloudPlaceholder(for: url)] {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: item.path, isDirectory: &directory), directory.boolValue {
                removed = false
                continue
            }
            do {
                try FileManager.default.removeItem(at: item)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                logger.error("🧬 Failed to delete genome file: \(error.localizedDescription, privacy: .private)")
                removed = false
            }
        }
        return removed
    }

    func exportData() -> Data? {
        let snapshot = load()
        guard loaded, !needsRecovery, sampleDataMode || storeAccount() != nil else { return nil }
        return rawDocument ?? (try? encode(snapshot))
    }

    func importData(from jsonData: Data) -> Bool {
        guard let imported = try? JSONDecoder().decode(AppData.self, from: jsonData) else { return false }
        // Snapshot whatever is currently on disk BEFORE the import clobbers
        // it, so a bad import file can be undone.
        return save(imported, replacementBackupReason: "import", replacementBytes: jsonData)
    }

    struct ResetResult: Sendable, Equatable {
        let storeCleared: Bool
        let genomeDeleted: Bool
        let widgetCleared: Bool
        /// A signed-out reset never queues deletion for a previous account.
        let cloudDataMayReturn: Bool
        var succeeded: Bool { storeCleared && genomeDeleted && widgetCleared }
    }

    /// False if the store could not be replaced (genome files are then left
    /// alone), if the widget snapshot could not be cleared, or if a genome
    /// file survived the reset.
    func resetAllData() -> Bool {
        resetAllDataDetailed().succeeded
    }

    /// Reports store erasure, widget cleanup, and genome-file deletion
    /// separately so callers can still purge derived local state
    /// (notifications, UserDefaults) once the empty store is committed even
    /// if a secondary cleanup step fails.
    func resetAllDataDetailed() -> ResetResult {
        _ = load()
        var empty = AppData.empty
        empty.genomeDataRemovedAt = nextGenomeRemovalMarker()
        guard save(empty, replacementBackupReason: "reset") else {
            return ResetResult(storeCleared: false, genomeDeleted: false, widgetCleared: false, cloudDataMayReturn: false)
        }
        let signedOutWithHistory = !sampleDataMode && cloudBaseline == nil
            && (try? StoreSyncHistory.localOwner(in: syncHistoryDirectory)) != nil
        let widgetCleared = sampleDataMode ? true : clearWidgetSnapshot()
        let genomeDeleted = deleteGenomeFile()
        return ResetResult(storeCleared: true, genomeDeleted: genomeDeleted, widgetCleared: widgetCleared,
                           cloudDataMayReturn: signedOutWithHistory)
    }

    /// Keep signed-out access to this device's own copy distinct from an
    /// unreadable owner or a different signed-in account. Pin both scopes
    /// across file coordination, which may wait for another writer.
    private struct StoreAccount: Equatable {
        let active: StoreSyncHistory?
        let owner: StoreSyncHistory?

        init?(active: StoreSyncHistory?, owner: StoreSyncHistory?) {
            if let active, let owner, active != owner { return nil }
            self.active = active
            self.owner = owner
        }
    }

    private func storeAccount() -> StoreAccount? {
        try? StoreAccount(active: syncHistory(), owner: StoreSyncHistory.localOwner(in: syncHistoryDirectory))
    }

    private func recoveryAccount() -> StoreAccount? {
        guard !sampleDataMode, !needsRecovery || recoveryReason != .accountChanged else { return nil }
        return storeAccount()
    }

    /// Choosing an older document must never revive a removed genome. Preserve
    /// the newest deletion even when the chosen revision predates the marker.
    private func keepingGenomeRemoval(_ bytes: Data, for account: StoreAccount, local: Data?,
                                      cloud: Data? = nil, conflictRemoval: Int? = nil) throws -> Data {
        let history = account.active ?? account.owner
        let markers = [loaded ? data.genomeDataRemovedAt : nil, try history?.latestVerifiedGenomeRemoval(),
                       StoreSyncHistory.genomeRemoval(in: local), StoreSyncHistory.genomeRemoval(in: cloud),
                       conflictRemoval]
        return try SharedStoreDocument.keepingGenomeRemoval(bytes, at: markers.compactMap { $0 }.max())
    }

    /// Explicit recovery only. Do not let an ordinary save, reset, or
    /// HealthKit sync use this path. Validate the selected backup, then save
    /// the original raw bytes (including malformed JSON) before replacing it.
    struct SyncRecoveryCopy: Identifiable, Sendable {
        let id: URL
        let label: String
        let date: Date?
        let isNumberedCloudCopy: Bool
    }

    private func enterCloudWait(_ reason: CloudWait) {
        guard cloudWait != reason else { return }
        cloudWait = reason
        if fixtureURLs == nil {
            Task { @MainActor in
                NotificationCenter.default.post(name: .cloudWaitDidStart, object: nil)
            }
        }
    }

    private func rememberNumberedCopies(beside main: URL, history: StoreSyncHistory?) {
        do { try history?.rememberNumberedCopies(beside: main) }
        catch { logger.warning("☁️ Could not inventory numbered iCloud copies") }
    }

    struct CloudCopyReview: Identifiable, Sendable {
        let id: URL
        let goals: Int
        let habits: Int
        let days: Int
        fileprivate let scope: String
        fileprivate let revision: String
    }

    /// Only a current, structurally valid cloud copy can be offered for use.
    /// An evicted candidate gets a download request and is retried later.
    func reviewNumberedCopy(_ url: URL) -> CloudCopyReview? {
        guard let account = recoveryAccount(), let history = account.active, cloudWait == .missingFile,
              !needsRecovery || recoveryReason == .missingCloudFile,
              let main = iCloudURL,
              (try? RenamedCloudDocument.siblings(of: main).contains(url)) == true,
              RenamedCloudDocument.isRegularFile(url),
              case .readable(let value, let bytes) = readStoreFile(url, cloud: true),
              value.hasUserData, (try? SharedStoreDocument.parse(bytes)) != nil,
              recoveryAccount() == account else { return nil }
        return CloudCopyReview(id: url, goals: value.goals.count, habits: value.habits.count,
                               days: value.healthMetrics.count, scope: history.scope,
                               revision: SharedStoreDocument.signature(bytes))
    }

    /// Restore the last verified cloud revision, honoring genome deletions.
    /// Other pending edits still pass through the normal merge and publication checks.
    @discardableResult
    private func attemptRenameRepair(at main: URL) -> Bool {
        guard let missingSince, missingSince.duration(to: .now) >= renameGracePeriod,
              let history = try? syncHistory(), (try? history.matchesLocalOwner()) == true,
              let base = history.lastVerified(),
              let siblings = try? RenamedCloudDocument.siblings(of: main),
              let url = RenamedCloudDocument.candidate(in: siblings),
              (try? history.knownNumberedCopies().contains(url.lastPathComponent)) == false,
              let review = reviewNumberedCopy(url),
              review.revision == SharedStoreDocument.signature(base) else { return false }

        return useNumberedCopy(review, automatically: true)
    }

    /// The user may explicitly choose a different revision in the app.
    /// In either path, pin the source through the coordinated read and never
    /// replace a returning main document, resolve conflicts or delete siblings.
    func useNumberedCopy(_ review: CloudCopyReview, automatically: Bool = false) -> Bool {
        guard let account = recoveryAccount(), let history = account.active, cloudWait == .missingFile,
              !needsRecovery || recoveryReason == .missingCloudFile,
              let main = iCloudURL, review.scope == history.scope else { return false }
        var error: NSError?
        var created = false
        NSFileCoordinator().coordinate(readingItemAt: review.id, options: .withoutChanges,
                                       writingItemAt: main, options: [], error: &error) { source, target in
            do {
                guard source.standardizedFileURL == review.id.standardizedFileURL,
                      target.standardizedFileURL == main.standardizedFileURL,
                      recoveryAccount() == account,
                      case .missing = readStoreFile(target, cloud: true),
                      RenamedCloudDocument.isRegularFile(source),
                      try cloudStatus(at: source) == .current else { return }
                let siblings = try RenamedCloudDocument.siblings(of: main)
                guard siblings.contains(review.id) else { return }
                let bytes = try Data(contentsOf: source)
                guard SharedStoreDocument.signature(bytes) == review.revision else { return }
                let local = try StoreSyncHistory.existingData(at: localURL)
                if automatically {
                    guard RenamedCloudDocument.candidate(in: siblings) == review.id,
                          try !history.knownNumberedCopies().contains(review.id.lastPathComponent),
                          history.lastVerified() == bytes else { return }
                    if let local {
                        guard local == bytes || (history.isPendingLocal(local)
                            && (try? JSONDecoder().decode(AppData.self, from: local)) != nil) else { return }
                    } else if loaded {
                        return
                    }
                }
                let restored = try keepingGenomeRemoval(bytes, for: account, local: local)
                guard recoveryAccount() == account else { return }
                try RenamedCloudDocument.create(restored, at: target)
                lastPublishedCloudBytes = restored
                created = true
            } catch {
                logger.error("☁️ Could not restore the renamed iCloud document")
            }
        }
        guard created, error == nil, recoveryAccount() == account else { return false }
        rememberNumberedCopies(beside: main, history: history)
        if fixtureURLs == nil {
            Task { @MainActor in
                NotificationCenter.default.post(name: .cloudFileRecovered, object: nil)
            }
        }
        return true
    }

    /// User-confirmed repair only. A returning cloud file wins the race,
    /// even if it reappears after the user opened the confirmation dialog.
    func recreateMissingCloudFile() -> Bool {
        guard !sampleDataMode, loaded, !needsRecovery, cloudWait == .missingFile,
              let url = iCloudURL, let rawDocument, case .present(let base) = cloudBaseline,
              let account = recoveryAccount(), let history = account.active,
              history.lastVerified() == base,
              rawDocument == base || history.isPendingLocal(rawDocument),
              (try? Data(contentsOf: localURL)) == rawDocument,
              let bytes = rawDocument == base ? base
                : try? SharedStoreDocument.recordingLineage(
                    SharedStoreDocument.withoutReplacementMarker(rawDocument), replacing: [base]) else { return false }

        var error: NSError?
        var created = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { target in
            guard target.standardizedFileURL == url.standardizedFileURL,
                  recoveryAccount() == account, case .missing = readStoreFile(target, cloud: true),
                  history.lastVerified() == base, (try? Data(contentsOf: localURL)) == rawDocument else { return }
            do {
                let restored = try keepingGenomeRemoval(bytes, for: account, local: rawDocument)
                guard recoveryAccount() == account else { return }
                try RenamedCloudDocument.create(restored, at: target)
                lastPublishedCloudBytes = restored
                created = true
            } catch {
                logger.error("☁️ Could not recreate the missing iCloud file")
            }
        }
        guard created, error == nil, recoveryAccount() == account else { return false }
        rememberNumberedCopies(beside: url, history: history)
        return true
    }

    private static func syncRecoveryCopyLabel(for url: URL, numbered: [URL] = []) -> String? {
        guard url.pathExtension == "json",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        switch name {
        case _ where numbered.contains(url): return "iCloud copy · " + url.lastPathComponent
        case "LastVerifiedCloud": return "Last verified iCloud copy"
        case "PreviousVerifiedCloud": return "Previous verified iCloud copy"
        case "Local": return "Local before restore"
        case "iCloud": return "iCloud before restore"
        case let value where value.hasPrefix("ConflictingEdit-"): return "Conflicting local edit"
        case let value where value.hasPrefix("ArchivedCloudConflict-") || value.hasPrefix("iCloud Conflict"):
            return "Archived iCloud conflict"
        case let value where value.hasPrefix("ReviewedCloudCopy-"): return "iCloud copy awaiting review"
        case let value where value.hasPrefix("UnpublishedLocalCopy-") || value.hasPrefix("LocalBeforeCloudAcceptance-"):
            return "Earlier local copy"
        default: return nil
        }
    }

    /// Only private snapshots and numbered siblings of a missing main file
    /// can be exported. Reviewing iCloud versions never resolves them.
    func listSyncRecoveryCopies(archiveCloudConflicts: Bool = false) -> [SyncRecoveryCopy] {
        guard let account = recoveryAccount() else { return [] }
        let fm = FileManager.default
        let history = account.active
        if archiveCloudConflicts, needsRecovery, let history, let cloudURL = iCloudURL {
            var error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: cloudURL, options: .withoutChanges, error: &error) { url in
                guard url.standardizedFileURL == cloudURL.standardizedFileURL, recoveryAccount() == account,
                      let status = try? cloudStatus(at: url), status == .current || status == .conflicted else { return }
                let bytes = try? Data(contentsOf: url)
                let conflicts = conflictVersions(at: url).compactMap { try? Data(contentsOf: $0.url) }
                guard recoveryAccount() == account else { return }
                if let bytes { try? history.preserveCandidate(bytes, as: "ReviewedCloudCopy") }
                try? history.preserveCandidates(conflicts, as: "ArchivedCloudConflict")
            }
        }
        let legacyFolders = (try? fm.contentsOfDirectory(at: recoveryBackupsDirectory, includingPropertiesForKeys: nil)) ?? []
        let numbered = cloudWait == .missingFile && history != nil
            ? iCloudURL.flatMap { try? RenamedCloudDocument.siblings(of: $0) } ?? [] : []
        let copies = numbered + (history?.snapshotURLs() ?? []) + legacyFolders.flatMap {
            (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }
        let results = copies.compactMap { url -> SyncRecoveryCopy? in
            guard let label = Self.syncRecoveryCopyLabel(for: url, numbered: numbered) else { return nil }
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return SyncRecoveryCopy(id: url, label: label, date: date,
                                    isNumberedCloudCopy: numbered.contains(url))
        }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return recoveryAccount() == account ? results : []
    }

    func exportSyncRecoveryCopy(_ id: URL) -> Data? {
        guard let account = recoveryAccount(),
              listSyncRecoveryCopies().contains(where: { $0.id == id }) else { return nil }
        var bytes: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: id, options: .withoutChanges, error: &error) { url in
            guard url.standardizedFileURL == id.standardizedFileURL, recoveryAccount() == account,
                  RenamedCloudDocument.isRegularFile(url) else { return }
            bytes = try? Data(contentsOf: url)
        }
        return error == nil && recoveryAccount() == account ? bytes : nil
    }

    enum RecoverySource: Sendable {
        /// Neither device case was verified against iCloud. `restoredDeviceCopy`
        /// may also be older than a file that has yet to arrive.
        case lastVerified, unverifiedDeviceCopy, restoredDeviceCopy
    }

    /// What `recoverLastKnownGood` would use, or nil if there is nothing to offer.
    func recoveryOffer() -> RecoverySource? {
        guard let account = recoveryAccount() else { return nil }
        return recoveryCopy(for: account)?.source
    }

    private struct CloudReview: Equatable {
        let account: StoreAccount
        let current: Data
        let conflicts: Set<Data>
    }
    private var reviewedCloud: CloudReview?

    /// The device that made the other edit may never come back. Let the user
    /// stop waiting and choose a version. Queued edits stay on this device.
    func reviewConflict() -> Bool {
        guard loaded, !needsRecovery, cloudWait == .conflict, recoveryAccount()?.active != nil else { return false }
        blockWritesForRecovery(.conflictingVersions)
        return true
    }

    /// Confirm what can be selected before presenting an explicit recovery
    /// choice, then pin those exact versions until the user decides.
    func canAcceptCurrentCloudForRecovery() -> Bool {
        reviewedCloud = nil
        guard needsRecovery, let account = recoveryAccount(), account.active != nil,
              [.unexpectedReduction, .divergentEdits, .conflictingVersions].contains(recoveryReason),
              let cloudURL = iCloudURL, let review = cloudForReview(at: cloudURL, account: account),
              recoveryAccount() == account else { return false }
        reviewedCloud = review
        return true
    }

    /// iCloud keeps one version of a conflict as the current file.
    private func cloudForReview(at url: URL, account: StoreAccount) -> CloudReview? {
        switch readStoreFile(url, cloud: true) {
        case .readable(_, let bytes): return CloudReview(account: account, current: bytes, conflicts: [])
        case .conflicted:
            let versions = conflictVersions(at: url)
            let conflicts = versions.compactMap { $0.hasLocalContents ? try? Data(contentsOf: $0.url) : nil }
            // iCloud can flag a conflict before it lists the versions. There
            // is nothing to choose between or resolve until it does.
            guard !versions.isEmpty, conflicts.count == versions.count, let bytes = try? Data(contentsOf: url),
                  (try? JSONDecoder().decode(AppData.self, from: bytes)) != nil else { return nil }
            return CloudReview(account: account, current: bytes, conflicts: Set(conflicts))
        case .missing, .waiting, .unavailable: return nil
        }
    }

    /// Discard no source. Keep the last verified local revision and any other
    /// conflict versions, then switch this device to the reviewed cloud
    /// snapshot. Any newer genome deletion is queued for normal sync.
    func acceptCurrentCloudForRecovery() -> Bool {
        guard needsRecovery, let reviewed = reviewedCloud, let cloudURL = iCloudURL,
              let account = recoveryAccount(), account == reviewed.account, let history = account.active else { return false }
        let expected = reviewed.current
        var accepted = false
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: cloudURL, options: [], error: &error) { url in
            guard url.standardizedFileURL == cloudURL.standardizedFileURL, recoveryAccount() == account,
                  cloudForReview(at: url, account: account) == reviewed else { return }
            do {
                let versions = conflictVersions(at: url)
                let conflicts = try versions.map { try Data(contentsOf: $0.url) }
                guard Set(conflicts) == reviewed.conflicts, recoveryAccount() == account else { return }
                try history.preserveCandidates(conflicts, as: "ArchivedCloudConflict")
                let local = try StoreSyncHistory.existingData(at: localURL)
                if let local, local != expected {
                    try history.preserveCandidate(local, as: "LocalBeforeCloudAcceptance")
                }
                let deletion = conflicts.compactMap { StoreSyncHistory.genomeRemoval(in: $0) }.max()
                let candidate = try keepingGenomeRemoval(expected, for: account, local: local, conflictRemoval: deletion)
                guard recoveryAccount() == account else { return }
                try installRemote(candidate, baseline: expected, history: history)
                guard recoveryAccount()?.active == history else { return }
                for version in versions { version.markResolved() }
                accepted = true
            } catch {
                logger.error("💾 Could not switch to the current iCloud copy")
            }
        }
        guard accepted, error == nil, recoveryAccount()?.active == history else { return false }
        cloudWait = nil
        needsRecovery = false
        loaded = true
        reviewedCloud = nil
        publishWidgetSnapshot()
        return true
    }

    /// Refuses if the copy is no longer the kind the user confirmed.
    func recoverLastKnownGood(expecting source: RecoverySource) -> Bool {
        guard let account = recoveryAccount(), let copy = recoveryCopy(for: account), copy.source == source else { return false }
        return recoverFromBackup(copy.bytes, for: account, permitVerifiedEmpty: true)
    }

    private func recoveryCopy(for account: StoreAccount) -> (bytes: Data, source: RecoverySource)? {
        guard needsRecovery, let history = account.active else { return nil }
        if let good = history.lastVerified() { return (good, .lastVerified) }
        // A restored copy is the only way out if the file is really gone, even
        // when it is empty. `recoverFromBackup` refuses if the file returns.
        if recoveryReason == .missingCloudFile {
            return restoredCopy(readStoreFile(localURL), history: history).map { ($0, .restoredDeviceCopy) }
        }
        if case .readable(let value, let bytes) = readStoreFile(localURL), value.hasUserData { return (bytes, .unverifiedDeviceCopy) }
        return nil
    }

    func recoverFromBackup(_ backup: Data) -> Bool {
        guard let account = recoveryAccount() else { return false }
        return recoverFromBackup(backup, for: account, permitVerifiedEmpty: false)
    }

    /// Check the effective contents after removing any obsolete scan. A
    /// scan-only export must not turn into an unconfirmed empty replacement.
    private func recoveryDocument(_ backup: Data, for account: StoreAccount, permitVerifiedEmpty: Bool,
                                  local: Data?, cloud: Data? = nil, conflictRemoval: Int? = nil) throws -> Data {
        let bytes = try keepingGenomeRemoval(backup, for: account, local: local, cloud: cloud,
                                            conflictRemoval: conflictRemoval)
        let incoming = try JSONDecoder().decode(AppData.self, from: bytes)
        guard incoming.hasUserData || permitVerifiedEmpty else { throw CocoaError(.fileReadCorruptFile) }
        guard let cloud, cloud != bytes, let prior = try? JSONDecoder().decode(AppData.self, from: cloud),
              SharedStoreDocument.suspiciousContraction(previous: prior, incoming: incoming) else { return bytes }
        return try SharedStoreDocument.explicitReplacement(bytes, predecessor: cloud)
    }

    private func recoverFromBackup(_ backup: Data, for account: StoreAccount, permitVerifiedEmpty: Bool) -> Bool {
        guard needsRecovery, recoveryAccount() == account,
              let restored = try? JSONDecoder().decode(AppData.self, from: backup),
              restored.hasUserData || permitVerifiedEmpty else { return false }

        let cloudURL = iCloudURL
        let fm = FileManager.default
        guard (cloudURL != nil) == (account.active != nil) else { return false }
        let folder = recoveryBackupsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var restoredBytes = backup
        do {
            restoredBytes = try SharedStoreDocument.withoutLineage(backup)
            if let cloudURL, !ensureICloudReachable(cloudURL) { return false }
            guard recoveryAccount() == account else { return false }
            if let cloudURL, let history = account.active {
                let coordinator = NSFileCoordinator()
                var coordinationError: NSError?
                var writeError: Error?
                coordinator.coordinate(writingItemAt: cloudURL, options: [], error: &coordinationError) { url in
                    do {
                        guard url.standardizedFileURL == cloudURL.standardizedFileURL,
                              recoveryAccount() == account else { throw CocoaError(.fileWriteNoPermission) }
                        if recoveryReason == .missingCloudFile {
                            guard case .missing = readStoreFile(url, cloud: true) else {
                                throw CocoaError(.fileWriteFileExists)
                            }
                        }
                        let status = try cloudStatus(at: url)
                        guard recoveryAccount() == account else { throw CocoaError(.fileWriteNoPermission) }
                        let local = try preserveLocalForRecovery(in: folder)
                        switch status {
                        case .downloaded, .notDownloaded, .uploading:
                            if fixtureURLs == nil { try? fm.startDownloadingUbiquitousItem(at: url) }
                            throw CocoaError(.fileReadUnknown)
                        case .current, .conflicted: break
                        }
                        let preimage = try preserveRecoveryCopy(at: url, in: folder, as: "iCloud.json")
                        let conflicts = conflictVersions(at: url)
                        let deletion = try conflicts.enumerated().compactMap { index, conflict in
                            let original = try Data(contentsOf: conflict.url)
                            try writeRecoveryCopy(original, to: folder.appendingPathComponent("iCloud Conflict \(index + 1).json"))
                            return StoreSyncHistory.genomeRemoval(in: original)
                        }.max()
                        restoredBytes = try recoveryDocument(restoredBytes, for: account, permitVerifiedEmpty: permitVerifiedEmpty,
                                                             local: local, cloud: preimage, conflictRemoval: deletion)
                        guard try StoreSyncHistory.existingData(at: localURL) == local,
                              recoveryAccount() == account else { throw CocoaError(.fileWriteNoPermission) }
                        let creation: Data.WritingOptions = recoveryReason == .missingCloudFile ? .withoutOverwriting : .atomic
                        try restoredBytes.write(to: url, options: [creation, .completeFileProtectionUnlessOpen])
                        guard try Data(contentsOf: url) == restoredBytes, recoveryAccount() == account else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        try restoredBytes.write(to: localURL, options: [.atomic, .completeFileProtection])
                        guard try Data(contentsOf: localURL) == restoredBytes, recoveryAccount() == account else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        try history.rememberCloud(restoredBytes)
                        try history.clearPendingLocal()
                        guard recoveryAccount()?.active == history else { throw CocoaError(.fileWriteNoPermission) }
                        for conflict in conflicts { conflict.markResolved() }
                    } catch { writeError = error }
                }
                if let error = writeError ?? coordinationError { throw error }
            } else {
                let local = try preserveLocalForRecovery(in: folder)
                restoredBytes = try recoveryDocument(restoredBytes, for: account, permitVerifiedEmpty: permitVerifiedEmpty,
                                                     local: local)
                guard try StoreSyncHistory.existingData(at: localURL) == local, recoveryAccount() == account,
                      writeSignedOut(restoredBytes, isReplacement: true), try Data(contentsOf: localURL) == restoredBytes else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        } catch {
            logger.error("💾 Explicit recovery could not complete: \(error.localizedDescription, privacy: .private)")
            if recoveryAccount() == account { cleanupFailedRecoveryFolder(folder) }
            return false
        }
        pruneRecoveryBackups()
        reviewedCloud = nil
        needsRecovery = false
        loaded = false
        cloudBaseline = nil
        // Only this exact recovery upload may be read while still in flight.
        lastPublishedCloudBytes = cloudURL == nil ? nil : restoredBytes
        return true
    }

    private func cleanupFailedRecoveryFolder(_ folder: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return }
        // Only remove the folder when enumeration succeeds and proves it is
        // empty or a byte-identical duplicate of an existing preserved Local.json
        // copy; an enumeration error must never delete preserved copies.
        if let contents = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if contents.isEmpty {
                try? fm.removeItemIfPresent(at: folder)
                return
            }
            if contents.count == 1,
               contents[0].lastPathComponent == "Local.json",
               let localBytes = try? Data(contentsOf: contents[0]),
               hasDuplicateLocalRecoveryCopy(matching: localBytes, excluding: folder) {
                try? fm.removeItemIfPresent(at: folder)
                return
            }
        }
        pruneRecoveryBackups()
    }

    private func hasDuplicateLocalRecoveryCopy(matching bytes: Data, excluding folder: URL) -> Bool {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: recoveryBackupsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        let excludedPath = folder.standardizedFileURL.path
        for existing in folders where existing.standardizedFileURL.path != excludedPath {
            let existingLocal = existing.appendingPathComponent("Local.json")
            if let existingBytes = try? Data(contentsOf: existingLocal), existingBytes == bytes {
                return true
            }
        }
        return false
    }

    private func preserveLocalForRecovery(in folder: URL) throws -> Data? {
        try FileManager.default.createPrivateExcludedDirectory(at: recoveryBackupsDirectory)
        try FileManager.default.createPrivateExcludedDirectory(at: folder)
        return try preserveRecoveryCopy(at: localURL, in: folder, as: "Local.json")
    }

    private func preserveRecoveryCopy(at source: URL, in folder: URL, as name: String) throws -> Data? {
        let downloadStatus = try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if downloadStatus?.ubiquitousItemDownloadingStatus == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: source)
            throw CocoaError(.fileReadUnknown)
        }
        guard let bytes = try StoreSyncHistory.existingData(at: source) else { return nil }
        try writeRecoveryCopy(bytes, to: folder.appendingPathComponent(name))
        return bytes
    }

    private func writeRecoveryCopy(_ bytes: Data, to url: URL) throws {
        try bytes.write(to: url, options: [.completeFileProtection, .withoutOverwriting])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard try Data(contentsOf: url) == bytes else { throw CocoaError(.fileWriteUnknown) }
    }

    // MARK: - Private

    /// Confirm the iCloud ubiquity container is actually reachable before we
    /// trust the iCloud write path. `url(forUbiquityContainerIdentifier:)`
    /// returning a non-nil URL only means the entitlement is configured — on an
    /// unsigned build or first launch before the daemon has provisioned the
    /// container, the directory create + a `contentsOfDirectory` probe still
    /// fail. We listing-probe (not `try?`) so a real error is seen, cache only a
    /// *successful* result, and on failure surface a one-time toast and fall back
    /// to the local-only copy `save()` already wrote.
    ///
    /// A failed probe is NOT cached: `isICloudReachable` stays `nil` so the next
    /// save re-probes. First-launch unreachability is usually transient (the
    /// daemon provisions the container a few seconds in), and caching `false`
    /// would strand the session with no iCloud copy even once it comes online.
    /// The repeat probe is cheap relative to a save and bounded to the offline
    /// path; `didWarnICloudUnavailable` still keeps the toast to one per launch.
    ///
    /// This proves *reachability*, not literal writability — `Documents` may
    /// legitimately not exist yet on a fresh container, so a successful
    /// `createDirectory` followed by a successful listing is the signal that the
    /// container is live. The actual `write(to:)` in the caller has its own catch,
    /// so a dir that lists but rejects the write is still surfaced there.
    private func ensureICloudReachable(_ cloudURL: URL) -> Bool {
        if isICloudReachable == true { return true }

        let dir = cloudURL.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // The probe: a reachable container lists its Documents dir without
            // throwing. An unreachable one throws here (or at createDirectory).
            _ = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            isICloudReachable = true
            return true
        } catch {
            // Leave isICloudReachable nil so a later save re-probes once the
            // daemon comes online — see the property doc above.
            logger.error("☁️ iCloud container not reachable: \(error.localizedDescription, privacy: .private)")
            noteICloudUnavailable()
            return false
        }
    }

    /// Post the iCloud-unavailable notification at most once per launch. Hops to
    /// `@MainActor` like the other DataStore notifications since the UI observes it.
    private func noteICloudDeferred() {
        guard fixtureURLs == nil else { return }
        Task { @MainActor in
            NotificationCenter.default.post(name: .iCloudWriteDeferred, object: nil)
        }
    }

    private func noteICloudUnavailable() {
        guard fixtureURLs == nil, !didWarnICloudUnavailable else { return }
        didWarnICloudUnavailable = true
        Task { @MainActor in
            NotificationCenter.default.post(name: .iCloudWriteUnavailable, object: nil)
        }
    }
}
