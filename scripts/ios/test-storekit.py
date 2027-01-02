#!/usr/bin/env python3
"""Exercise the production Plus model offline. Apple sandbox validation is separate."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
ios = root / "apps/ios"
app = (ios / "Shared/SimpleXApp.swift").read_text(encoding="utf-8")
model = app[app.index("enum XauXatPlusFeature:"):]
group = (ios / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")
config = group[group.index("public enum XauXatPlusConfiguration"):group.index("public let appSuspendTimeout")]
settings = (ios / "Shared/Views/UserSettings/SettingsView.swift").read_text(encoding="utf-8")
ui = settings[settings.index("struct XauXatPlusView:"):settings.index("func settingsRow<")]
sku = "pt.exsoria.xauxat.plus.monthly"
fixture = json.loads((ios / "Tests iOS/Plus.storekit").read_text(encoding="utf-8"))
subscription = fixture["subscriptionGroups"][0]["subscriptions"][0]
assert subscription["productID"] == sku and subscription["recurringSubscriptionPeriod"] == "P1M"
assert f'fallbackProductID = "{sku}"' in config
assert "public static let includedInBuild = false" in config
assert "currentEntitlements" in config and "transaction.revocationDate == nil" in config
assert "updateStatus(.checking)" not in model
assert model.count("Product.products(") == 1
assert "Product.products(" in model[model.index("func loadOffer()"):model.index("private func refresh(")]
assert "2.99" not in model + ui and "Configure " not in ui
assert "XauXatLegalLinks()" in ui and "https://apps.apple.com/account/subscriptions" in ui
assert "renews monthly" in ui and "Restore purchases" in ui and "loadOffer()" in ui
assert "willAutoRenew: Bool?" in model and "?? true" not in model
assert model.count("AppStore.sync()") == 1 and "AppStore.sync()" in model[model.index("func restorePurchases()"):]
print("StoreKit configuration and paywall checks passed.")
if "--static" in sys.argv:
    sys.exit(0)

# Keep the actual @MainActor entitlement object and shared configuration.
# Substitute the external StoreKit calls and the open vault only.
harness = r"""
import Foundation
import Combine

