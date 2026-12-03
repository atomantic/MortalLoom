import XCTest
import StoreKit
@testable import MortalLoom

@MainActor
final class StoreManagerTests: XCTestCase {
    private struct LoadError: Error {}

    func testLoadFailureSetsFlag() async {
        let store = StoreManager(productLoader: { throw LoadError() }, autoStart: false)
        XCTAssertFalse(store.productLoadFailed)
        await store.loadProducts()
        XCTAssertTrue(store.productLoadFailed)
        XCTAssertNil(store.proProduct)
    }

    func testEmptyLoadSetsFlag() async {
        let store = StoreManager(productLoader: { [] }, autoStart: false)
        await store.loadProducts()
        XCTAssertTrue(store.productLoadFailed)
    }

    func testPurchaseWithoutProductFails() async {
        let store = StoreManager(productLoader: { [] }, autoStart: false)
        let outcome = await store.purchase()
        XCTAssertEqual(outcome, .failed(StoreManager.genericPurchaseFailure))
    }

    func testErrorMapping() {
        XCTAssertEqual(StoreManager.outcome(forError: StoreKitError.userCancelled), .cancelled)
        if case .failed(let msg) = StoreManager.outcome(forError: StoreKitError.networkError(URLError(.notConnectedToInternet))) {
            XCTAssertTrue(msg.contains("App Store"))
        } else { XCTFail("expected failed") }
        XCTAssertEqual(StoreManager.outcome(forError: LoadError()), .failed(StoreManager.genericPurchaseFailure))
    }
}
