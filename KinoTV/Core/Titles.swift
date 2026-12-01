import Foundation

/// Titulos de un contenido en varios idiomas (para buscarlo en plugins de Kino que usan titulos en espanol).
struct TitleSet {
    var titles: [String] = []
    var original = ""
    var year = 0
    var tmdbId = 0
}

private struct LocalInfo {
    var name = ""
    var desc = ""
    var poster = ""
}

private actor TitleCache {
    static let shared = TitleCache()
    private var info: [String: LocalInfo] = [:]
    private var sets: [String: TitleSet] = [:]
    func info(_ k: String) -> LocalInfo? { info[k] }
    func set(_ k: String, _ v: LocalInfo) { info[k] = v }
    func titleSet(_ k: String) -> TitleSet? { sets[k] }
    func setTitleSet(_ k: String, _ v: TitleSet) { sets[k] = v }
}

/// Arregla el idioma de los titulos. Los plugins (sobre todo los brasilenos) devuelven el titulo en portugues y el
/// primero que respondia ganaba. Ahora la lista sale de una fuente de metadatos (TMDB en espanol, Cinemeta en ingles),
/// los resultados de los plugins se unen por su ID de IMDb y su titulo se sustituye por el del idioma elegido.
enum Titles {
    static let cinemeta = "https://v3-cinemeta.strem.io"
    static let imageBase = "https://image.tmdb.org/t/p/w342"

    static var lang: String { Prefs.titleLang }
    static var wantsSpanish: Bool { lang.hasPrefix("es") }
    static var tmdbReady: Bool { wantsSpanish && !Prefs.tmdbKey.isEmpty }

    // MARK: TMDB

    private static func tmdbURL(_ path: String, _ params: [String: String], language: String?) -> URLRequest? {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)
        var items: [URLQueryItem] = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        let key = Prefs.tmdbKey
        let bearer = key.hasPrefix("eyJ")      // token de lectura v4
        if !bearer { items.append(URLQueryItem(name: "api_key", value: key)) }
        if let l = language { items.append(URLQueryItem(name: "language", value: l)) }
        comps?.queryItems = items
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if bearer { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return req
    }

