import Capacitor
import StoreKit

/// The game page's window, with the plugins that live in this app (Main.storyboard uses this class).
class MainViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(IdleStorePlugin())
    }
}

/// App Store purchases for the game page (contract: client/src/lib/storeBridge.ts). It opens the store sheet and hands over the
/// transaction signed by Apple; the game server checks the signature and gives the goods (server/payments/appleStore.ts).
/// Nothing is decided here.
@objc(IdleStorePlugin)
public class IdleStorePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "IdleStorePlugin"
    public let jsName = "IdleStore"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "products", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "buy", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "purchases", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "finish", returnType: CAPPluginReturnPromise)
    ]

    private var updates: Task<Void, Never>?

    override public func load() {
        // StoreKit wants a listener from the start. Transactions stay unfinished until the server has them, so purchases() finds them.
        updates = Task { for await _ in Transaction.updates {} }
    }

    deinit { updates?.cancel() }

    @objc func status(_ call: CAPPluginCall) {
        call.resolve(["billing": true])
    }

    @objc func products(_ call: CAPPluginCall) {
        let ids = (call.getArray("subscriptions", String.self) ?? []) + (call.getArray("items", String.self) ?? [])
        Task {
            do {
                let found = try await Product.products(for: ids)
                call.resolve(["products": found.map { ["sku": $0.id, "price": $0.displayPrice] }])
            } catch {
                call.reject(error.localizedDescription, "store")
            }
        }
    }

    @objc func buy(_ call: CAPPluginCall) {
        guard let sku = call.getString("sku"), let account = UUID(uuidString: call.getString("accountToken") ?? "") else {
            call.reject("sku and accountToken are needed", "store")
            return
        }
        Task { @MainActor in
            do {
                guard let product = try await Product.products(for: [sku]).first else {
                    call.reject("Product not in the store: \(sku)", "unavailable")
                    return
                }
                // The server gives the goods to the player this token was made for.
                switch try await product.purchase(options: [.appAccountToken(account)]) {
                case .success(let signed): call.resolve(Self.json(signed))
                case .pending: call.reject("Waiting for approval", "pending")
                case .userCancelled: call.reject("Cancelled", "cancelled")
                @unknown default: call.reject("Unknown answer from the store", "store")
                }
            } catch StoreKitError.userCancelled {
                call.reject("Cancelled", "cancelled")
            } catch {
                call.reject(error.localizedDescription, "store")
            }
        }
    }

    @objc func purchases(_ call: CAPPluginCall) {
        let restore = call.getBool("restore") ?? false
        Task {
            if restore { try? await AppStore.sync() }
            var held: [String: [String: String]] = [:]
            for await signed in Transaction.unfinished { let p = Self.json(signed); held[p["id"]!] = p }
            if restore { for await signed in Transaction.currentEntitlements { let p = Self.json(signed); held[p["id"]!] = p } }
            call.resolve(["purchases": Array(held.values)])
        }
    }

    /// Called after the server gave the goods.
    @objc func finish(_ call: CAPPluginCall) {
        let id = call.getString("id")
        Task {
            for await signed in Transaction.unfinished where String(signed.unsafePayloadValue.id) == id {
                await signed.unsafePayloadValue.finish()
            }
            call.resolve()
        }
    }

    /// The server checks Apple's signature itself, so the phone's own verdict is not used.
    private static func json(_ signed: VerificationResult<Transaction>) -> [String: String] {
        let t = signed.unsafePayloadValue
        return ["sku": t.productID, "proof": signed.jwsRepresentation, "id": String(t.id)]
    }
}