enum XauXatNetworkAgreement { static var canConnect = false }
final class ChatModel {
    static let shared = ChatModel()
    var chatId: String?
    var chatInfo: ChatModel { self }
    var isSharedVault: Bool { true }
    func getChat(_ id: String) -> ChatModel? { self }
    func lockProtectedChats() { chatId = nil }
}
enum Verification<T> {
    case verified(T), unverified(T, Int)
}
enum AppStore {
    static var syncs = 0
    static var canMakePayments = true
    static func sync() async throws { syncs += 1 }
}
enum StoreKit {
    struct Transaction {
        var productID = XauXatPlusConfiguration.productID
        var revocationDate: Date?
        var expirationDate: Date? = Date().addingTimeInterval(3600)
        var id: UInt64 = 10
        static var current = [Verification<Transaction>]()
        static var last: Verification<Transaction>?
        static var finished = [UInt64]()
        static var updates: AsyncStream<Verification<Transaction>> { AsyncStream { $0.finish() } }
        static var currentEntitlements: AsyncStream<Verification<Transaction>> {
            AsyncStream { stream in
                for item in current { stream.yield(item) }
                stream.finish()
            }
        }
        static func latest(for id: String) async -> Verification<Transaction>? { last }
        func finish() async { Self.finished.append(id) }
    }
}
typealias Transaction = StoreKit.Transaction
struct Product {
    enum Kind { case autoRenewable, consumable }
    struct Period {
        enum Unit { case month, year }
        var unit = Unit.month
        var value = 1
    }
    struct Renewal { var willAutoRenew: Bool }
    struct State {
        var transaction: Verification<Transaction>
        var renewalInfo: Verification<Renewal>
    }
    struct Subscription {
        var subscriptionPeriod = Period()
        var status: [State] { get async throws { Product.states } }
    }
    enum PurchaseResult { case pending, userCancelled, success(Verification<Transaction>) }
    var id = XauXatPlusConfiguration.productID
    var displayPrice = "¥125"
    var type = Kind.autoRenewable
    var subscription: Subscription? = Subscription()
    static var states = [State]()
    static var available = [Product]()
    static var next = PurchaseResult.userCancelled
    static var requests = 0
    static func products(for ids: [String]) async throws -> [Product] {
        requests += 1
        return available
    }
    func purchase() async throws -> PurchaseResult { Self.next }
}
""" + config + model + r"""
@main struct Tests {
    @MainActor static func main() async {
        let plan = XauXatPlusEntitlements()
        let tx = Transaction()
        await plan.loadOffer()
        await plan.restorePurchases()
        precondition(Product.requests == 0 && AppStore.syncs == 0 && !plan.hasAccess)
        XauXatNetworkAgreement.canConnect = true
        plan.start()
        for _ in 0..<1000 {
            if plan.status != .checking { break }
            await Task.yield()
        }
        precondition(Product.requests == 0 && plan.status == .notPurchased)
        var wrongPeriod = Product()
        wrongPeriod.subscription?.subscriptionPeriod.unit = .year
        Product.available = [wrongPeriod]
        await plan.loadOffer()
        precondition(plan.product == nil && !plan.hasAccess)
        Product.available = [Product()]
        await plan.loadOffer()
        precondition(plan.displayPrice.contains("¥125") && !plan.hasAccess)
        await plan.purchase() // user cancelled
        precondition(plan.presentedError == nil && !plan.hasAccess)
        Product.next = .pending
        await plan.purchase()
        precondition(plan.presentedError != nil && !plan.hasAccess)
        Product.next = .success(.unverified(tx, 1))
        await plan.purchase()
        precondition(!plan.hasAccess && Transaction.finished.isEmpty)
        Transaction.current = [.verified(tx)]
        Product.next = .success(.verified(tx))
        await plan.purchase()
        precondition(plan.hasAccess && Transaction.finished == [tx.id])
        ChatModel.shared.chatId = "vault"
        Product.states = [.init(transaction: .verified(tx), renewalInfo: .verified(.init(willAutoRenew: false)))]
        await plan.loadOffer()
        precondition(plan.status == .active(expiresAt: tx.expirationDate, willAutoRenew: false))
        precondition(ChatModel.shared.chatId == "vault")
        Product.available = []
        await plan.loadOffer()
        precondition(plan.status == .active(expiresAt: tx.expirationDate, willAutoRenew: nil))
        precondition(ChatModel.shared.chatId == "vault")
        var grace = tx
        grace.expirationDate = Date().addingTimeInterval(-30)
        Transaction.current = [.verified(grace)]
        await plan.restorePurchases()
        precondition(plan.status == .active(expiresAt: grace.expirationDate, willAutoRenew: nil))
        precondition(ChatModel.shared.chatId == "vault" && AppStore.syncs == 1)
        let allowed = await XauXatPlusConfiguration.hasVerifiedMembership()
        precondition(allowed)
        Transaction.current = []
        Transaction.last = .verified(grace)
        await plan.loadOffer()
        precondition(plan.status == .expired(expiresAt: grace.expirationDate))
        precondition(ChatModel.shared.chatId == nil)
        var revoked = tx
        revoked.revocationDate = Date()
        Transaction.current = [.verified(revoked)]
        Transaction.last = .verified(revoked)
        await plan.loadOffer()
        precondition(plan.status == .revoked(at: revoked.revocationDate) && !plan.hasAccess)
        let blocked = await XauXatPlusConfiguration.requiresFreeVaultLimit()
        precondition(blocked)
        Transaction.current = [.unverified(tx, 1)]
        await plan.loadOffer()
        precondition(plan.status == .unverified && !plan.hasAccess)
        Transaction.current = [.verified(tx)]
        await plan.restorePurchases()
        precondition(plan.hasAccess && AppStore.syncs == 2)
        print("StoreKit model, access and subscription transitions passed.")
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / "StoreKitHarness.swift"
    binary = Path(tmp) / "check"
    source.write_text(harness, encoding="utf-8")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
