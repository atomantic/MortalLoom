import StoreKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.MeatSpaceTracker", category: "Store")

@MainActor @Observable
final class StoreManager {
    static let shared = StoreManager()

    private(set) var proProduct: Product?
    private(set) var isPro: Bool = false
    private(set) var purchaseInProgress: Bool = false

    static let proProductID = "net.shadowpuppet.MeatSpaceTracker.pro"

    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    /// Debug-only launch flag for screenshot/UI testing builds. Release binaries
    /// ignore this flag so the App Store binary cannot be tricked into bypassing
    /// the IAP via launch arguments.
    private let forceProEnabled: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-force-pro")
        #else
        return false
        #endif
    }()

    typealias ProductLoader = @Sendable () async throws -> [Product]

    enum PurchaseOutcome: Equatable, Sendable {
        case purchased
        case pending
        case cancelled
        case failed(String)
    }

    nonisolated static let genericPurchaseFailure = "The purchase couldn't be completed. Please try again."

    private(set) var productLoadFailed = false
    @ObservationIgnored private var isLoadingProducts = false
    @ObservationIgnored private let productLoader: ProductLoader

    private convenience init() {
        self.init(productLoader: { try await Product.products(for: [StoreManager.proProductID]) }, autoStart: true)
    }

    /// Internal so tests can inject a loader without touching StoreKit.
    init(productLoader: @escaping ProductLoader, autoStart: Bool) {
        self.productLoader = productLoader
        if forceProEnabled { isPro = true }
        guard autoStart else { return }
        transactionListener = listenForTransactions()
        Task { await loadProducts() }
        Task { await checkEntitlements() }
    }

    deinit {
        transactionListener?.cancel()
    }

    // MARK: - Products

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            let products = try await productLoader()
            proProduct = products.first { $0.id == Self.proProductID } ?? products.first
            productLoadFailed = proProduct == nil
            logger.info("🛒 loaded \(products.count, privacy: .public) products")
        } catch {
            productLoadFailed = true
            logger.error("🛒 failed to load products: \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Purchase

    func purchase() async -> PurchaseOutcome {
        guard let product = proProduct else {
            logger.warning("🛒 no product available to purchase")
            return .failed(Self.genericPurchaseFailure)
        }
        purchaseInProgress = true
        defer { purchaseInProgress = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await transaction.finish()
                isPro = true
                logger.info("🛒 purchase successful")
                return .purchased
            case .userCancelled:
                logger.info("🛒 purchase cancelled by user")
                return .cancelled
            case .pending:
                logger.info("🛒 purchase pending approval")
                return .pending
            @unknown default:
                return .failed(Self.genericPurchaseFailure)
            }
        } catch {
            logger.error("🛒 purchase failed: \(error.localizedDescription, privacy: .private)")
            return Self.outcome(forError: error)
        }
    }

    /// Pure mapping of a thrown purchase error to a user-facing outcome.
    nonisolated static func outcome(forError error: Error) -> PurchaseOutcome {
        if let storeError = error as? StoreKitError, case .userCancelled = storeError {
            return .cancelled
        }
        if let purchaseError = error as? Product.PurchaseError, case .purchaseNotAllowed = purchaseError {
            return .failed("Purchases aren't allowed on this device.")
        }
        if let storeError = error as? StoreKitError, case .networkError = storeError {
            return .failed("Couldn't reach the App Store. Check your connection and try again.")
        }
        return .failed(genericPurchaseFailure)
    }

    // MARK: - Restore

    /// Returns whether Pro is unlocked after the restore attempt.
    func restorePurchases() async -> Bool {
        do {
            try await AppStore.sync()
            await checkEntitlements()
            logger.info("🛒 restore complete isPro=\(self.isPro, privacy: .public)")
            return isPro
        } catch {
            logger.error("🛒 restore failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    // MARK: - Entitlements

    func checkEntitlements() async {
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.proProductID,
               transaction.revocationDate == nil {
                isPro = true
                return
            }
        }
        if !forceProEnabled {
            isPro = false
        }
    }

    // MARK: - Transaction Listener

    private func listenForTransactions() -> Task<Void, Never> {
        Task(priority: .background) { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self?.checkEntitlements()
                }
            }
        }
    }

    // MARK: - Verification

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error): throw error
        case .verified(let value): return value
        }
    }
}
