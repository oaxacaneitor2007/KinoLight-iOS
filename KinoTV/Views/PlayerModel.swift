import Foundation
import UIKit

/// Logica de reproduccion: elige motor (AVPlayer / VLC), cambia de motor o de fuente si algo falla,
/// guarda el progreso y aplica el espanol por defecto (audio y subtitulos).
/// Todo ocurre en el hilo principal: los motores avisan siempre en main.
final class PlayerModel: ObservableObject {
    let req: PlayRequest

    @Published var surface: UIView
    @Published var message: String?
    @Published var subtitle = ""
    @Published var subIndex = -1            // -1 = apagados
    @Published var availableSubs: [SubTrack] = []
    @Published var didFinish = false
    @Published var isPlaying = false
    @Published var buffering = true
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var audioTracks: [TrackInfo] = []
    @Published var audioIndex = -1
    @Published var streamIndex: Int
    @Published var engineKind: EngineKind = .av

    private let av: AVEngine
    private var vlc: PlaybackEngine?
    private var engine: PlaybackEngine

    private var plan: [EngineKind] = [.av]
    private var planStep = 0
    private var attempts = 0
    private var cues: [Cue] = []
    private var watchdog: Task<Void, Never>?
    private var subTask: Task<Void, Never>?
    private var lastSave = 0
    private var stopped = false
    private var pendingResume = 0
    private var resumeTries = 0
    private var lastResumeTry = Date.distantPast
    private var userPickedSub = false
    private var userPickedAudio = false
    private var audioSpanish = false

    init(request: PlayRequest) {
        req = request
        streamIndex = request.startIndex
        let a = AVEngine()
        av = a
        engine = a
        surface = a.surface
    }

    func start() {
        beginStream(streamIndex, resume: req.resume)
    }

    // MARK: Fuente y motor

    private func beginStream(_ index: Int, resume: Int) {
        guard index >= 0, index < req.streams.count, URL(string: req.streams[index].url) != nil else {
            tryNext()
            return
        }
        streamIndex = index
        let s = req.streams[index]
        plan = makePlan(for: s)
        planStep = 0

        // subtitulos: los de los addons + los propios de la fuente
        var tracks: [SubTrack] = []
        for t in req.subs + s.subs where !tracks.contains(where: { $0.url == t.url }) { tracks.append(t) }
        availableSubs = tracks
        userPickedSub = false
        userPickedAudio = false
        audioTracks = []
        audioIndex = -1
        audioSpanish = Self.labelSaysSpanish(s.label)
        applyAutoSubs()

        runStep(resume: resume)
    }

    /// Orden de motores para una fuente. AVPlayer primero cuando el formato es de Apple (HLS, MP4):
    /// gasta menos bateria. MKV/AVI/WebM y los directos raros van primero a VLC. Siempre hay respaldo.
    private func makePlan(for s: StreamOption) -> [EngineKind] {
        let vlcOK = Engines.vlcAvailable
        switch Prefs.engine {
        case "native":
            return [.av]
        case "vlc":
            return vlcOK ? [.vlc, .av] : [.av]
        default:
            guard vlcOK else { return [.av] }
            let f = Stremio.guessFormat(s.url)
            if req.live {
                return f == "hls" ? [.av, .vlc] : [.vlc, .av]
            }
            switch f {
            case "mkv", "avi", "webm", "ts", "flv", "wmv", "mpg", "mpeg", "ogv":
                return [.vlc, .av]
            default:
                return [.av, .vlc]
            }
        }
    }

    private func activate(_ kind: EngineKind) -> PlaybackEngine? {
        let next: PlaybackEngine?
        switch kind {
        case .av:
            next = av
        case .vlc:
            if vlc == nil { vlc = Engines.makeVLC() }
            next = vlc
        }
        guard let e = next else { return nil }
        engine.stop()
        engine = e
        engineKind = kind
        surface = e.surface
        wire(e)
        return e
    }

