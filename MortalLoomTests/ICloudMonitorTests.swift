import XCTest
@testable import MortalLoom

/// Coverage for `ICloudMonitor` (issue #58). The monitor drives an
/// `NSMetadataQuery` and posts `.dataDidSync` when iCloud delivers a newer
/// file. Unit coverage focuses on the observable contract that doesn't require
/// a provisioned iCloud container: initial state, the manual `syncNow()` path
/// (which resolves to a no-op merge when there's no cloud file), the
/// idempotent start/stop lifecycle, and that manual sync is safe.
///
/// DataStore is held in sample-data mode, which `reloadIfNeeded()` (reached via
/// `syncNow()`, and via the metadata query's gather callback in the lifecycle
/// test) short-circuits on — so nothing here reads from or writes to disk or the
/// iCloud container even on an iCloud-provisioned machine.
@MainActor
final class ICloudMonitorTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        await DataStore.shared.enableSampleDataMode()
        await DataStore.shared.setInMemory(.empty)
    }

    override func tearDown() async throws {
        await DataStore.shared.setInMemory(.empty)
        try await super.tearDown()
    }

    func testNotSyncingInitially() {
        // The host app may already be gathering metadata on its own monitor.
        let monitor = ICloudMonitor()
        XCTAssertFalse(monitor.isMonitoring)
        XCTAssertFalse(monitor.isSyncing)
    }

    func testOneExternalEventImmediatelyAfterAnOwnWriteStillReloads() async {
        // First callback models an own-write reread suppressed by the
        // revision comparator; the next is the only external notification.
        // Neither a second notification nor app foregrounding is required.
        var reads = 0
        let monitor = ICloudMonitor(debounceInterval: 0.01, reload: {
            reads += 1
            return reads == 2
        })
        defer { monitor.stop() }
        await monitor.syncNow()
        let didSync = expectation(forNotification: .dataDidSync, object: nil)
        monitor.scheduleReload()
        await fulfillment(of: [didSync], timeout: 2)
        XCTAssertEqual(reads, 2)
    }

    func testSyncNowResetsSyncingFlag() async {
        let monitor = ICloudMonitor()
        await monitor.syncNow()
        XCTAssertFalse(monitor.isSyncing,
                       "syncNow must clear isSyncing once the reload attempt finishes")
    }

    func testWaitingRetriesWithoutMetadataEventsAndStopsOnCancellation() async {
        var reads = 0
        let monitor = ICloudMonitor(reload: {
            reads += 1
            return reads == 2
        })
        let resumed = expectation(forNotification: .dataDidSync, object: nil)
        let task = Task { await monitor.retryWhileWaiting(initialDelay: .milliseconds(10)) }
        await fulfillment(of: [resumed], timeout: 2)
        task.cancel()
        await task.value
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(monitor.isSyncing)
    }

    private var accountAvailable = true

    func testIdentityResetRechecksAvailabilityAndRestartsMonitoring() async {
        let signedIn = XCTestExpectation(description: "initial availability")
        let signedOut = XCTestExpectation(description: "account change")
        let monitor = ICloudMonitor(debounceInterval: 0.01, availability: {
            (self.accountAvailable ? signedIn : signedOut).fulfill()
            return self.accountAvailable
        }, reload: { false })
        defer { monitor.stop() }
        monitor.start()
        await fulfillment(of: [signedIn], timeout: 2)
        XCTAssertTrue(monitor.isICloud)

        accountAvailable = false
        NotificationCenter.default.post(name: .cloudIdentityDidReset, object: nil)
        await fulfillment(of: [signedOut], timeout: 2)
        XCTAssertTrue(monitor.isMonitoring)
        XCTAssertFalse(monitor.isICloud)

        monitor.stop()
        NotificationCenter.default.post(name: .cloudIdentityDidReset, object: nil)
        XCTAssertFalse(monitor.isMonitoring)
    }

    func testStopIgnoresLateAvailabilityResult() async {
        let started = XCTestExpectation(description: "availability check began")
        let returned = XCTestExpectation(description: "availability check returned")
        var pending: [CheckedContinuation<Bool, Never>] = []
        let monitor = ICloudMonitor(availability: {
            let value: Bool = await withCheckedContinuation { continuation in
                pending.append(continuation)
                started.fulfill()
            }
            returned.fulfill()
            return value
        }, reload: { false })
        monitor.start()
        await fulfillment(of: [started], timeout: 2)
        monitor.stop()
        for continuation in pending { continuation.resume(returning: true) }
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertFalse(monitor.isICloud)
    }

    func testStartIsIdempotentAndStopResets() {
        let monitor = ICloudMonitor()
        monitor.start()
        XCTAssertTrue(monitor.isMonitoring, "start() must arm the monitor")

        // A second start() must be a guarded no-op — still monitoring, no crash.
        monitor.start()
        XCTAssertTrue(monitor.isMonitoring, "a redundant start() must leave the monitor armed")

        monitor.stop()
        XCTAssertFalse(monitor.isMonitoring, "stop() must disarm the monitor")

        // After stop, start() re-arms — proves stop() cleared the query handle.
        monitor.start()
        XCTAssertTrue(monitor.isMonitoring, "start() after stop() must re-arm the monitor")

        monitor.stop()
        XCTAssertFalse(monitor.isMonitoring)
    }
}
