import Foundation

/// Retained only within the app's local sandbox, never in the shared iCloud
/// directory. Files are complete, verified JSON snapshots, not summary counts.
struct StoreSyncHistory: Equatable {
    let directory: URL
    let scope: String

    private static let legacyOwnerFilename = "LocalCopyOwner"
    static let ownerFilename = ".MortalLoomLocalCopyOwner"

    private var scopedDirectory: URL { directory.appendingPathComponent(scope, isDirectory: true) }
    private var baseline: URL { scopedDirectory.appendingPathComponent("LastVerifiedCloud.json") }
    private var previous: URL { scopedDirectory.appendingPathComponent("PreviousVerifiedCloud.json") }
    private var uploaded: URL { scopedDirectory.appendingPathComponent("LastUploadedCloud.json") }
    private var pending: URL { scopedDirectory.appendingPathComponent("PendingLocalRevision") }
    private var siblings: URL { scopedDirectory.appendingPathComponent("KnownNumberedCopies") }
    private var owner: URL { Self.ownerURL(forHistoryDirectory: directory) }

    /// Stored alongside the local store document (outside the backup-excluded
    /// `MortalLoomSyncHistory/` directory) so an iOS device restore restores
    /// both the local data and its iCloud ownership marker together.
    static func ownerURL(forHistoryDirectory directory: URL) -> URL {
        directory.deletingLastPathComponent().appendingPathComponent(ownerFilename)
    }

