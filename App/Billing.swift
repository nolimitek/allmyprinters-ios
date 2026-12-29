import UIKit
import StoreKit

/// AllMyPrinters Pro über den App Store (26.12.2026), Gegenstück zu Billing.kt. Hier nur das, was die Oberfläche nicht darf: Preise holen,
/// Kauffenster öffnen, vorhandene Käufe lesen. Ob Pro gilt, entscheidet allein der Server (api/app-pro.php prüft die Signatur und fragt
/// Apple). Abgeschlossen (finish) wird ein Kauf erst, wenn die Oberfläche mit „done“ meldet, dass der Server ihn hat — bis dahin legt
/// StoreKit ihn bei jedem Start erneut vor, so geht kein bezahlter Kauf verloren.
///   billing {op: state | buy {key, h} | done {ids} | restore | manage | pid {id?}}, Ereignis „billing“ (Kauf außerhalb des Kauffensters)
@MainActor
enum Billing {
    private static let ids = ["monthly": "amp_pro_monthly", "yearly": "amp_pro_yearly"]   // App Store Connect; Kennungen nie mehr änderbar
    private static var products: [String: Product] = [:]   // Apple-Kennung → Produkt
    private static var loadedAt = Date.distantPast
    private static var buying: Date?   // Kauffenster offen seit
    /// herausgegebene Transaktionen: Nummer → Abo (originalID) und Kaufzeit, damit „done“ auch ältere Verlängerungen desselben Abos abschließt
    private static var given: [UInt64: (abo: UInt64, at: Date)] = [:]
    private static weak var bridge: Bridge?
    private static var waiting: [UInt64: [String: Any]] = [:]   // Ereignisse, bevor die Oberfläche zum ersten Mal gefragt hat (je Abo das neueste)
    private static var listener: Task<Void, Never>?

    private struct Late: Error {}
    /// Antwortet genau einmal: die erste zählt
    @MainActor private final class Once<T> {
        private var c: CheckedContinuation<T, Error>?
        init(_ c: CheckedContinuation<T, Error>) { self.c = c }
        func end(_ r: Result<T, Error>) { c?.resume(with: r); c = nil }
    }

