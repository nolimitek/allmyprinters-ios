import Foundation
import Security
import Darwin
import CryptoKit

/// Bambu-Upload: implizites FTPS (990). Bambu (vsftpd mit require_ssl_reuse) verlangt, dass der Datenkanal die TLS-Sitzung des
/// Steuerkanals wiederverwendet. Network.framework lässt das nicht steuern → Secure Transport (von Apple als veraltet markiert,
/// aber vorhanden): gleiche SSLSetPeerID auf beiden Kanälen = Sitzung wird fortgesetzt. TLS 1.2, Druckerzertifikat angenommen.
/// Ablauf wie BambuIO.ftpsUpload (Android): erst PROT P, scheitert das (nicht 530/553) → noch einmal mit PROT C (A1).
enum Ftps {
    static func upload(host: String, code: String, file: URL, remote: String, port: Int, progress: @escaping (Int64, Int64) -> Void) throws -> String {
        do { return try once(host, code, file, remote, port, secureData: true, progress) }
        catch {
            let m = "\(error)"
            if m.contains("553") || m.contains("530") { throw error }   // kein Medium bzw. falsche Anmeldung — Rückfall hilft nicht
            return try once(host, code, file, remote, port, secureData: false, progress)
        }
    }

    private static func once(_ host: String, _ code: String, _ file: URL, _ remote: String, _ port: Int, secureData: Bool, _ progress: (Int64, Int64) -> Void) throws -> String {
        let peer = "\(host):\(port)"
        let ctrl = try TlsSock(host: host, port: port, timeoutMs: 8000)
        defer { ctrl.close() }
        try ctrl.startTLS(peerID: peer)
        ctrl.timeout = 30
        func reply() throws -> String {
            var line = try ctrl.readLine()
            let c3 = String(line.prefix(3))
            if line.count > 3 && Array(line)[3] == "-" { while true { let l = try ctrl.readLine(); if l.hasPrefix(c3 + " ") { line = l; break } } }
            return line
        }
        @discardableResult
        func cmd(_ c: String, _ ok: [String] = []) throws -> String {
            try ctrl.write(Data((c + "\r\n").utf8))
            let r = try reply()
            if !ok.isEmpty && !ok.contains(where: { r.hasPrefix($0) }) { throw BErr("IllegalStateException", "FTP \(c.split(separator: " ").first ?? ""): \(r)") }
            return r
        }
        let hi = try reply(); if !hi.hasPrefix("220") { throw BErr("IllegalStateException", "FTP: \(hi)") }
        try cmd("USER bblp", ["331", "230"])
        try cmd("PASS \(code)", ["230"])
        try cmd("PBSZ 0", ["200"]); try cmd(secureData ? "PROT P" : "PROT C", ["200"]); try cmd("TYPE I", ["200"])
        let pasv = try cmd("PASV", ["227"])
        guard let re = try? NSRegularExpression(pattern: "(\\d+),(\\d+),(\\d+),(\\d+),(\\d+),(\\d+)"),
              let m = re.firstMatch(in: pasv, range: NSRange(pasv.startIndex..., in: pasv)) else { throw BErr("IllegalStateException", "PASV: \(pasv)") }
        let g = { (i: Int) in Int(Range(m.range(at: i), in: pasv).map { String(pasv[$0]) } ?? "0") ?? 0 }
        let dport = g(5) * 256 + g(6)   // die Adresse in der Antwort ist oft 0.0.0.0 → Steuer-Host nehmen
        let data = try TlsSock(host: host, port: dport, timeoutMs: 8000)
        defer { data.close() }
        let st = try cmd("STOR \(remote)", ["150", "125"])
        // Handshake im Datenkanal erst nach 150 (Eigenheit laut open-bamboo-networking), mit derselben Sitzungskennung
        if secureData { try data.startTLS(peerID: peer) }
        data.timeout = 60
        let total = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let fh = try FileHandle(forReadingFrom: file); defer { try? fh.close() }
        var sent: Int64 = 0
        while true {
            let c = fh.readData(ofLength: 65536); if c.isEmpty { break }
            try data.write(c); sent += Int64(c.count); progress(sent, total)
        }
        data.close()
        ctrl.timeout = 90   // H2D braucht für „226“ über 30 s
        let done = try reply()
        if !done.hasPrefix("226") && !done.hasPrefix("250") { throw BErr("IllegalStateException", "FTP STOR: \(done) (\(st.prefix(40)))") }
        _ = try? cmd("QUIT")
        return remote
    }
}

