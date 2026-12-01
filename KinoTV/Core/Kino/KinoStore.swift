import Foundation
import SwiftUI

// MARK: - Modelos de instalacion

struct InstalledKino: Codable, Identifiable, Hashable {
    var id: String        // id del manifest
    var repo: String      // "usuario/repositorio"
    var ref: String       // rama o etiqueta usada
    var name: String
    var version: String
    var enabled: Bool
}

/// Repositorio de GitHub: "usuario/repo", "usuario/repo@rama" o cualquier enlace de github.com / raw.githubusercontent.com.
struct KinoRepoSpec: Hashable {
    let owner: String
    let repo: String
    let ref: String?
    var slug: String { "\(owner)/\(repo)" }

    static func parse(_ raw: String) -> KinoRepoSpec? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        let low = s.lowercased()
        let hosts = ["github.com/", "www.github.com/", "raw.githubusercontent.com/"]
        if low.hasPrefix("http://") || low.hasPrefix("https://") || hosts.contains(where: { low.hasPrefix($0) }) {
            if !low.hasPrefix("http") { s = "https://" + s }
            guard let u = URL(string: s), let host = u.host?.lowercased() else { return nil }
            let parts = u.path.split(separator: "/").map(String.init)
            if host == "github.com" || host == "www.github.com" {
                guard parts.count >= 2 else { return nil }
                var repo = parts[1]
                if repo.lowercased().hasSuffix(".git") { repo = String(repo.dropLast(4)) }
                let ref: String? = (parts.count >= 4 && (parts[2] == "tree" || parts[2] == "blob")) ? parts[3] : nil
                return valid(parts[0], repo, ref)
            }
            if host == "raw.githubusercontent.com" {
                guard parts.count >= 3 else { return nil }
                return valid(parts[0], parts[1], parts[2])
            }
            return nil
        }
        var ref: String?
        var body = s
        if let at = s.firstIndex(of: "@") {
            ref = String(s[s.index(after: at)...])
            body = String(s[..<at])
        }
        let p = body.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 2 else { return nil }
        return valid(p[0], p[1], ref)
    }

    private static func valid(_ owner: String, _ repo: String, _ ref: String?) -> KinoRepoSpec? {
        // Los usuarios de GitHub no llevan puntos: asi "dominio.com/manifest.json" nunca se confunde con un repositorio.
        guard owner.range(of: "^[A-Za-z0-9-]{1,39}$", options: .regularExpression) != nil,
              repo.range(of: "^[A-Za-z0-9._-]{1,100}$", options: .regularExpression) != nil else { return nil }
        if let r = ref, r.range(of: "^[A-Za-z0-9._/-]{1,100}$", options: .regularExpression) == nil { return nil }
        return KinoRepoSpec(owner: owner, repo: repo, ref: ref)
    }
}

/// Lo que se descargo de un repositorio, pendiente de que el usuario confirme la instalacion.
struct KinoPreview: Identifiable {
    let id = UUID()
    let spec: KinoRepoSpec
    let ref: String
    let manifest: KinoManifest
    let manifestData: Data
    let source: String
    var installedVersion: String?
    var blockers: [String]
}

// MARK: - Utilidades

private final class OnceBox {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Espera `op`, pero devuelve `fallback` si se pasa de `seconds` (op sigue en segundo plano y se descarta).
func withDeadline<T>(_ seconds: Double, fallback: T, _ op: @escaping () async -> T) async -> T {
    await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        let box = OnceBox()
        Task { let v = await op(); if box.take() { cont.resume(returning: v) } }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if box.take() { cont.resume(returning: fallback) }
        }
    }
}

// MARK: - Almacen de plugins de Kino

@MainActor
final class KinoStore: ObservableObject {
    static let shared = KinoStore()

