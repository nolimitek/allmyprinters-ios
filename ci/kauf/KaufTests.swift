import XCTest
import WebKit
import StoreKit
import StoreKitTest
@testable import AllMyPrinters

/// Kauf im App Store im Simulator durchgespielt (26.12.2026, ci/smoke.sh kauf): ohne App Store Connect, gegen ci/AllMyPrinters.storekit.
/// Die Tests laufen in der App selbst und gehen den ganzen Weg: Seite → AMP.native('billing') → Bridge.swift → Billing.swift → StoreKit
/// und zurück. Weder diese Datei noch die Produktdatei kommen in die App (eigenes Ziel AllMyPrintersKauf in project.yml).
@MainActor
final class KaufTests: XCTestCase {
    private var session: SKTestSession!
    private let h = String(repeating: "0123456789abcdef", count: 4)

    override func setUp() async throws {
        continueAfterFailure = false
        let u = try XCTUnwrap(Bundle(for: KaufTests.self).url(forResource: "AllMyPrinters", withExtension: "storekit"))
        session = try SKTestSession(contentsOf: u)
        session.resetToDefaultState(); session.disableDialogs = true; session.clearTransactions()
        try await page()
    }
    override func tearDown() async throws { session?.clearTransactions() }

    // ── Hilfen ──
    private var web: WKWebView? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).compactMap { $0.rootViewController as? WebViewController }.first?.web
    }
    private func eval(_ s: String) async throws -> Any? {
        let w = try XCTUnwrap(web)
        return try await w.callAsyncJavaScript(s, arguments: [:], in: nil, contentWorld: .page)
    }
    /// wartet, bis die Oberfläche da ist, schreibt „billing“-Ereignisse mit und hält ihre Meldungen an den Server zurück (Testkäufe)
    private func page() async throws {
        for _ in 0..<90 {
            if web != nil, (try? await eval("return typeof AMP === 'object' && !!AMP.native && !!window.AMP_ev")) as? Bool == true { break }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        _ = try await eval("""
        if (!window.__kauf) { const ev = window.AMP_ev, f = window.fetch;
          window.AMP_ev = (n, d) => { if (n === 'billing') window.__kauf.push(d); return ev(n, d); };
          window.fetch = (u, o) => /app-pro\\.php/.test(String((u && u.url) || u)) ? Promise.reject(new TypeError('Test')) : f(u, o); }
        window.__kauf = []; return true;
        """)
    }
    private func billing(_ a: [String: Any]) async throws -> [String: Any] {
        let r = try await eval("return JSON.stringify(await AMP.native('billing', \(Bridge.json(a))))")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(r as? String).utf8)) as? [String: Any])
    }
    private func owned() async throws -> [[String: Any]] { let s = try await billing(["op": "state"]); return try XCTUnwrap(s["owned"] as? [[String: Any]]) }
    /// Ereignis abwarten, das passt
    private func event(_ ok: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<60 {
            let s = try await eval("return JSON.stringify(window.__kauf)") as? String ?? "[]"
            if let e = (try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [[String: Any]])?.last(where: ok) { return e }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTFail("Ereignis kam nicht"); return [:]
    }
    private func open() async -> Set<String> {
        var o = Set<String>()
        for await r in Transaction.unfinished { o.insert(String(r.unsafePayloadValue.id)) }
        return o
    }
    /// Inhalt der signierten Transaktion (JWS)
    private func payload(_ r: [String: Any]) throws -> [String: Any] {
        let p = try XCTUnwrap(r["token"] as? String).split(separator: ".")
        XCTAssertEqual(p.count, 3)
        var b = p[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(Data(base64Encoded: b))) as? [String: Any])
    }

    // ── Prüfungen ──
    func test1Preise() async throws {
        let i = try await eval("const i = await AMP.native('info'); return [i.store || '', 'billing' in i]") as? [Any]
        XCTAssertEqual(i?.first as? String, "apple"); XCTAssertEqual(i?.last as? Bool, false)
        let s = try await billing(["op": "state"])
        XCTAssertEqual(s["ok"] as? Bool, true, "\(s)"); XCTAssertEqual(s["err"] as? String, ""); XCTAssertEqual(s["store"] as? String, "apple")
        let p = try XCTUnwrap(s["products"] as? [String: [String: Any]])
        XCTAssertEqual(p["monthly"]?["micros"] as? Int, 1_110_000); XCTAssertEqual(p["yearly"]?["micros"] as? Int, 11_110_000)
        for k in ["monthly", "yearly"] { XCTAssertEqual(p[k]?["cur"] as? String, "EUR"); XCTAssertTrue((p[k]?["price"] as? String ?? "").contains("11"), "\(p)") }
        XCTAssertEqual((s["owned"] as? [Any])?.count, 0); XCTAssertNil(s["ownedErr"])
    }

    func test2Kauf() async throws {
        let r = try await billing(["op": "buy", "key": "yearly", "h": h]), id = r["id"] as? String ?? ""
        XCTAssertEqual(r["state"] as? String, "purchased", "\(r)"); XCTAssertEqual(r["product"] as? String, "amp_pro_yearly"); XCTAssertEqual(r["renew"] as? Bool, true)
        let p = try payload(r)
        XCTAssertEqual((p["appAccountToken"] as? String)?.lowercased(), "01234567-89ab-cdef-0123-456789abcdef")
        XCTAssertEqual(p["productId"] as? String, "amp_pro_yearly"); XCTAssertEqual("\(p["transactionId"] ?? "")", id)
        var o = await open(); XCTAssertTrue(o.contains(id), "darf erst bei done abgeschlossen sein")
        let l = try await owned(); XCTAssertEqual(l.count, 1); XCTAssertEqual(l.first?["id"] as? String, id); XCTAssertEqual(l.first?["suspended"] as? Bool, false)
        let d = try await billing(["op": "done", "ids": [id]]); XCTAssertEqual(d["ok"] as? Bool, true)
        o = await open(); XCTAssertFalse(o.contains(id))
        let n = try await owned(); XCTAssertEqual(n.count, 1, "abgeschlossen heißt nicht weg")
        // Kündigung in der Abo-Verwaltung
        try session.disableAutoRenewForTransaction(identifier: try XCTUnwrap(UInt(id)))
        var renew = true
        for _ in 0..<20 where renew { renew = try await owned().first?["renew"] as? Bool ?? true; if renew { try await Task.sleep(nanoseconds: 500_000_000) } }
        XCTAssertFalse(renew)
    }

    func test3Fehler() async throws {
        let a = try await billing(["op": "buy", "key": "weekly", "h": h]); XCTAssertEqual(a["err"] as? String, "plan")
        guard #available(iOS 17.0, *) else { return }
        try await session.setSimulatedError(SKTestFailures.Purchase.generic(.userCancelled), forAPI: .purchase)
        let b = try await billing(["op": "buy", "key": "monthly", "h": h]); XCTAssertEqual(b["state"] as? String, "cancel", "\(b)")
        try await session.setSimulatedError(SKTestFailures.Purchase.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .purchase)
        let c = try await billing(["op": "buy", "key": "monthly", "h": h]); XCTAssertEqual(c["err"] as? String, "net", "\(c)")
        try await session.setSimulatedError(SKTestFailures.Purchase.purchase(.purchaseNotAllowed), forAPI: .purchase)
        let d = try await billing(["op": "buy", "key": "monthly", "h": h]); XCTAssertEqual(d["err"] as? String, "unavailable", "\(d)")
        try await session.setSimulatedError(nil, forAPI: .purchase)
        let l = try await owned(); XCTAssertEqual(l.count, 0)
    }

    func test4Eltern() async throws {
        session.askToBuyEnabled = true
        let r = try await billing(["op": "buy", "key": "monthly", "h": h]); XCTAssertEqual(r["state"] as? String, "pending", "\(r)")
        let t = try XCTUnwrap(session.allTransactions().first { $0.pendingAskToBuyConfirmation })
        try session.approveAskToBuyTransaction(identifier: t.identifier)
        let e = try await event { $0["product"] as? String == "amp_pro_monthly" }
        XCTAssertEqual(e["state"] as? String, "purchased"); XCTAssertEqual((e["token"] as? String)?.split(separator: ".").count, 3)
    }

    func test5VerlaengerungUndErstattung() async throws {
        let a = try await billing(["op": "buy", "key": "monthly", "h": h])["id"] as? String ?? ""
        try session.forceRenewalOfSubscription(productIdentifier: "amp_pro_monthly")
        let e = try await event { $0["id"] as? String != a }, b = e["id"] as? String ?? ""
        let l = try await owned(); XCTAssertEqual(l.count, 1); XCTAssertEqual(l.first?["id"] as? String, b)
        _ = try await billing(["op": "done", "ids": [b]])   // schließt auch den ersten Kauf ab
        let o = await open(); XCTAssertFalse(o.contains(a) || o.contains(b), "\(o)")
        try session.refundTransaction(identifier: try XCTUnwrap(UInt(b)))
        _ = try await event { $0["state"] as? String == "revoked" }
        let n = try await owned(); XCTAssertEqual(n.count, 0)
    }

    func test6Kennung() async throws {
        let alt = try await billing(["op": "pid"])["id"] as? String ?? "", k = "AbCdEfGhIjKlMnOpQrSt-_"
        let a = try await billing(["op": "pid", "id": k]); XCTAssertEqual(a["id"] as? String, k)
        let b = try await billing(["op": "pid", "id": "zu kurz"]); XCTAssertEqual(b["id"] as? String, k)
        if !alt.isEmpty { _ = try await billing(["op": "pid", "id": alt]) }
        XCTAssertNil(Billing.uuid("kein hex")); XCTAssertNil(Billing.uuid("0123"))
        let u = try await eval("try { await AMP.native('billing', { op: 'xyz' }); return 'ok'; } catch (e) { return e.message; }"); XCTAssertEqual(u as? String, "op")
    }
}
