import Darwin
import Foundation

/// A numbered sibling is evidence of a possible rename, not permission to
/// publish its contents. DataStore checks the account and exact revision.
enum RenamedCloudDocument {
    static func siblings(of main: URL, includingPlaceholders: Bool = false) throws -> [URL] {
        let stem = main.deletingPathExtension().lastPathComponent + " "
        let directory = main.deletingLastPathComponent()
        let ext = "." + main.pathExtension
        // URL enumeration can rewrite /var to /private/var on macOS. Preserve
        // the main file's parent for exact review and export identity checks.
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let siblings: [URL] = entries.compactMap { entry in
            let name = includingPlaceholders && entry.hasPrefix(".") && entry.hasSuffix(".icloud")
                ? String(entry.dropFirst().dropLast(".icloud".count)) : entry
            guard name.hasPrefix(stem), name.hasSuffix(ext) else { return nil }
            let suffix = name.dropFirst(stem.count).dropLast(ext.count)
            guard suffix.first != "0", suffix.allSatisfy({ $0.isASCII && $0.isNumber }),
                  (Int(suffix) ?? 0) >= 2 else { return nil }
            return directory.appendingPathComponent(name, isDirectory: false)
        }
        return includingPlaceholders ? Array(Set(siblings)) : siblings
    }

    static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false
    }

    /// Dates can veto an older match, never authorize a recovery. Require
    /// one clear candidate and don't hydrate years of older cloud files.
    static func candidate(in siblings: [URL]) -> URL? {
        var newest: (url: URL, date: Date)?
        var tied = false
        for url in siblings {
            guard isRegularFile(url), let date = FileManager.default.modificationDate(at: url) else { return nil }
            if let newest, date <= newest.date {
                if date == newest.date { tied = true }
                continue
            }
            newest = (url, date)
            tied = false
        }
        return tied ? nil : newest?.url
    }

    /// Run inside a coordinated write. A complete file becomes visible all
    /// at once, and a concurrent writer wins even after our absence check.
    static func create(_ bytes: Data, at target: URL) throws {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: target, create: true)
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: temporary, options: [.withoutOverwriting, .completeFileProtectionUnlessOpen])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard try Data(contentsOf: temporary) == bytes else { throw CocoaError(.fileWriteUnknown) }
        guard renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard try Data(contentsOf: target) == bytes else { throw CocoaError(.fileWriteUnknown) }
    }
}
