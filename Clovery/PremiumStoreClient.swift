import OSLog
import StoreKit
import UIKit

/// The three auto-renewing plans of Clovery Premium. They all live in one
/// subscription group, so a user can only hold one at a time.
enum PremiumPlan: String, CaseIterable, Sendable {
    case month
    case quarter
    case year

    var productID: String {
        switch self {
        case .month: "com.clovery.app.premium.monthly"
        case .quarter: "com.clovery.app.premium.quarterly"
        case .year: "com.clovery.app.premium.yearly"
        }
    }

    static var allProductIDs: Set<String> {
        Set(allCases.map(\.productID))
    }

    init?(productID: String) {
        guard let plan = Self.allCases.first(where: { $0.productID == productID }) else {
            return nil
        }
        self = plan
    }
}

struct PremiumProductInfo: Sendable, Equatable {
    let plan: PremiumPlan
    /// Localized by the App Store for the user's storefront, e.g. "$9.99" or "¥68".
    let displayPrice: String
    /// Length of the free trial this user is still eligible for, if any.
    let trialDays: Int?
}

struct PremiumEntitlement: Sendable, Equatable {
    let plan: PremiumPlan
    let expirationDate: Date?
    let isInTrial: Bool
}

enum PremiumPurchaseResult: Sendable, Equatable {
    case success
    case cancelled
    case pending
    case failed
}

/// Thin seam over StoreKit so `PremiumStore` can be unit tested without the App Store.
struct PremiumStoreClient: Sendable {
    let products: @MainActor @Sendable () async throws -> [PremiumProductInfo]
    let purchase: @MainActor @Sendable (_ plan: PremiumPlan) async -> PremiumPurchaseResult
    /// Active, verified, non-revoked premium entitlements. `nil` means the answer could not be
    /// trusted (for example a transaction failed verification) and the previous state must be kept.
    let currentEntitlements: @MainActor @Sendable () async -> [PremiumEntitlement]?
    let sync: @MainActor @Sendable () async throws -> Void
    /// Emits once for every verified transaction update (renewal, refund, purchase on another device).
    let updates: @MainActor @Sendable () -> AsyncStream<Void>
    let showManageSubscriptions: @MainActor @Sendable () async -> Void
}

private let premiumStoreClientLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.clovery.app",
    category: "Premium"
)

private func days(of period: Product.SubscriptionPeriod) -> Int {
    switch period.unit {
    case .day: period.value
    case .week: period.value * 7
    case .month: period.value * 30
    case .year: period.value * 365
    @unknown default: period.value
    }
}

extension PremiumStoreClient {
    @MainActor
    static var live: PremiumStoreClient {
        PremiumStoreClient(
            products: {
                let products = try await Product.products(for: PremiumPlan.allProductIDs)
                var result: [PremiumProductInfo] = []
                for product in products {
                    guard let plan = PremiumPlan(productID: product.id),
                          let subscription = product.subscription else { continue }
                    var trialDays: Int?
                    if let offer = subscription.introductoryOffer,
                       offer.paymentMode == .freeTrial,
                       await subscription.isEligibleForIntroOffer {
                        trialDays = days(of: offer.period)
                    }
                    result.append(PremiumProductInfo(
                        plan: plan,
                        displayPrice: product.displayPrice,
                        trialDays: trialDays
                    ))
                }
                return result.sorted {
                    (PremiumPlan.allCases.firstIndex(of: $0.plan) ?? 0)
                        < (PremiumPlan.allCases.firstIndex(of: $1.plan) ?? 0)
                }
            },
            purchase: { plan in
                do {
                    let products = try await Product.products(for: [plan.productID])
                    guard let product = products.first(where: { $0.id == plan.productID }) else {
                        premiumStoreClientLogger.error(
                            "Product unavailable: \(plan.productID, privacy: .public)"
                        )
                        return .failed
                    }
                    switch try await product.purchase() {
                    case .success(let result):
                        switch result {
                        case .verified(let transaction):
                            await transaction.finish()
                            return .success
                        case .unverified(_, let error):
                            premiumStoreClientLogger.error(
                                "Purchase verification failed: \(String(describing: error), privacy: .public)"
                            )
                            return .failed
                        }
                    case .userCancelled:
                        return .cancelled
                    case .pending:
                        return .pending
                    @unknown default:
                        return .failed
                    }
                } catch {
                    premiumStoreClientLogger.error(
                        "Purchase failed: \(error.localizedDescription, privacy: .public)"
                    )
                    return .failed
                }
            },
            currentEntitlements: {
                var entitlements: [PremiumEntitlement] = []
                for await result in StoreKit.Transaction.currentEntitlements {
                    switch result {
                    case .verified(let transaction):
                        guard let plan = PremiumPlan(productID: transaction.productID),
                              transaction.revocationDate == nil else { continue }
                        if let expiration = transaction.expirationDate, expiration <= Date() {
                            continue
                        }
                        entitlements.append(PremiumEntitlement(
                            plan: plan,
                            expirationDate: transaction.expirationDate,
                            isInTrial: transaction.offerType == .introductory
                        ))
                    case .unverified(let transaction, let error):
                        premiumStoreClientLogger.error(
                            "Unverified entitlement: \(String(describing: error), privacy: .public)"
                        )
                        if PremiumPlan(productID: transaction.productID) != nil {
                            return nil
                        }
                    }
                }
                return entitlements
            },
            sync: {
                try await AppStore.sync()
            },
            updates: {
                AsyncStream { continuation in
                    let task = Task {
                        for await result in StoreKit.Transaction.updates {
                            guard !Task.isCancelled else { break }
                            switch result {
                            case .verified(let transaction):
                                await transaction.finish()
                                continuation.yield()
                            case .unverified(_, let error):
                                premiumStoreClientLogger.error(
                                    "Transaction update verification failed: \(String(describing: error), privacy: .public)"
                                )
                            }
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            },
            showManageSubscriptions: {
                #if targetEnvironment(macCatalyst)
                if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
                    await UIApplication.shared.open(url)
                }
                #else
                guard let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })
                    ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
                else { return }
                do {
                    try await AppStore.showManageSubscriptions(in: scene)
                } catch {
                    premiumStoreClientLogger.error(
                        "Manage subscriptions failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
                #endif
            }
        )
    }
}
