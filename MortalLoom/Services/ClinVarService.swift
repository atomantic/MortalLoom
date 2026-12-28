import Foundation
import Compression
import os
import zlib

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "ClinVar")

// MARK: - ClinVar Download & Index Service

/// Downloads and indexes the ClinVar database from NCBI for on-device genome cross-referencing.
/// The raw gzipped file (about 460MB in December 2026) is downloaded to disk, stream-decompressed,
/// filtered to actionable variants, and stored as a compact JSON index in the app's documents directory.
enum ClinVarService {

    static let clinvarURL = "https://ftp.ncbi.nlm.nih.gov/pub/clinvar/tab_delimited/variant_summary.txt.gz"

    private static let downloadURL: URL? = URL(string: clinvarURL)

    /// Cached ISO8601 formatter — `ISO8601DateFormatter` is expensive to allocate,
    /// and sharing a single static instance avoids repeated setup work.
    /// `nonisolated(unsafe)` opts the static out of strict concurrency checking;
    /// `ISO8601DateFormatter` is thread-safe in practice (Apple NSHipster docs, OSS tests).
    nonisolated(unsafe) private static let iso8601Formatter = ISO8601DateFormatter()

    /// Whole terms of a ClinicalSignificance value that put a variant in the index.
    private static let actionableSignificance: Set<String> = [
        "pathogenic", "likely pathogenic", "risk factor", "drug response", "association", "protective", "affects"
    ]

    private static let reviewStars: [String: Int] = [
        "practice guideline": 4,
        "reviewed by expert panel": 3,
        "criteria provided, multiple submitters, no conflicts": 2,
        "criteria provided, conflicting classifications": 1,
        "criteria provided, single submitter": 1
    ]

    // MARK: - Resource Limits

    /// Ceilings on the untrusted download. In December 2026 the NCBI file was 440MB compressed,
    /// 4.1GB decompressed, with lines up to 20KB, so these leave several years of growth.
    struct Limits: Sendable {
        var maxDownloadBytes = 2 << 30       // 2 GiB compressed
        var maxDecompressedBytes = 32 << 30  // 32 GiB of TSV
        var maxLineBytes = 1 << 20           // 1 MiB per TSV line
        var maxIndexEntries = 1_000_000      // distinct rsids held in memory
    }

    // MARK: - File Paths

    // Renamed when the format changes, so an index another app version left in iCloud
    // is never read as this one
    private static let indexFileName = "clinvar-index-v3.json"
    private static let metaFileName = "clinvar-meta-v3.json"
    /// Older formats: without variant letters, which matched people who do not carry the variant,
    /// then with conflicting classifications labeled pathogenic.
    private static let legacyFileNames = [
        "clinvar-index.json", "clinvar-meta.json", "clinvar-index-v2.json", "clinvar-meta-v2.json"
    ]

    private static func newestFileURL(_ name: String, local: URL, cloud: URL?) -> URL {
        FileManager.default.newerOf(
            cloud: cloud?.appendingPathComponent(name),
            local: local.appendingPathComponent(name)
        )
    }

    private static func fileURLs(_ names: [String], local: URL, cloud: URL?) -> [URL] {
        [local, cloud].compactMap { $0 }.flatMap { directory in names.map { directory.appendingPathComponent($0) } }
    }

