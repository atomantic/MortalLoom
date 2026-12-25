import SwiftUI
import UniformTypeIdentifiers

/// PDF bytes plus a suggested filename, used to drive the cross-platform export
/// UI. Identifiable so it can present a `.sheet(item:)` / `.fileExporter`.
struct PDFExport: Identifiable {
    let id = UUID()
    let data: Data
    let filename: String
}

/// Stages exported PDFs in a dedicated `pdf-exports/` subdirectory of the temp
/// directory so the share sheet can read them, and so stale copies left behind
/// by an interrupted share session can be purged without touching anything else.
/// Every entry point takes a `directory` so tests can use a private location.
enum PDFExportStaging {
    static let directoryName = "pdf-exports"
    static let fallbackFilename = "MortalLoomExport.pdf"
    /// Sessions older than this are assumed orphaned (no share sheet lives an hour).
    static let staleSessionAge: TimeInterval = 3600
    /// Complete protection, relaxed only while the file is already open (an
    /// in-flight AirPrint/share transfer may still be reading it after lock).
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]

    static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Reduces an arbitrary suggested name to a single path component. Anything
    /// that would resolve to the directory itself or its parent (`""`, `"/"`,
    /// `".."`, `"."`) falls back to a fixed name, so the write stays inside the
    /// staging directory.
    static func safeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent.replacingOccurrences(of: "\0", with: "")
        guard !base.isEmpty, base != ".", base != "..", base != "/" else { return fallbackFilename }
        return base
    }

    /// Removes the whole staging directory. It only ever contains PDFs written
    /// by this type, so nothing outside `pdf-exports/` is affected.
    static func purgeStale(in directory: URL = defaultDirectory) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes session directories whose modification date is older than `age`.
    /// Sessions younger than that are left alone, so a share or print that is
    /// still running is never deleted by a new export.
    static func purgeOldSessions(
        in directory: URL = defaultDirectory,
        olderThan age: TimeInterval = staleSessionAge,
        now: Date = Date()
    ) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true, let modified = values?.contentModificationDate,
                  now.timeIntervalSince(modified) > age else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Writes `data` into a fresh per-export session subdirectory under a
    /// sanitized name. Each session has its own directory so two exports with
    /// the same filename never share a path. Sessions older than
    /// `staleSessionAge` are purged first; younger ones are never touched. The
    /// launch purge (`purgeStale`) and `discard` on completion handle the rest.
    /// Returns the staged URL, or nil if the write failed.
    static func stage(_ data: Data, filename: String, in directory: URL = defaultDirectory) -> URL? {
        purgeOldSessions(in: directory)
        let session = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let url = session.appendingPathComponent(safeFilename(filename))
        guard (try? data.write(to: url, options: writeOptions)) != nil else {
            discard(url)
            return nil
        }
        return url
    }

    /// Removes only the session directory that `stage` created for `staged`.
    static func discard(_ staged: URL) {
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }
}

/// A `FileDocument` wrapping raw PDF bytes for the macOS file exporter. Mirrors
/// the JSON/markdown document wrappers used elsewhere in the app.
struct PDFFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    static var writableContentTypes: [UTType] { [.pdf] }

    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

extension View {
    /// Cross-platform PDF export. iOS presents the system share sheet — which
    /// offers AirPrint for PDFs — so the user can print or hand the report to
    /// any share target. macOS uses the standard file exporter, matching the
    /// rest of the app's export surfaces (Reports, Settings).
    func pdfExport(_ item: Binding<PDFExport?>) -> some View {
        modifier(PDFExportModifier(item: item))
    }
}

#if os(iOS)
import UIKit

private struct PDFExportModifier: ViewModifier {
    @Binding var item: PDFExport?

    func body(content: Content) -> some View {
        content.sheet(item: $item) { export in
            PDFActivityView(export: export)
                .ignoresSafeArea()
        }
    }
}

/// Wraps `UIActivityViewController` so a PDF can be shared (and AirPrinted). The
/// bytes are written to a temp file first so the share sheet shows a proper
/// filename and the Print activity gets a paginated PDF to render.
private struct PDFActivityView: UIViewControllerRepresentable {
    let export: PDFExport

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let staged = PDFExportStaging.stage(export.data, filename: export.filename)
        // Share the temp file URL (gives a filename + the Print/AirPrint path);
        // on the rare write failure, fall back to sharing the raw data.
        let controller = UIActivityViewController(
            activityItems: [staged ?? export.data],
            applicationActivities: nil
        )
        if let url = staged {
            // Reclaim the temp file once the share/print sheet finishes.
            controller.completionWithItemsHandler = { _, _, _, _ in
                PDFExportStaging.discard(url)
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#else

private struct PDFExportModifier: ViewModifier {
    @Binding var item: PDFExport?

    func body(content: Content) -> some View {
        content.fileExporter(
            isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }),
            document: item.map { PDFFileDocument(data: $0.data) },
            contentType: .pdf,
            defaultFilename: item?.filename ?? "GenomeReport"
        ) { _ in
            item = nil
        }
    }
}
#endif
