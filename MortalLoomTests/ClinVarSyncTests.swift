import XCTest
@testable import MortalLoom

/// Resume, fallback and lifecycle behavior with an injected downloader. No download
/// here reaches indexing with a valid file, so nothing is written to Documents.
@MainActor
final class ClinVarSyncTests: XCTestCase {

    private final class Fake: @unchecked Sendable {
        enum Outcome {
            case status(Int)
            case failure(any Error)
        }

        private let lock = NSLock()
        private var outcomes: [Outcome]
        private var received: [Data?] = []
        private var files: [URL] = []

        init(_ outcomes: [Outcome]) { self.outcomes = outcomes }

        var resumeDataReceived: [Data?] { lock.withLock { received } }
        var filesLeft: [URL] { lock.withLock { files }.filter { FileManager.default.fileExists(atPath: $0.path) } }

        var downloader: ClinVarService.Downloader {
            { url, resumeData in
                let outcome = self.lock.withLock {
                    self.received.append(resumeData)
                    return self.outcomes.removeFirst()
                }
                switch outcome {
                case .failure(let error):
                    throw error
                case .status(let status):
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try Data("not gzip".utf8).write(to: file)
                    self.lock.withLock { self.files.append(file) }
                    return (file, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
            }
        }
    }

    private let saved = Data("saved".utf8)

    private func interrupted(_ resumeData: Data) -> Fake.Outcome {
        .failure(URLError(.networkConnectionLost, userInfo: [NSURLSessionDownloadTaskResumeData: resumeData]))
    }

    // MARK: - Resume and fallback

    func testResumedDownloadAcceptsPartialContentStatus() async throws {
        let fake = Fake([.status(206)])

        let (file, response) = try await ClinVarService.download(resumeData: saved, using: fake.downloader)
        defer { try? FileManager.default.removeItem(at: file) }

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(fake.resumeDataReceived, [saved])
    }

    func testUnusableResumeFallsBackToFreshDownload() async throws {
        for outcome in [Fake.Outcome.status(416), .failure(URLError(.badServerResponse))] {
            let fake = Fake([outcome, .status(200)])

            let (file, _) = try await ClinVarService.download(resumeData: saved, using: fake.downloader)

            XCTAssertEqual(fake.resumeDataReceived, [saved, nil])
            XCTAssertEqual(fake.filesLeft, [file])
            try FileManager.default.removeItem(at: file)
        }
    }

    func testBusyServerKeepsResumeDataForTheNextAttempt() async {
        let fake = Fake([interrupted(saved), .status(503), .status(206)])
        let sync = ClinVarSync(downloader: fake.downloader, setIdleTimerDisabled: { _ in })

        for _ in 0..<3 { await sync.start().value }

        XCTAssertEqual(fake.resumeDataReceived, [nil, saved, saved])
        XCTAssertTrue(fake.filesLeft.isEmpty)
    }

    // MARK: - Sync lifecycle

    func testRetryResumesAndKeepsResumeDataWhileOffline() async {
        let newer = Data("newer".utf8)
        let fake = Fake([
            interrupted(saved),
            .failure(URLError(.notConnectedToInternet)),
            interrupted(newer),
            .status(206),
            .status(500)
        ])
        let sync = ClinVarSync(downloader: fake.downloader, setIdleTimerDisabled: { _ in })

        for _ in 0..<5 { await sync.start().value }

        // A finished download, even an unreadable one, leaves nothing to resume
        XCTAssertEqual(fake.resumeDataReceived, [nil, saved, saved, newer, nil])
        XCTAssertTrue(fake.filesLeft.isEmpty)
    }

    func testSecondStartJoinsAndIdleTimerIsRestoredOnFailure() async {
        let fake = Fake([.failure(URLError(.timedOut)), .failure(URLError(.timedOut))])
        var idleTimerCalls: [Bool] = []
        let sync = ClinVarSync(downloader: fake.downloader, setIdleTimerDisabled: { idleTimerCalls.append($0) })

        let first = sync.start()
        let second = sync.start()
        XCTAssertTrue(sync.isSyncing)
        XCTAssertEqual(idleTimerCalls, [true])
        await first.value
        await second.value

        XCTAssertFalse(sync.isSyncing)
        XCTAssertNotNil(sync.error)
        XCTAssertEqual(idleTimerCalls, [true, false])
        XCTAssertEqual(fake.resumeDataReceived.count, 1)

        let retry = sync.start()
        XCTAssertNil(sync.error)
        await retry.value
    }
}