    static func tmdb(_ path: String, _ params: [String: String] = [:], language: String? = nil) async -> [String: Any]? {
        guard let req = tmdbURL(path, params, language: language ?? lang),
              let (d, r) = try? await URLSession.shared.data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// Para el boton "Probar clave" de Ajustes.
    static func testTMDBKey(_ key: String) async -> Bool {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/configuration")
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.hasPrefix("eyJ") { comps?.queryItems = [URLQueryItem(name: "api_key", value: k)] }
        guard let url = comps?.url else { return false }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if k.hasPrefix("eyJ") { req.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
        guard let (_, r) = try? await URLSession.shared.data(for: req) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }

    private static func year(_ s: String) -> String { String(s.prefix(4)) }

    private static func image(_ path: Any?) -> String {
        let p = jStr(path)
        return p.isEmpty ? "" : imageBase + p
    }

    // MARK: Busqueda

    /// Lista canonica + resultados de los plugins con el titulo en el idioma elegido.
    static func search(_ q: String, addons: [Addon]) async -> [MetaItem] {
        async let canon = canonical(q)
        async let others = Stremio.search(q, addons: addons)
        async let kino = kinoSearch(q)
        let c = await canon
        let o = await others
        let k = await kino

        var out: [MetaItem] = []
        var seen = Set<String>()
        func add(_ i: MetaItem) {
            let key = i.id.hasPrefix("tt") ? i.id : i.type + "|" + i.id
            if seen.insert(key).inserted { out.append(i) }
        }
        for i in c { add(i) }
        // Los que ya salieron de la fuente canonica no se vuelven a pedir.
        let rest = o.filter { !($0.id.hasPrefix("tt") && seen.contains($0.id)) }
        for i in await localize(Array(rest.prefix(40))) { add(i) }
        for i in rest.dropFirst(40) { add(i) }
        // Titulos propios de plugins de Kino: solo los que no estan ya representados.
        let have = Set(out.map { KinoStore.norm($0.name) })
        for i in k where !have.contains(KinoStore.norm(i.name)) { add(i) }
        return Array(out.prefix(80))
    }

    private static func kinoSearch(_ q: String) async -> [MetaItem] {
        await KinoStore.shared.search(q)
    }

    private static func canonical(_ q: String) async -> [MetaItem] {
        if tmdbReady {
            let r = await tmdbSearch(q)
            if !r.isEmpty { return r }
        }
        return await cinemetaSearch(q)
    }

    private static func tmdbSearch(_ q: String) async -> [MetaItem] {
        guard let d = await tmdb("search/multi", ["query": q, "include_adult": "false"]),
              let results = d["results"] as? [[String: Any]] else { return [] }
        let top = results.filter { ["movie", "tv"].contains(jStr($0["media_type"])) }.prefix(12)
        let parts: [(Int, MetaItem?)] = await withTaskGroup(of: (Int, MetaItem?).self) { g in
            for (i, r) in top.enumerated() { g.addTask { (i, await tmdbItem(r)) } }
            var out: [(Int, MetaItem?)] = []
            for await x in g { out.append(x) }
            return out
        }
        return parts.sorted { $0.0 < $1.0 }.compactMap { $0.1 }
    }

    private static func tmdbItem(_ r: [String: Any]) async -> MetaItem? {
        let mt = jStr(r["media_type"])
        let id = jInt(r["id"])
        guard id > 0, let ext = await tmdb("\(mt)/\(id)/external_ids"), !jStr(ext["imdb_id"]).isEmpty else { return nil }
        let isTV = mt == "tv"
        let name = jStr(isTV ? r["name"] : r["title"])
        guard !name.isEmpty else { return nil }
        return MetaItem(id: jStr(ext["imdb_id"]), type: isTV ? "series" : "movie", name: name,
                        poster: image(r["poster_path"]), desc: jStr(r["overview"]),
                        year: year(jStr(isTV ? r["first_air_date"] : r["release_date"])), abase: "")
    }

    private static func cinemetaSearch(_ q: String) async -> [MetaItem] {
        async let movies = cinemetaCatalog("movie", q)
        async let series = cinemetaCatalog("series", q)
        let m = await movies
        let s = await series
        var out: [MetaItem] = []
        var i = 0
        while i < max(m.count, s.count) {          // intercala peliculas y series
            if i < m.count { out.append(m[i]) }
            if i < s.count { out.append(s[i]) }
            i += 1
        }
        return out
    }

    private static func cinemetaCatalog(_ type: String, _ q: String) async -> [MetaItem] {
        let url = "\(cinemeta)/catalog/\(type)/top/search=\(Http.enc(q)).json"
        guard let d = await Http.data(url, timeout: 9) else { return [] }
        return Stremio.parseMetas(d, type: type, base: cinemeta)
    }

    // MARK: Sustituir titulos de otros plugins

    /// Cambia el titulo (y rellena sinopsis/poster que falten) de los items con ID de IMDb por el del idioma elegido.
    static func localize(_ items: [MetaItem]) async -> [MetaItem] {
        let targets = items.enumerated().filter { $0.element.id.hasPrefix("tt") }
        if targets.isEmpty { return items }
        let infos: [(Int, LocalInfo?)] = await withTaskGroup(of: (Int, LocalInfo?).self) { g in
            for (i, it) in targets { g.addTask { (i, await localInfo(imdb: it.id, type: it.type)) } }
            var out: [(Int, LocalInfo?)] = []
            for await x in g { out.append(x) }
            return out
        }
        var result = items
        for (i, info) in infos {
            guard let info = info else { continue }
            if !info.name.isEmpty { result[i].name = info.name }
            if result[i].desc.isEmpty { result[i].desc = info.desc }
            if result[i].poster.isEmpty { result[i].poster = info.poster }
        }
        return result
    }

    private static func localInfo(imdb: String, type: String) async -> LocalInfo? {
        let cacheKey = "\(lang)|\(tmdbReady)|\(imdb)"
        if let c = await TitleCache.shared.info(cacheKey) { return c.name.isEmpty ? nil : c }
        var info = LocalInfo()
        if tmdbReady {
            info = await tmdbInfo(imdb: imdb) ?? LocalInfo()
        }
        if info.name.isEmpty, let m = await cinemetaMeta(imdb: imdb, type: type) {
            info = LocalInfo(name: jStr(m["name"]), desc: jStr(m["description"]), poster: jStr(m["poster"]))
        }
        await TitleCache.shared.set(cacheKey, info)
        return info.name.isEmpty ? nil : info
    }

    private static func tmdbInfo(imdb: String) async -> LocalInfo? {
        guard let d = await tmdb("find/\(imdb)", ["external_source": "imdb_id"]) else { return nil }
        let r = ((d["movie_results"] as? [[String: Any]])?.first) ?? ((d["tv_results"] as? [[String: Any]])?.first)
        guard let r = r else { return nil }
        let name = jStr(r["title"]).isEmpty ? jStr(r["name"]) : jStr(r["title"])
        return name.isEmpty ? nil : LocalInfo(name: name, desc: jStr(r["overview"]), poster: image(r["poster_path"]))
    }

    private static func cinemetaMeta(imdb: String, type: String) async -> [String: Any]? {
        let t = type == "movie" ? "movie" : "series"
        guard let o = await Http.object("\(cinemeta)/meta/\(t)/\(imdb).json", timeout: 8) else { return nil }
        return o["meta"] as? [String: Any]
    }

    // MARK: Detalle

    /// Meta del titulo para la pantalla de detalle. Para IDs de IMDb usa Cinemeta (episodios, ingles) y, si hay clave de
    /// TMDB, sustituye titulo, sinopsis y poster por los del idioma elegido. nil = que use el camino de siempre.
    static func detail(for item: MetaItem) async -> MetaDetail? {
        guard item.id.hasPrefix("tt"), let m = await cinemetaMeta(imdb: item.id, type: item.type) else { return nil }
        var d = Stremio.parseMeta(m)
        if tmdbReady, let info = await localInfo(imdb: item.id, type: item.type) {
            if !info.name.isEmpty { d.name = info.name }
            if !info.desc.isEmpty { d.desc = info.desc }
            if !info.poster.isEmpty { d.poster = info.poster }
        }
        return d
    }

    // MARK: Titulos alternativos (para buscar en plugins de Kino)

    static func titleSet(for item: MetaItem) async -> TitleSet {
        let key = "\(tmdbReady)|\(item.id)"
        if let c = await TitleCache.shared.titleSet(key) { return c }
        var ts = TitleSet()
        var list: [String] = []
        let isMovie = item.type == "movie"

        if item.id.hasPrefix("tt"), tmdbReady,
           let f = await tmdb("find/\(item.id)", ["external_source": "imdb_id"]),
           let r = ((f["movie_results"] as? [[String: Any]])?.first) ?? ((f["tv_results"] as? [[String: Any]])?.first) {
            let tid = jInt(r["id"])
            let kind = (f["movie_results"] as? [Any])?.isEmpty == false ? "movie" : "tv"
            ts.tmdbId = tid
            async let es = tmdb("\(kind)/\(tid)", [:], language: lang)
            async let en = tmdb("\(kind)/\(tid)", [:], language: "en-US")
            let esd = await es
            let end = await en
            for d in [esd, end] {
                guard let d = d else { continue }
                list.append(jStr(d["title"]).isEmpty ? jStr(d["name"]) : jStr(d["title"]))
                if ts.original.isEmpty { ts.original = jStr(d["original_title"]).isEmpty ? jStr(d["original_name"]) : jStr(d["original_title"]) }
                if ts.year == 0 { ts.year = jInt(year(jStr(d["release_date"]).isEmpty ? jStr(d["first_air_date"]) : jStr(d["release_date"]))) }
            }
        } else if item.id.hasPrefix("tt"), let m = await cinemetaMeta(imdb: item.id, type: item.type) {
            list.append(jStr(m["name"]))
            ts.year = jInt(year(jStr(m["releaseInfo"]).isEmpty ? jStr(m["year"]) : jStr(m["releaseInfo"])))
            ts.original = jStr(m["name"])
        }
        list.append(item.name)
        if ts.year == 0 { ts.year = jInt(year(item.year)) }
        _ = isMovie
        var seen = Set<String>()
        ts.titles = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert(KinoStore.norm($0)).inserted }
        await TitleCache.shared.setTitleSet(key, ts)
        return ts
    }
}
