import Foundation

struct M3UChannel: Identifiable, Hashable {
    let id: String      // la propia URL
    let name: String
    let logo: String
    let group: String
    let url: String
    let ua: String
    let ref: String
}

struct M3UList: Codable, Identifiable, Hashable {
    var id: String      // URL de la lista
    var name: String
    var url: String
}

/// Lector de listas M3U / M3U8 de canales (IPTV).
enum M3UParser {
    static func parse(_ raw: String) -> [M3UChannel] {
        var out: [M3UChannel] = []
        var seen = Set<String>()
        var name = "", logo = "", group = "", ua = "", ref = ""
        var pending = false

        for sub in raw.split(whereSeparator: { $0.isNewline }) {
            let line = sub.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF") {
                pending = true
                ua = ""
                ref = ""
                logo = attr("tvg-logo", line)
                group = attr("group-title", line)
                let from = line.lastIndex(of: "\"") ?? line.startIndex
                if let c = line[from...].firstIndex(of: ",") {
                    name = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    name = ""
                }
                if name.isEmpty { name = attr("tvg-name", line) }
            } else if line.hasPrefix("#EXTVLCOPT:") {
                let kv = String(line.dropFirst(11))
                if kv.hasPrefix("http-user-agent=") { ua = String(kv.dropFirst(16)) }
                else if kv.hasPrefix("http-referrer=") { ref = String(kv.dropFirst(14)) }
            } else if line.hasPrefix("#") {
                continue
            } else if pending {
                pending = false
                if line.lowercased().hasPrefix("http"), seen.insert(line).inserted {
                    out.append(M3UChannel(id: line, name: name.isEmpty ? line : name, logo: logo,
                                          group: group, url: line, ua: ua, ref: ref))
                }
            }
        }
        return out
    }

    private static func attr(_ key: String, _ line: String) -> String {
        guard let r = line.range(of: key + "=\"") else { return "" }
        let rest = line[r.upperBound...]
        guard let e = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<e])
    }
}

/// Listas M3U guardadas por el usuario. Los canales se descargan al abrir la lista y se guardan en memoria.
@MainActor
final class M3UStore: ObservableObject {
    @Published private(set) var lists: [M3UList] = []
    private var cache: [String: [M3UChannel]] = [:]
    private let key = "kino_m3u_lists_v1"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let l = try? JSONDecoder().decode([M3UList].self, from: d) {
            lists = l
        }
    }

    /// Devuelve nil si se agrego bien, o el mensaje de error.
    func add(_ raw: String, name: String) async -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "Escribe la dirección de la lista." }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard URL(string: s) != nil else { return "La dirección no es válida." }
        if lists.contains(where: { $0.url == s }) { return "Esa lista ya estaba agregada." }
        guard let ch = await fetch(s) else { return "No se pudo descargar la lista." }
        if ch.isEmpty { return "La lista no tiene canales reconocibles (debe ser un .m3u con canales)." }
        let n = name.trimmingCharacters(in: .whitespaces)
        lists.append(M3UList(id: s, name: n.isEmpty ? (URL(string: s)?.host ?? "Lista") : n, url: s))
        cache[s] = ch
        save()
        return nil
    }

    func remove(_ id: String) {
        lists.removeAll { $0.id == id }
        cache[id] = nil
        save()
    }

    func channels(_ list: M3UList) async -> [M3UChannel] {
        if let c = cache[list.id] { return c }
        let c = await fetch(list.url) ?? []
        if !c.isEmpty { cache[list.id] = c }
        return c
    }

    private func fetch(_ url: String) async -> [M3UChannel]? {
        guard let d = await Http.data(url, timeout: 30, json: false) else { return nil }
        let text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) ?? ""
        return await Task.detached(priority: .userInitiated) { M3UParser.parse(text) }.value
    }

    private func save() {
        if let d = try? JSONEncoder().encode(lists) { UserDefaults.standard.set(d, forKey: key) }
    }
}
