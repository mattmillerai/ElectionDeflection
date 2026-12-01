import XCTest
import StoreKit
import StoreKitTest
@testable import ElectionDeflection

/// End-to-end purchase-path tests that run against a real StoreKit test session backed by
/// ElectionDeflection.storekit (copied into this test bundle's resources). Unlike
/// StoreKitServiceTests, nothing is mocked: products, purchases, and entitlements all come
/// from StoreKit, so the individual -> Family upgrade and the purchase guards are exercised
/// the way the app uses them.
///
/// If a test session cannot be created or products do not load (e.g. an environment without
/// StoreKitTest support), each test is skipped with a message rather than failed.
///
/// Every real StoreKit await runs under a deadline (`stepDeadline`, via `withStoreKitDeadline`).
/// On some simulator runtimes (seen on iOS 27 in CI) a StoreKit test session step can hang
/// forever without ever honoring cancellation; a step that misses the deadline skips the test
/// under the same policy, so the run moves on instead of stalling until the CI job times out.
@MainActor
final class StoreKitUpgradeSessionTests: XCTestCase {

    private var session: SKTestSession!
    private var service: StoreKitService!
    private var testDefaults: UserDefaults!

    /// Seconds a single StoreKit step may take before the test is skipped.
    private static let stepDeadline: TimeInterval = 30

    override func setUp() async throws {
        try await super.setUp()

        testDefaults = UserDefaults(suiteName: "StoreKitUpgradeSessionTests")!
        testDefaults.removePersistentDomain(forName: "StoreKitUpgradeSessionTests")
        // checkEntitlements() writes to the real SharedDataManager.shared.
        SharedDataManager.shared.isProTier = false

        do {
            session = try SKTestSession(configurationFileNamed: "ElectionDeflection")
        } catch {
            throw XCTSkip("SKTestSession could not be created from ElectionDeflection.storekit: \(error)")
        }
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()

        service = StoreKitService.makeForTesting(
            userDefaults: testDefaults,
            productFetcher: StoreKitProductFetcher(),
            storeSyncer: AppStoreSyncer(),
            entitlementChecker: StoreKitEntitlementChecker(),
            purchasePerformer: StoreKitPurchasePerformer()
        )
        try await withStoreKitDeadline("service.loadProducts()") { await self.service.loadProducts() }
        guard service.products.count == service.productIDs.count else {
            throw XCTSkip("StoreKit test session did not load all products (got \(service.products.count)): \(service.errorMessage ?? "no error")")
        }
    }

    override func tearDown() async throws {
        session?.clearTransactions()
        session = nil
        service = nil
        testDefaults?.removePersistentDomain(forName: "StoreKitUpgradeSessionTests")
        testDefaults = nil
        SharedDataManager.shared.isProTier = false
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// Resumes a continuation at most once, whichever of the work or the deadline gets there first.
    private final class ResumeOnce<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        /// Returns true if this call resumed the continuation.
        @discardableResult
        func resume(with result: Result<T, Error>) -> Bool {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            guard let pending else { return false }
            pending.resume(with: result)
            return true
        }
    }

    /// Runs one StoreKit step with a deadline. The step runs in an unstructured task and a
    /// timer races it, so a StoreKit await that hangs and ignores cancellation can't block the
    /// test (a task group would still wait for the hung child). On timeout the test is skipped.
    private func withStoreKitDeadline<T>(
        _ name: String,
        _ body: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        let seconds = Self.stepDeadline
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let gate = ResumeOnce(continuation)
            let work = Task { @MainActor in
                do {
                    gate.resume(with: .success(try await body()))
                } catch {
                    gate.resume(with: .failure(error))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                let skip = XCTSkip("StoreKit test session step '\(name)' did not finish within \(Int(seconds))s on this simulator runtime; skipping (environment lacks working StoreKitTest support)")
                if gate.resume(with: .failure(skip)) {
                    work.cancel()
                }
            }
        }
    }

