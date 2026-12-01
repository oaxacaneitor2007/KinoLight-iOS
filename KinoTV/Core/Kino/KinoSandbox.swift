import Foundation
import JavaScriptCore

/// Un plugin de Kino ejecutandose en su propio JSContext (JavaScriptCore).
/// Todo el JavaScript corre en una cola serie propia; las llamadas desde Swift son async con tiempo limite.
/// Si una llamada se pasa de tiempo se descarta el contexto (JavaScript no se puede interrumpir) y se crea otro.
final class KinoSandbox {
    private let manifest: KinoManifest
    private let source: String
    private let native: KinoNative
    private let queue: DispatchQueue
    private var context: JSContext?
    private var waiters: [Int: CheckedContinuation<Any?, Error>] = [:]
    private var nextCall = 0

    private static let preludeSource: String = {
        guard let url = Bundle.main.url(forResource: "kino-prelude", withExtension: "js"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return s
    }()

    init(manifest: KinoManifest, source: String) {
        self.manifest = manifest
        self.source = source
        self.native = KinoNative(manifest: manifest)
        self.queue = DispatchQueue(label: "kino.sandbox.\(manifest.id)", qos: .userInitiated)
    }

    /// Los exports que declara el plugin (sin ejecutar nada de red). Sirve para validar al instalar.
    func exportNames() async throws -> [String] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let ctx = try self.ensureContext()
                    let names = (ctx.evaluateScript("Object.keys(__ns).filter(function(k){return typeof __ns[k]==='function'})")?.toArray() as? [String]) ?? []
                    cont.resume(returning: names)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Llamadas

    /// Ejecuta un export del plugin. `args` debe ser JSON (diccionarios, arreglos, textos, numeros).
    func call(_ fn: String, _ args: [Any], timeout: TimeInterval) async throws -> Any? {
        let id: Int = queue.sync { nextCall += 1; return nextCall }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any?, Error>) in
            queue.async {
                self.waiters[id] = cont
                do {
                    let ctx = try self.ensureContext()
                    guard let json = Self.json(args) else { throw KinoError(code: "invalid_request", message: "Argumentos no serializables") }
                    ctx.objectForKeyedSubscript("__call")?.call(withArguments: [fn, json, id])
                    if let ex = ctx.exception {
                        ctx.exception = nil
                        self.finish(id, .failure(KinoError(code: "failed", message: ex.toString() ?? "Error de JavaScript")))
                    }
                } catch {
                    self.finish(id, .failure(error))
                }
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self = self, self.waiters[id] != nil else { return }
                    self.context = nil     // se descarta el contexto colgado; el siguiente llamado crea uno nuevo
                    self.finish(id, .failure(KinoError(code: "timeout", message: "\(self.manifest.name) tardó demasiado en responder.")))
                }
            }
        }
    }

    private func finish(_ id: Int, _ result: Result<Any?, Error>) {
        guard let c = waiters.removeValue(forKey: id) else { return }
        c.resume(with: result)
    }

    // MARK: Contexto

    private func ensureContext() throws -> JSContext {
        if let c = context { return c }
        guard !Self.preludeSource.isEmpty else { throw KinoError(code: "bad_plugin", message: "Falta kino-prelude.js en la app.") }
        guard let ctx = JSContext() else { throw KinoError(code: "failed", message: "No se pudo crear el motor de JavaScript.") }

        ctx.exceptionHandler = { [weak self] c, ex in
            c?.exception = ex
            #if DEBUG
            print("[kino:\(self?.manifest.id ?? "?")] JS error:", ex?.toString() ?? "?")
            #endif
        }
        let initJson = "{\"lang\":\"es\",\"apiVersion\":\(KinoManifest.maxApiVersion),\"appVersion\":\"0.9.86\"}"
        ctx.setObject(initJson, forKeyedSubscript: "__initJson" as NSString)

        // JS -> Swift
        let nativeSync: @convention(block) (String, String) -> String = { [weak self] name, argsJson in
            guard let self = self else { return "{\"ok\":false,\"e\":{\"code\":\"failed\",\"message\":\"cerrado\"}}" }
            let args = (Self.object(argsJson) as? [Any]) ?? []
            do {
                let v = try self.native.sync(name, args)
                return Self.json(["ok": true, "v": v ?? NSNull()]) ?? "{\"ok\":true,\"v\":null}"
            } catch let e as KinoError {
                return Self.json(["ok": false, "e": ["code": e.code, "message": e.message]]) ?? "{\"ok\":false}"
            } catch {
                return Self.json(["ok": false, "e": ["code": "failed", "message": error.localizedDescription]]) ?? "{\"ok\":false}"
            }
        }
        ctx.setObject(nativeSync, forKeyedSubscript: "__nativeSync" as NSString)

        let nativeAsync: @convention(block) (String, String, Int) -> Void = { [weak self, weak ctx] name, argsJson, id in
            guard let self = self, let ctx = ctx else { return }
            let args = (Self.object(argsJson) as? [Any]) ?? []
            Task.detached {
                var ok = true
                var payload = "null"
                do {
                    let v = try await self.native.asyncCall(name, args)
                    payload = Self.fragment(v)
                } catch let e as KinoError {
                    ok = false
                    payload = Self.json(["code": e.code, "message": e.message, "host": e.host ?? ""]) ?? "{}"
                } catch {
                    ok = false
                    payload = Self.json(["code": "failed", "message": error.localizedDescription]) ?? "{}"
                }
                self.queue.async {
                    // Si el contexto se descarto por tiempo, esta respuesta ya no le importa a nadie.
                    guard self.context === ctx else { return }
                    ctx.objectForKeyedSubscript("__settle")?.call(withArguments: [id, ok, payload])
                }
            }
        }
        ctx.setObject(nativeAsync, forKeyedSubscript: "__nativeAsync" as NSString)

        let timer: @convention(block) (Int, Double) -> Void = { [weak self, weak ctx] id, ms in
            guard let self = self else { return }
            self.queue.asyncAfter(deadline: .now() + max(ms, 0) / 1000) {
                guard let ctx = ctx, self.context === ctx else { return }
                ctx.objectForKeyedSubscript("__fire")?.call(withArguments: [id])
            }
        }
        ctx.setObject(timer, forKeyedSubscript: "__timer" as NSString)

        let done: @convention(block) (Int, Bool, String) -> Void = { [weak self] id, ok, json in
            guard let self = self else { return }
            if ok {
                let v = json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
                self.finish(id, .success(v is NSNull ? nil : v))
            } else {
                let o = (Self.object(json) as? [String: Any]) ?? [:]
                self.finish(id, .failure(KinoError(code: jStr(o["code"]).isEmpty ? "failed" : jStr(o["code"]),
                                                   message: jStr(o["message"]),
                                                   host: jStr(o["host"]).isEmpty ? nil : jStr(o["host"]))))
            }
        }
        ctx.setObject(done, forKeyedSubscript: "__done" as NSString)

        // Prelude y plugin. context se asigna antes para que los bloques de arriba lo reconozcan.
        context = ctx
        ctx.evaluateScript(Self.preludeSource)
        if let ex = ctx.exception { ctx.exception = nil; context = nil; throw KinoError(code: "bad_plugin", message: "Prelude: \(ex.toString() ?? "")") }

        _ = ctx.objectForKeyedSubscript("__loadPlugin")?.call(withArguments: [source])
        if let ex = ctx.exception {
            ctx.exception = nil
            context = nil
            let msg = ex.objectForKeyedSubscript("message")?.toString() ?? ex.toString() ?? "error"
            throw KinoError(code: "bad_plugin", message: "No se pudo cargar \(manifest.name): \(msg)")
        }
        return ctx
    }

    // MARK: JSON

    static func json(_ v: Any) -> String? {
        if JSONSerialization.isValidJSONObject(v) {
            return (try? JSONSerialization.data(withJSONObject: v)).flatMap { String(data: $0, encoding: .utf8) }
        }
        return nil
    }

    static func object(_ s: String) -> Any? {
        guard let d = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])
    }

    /// JSON de un valor cualquiera (incluye textos, numeros y booleanos sueltos).
    static func fragment(_ v: Any?) -> String {
        guard let v = v, !(v is NSNull) else { return "null" }
        if JSONSerialization.isValidJSONObject(v) { return json(v) ?? "null" }
        return json([v]).map { String($0.dropFirst().dropLast()) } ?? "null"
    }
}