    private static func anyFileExists(_ urls: [URL]) -> Bool {
        urls.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Status

    struct SyncStatus: Codable, Sendable {
        var synced: Bool
        var variantCount: Int?
        var syncedAt: String?
        var downloadSizeMB: Double?
        /// Only an index in an old format is saved, so it has to be downloaded again.
        var outdated: Bool?
    }

    static func getStatus(
        local: URL = DataStore.localDocumentsDirectory,
        cloud: URL? = DataStore.iCloudDocumentsDirectory
    ) -> SyncStatus {
        guard let data = try? Data(contentsOf: newestFileURL(metaFileName, local: local, cloud: cloud)),
              let status = try? JSONDecoder().decode(SyncStatus.self, from: data),
              FileManager.default.fileExists(atPath: newestFileURL(indexFileName, local: local, cloud: cloud).path) else {
            let outdated = anyFileExists(fileURLs(legacyFileNames, local: local, cloud: cloud))
            return SyncStatus(synced: false, outdated: outdated ? true : nil)
        }
        return status
    }

    // MARK: - Change Detection

    /// Identifies what matches were computed from. The index file is included because iCloud
    /// can deliver it after the metadata, leaving `syncedAt` unchanged.
    struct IndexKey: Equatable, Sendable {
        var syncedAt: String?
        var path: String
        var modifiedAt: Date?
        var size: Int?
    }

    static func indexKey(
        syncedAt: String?,
        local: URL = DataStore.localDocumentsDirectory,
        cloud: URL? = DataStore.iCloudDocumentsDirectory
    ) -> IndexKey {
        let url = newestFileURL(indexFileName, local: local, cloud: cloud)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return IndexKey(syncedAt: syncedAt, path: url.path,
                        modifiedAt: attributes?[.modificationDate] as? Date,
                        size: attributes?[.size] as? Int)
    }

    /// No scan is needed if the matches already come from `current`, or one is reading it now.
    static func needsScan(current: IndexKey, matched: IndexKey?, scanning: IndexKey?) -> Bool {
        current != (scanning ?? matched)
    }

    // MARK: - Load Index

    static func loadIndex(
        local: URL = DataStore.localDocumentsDirectory,
        cloud: URL? = DataStore.iCloudDocumentsDirectory
    ) -> ClinVarIndex? {
        guard let data = try? Data(contentsOf: newestFileURL(indexFileName, local: local, cloud: cloud)) else { return nil }
        return GenomeEngine.parseClinVarIndex(data: data)
    }

    // MARK: - Download

    /// Fetches the file at a URL, or continues an interrupted attempt when given its resume data.
    typealias Downloader = @Sendable (URL, Data?) async throws -> (URL, URLResponse)

    static let urlSessionDownloader: Downloader = { url, resumeData in
        guard let resumeData else { return try await URLSession.shared.download(from: url) }
        return try await URLSession.shared.download(resumeFrom: resumeData)
    }

    /// A finished download. A resumed one reports 206 Partial Content for the whole file;
    /// the gzip trailer check in `indexDownload` rejects a file that really is partial.
    private static func isCompleteDownload(_ response: URLResponse) -> Bool {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        return status == 200 || status == 206
    }

    /// A passing server error says nothing about whether the resume is usable.
    private static func isServerBusy(_ response: URLResponse) -> Bool {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        return status == 408 || status == 429 || status >= 500
    }

    /// The network is unavailable or dropped, so starting over would fail too.
    static func isConnectivityFailure(_ error: any Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed,
                .internationalRoamingOff, .cancelled].contains(code)
    }

    /// Resume from `resumeData` if there is any, falling back to a fresh download when the
    /// resume itself is unusable. An interrupted or offline resume is rethrown instead, so
    /// the bytes already fetched are not thrown away.
    static func download(resumeData: Data?, using downloader: Downloader) async throws -> (URL, URLResponse) {
        guard let url = downloadURL else { throw ClinVarError.downloadFailed }
        if let resumeData {
            do {
                let (file, response) = try await downloader(url, resumeData)
                if isCompleteDownload(response) { return (file, response) }
                try? FileManager.default.removeItem(at: file)
                if isServerBusy(response) { throw ClinVarError.serverBusy }
            } catch ClinVarError.serverBusy {
                throw ClinVarError.serverBusy
            } catch {
                if (error as? URLError)?.downloadTaskResumeData != nil || isConnectivityFailure(error) {
                    throw error
                }
                logger.info("🧬 Could not resume the ClinVar download, starting over")
            }
        }
        return try await downloader(url, nil)
    }