    /// Buys `productID` directly through StoreKit (bypassing the service's guards) to set up
    /// a starting state, then refreshes the service's entitlement.
    private func buyDirectly(_ productID: String) async throws {
        guard let product = service.products.first(where: { $0.id == productID }) else {
            throw XCTSkip("Product \(productID) not loaded")
        }
        let result = try await withStoreKitDeadline("product.purchase()") { try await product.purchase() }
        guard case .success(let verification) = result, case .verified(let transaction) = verification else {
            throw XCTSkip("Setup purchase of \(productID) did not complete in the test session: \(result)")
        }
        try await withStoreKitDeadline("transaction.finish()") { await transaction.finish() }
        try await withStoreKitDeadline("service.checkEntitlements()") { await self.service.checkEntitlements() }
    }

    private func transactionCount() async throws -> Int {
        try await withStoreKitDeadline("Transaction.all") {
            var count = 0
            for await _ in Transaction.all { count += 1 }
            return count
        }
    }

    private func purchaseViaService(_ productID: String) async throws -> StoreKitService.PurchaseOutcome {
        try await withStoreKitDeadline("service.purchase(\(productID))") {
            await self.service.purchase(productID: productID)
        }
    }

    // MARK: - (a) Individual annual -> Family upgrade

    func testIndividualAnnualSubscriberCanUpgradeToFamily() async throws {
        try await buyDirectly(SharedConstants.proAnnualProductID)
        guard case .annual = service.subscriptionStatus else {
            return XCTFail("Expected .annual after buying individual annual, got \(service.subscriptionStatus)")
        }
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyAnnualProductID), .upgrade)

        let outcome = try await purchaseViaService(SharedConstants.proFamilyAnnualProductID)
        XCTAssertEqual(outcome, .success)

        XCTAssertTrue(service.isProTier)
        XCTAssertEqual(service.currentPlanProductID, SharedConstants.proFamilyAnnualProductID)
        guard case .familyAnnual = service.subscriptionStatus else {
            return XCTFail("Expected .familyAnnual after upgrade, got \(service.subscriptionStatus)")
        }

        // The raw StoreKit entitlement must also include an active Family subscription.
        let hasActiveFamily: Bool = try await withStoreKitDeadline("Transaction.currentEntitlements") {
            var hasActiveFamily = false
            for await result in Transaction.currentEntitlements {
                if case .verified(let transaction) = result,
                   transaction.productID == SharedConstants.proFamilyAnnualProductID,
                   transaction.revocationDate == nil {
                    hasActiveFamily = true
                }
            }
            return hasActiveFamily
        }
        XCTAssertTrue(hasActiveFamily, "No active Family entitlement in Transaction.currentEntitlements")
    }

    // MARK: - (b) Family subscriber cannot buy individual annual

    func testFamilySubscriberIsBlockedFromIndividualAnnual() async throws {
        try await buyDirectly(SharedConstants.proFamilyAnnualProductID)
        guard case .familyAnnual = service.subscriptionStatus else {
            return XCTFail("Expected .familyAnnual, got \(service.subscriptionStatus)")
        }
        let before = try await transactionCount()

        let outcome = try await purchaseViaService(SharedConstants.proAnnualProductID)

        XCTAssertEqual(outcome, .alreadyOwned)
        let after = try await transactionCount()
        XCTAssertEqual(after, before, "A blocked downgrade must not create a transaction")
        guard case .familyAnnual = service.subscriptionStatus else {
            return XCTFail("Status should remain .familyAnnual, got \(service.subscriptionStatus)")
        }
    }

    // MARK: - (c) Lifetime owner cannot buy subscriptions

    func testLifetimeOwnerIsBlockedFromSubscriptions() async throws {
        try await buyDirectly(SharedConstants.proLifetimeProductID)
        XCTAssertEqual(service.subscriptionStatus, .lifetime)
        let before = try await transactionCount()

        let annualOutcome = try await purchaseViaService(SharedConstants.proAnnualProductID)
        let familyOutcome = try await purchaseViaService(SharedConstants.proFamilyAnnualProductID)

        XCTAssertEqual(annualOutcome, .alreadyOwned)
        XCTAssertEqual(familyOutcome, .alreadyOwned)
        let after = try await transactionCount()
        XCTAssertEqual(after, before, "Blocked purchases must not create transactions")
        XCTAssertEqual(service.subscriptionStatus, .lifetime)
    }
}