    static func migrateLegacyOwnerIfNeeded(in directory: URL) throws {
        let fm = FileManager.default
        let legacyOwner = directory.appendingPathComponent(legacyOwnerFilename)
        let bytes: Data
        do {
            bytes = try Data(contentsOf: legacyOwner)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        let destination = ownerURL(forHistoryDirectory: directory)
        if !fm.fileExists(atPath: destination.path) {
            try bytes.write(to: destination, options: [.atomic, .completeFileProtection])
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        try fm.removeItemIfPresent(at: legacyOwner)
    }

    /// The history of the account that owns the local copy, which stays
    /// reachable while signed out. Nil for a store that never synced.
    static func localOwner(in directory: URL) throws -> StoreSyncHistory? {
        try migrateLegacyOwnerIfNeeded(in: directory)
        do {
            let scope = try String(contentsOf: ownerURL(forHistoryDirectory: directory), encoding: .utf8)
            return StoreSyncHistory(directory: directory, scope: scope)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    func matchesLocalOwner() throws -> Bool {
        try Self.localOwner(in: directory).map { $0.scope == scope } ?? true
    }

    /// True when the owner marker names this account but nothing records what
    /// it synced, as after a device restore: backups keep the marker and omit
    /// this directory. A pending marker for any bytes is this device's own
    /// record, such as an interrupted first upload.
    func hasOwnerWithoutSyncRecord() throws -> Bool {
        try Self.localOwner(in: directory)?.scope == scope
            && lastVerified() == nil
            && Self.existingData(at: pending) == nil
    }

    /// True if an edit on top of `bytes` can be queued for a three-way merge.
    /// Throws rather than answering no when the history can't be read.
    func canQueueEdit(over bytes: Data) throws -> Bool {
        try Self.existingData(at: baseline) == bytes
            || Self.existingData(at: pending) == Data(SharedStoreDocument.signature(bytes).utf8)
    }

    /// Nil only for a file that is confirmed absent; other read failures throw.
    static func existingData(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    func lastVerified() -> Data? { verified(at: baseline) }

    /// Recovery may be needed precisely because an unrelated field no longer
    /// decodes. Read only the deletion marker, with the same limit as AppData.
    static func genomeRemoval(in bytes: Data?) -> Int? {
        struct Marker: Decodable { let genomeDataRemovedAt: Int }
        guard let bytes, let value = try? JSONDecoder().decode(Marker.self, from: bytes).genomeDataRemovedAt,
              (1..<AppData.genomeRemovalMarkerLimit).contains(value) else { return nil }
        return value
    }

    /// Only check this account's verified revisions. Archived candidates
    /// and exports may never have been installed.
    func latestVerifiedGenomeRemoval() throws -> Int? {
        try [baseline, previous, uploaded].compactMap {
            Self.genomeRemoval(in: try Self.existingData(at: $0))
        }.max()
    }

    /// A copy that was already beside a healthy main document cannot prove
    /// a later rename, even if its contents happen to be a byte-for-byte match.
    func knownNumberedCopies() throws -> [String] {
        do { return try JSONDecoder().decode([String].self, from: Data(contentsOf: siblings)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
    }

    func rememberNumberedCopies(beside main: URL) throws {
        let names = try RenamedCloudDocument.siblings(of: main).map(\.lastPathComponent).sorted()
        guard try names != knownNumberedCopies() else { return }
        try createDirectory()
        try write(JSONEncoder().encode(names), to: siblings)
    }

    func rememberCloud(_ bytes: Data) throws {
        try createDirectory()
        if let current = lastVerified(), current != bytes {
            try write(current, to: previous)
        }
        try write(bytes, to: baseline)
        try write(Data(scope.utf8), to: owner)
    }

    /// The last revision iCloud confirmed as uploaded. `lastVerified()` also
    /// holds this device's own offline writes, which no other device has seen.
    func lastUploaded() -> Data? { try? Data(contentsOf: uploaded) }

    func rememberUploaded(_ bytes: Data) throws {
        try createDirectory()
        try write(bytes, to: uploaded)
    }

    func preserveCandidate(_ bytes: Data, as name: String) throws {
        try preserveCandidates([bytes], as: name)
    }

    /// The set being archived is never a pruning candidate, whatever the file
    /// dates say, so no version can evict another from the same conflict.
    func preserveCandidates(_ set: [Data], as name: String) throws {
        try createDirectory()
        var kept: Set<String> = []
        for bytes in set {
            let file = name + "-" + SharedStoreDocument.signature(bytes) + ".json"
            let dest = scopedDirectory.appendingPathComponent(file)
            kept.insert(file)
            if FileManager.default.fileExists(atPath: dest.path) {
                // Keep it from being pruned as stale by a later set.
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            } else {
                try write(bytes, to: dest)
            }
        }
        let older = try FileManager.default.contentsOfDirectory(
            at: scopedDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        ).filter { $0.lastPathComponent.hasPrefix(name + "-") && !kept.contains($0.lastPathComponent) }.sorted { a, b in
            let stamp: (URL) -> Date = {
                (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            }
            return stamp(a) > stamp(b)
        }
        for stale in older.dropFirst(max(0, 10 - kept.count)) { try? FileManager.default.removeItem(at: stale) }
    }

    func snapshotURLs() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: scopedDirectory,
                                                        includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    func isPendingLocal(_ bytes: Data) -> Bool {
        (try? String(contentsOf: pending, encoding: .utf8)) == SharedStoreDocument.signature(bytes)
    }

    func markPendingLocal(_ bytes: Data) throws {
        try createDirectory()
        try write(Data(SharedStoreDocument.signature(bytes).utf8), to: pending)
        try write(Data(scope.utf8), to: owner)
    }

    func pendingMarker() throws -> Data? { try Self.existingData(at: pending) }

    func restorePendingMarker(_ marker: Data?) throws {
        if let marker { try write(marker, to: pending) } else { try clearPendingLocal() }
    }

    func clearPendingLocal() throws {
        do { try FileManager.default.removeItem(at: pending) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {}
    }

    private static let archivedPrefixes = [
        "ConflictingEdit-",
        "ArchivedCloudConflict-",
        "ReviewedCloudCopy-",
        "UnpublishedLocalCopy-",
        "LocalBeforeCloudAcceptance-",
    ]

    /// Removes archived historical snapshots and foreign account scopes while
    /// preserving active 3-way iCloud sync state (`LastVerifiedCloud.json`,
    /// `LastUploadedCloud.json`, `PendingLocalRevision`, `KnownNumberedCopies`, and the local owner marker).
    /// Attempts every independent removal before reporting any failure.
    func purgeArchivedSnapshots() throws {
        let fm = FileManager.default
        var firstError: Error?
        do {
            try Self.migrateLegacyOwnerIfNeeded(in: directory)
        } catch {
            firstError = firstError ?? error
        }

        do {
            if let items = try fm.contentsOfDirectoryIfPresent(at: scopedDirectory, includingPropertiesForKeys: nil) {
                for item in items {
                    let name = item.lastPathComponent
                    let isArchived = name == previous.lastPathComponent
                        || Self.archivedPrefixes.contains { name.hasPrefix($0) }
                    guard isArchived else { continue }
                    do {
                        try fm.removeItemIfPresent(at: item)
                    } catch {
                        firstError = firstError ?? error
                    }
                }
            }
        } catch {
            firstError = firstError ?? error
        }

        do {
            if let entries = try fm.contentsOfDirectoryIfPresent(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for entry in entries where entry.lastPathComponent != scope && entry.lastPathComponent != Self.legacyOwnerFilename {
                    do {
                        let isDirectory = try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                        guard isDirectory else { continue }
                        try fm.removeItemIfPresent(at: entry)
                    } catch {
                        firstError = firstError ?? error
                    }
                }
            }
        } catch {
            firstError = firstError ?? error
        }

        if let firstError {
            throw firstError
        }
    }

    /// Removes all sync-history scope directories when no iCloud account is
    /// currently active, migrating and preserving the local owner marker so a
    /// future account sign-in still detects ownership of the local store.
    /// Attempts every independent removal before reporting any failure.
    static func purgeAllSnapshotsPreservingOwner(in directory: URL) throws {
        let fm = FileManager.default
        var firstError: Error?
        var legacyOwnerMigrated = true
        do {
            try migrateLegacyOwnerIfNeeded(in: directory)
        } catch {
            legacyOwnerMigrated = false
            firstError = firstError ?? error
        }

        var keptLegacyOwner = false
        do {
            if let entries = try fm.contentsOfDirectoryIfPresent(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for entry in entries {
                    if !legacyOwnerMigrated && entry.lastPathComponent == legacyOwnerFilename {
                        keptLegacyOwner = true
                        continue
                    }
                    do {
                        try fm.removeItemIfPresent(at: entry)
                    } catch {
                        firstError = firstError ?? error
                    }
                }
            }
        } catch {
            firstError = firstError ?? error
        }

        if !keptLegacyOwner && firstError == nil {
            do {
                try fm.removeItemIfPresent(at: directory)
            } catch {
                firstError = firstError ?? error
            }
        }

        if let firstError {
            throw firstError
        }
    }

    private func verified(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url),
              (try? JSONDecoder().decode(AppData.self, from: data)) != nil else { return nil }
        return data
    }

    private func createDirectory() throws {
        try Self.migrateLegacyOwnerIfNeeded(in: directory)
        try FileManager.default.createPrivateExcludedDirectory(at: directory)
        try FileManager.default.createPrivateExcludedDirectory(at: scopedDirectory)
    }

    private func write(_ bytes: Data, to url: URL) throws {
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard try Data(contentsOf: url) == bytes else { throw CocoaError(.fileWriteUnknown) }
    }
}