    // MARK: - Download & Build Index

    /// Download ClinVar from NCBI, parse, filter to actionable variants, and save compact index.
    /// Calls `onProgress` with status strings for UI updates.
    /// Uses streaming decompression to avoid loading the full ~4GB TSV into memory.
    static func syncClinVar(
        resumeData: Data? = nil,
        downloader: Downloader = urlSessionDownloader,
        onProgress: @Sendable @escaping (String) -> Void
    ) async throws -> SyncStatus {
        onProgress("Downloading ClinVar database from NCBI...")

        // Download gzipped file to temp location
        let (tempFileURL, response) = try await download(resumeData: resumeData, using: downloader)
        let (index, sizeMB) = try indexDownload(at: tempFileURL, response: response, onProgress: onProgress)

        let encoder = JSONEncoder()
        let indexData = try encoder.encode(index)
        let variantCount = index.values.reduce(0) { $0 + $1.count }
        let meta = SyncStatus(
            synced: true,
            variantCount: variantCount,
            syncedAt: iso8601Formatter.string(from: Date()),
            downloadSizeMB: sizeMB
        )
        let metaData = try JSONEncoder().encode(meta)

        let local = DataStore.localDocumentsDirectory
        try indexData.write(to: local.appendingPathComponent(indexFileName), options: [.atomic, .completeFileProtection])
        try metaData.write(to: local.appendingPathComponent(metaFileName), options: [.atomic, .completeFileProtection])

        if let cloud = DataStore.iCloudDocumentsDirectory {
            try? FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
            // Cloud writes use `.completeFileProtectionUnlessOpen` so the iCloud sync daemon can
            // upload while the device is locked, matching DataStore's cloud-write convention.
            try? indexData.write(to: cloud.appendingPathComponent(indexFileName), options: [.atomic, .completeFileProtectionUnlessOpen])
            try? metaData.write(to: cloud.appendingPathComponent(metaFileName), options: [.atomic, .completeFileProtectionUnlessOpen])
        }

        for url in fileURLs(legacyFileNames, local: local, cloud: DataStore.iCloudDocumentsDirectory) {
            try? FileManager.default.removeItemIfPresent(at: url)
        }

        onProgress("Done — \(variantCount) actionable variants indexed")
        return meta
    }

    // MARK: - Index Downloaded File

    /// Validate and index a finished download. Always deletes `tempFileURL`, on success or failure.
    static func indexDownload(
        at tempFileURL: URL,
        response: URLResponse,
        limits: Limits = Limits(),
        onProgress: @Sendable @escaping (String) -> Void
    ) throws -> (index: ClinVarIndex, sizeMB: Double) {
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        guard isCompleteDownload(response) else {
            throw ClinVarError.downloadFailed
        }

        // Check the size before the file is brought into memory
        let attributes = try FileManager.default.attributesOfItem(atPath: tempFileURL.path)
        guard let fileSize = attributes[.size] as? Int, fileSize <= limits.maxDownloadBytes else {
            throw ClinVarError.parseError
        }
        let sizeMB = Double(fileSize) / 1_048_576.0

        onProgress("Parsing ClinVar data (\(String(format: "%.0f", sizeMB))MB)...")

        let gzData = try Data(contentsOf: tempFileURL, options: .mappedIfSafe)
        let index = try streamDecompressAndBuildIndex(gzData, limits: limits, onProgress: onProgress)
        // An intact file with nothing usable in it (empty, or a changed format) must not
        // replace a working index
        guard !index.isEmpty else { throw ClinVarError.parseError }
        return (index, sizeMB)
    }

    // MARK: - Streaming Decompress + Index Build
    //
    // Decompresses gzip data in 64KB chunks, extracts lines from a rolling buffer,
    // and feeds each line to the index builder — never holding the full TSV in memory.

