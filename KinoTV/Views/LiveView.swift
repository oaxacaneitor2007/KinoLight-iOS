import SwiftUI

/// Un canal listo para mostrar: viene de un addon de Stremio o de una lista M3U.
struct LiveEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let logo: String
    let group: String
    let meta: MetaItem?
    let direct: M3UChannel?

    static func from(_ m: MetaItem) -> LiveEntry {
        LiveEntry(id: "m|\(m.abase)|\(m.type)|\(m.id)", name: m.name, logo: m.poster, group: "", meta: m, direct: nil)
    }

    static func from(_ c: M3UChannel) -> LiveEntry {
        LiveEntry(id: "u|" + c.url, name: c.name, logo: c.logo, group: c.group, meta: nil, direct: c)
    }

    static func from(_ f: FavChannel) -> LiveEntry {
        if f.url.isEmpty {
            let m = MetaItem(id: f.metaId, type: f.type, name: f.name, poster: f.logo, desc: "", year: "", abase: f.abase)
            return LiveEntry(id: f.id, name: f.name, logo: f.logo, group: "", meta: m, direct: nil)
        }
        let c = M3UChannel(id: f.url, name: f.name, logo: f.logo, group: "", url: f.url, ua: f.ua, ref: f.ref)
        return LiveEntry(id: f.id, name: f.name, logo: f.logo, group: "", meta: nil, direct: c)
    }

    var fav: FavChannel {
        if let m = meta {
            return FavChannel(id: id, name: name, logo: logo, type: m.type, metaId: m.id, abase: m.abase, url: "", ua: "", ref: "")
        }
        if let c = direct {
            return FavChannel(id: id, name: name, logo: logo, type: "tv", metaId: "", abase: "", url: c.url, ua: c.ua, ref: c.ref)
        }
        return FavChannel(id: id, name: name, logo: logo, type: "tv", metaId: "", abase: "", url: "", ua: "", ref: "")
    }
}

struct LiveTarget: Identifiable {
    let id = UUID()
    let item: MetaItem
    let request: SourcesRequest
}

struct LiveCat: Identifiable, Hashable {
    let addon: Addon
    let cat: CatalogDef
    var id: String { "\(addon.base)|\(cat.type)|\(cat.id)" }
}

struct LiveView: View {
    @EnvironmentObject var store: PluginStore
    @EnvironmentObject var m3u: M3UStore
    @EnvironmentObject var ui: UIState

    @State private var selection = "all"        // fav | all | m3u:<url> | cat:<id>
    @State private var entries: [LiveEntry] = []
    @State private var loading = false
    @State private var query = ""
    @State private var group = ""
    @State private var favs: [FavChannel] = FavStore.all()
    @State private var target: LiveTarget?
    @State private var directReq: PlayRequest?
    @State private var showAddM3U = false

    private let cols = [GridItem(.adaptive(minimum: 96), spacing: 12)]

    /// Catalogos de canales / radio de los plugins activos.
    private var cats: [LiveCat] {
        var out: [LiveCat] = []
        for a in store.addons {
            for c in a.catalogs where isLiveType(c.type) && c.browse {
                out.append(LiveCat(addon: a, cat: c))
            }
        }
        return out
    }

    private var chips: [(id: String, title: String)] {
        var c: [(id: String, title: String)] = [("fav", "★ Favoritos"), ("all", "Todos")]
        for l in m3u.lists { c.append(("m3u:" + l.id, l.name)) }
        for lc in cats { c.append(("cat:" + lc.id, "\(typeLabel(lc.cat.type)) · \(lc.cat.name)")) }
        return c
    }

    private var groups: [String] {
        Array(Set(entries.map { $0.group }.filter { !$0.isEmpty })).sorted()
    }

