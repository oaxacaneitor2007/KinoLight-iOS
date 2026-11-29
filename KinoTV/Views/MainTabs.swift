import SwiftUI

/// Estado de interfaz compartido: pestana activa y hoja de plugins.
@MainActor
final class UIState: ObservableObject {
    @Published var tab = 0
    @Published var showPlugins = false
}

struct MainTabs: View {
    @EnvironmentObject var store: PluginStore
    @EnvironmentObject var ui: UIState

    var body: some View {
        TabView(selection: $ui.tab) {
            HomeView()
                .tabItem { Label("Inicio", systemImage: "house.fill") }
                .tag(0)
            LiveView()
                .tabItem { Label("En vivo", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(1)
            NavigationStack {
                SearchView()
                    .navigationDestination(for: MetaItem.self) { item in DetailView(item: item) }
            }
            .tabItem { Label("Buscar", systemImage: "magnifyingglass") }
            .tag(2)
            SettingsView()
                .tabItem { Label("Ajustes", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .sheet(isPresented: $ui.showPlugins) {
            PluginsView().environmentObject(store)
        }
        // Enlaces stremio:// o kinotv:// recibidos: abre "Agregar plugin" con la direccion escrita.
        .onAppear { if store.incoming != nil { ui.showPlugins = true } }
        .onChange(of: store.incoming) { v in if v != nil { ui.showPlugins = true } }
    }
}
