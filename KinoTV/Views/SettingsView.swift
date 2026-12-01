import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: PluginStore
    @EnvironmentObject var ui: UIState

    @AppStorage(Prefs.engineKey) private var engine = "auto"
    @AppStorage(Prefs.audioKey) private var audio = "es"
    @AppStorage(Prefs.subsKey) private var subs = "auto"
    @AppStorage(Prefs.subSizeKey) private var subSize = "m"
    @AppStorage(Prefs.titleLangKey) private var titleLang = "es-MX"
    @AppStorage(Prefs.tmdbKeyKey) private var tmdbKey = ""
    @State private var testingKey = false
    @State private var info: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Reproductor", selection: $engine) {
                        Text("Automático").tag("auto")
                        Text("Solo nativo iOS").tag("native")
                        if Engines.vlcAvailable { Text("Preferir VLC").tag("vlc") }
                    }
                    Picker("Audio preferido", selection: $audio) {
                        Text("Español").tag("es")
                        Text("Original").tag("orig")
                    }
                    Picker("Subtítulos", selection: $subs) {
                        Text("Español si el audio no lo es").tag("auto")
                        Text("Siempre en español").tag("always")
                        Text("Apagados").tag("off")
                    }
                    Picker("Tamaño de subtítulos", selection: $subSize) {
                        Text("Pequeño").tag("s")
                        Text("Mediano").tag("m")
                        Text("Grande").tag("l")
                    }
                } header: {
                    Text("Reproducción")
                } footer: {
                    Text(Engines.vlcAvailable
                         ? "Automático usa el reproductor nativo y cambia a VLC solo si el formato (MKV, AVI, WebM, TS…) o un error lo requiere."
                         : "Esta versión se compiló sin VLC: solo se usa el reproductor nativo de iOS.")
                }

                Section {
                    Picker("Idioma de títulos", selection: $titleLang) {
                        Text("Español (Latinoamérica)").tag("es-MX")
                        Text("Español (España)").tag("es-ES")
                        Text("Inglés").tag("en")
                    }
                    if titleLang.hasPrefix("es") {
                        SecureField("Clave de TMDB", text: $tmdbKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            Task {
                                testingKey = true
                                let ok = await Titles.testTMDBKey(tmdbKey)
                                testingKey = false
                                info = ok ? "La clave de TMDB funciona." : "TMDB rechazó la clave. Revisa que la copiaste completa."
                            }
                        } label: {
                            HStack {
                                Label("Probar clave", systemImage: "checkmark.shield")
                                if testingKey { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(tmdbKey.trimmingCharacters(in: .whitespaces).isEmpty || testingKey)
                    }
                } header: {
                    Text("Títulos")
                } footer: {
                    Text(titleLang == "en"
                         ? "Los títulos y sinopsis salen en inglés (Cinemeta). No necesitas ninguna clave."
                         : "Para títulos y sinopsis en español necesitas una clave gratuita de TMDB (themoviedb.org → Ajustes → API). Se guarda solo en este dispositivo. Sin clave, los títulos salen en inglés en vez de en portugués.")
                }

                Section("Plugins") {
                    Button { ui.showPlugins = true } label: {
                        HStack {
                            Label("Administrar plugins", systemImage: "puzzlepiece.extension")
                            Spacer()
                            Text("\(store.userPlugins.count)").foregroundStyle(.secondary)
                        }
                        .foregroundColor(.primary)
                    }
                    Button {
                        let n = store.restorePreloaded()
                        Task { await store.refreshPlugins() }
                        info = n > 0 ? "Se restauraron \(n) plugins precargados." : "Todos los plugins precargados ya están en tu lista."
                    } label: {
                        Label("Restaurar plugins precargados", systemImage: "arrow.uturn.backward")
                    }
                }

                Section("Datos") {
                    Button {
                        ContinueStore.clear()
                        info = "Se borró «Continuar viendo»."
                    } label: { Label("Borrar «Continuar viendo»", systemImage: "clock.arrow.circlepath") }
                    Button {
                        FavStore.clear()
                        info = "Se borraron los canales favoritos."
                    } label: { Label("Borrar canales favoritos", systemImage: "star.slash") }
                    Button {
                        Task {
                            await CatalogCache.shared.clear()
                            URLCache.shared.removeAllCachedResponses()
                            info = "Caché limpiada."
                        }
                    } label: { Label("Limpiar caché", systemImage: "trash") }
                }

                Section("Acerca de") {
                    HStack { Text("Versión"); Spacer(); Text("1.2").foregroundStyle(.secondary) }
                    HStack {
                        Text("VLC")
                        Spacer()
                        Text(Engines.vlcAvailable ? "Incluido" : "No incluido").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Ajustes")
            .alert("Listo", isPresented: Binding(get: { info != nil }, set: { if !$0 { info = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(info ?? "")
            }
        }
    }
}
