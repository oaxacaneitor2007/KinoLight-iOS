import SwiftUI
import AVKit

/// Contenedor que muestra la superficie de video del motor activo (AVPlayerLayer o vista de VLC).
struct EngineSurface: UIViewRepresentable {
    let surface: UIView

    func makeUIView(context: Context) -> UIView {
        let c = UIView()
        c.backgroundColor = .black
        attach(surface, to: c)
        return c
    }

    func updateUIView(_ c: UIView, context: Context) {
        if surface.superview !== c {
            c.subviews.forEach { $0.removeFromSuperview() }
            attach(surface, to: c)
        }
    }

    private func attach(_ s: UIView, to c: UIView) {
        s.frame = c.bounds
        s.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        c.addSubview(s)
    }
}

/// Boton de AirPlay del sistema.
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .systemBlue
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

struct PlayerScreen: View {
    @StateObject private var model: PlayerModel
    let request: PlayRequest
    let onClose: (Bool) -> Void

    @AppStorage(Prefs.subSizeKey) private var subSize = "m"
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var showOptions = false
    @State private var scrubbing = false
    @State private var scrubValue = 0.0

    init(request: PlayRequest, onClose: @escaping (Bool) -> Void) {
        self.request = request
        self.onClose = onClose
        _model = StateObject(wrappedValue: PlayerModel(request: request))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            EngineSurface(surface: model.surface).ignoresSafeArea()

            if request.audio { artwork }
            subtitleLayer

            // Toque en cualquier parte del video: muestra u oculta los controles.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleControls() }

            if model.buffering && model.message == nil {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.5)
                    .allowsHitTesting(false)
            }

            if controlsVisible { controls.transition(.opacity) }
            messageView
        }
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            hideTask?.cancel()
            model.stop()
        }
        .onChange(of: model.didFinish) { finished in
            if finished { onClose(true) }
        }
        .onChange(of: model.isPlaying) { _ in scheduleHide() }
        .onChange(of: model.message) { m in
            if m != nil { controlsVisible = true; scheduleHide() }
        }
        .sheet(isPresented: $showOptions, onDismiss: { scheduleHide() }) {
            PlayerOptionsSheet(model: model)
        }
    }

    // MARK: Capas

    private var artwork: some View {
        VStack(spacing: 16) {
            AsyncImage(url: URL(string: request.poster)) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                .frame(width: 220, height: 220)
            Text(request.title).font(.title2.bold()).multilineTextAlignment(.center).foregroundColor(.white)
        }
        .allowsHitTesting(false)
    }

    private var subtitleLayer: some View {
        let size: CGFloat = subSize == "s" ? 16 : (subSize == "l" ? 26 : 20)
        return VStack {
            Spacer()
            if !model.subtitle.isEmpty {
                Text(model.subtitle)
                    .font(.system(size: size, weight: .bold))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.black.opacity(0.55))
                    .cornerRadius(6)
                    .padding(.bottom, controlsVisible && !request.live ? 96 : 28)
            }
        }
        .allowsHitTesting(false)
    }

    private var messageView: some View {
        VStack {
            if let msg = model.message {
                Text(msg)
                    .font(.footnote)
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.black.opacity(0.7))
                    .cornerRadius(8)
                    .padding(.horizontal)
                    .padding(.top, controlsVisible ? 64 : 24)
            }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    // MARK: Controles (se ocultan solos)

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [Color.black.opacity(0.65), Color.clear, Color.black.opacity(0.65)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack {
                topBar
                Spacer()
                if request.live { liveBadge } else { bottomBar }
            }

            centerButtons
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Button {
                model.stop()
                onClose(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.title3.bold())
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.45)))
            }
            Text(request.title)
                .font(.subheadline.bold())
                .lineLimit(1)
            Spacer()
            RoutePicker().frame(width: 36, height: 36)
            Button {
                hideTask?.cancel()
                showOptions = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3.bold())
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.45)))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var centerButtons: some View {
        HStack(spacing: 46) {
            if !request.live {
                Button { model.skip(-10); scheduleHide() } label: {
                    Image(systemName: "gobackward.10").font(.system(size: 34))
                }
            }
            Button { model.togglePlay(); scheduleHide() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 48))
            }
            if !request.live {
                Button { model.skip(10); scheduleHide() } label: {
                    Image(systemName: "goforward.10").font(.system(size: 34))
                }
            }
        }
        .foregroundColor(.white)
        .opacity(model.buffering && model.message == nil ? 0 : 1)
    }

    private var bottomBar: some View {
        VStack(spacing: 2) {
            Slider(
                value: Binding(get: { scrubbing ? scrubValue : model.position },
                               set: { scrubValue = $0 }),
                in: 0...max(model.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        scrubbing = true
                        scrubValue = model.position
                        hideTask?.cancel()
                    } else {
                        model.seek(to: scrubValue)
                        scrubbing = false
                        scheduleHide()
                    }
                }
            )
            .tint(.white)
            .disabled(model.duration <= 0)

            HStack {
                Text(fmtTime(Int(scrubbing ? scrubValue : model.position)))
                Spacer()
                Text("-" + fmtTime(max(Int(model.duration - (scrubbing ? scrubValue : model.position)), 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.white)
        }
        .padding(.horizontal)
        .padding(.bottom, 12)
    }

    private var liveBadge: some View {
        HStack {
            Text("EN VIVO")
                .font(.caption.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.red, in: Capsule())
            Spacer()
        }
        .padding(.horizontal)
        .padding(.bottom, 16)
    }

    // MARK: Auto-ocultar

    /// Oculta los controles 4 s despues, solo si se esta reproduciendo y no hay nada en uso.
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                if model.isPlaying && !scrubbing && !showOptions {
                    controlsVisible = false
                }
            }
        }
    }

    private func toggleControls() {
        if controlsVisible {
            hideTask?.cancel()
            controlsVisible = false
        } else {
            controlsVisible = true
            scheduleHide()
        }
    }
}