    private func wire(_ e: PlaybackEngine) {
        e.onReady = { [weak self, weak e] in
            guard let self = self, let e = e, self.engine === e else { return }
            self.ready()
        }
        e.onFailed = { [weak self, weak e] in
            guard let self = self, let e = e, self.engine === e else { return }
            self.engineFailed()
        }
        e.onEnded = { [weak self, weak e] in
            guard let self = self, let e = e, self.engine === e else { return }
            self.ended()
        }
        e.onTime = { [weak self, weak e] pos, dur in
            guard let self = self, let e = e, self.engine === e else { return }
            self.tick(pos, dur)
        }
        e.onBuffering = { [weak self, weak e] b in
            guard let self = self, let e = e, self.engine === e else { return }
            if self.buffering != b { self.buffering = b }
        }
        e.onPlaying = { [weak self, weak e] p in
            guard let self = self, let e = e, self.engine === e else { return }
            if self.isPlaying != p { self.isPlaying = p }
        }
        e.onAudioTracks = { [weak self, weak e] tracks, cur in
            guard let self = self, let e = e, self.engine === e else { return }
            self.gotAudio(tracks, cur)
        }
    }

    private func runStep(resume: Int) {
        if stopped { return }
        guard planStep < plan.count else { tryNext(); return }
        guard let e = activate(plan[planStep]) else {
            planStep += 1
            runStep(resume: resume)
            return
        }
        guard let url = URL(string: req.streams[streamIndex].url) else { tryNext(); return }
        pendingResume = resume
        resumeTries = 0
        position = 0
        duration = 0
        buffering = true
        isPlaying = false
        e.load(url: url, headers: req.streams[streamIndex].headers, live: req.live)
        startWatchdog()
    }

