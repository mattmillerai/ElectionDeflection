import XCTest
import StoreKit
@testable import ElectionDeflection

// MARK: - Mocks

final class MockProductFetcher: ProductFetching, @unchecked Sendable {
    var shouldThrow = false
    var errorToThrow: Error?
    var productsToReturn: [Product] = []

    func products(for identifiers: Set<String>) async throws -> [Product] {
        if let error = errorToThrow { throw error }
        if shouldThrow { throw NSError(domain: "test", code: 1) }
        return productsToReturn
    }
}

final class MockStoreSyncer: StoreSyncing, @unchecked Sendable {
    var shouldThrow = false
    var syncCalled = false
    
    func sync() async throws {
        syncCalled = true
        if shouldThrow { throw NSError(domain: "test", code: 2) }
    }
}

final class MockPurchasePerformer: PurchasePerforming, @unchecked Sendable {
    var errorToThrow: Error?
    var purchaseCalled = false

    func purchase(_ product: Product) async throws -> Product.PurchaseResult {
        purchaseCalled = true
        if let error = errorToThrow { throw error }
        // Default: cannot return a real PurchaseResult without StoreKitTest session
        // Tests that need specific results should use errorToThrow to test error paths
        throw NSError(domain: "MockPurchasePerformer", code: 0, userInfo: [NSLocalizedDescriptionKey: "No mock result configured"])
    }
}

final class MockEntitlementChecker: EntitlementChecking, @unchecked Sendable {
    var isEntitledToReturn = false
    var detailToReturn: EntitlementDetail?
    var willAutoRenewToReturn: Bool?
    var checkCalled = false

    func isEntitled(productIDs: Set<String>) async -> Bool {
        checkCalled = true
        return isEntitledToReturn
    }

    func entitlementDetail(productIDs: Set<String>) async -> EntitlementDetail? {
        checkCalled = true
        return detailToReturn
    }

    func willAutoRenew(productID: String) async -> Bool? {
        willAutoRenewToReturn
    }
}

@MainActor
final class StoreKitServiceTests: XCTestCase {

    private var testDefaults: UserDefaults!
    private var mockFetcher: MockProductFetcher!
    private var mockSyncer: MockStoreSyncer!
    private var mockChecker: MockEntitlementChecker!
    private var mockPurchaser: MockPurchasePerformer!

    override func setUp() {
        super.setUp()
        testDefaults = UserDefaults(suiteName: "StoreKitServiceTests")!
        testDefaults.removePersistentDomain(forName: "StoreKitServiceTests")

        mockFetcher = MockProductFetcher()
        mockSyncer = MockStoreSyncer()
        mockChecker = MockEntitlementChecker()
        mockPurchaser = MockPurchasePerformer()

        // Reset shared data manager state. checkEntitlements()/updateProTierStatus()
        // always write to the real SharedDataManager.shared (App Group suite) rather
        // than an injected instance, so these have to be reset directly rather than
        // through testDefaults.
        SharedDataManager.shared.isProTier = false
        SharedDataManager.shared.clearProEntitlementSnapshot()
        SharedDataManager.shared.preferKeywordFiltering = SharedConstants.defaultPreferKeywordFiltering
    }

    override func tearDown() {
        testDefaults.removePersistentDomain(forName: "StoreKitServiceTests")
        testDefaults = nil
        mockFetcher = nil
        mockSyncer = nil
        mockChecker = nil
        mockPurchaser = nil
        SharedDataManager.shared.isProTier = false
        SharedDataManager.shared.clearProEntitlementSnapshot()
        SharedDataManager.shared.preferKeywordFiltering = SharedConstants.defaultPreferKeywordFiltering
        super.tearDown()
    }

    private func makeService() -> StoreKitService {
        StoreKitService.makeForTesting(
            userDefaults: testDefaults,
            productFetcher: mockFetcher,
            storeSyncer: mockSyncer,
            entitlementChecker: mockChecker,
            purchasePerformer: mockPurchaser
        )
    }

    // MARK: - Product ID Alignment

    func testProductIDsMatchSharedConstants() {
        let service = makeService()
        XCTAssertTrue(service.productIDs.contains(SharedConstants.proAnnualProductID))
        XCTAssertTrue(service.productIDs.contains(SharedConstants.proLifetimeProductID))
    }

