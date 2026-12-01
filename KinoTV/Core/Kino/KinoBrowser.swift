import Foundation
import UIKit
import WebKit

/// Navegador oculto para plugins de Kino (kino.browser.capture / kino.browser.page).
/// Cada llamada abre un WKWebView propio y no persistente, lo coloca casi invisible dentro de la ventana
/// (iOS solo ejecuta bien JavaScript y video en vistas que estan en una ventana) y lo destruye al terminar.
@MainActor
final class KinoBrowser {
    static let shared = KinoBrowser()

    func capture(url: String, options: [String: Any], allows: @escaping (String) -> Bool) async throws -> [String: Any] {
        let u = try Self.validate(url, allows: allows)
        return try await KinoPageSession(url: u, options: options, mode: .capture).run()
    }

    func page(url: String, options: [String: Any]) async throws -> [String: Any] {
        let u = try Self.validate(url, allows: { _ in true })
        return try await KinoPageSession(url: u, options: options, mode: .page).run()
    }

    private static func validate(_ s: String, allows: (String) -> Bool) throws -> URL {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = u.host else {
            throw KinoError(code: "invalid_request", message: "Dirección inválida")
        }
        guard allows(host) else { throw KinoError(code: "host_not_allowed", message: "El plugin no declaró el dominio \(host).", host: host) }
        return u
    }
}

/// Reenvia los mensajes de JavaScript sin crear un ciclo de retencion con el WKWebView.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

