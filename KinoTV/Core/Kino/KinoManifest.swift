import Foundation

/// Error de un plugin de Kino (mismos codigos que la API de Kino: timeout, host_not_allowed, not_supported...).
struct KinoError: Error, LocalizedError {
    let code: String
    let message: String
    var host: String? = nil
    var errorDescription: String? { message.isEmpty ? code : message }
}

struct KinoSettingOption: Hashable {
    let value: String
    let label: String
}

struct KinoSetting: Identifiable, Hashable {
    let key: String
    let type: String        // select | toggle | text | url | number | password ...
    let label: String
    let hint: String
    let options: [KinoSettingOption]
    let defaultValue: String
    var id: String { key }
}

/// Contenido de kino-plugin.json que usa la app.
struct KinoManifest {
    static let maxApiVersion = 26

    var id = ""
    var name = ""
    var version = ""
    var entry = "plugin.js"
    var description = ""
    var author = ""
    var apiVersion = 1
    var hosts: [String] = []
    var fetchAny = false
    /// "" = sin navegador, "capture" (browser: true) o "pages" (browser: "pages").
    var browserMode = ""
    var capabilities: [String] = []
    var settings: [KinoSetting] = []
    var recommends: [String] = []
    /// Puertas que abre este plugin para otros (provides.<puerta>).
    var provides: [String] = []

    var hasBrowser: Bool { !browserMode.isEmpty }
    var canSearch: Bool { capabilities.contains("search") }
    var canHome: Bool { capabilities.contains("home") }
    var canEpisodes: Bool { capabilities.contains("episodes") }
    var canResolve: Bool { capabilities.contains("resolve") }

    /// ¿Puede el plugin pedir esta direccion? (lista `hosts`, o cualquiera con fetchHosts: "any")
    func allows(host: String) -> Bool {
        if fetchAny { return true }
        let h = host.lowercased()
        return hosts.contains { d in
            let dd = d.lowercased()
            return h == dd || h.hasSuffix("." + dd)
        }
    }

    static func parse(_ data: Data) -> KinoManifest? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var m = KinoManifest()
        m.id = jStr(o["id"]).trimmingCharacters(in: .whitespaces)
        m.name = jStr(o["name"])
        m.version = jStr(o["version"])
        let entry = jStr(o["entry"])
        if !entry.isEmpty { m.entry = entry }
        m.description = jStr(o["description"])
        m.author = jStr(o["author"])
        m.apiVersion = max(jInt(o["apiVersion"]), 1)
        m.hosts = (o["hosts"] as? [Any])?.map { jStr($0) }.filter { !$0.isEmpty } ?? []
        m.fetchAny = jStr(o["fetchHosts"]).lowercased() == "any"
        if let b = o["browser"] as? String {
            m.browserMode = b.lowercased() == "pages" ? "pages" : (b.isEmpty ? "" : "capture")
        } else if let b = o["browser"] as? Bool, b {
            m.browserMode = "capture"
        }
        m.capabilities = (o["capabilities"] as? [Any])?.map { jStr($0) } ?? []
        m.recommends = (o["recommends"] as? [Any])?.map { jStr($0) }.filter { !$0.isEmpty } ?? []
        if let p = o["provides"] as? [String: Any] { m.provides = Array(p.keys) }

        var settings: [KinoSetting] = []
        for s in (o["settings"] as? [Any]) ?? [] {
            guard let so = s as? [String: Any] else { continue }
            let key = jStr(so["key"])
            let type = jStr(so["type"])
            if key.isEmpty || type.isEmpty || type == "link" || type == "help" { continue }
            var opts: [KinoSettingOption] = []
            for op in (so["options"] as? [Any]) ?? [] {
                guard let oo = op as? [String: Any] else { continue }
                let v = jStr(oo["value"])
                opts.append(KinoSettingOption(value: v, label: jStr(oo["label"]).isEmpty ? v : jStr(oo["label"])))
            }
            var def = ""
            if let b = so["default"] as? Bool { def = b ? "true" : "false" } else { def = jStr(so["default"]) }
            if def.isEmpty && type == "select" { def = opts.first?.value ?? "" }
            settings.append(KinoSetting(key: key, type: type, label: jStr(so["label"]).isEmpty ? key : jStr(so["label"]),
                                        hint: jStr(so["hint"]), options: opts, defaultValue: def))
        }
        m.settings = settings

        // id valido: se usa como nombre de carpeta
        let ok = m.id.range(of: "^[A-Za-z0-9._-]{1,64}$", options: .regularExpression) != nil
        return (ok && !m.name.isEmpty) ? m : nil
    }
}