    @Published private(set) var plugins: [InstalledKino] = []
    private var manifests: [String: KinoManifest] = [:]
    private var sandboxes: [String: KinoSandbox] = [:]
    private var homeCache: (t: Date, rows: [HomeRow])?

    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("KinoPlugins", isDirectory: true)
    }
    private static func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    private static var registryURL: URL { root.appendingPathComponent("registry.json") }

    private init() {
        guard let d = try? Data(contentsOf: Self.registryURL),
              let list = try? JSONDecoder().decode([InstalledKino].self, from: d) else { return }
        for p in list {
            guard let md = try? Data(contentsOf: Self.dir(p.id).appendingPathComponent("kino-plugin.json")),
                  let m = KinoManifest.parse(md) else { continue }
            plugins.append(p)
            manifests[p.id] = m
        }
    }

    // MARK: Consultas

    func manifest(_ id: String) -> KinoManifest? { manifests[id] }
    func plugin(_ id: String) -> InstalledKino? { plugins.first { $0.id == id } }
    var hasActive: Bool { plugins.contains { $0.enabled } }

    /// Plugins "de contenido" activos (los que solo ofrecen una puerta, como el resolutor, no salen en Inicio ni Buscar).
    private func contentPlugins(_ test: (KinoManifest) -> Bool) -> [InstalledKino] {
        plugins.filter { p in
            guard p.enabled, let m = manifests[p.id] else { return false }
            return m.provides.isEmpty && test(m)
        }
    }

    func isInstalled(repo slug: String) -> Bool {
        plugins.contains { $0.repo.lowercased() == slug.lowercased() }
    }

    func pluginId(of item: MetaItem) -> String? {
        item.abase.hasPrefix("kino:") ? String(item.abase.dropFirst(5)) : nil
    }

    // MARK: Enlaces cortos

    /// Sigue un enlace corto (share.google, goo.gl, bit.ly...) hasta un repositorio de GitHub.
    /// Mira la direccion final y, si no es de GitHub, busca el primer enlace a un repositorio en la pagina.
    static func resolveShortLink(_ raw: String) async -> KinoRepoSpec? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard let u = URL(string: s), let host = u.host?.lowercased(),
              ["share.google", "g.co", "goo.gl", "bit.ly", "t.co", "tinyurl.com", "is.gd", "cutt.ly"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.setValue(KinoNative.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (d, r) = try? await URLSession.shared.data(for: req) else { return nil }
        if let final = r.url?.absoluteString, let spec = KinoRepoSpec.parse(final) { return spec }
        let html = String(data: d.prefix(600_000), encoding: .utf8) ?? ""
        let pattern = "github\\.com/([A-Za-z0-9-]{1,39})/([A-Za-z0-9._-]{1,100})"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let skip: Set<String> = ["features", "orgs", "topics", "sponsors", "login", "about", "pricing", "settings", "marketplace", "collections"]
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let o = Range(m.range(at: 1), in: html), let rp = Range(m.range(at: 2), in: html) else { continue }
            let owner = String(html[o]), repo = String(html[rp])
            if skip.contains(owner.lowercased()) { continue }
            if let spec = KinoRepoSpec.parse("https://github.com/\(owner)/\(repo)") { return spec }
        }
        return nil
    }

    // MARK: Instalacion

    private static func fetch(_ s: String, timeout: TimeInterval = 25) async -> (Data, Int)? {
        guard let u = URL(string: s) else { return nil }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("KinoTV-iOS", forHTTPHeaderField: "User-Agent")
        guard let (d, r) = try? await URLSession.shared.data(for: req), let h = r as? HTTPURLResponse else { return nil }
        return (d, h.statusCode)
    }

    private static func encodePath(_ p: String) -> String {
        p.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
    }

    /// Descarga manifest y codigo del repositorio (rama main/master, la indicada, o la ultima release).
    func preview(_ spec: KinoRepoSpec) async throws -> KinoPreview {
        for ref in (spec.ref.map { [$0] } ?? ["main", "master"]) {
            let base = "https://raw.githubusercontent.com/\(spec.owner)/\(spec.repo)/\(ref)/"
            guard let (md, st) = await Self.fetch(base + "kino-plugin.json"), st == 200, let m = KinoManifest.parse(md) else { continue }
            return try await finishPreview(spec, ref: ref, manifest: m, manifestData: md) { entry in
                await Self.fetch(base + Self.encodePath(entry))
            }
        }
        // Algunos repositorios solo publican el plugin compilado en "Releases".
        if let (rd, st) = await Self.fetch("https://api.github.com/repos/\(spec.owner)/\(spec.repo)/releases/latest"), st == 200,
           let rel = (try? JSONSerialization.jsonObject(with: rd)) as? [String: Any], let assets = rel["assets"] as? [[String: Any]] {
            func asset(_ name: String) -> String? { assets.first { jStr($0["name"]) == name }.map { jStr($0["browser_download_url"]) } }
            if let murl = asset("kino-plugin.json"), let (md, ms) = await Self.fetch(murl), ms == 200, let m = KinoManifest.parse(md) {
                return try await finishPreview(spec, ref: jStr(rel["tag_name"]), manifest: m, manifestData: md) { entry in
                    guard let eurl = asset(entry) else { return nil }
                    return await Self.fetch(eurl)
                }
            }
        }
        throw KinoError(code: "not_found", message: "No encontré kino-plugin.json en \(spec.slug). ¿Es un plugin de Kino?")
    }

    private func finishPreview(_ spec: KinoRepoSpec, ref: String, manifest m: KinoManifest, manifestData: Data,
                               entry: (String) async -> (Data, Int)?) async throws -> KinoPreview {
        guard let (sd, st) = await entry(m.entry), st == 200, !sd.isEmpty else {
            throw KinoError(code: "not_found", message: "No pude descargar \(m.entry) de \(spec.slug).")
        }
        guard sd.count <= 8_000_000, let src = String(data: sd, encoding: .utf8) else {
            throw KinoError(code: "bad_plugin", message: "El archivo del plugin es demasiado grande o no es texto.")
        }
        var blockers: [String] = []
        if m.apiVersion > KinoManifest.maxApiVersion {
            blockers.append("Requiere apiVersion \(m.apiVersion); esta app llega hasta la \(KinoManifest.maxApiVersion).")
        }
        return KinoPreview(spec: spec, ref: ref, manifest: m, manifestData: manifestData, source: src,
                           installedVersion: plugin(m.id)?.version, blockers: blockers)
    }

    /// Guarda el plugin en disco y comprueba que su codigo se carga. Si no carga, lo desinstala y avisa.
    func install(_ pv: KinoPreview) async throws {
        guard pv.blockers.isEmpty else { throw KinoError(code: "unsupported", message: pv.blockers.joined(separator: " ")) }
        // Prueba de carga ANTES de guardar nada: un plugin roto no debe quedar instalado.
        let probe = KinoSandbox(manifest: pv.manifest, source: pv.source)
        let names = try await probe.exportNames()
        guard names.contains("resolve") || names.contains("search") || names.contains("home") else {
            throw KinoError(code: "bad_plugin", message: "El código no exporta resolve, search ni home.")
        }

        let dir = Self.dir(pv.manifest.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try pv.manifestData.write(to: dir.appendingPathComponent("kino-plugin.json"), options: .atomic)
        try Data(pv.source.utf8).write(to: dir.appendingPathComponent("plugin.js"), options: .atomic)

        var rec = InstalledKino(id: pv.manifest.id, repo: pv.spec.slug, ref: pv.ref, name: pv.manifest.name,
                                version: pv.manifest.version, enabled: true)
        if let i = plugins.firstIndex(where: { $0.id == rec.id }) {
            rec.enabled = plugins[i].enabled
            plugins[i] = rec
        } else {
            plugins.append(rec)
        }
        manifests[rec.id] = pv.manifest
        sandboxes[rec.id] = nil
        homeCache = nil
        saveRegistry()
    }

    func remove(_ id: String) {
        plugins.removeAll { $0.id == id }
        manifests[id] = nil
        sandboxes[id] = nil
        homeCache = nil
        try? FileManager.default.removeItem(at: Self.dir(id))
        UserDefaults.standard.removeObject(forKey: "kino.\(id).storage")
        UserDefaults.standard.removeObject(forKey: KinoNative.configKey(id))
        saveRegistry()
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard let i = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[i].enabled = on
        homeCache = nil
        saveRegistry()
    }

    /// Busca una version nueva en el repositorio y la instala si cambio. Devuelve un mensaje para el usuario.
    func checkUpdate(_ id: String) async -> String {
        guard let rec = plugin(id), let spec = KinoRepoSpec.parse("\(rec.repo)@\(rec.ref)") else { return "No se pudo comprobar." }
        do {
            let pv = try await preview(spec)
            let current = (try? String(contentsOf: Self.dir(id).appendingPathComponent("plugin.js"), encoding: .utf8)) ?? ""
            if pv.manifest.version == rec.version && pv.source == current { return "\(rec.name) ya está al día (v\(rec.version))." }
            try await install(pv)
            return "\(rec.name) actualizado a v\(pv.manifest.version)."
        } catch {
            return "No se pudo actualizar: \(error.localizedDescription)"
        }
    }

    private func saveRegistry() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(plugins) { try? d.write(to: Self.registryURL, options: .atomic) }
    }

    // MARK: Ajustes de cada plugin

    func configValues(_ id: String) -> [String: Any] {
        guard let m = manifests[id] else { return [:] }
        return KinoNative.readConfig(m)
    }

    func setConfig(_ id: String, key: String, value: Any) {
        KinoNative.writeConfig(id, key: key, value: value)
        homeCache = nil
        objectWillChange.send()
    }

    // MARK: Llamadas

    private func sandbox(for id: String) -> KinoSandbox? {
        if let s = sandboxes[id] { return s }
        guard let m = manifests[id],
              let src = try? String(contentsOf: Self.dir(id).appendingPathComponent("plugin.js"), encoding: .utf8) else { return nil }
        let s = KinoSandbox(manifest: m, source: src)
        sandboxes[id] = s
        return s
    }

    func call(_ id: String, _ fn: String, _ args: [Any], timeout: TimeInterval = 30) async throws -> Any? {
        guard let sb = sandbox(for: id) else { throw KinoError(code: "not_found", message: "El plugin no está instalado.") }
        return try await sb.call(fn, args, timeout: timeout)
    }

    /// kino.plugins.call(alias, call, arg): busca el plugin que abre esa puerta y llama a proto_<alias>_<call>.
    func callDoor(_ alias: String, _ call: String, _ arg: Any?, from: String) async throws -> Any? {
        guard let provider = plugins.first(where: { $0.enabled && $0.id != from && (manifests[$0.id]?.provides.contains(alias) ?? false) }) else {
            throw KinoError(code: "not_found", message: "Falta un plugin que ofrezca «\(alias)». Instala xuper-plugin/kino-plugin-kino-resolver.")
        }
        return try await self.call(provider.id, "proto_\(alias)_\(call)", [arg ?? NSNull()], timeout: 60)
    }

    // MARK: Conversion de resultados a modelos de la app

    private func metaItem(_ o: [String: Any], _ p: InstalledKino) -> MetaItem? {
        let rid = jStr(o["id"]), ref = jStr(o["ref"]), title = jStr(o["title"])
        guard !rid.isEmpty, !ref.isEmpty, !title.isEmpty else { return nil }
        let type: String
        switch jStr(o["kind"]) {
        case "series": type = "series"
        case "live": type = "tv"
        case "movie", "": type = "movie"
        default: return nil   // musica y podcasts: la app todavia no los muestra
        }
        return MetaItem(id: "kino:\(p.id):\(rid)", type: type, name: title, poster: (o["poster"] as? String) ?? "",
                        desc: jStr(o["overview"]), year: jStr(o["year"]), abase: "kino:\(p.id)", ref: ref)
    }

    private func rawItems(_ v: Any?) -> [[String: Any]] {
        var arr: [Any] = []
        if let a = v as? [Any] { arr = a } else if let o = v as? [String: Any], let a = o["items"] as? [Any] { arr = a }
        return arr.compactMap { $0 as? [String: Any] }
    }

    private func items(_ v: Any?, _ p: InstalledKino, limit: Int = 30) -> [MetaItem] {
        Array(rawItems(v).compactMap { metaItem($0, p) }.prefix(limit))
    }

    func streamOption(_ o: [String: Any], plugin name: String) -> StreamOption? {
        guard let url = o["url"] as? String, url.lowercased().hasPrefix("http"),
              o["drm"] == nil, (o["source"] as? String) != "plugin" else { return nil }
        var headers: [String: String] = [:]
        for (k, v) in (o["headers"] as? [String: Any]) ?? [:] { headers[k] = jStr(v) }
        var subs: [SubTrack] = []
        for s in (o["subtitles"] as? [Any]) ?? [] {
            guard let so = s as? [String: Any], let u = so["url"] as? String, !u.isEmpty else { continue }
            let lang = jStr(so["lang"]).lowercased()
            if lang.hasPrefix("es") || lang.hasPrefix("spa") || lang.hasPrefix("lat") {
                subs.append(SubTrack(url: u, lang: "spa", label: "Español"))
            } else if lang.hasPrefix("en") {
                subs.append(SubTrack(url: u, lang: "eng", label: "English"))
            }
        }
        let host = URL(string: url)?.host ?? ""
        return StreamOption(url: url, label: host.isEmpty ? name : "\(name) · \(host)", score: 100, headers: headers, subs: subs)
    }

    // MARK: Inicio

    func homeRows(force: Bool = false) async -> [HomeRow] {
        if !force, let c = homeCache, Date().timeIntervalSince(c.t) < 600 { return c.rows }
        let targets = contentPlugins { $0.canHome }
        guard !targets.isEmpty else { return [] }
        let parts: [(Int, [HomeRow])] = await withTaskGroup(of: (Int, [HomeRow]).self) { g in
            for (i, p) in targets.enumerated() {
                g.addTask { (i, await self.homeRowsFor(p)) }
            }
            var out: [(Int, [HomeRow])] = []
            for await r in g { out.append(r) }
            return out
        }
        let rows = parts.sorted { $0.0 < $1.0 }.flatMap { $0.1 }
        homeCache = (Date(), rows)
        return rows
    }

    private func homeRowsFor(_ p: InstalledKino) async -> [HomeRow] {
        guard let v = try? await call(p.id, "home", [], timeout: 30), let rows = v as? [Any] else { return [] }
        var out: [HomeRow] = []
        for r in rows.prefix(8) {
            guard let ro = r as? [String: Any] else { continue }
            let its = items(ro["items"], p)
            if its.isEmpty { continue }
            out.append(HomeRow(id: "kino|\(p.id)|\(jStr(ro["id"]))", title: "\(p.name) · \(jStr(ro["title"]))", items: its))
        }
        return out
    }

    // MARK: Buscar

    func search(_ q: String) async -> [MetaItem] {
        let targets = contentPlugins { $0.canSearch }
        guard !targets.isEmpty else { return [] }
        let parts: [(Int, [MetaItem])] = await withTaskGroup(of: (Int, [MetaItem]).self) { g in
            for (i, p) in targets.enumerated() {
                g.addTask {
                    let args: [String: Any] = ["q": q, "type": "any", "year": 0, "season": 0, "episode": 0, "tmdbId": 0,
                                               "originalTitle": "", "altTitles": [String](), "cursor": NSNull()]
                    let v = try? await self.call(p.id, "search", [args], timeout: 25)
                    return (i, await self.items(v, p, limit: 24))
                }
            }
            var out: [(Int, [MetaItem])] = []
            for await r in g { out.append(r) }
            return out
        }
        return parts.sorted { $0.0 < $1.0 }.flatMap { $0.1 }
    }

    // MARK: Detalle (episodios) y fuentes de un item de un plugin de Kino

    func meta(for item: MetaItem) async -> MetaDetail? {
        guard let pid = pluginId(of: item), let man = manifests[pid] else { return nil }
        var d = MetaDetail()
        d.name = item.name
        d.poster = item.poster
        d.desc = item.desc
        d.line = item.year
        guard item.type == "series", man.canEpisodes else { return d }

        guard let v = try? await call(pid, "episodes", [item.ref], timeout: 30), let o = v as? [String: Any] else { return d }
        if let s = o["series"] as? [String: Any] {
            if !jStr(s["title"]).isEmpty { d.name = jStr(s["title"]) }
            if !jStr(s["overview"]).isEmpty { d.desc = jStr(s["overview"]) }
            if let pst = s["poster"] as? String, !pst.isEmpty { d.poster = pst }
        }
        var map: [Int: [Episode]] = [:]
        for e in (o["episodes"] as? [Any]) ?? [] {
            guard let eo = e as? [String: Any], !jStr(eo["ref"]).isEmpty else { continue }
            let season = eo["season"] == nil ? 1 : jInt(eo["season"])
            map[season, default: []].append(Episode(id: jStr(eo["ref"]), season: season, number: jInt(eo["number"]), title: jStr(eo["title"])))
        }
        let keys = map.keys.sorted { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
        for k in keys {
            let eps = (map[k] ?? []).enumerated().sorted { x, y in
                x.element.number != y.element.number ? x.element.number < y.element.number : x.offset < y.offset
            }.map { $0.element }
            d.seasons.append(Season(number: k, episodes: eps))
        }
        return d
    }

    /// Fuentes de un item que nacio en un plugin de Kino: su `resolve` recibe la referencia (o la del episodio).
    func sources(item: MetaItem, request: SourcesRequest) async -> SourcesResult {
        var res = SourcesResult()
        guard let pid = pluginId(of: item), let p = plugin(pid), manifests[pid]?.canResolve == true else {
            res.notes.append("El plugin de este título no está disponible.")
            return res
        }
        res.asked = 1
        do {
            let v = try await call(pid, "resolve", [request.vid], timeout: 60)
            res.answered = 1
            if let o = v as? [String: Any], let s = streamOption(o, plugin: p.name) {
                res.streams = [s]
                res.subs = s.subs
            } else {
                res.notes.append("\(p.name) respondió sin un enlace reproducible (¿DRM o formato no soportado?).")
            }
        } catch {
            res.notes.append("\(p.name): \(error.localizedDescription)")
        }
        return res
    }

    // MARK: Fuentes de respaldo para titulos de Cinemeta / TMDB (items de Stremio)

    /// Pregunta a los plugins de Kino con busqueda + resolve si tienen el titulo (asi funciona Kino de verdad).
    func fallbackSources(item: MetaItem, request: SourcesRequest, titles ts: TitleSet) async -> SourcesResult {
        let targets = contentPlugins { $0.canSearch && $0.canResolve }
        var total = SourcesResult()
        guard !targets.isEmpty else { return total }
        let parts: [SourcesResult] = await withTaskGroup(of: SourcesResult.self) { g in
            for p in targets { g.addTask { await self.fallbackOne(p, item: item, request: request, ts: ts) } }
            var out: [SourcesResult] = []
            for await r in g { out.append(r) }
            return out
        }
        for r in parts {
            total.streams += r.streams
            total.subs += r.subs
            total.asked += r.asked
            total.answered += r.answered
            total.notes += r.notes
        }
        return total
    }

    private func fallbackOne(_ p: InstalledKino, item: MetaItem, request: SourcesRequest, ts: TitleSet) async -> SourcesResult {
        var out = SourcesResult()
        guard let man = manifests[p.id] else { return out }
        out.asked = 1
        let isSeries = isSeriesType(item.type)
        let kind = isSeries ? "series" : "movie"
        let wanted = ts.titles + (ts.original.isEmpty ? [] : [ts.original])

        for title in ts.titles.prefix(3) {
            let q: [String: Any] = ["q": title, "type": kind, "year": ts.year, "season": request.season, "episode": request.episode,
                                    "tmdbId": ts.tmdbId, "originalTitle": ts.original, "altTitles": ts.titles, "cursor": NSNull()]
            guard let v = try? await call(p.id, "search", [q], timeout: 25) else { continue }
            out.answered = 1
            guard let best = Self.pickBest(rawItems(v), kind: kind, titles: wanted, year: ts.year) else { continue }
            var ref = jStr(best["ref"])
            if isSeries {
                guard man.canEpisodes, let eps = try? await call(p.id, "episodes", [ref], timeout: 30),
                      let epRef = Self.findEpisode(eps, season: request.season, number: request.episode) else {
                    out.notes.append("\(p.name): encontró la serie pero no el episodio.")
                    break
                }
                ref = epRef
            }
            do {
                let s = try await call(p.id, "resolve", [ref], timeout: 60)
                if let o = s as? [String: Any], let st = streamOption(o, plugin: p.name) {
                    out.streams.append(st)
                    out.subs += st.subs
                } else {
                    out.notes.append("\(p.name): sin enlace reproducible.")
                }
            } catch {
                out.notes.append("\(p.name): \(error.localizedDescription)")
            }
            break
        }
        return out
    }

    // MARK: Coincidencia de titulos

    nonisolated static func norm(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    nonisolated static func titleScore(_ cand: String, _ wanted: [String]) -> Double {
        let c = norm(cand)
        if c.isEmpty { return 0 }
        var best = 0.0
        for w in wanted {
            let n = norm(w)
            if n.isEmpty { continue }
            if c == n { return 1 }
            if c.contains(n) || n.contains(c) {
                best = max(best, 0.8 * Double(min(c.count, n.count)) / Double(max(c.count, n.count)) + 0.2)
            }
        }
        return best
    }

    nonisolated static func pickBest(_ cands: [[String: Any]], kind: String, titles: [String], year: Int) -> [String: Any]? {
        var best: [String: Any]?
        var bestScore = 0.0
        for c in cands {
            let k = jStr(c["kind"])
            if !k.isEmpty && k != kind { continue }
            var s = max(titleScore(jStr(c["title"]), titles), titleScore(jStr(c["originalTitle"]), titles))
            let cy = jInt(c["year"])
            if year > 0 && cy > 0 && abs(cy - year) > 1 { s -= 0.3 }
            if s > bestScore { bestScore = s; best = c }
        }
        return bestScore >= 0.6 ? best : nil
    }

    nonisolated static func findEpisode(_ v: Any?, season: Int, number: Int) -> String? {
        guard let o = v as? [String: Any], let eps = o["episodes"] as? [Any] else { return nil }
        for e in eps {
            guard let eo = e as? [String: Any] else { continue }
            let s = eo["season"] == nil ? 1 : jInt(eo["season"])
            if jInt(eo["number"]) == number && (season == 0 || s == season) && !jStr(eo["ref"]).isEmpty { return jStr(eo["ref"]) }
        }
        return nil
    }
}
