import Foundation
import CryptoKit
import CommonCrypto

/// Detiene o filtra las redirecciones de kino.fetch (cada salto se comprueba contra la lista de dominios).
private final class KinoRedirectGuard: NSObject, URLSessionTaskDelegate {
    let manual: Bool
    let allows: (String) -> Bool
    init(manual: Bool, allows: @escaping (String) -> Bool) {
        self.manual = manual
        self.allows = allows
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if manual { completionHandler(nil); return }
        if let h = request.url?.host, allows(h) { completionHandler(request) } else { completionHandler(nil) }
    }
}

/// Funciones del objeto `kino` que se resuelven en Swift. Una instancia por plugin.
final class KinoNative {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    let manifest: KinoManifest
    private let session: URLSession
    private let lock = NSLock()

    init(manifest: KinoManifest) {
        self.manifest = manifest
        let cfg = URLSessionConfiguration.ephemeral   // cookies propias de este plugin, solo en memoria
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpShouldSetCookies = true
        session = URLSession(configuration: cfg)
    }

    // MARK: Ajustes del plugin (los edita la pantalla generada desde el manifest)

    static func configKey(_ id: String) -> String { "kino.\(id).config" }

    static func readConfig(_ m: KinoManifest) -> [String: Any] {
        var out: [String: Any] = [:]
        for s in m.settings {
            out[s.key] = s.type == "toggle" ? (s.defaultValue == "true") as Any : s.defaultValue as Any
        }
        let saved = UserDefaults.standard.dictionary(forKey: configKey(m.id)) ?? [:]
        for (k, v) in saved { out[k] = v }
        return out
    }

    static func writeConfig(_ id: String, key: String, value: Any) {
        var saved = UserDefaults.standard.dictionary(forKey: configKey(id)) ?? [:]
        saved[key] = value
        UserDefaults.standard.set(saved, forKey: configKey(id))
    }

    // MARK: Almacenamiento (kino.storage)

    private var storageKey: String { "kino.\(manifest.id).storage" }