/// P2S/H2/X2D ohne USB-Stick (09.12.2026): Datei in den internen Speicher (eMMC) über den TLS-Dienst auf Port 6000
/// („BambuTunnelLocal“, nachgelesen in ClusterM open-bamboo-networking research §6.4, eigene Umsetzung — gleicher Ablauf wie
/// agent/src/live.js tunnelUpload und BambuIO.tunnelUpload auf Android). Start danach per MQTT mit url „brtc://emmc/<name>“.
/// Rahmen 16 Byte little-endian: Länge, Kennung (Byte 6 Unterkanal, Byte 7 Richtung), Zähler, 0. Fehler: „tunnel_…“ in msg.
enum BambuTunnel {
    static let login: UInt32 = 0x0101013f, loginAck: UInt32 = 0x0001013f, ctrl: UInt32 = 0x0102013f, ctrlIn: UInt32 = 0x0002013f

    static func upload(host: String, code: String, file: URL, name: String, port: Int, storage: String, progress: @escaping (Int64, Int64) -> Void) throws -> String {
        let total = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let md5 = try md5Hex(file)
        let s = try TlsSock(host: host, port: port, timeoutMs: 8000)
        defer { s.close() }
        try s.startTLS(peerID: "tun-\(host):\(port)")
        s.timeout = 15
        var seq = UInt32.random(in: 0..<0x3fffffff)
        func le(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        func u32(_ d: Data, _ at: Int) -> UInt32 { d.subdata(in: d.startIndex + at..<d.startIndex + at + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian }
        func frame(_ magic: UInt32, _ payload: Data) throws {
            var h = Data(); h.append(le(UInt32(payload.count))); h.append(le(magic)); h.append(le(seq)); h.append(le(0)); seq &+= 1
            try s.write(h); if !payload.isEmpty { try s.write(payload) }
        }
        func readFrame() throws -> (UInt32, Data) {
            let h = try s.readBytes(16); let len = Int(u32(h, 0)), magic = u32(h, 4)
            if len > 4 * 1048576 { throw BErr("IllegalStateException", "tunnel_proto frame \(len)") }
            return (magic, len > 0 ? try s.readBytes(len) : Data())
        }
        func json(_ p: Data) -> [String: Any]? {
            var end = p.count
            if let r = p.range(of: Data("\n\n".utf8)) { end = r.lowerBound - p.startIndex }
            return (try? JSONSerialization.jsonObject(with: p.prefix(end))) as? [String: Any]
        }
        func num(_ j: [String: Any], _ k: String) -> Int { (j[k] as? NSNumber)?.intValue ?? -1 }
        // Antwort auf (cmdtype, sequence); fremde/alte Rahmen überlesen, Zwischenstände (result 1) nur wenn gewollt
        func reply(_ cmd: Int, _ sq: Int, interim: Bool = false) throws -> [String: Any] {
            for _ in 0..<200 {
                let (m, p) = try readFrame(); if m != ctrlIn { continue }
                guard let j = json(p), num(j, "cmdtype") == cmd, num(j, "sequence") == sq else { continue }
                if num(j, "result") == 1 && !interim { continue }
                return j
            }
            throw BErr("IllegalStateException", "tunnel_proto no reply \(cmd)")
        }
        // JSON-Zeichenkette mit Anführungszeichen (Dateiname kann Sonderzeichen enthalten)
        func q(_ v: String) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: [v], options: [])) ?? Data("[\"\"]".utf8)
            return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
        }
        func rpc(_ cmd: Int, _ sq: Int, _ req: String, _ bin: Data? = nil) throws {
            var d = Data("{\"mtype\":12289,\"cmdtype\":\(cmd),\"sequence\":\(sq),\"req\":\(req)}".utf8)
            if let b = bin { d.append(Data("\n\n".utf8)); d.append(b) }
            try frame(ctrl, d)
        }
        // 1. Anmeldung: „bblp“ und Zugangscode je auf 8 Byte mit NUL aufgefüllt → Bestätigung (meist 4 Null-Bytes)
        var lg = Data(count: 16)
        lg.replaceSubrange(0..<4, with: Data("bblp".utf8))
        let c8 = Data(code.utf8).prefix(8); lg.replaceSubrange(8..<(8 + c8.count), with: c8)
        try frame(login, lg)
        let a: (UInt32, Data)
        do { a = try readFrame() } catch { throw BErr("IllegalStateException", "tunnel_login \(error)") }
        if a.0 != loginAck || (a.1.count >= 4 && u32(a.1, 0) != 0) { throw BErr("IllegalStateException", "tunnel_login \(String(a.0, radix: 16))") }
        // 2. Befehlskanal einrichten (mtype 12291), wie der Dateiweg von Bambu Studio (t_av 0)
        let pid = String(UUID().uuidString.prefix(8)).lowercased()
        try frame(ctrl, Data("{\"sequence\":0,\"mtype\":12291,\"req\":{\"t_av\":0,\"mtype\":12289,\"peer_t\":3,\"pid\":\"\(pid)\",\"ver\":\"02.07.00.55\"}}".utf8))
        var ok = false
        for _ in 0..<20 {
            let fr = try readFrame()
            guard let j = json(fr.1), num(j, "mtype") == 12291 else { continue }
            if num(j, "result") != 0 { throw BErr("IllegalStateException", "tunnel_proto setup \(num(j, "result"))") }
            ok = true; break
        }
        if !ok { throw BErr("IllegalStateException", "tunnel_proto no setup ack") }
        // 3. Speicherorte (cmdtype 7); ohne Antwort weiter — der Upload sagt es dann selbst
        try rpc(7, 1, "{\"peer\":\"studio\",\"api_version\":2}")
        s.timeout = 6
        do {
            let ab = try reply(7, 1)
            let up = (ab["reply"] as? [Any]) ?? ((ab["reply"] as? [String: Any]).flatMap { ($0["upload_storage"] as? [Any]) ?? ($0["storage"] as? [Any]) })
            if let u = up, !u.isEmpty, !u.contains(where: { "\($0)" == storage }) { throw BErr("IllegalStateException", "tunnel_no_emmc \(u)") }
        } catch let e as BErr where e.msg.hasPrefix("tunnel_no_emmc") || e.msg == "closed" { throw e }
        catch { /* ohne Antwort weiter */ }
        s.timeout = 20
        // 4. Upload anmelden: result 1 = los, 19 = gibt es schon → trotzdem senden (überschreibt; vorher NICHT löschen)
        try rpc(5, 2, "{\"type\":\"model\",\"storage\":\(q(storage)),\"path\":\(q(name)),\"total\":\(total)}")
        let ini = try reply(5, 2, interim: true)
        let r0 = num(ini, "result")
        if r0 != 1 && r0 != 19 { throw BErr("IllegalStateException", r0 == 20 ? "tunnel_full" : "tunnel_\(r0)") }
        let kib = min(1024, max(1, ((ini["reply"] as? [String: Any])?["chunk_size"] as? NSNumber)?.intValue ?? 255))
        let frag = kib * 1024
        // 5. Alle Stücke hintereinander OHNE Zwischenlesen (P2S: sonst -9203); letztes Stück mit MD5 der ganzen Datei (klein)
        let fh = try FileHandle(forReadingFrom: file); defer { try? fh.close() }
        var off: Int64 = 0, i = 0
        repeat {
            let n = Int(min(Int64(frag), total - off))
            let b = n > 0 ? fh.readData(ofLength: n) : Data()
            if b.count != n { throw BErr("IllegalStateException", "file_gone") }
            let last = off + Int64(n) >= total
            try rpc(5, 2, "{\"frag_id\":\(i),\"offset\":\(off),\"size\":\(n)" + (last ? ",\"file_md5\":\"\(md5)\"" : "") + "}", b)
            off += Int64(n); i += 1; progress(off, total)
        } while off < total
        // 6. Eine Schlussantwort: result 0 = gespeichert
        s.timeout = 120
        let fin = try reply(5, 2)
        let r1 = num(fin, "result")
        if r1 != 0 { throw BErr("IllegalStateException", r1 == 20 ? "tunnel_full" : "tunnel_\(r1)") }
        return name
    }

    private static func md5Hex(_ file: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: file); defer { try? fh.close() }
        var m = Insecure.MD5()
        while true {
            let c = fh.readData(ofLength: 65536); if c.isEmpty { break }
            m.update(data: c)
        }
        return m.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// TCP-Socket (BSD) mit optionalem TLS über Secure Transport — blockierend, mit Zeitlimit
