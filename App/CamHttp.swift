import Foundation

/// Eigene Kameras mit Anmeldung in der Adresse (http://benutzer:passwort@192.168.1.50/…, 26.12.2026), wie CamHttp.kt auf Android: erst ohne
/// Zugangsdaten fragen, dann so antworten, wie die Kamera es verlangt (Digest mit SHA-256 oder MD5, sonst Basic). Ohne Zugangsdaten in
/// der Adresse ändert sich nichts. Angesprochen (und auf „eigenes Netz“ geprüft) wird immer die Adresse OHNE Zugangsdaten.
final class CamHttp {
    let url: URL
    private let user: String?, pass: String
    private var ask: String?   // letzte Aufforderung der Kamera; gilt für das nächste Einzelbild gleich mit, statt jedes Mal zweimal zu fragen

    init(_ u: String) throws {
        let p = Self.split(u)
        guard let x = Self.parse(p.bare), x.host != nil else { throw BErr("IllegalArgumentException", "bad_url") }
        url = x; user = p.user; pass = p.pass
    }

    private var auth: String? {
        guard let user, let ask else { return nil }
        return Self.isDigest(ask) ? Net.digest(ask, method: "GET", url: url, user: user, pass: pass) : Self.basic(user, pass)
    }
    /// 401: Aufforderung merken → true = noch einmal, jetzt mit Anmeldung
    private func learn(_ status: Int, _ header: String?) -> Bool {
        guard status == 401, user != nil else { return false }
        ask = Self.pick(header ?? ""); return true
    }

    /// http über den eigenen Socket (Cam.rawGet) → Socket hinter den Kopfzeilen, Status, Kopfzeilen
    func open() throws -> (Sock, Int, [String: String]) {
        let r = try Cam.rawGet(url, auth: auth)
        guard learn(r.1, r.2["www-authenticate"]) else { return r }
        r.0.close()
        return try Cam.rawGet(url, auth: auth)
    }

    func request(_ timeout: TimeInterval) -> URLRequest {
        var r = URLRequest(url: url); r.timeoutInterval = timeout
        r.setValue("AllMyPrinters", forHTTPHeaderField: "User-Agent")
        if let a = auth { r.setValue(a, forHTTPHeaderField: "Authorization") }
        return r
    }

    /// über URLSession (https, Einzelbilder); make liefert je Versuch einen frischen Auftrag
    func run(_ timeout: TimeInterval, _ make: () -> Net.Job) throws -> Net.Job {
        var j = make()
        do { try Net.shared.run(request(timeout), job: j) } catch { if j.resp?.statusCode != 401 { throw error } }   // onResp hat das 401 abgelehnt
        if learn(j.resp?.statusCode ?? 0, j.resp?.value(forHTTPHeaderField: "WWW-Authenticate")) { j = make(); try Net.shared.run(request(timeout), job: j) }
        return j
    }

    /// Vor einer Durchleitung über URLSession: Verlangt die Kamera eine Anmeldung? Danach enthält request() sie.
    func prepare() {
        guard user != nil, ask == nil else { return }
        let j = Net.Job(); j.onResp = { _ in false }
        _ = try? Net.shared.run(request(8), job: j)
        _ = learn(j.resp?.statusCode ?? 0, j.resp?.value(forHTTPHeaderField: "WWW-Authenticate"))
    }

    // ── Adresse ──
    /// Adresse ohne Zugangsdaten + Benutzer und Passwort; alles bis zum letzten „@“ vor dem Pfad gehört zur Anmeldung
    static func split(_ u: String) -> (bare: String, user: String?, pass: String) {
        guard let s = u.range(of: "://") else { return (u, nil, "") }
        let rest = u[s.upperBound...], end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        guard let at = rest[..<end].lastIndex(of: "@") else { return (u, nil, "") }
        let ui = rest[..<at], c = ui.firstIndex(of: ":")
        return (String(u[..<s.upperBound]) + String(rest[rest.index(after: at)...]), dec(String(ui[..<(c ?? ui.endIndex)])), c.map { dec(String(ui[ui.index(after: $0)...])) } ?? "")
    }
    /// %XX auflösen; ein „+“ bleibt ein „+“, und ein einzelnes „%“ im Passwort macht nichts kaputt
    static func dec(_ x: String) -> String { x.removingPercentEncoding ?? x }
    /// iOS 16 lehnt Adressen mit Leerzeichen o. Ä. ab, neuere kodieren sie selbst
    static func parse(_ bare: String) -> URL? {
        URL(string: bare) ?? bare.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "#%[]"))).flatMap { URL(string: $0) }
    }
    /// Adresse fürs Protokoll: ohne Schema, Zugangsdaten und Parameter (dort stehen auch Codes und Passwörter), gekürzt
    static func short(_ u: String) -> String {
        let b = split(u).bare, r = b.range(of: "://").map { String(b[$0.upperBound...]) } ?? b
        return String((r.firstIndex(of: "?").map { r[..<$0] + "?…" } ?? r[...]).prefix(60))
    }

    // ── Anmeldung ──
    static func basic(_ user: String, _ pass: String) -> String { "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString() }
    static func isDigest(_ ask: String) -> Bool { ask.lowercased().hasPrefix("digest") }
    /// Kameras bieten oft mehrere Verfahren an (mehrere WWW-Authenticate-Zeilen, hier mit Komma verbunden): Digest SHA-256 vor Digest MD5 vor Basic
    static func pick(_ header: String) -> String {
        let re = try! NSRegularExpression(pattern: "(?:^|,)\\s*(?=(?:Digest|Basic|Bearer|Negotiate|NTLM)(?:\\s|,|$))", options: .caseInsensitive)
        let at = re.matches(in: header, range: NSRange(header.startIndex..., in: header)).compactMap { Range($0.range, in: header) }
        let all = at.enumerated().map { i, r in String(header[r.upperBound..<(i + 1 < at.count ? at[i + 1].lowerBound : header.endIndex)]) }
        let dig = all.filter(isDigest)
        return dig.first { $0.range(of: "SHA-256", options: .caseInsensitive) != nil } ?? dig.first ?? "Basic"
    }
}
