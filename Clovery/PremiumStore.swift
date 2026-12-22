import Combine
import Foundation

enum PremiumPurchaseOutcome: String, Sendable {
    case success
    case cancelled
    case pending
    case failed
}

enum PremiumRestoreOutcome: String, Sendable {
    case restored
    case notFound
    case failed
}

/// Tracks whether the user holds an active Clovery Premium subscription.
///
/// Entitlements come straight from StoreKit's signed, locally verified transactions, so the
/// state is correct offline and across devices on the same Apple ID. It is deliberately not
/// tied to a Clovery account: the account backend has no subscription ledger yet.
@MainActor
final class PremiumStore: ObservableObject {
    static let shared = PremiumStore(client: .live)

    @Published private(set) var entitlement: PremiumEntitlement?
    @Published private(set) var products: [PremiumProductInfo] = []

    var isPremium: Bool { entitlement != nil }

    private let client: PremiumStoreClient
    private var updatesTask: Task<Void, Never>?

    init(client: PremiumStoreClient, observesUpdates: Bool = true) {
        self.client = client
        if observesUpdates {
            let stream = client.updates()
            updatesTask = Task { [weak self] in
                for await _ in stream {
                    guard !Task.isCancelled, let self else { return }
                    await self.refresh()
                }
            }
        }
    }

    /// Re-reads entitlements. A `nil` answer from StoreKit means "could not verify", in which case
    /// the previous state is kept instead of wrongly locking a paying user out.
    func refresh() async {
        guard let entitlements = await client.currentEntitlements() else { return }
        // If several are active (e.g. during a plan change), show the one that lasts longest.
        let best = entitlements.max {
            ($0.expirationDate ?? .distantFuture) < ($1.expirationDate ?? .distantFuture)
        }
        if best != entitlement {
            entitlement = best
        }
    }

    @discardableResult
    func loadProducts() async -> Bool {
        do {
            let loaded = try await client.products()
            guard !loaded.isEmpty else { return false }
            products = loaded
            return true
        } catch {
            return false
        }
    }

    func purchase(_ plan: PremiumPlan) async -> PremiumPurchaseOutcome {
        switch await client.purchase(plan) {
        case .success:
            // StoreKit already verified and finished the transaction. If the entitlement list is a
            // beat behind, the transaction-updates stream refreshes it a moment later.
            await refresh()
            return .success
        case .cancelled:
            return .cancelled
        case .pending:
            return .pending
        case .failed:
            return .failed
        }
    }

    func restore() async -> PremiumRestoreOutcome {
        do {
            try await client.sync()
        } catch {
            return .failed
        }
        await refresh()
        return isPremium ? .restored : .notFound
    }

    func showManageSubscriptions() async {
        await client.showManageSubscriptions()
    }

    deinit {
        updatesTask?.cancel()
    }
}
