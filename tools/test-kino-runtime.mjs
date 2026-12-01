// Prueba del prelude de Kino (KinoTV/Resources/kino-prelude.js) en un contexto aislado de Node,
// sin URL / TextEncoder / atob / setTimeout nativos: igual de "pelado" que JavaScriptCore.
// Uso: node tools/test-kino-runtime.mjs <plugin.js> [resolver.js]
import vm from "node:vm";
import fs from "node:fs";
import crypto from "node:crypto";

const [,, gnulaPath, resolverPath] = process.argv;
const prelude = fs.readFileSync(new URL("../KinoTV/Resources/kino-prelude.js", import.meta.url), "utf8");
let failures = 0;
const ok = (c, msg) => { if (!c) { failures++; console.log("  FALLA:", msg); } };

const contexts = new Map();          // alias de puerta -> contexto
const doneWaiters = new Map();       // id -> {res, rej}
let doneSeq = 1_000_000;

function makeCtx(name, { fetchMock, provides } = {}) {
  const storage = new Map();
  const logs = [];
  const ctx = vm.createContext({});
  ctx.__initJson = JSON.stringify({ lang: "es" });
  ctx.__nativeSync = (n, json) => {
    const a = JSON.parse(json);
    try {
      switch (n) {
        case "log": logs.push(a[0]); return JSON.stringify({ ok: true, v: null });
        case "storage.get": return JSON.stringify({ ok: true, v: storage.has(a[0]) ? storage.get(a[0]) : null });
        case "storage.set": storage.set(a[0], a[1]); return JSON.stringify({ ok: true, v: null });
        case "storage.remove": storage.delete(a[0]); return JSON.stringify({ ok: true, v: null });
        case "storage.keys": return JSON.stringify({ ok: true, v: [...storage.keys()] });
        case "config.get": return JSON.stringify({ ok: true, v: a[0] === "preferredLang" ? "latino" : null });
        case "config.all": return JSON.stringify({ ok: true, v: { preferredLang: "latino" } });
        case "crypto.hash": return JSON.stringify({ ok: true, v: crypto.createHash(a[0]).update(a[1]).digest("hex") });
        default: return JSON.stringify({ ok: false, e: { code: "not_supported", message: n } });
      }
    } catch (e) { return JSON.stringify({ ok: false, e: { code: "failed", message: String(e) } }); }
  };
  ctx.__nativeAsync = (n, json, id) => {
    const a = JSON.parse(json);
    setImmediate(async () => {
      const settle = (okv, v) => ctx.__settle(id, okv, JSON.stringify(v ?? null));
      try {
        if (n === "fetch") {
          const r = fetchMock ? await fetchMock(a[0], a[1]) : { ok: false, status: 599, url: a[0], headers: {}, text: "" };
          settle(true, r);
        } else if (n === "plugins.call") {
          const target = contexts.get(a[0]);
          if (!target) return settle(false, { code: "not_found", message: "sin plugin para la puerta " + a[0] });
          const v = await invoke(target, `proto_${a[0]}_${a[1]}`, [a[2]]);
          settle(true, v);
        } else settle(false, { code: "not_supported", message: n });
      } catch (e) { settle(false, { code: e.code || "failed", message: String(e.message || e) }); }
    });
  };
  ctx.__timer = (id, ms) => setTimeout(() => ctx.__fire(id), ms);
  ctx.__done = (id, okv, json) => { const w = doneWaiters.get(id); if (w) { doneWaiters.delete(id); okv ? w.res(JSON.parse(json)) : w.rej(Object.assign(new Error(JSON.parse(json).message), JSON.parse(json))); } };
  vm.runInContext(prelude, ctx);
  ctx.__logs = logs;
  ctx.__name = name;
  return ctx;
}

function invoke(ctx, fn, args) {
  const id = ++doneSeq;
  return new Promise((res, rej) => {
    doneWaiters.set(id, { res, rej });
    ctx.__call(fn, JSON.stringify(args), id);
    setTimeout(() => { if (doneWaiters.delete(id)) rej(new Error("timeout " + fn)); }, 8000);
  });
}