    private func loadStorage() -> [String: [String: Any]] {
        (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: [String: Any]]) ?? [:]
    }

    private func saveStorage(_ s: [String: [String: Any]]) {
        UserDefaults.standard.set(s, forKey: storageKey)
    }

    // MARK: Llamadas sincronas

    private func str(_ a: [Any], _ i: Int) -> String { i < a.count ? jStr(a[i]) : "" }
    private func opts(_ a: [Any], _ i: Int) -> [String: Any] { (i < a.count ? a[i] as? [String: Any] : nil) ?? [:] }

    func sync(_ name: String, _ a: [Any]) throws -> Any? {
        switch name {
        case "log":
            #if DEBUG
            print("[kino:\(manifest.id)]", str(a, 0))
            #endif
            return nil

        case "storage.get":
            lock.lock(); defer { lock.unlock() }
            var st = loadStorage()
            let k = str(a, 0)
            guard let e = st[k], let v = e["v"] as? String else { return nil }
            if let exp = e["e"] as? Double, exp < Date().timeIntervalSince1970 {
                st[k] = nil
                saveStorage(st)
                return nil
            }
            return v

        case "storage.set":
            lock.lock(); defer { lock.unlock() }
            var st = loadStorage()
            var e: [String: Any] = ["v": str(a, 1)]
            if let ttl = opts(a, 2)["ttlMs"] as? Double, ttl > 0 { e["e"] = Date().timeIntervalSince1970 + ttl / 1000 }
            st[str(a, 0)] = e
            saveStorage(st)
            return nil

        case "storage.remove":
            lock.lock(); defer { lock.unlock() }
            var st = loadStorage()
            st[str(a, 0)] = nil
            saveStorage(st)
            return nil

        case "storage.keys":
            lock.lock(); defer { lock.unlock() }
            let now = Date().timeIntervalSince1970
            return loadStorage().filter { ($0.value["e"] as? Double ?? .infinity) > now }.keys.sorted()

        case "config.get":
            return Self.readConfig(manifest)[str(a, 0)]

        case "config.all":
            return Self.readConfig(manifest)

        case "cookies.get":
            guard let url = URL(string: str(a, 0)), let host = url.host, manifest.allows(host: host) else { return nil }
            let name = str(a, 1)
            return session.configuration.httpCookieStorage?.cookies(for: url)?.first { $0.name == name }?.value

        case "cookies.clear":
            if let st = session.configuration.httpCookieStorage { for c in st.cookies ?? [] { st.deleteCookie(c) } }
            return nil

        case "crypto.hash": return try cryptoHash(a)
        case "crypto.hmac": return try cryptoHmac(a)
        case "crypto.encrypt": return try cryptoCipher(a, encrypt: true)
        case "crypto.decrypt": return try cryptoCipher(a, encrypt: false)

        case "crypto.convert":
            return try encode(try decode(str(a, 0), str(a, 1)), str(a, 2))

        case "crypto.randomBytes":
            var bytes = [UInt8](repeating: 0, count: max(1, min(jInt(a.first), 1024)))
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let enc = str(a, 1)
            return try encode(Data(bytes), enc.isEmpty ? "hex" : enc)

        case "crypto.uuid":
            return UUID().uuidString.lowercased()

        case "secret":
            throw KinoError(code: "not_allowed", message: "kino.secret no está disponible en esta versión.")

        case "html.select":
            throw KinoError(code: "not_supported", message: "kino.html.select todavía no está disponible en iOS: el plugin debe analizar el HTML por su cuenta.")

        default:
            throw KinoError(code: "not_supported", message: "Función no disponible: \(name)")
        }
    }

    // MARK: Cifrado

    private func decode(_ s: String, _ encoding: String) throws -> Data {
        switch encoding.isEmpty ? "utf8" : encoding {
        case "utf8":
            return Data(s.utf8)
        case "hex":
            var out = Data()
            var chars = Array(s.filter { !$0.isWhitespace })
            if chars.count % 2 == 1 { chars.insert("0", at: 0) }
            var i = 0
            while i < chars.count {
                guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else {
                    throw KinoError(code: "crypto_error", message: "Hexadecimal inválido")
                }
                out.append(b)
                i += 2
            }
            return out
        case "base64":
            var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while t.count % 4 != 0 { t += "=" }
            guard let d = Data(base64Encoded: t, options: .ignoreUnknownCharacters) else {
                throw KinoError(code: "crypto_error", message: "Base64 inválido")
            }
            return d
        default:
            throw KinoError(code: "crypto_error", message: "Codificación desconocida: \(encoding)")
        }
    }

    private func encode(_ d: Data, _ encoding: String) throws -> String {
        switch encoding.isEmpty ? "utf8" : encoding {
        case "utf8": return String(decoding: d, as: UTF8.self)
        case "hex": return d.map { String(format: "%02x", $0) }.joined()
        case "base64": return d.base64EncodedString()
        default: throw KinoError(code: "crypto_error", message: "Codificación desconocida: \(encoding)")
        }
    }

    private func cryptoHash(_ a: [Any]) throws -> String {
        let o = opts(a, 2)
        let data = try decode(str(a, 1), jStr(o["inputEncoding"]))
        let digest: [UInt8]
        switch str(a, 0) {
        case "md5": digest = Array(Insecure.MD5.hash(data: data))
        case "sha1": digest = Array(Insecure.SHA1.hash(data: data))
        case "sha256": digest = Array(SHA256.hash(data: data))
        case "sha512": digest = Array(SHA512.hash(data: data))
        default: throw KinoError(code: "crypto_error", message: "Algoritmo no soportado")
        }
        let enc = jStr(o["outputEncoding"])
        return try encode(Data(digest), enc.isEmpty ? "hex" : enc)
    }

    private func cryptoHmac(_ a: [Any]) throws -> String {
        let o = opts(a, 3)
        let key = SymmetricKey(data: try decode(str(a, 1), jStr(o["keyEncoding"])))
        let data = try decode(str(a, 2), jStr(o["inputEncoding"]))
        let mac: [UInt8]
        switch str(a, 0) {
        case "md5": mac = Array(HMAC<Insecure.MD5>.authenticationCode(for: data, using: key))
        case "sha1": mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
        case "sha256": mac = Array(HMAC<SHA256>.authenticationCode(for: data, using: key))
        case "sha512": mac = Array(HMAC<SHA512>.authenticationCode(for: data, using: key))
        default: throw KinoError(code: "crypto_error", message: "Algoritmo no soportado")
        }
        let enc = jStr(o["outputEncoding"])
        return try encode(Data(mac), enc.isEmpty ? "hex" : enc)
    }

    /// AES en modo CBC, ECB y GCM (el de CTR no esta soportado todavia).
    private func cryptoCipher(_ a: [Any], encrypt: Bool) throws -> String {
        let alg = str(a, 0).lowercased()
        let o = opts(a, 1)
        let parts = alg.split(separator: "-").map(String.init)
        guard parts.count == 3, parts[0] == "aes" else { throw KinoError(code: "crypto_error", message: "Cifrado no soportado: \(alg)") }
        let mode = parts[2]

        let key = try decode(jStr(o["key"]), jStr(o["keyEncoding"]))
        guard [16, 24, 32].contains(key.count) else { throw KinoError(code: "crypto_error", message: "Longitud de clave inválida") }
        let iv: Data? = try (jStr(o["iv"]).isEmpty ? nil : decode(jStr(o["iv"]), jStr(o["ivEncoding"])))
        let inEnc = jStr(o["inputEncoding"]).isEmpty ? (encrypt ? "utf8" : "base64") : jStr(o["inputEncoding"])
        let outEnc = jStr(o["outputEncoding"]).isEmpty ? (encrypt ? "base64" : "utf8") : jStr(o["outputEncoding"])
        let data = try decode(jStr(o["data"]), inEnc)
        let pad = jStr(o["padding"]) != "none"

        let result: Data
        switch mode {
        case "gcm":
            guard let iv = iv else { throw KinoError(code: "crypto_error", message: "GCM necesita iv") }
            let aad = try (jStr(o["aad"]).isEmpty ? Data() : decode(jStr(o["aad"]), jStr(o["aadEncoding"])))
            let sk = SymmetricKey(data: key)
            do {
                let nonce = try AES.GCM.Nonce(data: iv)
                if encrypt {
                    let box = try AES.GCM.seal(data, using: sk, nonce: nonce, authenticating: aad)
                    result = box.ciphertext + box.tag
                } else {
                    guard data.count >= 16 else { throw KinoError(code: "crypto_error", message: "Datos demasiado cortos") }
                    let ct = data.prefix(data.count - 16)
                    let tag = data.suffix(16)
                    let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
                    result = try AES.GCM.open(box, using: sk, authenticating: aad)
                }
            } catch let e as KinoError {
                throw e
            } catch {
                throw KinoError(code: "crypto_error", message: "AES-GCM falló")
            }
        case "cbc", "ecb":
            if mode == "cbc" && (iv?.count ?? 0) != 16 { throw KinoError(code: "crypto_error", message: "CBC necesita un iv de 16 bytes") }
            result = try ccCrypt(encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt), key, iv, data, ecb: mode == "ecb", pad: pad)
        default:
            throw KinoError(code: "crypto_error", message: "Modo no soportado: \(mode)")
        }
        return try encode(result, outEnc)
    }

    private func ccCrypt(_ op: CCOperation, _ key: Data, _ iv: Data?, _ data: Data, ecb: Bool, pad: Bool) throws -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        var options = CCOptions(pad ? kCCOptionPKCS7Padding : 0)
        if ecb { options |= CCOptions(kCCOptionECBMode) }
        let outCount = out.count
        let ivData = iv ?? Data()
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    ivData.withUnsafeBytes { ivPtr in
                        CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), options,
                                keyPtr.baseAddress, key.count,
                                iv == nil ? nil : ivPtr.baseAddress,
                                dataPtr.baseAddress, data.count,
                                outPtr.baseAddress, outCount, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw KinoError(code: "crypto_error", message: "AES falló (\(status))") }
        return out.prefix(moved)
    }

    // MARK: Llamadas asincronas

    func asyncCall(_ name: String, _ a: [Any]) async throws -> Any? {
        switch name {
        case "fetch":
            return try await doFetch(a)

        case "meta":
            return nil   // kino.meta aun no tiene fuente en iOS: los plugins lo tratan como "sin datos"

        case "tmdb":
            let key = Prefs.tmdbKey
            guard !key.isEmpty else {
                throw KinoError(code: "not_allowed", message: "Agrega tu clave de TMDB en Ajustes para usar kino.tmdb.")
            }
            var path = str(a, 0)
            if !path.hasPrefix("/") { path = "/" + path }
            var comps = URLComponents(string: "https://api.themoviedb.org/3" + path)
            var items: [URLQueryItem] = [URLQueryItem(name: "api_key", value: key)]
            for (k, v) in opts(a, 1) { items.append(URLQueryItem(name: k, value: jStr(v))) }
            comps?.queryItems = items
            guard let url = comps?.url, let (d, r) = try? await session.data(from: url),
                  (r as? HTTPURLResponse)?.statusCode == 200 else {
                throw KinoError(code: "failed", message: "TMDB no respondió")
            }
            return try? JSONSerialization.jsonObject(with: d)

        case "plugins.call":
            let arg: Any? = a.count > 2 && !(a[2] is NSNull) ? a[2] : nil
            return try await KinoStore.shared.callDoor(str(a, 0), str(a, 1), arg, from: manifest.id)

        case "browser.capture":
            guard manifest.hasBrowser else { throw KinoError(code: "not_allowed", message: "El plugin no declaró navegador.") }
            return try await KinoBrowser.shared.capture(url: str(a, 0), options: opts(a, 1), allows: { self.manifest.fetchAny || self.manifest.allows(host: $0) })

        case "browser.page":
            guard manifest.browserMode == "pages" else { throw KinoError(code: "not_allowed", message: "El plugin no declaró \"browser\": \"pages\".") }
            return try await KinoBrowser.shared.page(url: str(a, 0), options: opts(a, 1))

        default:
            throw KinoError(code: "not_supported", message: "Función no disponible: \(name)")
        }
    }

    // MARK: kino.fetch

    private func doFetch(_ a: [Any]) async throws -> Any? {
        guard let url = URL(string: str(a, 0)), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host else {
            throw KinoError(code: "invalid_request", message: "Dirección inválida")
        }
        guard manifest.allows(host: host) else {
            throw KinoError(code: "host_not_allowed", message: "El plugin no declaró el dominio \(host).", host: host)
        }
        let o = opts(a, 1)
        let timeout = min(max((o["timeoutMs"] as? Double ?? 15000) / 1000, 1), 30)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = (o["method"] as? String ?? "GET").uppercased()
        var hasUA = false
        for (k, v) in (o["headers"] as? [String: Any]) ?? [:] {
            if k.lowercased() == "user-agent" { hasUA = true }
            req.setValue(jStr(v), forHTTPHeaderField: k)
        }
        if !hasUA { req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent") }
        req.httpShouldHandleCookies = (o["cookies"] as? Bool) ?? true

        switch o["body"] {
        case let s as String:
            req.httpBody = Data(s.utf8)
        case let b as [String: Any]:
            if let j = b["json"] {
                req.httpBody = try? JSONSerialization.data(withJSONObject: j, options: [.fragmentsAllowed])
                if req.value(forHTTPHeaderField: "Content-Type") == nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            } else if let f = b["form"] as? [String: Any] {
                var comps = URLComponents()
                comps.queryItems = f.map { URLQueryItem(name: $0.key, value: jStr($0.value)) }
                req.httpBody = Data((comps.percentEncodedQuery ?? "").utf8)
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                }
            } else if let b64 = b["base64"] as? String {
                req.httpBody = Data(base64Encoded: b64)
            }
        default:
            break
        }

        let manual = (o["redirect"] as? String) == "manual"
        let allowed: (String) -> Bool = { [manifest] h in manifest.allows(host: h) }
        let guardDelegate = KinoRedirectGuard(manual: manual, allows: allowed)
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req, delegate: guardDelegate)
        } catch let e as URLError {
            if e.code == .timedOut { throw KinoError(code: "timeout", message: "La petición tardó demasiado") }
            if e.code == .cancelled { throw KinoError(code: "timeout", message: "Petición cancelada") }
            throw KinoError(code: "network", message: e.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse else { throw KinoError(code: "network", message: "Respuesta inválida") }

        var body = data
        var truncated = false
        let cap = min(max(jInt(o["maxBytes"]), 0), 2_000_000)
        let hardCap = 5_000_000
        if cap > 0 && body.count > cap { body = body.prefix(cap); truncated = true }
        else if body.count > hardCap { body = body.prefix(hardCap); truncated = true }

        var text: String
        var binary = false
        if let t = String(data: body, encoding: .utf8) {
            text = t
        } else if let t = String(data: body, encoding: .isoLatin1) {
            text = t
            binary = true
        } else {
            text = ""
            binary = true
        }
        let marker = jStr(o["stopAt"])
        if !marker.isEmpty, let r = text.range(of: marker, options: .caseInsensitive) {
            if r.upperBound != text.endIndex { truncated = true }
            text = String(text[..<r.upperBound])
        }

        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            let key = String(describing: k).lowercased()
            if key == "set-cookie" { continue }
            headers[key] = String(describing: v)
        }
        var out: [String: Any] = [
            "ok": (200..<300).contains(http.statusCode),
            "status": http.statusCode,
            "url": http.url?.absoluteString ?? url.absoluteString,
            "headers": headers,
            "text": text,
            "truncated": truncated
        ]
        if binary { out["b64"] = body.base64EncodedString() }
        return out
    }
}
