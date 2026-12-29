import XCTest
import StoreKit
#if os(macOS)
import SwiftUI
#endif
@testable import MortalLoom

@MainActor
final class StoreManagerTests: XCTestCase {
    private struct LoadError: Error {}

    #if os(macOS)
    func testSettingsCanRenderWithoutTheMainWindow() {
        let store = StoreManager(productLoader: { [] }, autoStart: false)
        let settings = MortalLoomApp.settingsWindow(store: store).frame(width: 920, height: 700)
        // Render the separate scene including its Pro column without a
        // ContentView ancestor, an attached window, or a StoreKit request.
        let host = NSHostingView(rootView: settings)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize, NSSize(width: 920, height: 700))
    }
    #endif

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
