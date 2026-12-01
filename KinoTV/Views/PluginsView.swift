import SwiftUI
import UIKit

extension Addon {
    var capabilities: [String] {
        var c: [String] = []
        if !stream.isEmpty { c.append("Fuentes") }
        if !catalogs.isEmpty { c.append("Catálogos") }
        if !meta.isEmpty { c.append("Info") }
        if !subtitles.isEmpty { c.append("Subtítulos") }
        return c
    }
    var host: String { URL(string: base)?.host ?? base }
}

// MARK: - Lista de plugins

struct PluginsView: View {
    @EnvironmentObject var store: PluginStore
    @ObservedObject private var kino = KinoStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showAdd = false
    @State private var prefill = ""
    @State private var info: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { prefill = ""; showAdd = true } label: {
                        Label("Agregar plugin", systemImage: "plus.circle.fill")
                    }
                } footer: {
                    Text("Pega un plugin de Kino (usuario/repositorio de GitHub, por ejemplo JuanDEVYT/GnulaHD_plugin) o la dirección del manifest de un addon de Stremio (https://…/manifest.json o stremio://…). Los torrents puros no se pueden reproducir en iOS.")
                }

                Section("Plugins de Kino") {
                    if kino.plugins.isEmpty {
                        Text("Aún no instalaste ninguno.").foregroundStyle(.secondary)
                    }
                    ForEach(kino.plugins) { p in KinoPluginRow(plugin: p) }
                        .onDelete { offsets in
                            let ids = offsets.map { kino.plugins[$0].id }
                            for id in ids { kino.remove(id) }
                        }
                    if !kino.plugins.isEmpty {
                        Button {
                            Task {
                                checking = true
                                var msgs: [String] = []
                                for p in kino.plugins { msgs.append(await kino.checkUpdate(p.id)) }
                                checking = false
                                info = msgs.joined(separator: "\n")
                            }
                        } label: {
                            HStack {
                                Label("Buscar actualizaciones", systemImage: "arrow.down.circle")
                                if checking { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(checking)
                    }
                }

                Section("Mis addons de Stremio") {
                    if store.userPlugins.isEmpty {
                        Text("Aún no agregaste ninguno.").foregroundStyle(.secondary)
                    }
                    ForEach(store.userPlugins) { p in
                        UserPluginRow(plugin: p)
                    }
                    .onDelete { offsets in store.removeUserPlugins(at: offsets) }
                }

                Section("Incluidos") {
                    ForEach(store.builtin) { a in
                        BuiltinPluginRow(addon: a)
                    }
                }

                Section {
                    Button {
                        Task { await store.refreshPlugins() }
                    } label: {
                        HStack {
                            Label("Actualizar mis addons de Stremio", systemImage: "arrow.clockwise")
                            if store.refreshing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(store.refreshing || store.userPlugins.isEmpty)
                }
            }
            .navigationTitle("Plugins")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .sheet(isPresented: $showAdd) {
                AddPluginView(initial: prefill).environmentObject(store)
            }
            .alert("Plugins de Kino", isPresented: Binding(get: { info != nil }, set: { if !$0 { info = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(info ?? "")
            }
            .onAppear { takeIncoming() }
            .onChange(of: store.incoming) { _ in takeIncoming() }
        }
    }

    /// Si llego un enlace stremio:// / kinotv://, abre "Agregar" con la direccion ya escrita.
    private func takeIncoming() {
        if let u = store.incoming {
            prefill = u
            store.incoming = nil
            showAdd = true
        }
    }
}

struct UserPluginRow: View {
    @EnvironmentObject var store: PluginStore
    let plugin: UserPlugin

    var body: some View {
        Toggle(isOn: Binding(get: { plugin.enabled }, set: { store.setEnabled(plugin.id, $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(plugin.name)
                if let a = plugin.addon {
                    Text(a.host + " · " + a.capabilities.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if plugin.addon == nil && plugin.error == nil {
                    Text("Cargando…").font(.caption).foregroundStyle(.secondary)
                }
                if let e = plugin.error {
                    Text("Sin respuesta: " + e).font(.caption).foregroundStyle(.orange)
                } else if let n = plugin.note {
                    Text(n).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}

struct BuiltinPluginRow: View {
    @EnvironmentObject var store: PluginStore
    let addon: Addon

    var body: some View {
        Toggle(isOn: Binding(get: { !store.disabledBuiltin.contains(addon.base) },
                             set: { store.setBuiltinEnabled(addon.base, $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(addon.name)
                Text(addon.host + " · " + addon.capabilities.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct KinoPluginRow: View {
    @ObservedObject private var kino = KinoStore.shared
    let plugin: InstalledKino

    private var manifest: KinoManifest? { kino.manifest(plugin.id) }

    private var tags: [String] {
        guard let m = manifest else { return [] }
        var t: [String] = []
        if m.canHome { t.append("Inicio") }
        if m.canSearch { t.append("Búsqueda") }
        if m.canResolve { t.append("Fuentes") }
        if !m.provides.isEmpty { t.append("Utilidad") }
        if m.hasBrowser { t.append("Navegador") }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { plugin.enabled }, set: { kino.setEnabled(plugin.id, $0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(plugin.name)
                    Text("v\(plugin.version) · \(plugin.repo)")
                        .font(.caption).foregroundStyle(.secondary)
                    if !tags.isEmpty {
                        Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let m = manifest, !m.settings.isEmpty {
                NavigationLink {
                    KinoSettingsView(pluginId: plugin.id)
                } label: {
                    Label("Ajustes del plugin", systemImage: "slider.horizontal.3").font(.subheadline)
                }
            }
        }
    }
}

// MARK: - Agregar

struct AddResultRow: Identifiable {
    let id = UUID()
    let ok: Bool
    let text: String
}

struct AddPluginView: View {
    @EnvironmentObject var store: PluginStore
    @ObservedObject private var kino = KinoStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var busy = false
    @State private var results: [AddResultRow] = []
    @State private var previews: [KinoPreview] = []
    @State private var installing: UUID?

    init(initial: String) {
        _input = State(initialValue: initial)
    }

    private var canAdd: Bool {
        !busy && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("usuario/repositorio o https://…/manifest.json", text: $input, axis: .vertical)
                        .lineLimit(1...6)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        if let s = UIPasteboard.general.string { input = s }
                    } label: {
                        Label("Pegar del portapapeles", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("Plugin")
                } footer: {
                    Text("Kino: JuanDEVYT/GnulaHD_plugin, el enlace de GitHub o usuario/repo@rama. Stremio: https://, stremio:// o la dirección sin esquema. Puedes pegar varios, uno por línea.")
                }

                if busy {
                    Section { HStack { ProgressView(); Text("Verificando…").foregroundStyle(.secondary) } }
                }

                ForEach(previews) { pv in
                    Section("Confirmar instalación") {
                        KinoPreviewCard(
                            pv: pv,
                            installing: installing == pv.id,
                            onInstall: { Task { await install(pv) } },
                            onSkip: { previews.removeAll { $0.id == pv.id } }
                        )
                    }
                }

                if !results.isEmpty {
                    Section("Resultado") {
                        ForEach(results) { r in
                            Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(r.ok ? Color.green : Color.red)
                        }
                    }
                }
            }
            .navigationTitle("Agregar plugin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Agregar") { Task { await add() } }.disabled(!canAdd)
                }
            }
        }
    }

    @MainActor
    private func add() async {
        busy = true
        results = []
        previews = []
        let lines = input
            .split(whereSeparator: { $0.isNewline || $0 == " " || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }

        var out: [AddResultRow] = []
        for l in lines {
            var spec = KinoRepoSpec.parse(l)
            if spec == nil { spec = await KinoStore.resolveShortLink(l) }

            if let spec = spec {
                do {
                    previews.append(try await kino.preview(spec))
                } catch {
                    out.append(AddResultRow(ok: false, text: "\(spec.slug): \(error.localizedDescription)"))
                }
                continue
            }
            switch await store.addPlugin(l) {
            case .added(let name, let warning):
                var t = "Agregado: \(name)."
                if let w = warning { t += " " + w }
                out.append(AddResultRow(ok: true, text: t))
            case .exists(let name):
                out.append(AddResultRow(ok: true, text: "\(name) ya estaba agregado."))
            case .failed(let msg):
                out.append(AddResultRow(ok: false, text: "\(String(l.prefix(40))): \(msg)"))
            }
        }
        results = out
        busy = false
        if previews.isEmpty && !out.isEmpty && out.allSatisfy({ $0.ok }) {
            input = ""
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            dismiss()
        }
    }

    @MainActor
    private func install(_ pv: KinoPreview) async {
        installing = pv.id
        defer { installing = nil }
        do {
            try await kino.install(pv)
            previews.removeAll { $0.id == pv.id }
            let verb = pv.installedVersion == nil ? "Instalado" : "Actualizado"
            results.append(AddResultRow(ok: true, text: "\(verb): \(pv.manifest.name) v\(pv.manifest.version)."))
            // Plugins que este recomienda (por ejemplo, el resolutor de enlaces de GnulaHD).
            for rec in pv.manifest.recommends where !kino.isInstalled(repo: rec) {
                guard let spec = KinoRepoSpec.parse(rec), !previews.contains(where: { $0.spec.slug.lowercased() == spec.slug.lowercased() }) else { continue }
                if let rp = try? await kino.preview(spec) { previews.append(rp) }
            }
        } catch {
            results.append(AddResultRow(ok: false, text: "\(pv.manifest.name): \(error.localizedDescription)"))
        }
    }
}

/// Resumen de lo que va a poder hacer el plugin, antes de instalarlo.
struct KinoPreviewCard: View {
    let pv: KinoPreview
    let installing: Bool
    let onInstall: () -> Void
    let onSkip: () -> Void

    private var m: KinoManifest { pv.manifest }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(m.name).font(.headline)
                Text("v" + m.version).font(.subheadline).foregroundStyle(.secondary)
            }
            if !m.author.isEmpty {
                Text("por \(m.author) · \(pv.spec.slug)").font(.caption).foregroundStyle(.secondary)
            }
            if !m.description.isEmpty {
                Text(m.description).font(.footnote).foregroundStyle(.secondary)
            }
            Group {
                Label(m.capabilities.joined(separator: ", "), systemImage: "checklist")
                if m.fetchAny {
                    Label("Puede conectarse a cualquier sitio web", systemImage: "network").foregroundColor(.orange)
                } else if !m.hosts.isEmpty {
                    Label("Sitios: " + m.hosts.prefix(4).joined(separator: ", ") + (m.hosts.count > 4 ? " y \(m.hosts.count - 4) más" : ""),
                          systemImage: "network")
                }
                if m.hasBrowser {
                    Label("Abre páginas web ocultas para encontrar el video", systemImage: "safari").foregroundColor(.orange)
                }
                if !m.recommends.isEmpty {
                    Label("Recomienda: " + m.recommends.joined(separator: ", "), systemImage: "puzzlepiece.extension")
                }
            }
            .font(.caption)

            if let v = pv.installedVersion {
                Text("Ya está instalado (v\(v)); se actualizará.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(pv.blockers, id: \.self) { b in
                Text(b).font(.caption).foregroundColor(.red)
            }
            Text("Un plugin es código que se ejecuta en tu app: instala solo los que vengan de autores en los que confíes.")
                .font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button(action: onInstall) {
                    HStack { if installing { ProgressView() }; Text(pv.installedVersion == nil ? "Instalar" : "Actualizar") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(installing || !pv.blockers.isEmpty)
                Button("Omitir", action: onSkip).buttonStyle(.bordered).disabled(installing)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Ajustes de un plugin de Kino (se generan desde el manifest)

struct KinoSettingsView: View {
    let pluginId: String
    @ObservedObject private var kino = KinoStore.shared

    var body: some View {
        let manifest = kino.manifest(pluginId)
        let values = kino.configValues(pluginId)
        Form {
            if let m = manifest {
                ForEach(m.settings) { s in
                    Section {
                        field(s, values)
                    } footer: {
                        if !s.hint.isEmpty { Text(s.hint) }
                    }
                }
            }
        }
        .navigationTitle(manifest?.name ?? "Plugin")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func field(_ s: KinoSetting, _ values: [String: Any]) -> some View {
        switch s.type {
        case "select":
            Picker(s.label, selection: Binding(
                get: { (values[s.key] as? String) ?? s.defaultValue },
                set: { kino.setConfig(pluginId, key: s.key, value: $0) }
            )) {
                ForEach(s.options, id: \.value) { o in Text(o.label).tag(o.value) }
            }
        case "toggle":
            Toggle(s.label, isOn: Binding(
                get: { (values[s.key] as? Bool) ?? (s.defaultValue == "true") },
                set: { kino.setConfig(pluginId, key: s.key, value: $0) }
            ))
        case "password":
            SecureField(s.label, text: Binding(
                get: { (values[s.key] as? String) ?? s.defaultValue },
                set: { kino.setConfig(pluginId, key: s.key, value: $0) }
            ))
        default:
            TextField(s.label, text: Binding(
                get: { (values[s.key] as? String) ?? s.defaultValue },
                set: { kino.setConfig(pluginId, key: s.key, value: $0) }
            ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
    }
}
