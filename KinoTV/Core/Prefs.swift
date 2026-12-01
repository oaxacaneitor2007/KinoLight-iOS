import Foundation

/// Preferencias del usuario (UserDefaults). Las vistas usan @AppStorage con estas mismas llaves.
enum Prefs {
    static let engineKey = "pref.engine"      // auto | native | vlc
    static let audioKey = "pref.audio"        // es | orig
    static let subsKey = "pref.subs"          // auto | always | off
    static let subSizeKey = "pref.subsize"    // s | m | l
    static let titleLangKey = "pref.titlelang" // es-MX | es-ES | en
    static let tmdbKeyKey = "pref.tmdbkey"

    private static func str(_ k: String, _ d: String) -> String {
        UserDefaults.standard.string(forKey: k) ?? d
    }

    static var engine: String { str(engineKey, "auto") }
    /// Por defecto: audio en español si la fuente lo trae.
    static var audio: String { str(audioKey, "es") }
    /// auto = subtitulos en español solo si el audio NO esta en español.
    static var subs: String { str(subsKey, "auto") }
    /// Idioma de titulos y sinopsis. Por defecto espanol latino.
    static var titleLang: String { str(titleLangKey, "es-MX") }
    /// Clave (API key v3 o token v4) de TMDB que pega el usuario. Se guarda solo en el dispositivo.
    static var tmdbKey: String { str(tmdbKeyKey, "").trimmingCharacters(in: .whitespacesAndNewlines) }
}