    static func streamDecompressAndBuildIndex(
        _ data: Data,
        limits: Limits = Limits(),
        onProgress: @Sendable @escaping (String) -> Void
    ) throws -> ClinVarIndex {
        // `withUnsafeBytes` is zero-based even when `data` is a slice
        try data.withUnsafeBytes { gzip in
            let deflate = gzip[try deflateRange(in: gzip)].bindMemory(to: UInt8.self)
            guard let source = deflate.baseAddress else { throw ClinVarError.parseError }

            let chunkSize = 65536
            let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { dstBuffer.deallocate() }

            // libcompression requires the same struct for init, process and destroy
            let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { stream.deallocate() }
            let initStatus = compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard initStatus == COMPRESSION_STATUS_OK else { throw ClinVarError.parseError }
            defer { compression_stream_destroy(stream) }

            stream.pointee.src_ptr = source
            stream.pointee.src_size = deflate.count

            var index: ClinVarIndex = [:]
            var severities: [String: String?] = [:]  // by significance text, which repeats across rows
            var columns: [Column?] = []  // which column to read at each position, from the header
            var fields = [Range<Int>?](repeating: nil, count: Column.allCases.count)
            var lineCount = 0
            var line: [UInt8] = []  // bytes of the line still being assembled
            var decompressedBytes = 0
            var checksum = crc32(0, nil, 0)

            func appendToLine(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) throws {
                guard bytes.count <= limits.maxLineBytes - line.count else { throw ClinVarError.parseError }
                line.append(contentsOf: bytes)
            }

            func finishLine() throws {
                lineCount += 1
                if lineCount == 1 {
                    columns = parseHeader(String(decoding: line, as: UTF8.self))
                } else {
                    line.withUnsafeBufferPointer { processRow($0, columns: columns, fields: &fields, severities: &severities, index: &index) }
                }
                line.removeAll(keepingCapacity: true)
                guard index.count <= limits.maxIndexEntries else { throw ClinVarError.parseError }

                if lineCount % 500_000 == 0 {
                    onProgress("Processed \(lineCount / 1_000_000)M lines...")
                }
            }

            onProgress("Filtering actionable variants...")

            var status = COMPRESSION_STATUS_OK
            while status != COMPRESSION_STATUS_END {
                stream.pointee.dst_ptr = dstBuffer
                stream.pointee.dst_size = chunkSize
                let remaining = stream.pointee.src_size

                status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard status != COMPRESSION_STATUS_ERROR else { throw ClinVarError.parseError }

                let produced = chunkSize - stream.pointee.dst_size
                // No progress without reaching the end means a truncated or stuck stream
                guard status == COMPRESSION_STATUS_END || produced > 0 || stream.pointee.src_size < remaining else {
                    throw ClinVarError.parseError
                }

                decompressedBytes += produced
                guard decompressedBytes <= limits.maxDecompressedBytes else { throw ClinVarError.parseError }

                checksum = crc32(checksum, dstBuffer, uInt(produced))

                let chunk = UnsafeBufferPointer(start: dstBuffer, count: produced)
                var start = 0
                while let newline = chunk[start...].firstIndex(of: UInt8(ascii: "\n")) {
                    try appendToLine(chunk[start..<newline])
                    try finishLine()
                    start = newline + 1
                }
                try appendToLine(chunk[start...])
            }

            // Final line without a trailing newline
            if !line.isEmpty { try finishLine() }

            // The trailer holds the CRC32 and length (mod 2^32) of the decompressed data. Checking the
            // input's last 8 bytes also rejects trailing junk or a second member, which were not indexed
            // (libcompression reports such input as consumed, so `src_size` can't detect it).
            func trailerWord(_ offset: Int) -> UInt32 {
                UInt32(littleEndian: gzip.loadUnaligned(fromByteOffset: gzip.count - offset, as: UInt32.self))
            }
            guard trailerWord(8) == UInt32(checksum),
                  trailerWord(4) == UInt32(truncatingIfNeeded: decompressedBytes) else {
                throw ClinVarError.parseError
            }

            return index
        }
    }