    // ── Eingang (Bridge.swift) ──
    /// nil = unbekannte Funktion
    static func run(_ a: [String: Any], _ b: Bridge?) async -> [String: Any]? {
        if let b { bridge = b }
        let w = waiting.values; waiting = [:]
        w.forEach { bridge?.event("billing", $0) }
        switch a["op"] as? String ?? "" {
        case "state": return await state()
        case "buy": return await buy(a["key"] as? String ?? "", a["h"] as? String ?? "")
        case "done": await done((a["ids"] as? [Any] ?? []).map { "\($0)" }); return ["ok": true]
        case "restore":
            var e = ""
            do { try await AppStore.sync() } catch { e = code(error); Log.write("billing sync: \(e) \(msg(error))") }
            var o = await state()
            if !e.isEmpty, (o["owned"] as? [Any] ?? []).isEmpty { o["ownedErr"] = e }   // unbekannt, nicht „nichts gekauft“
            return o
        case "manage": manage(); return ["ok": true]
        case "pid":
            let ud = UserDefaults.standard
            if let v = a["id"] as? String, v.range(of: "^[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil { ud.set(v, forKey: "amp_pro_pid") }
            return ["id": ud.string(forKey: "amp_pro_pid") ?? ""]
        default: return nil
        }
    }

    // ── Preise + vorhandene Käufe ──
    private static func load() async -> String {
        if products.count == ids.count, Date().timeIntervalSince(loadedAt) < 3600 { return "" }
        do {
            let l = try await limited(12) { try await Product.products(for: Array(ids.values)) }
            for p in l where p.type == .autoRenewable { products[p.id] = p }
            if !l.isEmpty { loadedAt = Date() }
            return products.isEmpty ? "no_product" : ""
        } catch {
            Log.write("billing products: \(code(error)) \(msg(error))")
            return products.isEmpty ? code(error) : ""
        }
    }

    private static func state() async -> [String: Any] {
        var err = await load()
        if err.isEmpty && !AppStore.canMakePayments { err = "unavailable" }   // Käufe am Gerät gesperrt (Bildschirmzeit, Firmengerät)
        var pr: [String: Any] = [:]
        for (k, id) in ids {
            guard let p = products[id] else { continue }
            pr[k] = ["price": p.displayPrice, "micros": NSDecimalNumber(decimal: p.price * 1_000_000).int64Value, "cur": p.priceFormatStyle.currencyCode] as [String: Any]
        }
        var o: [String: Any] = ["ok": err.isEmpty, "err": err, "store": "apple", "products": pr]
        do {
            let r = try await limited(12) { await owned() }
            o["owned"] = r.list
            let e = r.err.isEmpty && err == "net" && r.list.isEmpty ? "net" : r.err   // ohne Netz weiß StoreKit evtl. nichts von einem Kauf
            if !e.isEmpty { o["ownedErr"] = e }
        } catch { o["owned"] = [Any](); o["ownedErr"] = code(error) }
        return o
    }

    /// Laufende Abos, das neueste zuerst; ein Abo mit offener Zahlung (Apple versucht es weiter) kommt als suspended. Nicht prüfbare
    /// Transaktionen werden nie weitergegeben, sie zählen als „unbekannt“.
    private static func owned() async -> (list: [[String: Any]], err: String) {
        struct Hit { let r: VerificationResult<Transaction>, t: Transaction; var renew = false, suspended = false }
        var hits: [UInt64: Hit] = [:], err = ""
        var groups = Set(products.values.compactMap { $0.subscription?.subscriptionGroupID })
        let mine = Set(ids.values)
        func take(_ r: VerificationResult<Transaction>, renew: Bool? = nil, suspended: Bool = false) {
            guard case .verified(let t) = r else {
                if mine.contains(r.unsafePayloadValue.productID) { err = "error"; Log.write("billing: Transaktion nicht prüfbar") }
                return
            }
            guard mine.contains(t.productID), t.revocationDate == nil, !t.isUpgraded else { return }
            if let g = t.subscriptionGroupID { groups.insert(g) }
            if let h = hits[t.originalID], h.t.purchaseDate > t.purchaseDate { return }
            hits[t.originalID] = Hit(r: r, t: t, renew: renew ?? hits[t.originalID]?.renew ?? false, suspended: suspended)
        }
        for await r in Transaction.currentEntitlements { take(r) }
        if groups.isEmpty {   // Preise fehlen (ohne Netz): Abo-Gruppe aus einem früheren Kauf
            for id in mine { if case .verified(let t)? = await Transaction.latest(for: id), let g = t.subscriptionGroupID { groups.insert(g) } }
        }
        for g in groups {
            do {
                for s in try await Product.SubscriptionInfo.status(for: g) {
                    var renew = false
                    if case .verified(let i) = s.renewalInfo { renew = i.willAutoRenew }
                    if s.state == .subscribed || s.state == .inGracePeriod { take(s.transaction, renew: renew) }
                    else if s.state == .inBillingRetryPeriod { take(s.transaction, renew: renew, suspended: true) }
                }
            } catch { if hits.isEmpty { err = code(error) }; Log.write("billing status: \(code(error)) \(msg(error))") }
        }
        let l = hits.values.sorted { ($0.suspended ? 1 : 0, $1.t.purchaseDate) < ($1.suspended ? 1 : 0, $0.t.purchaseDate) }
        return (l.map { item($0.r, $0.t, renew: $0.renew, suspended: $0.suspended) }, err)
    }

    private static func item(_ r: VerificationResult<Transaction>, _ t: Transaction, renew: Bool, suspended: Bool = false) -> [String: Any] {
        given[t.id] = (t.originalID, t.purchaseDate)
        return ["state": "purchased", "token": r.jwsRepresentation, "id": String(t.id), "product": t.productID, "renew": renew, "suspended": suspended]
    }

    // ── Kaufen ──
    /// Kauffenster von Apple; h = Prüfwert der App-Kennung (keine persönlichen Daten), damit der Server den Kauf zuordnen kann
    private static func buy(_ key: String, _ h: String) async -> [String: Any] {
        func bad(_ e: String, _ m: String = "") -> [String: Any] { ["state": "error", "err": e, "msg": m] }
        guard let id = ids[key] else { return bad("plan") }
        if let b = buying, Date().timeIntervalSince(b) < 120 { return bad("error", "busy") }   // danach: Fenster hat nie geantwortet, neuer Versuch erlaubt
        let now = Date(); buying = now; defer { if buying == now { buying = nil } }
        guard AppStore.canMakePayments else { return bad("unavailable") }
        let e = await load()
        guard let p = products[id] else { return bad(e.isEmpty ? "no_product" : e) }
        var opt: Set<Product.PurchaseOption> = []
        if let u = uuid(h) { opt.insert(.appAccountToken(u)) }
        do {
            let r: Product.PurchaseResult
            if #available(iOS 17.0, *), let sc = scene() { r = try await p.purchase(confirmIn: sc, options: opt) } else { r = try await p.purchase(options: opt) }
            switch r {
            case .success(let v):
                guard case .verified(let t) = v else { Log.write("billing buy: Transaktion nicht prüfbar"); return bad("error", "unverified") }
                var renew = true
                if case .verified(let i)? = await t.subscriptionStatus?.renewalInfo { renew = i.willAutoRenew }
                Log.write("billing buy: \(t.productID) \(t.environment.rawValue)")
                return item(v, t, renew: renew)
            case .pending: return ["state": "pending"]   // Kaufanfrage an die Eltern; die Antwort kommt über Transaction.updates
            case .userCancelled: return ["state": "cancel"]
            @unknown default: return bad("error", "result")
            }
        } catch {
            let c = code(error)
            Log.write("billing buy: \(c) \(msg(error))")
            return c == "cancel" ? ["state": "cancel"] : bad(c, msg(error))
        }
    }

    /// Prüfwert (Hex) → UUID aus den ersten 32 Zeichen
    static func uuid(_ h: String) -> UUID? {
        guard h.range(of: "^[0-9a-f]{32,64}$", options: .regularExpression) != nil else { return nil }
        let c = Array(h.prefix(32)), cut = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
        return UUID(uuidString: cut.map { String(c[$0]) }.joined(separator: "-"))
    }

    /// Der Server hat diese Käufe: abschließen, samt älteren Verlängerungen desselben Abos (er fragt Apple immer nach dem ganzen Abo)
    private static func done(_ l: [String]) async {
        let want = Set(l.compactMap { UInt64($0) })
        var abo: [UInt64: Date] = [:]
        for i in want { if let g = given[i] { abo[g.abo] = max(abo[g.abo] ?? .distantPast, g.at) } }
        var open: [Transaction] = []
        for await r in Transaction.unfinished { if case .verified(let t) = r, ids.values.contains(t.productID) { open.append(t) } }
        for t in open where want.contains(t.id) || (abo[t.originalID].map { t.purchaseDate <= $0 } ?? false) { await t.finish() }
    }

    // ── Verwalten ──
    /// Abo-Seite von Apple in der App, sonst im App Store. Antwort nicht abwarten: Sie kommt erst, wenn das Fenster wieder zu ist
    private static func manage() {
        Task {
            do {
                guard let sc = scene() else { throw BErr("scene") }
                try await AppStore.showManageSubscriptions(in: sc)
            } catch {
                Log.write("billing manage: \(msg(error))")
                if let u = URL(string: "https://apps.apple.com/account/subscriptions") { _ = await UIApplication.shared.open(u) }
            }
        }
    }

    private static func scene() -> UIWindowScene? {
        if let s = bridge?.vc?.viewIfLoaded?.window?.windowScene { return s }
        let all = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return all.first { $0.activationState == .foregroundActive } ?? all.first
    }

    // ── Käufe außerhalb des Kauffensters ──
    /// Ab App-Start (AppDelegate): Freigabe der Eltern, Verlängerung, Kauf auf einem anderen Gerät, Erstattung, noch nicht Abgeschlossenes
    static func listen() {
        guard listener == nil else { return }
        listener = Task { for await r in Transaction.updates { await updated(r) } }
    }

    private static func updated(_ r: VerificationResult<Transaction>) async {
        guard case .verified(let t) = r else { Log.write("billing: Transaktion nicht prüfbar"); return }
        guard ids.values.contains(t.productID) else { return }
        let back = t.revocationDate != nil
        // abgelaufen und nie abgeschlossen: Daran ändert sich nichts mehr, die Oberfläche hätte nichts zu tun
        if !back, let x = t.expirationDate, x < Date() { Log.write("billing: abgelaufene Transaktion \(t.productID)"); return }
        var renew = false
        if !back, case .verified(let i)? = await t.subscriptionStatus?.renewalInfo { renew = i.willAutoRenew }
        var o = item(r, t, renew: renew)
        if back { o["state"] = "revoked" }
        Log.write("billing Ereignis: \(t.productID) \(o["state"] ?? "")")
        if let b = bridge { b.event("billing", o) } else { waiting[t.originalID] = o }
    }

    // ── Hilfen ──
    private static func code(_ e: Error) -> String {
        if e is Late || e is URLError { return "net" }
        if let s = e as? StoreKitError {
            if #available(iOS 18.4, *), case .unsupported = s { return "unsupported" }
            switch s {
            case .networkError: return "net"
            case .userCancelled: return "cancel"
            case .notAvailableInStorefront: return "unavailable"
            case .systemError(let x): return x is URLError ? "net" : "error"
            default: return "error"
            }
        }
        if let p = e as? Product.PurchaseError {
            switch p {
            case .productUnavailable: return "no_product"
            case .purchaseNotAllowed: return "unavailable"
            default: return "error"
            }
        }
        return "error"
    }
    private static func msg(_ e: Error) -> String { String(String(describing: e).prefix(160)) }

    /// StoreKit hat keine eigene Zeitgrenze: nach s Sekunden gilt „nicht erreichbar“, die späte Antwort verfällt
    private static func limited<T>(_ s: Double, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            let once = Once(c)
            Task { @MainActor in
                do { once.end(.success(try await work())) } catch { once.end(.failure(error)) }
            }
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(s * 1e9)); once.end(.failure(Late())) }
        }
    }
}
