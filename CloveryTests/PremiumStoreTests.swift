import XCTest
@testable import Clovery

@MainActor
final class PremiumStoreTests: XCTestCase {
    private final class Fake: @unchecked Sendable {
        var entitlements: [PremiumEntitlement]? = []
        var purchaseResult: PremiumPurchaseResult = .success
        var onPurchase: (() -> Void)?
        var syncError: Error?
        var onSync: (() -> Void)?
        var productResult: Result<[PremiumProductInfo], Error> = .success([])
        var continuation: AsyncStream<Void>.Continuation?
        private(set) var purchasedPlans: [PremiumPlan] = []

        @MainActor
        func makeClient() -> PremiumStoreClient {
            PremiumStoreClient(
                products: { [unowned self] in try self.productResult.get() },
                purchase: { [unowned self] plan in
                    self.purchasedPlans.append(plan)
                    self.onPurchase?()
                    return self.purchaseResult
                },
                currentEntitlements: { [unowned self] in self.entitlements },
                sync: { [unowned self] in
                    self.onSync?()
                    if let error = self.syncError { throw error }
                },
                updates: { [unowned self] in
                    AsyncStream { continuation in self.continuation = continuation }
                },
                showManageSubscriptions: {}
            )
        }
    }

    private func entitlement(
        _ plan: PremiumPlan = .year,
        expires: Date? = Date().addingTimeInterval(86_400),
        trial: Bool = false
    ) -> PremiumEntitlement {
        PremiumEntitlement(plan: plan, expirationDate: expires, isInTrial: trial)
    }

    private func makeStore(_ fake: Fake, observesUpdates: Bool = false) -> PremiumStore {
        PremiumStore(client: fake.makeClient(), observesUpdates: observesUpdates)
    }

    func testProductIDsMatchStoreKitConfiguration() throws {
        let url = try XCTUnwrap(
            Bundle(for: PremiumStore.self).url(forResource: "Clovery", withExtension: "storekit")
                ?? Bundle.main.url(forResource: "Clovery", withExtension: "storekit")
        )
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let groups = try XCTUnwrap(json?["subscriptionGroups"] as? [[String: Any]])
        let subscriptions = groups.flatMap { $0["subscriptions"] as? [[String: Any]] ?? [] }
        let ids = Set(subscriptions.compactMap { $0["productID"] as? String })
        XCTAssertEqual(ids, PremiumPlan.allProductIDs)
        for subscription in subscriptions {
            let offer = subscription["introductoryOffer"] as? [String: Any]
            XCTAssertEqual(offer?["paymentMode"] as? String, "free")
            XCTAssertEqual(offer?["subscriptionPeriod"] as? String, "P1W")
        }
    }

    func testPlanRoundTripsThroughProductID() {
        for plan in PremiumPlan.allCases {
            XCTAssertEqual(PremiumPlan(productID: plan.productID), plan)
        }
        XCTAssertNil(PremiumPlan(productID: "com.clovery.app.board.lifetime"))
    }

    func testStartsFreeAndBecomesPremiumAfterRefresh() async {
        let fake = Fake()
        let store = makeStore(fake)
        XCTAssertFalse(store.isPremium)

        fake.entitlements = [entitlement(.month)]
        await store.refresh()

        XCTAssertTrue(store.isPremium)
        XCTAssertEqual(store.entitlement?.plan, .month)
    }

    func testRefreshKeepsPreviousStateWhenVerificationFails() async {
        let fake = Fake()
        fake.entitlements = [entitlement()]
        let store = makeStore(fake)
        await store.refresh()
        XCTAssertTrue(store.isPremium)

        fake.entitlements = nil   // StoreKit could not verify
        await store.refresh()
        XCTAssertTrue(store.isPremium, "A paying user must not be locked out by a verification hiccup")
    }

    func testExpiredOrRevokedSubscriptionTurnsPremiumOff() async {
        let fake = Fake()
        fake.entitlements = [entitlement()]
        let store = makeStore(fake)
        await store.refresh()
        XCTAssertTrue(store.isPremium)

        fake.entitlements = []   // client filters out expired / revoked transactions
        await store.refresh()
        XCTAssertFalse(store.isPremium)
    }

    func testRefreshPicksTheLongestLastingEntitlement() async {
        let fake = Fake()
        let soon = entitlement(.month, expires: Date().addingTimeInterval(1_000))
        let later = entitlement(.year, expires: Date().addingTimeInterval(1_000_000))
        fake.entitlements = [soon, later]
        let store = makeStore(fake)
        await store.refresh()
        XCTAssertEqual(store.entitlement?.plan, .year)
    }

