import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// The one running ClinVar sync. It takes minutes, so its task, progress and error
/// live here rather than in the Genome page, which is discarded when the user leaves.
@MainActor
@Observable
final class ClinVarSync {
    static let shared = ClinVarSync()

    private(set) var progress = ""
    /// Why the last sync failed. Cleared when another one starts.
    private(set) var error: String?
    private var task: Task<Void, Never>?
    /// Left by an interrupted download. Held in memory only.
    private var resumeData: Data?

    private let downloader: ClinVarService.Downloader
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void

    var isSyncing: Bool { task != nil }

    init(
        downloader: @escaping ClinVarService.Downloader = ClinVarService.urlSessionDownloader,
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void = ClinVarSync.systemSetIdleTimerDisabled
    ) {
        self.downloader = downloader
        self.setIdleTimerDisabled = setIdleTimerDisabled
    }

    /// Start a sync, or join the one already running.
    @discardableResult
    func start() -> Task<Void, Never> {
        if let task { return task }
        progress = ""
        error = nil
        // A locked screen suspends the app and drops the download.
        setIdleTimerDisabled(true)
        let newTask = Task { await run() }
        task = newTask
        return newTask
    }

    func clearError() {
        error = nil
    }

    private func run() async {
        defer {
            task = nil
            setIdleTimerDisabled(false)
        }
        do {
            _ = try await ClinVarService.syncClinVar(resumeData: resumeData, downloader: downloader) { message in
                Task { @MainActor in self.progress = message }
            }
            resumeData = nil
            NotificationCenter.default.post(name: .clinvarDidChange, object: nil)
        } catch {
            if let newResumeData = (error as? URLError)?.downloadTaskResumeData {
                resumeData = newResumeData
            } else if !ClinVarService.isConnectivityFailure(error), error as? ClinVarError != .serverBusy {
                resumeData = nil
            }
            self.error = "ClinVar sync failed: \(error.localizedDescription)"
        }
    }

    private static func systemSetIdleTimerDisabled(_ disabled: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = disabled
        #endif
    }
}
