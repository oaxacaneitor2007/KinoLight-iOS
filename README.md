# Kino TV — iOS (SwiftUI)

Port nativo de la app Android `com.arkiv.player.light` (Kino TV 0.9.64): reproductor que consume
addons de Stremio. Fuente de plugins: GitHub -> archive.org -> jsDelivr -> catalogo incluido
(`KinoTV/Resources/plugin-catalog-seed.json`), con cache de 6 h. No existe comprobacion ni aviso de
actualizacion de la app.

## Que es codigo generado y que requiere macOS
| Parte | Donde se hace |
|---|---|
| Codigo Swift/SwiftUI, `project.yml`, recursos, workflow | Ya generado en este zip (cualquier SO) |
| `xcodegen generate` -> `KinoTV.xcodeproj` | macOS (lo hace el workflow) |
| Compilar Swift, enlazar, `.app` | macOS + Xcode (runner `macos-14` de GitHub) |
| Empaquetar `.ipa` (carpeta `Payload/` + zip) | El workflow |
| Firma | NO incluida: el `.ipa` sale sin firmar |

## Estructura
```
KinoTV-iOS/
├── project.yml                      # XcodeGen (bundle id, iOS 16, Info.plist)
├── .gitignore
├── README.md
├── .github/workflows/build-ipa.yml  # CI: genera proyecto, compila, empaqueta IPA
└── KinoTV/
    ├── App/KinoTVApp.swift
    ├── Core/    Models, Http, PluginStore, Stremio, ContinueStore, Subtitles
    ├── Views/   RootView, MainTabs, HomeView, LiveView, SearchView, SettingsView, DetailView, StreamsView, PluginsView, PlayerModel, PlayerScreen, PosterCard
    └── Resources/ plugin-catalog-seed.json, Assets.xcassets (AppIcon 1024)
```

## Plugins (agregar fuentes)
El catalogo incluido solo trae addons de catalogo/subtitulos, **ninguno da fuentes de reproduccion**. Para
poder ver peliculas y series hay que agregar al menos un addon de Stremio que devuelva enlaces directos.

- Home -> icono de rompecabezas (arriba a la izquierda) -> **Agregar plugin**.
- Acepta `https://…/manifest.json`, `stremio://…`, o la direccion sin esquema (se completa sola; tambien
  quita `/configure`). Se pueden pegar varias, una por linea.
- Cada plugin se valida al agregarlo (descarga el manifest) y muestra sus capacidades
  (Fuentes / Catalogos / Info / Subtitulos). Se pueden activar/desactivar, borrar (deslizar) y actualizar.
  Los incluidos tambien se pueden desactivar.
- Los plugins del usuario se guardan en `UserDefaults` junto a su manifest: funcionan sin red y no
  retrasan el arranque (se refrescan en segundo plano).
- Enlaces: la app registra los esquemas `stremio://` y `kinotv://`; tocar un enlace de instalacion abre
  "Agregar plugin" con la direccion ya escrita (`kinotv://add?url=<manifest>` tambien funciona).
- Si no hay fuentes, la pantalla de fuentes explica por que: sin plugins, plugins sin respuesta,
  o solo torrents (no reproducibles en iOS; hace falta un addon con debrid que entregue enlaces directos).
- Los addons agregados por el usuario no se filtran por `adult` / `configurationRequired`.

## Novedades v1.1
- **Pestanas:** Inicio, En vivo, Buscar y Ajustes.
- **Plugins precargados:** `KinoTV/Resources/preloaded-plugins.txt` (uno por linea). Se instalan solo en el primer
  arranque; si borras uno no vuelve (Ajustes -> "Restaurar plugins precargados" los repone). **Si el repo es
  publico, cualquier token dentro de una URL queda expuesto**: quitalo del .txt y agregalo desde la app.
- **Reproductor:** controles propios que se ocultan solos a los 4 s de reproducir (tocar la pantalla los muestra);
  barra de tiempo, +-10 s, AirPlay y hoja de opciones (subtitulos, audio, reproductor, fuentes).
  - Motores: AVPlayer (nativo) y **VLC** (VLCKit 3.6.0 por SPM: `tylerjonesio/vlckit-spm`). En modo Automatico
    usa AVPlayer para HLS/MP4 y VLC para MKV/AVI/WebM/TS y directos raros; si uno falla prueba el otro y luego
    la siguiente fuente.
  - **Espanol por defecto:** elige la pista de audio en espanol si existe y activa subtitulos en espanol cuando
    el audio no lo es (configurable en Ajustes). Las fuentes "latino/espanol/castellano/dual" suben en la lista.
- **En vivo:** canales y radio de los plugins (catalogos tv/channel/radio) + listas M3U propias (IPTV),
  favoritos (mantener presionado), busqueda y filtro por grupo.