    func testSuccessfulPurchaseUnlocksPremium() async {
        let fake = Fake()
        let store = makeStore(fake)
        fake.onPurchase = { fake.entitlements = [self.entitlement(.quarter, trial: true)] }

        let outcome = await store.purchase(.quarter)

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(fake.purchasedPlans, [.quarter])
        XCTAssertTrue(store.isPremium)
        XCTAssertEqual(store.entitlement?.isInTrial, true)
    }

    func testSuccessfulPurchaseStillReportsSuccessIfEntitlementListIsBehind() async {
        let fake = Fake()
        let store = makeStore(fake)
        // StoreKit confirmed the purchase but currentEntitlements has not caught up yet.
        let result1 = await store.purchase(.year)
        XCTAssertEqual(result1, .success)
    }

    func testCancelledPendingAndFailedPurchasesDoNotUnlock() async {
        let fake = Fake()
        let store = makeStore(fake)
        for (result, expected) in [
            (PremiumPurchaseResult.cancelled, PremiumPurchaseOutcome.cancelled),
            (.pending, .pending),
            (.failed, .failed)
        ] {
            fake.purchaseResult = result
            let outcome = await store.purchase(.month)
            XCTAssertEqual(outcome, expected)
            XCTAssertFalse(store.isPremium)
        }
    }

    func testRestoreFindsExistingSubscription() async {
        let fake = Fake()
        let store = makeStore(fake)
        fake.onSync = { fake.entitlements = [self.entitlement()] }
        let result2 = await store.restore()
        XCTAssertEqual(result2, .restored)
        XCTAssertTrue(store.isPremium)
    }

    func testRestoreWithNothingToRestoreAndWithSyncFailure() async {
        let fake = Fake()
        let store = makeStore(fake)
        let result3 = await store.restore()
        XCTAssertEqual(result3, .notFound)

        fake.syncError = URLError(.notConnectedToInternet)
        let result4 = await store.restore()
        XCTAssertEqual(result4, .failed)
    }

    func testTransactionUpdatesRefreshEntitlements() async throws {
        let fake = Fake()
        let store = makeStore(fake, observesUpdates: true)
        try await Task.sleep(nanoseconds: 50_000_000)

        fake.entitlements = [entitlement(.month)]
        fake.continuation?.yield()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(store.isPremium)
    }

    func testLoadProductsReportsFailureWithoutDroppingPreviousPrices() async {
        let fake = Fake()
        let store = makeStore(fake)
        let info = PremiumProductInfo(plan: .year, displayPrice: "$10.00", trialDays: 7)
        fake.productResult = .success([info])
        let loaded = await store.loadProducts()
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.products, [info])

        fake.productResult = .failure(URLError(.notConnectedToInternet))
        let reloaded = await store.loadProducts()
        XCTAssertFalse(reloaded)
        XCTAssertEqual(store.products, [info])

        fake.productResult = .success([])
        let empty = await store.loadProducts()
        XCTAssertFalse(empty, "No products means the App Store is not offering them yet")
    }

    func testBridgeJavaScriptEncodesStatusAndProducts() {
        let off = BridgeJavaScript.premiumStatus(nil)
        XCTAssertEqual(off, "window._premiumStatus?.({\"active\":false});")

        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let on = BridgeJavaScript.premiumStatus(
            PremiumEntitlement(plan: .year, expirationDate: expiry, isInTrial: true)
        )
        XCTAssertTrue(on.contains("\"active\":true"))
        XCTAssertTrue(on.contains("\"plan\":\"year\""))
        XCTAssertTrue(on.contains("\"trial\":true"))
        XCTAssertTrue(on.contains("\"expires\":1800000000000"))

        let products = BridgeJavaScript.premiumProducts(
            [PremiumProductInfo(plan: .month, displayPrice: "$1.00", trialDays: 7),
             PremiumProductInfo(plan: .year, displayPrice: "$10.00", trialDays: nil)],
            loaded: true
        )
        XCTAssertTrue(products.hasPrefix("window._premiumProducts?.(true,["))
        XCTAssertTrue(products.contains("\"trialDays\":7"))
        XCTAssertTrue(products.contains("\"trialDays\":null"))

        XCTAssertEqual(
            BridgeJavaScript.premiumPurchaseResult(.pending),
            "window._premiumPurchaseResult?.(\"pending\");"
        )
        XCTAssertEqual(
            BridgeJavaScript.premiumRestoreResult(.notFound),
            "window._premiumRestoreResult?.(\"notFound\");"
        )
    }
}