@MainActor
private final class KinoPageSession: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum Mode { case capture, page }

    private let url: URL
    private let options: [String: Any]
    private let mode: Mode
    private var webView: WKWebView?
    private var media: [(url: String, referer: String)] = []
    private var subs: [String] = []
    private var requests: [(url: String, method: String, referer: String)] = []
    private var seen = Set<String>()
    private var firstMatch: Date?
    private var lastNewMatch = Date.distantPast
    private var loadFinished = false
    private var loadError: String?
    private var status = 200

    private static let defaultMatch = "m3u8|mpd|mp4|master\\.txt|videoplayback|/hls/"
    private static let junk = try? NSRegularExpression(pattern: "\\.(ts|m4s|aac|png|jpe?g|gif|webp|css|js|woff2?|svg|ico|json)(\\?|$)", options: [.caseInsensitive])
    private static let subRegex = try? NSRegularExpression(pattern: "\\.(vtt|srt)(\\?|$)", options: [.caseInsensitive])

    private lazy var matchRegex: NSRegularExpression? = {
        let p = (options["match"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultMatch
        return (try? NSRegularExpression(pattern: String(p.prefix(500)), options: [.caseInsensitive]))
            ?? (try? NSRegularExpression(pattern: Self.defaultMatch, options: [.caseInsensitive]))
    }()

    private lazy var alsoRegexes: [NSRegularExpression] = {
        ((options["alsoMatch"] as? [Any]) ?? []).prefix(10).compactMap {
            try? NSRegularExpression(pattern: String(jStr($0).prefix(500)), options: [.caseInsensitive])
        }
    }()

    init(url: URL, options: [String: Any], mode: Mode) {
        self.url = url
        self.options = options
        self.mode = mode
    }

    // JavaScript inyectado en TODOS los frames al empezar cada documento.
    private static let hookJS = #"""
    (function () {
      if (window.__kinoCapHooked) return;
      window.__kinoCapHooked = true;
      var post = function (u, m, k) {
        try { window.webkit.messageHandlers.kinoCap.postMessage({ u: String(u), m: m || "GET", k: k || "net", f: location.href }); } catch (e) {}
      };
      var abs = function (u) { try { return new URL(u, location.href).href; } catch (e) { return String(u); } };
      var _fetch = window.fetch;
      if (_fetch) window.fetch = function (input, init) {
        try { post(abs(typeof input === "string" ? input : (input && input.url) || input), (init && init.method) || (input && input.method) || "GET"); } catch (e) {}
        return _fetch.apply(this, arguments);
      };
      var _open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (m, u) {
        try { post(abs(u), m); } catch (e) {}
        return _open.apply(this, arguments);
      };
      var scan = function () {
        try {
          document.querySelectorAll("video,audio,source,track").forEach(function (el) {
            var s = el.currentSrc || el.src;
            if (s && !el.__kc) { el.__kc = 1; post(abs(s), "GET", el.tagName === "TRACK" ? "sub" : "el"); }
          });
        } catch (e) {}
      };
      try { new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ["src"] }); } catch (e) {}
      setInterval(scan, 700);
      try { new PerformanceObserver(function (l) { l.getEntries().forEach(function (e) { post(e.name, "GET", "perf"); }); }).observe({ type: "resource", buffered: true }); } catch (e) {}
      window.__kinoAutoplay = function () {
        try {
          document.querySelectorAll("video").forEach(function (v) { v.muted = true; var p = v.play(); if (p && p.catch) p.catch(function () {}); });
          [".vjs-big-play-button", ".jw-icon-display", ".plyr__control--overlaid", "button[aria-label*='play' i]", ".play-button", ".play", ".fp-play", "#play", "[class*='play-btn']", "[class*='PlayButton']"]
            .forEach(function (s) { document.querySelectorAll(s).forEach(function (b) { try { b.click(); } catch (e) {} }); });
        } catch (e) {}
      };
    })();
    """#

    // MARK: Ejecucion

    func run() async throws -> [String: Any] {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let ucc = WKUserContentController()
        ucc.add(WeakScriptHandler(self), name: "kinoCap")
        ucc.addUserScript(WKUserScript(source: Self.hookJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController = ucc

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: cfg)
        wv.navigationDelegate = self
        wv.customUserAgent = KinoNative.userAgent
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        attach(wv)
        webView = wv
        defer { cleanup() }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (k, v) in (options["headers"] as? [String: Any]) ?? [:] { req.setValue(jStr(v), forHTTPHeaderField: k) }
        wv.load(req)

        let defaultMs = mode == .capture ? 18000 : 15000
        let ms = min(max(jInt(options["timeoutMs"]) == 0 ? defaultMs : jInt(options["timeoutMs"]), 1), 25000)
        let deadline = Date().addingTimeInterval(Double(ms) / 1000)

        switch mode {
        case .capture: return try await captureLoop(wv, deadline: deadline)
        case .page: return try await pageLoop(wv, deadline: deadline)
        }
    }

    private func captureLoop(_ wv: WKWebView, deadline: Date) async throws -> [String: Any] {
        let waitCookie = jStr(options["waitForCookie"])
        let captureAll = (options["captureAll"] as? Bool) ?? false
        let autoplay = ((options["autoplay"] as? Bool) ?? true) && waitCookie.isEmpty
        let cookieOnly = !waitCookie.isEmpty && (options["match"] as? String ?? "").isEmpty
        var lastAutoplay = Date.distantPast

        while Date() < deadline {
            try await Task.sleep(nanoseconds: 250_000_000)
            if let e = loadError, media.isEmpty { throw KinoError(code: "network", message: e) }

            if autoplay && loadFinished && Date().timeIntervalSince(lastAutoplay) > 1.5 {
                lastAutoplay = Date()
                _ = try? await wv.evaluateJavaScript("window.__kinoAutoplay && window.__kinoAutoplay()")
            }
            if !waitCookie.isEmpty {
                let cookies = await wv.configuration.websiteDataStore.httpCookieStore.allCookies()
                let has = cookies.contains { $0.name == waitCookie && !$0.value.isEmpty }
                if has && (cookieOnly || !media.isEmpty) { return await result(wv, timedOut: false, withExtras: true) }
            }
            if let first = firstMatch {
                if captureAll {
                    if Date().timeIntervalSince(lastNewMatch) > 1.0 && waitCookie.isEmpty { return await result(wv, timedOut: false, withExtras: true) }
                } else if Date().timeIntervalSince(first) > 0.4 && waitCookie.isEmpty {
                    return await result(wv, timedOut: false, withExtras: false)
                }
            }
        }
        if !media.isEmpty { return await result(wv, timedOut: false, withExtras: captureAll) }
        if (options["returnCookiesOnTimeout"] as? Bool) == true { return await result(wv, timedOut: true, withExtras: true) }
        throw KinoError(code: "timeout", message: "La página no mostró ningún video a tiempo.")
    }

    private func pageLoop(_ wv: WKWebView, deadline: Date) async throws -> [String: Any] {
        var waitFor: NSRegularExpression?
        if let s = options["waitFor"] as? String, !s.isEmpty {
            waitFor = try? NSRegularExpression(pattern: String(s.prefix(500)), options: [.caseInsensitive, .dotMatchesLineSeparators, .anchorsMatchLines])
        }
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 300_000_000)
            if let e = loadError { throw KinoError(code: "network", message: e) }
            guard loadFinished else { continue }
            let js = "(document.doctype ? new XMLSerializer().serializeToString(document.doctype) : '') + document.documentElement.outerHTML"
            guard let html = (try? await wv.evaluateJavaScript(js)) as? String else { continue }
            if let re = waitFor {
                if re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) != nil { return pageResult(wv, html) }
            } else if !Self.looksLikeBrowserCheck(html) {
                return pageResult(wv, html)
            }
        }
        throw KinoError(code: "timeout", message: "La página no terminó de cargar a tiempo.")
    }

    private static func looksLikeBrowserCheck(_ html: String) -> Bool {
        let h = html.prefix(6000).lowercased()
        return h.contains("just a moment") || h.contains("cf-browser-verification") || h.contains("challenge-platform") || h.contains("checking your browser")
    }

    private func pageResult(_ wv: WKWebView, _ html: String) -> [String: Any] {
        let cut = html.count > 2_000_000
        return [
            "html": cut ? String(html.prefix(2_000_000)) : html,
            "finalUrl": wv.url?.absoluteString ?? url.absoluteString,
            "status": status,
            "truncated": cut
        ]
    }

    private func result(_ wv: WKWebView, timedOut: Bool, withExtras: Bool) async -> [String: Any] {
        let ua = (try? await wv.evaluateJavaScript("navigator.userAgent")) as? String ?? KinoNative.userAgent
        let manifests = media.filter { $0.url.range(of: "\\.(m3u8|mpd)", options: [.regularExpression, .caseInsensitive]) != nil }
        let others = media.filter { m in !manifests.contains(where: { $0.url == m.url }) }
        let ordered = Array((manifests + others).prefix(8))
        var out: [String: Any] = [
            "media": ordered.map { m -> [String: Any] in
                var d: [String: Any] = ["url": m.url, "headers": ["Referer": m.referer, "User-Agent": ua]]
                if let mime = Self.mime(m.url) { d["mime"] = mime }
                return d
            },
            "subtitles": subs.prefix(10).map { ["url": $0] },
            "finalUrl": wv.url?.absoluteString ?? url.absoluteString
        ]
        if withExtras {
            out["requests"] = requests.prefix(20).map { r -> [String: Any] in
                ["url": r.url, "method": r.method, "headers": ["Referer": r.referer, "User-Agent": ua]]
            }
            let cookies = await wv.configuration.websiteDataStore.httpCookieStore.allCookies()
            let host = wv.url?.host ?? url.host ?? ""
            var jar: [String: String] = [:]
            for c in cookies where host.hasSuffix(c.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) || c.domain.contains(host) {
                if jar.count < 64 { jar[c.name] = c.value }
            }
            out["cookies"] = jar
            out["userAgent"] = ua
            if timedOut { out["timedOut"] = true }
        }
        return out
    }

    private static func mime(_ u: String) -> String? {
        let l = u.lowercased()
        if l.contains(".m3u8") { return "application/vnd.apple.mpegurl" }
        if l.contains(".mpd") { return "application/dash+xml" }
        if l.contains(".mp4") { return "video/mp4" }
        return nil
    }

    // MARK: Mensajes de la pagina

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let b = m.body as? [String: Any], let u = b["u"] as? String else { return }
        let frame = m.frameInfo.request.url?.absoluteString ?? (b["f"] as? String) ?? url.absoluteString
        consider(u, method: (b["m"] as? String) ?? "GET", referer: frame, isSubtitle: (b["k"] as? String) == "sub")
    }

    private func consider(_ u: String, method: String, referer: String, isSubtitle: Bool) {
        guard u.hasPrefix("http"), !seen.contains(u) else { return }
        seen.insert(u)
        let range = NSRange(u.startIndex..., in: u)
        if isSubtitle || Self.subRegex?.firstMatch(in: u, range: range) != nil {
            subs.append(u)
            return
        }
        if Self.junk?.firstMatch(in: u, range: range) != nil { return }
        if matchRegex?.firstMatch(in: u, range: range) != nil {
            media.append((url: u, referer: referer))
            requests.append((url: u, method: method.uppercased(), referer: referer))
            lastNewMatch = Date()
            if firstMatch == nil { firstMatch = Date() }
        } else if alsoRegexes.contains(where: { $0.firstMatch(in: u, range: range) != nil }) {
            requests.append((url: u, method: method.uppercased(), referer: referer))
            lastNewMatch = Date()
        }
    }

    // MARK: Navegacion

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loadFinished = true }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        if e.code == NSURLErrorCancelled { return }   // redireccion normal
        loadError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let r = navigationResponse.response as? HTTPURLResponse { status = r.statusCode }
        decisionHandler(.allow)
    }

    // MARK: Ventana

    private func attach(_ wv: WKWebView) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        if let w = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first {
            w.insertSubview(wv, at: 0)
        }
    }

    private func cleanup() {
        guard let wv = webView else { return }
        wv.stopLoading()
        wv.navigationDelegate = nil
        wv.configuration.userContentController.removeScriptMessageHandler(forName: "kinoCap")
        wv.configuration.userContentController.removeAllUserScripts()
        wv.removeFromSuperview()
        webView = nil
    }
}