// ------------------------------------------------------------------ 1. polyfills vs Node
console.log("1) Polyfills");
const bare = makeCtx("bare");
const run = (code) => vm.runInContext(code, bare);
ok(run("typeof URL") === "function" && run("typeof TextDecoder") === "function" && run("typeof atob") === "function", "faltan globales");
const urlCases = [
  ["https://Example.com:443/a/b/../c?x=1&y=2#frag"], ["http://host:8080/p"], ["../e?z=1", "https://a.b/c/d"],
  ["/abs/path", "https://site.tv/dir/page.html"], ["rel.m3u8", "https://cdn.x/v/index.m3u8?t=1"],
  ["//cdn.y/seg.ts", "https://site.tv/a"], ["?q=2", "https://s.tv/p/q?old=1"], ["#h", "https://s.tv/p"],
  ["https://u:p@h.com/x"], ["https://voe.sx/e/abc123?a=b+c&d=%C3%B1"], ["../../x", "https://a.tv/1/2/3/4"],
];
for (const [i, b] of urlCases) {
  const mine = run(`(()=>{const u=new URL(${JSON.stringify(i)}${b ? "," + JSON.stringify(b) : ""});return [u.href,u.origin,u.hostname,u.host,u.pathname,u.search,u.hash,u.protocol].join("|")})()`);
  const n = new URL(i, b);
  const ref = [n.href, n.origin, n.hostname, n.host, n.pathname, n.search, n.hash, n.protocol].join("|");
  ok(mine === ref, `URL(${i}, ${b}) -> ${mine}  (esperado ${ref})`);
}
ok(run(`new URL("https://a.tv/p?x=1&y=2").searchParams.get("y")`) === "2", "searchParams.get");
ok(run(`(()=>{const u=new URL("https://a.tv/p?x=1");u.searchParams.set("z","a b");return u.href})()`) === "https://a.tv/p?x=1&z=a+b", "searchParams.set refleja en href");
ok(run(`(()=>{try{new URL("no es url")}catch(e){return e instanceof TypeError}})()`) === true, "URL invalida lanza TypeError");
for (const s of ["hola", "ñandú 🎬 日本語", "", "a\u0000b"]) {
  const mine = run(`Array.from(new TextEncoder().encode(${JSON.stringify(s)})).join(",")`);
  ok(mine === [...Buffer.from(s, "utf8")].join(","), "TextEncoder " + s);
  ok(run(`new TextDecoder("utf-8").decode(new TextEncoder().encode(${JSON.stringify(s)}))`) === s, "roundtrip UTF-8 " + s);
}
for (const s of ["", "f", "fo", "foo", "foob", "fooba", "foobar"]) {
  ok(run(`btoa(${JSON.stringify(s)})`) === Buffer.from(s, "latin1").toString("base64"), "btoa " + s);
  ok(run(`atob(${JSON.stringify(Buffer.from(s).toString("base64"))})`) === s, "atob " + s);
}
ok(run(`new URLSearchParams({a:"1",b:"x y"}).toString()`) === "a=1&b=x+y", "URLSearchParams.toString");
ok(run(`kino.error("timeout","x") instanceof Error && kino.error("timeout","x").code === "timeout"`) === true, "kino.error");
await new Promise((r) => { vm.runInContext(`globalThis.__t0 = Date.now(); setTimeout(() => { globalThis.__t1 = Date.now(); }, 30)`, bare); setTimeout(r, 80); });
ok(bare.__t1 - bare.__t0 >= 25, "setTimeout dispara");
console.log("   hecho");

// ------------------------------------------------------------------ 2. transformacion de modulos
console.log("2) Cargador de modulos");
const t = makeCtx("t");
const names = vm.runInContext(`__loadPlugin("function a(){return 1} const b = async()=>2; export { a, b as bee };")`, t);
ok(JSON.stringify(names.sort()) === JSON.stringify(["a", "bee"]), "export { a, b as bee } -> " + names);
const t2 = makeCtx("t2");
ok(vm.runInContext(`__loadPlugin("export async function x(){return 1}; export const y = () => 2; export default function(){}")`, t2).sort().join() === "default,x,y", "export function/const/default");
let threw = false; try { vm.runInContext(`__loadPlugin('import a from "x";\\nexport {a}')`, makeCtx("t3")); } catch (e) { threw = e.code === "bad_plugin"; }
ok(threw, "import se rechaza con bad_plugin");
console.log("   hecho");