    /// Locate the deflate stream inside a gzip member (RFC 1952), bounds-checking every header field.
    private static func deflateRange(in gzip: UnsafeRawBufferPointer) throws -> Range<Int> {
        guard gzip.count > 18, gzip[0] == 0x1f, gzip[1] == 0x8b, gzip[2] == 0x08 else {
            throw ClinVarError.parseError
        }

        let trailerStart = gzip.count - 8  // CRC32 + ISIZE
        let flags = gzip[3]
        guard flags & 0xe0 == 0 else { throw ClinVarError.parseError } // reserved bits
        var offset = 10

        func skip(_ count: Int) throws {
            guard count <= trailerStart - offset else { throw ClinVarError.parseError }
            offset += count
        }
        func skipCString() throws {
            guard let nul = gzip[offset..<trailerStart].firstIndex(of: 0) else { throw ClinVarError.parseError }
            offset = nul + 1
        }

        if flags & 0x04 != 0 { // FEXTRA
            try skip(2)
            try skip(Int(gzip[offset - 2]) | (Int(gzip[offset - 1]) << 8))
        }
        if flags & 0x08 != 0 { try skipCString() } // FNAME
        if flags & 0x10 != 0 { try skipCString() } // FCOMMENT
        if flags & 0x02 != 0 { try skip(2) }       // FHCRC

        guard offset < trailerStart else { throw ClinVarError.parseError }
        return offset..<trailerStart
    }

    // MARK: - Process Single TSV Line
    //
    // Most rows are rejected, so fields are located and tested as bytes, and only a row
    // that passes the rsID, type, assembly, origin and letter filters is turned into strings.

    /// The columns the index reads.
    private enum Column: Int, CaseIterable {
        case rsid, type, significance, assembly, origin, gene, phenotypes, reviewStatus, submitters, alternate

        var header: String {
            switch self {
            case .rsid: "RS# (dbSNP)"
            case .type: "Type"
            case .significance: "ClinicalSignificance"
            case .assembly: "Assembly"
            case .origin: "Origin"
            case .gene: "GeneSymbol"
            case .phenotypes: "PhenotypeList"
            case .reviewStatus: "ReviewStatus"
            case .submitters: "NumberSubmitters"
            case .alternate: "AlternateAlleleVCF"
            }
        }
    }

    /// Map each position in the header to the column read there, ending at the last one needed.
    private static func parseHeader(_ line: String) -> [Column?] {
        let headerLine = line.hasPrefix("#") ? String(line.dropFirst()) : line
        var positions: [String: Int] = [:]
        for (i, col) in headerLine.split(separator: "\t").enumerated() {
            positions[col.trimmingCharacters(in: .whitespaces)] = i
        }

        let needed = Column.allCases.compactMap { column in positions[column.header].map { (column, $0) } }
        var columns = [Column?](repeating: nil, count: needed.map { $0.1 + 1 }.max() ?? 0)
        for (column, position) in needed { columns[position] = column }
        return columns
    }

    private typealias Field = Slice<UnsafeBufferPointer<UInt8>>

    /// Record where each needed column lies in `line`. A column the line is too short for stays nil.
    private static func locateFields(in line: UnsafeBufferPointer<UInt8>, columns: [Column?], fields: inout [Range<Int>?]) {
        for i in fields.indices { fields[i] = nil }
        var start = 0
        for column in columns {
            let end = line[start...].firstIndex(of: UInt8(ascii: "\t")) ?? line.count
            if let column { fields[column.rawValue] = start..<end }
            if end == line.count { return }
            start = end + 1
        }
    }

