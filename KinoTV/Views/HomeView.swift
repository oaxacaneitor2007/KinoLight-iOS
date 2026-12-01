import SwiftUI

struct HomeRow: Identifiable {
    let id: String
    let title: String
    /// Fila de un addon de Stremio: addon + catalogo (se descarga al acercarse a la pantalla).
    var addon: Addon? = nil
    var cat: CatalogDef? = nil
    /// Fila de un plugin de Kino: ya trae sus items.
    var items: [MetaItem]? = nil
}

struct HomeView: View {
    @EnvironmentObject var store: PluginStore
    @EnvironmentObject var ui: UIState
    @State private var cw: [ContinueEntry] = []
    @State private var refreshToken = UUID()
    @State private var kinoRows: [HomeRow] = []
    @ObservedObject private var kino = KinoStore.shared

    /// Cambia al instalar, activar o actualizar un plugin de Kino: recarga sus filas.
    private var kinoKey: String {
        kino.plugins.map { "\($0.id)\($0.enabled)\($0.version)" }.joined(separator: ",")
    }

    /// Catalogos agrupados por tipo (peliculas, series, anime...), maximo 30 filas.
    /// Los canales en vivo y la radio tienen su propia pestana.
    private var rows: [HomeRow] {
        var buckets = [[HomeRow]](repeating: [], count: 10)
        for a in store.addons {
            for c in a.catalogs where c.browse && !isLiveType(c.type) {
                let r = HomeRow(id: "\(a.base)|\(c.type)|\(c.id)",
                                title: "\(typeLabel(c.type)) · \(c.name) — \(a.name)",
                                addon: a, cat: c)
                buckets[typePriority(c.type)].append(r)
            }
        }
        return Array(buckets.flatMap { $0 }.prefix(30))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                // LazyVStack: cada fila pide su catalogo solo cuando se acerca a la pantalla.
                LazyVStack(alignment: .leading, spacing: 24) {
                    if !store.hasStreamPlugin && !kino.hasActive && !store.syncingUser {
                        NoSourcesBanner { ui.showPlugins = true }
                    }
                    if !cw.isEmpty { ContinueRow(entries: cw) }
                    ForEach(kinoRows) { row in RowView(row: row) }
                    ForEach(rows) { row in RowView(row: row) }
                }
                .padding(.vertical)
                .id(refreshToken)
            }
            .task(id: "\(refreshToken)|\(kinoKey)") { kinoRows = await KinoStore.shared.homeRows() }
            .navigationTitle("Kino TV")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { ui.showPlugins = true } label: { Image(systemName: "puzzlepiece.extension") }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task {
                            await CatalogCache.shared.clear()
                            await store.load(force: true)
                            kinoRows = await KinoStore.shared.homeRows(force: true)
                            refreshToken = UUID()
                        }
                    } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .navigationDestination(for: MetaItem.self) { item in DetailView(item: item) }
            .onAppear { cw = ContinueStore.all() }
        }
    }
}

/// Aviso cuando no hay ningun plugin capaz de dar fuentes de reproduccion.
struct NoSourcesBanner: View {
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Sin plugins de fuentes", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text("Puedes explorar el catálogo, pero para reproducir necesitas agregar al menos un plugin que entregue enlaces directos.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button("Agregar plugin", action: action).buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }
}

struct ContinueRow: View {
    let entries: [ContinueEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Continuar viendo").font(.headline).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(entries) { e in
                        NavigationLink(value: e.asItem) { PosterCard(item: e.asItem) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

struct RowView: View {
    let row: HomeRow
    @State private var items: [MetaItem]?

    var body: some View {
        Group {
            if let items = items, items.isEmpty {
                EmptyView() // fila sin contenido: se oculta
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(row.title).font(.headline).padding(.horizontal)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            if let items = items {
                                ForEach(items) { item in
                                    NavigationLink(value: item) { PosterCard(item: item) }.buttonStyle(.plain)
                                }
                            } else {
                                ForEach(0..<6, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.15)).frame(width: 120, height: 180)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
        }
        .task {
            if items != nil { return }
            if let preset = row.items {
                items = preset
            } else if let a = row.addon, let c = row.cat {
                items = await Stremio.catalog(a, c)
            }
        }
    }
}