    private func ready() {
        if stopped { return }
        watchdog?.cancel()
        message = nil
        buffering = false
        if pendingResume > 10 && !req.live { engine.seek(to: Double(pendingResume)) }
        lastResumeTry = Date()
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run { self?.engineFailed() }
        }
    }

    /// El motor actual fallo: prueba el otro motor con la misma fuente; si no hay, pasa a la siguiente.
    private func engineFailed() {
        if stopped { return }
        watchdog?.cancel()
        let cur = position
        planStep += 1
        if planStep < plan.count {
            message = "Probando con \(plan[planStep].label)…"
            runStep(resume: resumeFor(cur))
        } else {
            tryNext()
        }
    }

    /// Si la fuente falla o no responde, pasa a la siguiente (maximo 6 intentos).
    func tryNext() {
        if stopped { return }
        watchdog?.cancel()
        let cur = position
        attempts += 1
        let next = streamIndex + 1
        if attempts >= 6 || next >= req.streams.count {
            engine.pause()
            buffering = false
            message = "No se pudo reproducir. Elige otra fuente en el menú ⋯ o cierra."
            return
        }
        message = "La fuente no respondió. Probando la siguiente (\(next + 1) de \(req.streams.count))…"
        beginStream(next, resume: resumeFor(cur))
    }

    func chooseStream(_ i: Int) {
        guard i != streamIndex, i >= 0, i < req.streams.count else { return }
        attempts = 0
        beginStream(i, resume: resumeFor(position))
    }

    func switchEngine(_ kind: EngineKind) {
        guard kind != engineKind else { return }
        if kind == .vlc && !Engines.vlcAvailable { return }
        plan = [kind]
        planStep = 0
        message = "Cambiando a \(kind.label)…"
        runStep(resume: resumeFor(position))
    }

    private func resumeFor(_ cur: Double) -> Int {
        (cur.isFinite && cur > 5) ? Int(cur) : req.resume
    }

    private func ended() {
        if stopped { return }
        if req.live { tryNext(); return }
        stopped = true
        ContinueStore.remove(req.key)
        cleanup()
        didFinish = true
    }

    // MARK: Controles

    func togglePlay() {
        if isPlaying { engine.pause() } else { engine.play() }
    }

    func seek(to t: Double) {
        position = t
        engine.seek(to: t)
    }

    func skip(_ delta: Double) {
        var t = max(0, position + delta)
        if duration > 1 { t = min(t, duration - 1) }
        seek(to: t)
    }

    // MARK: Audio y subtitulos (espanol por defecto)

    static func labelSaysSpanish(_ label: String) -> Bool {
        let l = label.lowercased()
        return ["latino", "español", "espanol", "castellano", "spanish", "dual", "🇪🇸", "🇲🇽"].contains { l.contains($0) }
    }

    private static func isSpanish(_ t: TrackInfo) -> Bool {
        let lang = t.lang.lowercased()
        if lang.hasPrefix("es") || lang.hasPrefix("spa") { return true }
        let n = t.name.lowercased()
        return ["español", "espanol", "spanish", "castellano", "latino", "latin", "spa"].contains { n.contains($0) }
    }

    private func gotAudio(_ tracks: [TrackInfo], _ current: Int) {
        if stopped { return }
        audioTracks = tracks
        audioIndex = current
        if !userPickedAudio && Prefs.audio == "es",
           let es = tracks.first(where: { Self.isSpanish($0) }), es.id != current {
            engine.selectAudio(es.id)
            audioIndex = es.id
        }
        if let cur = tracks.first(where: { $0.id == audioIndex }) {
            audioSpanish = Self.isSpanish(cur) || Self.labelSaysSpanish(req.streams[streamIndex].label)
        }
        if !userPickedSub { applyAutoSubs() }
    }

    func selectAudioTrack(_ id: Int) {
        userPickedAudio = true
        engine.selectAudio(id)
        audioIndex = id
        if let t = audioTracks.first(where: { $0.id == id }) { audioSpanish = Self.isSpanish(t) }
        if !userPickedSub { applyAutoSubs() }
    }

    /// Subtitulos en espanol por defecto. Modo "auto": solo si el audio no esta en espanol.
    private func applyAutoSubs() {
        let spa = availableSubs.firstIndex { $0.lang == "spa" }
        switch Prefs.subs {
        case "off":
            selectSub(-1, user: false)
        case "always":
            selectSub(spa ?? (availableSubs.isEmpty ? -1 : 0), user: false)
        default:
            selectSub(audioSpanish ? -1 : (spa ?? -1), user: false)
        }
    }

    func selectSub(_ i: Int, user: Bool = true) {
        if user { userPickedSub = true }
        if !user && i == subIndex { return }
        subTask?.cancel()
        subIndex = i
        cues = []
        subtitle = ""
        guard i >= 0, i < availableSubs.count else { return }
        let url = availableSubs[i].url
        subTask = Task { [weak self] in
            let c = await Subtitles.load(url)
            if Task.isCancelled { return }
            await MainActor.run { self?.cues = c }
        }
    }

    // MARK: Progreso (continuar viendo)

    private func tick(_ pos: Double, _ dur: Double) {
        if stopped || !pos.isFinite { return }
        position = pos
        if abs(duration - dur) > 0.5 { duration = dur }

        // Reanudar: si el motor ignoro el salto inicial, se reintenta unas veces.
        if pendingResume > 10 && !req.live {
            if pos >= Double(pendingResume) - 5 {
                pendingResume = 0
            } else if resumeTries < 4 && Date().timeIntervalSince(lastResumeTry) > 1.5 {
                resumeTries += 1
                lastResumeTry = Date()
                engine.seek(to: Double(pendingResume))
            }
        }

        if !cues.isEmpty {
            let txt = cues.first(where: { pos >= $0.start && pos <= $0.end })?.text ?? ""
            if txt != subtitle { subtitle = txt }
        }
        if !req.live {
            let p = Int(pos)
            if p - lastSave >= 20 || p < lastSave { saveProgress() }
        }
    }

    private func saveProgress() {
        if req.live { return }
        let pos = Int(position)
        let dur = Int(duration)
        if dur > 0 && Double(pos) > Double(dur) * 0.92 {
            ContinueStore.remove(req.key)
            return
        }
        if pos < 10 { return }
        ContinueStore.save(ContinueEntry(k: req.key, t: req.type, i: req.metaId, a: req.abase,
                                         n: String(req.title.prefix(70)), p: req.poster, v: req.vid,
                                         s: req.season, e: req.episode, pos: pos, dur: dur,
                                         r: req.ref.isEmpty ? nil : req.ref))
        lastSave = pos
    }

    // MARK: Cierre

    private func cleanup() {
        watchdog?.cancel()
        subTask?.cancel()
        av.stop()
        vlc?.stop()
    }

    /// Se llama al cerrar la pantalla: guarda el punto donde quedaste.
    func stop() {
        if !stopped { saveProgress() }
        stopped = true
        cleanup()
    }
}
