import UIKit
import AVFoundation
#if canImport(VLCKitSPM)
import VLCKitSPM
#endif

// MARK: - Contrato comun de los motores de reproduccion

struct TrackInfo: Identifiable, Hashable {
    let id: Int
    let name: String
    let lang: String
}

enum EngineKind {
    case av, vlc
    var label: String { self == .av ? "Nativo iOS" : "VLC" }
}

/// Un motor reproduce una URL y avisa de lo que pasa. Todos los avisos llegan en el hilo principal.
protocol PlaybackEngine: AnyObject {
    var kind: EngineKind { get }
    var surface: UIView { get }
    var onReady: (() -> Void)? { get set }
    var onFailed: (() -> Void)? { get set }
    var onEnded: (() -> Void)? { get set }
    var onTime: ((Double, Double) -> Void)? { get set }          // posicion, duracion (0 = desconocida)
    var onBuffering: ((Bool) -> Void)? { get set }
    var onPlaying: ((Bool) -> Void)? { get set }
    var onAudioTracks: (([TrackInfo], Int) -> Void)? { get set } // pistas, indice actual
    func load(url: URL, headers: [String: String], live: Bool)
    func play()
    func pause()
    func seek(to seconds: Double)
    func selectAudio(_ id: Int)
    func stop()
}

enum Engines {
    /// VLC solo existe si el paquete se enlazo al compilar (el workflow reintenta sin el si falla).
    static var vlcAvailable: Bool {
        #if canImport(VLCKitSPM)
        return true
        #else
        return false
        #endif
    }

    static func makeVLC() -> PlaybackEngine? {
        #if canImport(VLCKitSPM)
        return VLCEngine()
        #else
        return nil
        #endif
    }
}

// MARK: - AVPlayer (nativo)

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

final class AVEngine: NSObject, PlaybackEngine {
    let kind = EngineKind.av
    private let player = AVPlayer()
    private let view = PlayerLayerView()
    var surface: UIView { view }