    /// `field` without surrounding whitespace, matching `trimmingCharacters(in: .whitespaces)`.
    private static func trimmed(_ field: Field) -> Field {
        var field = field
        while field.first == UInt8(ascii: " ") { field = field.dropFirst() }
        while field.last == UInt8(ascii: " ") { field = field.dropLast() }
        // Only a non-ASCII edge can still be whitespace (a no-break space, say)
        guard (field.first ?? 0) >= 0x80 || (field.last ?? 0) >= 0x80 else { return field }

        let scalars = String(decoding: field, as: UTF8.self).unicodeScalars
        func width(of whitespace: some Sequence<Unicode.Scalar>) -> Int {
            whitespace.prefix(while: CharacterSet.whitespaces.contains).reduce(0) { $0 + UTF8.width($1) }
        }
        let leading = width(of: scalars)
        guard leading < field.count else { return field.prefix(0) }
        return field.dropFirst(leading).dropLast(width(of: scalars.reversed()))
    }

    /// Bytes match like characters only in ASCII: a combining mark joins the character before it.
    private static func isASCII(_ bytes: some Sequence<UInt8>) -> Bool {
        bytes.allSatisfy { $0 < 0x80 }
    }

    private static func contains(_ field: Field, _ text: String) -> Bool {
        guard isASCII(field) else { return String(decoding: field, as: UTF8.self).contains(text) }
        let needle = text.utf8
        guard field.count >= needle.count else { return false }
        return (field.startIndex...(field.endIndex - needle.count)).contains { field[$0...].starts(with: needle) }
    }

    /// The index severity for a ClinicalSignificance value, or nil if it is not actionable.
    private static func severity(of significance: String) -> String? {
        // Compared term by term: "conflicting classifications of pathogenicity" means labs
        // disagree, so the words inside it must not count.
        let terms = Set(significance.lowercased()
            .split { ";,/".contains($0) }
            .map { $0.trimmingCharacters(in: .whitespaces) })
            .intersection(actionableSignificance)
        guard !terms.isEmpty else { return nil }
        if terms.contains("pathogenic") || terms.contains("likely pathogenic") { return "pathogenic" }
        if terms.contains("protective") { return "protective" }
        if terms.contains("drug response") { return "drug_response" }
        return "risk_factor"
    }

    private static let bases = Array("ACGT".utf8)

    private static func processRow(
        _ line: UnsafeBufferPointer<UInt8>,
        columns: [Column?],
        fields: inout [Range<Int>?],
        severities: inout [String: String?],
        index: inout ClinVarIndex
    ) {
        locateFields(in: line, columns: columns, fields: &fields)
        func field(_ column: Column) -> Field? {
            fields[column.rawValue].map { trimmed(line[$0]) }
        }
        func string(_ field: Field?) -> String {
            field.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }

        guard let rsidField = field(.rsid),
              !rsidField.isEmpty,
              !rsidField.elementsEqual("-1".utf8),
              !rsidField.elementsEqual("-".utf8) else { return }

        // Must be single nucleotide variant, in any letter case
        guard let type = field(.type),
              type.lazy.map({ UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0 ? $0 | 0x20 : $0 })
                  .elementsEqual("single nucleotide variant".utf8) else { return }

        // Only the GRCh37 row: consumer DNA files use that build, and a few positions have
        // another letter in GRCh38. Each variant is then counted once, not once per assembly.
        guard let assembly = field(.assembly), assembly.elementsEqual("GRCh37".utf8) else { return }

        // Origin filter
        if let origin = field(.origin),
           !origin.isEmpty && !contains(origin, "germline") && !origin.elementsEqual("not provided".utf8) { return }

        // Without a single letter ("na", or an ambiguity code) no reading can be matched.
        // It can equal the reference letter: GRCh37 itself carries some variants (Factor V Leiden).
        guard let altField = field(.alternate), altField.count == 1,
              let alt = altField.first, bases.contains(alt) else { return }

        // Must be actionable significance
        guard let sigField = field(.significance) else { return }
        let rawSig = string(sigField)
        let cached = severities[rawSig]
        let classified = cached ?? severity(of: rawSig)
        // Bounded, because the text comes from the download
        if cached == nil && severities.count < 1_000 && sigField.count <= 256 {
            severities.updateValue(classified, forKey: rawSig)
        }
        guard let severity = classified else { return }

        let rawRsid = string(rsidField)
        let rsid = rawRsid.hasPrefix("rs") ? rawRsid : "rs\(rawRsid)"
        let reviewStatus = string(field(.reviewStatus))

        // Clean conditions
        let phenotype = string(field(.phenotypes))
        let phenotypes = isASCII(phenotype.utf8)
            ? phenotype.utf8.split { $0 == UInt8(ascii: ";") || $0 == UInt8(ascii: "|") }.map { Substring($0) }
            : phenotype.split { $0 == ";" || $0 == "|" }
        let conditions = Set(
            phenotypes.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "not specified" && $0 != "not provided" }
        ).sorted()  // the first condition is part of a finding's saved key, so keep the order stable