final class TlsSock {
    let fd: Int32
    private var ctx: SSLContext?
    private let fdBox: UnsafeMutablePointer<Int32>
    private var rbuf = Data()
    private var closed = false
    var timeout: Int = 30 { didSet { setTimeout() } }

    init(host: String, port: Int, timeoutMs: Int) throws {
        var hints = addrinfo(); hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { throw BErr("UnknownHostException", host) }
        defer { freeaddrinfo(ai) }
        let s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard s >= 0 else { throw BErr("SocketException", "socket") }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Verbinden mit Zeitlimit: nicht blockierend + poll
        let fl = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, fl | O_NONBLOCK)
        let rc = connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
        if rc != 0 && errno != EINPROGRESS { Darwin.close(s); throw BErr("ConnectException", "connect \(errno)") }
        if rc != 0 {
            var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let n = poll(&p, 1, Int32(timeoutMs))
            var err: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
            if n <= 0 { Darwin.close(s); throw BErr("SocketTimeoutException", "connect timeout") }
            if err != 0 { Darwin.close(s); throw BErr("ConnectException", err == ECONNREFUSED ? "refused" : "connect \(err)") }
        }
        _ = fcntl(s, F_SETFL, fl)
        fd = s
        fdBox = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        fdBox.pointee = s
        setTimeout()
    }

    deinit { close(); fdBox.deallocate() }

    private func setTimeout() {
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// TLS-Handshake (Client). peerID: gleiche Kennung = Secure Transport setzt die zwischengespeicherte Sitzung fort.
    func startTLS(peerID: String) throws {
        guard let c = SSLCreateContext(kCFAllocatorDefault, .clientSide, .streamType) else { throw BErr("SSLException", "context") }
        SSLSetIOFuncs(c, tlsRead, tlsWrite)
        SSLSetConnection(c, UnsafeRawPointer(fdBox))
        SSLSetProtocolVersionMin(c, .tlsProtocol12)
        SSLSetProtocolVersionMax(c, .tlsProtocol12)
        SSLSetSessionOption(c, .breakOnServerAuth, true)   // eigene Prüfung: Druckerzertifikate sind selbst ausgestellt → annehmen
        let pid = Array(peerID.utf8)
        SSLSetPeerID(c, pid, pid.count)
        var st: OSStatus
        repeat { st = SSLHandshake(c) } while st == errSSLWouldBlock || st == errSSLPeerAuthCompleted
        guard st == noErr else { throw BErr("SSLException", "handshake \(st)") }
        ctx = c
    }

    func write(_ d: Data) throws {
        if let c = ctx {
            var off = 0
            while off < d.count {
                var n = 0
                let st = d.withUnsafeBytes { p in SSLWrite(c, p.baseAddress! + off, d.count - off, &n) }
                off += n
                if st != noErr && st != errSSLWouldBlock { throw BErr("IOException", "ssl write \(st)") }
                if st == errSSLWouldBlock && n == 0 { throw BErr("SocketTimeoutException", "write timeout") }
            }
        } else {
            var off = 0
            while off < d.count {
                let n = d.withUnsafeBytes { p in Darwin.write(fd, p.baseAddress! + off, d.count - off) }
                if n <= 0 { throw BErr("IOException", "write \(errno)") }
                off += n
            }
        }
    }

    private func fill() throws {
        var buf = [UInt8](repeating: 0, count: 16384)
        let cap = buf.count
        var n = 0
        if let c = ctx {
            let st = buf.withUnsafeMutableBytes { p in SSLRead(c, p.baseAddress!, cap, &n) }
            if n == 0 {
                if st == errSSLClosedGraceful || st == errSSLClosedNoNotify { throw BErr("IOException", "closed") }
                if st == errSSLWouldBlock { throw BErr("SocketTimeoutException", "Read timed out") }
                if st != noErr { throw BErr("IOException", "ssl read \(st)") }
            }
        } else {
            n = buf.withUnsafeMutableBytes { p in Darwin.read(fd, p.baseAddress!, cap) }
            if n == 0 { throw BErr("IOException", "closed") }
            if n < 0 { throw BErr(errno == EAGAIN ? "SocketTimeoutException" : "IOException", errno == EAGAIN ? "Read timed out" : "read \(errno)") }
        }
        rbuf.append(contentsOf: buf[0..<n])
    }

    /// Genau n Bytes lesen (Bambu Port 6000: Rahmenkopf + Nutzdaten)
    func readBytes(_ n: Int) throws -> Data {
        while rbuf.count < n { try fill() }
        let out = Data(rbuf.prefix(n))
        rbuf = Data(rbuf.dropFirst(n))
        return out
    }

    func readLine() throws -> String {
        while true {
            if let i = rbuf.firstIndex(of: 10) {
                let line = rbuf[rbuf.startIndex..<i]
                rbuf = Data(rbuf[(i + 1)...])
                return String(decoding: line, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            }
            try fill()
        }
    }

    func close() {
        if closed { return }
        closed = true
        if let c = ctx { SSLClose(c) }
        Darwin.close(fd)
    }
}

/// Secure-Transport-Rückrufe: Verbindung = Zeiger auf den Socket (blockierend, mit SO_RCVTIMEO/SO_SNDTIMEO)
private func tlsRead(_ conn: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ len: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = conn.assumingMemoryBound(to: Int32.self).pointee
    let want = len.pointee
    var got = 0
    while got < want {
        let n = Darwin.read(fd, data + got, want - got)
        if n > 0 { got += n; continue }
        len.pointee = got
        if n == 0 { return errSSLClosedGraceful }
        return errno == EAGAIN || errno == EWOULDBLOCK ? errSSLWouldBlock : errSecIO
    }
    len.pointee = got
    return noErr
}

private func tlsWrite(_ conn: SSLConnectionRef, _ data: UnsafeRawPointer, _ len: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = conn.assumingMemoryBound(to: Int32.self).pointee
    let want = len.pointee
    var put = 0
    while put < want {
        let n = Darwin.write(fd, data + put, want - put)
        if n > 0 { put += n; continue }
        len.pointee = put
        return errno == EAGAIN || errno == EWOULDBLOCK ? errSSLWouldBlock : errSecIO
    }
    len.pointee = put
    return noErr
}
