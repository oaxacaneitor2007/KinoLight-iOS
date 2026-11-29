import SwiftUI

struct RootView: View {
    @EnvironmentObject var store: PluginStore
    @EnvironmentObject var ui: UIState

    var body: some View {
        // Tras la primera carga correcta, "actualizar" no tumba la interfaz (el sheet de plugins sigue abierto).
        if store.state == .loading && !store.hasLoaded {
            VStack(spacing: 16) {
                ProgressView()
                Text("Conectando con las fuentes…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.state == .failed {
            VStack(spacing: 16) {
                Text("No hay plugins disponibles.")
                Text("Revisa tu conexión o agrega un plugin.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reintentar") { Task { await store.load(force: true) } }
                    .buttonStyle(.borderedProminent)
                Button("Plugins") { ui.showPlugins = true }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(isPresented: $ui.showPlugins, onDismiss: { Task { await store.load() } }) {
                PluginsView().environmentObject(store)
            }
        } else {
            MainTabs()
        }
    }
}