        add(ClinVarEntry(
            gene: string(field(.gene)),
            severity: severity,
            conditions: Array(conditions.prefix(5)),
            reviewStars: reviewStars[reviewStatus] ?? 0,
            significance: rawSig,
            submissions: Int(string(field(.submitters))),
            alt: string(altField)
        ), to: &index[rsid, default: []])
    }

    /// One entry per letter at an rsid. Where ClinVar has two records of the same change,
    /// the pathogenic one is kept whole, then the better reviewed one, so conditions are
    /// never shown under another record's classification. Equal records pool conditions.
    private static func add(_ entry: ClinVarEntry, to entries: inout [ClinVarEntry]) {
        func rank(_ entry: ClinVarEntry) -> (Int, Int) {
            (entry.severity == "pathogenic" ? 1 : 0, entry.reviewStars)
        }
        guard let i = entries.firstIndex(where: { $0.alt == entry.alt }) else { return entries.append(entry) }
        let kept = entries[i]
        if rank(entry) > rank(kept) {
            entries[i] = entry
        } else if rank(entry) == rank(kept) && entry.significance == kept.significance {
            // Same classification and rating: neither condition list outranks the other.
            entries[i] = ClinVarEntry(
                gene: kept.gene,
                severity: kept.severity,
                conditions: Array(Set(kept.conditions + entry.conditions).sorted().prefix(5)),
                reviewStars: kept.reviewStars,
                significance: kept.significance,
                submissions: [kept.submissions, entry.submissions].compactMap { $0 }.max(),
                alt: kept.alt
            )
        }
    }

    // MARK: - Delete

    private static var managedFileURLs: [URL] {
        fileURLs(
            [indexFileName, metaFileName] + legacyFileNames,
            local: DataStore.localDocumentsDirectory,
            cloud: DataStore.iCloudDocumentsDirectory
        )
    }

    static func hasAnyFiles() -> Bool {
        anyFileExists(managedFileURLs)
    }

    @discardableResult
    static func deleteClinVar() -> Bool {
        let fm = FileManager.default
        var succeeded = true
        for url in managedFileURLs {
            do {
                try fm.removeItemIfPresent(at: url)
            } catch {
                logger.error("🧬 Failed to remove ClinVar file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
                succeeded = false
            }
        }
        return succeeded
    }
}

enum ClinVarError: Error, LocalizedError {
    case downloadFailed
    case serverBusy
    case parseError

    var errorDescription: String? {
        switch self {
        case .downloadFailed: "Failed to download ClinVar database"
        case .serverBusy: "The ClinVar server is busy. Try again later"
        case .parseError: "Failed to parse ClinVar data"
        }
    }
}

extension Notification.Name {
    static let clinvarDidChange = Notification.Name("MortalLoom.clinvarDidChange")
}