// MARK: - Opciones (subtitulos, audio, motor, fuentes)

struct PlayerOptionsSheet: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Subtítulos") {
                    row("Apagados", selected: model.subIndex == -1) { model.selectSub(-1) }
                    ForEach(Array(model.availableSubs.enumerated()), id: \.offset) { i, t in
                        row(t.label, selected: model.subIndex == i) { model.selectSub(i) }
                    }
                    if model.availableSubs.isEmpty {
                        Text("No hay subtítulos disponibles para esta fuente.").foregroundStyle(.secondary)
                    }
                }

                if model.audioTracks.count > 1 {
                    Section("Audio") {
                        ForEach(model.audioTracks) { t in
                            row(t.name, selected: model.audioIndex == t.id) { model.selectAudioTrack(t.id) }
                        }
                    }
                }

                Section {
                    row("Nativo iOS", selected: model.engineKind == .av) { model.switchEngine(.av) }
                    if Engines.vlcAvailable {
                        row("VLC (cualquier formato)", selected: model.engineKind == .vlc) { model.switchEngine(.vlc) }
                    }
                } header: {
                    Text("Reproductor")
                } footer: {
                    Text(Engines.vlcAvailable
                         ? "Si la imagen o el audio fallan, prueba el otro reproductor."
                         : "Esta versión se compiló sin VLC: solo está el reproductor nativo.")
                }

                Section("Fuentes") {
                    ForEach(Array(model.req.streams.enumerated()), id: \.offset) { i, s in
                        row(s.label, selected: model.streamIndex == i, lines: 2) { model.chooseStream(i) }
                    }
                    Button { model.tryNext(); dismiss() } label: {
                        Label("Probar otra fuente", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .navigationTitle("Opciones")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ title: String, selected: Bool, lines: Int = 1, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).lineLimit(lines).foregroundColor(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundColor(.accentColor) }
            }
        }
    }
}
