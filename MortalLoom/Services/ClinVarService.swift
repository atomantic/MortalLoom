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

    private static let actionableSignificance: Set<String> = [
        "pathogenic", "likely pathogenic", "pathogenic/likely pathogenic",
        "risk factor", "drug response", "association", "protective", "affects",
        "pathogenic, risk factor", "likely pathogenic, risk factor"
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

    private static let indexFileName = "clinvar-index.json"
    private static let metaFileName = "clinvar-meta.json"

    static var indexFileURL: URL {
        FileManager.default.newerOf(
            cloud: DataStore.iCloudDocumentsDirectory?.appendingPathComponent(indexFileName),
            local: DataStore.localDocumentsDirectory.appendingPathComponent(indexFileName)
        )
    }

    static var metaFileURL: URL {
        FileManager.default.newerOf(
            cloud: DataStore.iCloudDocumentsDirectory?.appendingPathComponent(metaFileName),
            local: DataStore.localDocumentsDirectory.appendingPathComponent(metaFileName)
        )
    }

    // MARK: - Status

    struct SyncStatus: Codable, Sendable {
        var synced: Bool
        var variantCount: Int?
        var syncedAt: String?
        var downloadSizeMB: Double?
    }

    static func getStatus() -> SyncStatus {
        guard let data = try? Data(contentsOf: metaFileURL),
              let status = try? JSONDecoder().decode(SyncStatus.self, from: data) else {
            return SyncStatus(synced: false)
        }
        return status
    }

    // MARK: - Load Index

    static func loadIndex() -> [String: ClinVarEntry]? {
        guard let data = try? Data(contentsOf: indexFileURL) else { return nil }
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
        let meta = SyncStatus(
            synced: true,
            variantCount: index.count,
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

        onProgress("Done — \(index.count) actionable variants indexed")
        return meta
    }

    // MARK: - Index Downloaded File

    /// Validate and index a finished download. Always deletes `tempFileURL`, on success or failure.
    static func indexDownload(
        at tempFileURL: URL,
        response: URLResponse,
        limits: Limits = Limits(),
        onProgress: @Sendable @escaping (String) -> Void
    ) throws -> (index: [String: ClinVarEntry], sizeMB: Double) {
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
    ) throws -> [String: ClinVarEntry] {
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

            var index: [String: ClinVarEntry] = [:]
            var headerColumns: [String: Int] = [:]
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
                processLine(String(decoding: line, as: UTF8.self), lineCount: lineCount, headerColumns: &headerColumns, index: &index)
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

    private static func processLine(
        _ line: String,
        lineCount: Int,
        headerColumns: inout [String: Int],
        index: inout [String: ClinVarEntry]
    ) {
        // Parse header
        if lineCount == 1 {
            let headerLine = line.hasPrefix("#") ? String(line.dropFirst()) : line
            for (i, col) in headerLine.split(separator: "\t").enumerated() {
                headerColumns[col.trimmingCharacters(in: .whitespaces)] = i
            }
            return
        }

        let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map { String($0) }

        guard let rsCol = headerColumns["RS# (dbSNP)"],
              rsCol < cols.count else { return }

        let rawRsid = cols[rsCol].trimmingCharacters(in: .whitespaces)
        if rawRsid.isEmpty || rawRsid == "-1" || rawRsid == "-" { return }
        let rsid = rawRsid.hasPrefix("rs") ? rawRsid : "rs\(rawRsid)"

        // Must be single nucleotide variant
        guard let typeCol = headerColumns["Type"],
              typeCol < cols.count,
              cols[typeCol].trimmingCharacters(in: .whitespaces).lowercased() == "single nucleotide variant" else { return }

        // Must be actionable significance
        guard let sigCol = headerColumns["ClinicalSignificance"],
              sigCol < cols.count else { return }
        let rawSig = cols[sigCol].trimmingCharacters(in: .whitespaces)
        let sigLower = rawSig.lowercased()
        let isActionable = actionableSignificance.contains(where: { sigLower.contains($0) })
        if !isActionable { return }

        // Assembly filter
        if let asmCol = headerColumns["Assembly"], asmCol < cols.count {
            let asm = cols[asmCol].trimmingCharacters(in: .whitespaces)
            if !asm.isEmpty && asm != "GRCh37" && asm != "GRCh38" { return }
        }

        // Origin filter
        if let origCol = headerColumns["Origin"], origCol < cols.count {
            let origin = cols[origCol].trimmingCharacters(in: .whitespaces)
            if !origin.isEmpty && !origin.contains("germline") && origin != "not provided" { return }
        }

        let gene = headerColumns["GeneSymbol"].flatMap { $0 < cols.count ? cols[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
        let phenotype = headerColumns["PhenotypeList"].flatMap { $0 < cols.count ? cols[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
        let reviewStatus = headerColumns["ReviewStatus"].flatMap { $0 < cols.count ? cols[$0].trimmingCharacters(in: .whitespaces) : nil } ?? ""
        let stars = reviewStars[reviewStatus] ?? 0

        // Determine severity
        var severity = "risk_factor"
        if sigLower.contains("pathogenic") { severity = "pathogenic" }
        else if sigLower.contains("protective") { severity = "protective" }
        else if sigLower.contains("drug response") { severity = "drug_response" }

        // Clean conditions
        let conditions = Array(Set(
            phenotype.split(separator: ";").flatMap { $0.split(separator: "|") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "not specified" && $0 != "not provided" }
        ).prefix(5))

        // Keep best entry per rsid (highest stars + pathogenic preference)
        if let existing = index[rsid] {
            let existingIsSevere = existing.severity == "pathogenic"
            let newIsSevere = severity == "pathogenic"
            if !newIsSevere && existingIsSevere { return }
            if stars < existing.reviewStars && !newIsSevere { return }
            // Merge conditions
            let merged = Array(Set(existing.conditions + conditions).prefix(8))
            index[rsid] = ClinVarEntry(
                gene: gene.isEmpty ? existing.gene : gene,
                severity: newIsSevere ? severity : existing.severity,
                conditions: merged,
                reviewStars: max(stars, existing.reviewStars),
                significance: rawSig,
                submissions: existing.submissions + 1
            )
        } else {
            index[rsid] = ClinVarEntry(
                gene: gene,
                severity: severity,
                conditions: conditions,
                reviewStars: stars,
                significance: rawSig,
                submissions: 1
            )
        }
    }

    // MARK: - Delete

    private static var managedFileURLs: [URL] {
        let local = DataStore.localDocumentsDirectory
        var urls = [
            local.appendingPathComponent(indexFileName),
            local.appendingPathComponent(metaFileName)
        ]
        if let cloud = DataStore.iCloudDocumentsDirectory {
            urls.append(cloud.appendingPathComponent(indexFileName))
            urls.append(cloud.appendingPathComponent(metaFileName))
        }
        return urls
    }

    static func hasAnyFiles() -> Bool {
        let fm = FileManager.default
        return managedFileURLs.contains { fm.fileExists(atPath: $0.path) }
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