    // MARK: - Family Annual Tier

    func testFamilyProductIDInProductIDSet() {
        let service = makeService()
        XCTAssertEqual(SharedConstants.proFamilyAnnualProductID, "com.millermedia.ElectionDeflection.pro.family.annual")
        XCTAssertTrue(service.productIDs.contains(SharedConstants.proFamilyAnnualProductID))
        XCTAssertEqual(service.productIDs.count, 5)
    }

    func testFamilyEntitlementUnlocksPro() async {
        let service = makeService()
        let renewalDate = Date().addingTimeInterval(365 * 24 * 60 * 60)
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proFamilyAnnualProductID,
            expirationDate: renewalDate
        )

        await service.checkEntitlements()

        XCTAssertTrue(service.isProTier)
        XCTAssertTrue(SharedDataManager.shared.isProTier)
        XCTAssertEqual(service.subscriptionStatus, .familyAnnual(renewalDate: renewalDate))
        XCTAssertEqual(service.subscriptionStatus.displayLabel, "Pro — Family Annual")
        XCTAssertTrue(service.subscriptionStatus.isSubscription)
    }

    func testFamilyExpiryRelocksPro() async {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proFamilyAnnualProductID,
            expirationDate: Date().addingTimeInterval(86_400)
        )
        await service.checkEntitlements()
        XCTAssertTrue(service.isProTier)

        // Expired or revoked (e.g. family organizer stopped sharing): checker reports nothing.
        mockChecker.detailToReturn = nil
        await service.checkEntitlements()

        XCTAssertFalse(service.isProTier)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
        XCTAssertEqual(service.subscriptionStatus, .none)
    }

    func testLifetimeStillWinsAndIndividualAnnualUnchanged() async {
        let service = makeService()
        let renewalDate = Date().addingTimeInterval(86_400)
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: renewalDate
        )
        await service.checkEntitlements()
        XCTAssertEqual(service.subscriptionStatus, .annual(renewalDate: renewalDate))
        XCTAssertTrue(service.subscriptionStatus.isSubscription)

        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proLifetimeProductID,
            expirationDate: nil
        )
        await service.checkEntitlements()
        XCTAssertEqual(service.subscriptionStatus, .lifetime)
        XCTAssertFalse(service.subscriptionStatus.isSubscription)
    }

    func testFamilyPurchaseBlockedWhenAlreadyPro() async {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proFamilyAnnualProductID,
            expirationDate: Date().addingTimeInterval(86_400)
        )
        await service.checkEntitlements()

        let outcome = await service.purchase(productID: SharedConstants.proFamilyAnnualProductID)
        XCTAssertEqual(outcome, .alreadyOwned)
    }

    // MARK: - Individual -> Family Upgrade

    private func setEntitlement(_ productID: String, expires: Date? = Date().addingTimeInterval(86_400)) async -> StoreKitService {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(productID: productID, expirationDate: expires)
        await service.checkEntitlements()
        return service
    }

    func testEligibilityForIndividualAnnualSubscriber() async {
        let service = await setEntitlement(SharedConstants.proAnnualProductID)
        XCTAssertEqual(service.currentPlanProductID, SharedConstants.proAnnualProductID)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proAnnualProductID), .currentPlan)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyAnnualProductID), .upgrade)
    }

    func testEligibilityForFamilySubscriber() async {
        let service = await setEntitlement(SharedConstants.proFamilyAnnualProductID)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyAnnualProductID), .currentPlan)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proAnnualProductID), .blocked(.downgrade))
    }

    func testEligibilityForFreeUser() async {
        let service = await setEntitlement(SharedConstants.proAnnualProductID)
        mockChecker.detailToReturn = nil
        await service.checkEntitlements()
        XCTAssertNil(service.currentPlanProductID)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyAnnualProductID), .allowed)
    }

    func testPurchaseWithActiveIndividualAttemptsFamilyPurchase() async {
        let service = await setEntitlement(SharedConstants.proAnnualProductID)
        // Product objects cannot be constructed without a StoreKit session, so an unknown product
        // yields .failed — but crucially not .alreadyOwned, i.e. eligibility let the upgrade through.
        let outcome = await service.purchase(productID: SharedConstants.proFamilyAnnualProductID)
        XCTAssertNotEqual(outcome, .alreadyOwned)
        XCTAssertEqual(outcome, .failed)
    }

    func testPurchaseIndividualWhileFamilyIsBlocked() async {
        let service = await setEntitlement(SharedConstants.proFamilyAnnualProductID)
        let outcome = await service.purchase(productID: SharedConstants.proAnnualProductID)
        XCTAssertEqual(outcome, .alreadyOwned)
        XCTAssertFalse(mockPurchaser.purchaseCalled)
    }

    func testPurchaseCurrentIndividualPlanIsBlocked() async {
        let service = await setEntitlement(SharedConstants.proAnnualProductID)
        let outcome = await service.purchase(productID: SharedConstants.proAnnualProductID)
        XCTAssertEqual(outcome, .alreadyOwned)
        XCTAssertFalse(mockPurchaser.purchaseCalled)
    }

    func testCachedDisplayDataForFamilyProduct() {
        testDefaults.set([
            SharedConstants.proFamilyAnnualProductID: [
                "displayName": "Pro Family Annual",
                "description": "Share with up to 5 family members",
                "displayPrice": "$19.99"
            ]
        ], forKey: StoreKitService.cacheKey)
        let data = makeService().cachedDisplayData(for: SharedConstants.proFamilyAnnualProductID)
        XCTAssertEqual(data?.displayPrice, "$19.99")
    }

    func testStoreKitConfigListsFamilyProductInSameGroup() throws {
        // Dev-only .storekit file is not bundled into the test host; read it from the source tree.
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ElectionDeflection/ElectionDeflection.storekit")
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let groups = try XCTUnwrap(json["subscriptionGroups"] as? [[String: Any]])
        let subs = try XCTUnwrap(groups.first?["subscriptions"] as? [[String: Any]])
        let family = try XCTUnwrap(subs.first { $0["productID"] as? String == SharedConstants.proFamilyAnnualProductID })
        let individual = try XCTUnwrap(subs.first { $0["productID"] as? String == SharedConstants.proAnnualProductID })
        XCTAssertEqual(family["subscriptionGroupID"] as? String, SharedConstants.subscriptionGroupID)
        XCTAssertEqual(family["familyShareable"] as? Bool, true)
        XCTAssertEqual(family["displayPrice"] as? String, "19.99")
        XCTAssertEqual(family["recurringSubscriptionPeriod"] as? String, "P1Y")
        XCTAssertEqual(individual["familyShareable"] as? Bool, false)
        XCTAssertEqual(individual["displayPrice"] as? String, "9.99")
        XCTAssertLessThan(try XCTUnwrap(family["groupNumber"] as? Int), try XCTUnwrap(individual["groupNumber"] as? Int))
        // Lifetime is a NonConsumable under top-level "products"; live App Store Connect has it not family-shareable.
        let products = try XCTUnwrap(json["products"] as? [[String: Any]])
        let lifetime = try XCTUnwrap(products.first { $0["productID"] as? String == SharedConstants.proLifetimeProductID })
        XCTAssertEqual(lifetime["type"] as? String, "NonConsumable")
        XCTAssertEqual(lifetime["familyShareable"] as? Bool, false)
    }

    // MARK: - Family Lifetime / Family Upgrade

    func testFamilyLifetimeProductIDsInProductIDSet() {
        let service = makeService()
        XCTAssertEqual(SharedConstants.proFamilyLifetimeProductID, "com.millermedia.ElectionDeflection.pro.family.lifetime")
        XCTAssertEqual(SharedConstants.proFamilyUpgradeProductID, "com.millermedia.ElectionDeflection.pro.family.upgrade")
        XCTAssertTrue(service.productIDs.contains(SharedConstants.proFamilyLifetimeProductID))
        XCTAssertTrue(service.productIDs.contains(SharedConstants.proFamilyUpgradeProductID))
    }

    func testStoreKitConfigDeclaresFamilyLifetimeProducts() throws {
        // Dev-only .storekit file is not bundled into the test host; read it from the source tree.
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ElectionDeflection/ElectionDeflection.storekit")
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let products = try XCTUnwrap(json["products"] as? [[String: Any]])
        func product(_ id: String) throws -> [String: Any] {
            try XCTUnwrap(products.first { $0["productID"] as? String == id }, "missing \(id)")
        }

        let lifetime = try product(SharedConstants.proLifetimeProductID)
        XCTAssertEqual(lifetime["displayPrice"] as? String, "29.99")
        XCTAssertEqual(lifetime["familyShareable"] as? Bool, false)

        let familyLifetime = try product(SharedConstants.proFamilyLifetimeProductID)
        XCTAssertEqual(familyLifetime["displayPrice"] as? String, "59.99")
        XCTAssertEqual(familyLifetime["familyShareable"] as? Bool, true)
        XCTAssertEqual(familyLifetime["type"] as? String, "NonConsumable")

        let upgrade = try product(SharedConstants.proFamilyUpgradeProductID)
        XCTAssertEqual(upgrade["displayPrice"] as? String, "29.99")
        XCTAssertEqual(upgrade["familyShareable"] as? Bool, true)
        XCTAssertEqual(upgrade["type"] as? String, "NonConsumable")

        // en-US names must match App Store Connect exactly.
        func localization(_ product: [String: Any]) throws -> [String: Any] {
            let localizations = try XCTUnwrap(product["localizations"] as? [[String: Any]])
            return try XCTUnwrap(localizations.first { $0["locale"] as? String == "en_US" })
        }
        XCTAssertEqual(familyLifetime["referenceName"] as? String, "Pro Family Lifetime")
        XCTAssertEqual(try localization(familyLifetime)["displayName"] as? String, "Pro Family Lifetime")
        XCTAssertEqual(try localization(familyLifetime)["description"] as? String,
                       "Pro forever for your whole family via Family Sharing")
        XCTAssertEqual(upgrade["referenceName"] as? String, "Pro Family Upgrade")
        let upgradeName = try XCTUnwrap(try localization(upgrade)["displayName"] as? String)
        XCTAssertEqual(upgradeName, "Family Upgrade (Lifetime owners)")
        XCTAssertLessThanOrEqual(upgradeName.count, 35, "App Store Connect display name limit")
        XCTAssertEqual(try localization(upgrade)["description"] as? String,
                       "Share Pro with your family. Requires Lifetime.")
    }

    func testFamilyLifetimeEntitlementUnlocksProWithFamilyStatus() async {
        for (productID, shared) in [(SharedConstants.proFamilyLifetimeProductID, false),
                                    (SharedConstants.proFamilyLifetimeProductID, true),
                                    (SharedConstants.proFamilyUpgradeProductID, false),
                                    (SharedConstants.proFamilyUpgradeProductID, true)] {
            let service = makeService()
            mockChecker.detailToReturn = EntitlementDetail(productID: productID, expirationDate: nil, isFamilyShared: shared)
            await service.checkEntitlements()

            XCTAssertTrue(service.isProTier, productID)
            XCTAssertTrue(SharedDataManager.shared.isProTier, productID)
            XCTAssertEqual(service.subscriptionStatus, .familyLifetime, productID)
            XCTAssertEqual(service.subscriptionStatus.displayLabel, "Pro — Family Lifetime")
            XCTAssertFalse(service.subscriptionStatus.isSubscription)
            XCTAssertFalse(service.isLapsedSubscriber)
            XCTAssertEqual(SharedDataManager.shared.proEntitlementSnapshot.productID, productID)
            XCTAssertFalse(service.shouldOfferFamilyLifetime)
            XCTAssertFalse(service.shouldOfferFamilyUpgrade)
        }
    }

    func testFamilyUpgradeRevokedLifetimeRelocksPro() async {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(productID: SharedConstants.proFamilyUpgradeProductID, expirationDate: nil)
        await service.checkEntitlements()
        XCTAssertTrue(service.isProTier)

        // Lifetime refunded: the policy no longer counts the purchased upgrade, so nothing wins.
        mockChecker.detailToReturn = nil
        await service.checkEntitlements()
        XCTAssertFalse(service.isProTier)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
        XCTAssertNil(SharedDataManager.shared.proEntitlementSnapshot.productID)
        XCTAssertEqual(service.subscriptionStatus, .none)
    }

    func testExistingStatusLabelsUnchanged() {
        XCTAssertEqual(StoreKitService.SubscriptionStatus.lifetime.displayLabel, "Pro — Lifetime")
        XCTAssertEqual(StoreKitService.SubscriptionStatus.annual(renewalDate: Date()).displayLabel, "Pro — Annual")
        XCTAssertEqual(StoreKitService.SubscriptionStatus.familyAnnual(renewalDate: Date()).displayLabel, "Pro — Family Annual")
    }

    func testFamilyOffersForLifetimeOwner() async {
        let service = await setEntitlement(SharedConstants.proLifetimeProductID, expires: nil)
        XCTAssertEqual(service.subscriptionStatus, .lifetime)
        XCTAssertEqual(service.shouldOfferFamilyUpgrade, SharedConstants.familyLifetimeOffersEnabled)
        XCTAssertFalse(service.shouldOfferFamilyLifetime)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyUpgradeProductID), .allowed)
        XCTAssertEqual(service.eligibility(for: SharedConstants.proFamilyLifetimeProductID), .blocked(.lifetimeOwned))
    }

    func testFamilyOffersForFreeAndIndividualAnnual() async {
        let free = makeService()
        await free.checkEntitlements()
        XCTAssertEqual(free.shouldOfferFamilyLifetime, SharedConstants.familyLifetimeOffersEnabled)
        XCTAssertFalse(free.shouldOfferFamilyUpgrade)

        let annual = await setEntitlement(SharedConstants.proAnnualProductID)
        XCTAssertEqual(annual.shouldOfferFamilyLifetime, SharedConstants.familyLifetimeOffersEnabled)
        XCTAssertFalse(annual.shouldOfferFamilyUpgrade)
    }

    func testFamilyLifetimeOfferForFamilyAnnualFollowsAutoRenew() async {
        mockChecker.willAutoRenewToReturn = true
        var service = await setEntitlement(SharedConstants.proFamilyAnnualProductID)
        XCTAssertEqual(service.familyAnnualWillAutoRenew, true)
        XCTAssertFalse(service.shouldOfferFamilyLifetime)

        mockChecker.willAutoRenewToReturn = nil
        service = await setEntitlement(SharedConstants.proFamilyAnnualProductID)
        XCTAssertFalse(service.shouldOfferFamilyLifetime)

        mockChecker.willAutoRenewToReturn = false
        await service.refreshFamilyAnnualRenewalStatus()
        XCTAssertEqual(service.familyAnnualWillAutoRenew, false)
        XCTAssertEqual(service.shouldOfferFamilyLifetime, SharedConstants.familyLifetimeOffersEnabled)
    }

    func testFamilyUpgradePurchaseBlockedWithoutLifetime() async {
        let service = await setEntitlement(SharedConstants.proAnnualProductID)
        let outcome = await service.purchase(productID: SharedConstants.proFamilyUpgradeProductID)
        XCTAssertEqual(outcome, .alreadyOwned)
        XCTAssertFalse(mockPurchaser.purchaseCalled)
    }

    func testFamilyUpgradePurchaseAllowedForLifetimeOwner() async {
        let service = await setEntitlement(SharedConstants.proLifetimeProductID, expires: nil)
        // No Product objects without a StoreKit session: .failed, but not .alreadyOwned, i.e.
        // eligibility let the purchase through. (Product.purchase() itself is not called here.)
        let outcome = await service.purchase(productID: SharedConstants.proFamilyUpgradeProductID)
        XCTAssertEqual(outcome, .failed)
    }

    // MARK: - Load Products

    func testLoadProductsEmpty() async {
        let service = makeService()

        // MockProductFetcher returns empty array by default.
        // Empty products should set an error message (products not yet available).

        await service.loadProducts()

        XCTAssertFalse(service.isLoading)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertTrue(service.products.isEmpty)
    }

    func testLoadProductsError() async {
        mockFetcher.shouldThrow = true
        let service = makeService()
        
        await service.loadProducts()
        
        XCTAssertFalse(service.isLoading)
        XCTAssertEqual(service.errorMessage, StoreKitService.loadErrorMessage)
    }

    // MARK: - Restore Purchases (Story 2.6 Logic Tests)

    func testRestorePurchases_Success_Restored() async {
        let service = makeService()

        // Setup: Sync succeeds, entitlement check finds pro tier
        mockSyncer.shouldThrow = false
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: Date().addingTimeInterval(365 * 24 * 60 * 60)
        )

        let outcome = await service.restorePurchases()

        XCTAssertTrue(mockSyncer.syncCalled, "AppStore.sync() should be called")
        XCTAssertTrue(mockChecker.checkCalled, "Entitlements should be checked")
        XCTAssertEqual(outcome, .restored)
        XCTAssertTrue(service.isProTier)
        XCTAssertTrue(SharedDataManager.shared.isProTier)
    }

    func testRestorePurchases_Success_NoPurchaseFound() async {
        let service = makeService()

        // Setup: Sync succeeds, entitlement check finds NO pro tier
        mockSyncer.shouldThrow = false
        mockChecker.detailToReturn = nil

        let outcome = await service.restorePurchases()

        XCTAssertTrue(mockSyncer.syncCalled)
        XCTAssertTrue(mockChecker.checkCalled)
        XCTAssertEqual(outcome, .noPurchaseFound)
        XCTAssertFalse(service.isProTier)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
    }

    func testRestorePurchases_Failure_SyncThrows() async {
        let service = makeService()
        
        // Setup: Sync throws error
        mockSyncer.shouldThrow = true
        
        let outcome = await service.restorePurchases()
        
        XCTAssertTrue(mockSyncer.syncCalled)
        // Check entitlements might NOT be called if sync throws, depending on implementation.
        // Current implementation: try await storeSyncer.sync(); await checkEntitlements()
        // So if sync throws, checkEntitlements is skipped.
        XCTAssertFalse(mockChecker.checkCalled)
        
        XCTAssertEqual(outcome, .failed)
    }

    // MARK: - Entitlements Logic

    func testCheckEntitlementsUpdatesState() async {
        let service = makeService()

        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: Date().addingTimeInterval(365 * 24 * 60 * 60)
        )
        await service.checkEntitlements()

        XCTAssertTrue(service.isProTier)
        XCTAssertTrue(SharedDataManager.shared.isProTier)

        mockChecker.detailToReturn = nil
        await service.checkEntitlements()

        XCTAssertFalse(service.isProTier)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
    }

    // MARK: - Message Constants

    func testRestoreMessageConstants() {
        XCTAssertFalse(StoreKitService.restoreSuccessMessage.isEmpty)
        XCTAssertFalse(StoreKitService.restoreNoPurchaseMessage.isEmpty)
        XCTAssertTrue(StoreKitService.restoreSuccessMessage.contains("restored"))
        XCTAssertTrue(StoreKitService.restoreNoPurchaseMessage.contains("No previous purchase"))
    }
    
    // MARK: - Subscription Status (Story 2.7)

    func testSubscriptionStatusEnumCases() {
        let renewalDate = Date().addingTimeInterval(365 * 24 * 60 * 60)
        let annual = StoreKitService.SubscriptionStatus.annual(renewalDate: renewalDate)
        let lifetime = StoreKitService.SubscriptionStatus.lifetime
        let none = StoreKitService.SubscriptionStatus.none

        XCTAssertNotEqual(annual, lifetime)
        XCTAssertNotEqual(annual, none)
        XCTAssertNotEqual(lifetime, none)
    }

    func testCheckEntitlementsUpdatesSubscriptionStatus_Annual() async {
        let service = makeService()
        let renewalDate = Date().addingTimeInterval(365 * 24 * 60 * 60)
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: renewalDate
        )

        await service.checkEntitlements()

        XCTAssertTrue(service.isProTier)
        XCTAssertEqual(service.subscriptionStatus, .annual(renewalDate: renewalDate))
    }

    func testCheckEntitlementsUpdatesSubscriptionStatus_Lifetime() async {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proLifetimeProductID,
            expirationDate: nil
        )

        await service.checkEntitlements()

        XCTAssertTrue(service.isProTier)
        XCTAssertEqual(service.subscriptionStatus, .lifetime)
    }

    // MARK: - ML Model Gating on Entitlement Change (issue #4)

    func testLifetimeEntitlementEnablesMLFiltering() async {
        // Pro-only keyword-vs-AI toggle: make sure AI filtering is the one in
        // effect for this assertion, independent of whatever a prior test left
        // in the (real, shared) user preference.
        SharedDataManager.shared.preferKeywordFiltering = false

        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proLifetimeProductID,
            expirationDate: nil
        )

        await service.checkEntitlements()

        XCTAssertTrue(service.isProTier)
        // updateProTierStatus() calls MLModelValidator.validateAndSync() synchronously
        // right after setting isProTier, so a fresh lifetime purchase/restore should
        // already reflect ML availability without waiting for the next launch.
        XCTAssertTrue(SharedDataManager.shared.isMLModelEnabled,
                      "Lifetime entitlement should enable ML filtering (model is bundled in this test host)")
        XCTAssertEqual(SharedDataManager.shared.filterMethod, SharedConstants.filterMethodML,
                       "Lifetime Pro entitlement with AI filtering preferred should select the ML filter method")
    }

    func testCheckEntitlementsUpdatesSubscriptionStatus_None() async {
        let service = makeService()
        mockChecker.detailToReturn = nil

        await service.checkEntitlements()

        XCTAssertFalse(service.isProTier)
        XCTAssertEqual(service.subscriptionStatus, .none)
    }

    func testSubscriptionStatusResetsOnExpiry() async {
        let service = makeService()
        let renewalDate = Date().addingTimeInterval(365 * 24 * 60 * 60)
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: renewalDate
        )
        await service.checkEntitlements()
        XCTAssertEqual(service.subscriptionStatus, .annual(renewalDate: renewalDate))

        // Simulate expiry
        mockChecker.detailToReturn = nil
        await service.checkEntitlements()
        XCTAssertEqual(service.subscriptionStatus, .none)
        XCTAssertFalse(service.isProTier)
    }

    // MARK: - Lapsed subscriber (snapshot)

    func testCheckEntitlementsPersistsSnapshot() async {
        let service = makeService()
        let expiry = Date().addingTimeInterval(86_400)
        mockChecker.detailToReturn = EntitlementDetail(productID: SharedConstants.proAnnualProductID,
                                                       expirationDate: expiry)
        await service.checkEntitlements()
        let snap = SharedDataManager.shared.proEntitlementSnapshot
        XCTAssertEqual(snap.productID, SharedConstants.proAnnualProductID)
        XCTAssertEqual(snap.expirationDate, expiry)
        XCTAssertTrue(snap.cachedFlag)
        XCTAssertFalse(service.isLapsedSubscriber)
    }

    func testLapseKeepsSnapshotAndSetsLapsedUntilRenewed() async {
        let service = makeService()
        mockChecker.detailToReturn = EntitlementDetail(productID: SharedConstants.proAnnualProductID,
                                                       expirationDate: Date().addingTimeInterval(86_400))
        await service.checkEntitlements()

        mockChecker.detailToReturn = nil
        await service.checkEntitlements()
        XCTAssertFalse(service.isProTier)
        XCTAssertTrue(service.isLapsedSubscriber)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
        XCTAssertEqual(SharedDataManager.shared.proEntitlementSnapshot.productID, SharedConstants.proAnnualProductID)

        mockChecker.detailToReturn = EntitlementDetail(productID: SharedConstants.proAnnualProductID,
                                                       expirationDate: Date().addingTimeInterval(86_400))
        await service.checkEntitlements()
        XCTAssertTrue(service.isProTier)
        XCTAssertFalse(service.isLapsedSubscriber)
    }

    func testLifetimeAndNeverSubscribedAreNotLapsed() async {
        let service = makeService()
        mockChecker.detailToReturn = nil
        await service.checkEntitlements()
        XCTAssertFalse(service.isLapsedSubscriber)

        mockChecker.detailToReturn = EntitlementDetail(productID: SharedConstants.proLifetimeProductID,
                                                       expirationDate: nil)
        await service.checkEntitlements()
        XCTAssertTrue(service.isProTier)
        XCTAssertFalse(service.isLapsedSubscriber)
    }

    func testSyncFromKeychainCannotResurrectExpiredSnapshot() {
        SharedDataManager.shared.recordProEntitlement(ProEntitlementSnapshot(
            productID: SharedConstants.proAnnualProductID,
            expirationDate: Date().addingTimeInterval(-60), cachedFlag: true))
        KeychainService.saveProTierStatus(true) // stale Keychain true
        let service = makeService()
        service.syncProTierFromKeychain()
        XCTAssertFalse(service.isProTier)
        XCTAssertFalse(SharedDataManager.shared.isProTier)
        XCTAssertTrue(service.isLapsedSubscriber)
        KeychainService.saveProTierStatus(false)
    }

    // MARK: - Error Handling (Story 2.8)

    func testPurchaseAlreadyOwned() async {
        let service = makeService()
        // Set user as already Pro
        mockChecker.detailToReturn = EntitlementDetail(
            productID: SharedConstants.proLifetimeProductID,
            expirationDate: nil
        )
        await service.checkEntitlements()
        XCTAssertTrue(service.isProTier)

        // Attempt purchase — should return .alreadyOwned without calling App Store
        let outcome = await service.purchase(productID: SharedConstants.proAnnualProductID)
        XCTAssertEqual(outcome, .alreadyOwned)
    }

    func testPurchaseOutcomeAlreadyOwnedCase() {
        let alreadyOwned = StoreKitService.PurchaseOutcome.alreadyOwned
        let networkError = StoreKitService.PurchaseOutcome.networkError
        let failed = StoreKitService.PurchaseOutcome.failed
        let success = StoreKitService.PurchaseOutcome.success

        XCTAssertNotEqual(alreadyOwned, failed)
        XCTAssertNotEqual(alreadyOwned, success)
        XCTAssertNotEqual(alreadyOwned, networkError)
        XCTAssertNotEqual(networkError, failed)
    }

    func testErrorMessageConstants() {
        XCTAssertFalse(StoreKitService.networkErrorMessage.isEmpty)
        XCTAssertFalse(StoreKitService.alreadyOwnedMessage.isEmpty)
        XCTAssertTrue(StoreKitService.networkErrorMessage.contains("internet"))
        XCTAssertTrue(StoreKitService.alreadyOwnedMessage.contains("Pro"))
    }

    func testPurchaseFailsForUnknownProduct() async {
        let service = makeService()
        // No products loaded, so any ID is unknown
        let outcome = await service.purchase(productID: "com.fake.product")
        XCTAssertEqual(outcome, .failed)
        // Verify purchase performer was NOT called (product not found guard fires first)
        XCTAssertFalse(mockPurchaser.purchaseCalled)
    }

    func testLoadProductsNetworkError() async {
        let service = makeService()
        // Configure fetcher to throw a StoreKitError.networkError
        mockFetcher.shouldThrow = false // disable generic throw
        mockFetcher.productsToReturn = [] // won't be used since we override
        // We need the fetcher to throw a StoreKitError — extend the mock
        mockFetcher.errorToThrow = StoreKitError.networkError(URLError(.notConnectedToInternet))

        await service.loadProducts()

        XCTAssertFalse(service.isLoading)
        XCTAssertEqual(service.errorMessage, StoreKitService.networkErrorMessage)
    }

    func testLoadProductsGenericError() async {
        mockFetcher.shouldThrow = true
        let service = makeService()

        await service.loadProducts()

        XCTAssertFalse(service.isLoading)
        XCTAssertEqual(service.errorMessage, StoreKitService.loadErrorMessage)
    }

    func testPendingMessageConstant() {
        XCTAssertFalse(StoreKitService.pendingMessage.isEmpty)
        XCTAssertTrue(StoreKitService.pendingMessage.contains("pending"))
    }

    // MARK: - View Helper Tests

    func testCachedDisplayData() {
        let service = makeService()
        let testCache: [String: [String: String]] = [
            SharedConstants.proAnnualProductID: [
                "displayName": "Annual",
                "description": "Desc",
                "displayPrice": "$10"
            ]
        ]
        testDefaults.set(testCache, forKey: StoreKitService.cacheKey)
        
        let data = service.cachedDisplayData(for: SharedConstants.proAnnualProductID)
        XCTAssertEqual(data?.displayName, "Annual")
        XCTAssertEqual(data?.displayPrice, "$10")
    }
}