    private var shown: [LiveEntry] {
        var base = selection == "fav" ? favs.map { LiveEntry.from($0) } : entries
        if !group.isEmpty && selection != "fav" { base = base.filter { $0.group == group } }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? base : base.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                chipsBar
                content
            }
            .navigationTitle("En vivo")
            .searchable(text: $query, prompt: "Buscar canal")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { optionsMenu }
            }
            .task(id: "\(selection)#\(cats.count)#\(m3u.lists.count)") { await reload() }
            .onAppear { favs = FavStore.all() }
            .sheet(item: $target) { t in
                StreamsView(item: t.item, name: t.item.name, poster: t.item.poster, request: t.request) { _ in
                    target = nil
                }
                .environmentObject(store)
            }
            .fullScreenCover(item: $directReq) { p in
                PlayerScreen(request: p) { _ in directReq = nil }
            }
            .sheet(isPresented: $showAddM3U) {
                AddM3USheet().environmentObject(m3u)
            }
        }
    }

    // MARK: Partes

    private var chipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips, id: \.id) { chip in
                    Button { selection = chip.id } label: {
                        Text(chip.title)
                            .font(.subheadline)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(selection == chip.id ? Color.accentColor : Color.gray.opacity(0.22), in: Capsule())
                            .foregroundColor(selection == chip.id ? .white : .primary)
                    }
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
        }
    }

    private var optionsMenu: some View {
        Menu {
            Button { showAddM3U = true } label: { Label("Agregar lista M3U", systemImage: "plus") }
            Button { ui.showPlugins = true } label: { Label("Plugins", systemImage: "puzzlepiece.extension") }
            if !m3u.lists.isEmpty {
                Menu("Eliminar lista") {
                    ForEach(m3u.lists) { l in
                        Button(l.name, role: .destructive) {
                            if selection == "m3u:" + l.id { selection = "all" }
                            m3u.remove(l.id)
                        }
                    }
                }
            }
            if !groups.isEmpty {
                Picker("Grupo", selection: $group) {
                    Text("Todos los grupos").tag("")
                    ForEach(groups, id: \.self) { g in Text(g).tag(g) }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var content: some View {
        if cats.isEmpty && m3u.lists.isEmpty && selection != "fav" {
            VStack(spacing: 14) {
                Image(systemName: "antenna.radiowaves.left.and.right").font(.largeTitle).foregroundStyle(.secondary)
                Text("Ningún plugin activo ofrece canales en vivo.\nAgrega un plugin de TV o una lista M3U.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Agregar lista M3U") { showAddM3U = true }.buttonStyle(.borderedProminent)
                Button("Plugins") { ui.showPlugins = true }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if shown.isEmpty {
            Text(selection == "fav"
                 ? "Aún no tienes favoritos.\nMantén presionado un canal para agregarlo."
                 : "No hay canales para mostrar.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: cols, spacing: 14) {
                    ForEach(shown) { e in tile(e) }
                }
                .padding()
            }
        }
    }

    private func tile(_ e: LiveEntry) -> some View {
        Button { open(e) } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color.gray.opacity(0.18))
                    AsyncImage(url: URL(string: e.logo)) { image in
                        image.resizable().scaledToFit().padding(8)
                    } placeholder: {
                        Image(systemName: "tv").font(.title2).foregroundStyle(.secondary)
                    }
                    if isFav(e) {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "star.fill").font(.caption).foregroundColor(.yellow).padding(5)
                            }
                            Spacer()
                        }
                    }
                }
                .frame(height: 84)
                Text(e.name)
                    .font(.caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { toggleFav(e) } label: {
                Label(isFav(e) ? "Quitar de favoritos" : "Agregar a favoritos",
                      systemImage: isFav(e) ? "star.slash" : "star")
            }
        }
    }

    // MARK: Acciones

    private func isFav(_ e: LiveEntry) -> Bool { favs.contains { $0.id == e.id } }

    private func toggleFav(_ e: LiveEntry) {
        if isFav(e) { favs.removeAll { $0.id == e.id } } else { favs.append(e.fav) }
        FavStore.write(favs)
    }

    private func open(_ e: LiveEntry) {
        if let m = e.meta {
            target = LiveTarget(item: m, request: SourcesRequest(vid: m.id, title: m.name, resume: 0, season: 0, episode: 0))
        } else if let c = e.direct {
            var h: [String: String] = [:]
            if !c.ua.isEmpty { h["User-Agent"] = c.ua }
            if !c.ref.isEmpty { h["Referer"] = c.ref }
            let s = StreamOption(url: c.url, label: c.name, score: 100, headers: h, subs: [])
            directReq = PlayRequest(key: "tv|" + c.url, type: "tv", metaId: c.url, abase: "", name: c.name,
                                    poster: c.logo, vid: c.url, title: c.name, season: 0, episode: 0, resume: 0,
                                    streams: [s], startIndex: 0, subs: [])
        }
    }

    @MainActor
    private func reload() async {
        group = ""
        if selection == "fav" { entries = []; loading = false; return }
        loading = true

        var out: [LiveEntry] = []
        var seen = Set<String>()
        func add(_ e: LiveEntry) { if seen.insert(e.id).inserted { out.append(e) } }

        if selection.hasPrefix("m3u:"), let l = m3u.lists.first(where: { "m3u:" + $0.id == selection }) {
            for c in await m3u.channels(l) { add(LiveEntry.from(c)) }
        } else if selection.hasPrefix("cat:"), let lc = cats.first(where: { "cat:" + $0.id == selection }) {
            for it in await Stremio.catalog(lc.addon, lc.cat, limit: 400) { add(LiveEntry.from(it)) }
        } else {
            // Todos: catalogos de los plugins (en paralelo) + todas las listas M3U.
            let list = cats
            let results: [Int: [MetaItem]] = await withTaskGroup(of: (Int, [MetaItem]).self) { g in
                for (i, lc) in list.enumerated() {
                    g.addTask { (i, await Stremio.catalog(lc.addon, lc.cat, limit: 400)) }
                }
                var r: [Int: [MetaItem]] = [:]
                for await (i, items) in g { r[i] = items }
                return r
            }
            for i in results.keys.sorted() {
                for it in results[i] ?? [] { add(LiveEntry.from(it)) }
            }
            for l in m3u.lists {
                for c in await m3u.channels(l) { add(LiveEntry.from(c)) }
            }
            if out.count > 3000 { out = Array(out.prefix(3000)) }
        }

        if Task.isCancelled { return }
        entries = out
        loading = false
    }
}

// MARK: - Agregar lista M3U

struct AddM3USheet: View {
    @EnvironmentObject var m3u: M3UStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nombre (opcional)", text: $name)
                    TextField("https://…/lista.m3u", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        if let s = UIPasteboard.general.string { url = s }
                    } label: {
                        Label("Pegar del portapapeles", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("Lista de canales")
                } footer: {
                    Text("Acepta listas M3U / M3U8 de canales (IPTV). Los canales se reproducen con VLC cuando el formato lo necesita.")
                }
                if busy {
                    Section { HStack { ProgressView(); Text("Descargando lista…").foregroundStyle(.secondary) } }
                }
                if let e = error {
                    Section { Label(e, systemImage: "xmark.octagon.fill").foregroundColor(.red) }
                }
            }
            .navigationTitle("Agregar lista M3U")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Agregar") { Task { await add() } }
                        .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    @MainActor
    private func add() async {
        busy = true
        error = nil
        let e = await m3u.add(url, name: name)
        busy = false
        if let e = e { error = e } else { dismiss() }
    }
}
