// Capa de compatibilidad para plugins de Kino sobre JavaScriptCore.
// Se ejecuta una vez por plugin, ANTES del codigo del plugin. Define:
//   - polyfills que JavaScriptCore no trae (URL, URLSearchParams, TextEncoder/Decoder, atob/btoa, timers, console)
//   - el objeto global `kino` (puente hacia Swift)
//   - el cargador de modulos ES (__loadPlugin) y el invocador de exports (__call)
// Swift aporta: __nativeSync(name, jsonArgs) -> jsonString, __nativeAsync(name, jsonArgs, id),
//               __timer(id, ms), __done(id, ok, json)
(function (g) {
  "use strict";

  // ---------------------------------------------------------------- base64
  const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  if (typeof g.btoa !== "function") {
    g.btoa = function (input) {
      const s = String(input);
      let out = "";
      for (let i = 0; i < s.length; i += 3) {
        const a = s.charCodeAt(i), b = s.charCodeAt(i + 1), c = s.charCodeAt(i + 2);
        if (a > 255 || b > 255 || c > 255) throw new Error("InvalidCharacterError");
        const n = (a << 16) | ((isNaN(b) ? 0 : b) << 8) | (isNaN(c) ? 0 : c);
        out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] +
          (isNaN(b) ? "=" : B64[(n >> 6) & 63]) + (isNaN(c) ? "=" : B64[n & 63]);
      }
      return out;
    };
  }
  if (typeof g.atob !== "function") {
    g.atob = function (input) {
      const s = String(input).replace(/[\t\n\f\r ]+/g, "").replace(/=+$/, "");
      if (s.length % 4 === 1 || /[^A-Za-z0-9+/]/.test(s)) throw new Error("InvalidCharacterError");
      let out = "", buf = 0, bits = 0;
      for (let i = 0; i < s.length; i++) {
        buf = (buf << 6) | B64.indexOf(s[i]);
        bits += 6;
        if (bits >= 8) { bits -= 8; out += String.fromCharCode((buf >> bits) & 255); }
      }
      return out;
    };
  }

  // ---------------------------------------------------------------- UTF-8
  if (typeof g.TextEncoder !== "function") {
    g.TextEncoder = class TextEncoder {
      get encoding() { return "utf-8"; }
      encode(str) {
        const s = str === undefined ? "" : String(str);
        const out = [];
        for (let i = 0; i < s.length; i++) {
          let c = s.charCodeAt(i);
          if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
            const d = s.charCodeAt(i + 1);
            if (d >= 0xdc00 && d <= 0xdfff) { c = 0x10000 + ((c - 0xd800) << 10) + (d - 0xdc00); i++; }
          }
          if (c >= 0xd800 && c <= 0xdfff) c = 0xfffd;
          if (c < 0x80) out.push(c);
          else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
          else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
          else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
        }
        return new Uint8Array(out);
      }
    };
  }
  if (typeof g.TextDecoder !== "function") {
    g.TextDecoder = class TextDecoder {
      constructor(label) { this._label = String(label || "utf-8").toLowerCase(); }
      get encoding() { return this._label; }
      decode(buf) {
        if (buf === undefined) return "";
        const b = buf instanceof ArrayBuffer ? new Uint8Array(buf) :
          new Uint8Array(buf.buffer || buf, buf.byteOffset || 0, buf.byteLength !== undefined ? buf.byteLength : buf.length);
        if (this._label === "latin1" || this._label === "iso-8859-1" || this._label === "ascii") {
          let r = ""; for (let i = 0; i < b.length; i++) r += String.fromCharCode(b[i]); return r;
        }
        let out = "";
        for (let i = 0; i < b.length;) {
          const c = b[i++];
          let cp = 0xfffd, n = 0;
          if (c < 0x80) cp = c;
          else if (c >= 0xc2 && c < 0xe0) { cp = c & 31; n = 1; }
          else if (c >= 0xe0 && c < 0xf0) { cp = c & 15; n = 2; }
          else if (c >= 0xf0 && c < 0xf5) { cp = c & 7; n = 3; }
          for (let k = 0; k < n; k++) {
            if (i < b.length && (b[i] & 0xc0) === 0x80) cp = (cp << 6) | (b[i++] & 63);
            else { cp = 0xfffd; break; }
          }
          if (cp > 0xffff) { cp -= 0x10000; out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 1023)); }
          else out += String.fromCharCode(cp);
        }
        return out;
      }
    };
  }

  // ---------------------------------------------------------------- URLSearchParams / URL
  const encForm = (s) => encodeURIComponent(s).replace(/%20/g, "+").replace(/[!'()~]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
  const decForm = (s) => { s = s.replace(/\+/g, " "); try { return decodeURIComponent(s); } catch (e) { return s; } };

  if (typeof g.URLSearchParams !== "function") {
    g.URLSearchParams = class URLSearchParams {
      constructor(init) {
        this._l = [];
        this._cb = null;
        if (init === undefined || init === null) return;
        if (typeof init === "string") {
          const s = init.charAt(0) === "?" ? init.slice(1) : init;
          if (s) for (const part of s.split("&")) {
            if (!part) continue;
            const i = part.indexOf("=");
            this._l.push(i < 0 ? [decForm(part), ""] : [decForm(part.slice(0, i)), decForm(part.slice(i + 1))]);
          }
        } else if (typeof init[Symbol.iterator] === "function") {
          for (const p of init) this._l.push([String(p[0]), String(p[1])]);
        } else {
          for (const k of Object.keys(init)) this._l.push([k, String(init[k])]);
        }
      }
      _ch() { if (this._cb) this._cb(); }
      append(k, v) { this._l.push([String(k), String(v)]); this._ch(); }
      delete(k) { this._l = this._l.filter((p) => p[0] !== String(k)); this._ch(); }
      get(k) { const p = this._l.find((x) => x[0] === String(k)); return p ? p[1] : null; }
      getAll(k) { return this._l.filter((x) => x[0] === String(k)).map((x) => x[1]); }
      has(k) { return this._l.some((x) => x[0] === String(k)); }
      set(k, v) {
        k = String(k); v = String(v);
        const i = this._l.findIndex((x) => x[0] === k);
        if (i < 0) this._l.push([k, v]);
        else { this._l[i][1] = v; this._l = this._l.filter((x, j) => j <= i || x[0] !== k); }
        this._ch();
      }
      sort() { this._l.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)); this._ch(); }
      forEach(fn, t) { for (const p of this._l) fn.call(t, p[1], p[0], this); }
      keys() { return this._l.map((p) => p[0])[Symbol.iterator](); }
      values() { return this._l.map((p) => p[1])[Symbol.iterator](); }
      entries() { return this._l.map((p) => [p[0], p[1]])[Symbol.iterator](); }
      [Symbol.iterator]() { return this.entries(); }
      get size() { return this._l.length; }
      toString() { return this._l.map((p) => encForm(p[0]) + "=" + encForm(p[1])).join("&"); }
    };
  }

  if (typeof g.URL !== "function") {
    const SPECIAL = { "http:": "80", "https:": "443", "ftp:": "21", "ws:": "80", "wss:": "443" };
    const ABS = /^([a-zA-Z][a-zA-Z0-9+.\-]*:)(?:\/\/([^\/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/;

    const dots = (path) => {
      const out = [];
      for (const seg of path.split("/")) {
        if (seg === "..") { if (out.length > 1) out.pop(); }
        else if (seg !== ".") out.push(seg);
      }
      if (/\/\.\.?$/.test(path)) out.push("");
      return out.join("/") || "/";
    };

    const parseAbs = (s) => {
      const m = ABS.exec(s);
      if (!m) return null;
      const protocol = m[1].toLowerCase();
      let user = "", pass = "", host = "", port = "";
      if (m[2] !== undefined) {
        let auth = m[2];
        const at = auth.lastIndexOf("@");
        if (at >= 0) {
          const ui = auth.slice(0, at); auth = auth.slice(at + 1);
          const c = ui.indexOf(":");
          user = c < 0 ? ui : ui.slice(0, c); pass = c < 0 ? "" : ui.slice(c + 1);
        }
        const pm = /^(.*?)(?::(\d*))?$/.exec(auth);
        host = (pm[1] || "").toLowerCase(); port = pm[2] || "";
        if (SPECIAL[protocol] === port) port = "";
      }
      let path = m[3] || "";
      if (m[2] !== undefined || SPECIAL[protocol]) path = dots(path.charAt(0) === "/" || path === "" ? (path || "/") : "/" + path);
      return { protocol, user, pass, host, port, path, query: m[4] || "", hash: m[5] || "", hasAuth: m[2] !== undefined };
    };

    g.URL = class URL {
      constructor(input, base) {
        input = String(input).trim();
        let p = parseAbs(input);
        if (!p || (p.protocol && !/^[a-zA-Z][a-zA-Z0-9+.\-]*:/.test(input))) p = null;
        if (!p) {
          if (base === undefined) throw new TypeError("Invalid URL");
          const b = base instanceof URL ? base : new URL(String(base));
          let path, query = "", hash = "";
          const hi = input.indexOf("#");
          if (hi >= 0) { hash = input.slice(hi); input = input.slice(0, hi); }
          const qi = input.indexOf("?");
          if (qi >= 0) { query = input.slice(qi); input = input.slice(0, qi); }
          if (input.startsWith("//")) return new URL(b.protocol + input + query + hash);
          if (input.startsWith("/")) path = dots(input);
          else if (input === "") { path = b._p.path; if (qi < 0) query = b._p.query; }
          else path = dots(b._p.path.replace(/[^\/]*$/, "") + input);
          p = { protocol: b._p.protocol, user: b._p.user, pass: b._p.pass, host: b._p.host, port: b._p.port,
            path, query, hash, hasAuth: b._p.hasAuth };
        }
        this._p = p;
        this._sp = new g.URLSearchParams(p.query);
        this._sp._cb = () => { const s = this._sp.toString(); this._p.query = s ? "?" + s : ""; };
      }
      get protocol() { return this._p.protocol; }
      get username() { return this._p.user; }
      get password() { return this._p.pass; }
      get hostname() { return this._p.host; }
      get port() { return this._p.port; }
      get host() { return this._p.host + (this._p.port ? ":" + this._p.port : ""); }
      get origin() { return SPECIAL[this._p.protocol] ? this._p.protocol + "//" + this.host : "null"; }
      get pathname() { return this._p.path; }
      set pathname(v) { this._p.path = String(v).charAt(0) === "/" ? String(v) : "/" + v; }
      get search() { return this._p.query.length > 1 ? this._p.query : ""; }
      set search(v) { v = String(v); this._p.query = v && v !== "?" ? (v.charAt(0) === "?" ? v : "?" + v) : ""; this._sp = new g.URLSearchParams(this._p.query); this._sp._cb = () => { const s = this._sp.toString(); this._p.query = s ? "?" + s : ""; }; }
      get searchParams() { return this._sp; }
      get hash() { return this._p.hash.length > 1 ? this._p.hash : ""; }
      set hash(v) { v = String(v); this._p.hash = v && v !== "#" ? (v.charAt(0) === "#" ? v : "#" + v) : ""; }
      get href() {
        const p = this._p;
        const auth = p.user ? p.user + (p.pass ? ":" + p.pass : "") + "@" : "";
        return p.protocol + (p.hasAuth ? "//" + auth + this.host : "") + p.path + this.search + this.hash;
      }
      toString() { return this.href; }
      toJSON() { return this.href; }
    };
  }

  // ---------------------------------------------------------------- timers y consola
  const timers = new Map();
  let tseq = 0;
  g.__fire = function (id) {
    const t = timers.get(id);
    if (!t) return;
    if (t.every) g.__timer(id, t.ms); else timers.delete(id);
    try { t.fn.apply(null, t.args); } catch (e) { callSync("log", ["timer error: " + (e && e.message)]); }
  };
  g.setTimeout = function (fn, ms) {
    const id = ++tseq;
    timers.set(id, { fn, ms: Math.max(0, +ms || 0), args: Array.prototype.slice.call(arguments, 2), every: false });
    g.__timer(id, Math.max(0, +ms || 0));
    return id;
  };
  g.setInterval = function (fn, ms) {
    const id = ++tseq;
    timers.set(id, { fn, ms: Math.max(1, +ms || 1), args: Array.prototype.slice.call(arguments, 2), every: true });
    g.__timer(id, Math.max(1, +ms || 1));
    return id;
  };
  g.clearTimeout = g.clearInterval = function (id) { timers.delete(id); };
  if (typeof g.queueMicrotask !== "function") g.queueMicrotask = (fn) => Promise.resolve().then(fn);
  g.console = {};
  for (const k of ["log", "info", "warn", "error", "debug"]) {
    g.console[k] = function () { callSync("log", [Array.prototype.map.call(arguments, (a) => (typeof a === "string" ? a : safeJson(a))).join(" ")]); };
  }

  // ---------------------------------------------------------------- puente nativo
  function safeJson(v) {
    try {
      return JSON.stringify(v, (k, x) => (x instanceof RegExp ? x.source : typeof x === "function" ? undefined : x));
    } catch (e) { return String(v); }
  }
  function mkErr(e) {
    e = e || {};
    const err = new Error(e.message || e.code || "error");
    err.name = "KinoError";
    for (const k of Object.keys(e)) err[k] = e[k];
    if (!err.code) err.code = "failed";
    return err;
  }
  function callSync(name, args) {
    const r = JSON.parse(g.__nativeSync(name, safeJson(args === undefined ? [] : args)));
    if (r.ok) return r.v;
    throw mkErr(r.e);
  }
  const pending = new Map();
  let seq = 0;
  g.__settle = function (id, ok, json) {
    const p = pending.get(id);
    if (!p) return;
    pending.delete(id);
    const v = json === undefined || json === "" ? undefined : JSON.parse(json);
    if (ok) p.res(v); else p.rej(mkErr(v));
  };
  function callAsync(name, args) {
    return new Promise((res, rej) => {
      const id = ++seq;
      pending.set(id, { res, rej });
      g.__nativeAsync(name, safeJson(args === undefined ? [] : args), id);
    });
  }

  function makeResponse(r) {
    return {
      ok: r.ok, status: r.status, url: r.url, headers: r.headers || {}, truncated: r.truncated || undefined,
      text() { return r.text; },
      json() { return JSON.parse(r.text); },
      base64() { return r.b64 !== undefined ? r.b64 : g.btoa(unescape(encodeURIComponent(r.text))); }
    };
  }

  const init = JSON.parse(g.__initJson || "{}");
  const sync = (name) => function () { return callSync(name, Array.prototype.slice.call(arguments)); };

  const kino = {
    apiVersion: init.apiVersion || 26,
    appVersion: init.appVersion || "0.9.86",
    lang: init.lang || "es",
    device: "phone",
    fetchAnyHost: true,
    error(code, message, options) {
      const e = new Error(message || String(code));
      e.name = "KinoError";
      e.code = String(code);
      if (options && typeof options === "object") for (const k of Object.keys(options)) e[k] = options[k];
      return e;
    },
    sleep: (ms) => new Promise((res) => g.setTimeout(res, +ms || 0)),
    log: sync("log"),
    fetch: (url, options) => callAsync("fetch", [String(url), options || {}]).then(makeResponse),
    meta: (q) => callAsync("meta", [q]),
    tmdb: (path, params) => callAsync("tmdb", [path, params || {}]),
    storage: { get: sync("storage.get"), set: sync("storage.set"), remove: sync("storage.remove"), keys: sync("storage.keys") },
    config: { get: sync("config.get"), all: sync("config.all") },
    cookies: { get: sync("cookies.get"), clear: sync("cookies.clear") },
    crypto: {
      hash: sync("crypto.hash"), hmac: sync("crypto.hmac"), encrypt: sync("crypto.encrypt"),
      decrypt: sync("crypto.decrypt"), convert: sync("crypto.convert"), randomBytes: sync("crypto.randomBytes"),
      uuid: sync("crypto.uuid")
    },
    html: { select: sync("html.select") },
    plugins: { call: (alias, call, arg) => callAsync("plugins.call", [String(alias), String(call), arg === undefined ? null : arg]) },
    browser: {
      captureAll: true,
      capture: (url, options) => callAsync("browser.capture", [String(url), options || {}]),
      page: (url, options) => callAsync("browser.page", [String(url), options || {}])
    },
    secret: sync("secret"),
    shared: (function () {
      const m = new Map();
      return { get: (k) => m.get(k), set: (k, v) => { m.set(k, v); return true; }, seed: (o) => { for (const k of Object.keys(o || {})) m.set(k, o[k]); } };
    })(),
    seed: function () {},
    jobOn: function () { return false; }
  };
  g.kino = kino;

  // ---------------------------------------------------------------- carga de modulos ES
  g.__ns = {};

  /** Convierte un modulo ES empaquetado (export { a, b as c }) a un script que llena __ns. */
  g.__transformModule = function (src) {
    const names = [];
    let code = String(src);
    if (/^\s*import\s[^(]/m.test(code)) throw kino.error("bad_plugin", "El plugin usa import: debe venir empaquetado en un solo archivo.");
    code = code.replace(/\bexport\s*\{([^}]*)\}\s*(?:from\s*(['"])[^'"]*\2)?\s*;?/g, function (m, list) {
      const parts = list.split(",").map((s) => s.trim()).filter(Boolean).map((s) => {
        const mm = /^([\w$]+)(?:\s+as\s+([\w$]+))?$/.exec(s);
        return mm ? (mm[2] || mm[1]) + ": " + mm[1] : null;
      }).filter(Boolean);
      return "Object.assign(__ns, {" + parts.join(", ") + "});";
    });
    code = code.replace(/\bexport\s+default\s+/g, "__ns.default = ");
    code = code.replace(/\bexport\s+((?:async\s+)?function\s*\*?\s*([\w$]+)|(?:const|let|var)\s+([\w$]+)|class\s+([\w$]+))/g, function (m, decl, fn, v, c) {
      names.push(fn || v || c);
      return decl;
    });
    if (names.length) code += "\n;Object.assign(__ns, {" + names.map((n) => n + ": " + n).join(", ") + "});";
    return code;
  };

  g.__loadPlugin = function (src) {
    (0, eval)(g.__transformModule(src));
    return Object.keys(g.__ns).filter((k) => typeof g.__ns[k] === "function");
  };

  /** Invoca un export (asincrono). Responde por __done(id, ok, json). */
  g.__call = function (name, argsJson, id) {
    let p;
    try {
      const fn = g.__ns[name];
      if (typeof fn !== "function") throw kino.error("not_supported", "El plugin no exporta " + name);
      p = Promise.resolve(fn.apply(null, JSON.parse(argsJson)));
    } catch (e) { p = Promise.reject(e); }
    p.then(
      (v) => { let j; try { j = v === undefined ? "null" : JSON.stringify(v); } catch (e) { return g.__done(id, false, safeJson({ code: "bad_answer", message: String(e) })); } g.__done(id, true, j); },
      (e) => g.__done(id, false, safeJson({ code: (e && e.code) || "failed", message: String((e && e.message) || e), host: e && e.host, status: e && e.status }))
    );
  };
})(globalThis);