// ------------------------------------------------------------------ 3. plugins reales
if (resolverPath) {
  console.log("3) Plugin resolutor real");
  const rc = makeCtx("resolver", { fetchMock: async (u) => ({ ok: false, status: 599, url: u, headers: {}, text: "" }) });
  const ex = vm.runInContext(`__loadPlugin(${JSON.stringify(fs.readFileSync(resolverPath, "utf8"))})`, rc);
  console.log("   exports:", ex.join(", "));
  ok(ex.includes("proto_resolver_rank") && ex.includes("proto_resolver_normalizeHost") && ex.includes("resolve"), "exports del resolutor");
  contexts.set("resolver", rc);
  const nh = await invoke(rc, "proto_resolver_normalizeHost", [{ url: "https://voe.sx/e/abc123" }]);
  console.log("   normalizeHost ->", JSON.stringify(nh).slice(0, 200));
  const rk = await invoke(rc, "proto_resolver_rank", [{ urls: ["https://voe.sx/e/1", "https://streamtape.com/e/2", "https://filemoon.sx/e/3", "https://buzzheavier.com/x"] }]);
  console.log("   rank ->", JSON.stringify(rk).slice(0, 260));
  ok(rk && typeof rk === "object", "rank devuelve objeto");
}

if (gnulaPath) {
  console.log("4) Plugin GnulaHD real");
  const requested = [];
  const gc = makeCtx("gnula", { fetchMock: async (u) => { requested.push(u); return { ok: true, status: 200, url: u, headers: { "content-type": "text/html" }, text: "<html><body><h1>vacío</h1></body></html>" }; } });
  const ex = vm.runInContext(`__loadPlugin(${JSON.stringify(fs.readFileSync(gnulaPath, "utf8"))})`, gc);
  console.log("   exports:", ex.join(", "));
  for (const n of ["search", "home", "browse", "episodes", "resolve", "screen", "categories"]) ok(ex.includes(n), "export " + n);
  const cats = await invoke(gc, "categories", [null]);
  ok(Array.isArray(cats) && cats.length >= 5, "categories devuelve lista");
  console.log("   categories ->", cats.length, "tiles; primera:", JSON.stringify(cats[0]));
  // llamada cruzada: GnulaHD -> resolver (kino.plugins.call)
  if (contexts.has("resolver")) {
    const cross = await invoke(gc, "__crossTest", []).catch((e) => e);
    // __crossTest no existe: probamos la ruta real evaluando kino.plugins.call en el contexto de GnulaHD
    vm.runInContext(`globalThis.__xp = kino.plugins.call("resolver","rank",{urls:["https://voe.sx/e/1","https://x.tv/y"]}).then(v=>{globalThis.__xr=v},e=>{globalThis.__xe=e.code})`, gc);
    await new Promise((r) => setTimeout(r, 400));
    ok(gc.__xr !== undefined, "kino.plugins.call('resolver','rank') responde: " + (gc.__xe || ""));
    console.log("   plugins.call -> ", JSON.stringify(gc.__xr).slice(0, 150));
  }
  for (const [fn, args] of [["home", []], ["search", [{ q: "matrix", type: "any", year: 0, season: 0, episode: 0, tmdbId: 0, originalTitle: "", altTitles: [], cursor: null }]]]) {
    const r = await invoke(gc, fn, args).catch((e) => ({ __error: e.code + ": " + e.message }));
    console.log(`   ${fn}() con red simulada vacía ->`, JSON.stringify(r).slice(0, 160), "| peticiones:", requested.length, requested[0] || "");
  }
}

console.log(failures === 0 ? "\nTODO OK" : `\n${failures} FALLO(S)`);
process.exit(failures ? 1 : 0);