- **Build:** el workflow compila con VLC y, si falla, reintenta con `project-novlc.yml` (IPA sin VLC, solo
  reproductor nativo). El nombre del artefacto indica la variante (`con-vlc` / `sin-vlc`). Si cambias
  `project.yml`, replica el cambio en `project-novlc.yml`.
- VLCKit es LGPL: si distribuyes la app, hay que cumplir esa licencia.

## Novedades v1.2 — plugins de Kino, WebKit y titulos
- **Plugins de Kino** (JavaScript de `kino-plugin.json` + `plugin.js`): se instalan pegando `usuario/repo`
  (p. ej. `JuanDEVYT/GnulaHD_plugin`), `usuario/repo@rama`, el enlace de GitHub o un enlace corto (share.google, bit.ly...).
  La app descarga el manifest y el codigo, comprueba que cargan y muestra un resumen de permisos (dominios, navegador
  oculto) antes de instalar. Los plugins que el manifest recomienda (p. ej. `xuper-plugin/kino-plugin-kino-resolver`)
  se ofrecen automaticamente. Se pueden activar, desactivar, actualizar, borrar y configurar (los `settings` del
  manifest generan la pantalla de ajustes).
- **Motor:** JavaScriptCore (incluido en iOS, sin dependencias). `Resources/kino-prelude.js` aporta lo que JavaScriptCore
  no trae (`URL`, `URLSearchParams`, `TextEncoder/Decoder`, `atob/btoa`, timers) y el objeto `kino`: `fetch` (con lista de
  dominios, cookies por plugin y control de redirecciones), `storage`, `config`, `cookies`, `crypto` (hash, HMAC, AES
  CBC/ECB/GCM), `plugins.call` (llamadas entre plugins: `proto_<puerta>_<llamada>`), `browser.capture/page`.
  No disponible todavia: `kino.html.select`, `kino.meta`, `kino.secret`, pantallas `screen`, biblioteca/sync/DRM.
- **WebKit:** `browser.capture` y `browser.page` usan un `WKWebView` oculto y no persistente que intercepta
  fetch/XHR/`<video>` en todos los iframes, simula el "play" y devuelve las URL de video con Referer y User-Agent.
- **Integracion:** filas de Inicio y resultados de Buscar de los plugins de Kino; sus episodios y enlaces usan el mismo
  reproductor. Para titulos de Cinemeta/TMDB, los plugins de Kino con `search`+`resolve` se consultan en paralelo a
  Stremio buscando el titulo (en espanol e ingles) y eligiendo la mejor coincidencia.
- **Titulos (arreglo del portugues):** la lista de resultados sale de una fuente de metadatos (TMDB en espanol con tu
  clave gratuita, Cinemeta en ingles), los resultados de otros plugins se unen por su ID de IMDb y su titulo se
  sustituye por el del idioma elegido (Ajustes -> Titulos). El detalle usa Cinemeta + TMDB.
- **Pruebas:** `node tools/test-kino-runtime.mjs plugin.js [resolver.js]` ejecuta el prelude en un contexto de Node
  sin globales del navegador (igual de "pelado" que JavaScriptCore), compara los polyfills con los de Node y carga los
  plugins reales. No sustituye a compilar en Xcode.

## Cambiar bundle ID / nombre
En `project.yml`: `PRODUCT_BUNDLE_IDENTIFIER` (hoy `com.example.kinotv`) y `CFBundleDisplayName`.

## Instalar el .ipa sin firmar
Un IPA sin firmar no se instala directo. Firmalo al instalar con AltStore, Sideloadly o similar
(Apple ID gratis: caduca a los 7 dias), o firmalo con tu certificado de desarrollador.

## Lo que se elimino a proposito (no existe en iOS o no aplica)
Cast/DLNA, servicios en primer plano, instalacion de paquetes/APK, camara/QR, Sentry/telemetria,
notificaciones, descargas, UpdateWorker (actualizacion de la app), Room/WorkManager, perfiles.

## Limites conocidos
- Solo addons de Stremio. Los plugins `repo` de Kino (JavaScript en QuickJS) no se portan.
- Los `.mkv` de debrid se reproducen con VLC (si la variante compilada lo incluye).
- Solo enlaces directos HTTP(S); sin torrents (`infoHash`).
- AVPlayer reproduce HLS/MP4/MOV/audio; MKV/AVI/WebM suelen fallar (van al final y hay cambio automatico de fuente).
- Addons marcados `adult` o que requieren configuracion se omiten.
- Subtitulos externos (SRT/VTT, espanol e ingles) se dibujan como capa propia.
- El codigo NO se compilo antes de entregarlo (no habia Xcode): el primer run del workflow puede
  arrojar errores de compilacion que hay que corregir con el log (`build-log` en Artifacts).
