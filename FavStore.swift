import Foundation

/// Canal favorito: puede venir de un addon de Stremio (metaId/abase) o de una lista M3U (url directa).
struct FavChannel: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var logo: String
    var type: String
    var metaId: String
    var abase: String
    var url: String
    var ua: String
    var ref: String
}

enum FavStore {
    private static let key = "kino.favs.v1"

    static func all() -> [FavChannel] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let l = try? JSONDecoder().decode([FavChannel].self, from: d) else { return [] }
        return l
    }

    static func write(_ l: [FavChannel]) {
        if let d = try? JSONEncoder().encode(l) { UserDefaults.standard.set(d, forKey: key) }
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