    var onReady: (() -> Void)?
    var onFailed: (() -> Void)?
    var onEnded: (() -> Void)?
    var onTime: ((Double, Double) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onAudioTracks: (([TrackInfo], Int) -> Void)?

    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var timeObs: Any?
    private var notifObs: [NSObjectProtocol] = []
    private var audioGroup: AVMediaSelectionGroup?
    private var tracksTask: Task<Void, Never>?
    private var readyFired = false

    override init() {
        super.init()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        timeObs = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            guard let self = self, self.readyFired else { return }
            let pos = t.seconds.isFinite ? t.seconds : 0
            let d = self.player.currentItem?.duration.seconds ?? 0
            self.onTime?(pos, d.isFinite ? d : 0)
        }
        rateObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let st = p.timeControlStatus
            DispatchQueue.main.async {
                self?.onPlaying?(st == .playing)
                self?.onBuffering?(st == .waitingToPlayAtSpecifiedRate)
            }
        }
    }

    deinit {
        if let o = timeObs { player.removeTimeObserver(o) }
    }

    func load(url: URL, headers: [String: String], live: Bool) {
        resetItem()
        readyFired = false
        var opts: [String: Any]?
        if !headers.isEmpty { opts = ["AVURLAssetHTTPHeaderFieldsKey": headers] }
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: opts))

        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            DispatchQueue.main.async { self?.handleStatus(it) }
        }
        let nc = NotificationCenter.default
        notifObs.append(nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.onEnded?()
        })
        notifObs.append(nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.onFailed?()
        })
        player.replaceCurrentItem(with: item)
        player.play()
    }

    private func handleStatus(_ it: AVPlayerItem) {
        guard it === player.currentItem else { return }
        if it.status == .readyToPlay, !readyFired {
            readyFired = true
            onReady?()
            loadTracks(it)
        } else if it.status == .failed {
            onFailed?()
        }
    }

    private func loadTracks(_ item: AVPlayerItem) {
        tracksTask?.cancel()
        tracksTask = Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self = self, item === self.player.currentItem else { return }
                self.audioGroup = group
                var infos: [TrackInfo] = []
                for (i, o) in group.options.enumerated() {
                    infos.append(TrackInfo(id: i, name: o.displayName,
                                           lang: o.extendedLanguageTag ?? o.locale?.identifier ?? ""))
                }
                var cur = -1
                if let sel = item.currentMediaSelection.selectedMediaOption(in: group),
                   let idx = group.options.firstIndex(of: sel) { cur = idx }
                self.onAudioTracks?(infos, cur)
            }
        }
    }

    func play() { player.play() }
    func pause() { player.pause() }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
    }

    func selectAudio(_ id: Int) {
        guard let g = audioGroup, id >= 0, id < g.options.count, let item = player.currentItem else { return }
        item.select(g.options[id], in: g)
    }

    private func resetItem() {
        tracksTask?.cancel()
        audioGroup = nil
        statusObs = nil
        for o in notifObs { NotificationCenter.default.removeObserver(o) }
        notifObs.removeAll()
    }

    func stop() {
        onReady = nil; onFailed = nil; onEnded = nil; onTime = nil
        onBuffering = nil; onPlaying = nil; onAudioTracks = nil
        resetItem()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

// MARK: - VLC (cualquier formato: MKV, AVI, WebM, TS, IPTV...)

#if canImport(VLCKitSPM)
final class VLCEngine: NSObject, PlaybackEngine, VLCMediaPlayerDelegate {
    let kind = EngineKind.vlc
    private let view = UIView()
    var surface: UIView { view }

    var onReady: (() -> Void)?
    var onFailed: (() -> Void)?
    var onEnded: (() -> Void)?
    var onTime: ((Double, Double) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onAudioTracks: (([TrackInfo], Int) -> Void)?

    private var player: VLCMediaPlayer?
    private var readyFired = false
    private var sawOpening = false
    private var lastTrackCount = -1

    override init() {
        super.init()
        view.backgroundColor = .black
    }

    func load(url: URL, headers: [String: String], live: Bool) {
        teardown()
        readyFired = false
        sawOpening = false
        lastTrackCount = -1

        let p = VLCMediaPlayer()
        p.drawable = view
        p.delegate = self

        let m = VLCMedia(url: url)
        m.addOption(live ? ":network-caching=3000" : ":network-caching=1500")
        for (k, v) in headers {
            switch k.lowercased() {
            case "user-agent": m.addOption(":http-user-agent=\(v)")
            case "referer", "referrer": m.addOption(":http-referrer=\(v)")
            default: break
            }
        }
        p.media = m
        player = p
        p.play()
    }

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.handleState() }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.handleTime() }
    }

    private func handleState() {
        guard let p = player else { return }
        switch p.state {
        case .opening:
            sawOpening = true
            onBuffering?(true)
        case .buffering:
            onBuffering?(!p.isPlaying)
        case .playing:
            sawOpening = true
            if !readyFired { readyFired = true; onReady?() }
            onBuffering?(false)
            onPlaying?(true)
            sendTracks()
        case .paused:
            onPlaying?(false)
        case .ended:
            onEnded?()
        case .error:
            onFailed?()
        case .stopped:
            if sawOpening && !readyFired { onFailed?() }
        case .esAdded:
            sendTracks()
        default:
            break
        }
    }

    private func handleTime() {
        guard let p = player, readyFired else { return }
        let pos = Double(p.time.intValue) / 1000.0
        let len = Double(p.media?.length.intValue ?? 0) / 1000.0
        onTime?(pos, len > 0 ? len : 0)
        if lastTrackCount <= 1 { sendTracks() }
    }

    private func sendTracks() {
        guard let p = player else { return }
        let ids = (p.audioTrackIndexes as? [NSNumber])?.map { $0.intValue } ?? []
        let names = (p.audioTrackNames as? [String]) ?? []
        var out: [TrackInfo] = []
        for (i, id) in ids.enumerated() where id >= 0 {
            out.append(TrackInfo(id: id, name: i < names.count ? names[i] : "Audio \(id)", lang: ""))
        }
        if out.count != lastTrackCount {
            lastTrackCount = out.count
            onAudioTracks?(out, Int(p.currentAudioTrackIndex))
        }
    }

    func play() {
        if let p = player, !p.isPlaying { p.play() }
    }

    func pause() {
        if let p = player, p.isPlaying { p.pause() }
    }

    func seek(to seconds: Double) {
        player?.time = VLCTime(int: Int32(max(0, seconds) * 1000))
    }

    func selectAudio(_ id: Int) {
        player?.currentAudioTrackIndex = Int32(id)
    }

    private func teardown() {
        guard let p = player else { return }
        p.delegate = nil
        p.drawable = nil
        player = nil
        // stop() de VLC puede bloquear unos instantes: fuera del hilo principal.
        DispatchQueue.global(qos: .userInitiated).async { p.stop() }
    }

    func stop() {
        onReady = nil; onFailed = nil; onEnded = nil; onTime = nil
        onBuffering = nil; onPlaying = nil; onAudioTracks = nil
        teardown()
    }
}
#endif
