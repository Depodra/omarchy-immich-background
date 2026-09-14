import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import "Model.js" as Model
import "Engine.js" as Engine
import "Link.js" as Link
import "Scheduler.js" as Scheduler

// The background engine. It owns the wallpaper layer on every screen
// (standing in for Omarchy's own `omarchy.background` service and honouring
// the same `background` IPC contract, so theme switching keeps working), the
// pool of candidate photos, the rotation timer, and the on-disk cache.
//
// Which photo goes where, and what to download next, is decided by
// Engine.js, a pure reducer: this file feeds it events (settings, pool,
// screens, fetch results, gates) and executes the commands it returns
// (fetch, display, persist, prune, removeFile). Whether the server is
// usable, and what to say when it is not, is the `link` value from
// Link.js, moved through its transitions from ImmichClient results.
// Everything with a side effect lives here; everything with a decision
// lives there.
//
// When the next change is due is Scheduler.js's decision; the rotation
// Timer, the visibility probe and the wake detectors only send it events.
// The only periodic work is that Timer, a once-a-minute clock check that
// notices a resume from sleep, and a metered-network poll while rotating.
// Battery state comes from UPower events.
Item {
  id: root

  visible: false
  width: 0
  height: 0

  // Injected by the shell. No `required` properties: an unknown one would
  // make the whole plugin fail to instantiate.
  property var shell: null
  property var manifest: null
  property var pluginRegistry: null
  property var barWidgetRegistry: null

  readonly property string pluginId: Model.PLUGIN_ID
  // Our own install directory, taken from this component's URL. The shell
  // stops handing third-party plugins `manifest.__sourceDir` from 4.0.3 on,
  // and the URL is what the shell itself loaded us from, so it is the one
  // place the scripts are guaranteed to sit next to.
  readonly property string pluginDir: {
    var url = String(Qt.resolvedUrl("."))
    if (url.indexOf("file://") !== 0) return ""
    return decodeURIComponent(url.slice("file://".length)).replace(/\/$/, "")
  }
  readonly property string home: Quickshell.env("HOME")
  readonly property string stateDir: home + "/.local/state/immich-background"
  readonly property string cacheDir: home + "/.cache/immich-background"
  readonly property string settingsPath: stateDir + "/settings.json"
  readonly property string statePath: stateDir + "/state.json"
  readonly property string poolPath: stateDir + "/pool.json"
  readonly property string currentBackgroundLink: home + "/.local/state/omarchy/current/background"
  readonly property string uiPath: stateDir + "/ui.json"
  readonly property string immichScript: pluginDir + "/scripts/immich.sh"
  readonly property string secretScript: pluginDir + "/scripts/secret.sh"
  readonly property string stateScript: pluginDir + "/scripts/state.py"
  // Byte caps on the plugin's own files, enforced by state.py on the
  // descriptor it reads and again by the collector that receives the bytes.
  readonly property var limits: Model.LIMITS

  // ------------------------------------------------------------ settings

  property var settings: Model.normalize({})
  readonly property var scriptEnv: ({
    IMMICH_BG_INSECURE: settings.insecureTls ? "1" : "0",
    IMMICH_BG_CACERT: settings.caCertPath
  })

  // Every script call goes through here; see ImmichClient.qml for the
  // result shape and lane rules.
  ImmichClient {
    id: client
    scriptPath: root.immichScript
    secretPath: root.secretScript
    statePath: root.stateScript
    serverUrl: root.settings.serverUrl
    env: root.scriptEnv
    onKeyMissing: root.link = Link.keyLost(root.link)
  }

  // Output of a local helper (hyprctl, busctl, ls, readlink): a few bytes,
  // read once the stream ends. Past `cap` the process is killed and value()
  // is "", so nothing over the cap is ever parsed — the rule ImmichClient
  // applies to the scripts, applied to these too.
  component Bounded: StdioCollector {
    property var proc: null
    property int cap: 65536
    waitForEnd: false
    onDataChanged: if (data.byteLength > cap && proc && proc.running) proc.running = false
    function value() { return data.byteLength > cap ? "" : String(text || "") }
  }

  // The plugin's own files are only ever read and written through state.py
  // (see ImmichClient.readFile/writeFile): the directory and the file are
  // checked on the descriptors then used — ours, private, a regular file,
  // never a symlink, at most `limits.*Bytes` — and a write lands as an
  // O_EXCL temp file renamed over the name, so a symlink planted at the
  // destination is replaced, not written through. This FileView never loads
  // settings.json (preload off); it only watches the path so an edit made
  // by hand is picked up. state.py's payload goes on stdin, so a settings
  // document holding a shared link's key never appears on a command line.
  FileView {
    id: settingsWatch
    path: root.settingsPath
    preload: false
    watchChanges: true
    printErrors: false
    onFileChanged: root.loadSettings()
  }

  // One checked read. `cb` gets the parsed document, or null when the file
  // is missing, refused or not JSON; a refusal is reported in the panel.
  function readStateFile(path, maxBytes, label, cb) {
    client.readFile(path, maxBytes, function(r) {
      if (!r.ok && r.reason !== "missing") root.fail("Could not read " + label + ": " + Model.plain(r.stderr, limits.text))
      cb(r.ok ? Model.parseJson(r.text) : null)
    })
  }

  function writeStateFile(path, maxBytes, label, value) {
    client.writeFile(path, maxBytes, JSON.stringify(value) + "\n", function(r) {
      if (!r.ok) root.fail("Could not write " + label + ": " + Model.plain(r.stderr, limits.text))
    })
  }

  function loadSettings() {
    readStateFile(settingsPath, limits.settingsBytes, "settings.json", function(parsed) {
      root.applySettings(parsed || {})
    })
  }

  function applySettings(raw) {
    var next = Model.normalize(raw)
    if (JSON.stringify(next) === JSON.stringify(settings)) return
    settings = next
    dispatch({ type: "settingsChanged", settings: next })
    ensureReady()
  }

  function saveSettings(patch) {
    var merged = ({})
    for (var k in settings) merged[k] = settings[k]
    for (var p in patch) merged[p] = patch[p]
    var next = Model.normalize(merged)
    writeStateFile(settingsPath, limits.settingsBytes, "settings.json", next)
    applySettings(next)
  }

  // ------------------------------------------------------------ engine

  property var engine: Engine.initial()
  readonly property int excludedCount: engine.excluded.length

  function dispatch(event) {
    var r = Engine.step(engine, event)
    engine = r.state
    for (var i = 0; i < r.commands.length; i++) execute(r.commands[i])
  }

  function execute(c) {
    switch (c.type) {
      case "fetch":
        client.fetch(c.id, settings.quality, cacheDir, c.share, function(r) { root.fetchDone(c, r) })
        break
      case "display":
        display(c)
        break
      case "persist":
        writeStateFile(statePath, limits.stateBytes, "state.json", { history: c.history, excluded: c.excluded })
        break
      case "prune":
        client.prune(cacheDir, c.keep, function() { root.refreshCachedFiles() })
        break
      case "removeFile":
        // Only ever our own downloads: a file directly in the cache, named
        // for an asset. An external wallpaper that fails to decode is
        // reported, never deleted.
        if (Model.cachedAssetId(c.path, cacheDir) !== "") Util.execArgv(["rm", "-f", c.path])
        break
    }
  }

  function loadState() {
    readStateFile(statePath, limits.stateBytes, "state.json", function(parsed) {
      var s = parsed || {}
      root.dispatch({ type: "stateLoaded", history: s.history, excluded: s.excluded })
    })
  }

  // ------------------------------------------------------------ status

  // The server link as one value (see Link.js): phase, outage start,
  // failure count and the connection error to show. Every "can we use the
  // server, and why not" question reads `gate`, derived from it.
  property var link: Link.initial()
  readonly property bool hasApiKey: Link.hasKey(link)
  readonly property bool keyChecked: Link.keyChecked(link)
  readonly property bool hasServer: hasApiKey && settings.serverUrl !== ""
  property string serverVersion: ""
  property string accountName: ""
  property var albums: []
  property bool albumsLoaded: false
  property var people: []
  property bool peopleLoaded: false
  property var tags: []
  property bool tagsLoaded: false
  // From `immich.sh permissions`: {id: true|false|null}, or null until run.
  property var permissions: null
  property bool permissionsChecking: false

  property var pool: null
  readonly property int poolSize: pool && Model.isArray(pool.assets) ? pool.assets.length : 0
  property bool poolLoaded: false
  property double lastPoolAttempt: 0

  property bool paused: false
  property string lastError: ""
  property double nextChangeAt: 0
  property bool metered: false
  property bool indexing: false

  readonly property bool onBattery: UPower.onBattery
  readonly property bool kenBurnsActive: settings.kenBurns && !onBattery
  readonly property bool busy: client.busy

  // What the plugin may do right now: { ready, rotate, intervalMs,
  // download, cacheOnly }. One derivation for the timer, the Engine's
  // download gate, the status line and the panel.
  readonly property var poolState: ({ size: poolSize, loaded: poolLoaded, indexing: indexing })
  readonly property var power: ({ onBattery: onBattery })
  readonly property var network: ({ metered: metered })
  readonly property var gates: Link.gates(link, settings, power, network, paused, poolState)
  readonly property bool ready: gates.ready
  readonly property bool rotating: gates.rotate
  readonly property int tickMs: gates.intervalMs
  readonly property bool active: ready && !paused && poolSize > 0
  readonly property string statusText: Link.statusText(link, settings, power, network, paused, poolState, { now: clockNow, nextChangeAt: nextChangeAt })
  readonly property bool downloadGate: gates.download
  readonly property bool cacheOnly: gates.cacheOnly
  onDownloadGateChanged: syncGates()
  onCacheOnlyChanged: syncGates()
  function syncGates() { dispatch({ type: "gates", download: downloadGate, cacheOnly: cacheOnly }) }

  // Notification daemons may render markup; photo names and places come
  // from the server, so strip anything that could be read as a tag, and
  // keep it to one line's worth.
  function notify(message) {
    Util.execArgv(["omarchy-notification-send", Model.clip(message, 200).replace(/[<>&]/g, " "), "-t", "3000"])
  }

  function fail(message) {
    lastError = String(message || "").trim()
    if (lastError !== "") console.warn("immich-background: " + lastError)
  }

  // A server outage: counted for backoff, retried by retryTimer. `detail`
  // is the connection error to show in the Server section, if any.
  function serverFailed(message, detail) {
    link = Link.failed(link, "server", Model.formatClock(new Date()), detail || "")
    fail(message)
    retryTimer.interval = Model.backoffMs(link.failures)
    retryTimer.restart()
  }

  // Any successful server call: check, pool build or download.
  function serverOk() {
    lastError = ""
    link = Link.ok(link)
    retryTimer.stop()
  }

  // Retries the whole pipeline after a failure, with exponential backoff.
  Timer {
    id: retryTimer
    interval: 30000
    onTriggered: {
      if (!root.ready) return
      if (root.link.detail !== "" && root.serverUsable()) root.checkConnection()
      else if (Model.poolStale(root.pool, root.settings, Date.now() / 1000)) root.refreshPool(true)
      else root.dispatch({ type: "pump" })
    }
  }

  // ------------------------------------------------------------ api key

  function refreshKeyState() {
    if (pluginDir === "") return
    client.hasKey(function(r) {
      root.link = r.ok ? Link.keyFound(root.link) : Link.keyLost(root.link)
      root.ensureReady()
    })
  }

  // Stores the key (on the script's stdin, never argv or the environment)
  // then verifies the server with it. `url` is saved at the same time so
  // one click does both.
  function connect(url, key) {
    var cleanUrl = String(url || "").trim().replace(/\/+$/, "")
    var cleanKey = String(key || "").trim()
    if (cleanUrl === "") { link = Link.note(link, "Enter the server URL"); return }
    link = Link.note(link, "")
    if (cleanUrl !== settings.serverUrl) saveSettings({ serverUrl: cleanUrl })
    if (cleanKey !== "") {
      client.storeKey(cleanKey, function(r) {
        if (!r.ok) { root.link = Link.note(root.link, "Could not store the API key"); return }
        root.link = Link.checking(root.link)
        root.checkConnection()
      })
    } else if (hasApiKey) {
      checkConnection()
    } else {
      link = Link.note(link, "Enter an API key")
    }
  }

  function forgetKey() {
    client.forgetKey()
    link = Link.keyLost(link)
    albums = []; albumsLoaded = false
    people = []; peopleLoaded = false
    tags = []; tagsLoaded = false
    permissions = null
    serverVersion = ""
    accountName = ""
  }

  // ------------------------------------------------------------ server

  // A function, not a bound property: it is read from change handlers
  // (onReadyChanged) that can run before sibling bindings have caught up
  // with the link, and a stale false here would skip the connection check.
  function serverUsable() { return settings.serverUrl !== "" && Link.hasKey(link) }

  function checkConnection() {
    if (!serverUsable()) return
    link = Link.checking(link)
    client.check(function(r) {
      var parsed = Model.sanitizeCheck(r.json)
      if (parsed && parsed.ok) {
        root.serverVersion = parsed.version
        root.accountName = parsed.name || parsed.email
        root.serverOk()
        root.loadAlbums()
        root.checkPermissions()
        root.ensureReady()
      } else {
        var message = parsed && parsed.error ? parsed.error : (Model.plain(r.stderr, limits.text) || "Connection failed")
        if (r.reason === "server") serverFailed(message, message)
        else root.link = Link.failed(root.link, r.reason, "", message)
      }
    })
  }

  // Seven cheap requests that tell the panel which features the stored key
  // can back. Runs after every successful connection check and on demand.
  function checkPermissions() {
    if (!serverUsable()) return
    permissionsChecking = true
    client.permissions(function(r) {
      root.permissionsChecking = false
      var perms = r.ok ? Model.sanitizePermissions(r.json) : null
      if (perms) root.permissions = perms
      else root.fail("Permission check failed: " + (Model.plain(r.stderr, limits.text) || "no answer"))
    })
  }

  function can(permission) { return Model.permitted(permissions, permission) }

  // A list from the server, reduced to known fields and at most `max`
  // items, or null (with lastError set) when the call failed.
  function parseList(r, label, max) {
    if (!r.ok) {
      fail(r.reason === "parse" ? label + " was not valid JSON" : label + " failed: " + Model.plain(r.stderr, limits.text))
      return null
    }
    return Model.sanitizeList(r.json, max)
  }

  function loadAlbums() {
    if (!serverUsable()) return
    client.albums(function(r) {
      var list = root.parseList(r, "Album list", limits.albums)
      if (list) { root.albums = list; root.albumsLoaded = true }
    })
  }

  function loadPeople() {
    if (!serverUsable()) return
    client.people(function(r) {
      var list = root.parseList(r, "People list (needs person.read)", limits.people)
      if (list) { root.people = list; root.peopleLoaded = true }
    })
  }

  function loadTags() {
    if (!serverUsable()) return
    client.tags(function(r) {
      var list = root.parseList(r, "Tag list (needs tag.read)", limits.tags)
      if (list) { root.tags = list; root.tagsLoaded = true }
    })
  }

  // ------------------------------------------------------------ pool

  // pool.json, read through the checked reader and reduced to the asset
  // shape the plugin uses (UUID ids, cut strings, at most limits.assets).
  function loadPool() {
    readStateFile(poolPath, limits.poolBytes, "the photo index", function(parsed) {
      root.pool = Model.sanitizePool(parsed)
      root.poolLoaded = true
      root.ensureReady()
    })
  }

  function refreshPool(force) {
    if (!ready || indexing) return
    var now = Date.now()
    if (!force && now - lastPoolAttempt < 60000) return
    lastPoolAttempt = now
    indexing = true
    client.pool(Model.poolFilters(settings), poolPath, function(r) {
      root.indexing = false
      if (!r.ok) {
        // A rejected key is not a server outage: no backoff retries.
        var why = "Could not index photos: " + Model.plain(r.stderr, limits.text)
        if (r.reason === "server") root.serverFailed(why)
        else root.fail(why)
        return
      }
      root.serverOk()
      root.loadPool()
    })
  }

  // Called whenever an input changes: settings, key, pool. Decides whether
  // the pool needs (re)building and whether a first photo should go up.
  function ensureReady() {
    if (!ready || !poolLoaded || !keyChecked) return
    if (Model.poolStale(pool, settings, Date.now() / 1000)) {
      refreshPool(false)
      return
    }
    dispatch({ type: "poolLoaded", pool: pool })
  }

  // ------------------------------------------------------------ screens

  readonly property var screenNames: {
    var out = []
    var list = Quickshell.screens
    for (var i = 0; i < list.length; i++) out.push(String(list[i].name))
    return out
  }
  onScreenNamesChanged: dispatch({ type: "screensChanged", screens: screenNames })

  // What each target is showing, from the engine: { "*": {path, id} } or one
  // entry per screen.
  readonly property var primaryAssignment: Engine.primaryAssignment(engine)
  readonly property string currentPath: primaryAssignment ? String(primaryAssignment.path) : ""
  readonly property string currentAssetId: primaryAssignment ? String(primaryAssignment.id) : ""
  readonly property var currentAsset: currentAssetId !== "" && pool ? Model.findAsset(pool.assets, currentAssetId) : null
  readonly property string currentCaption: Model.caption(currentAsset, formatDate)

  function formatDate(d) { return Qt.formatDate(d, Qt.DefaultLocaleShortDate) }
  readonly property string currentUrl: Model.photoUrl(settings.serverUrl, currentAsset)

  // What is on screen, one entry per target that holds a pool photo:
  // [{ screen, path, id, asset, caption, name, url }]. `screen` is "" when
  // every screen shows the same photo. The panel draws one card each.
  readonly property var showing: {
    var out = []
    var targets = engine.targets
    for (var i = 0; i < targets.length; i++) {
      var t = targets[i]
      var a = Engine.assignmentFor(engine, t === "*" ? (screenNames[0] || "") : t)
      if (!a || !a.id) continue
      var asset = pool ? Model.findAsset(pool.assets, String(a.id)) : null
      out.push({ screen: t === "*" ? "" : t, path: String(a.path), id: String(a.id), asset: asset,
        caption: Model.caption(asset, formatDate), name: asset ? String(asset.name || "") : "",
        url: Model.photoUrl(settings.serverUrl, asset) })
    }
    // Every screen on the same photo (after a restore, before the first
    // per-screen change) is one card, not one per screen.
    if (out.length > 1 && out.every(function(e) { return e.id === out[0].id })) {
      out[0].screen = ""
      return [out[0]]
    }
    return out
  }

  function assetById(id) { return pool ? Model.findAsset(pool.assets, String(id)) : null }

  function currentIds() { return Engine.currentIds(engine) }

  // The pool asset behind a cached file path, or null for an external
  // background. Wallpaper asks with the path it is actually showing.
  function assetForPath(path) {
    var id = Model.cachedAssetId(path, cacheDir)
    return id !== "" && pool ? Model.findAsset(pool.assets, id) : null
  }

  function showOnTarget(target, path, kind, ms) {
    var list = wallpapers.instances
    for (var i = 0; i < list.length; i++) {
      if (target === "*" || list[i].screenName === target) list[i].show(path, kind, ms)
    }
  }

  // A surface that has just been created (startup, monitor plugged in)
  // asks for whatever its screen should be showing.
  function syncScreen(surface) {
    dispatch({ type: "screenAttached", screen: surface.screenName })
  }

  Variants {
    id: wallpapers
    model: Quickshell.screens
    Wallpaper {
      service: root
      Component.onCompleted: root.syncScreen(this)
    }
  }

  // ------------------------------------------------------------ rotation

  // When the next change happens is Scheduler.js's decision; the timers
  // below only deliver events to schedule(), which arms the one timer
  // from the state it returns and acts on "change" or "check".
  property var sched: Scheduler.initial()
  onRotatingChanged: schedule({ type: "reschedule" })
  onTickMsChanged: schedule({ type: "reschedule" })

  // Built per call, not bound: a change handler such as onRotatingChanged
  // runs before sibling bindings have caught up, so a bound context would
  // still hold the old gate.
  function schedCtx() {
    var g = gates
    return {
      rotate: g.rotate,
      showable: g.ready && poolSize > 0,
      intervalMs: g.intervalMs,
      skipWhenHidden: settings.skipWhenHidden,
      changeOnWake: settings.changeOnWake,
      locked: lockService ? lockService.locked === true : false
    }
  }

  function schedule(event) {
    event.now = Date.now()
    var r = Scheduler.step(sched, event, schedCtx())
    sched = r.state
    nextChangeAt = sched.nextChangeAt
    var dueAt = Scheduler.due(sched)
    if (dueAt > 0) { rotateTimer.interval = Math.max(1000, dueAt - event.now); rotateTimer.restart() }
    else rotateTimer.stop()
    if (r.action === "change") changeNow()
    else if (r.action === "check") visibilityProc.running = true
  }

  Timer {
    id: rotateTimer
    onTriggered: root.schedule({ type: "tick" })
  }

  // Answers the scheduler's "check": is anyone looking at the desktop?
  Process {
    id: visibilityProc
    command: ["bash", "-c",
      'if hyprctl -j monitors 2>/dev/null | jq -e \'any(.[]; .dpmsStatus == false)\' >/dev/null; then echo hidden; ' +
      'elif hyprctl -j activewindow 2>/dev/null | jq -e \'(.fullscreen // 0) != 0 and (.fullscreen // 0) != false\' >/dev/null; then echo hidden; ' +
      'else echo visible; fi']
    stdout: Bounded {
      proc: visibilityProc
      onStreamFinished: root.schedule({ type: "hiddenChecked", hidden: value().trim() === "hidden" })
    }
  }

  // Once a minute: a jump in the clock means the machine slept. The same
  // tick refreshes the countdown in statusText.
  property double clockNow: Date.now()
  property double lastClockTick: Date.now()
  Timer {
    interval: 60000
    repeat: true
    running: true
    onTriggered: {
      var now = Date.now()
      var woke = now - root.lastClockTick > 180000
      root.lastClockTick = now
      root.clockNow = now
      if (woke) root.schedule({ type: "wake", source: "clock" })
    }
  }

  function refreshClock() { clockNow = Date.now() }

  readonly property var lockService: shell && typeof shell.serviceFor === "function" ? shell.serviceFor("omarchy.lock") : null
  property bool wasLocked: false
  Connections {
    target: root.lockService
    ignoreUnknownSignals: true
    function onLockedChanged() {
      var locked = root.lockService.locked === true
      if (root.wasLocked && !locked) root.schedule({ type: "wake", source: "unlock" })
      root.wasLocked = locked
    }
  }

  // The user (panel, IPC, desktop double-click, theme change) asked for
  // the next photo now.
  function showNext() {
    schedule({ type: "manual" })
  }

  function changeNow() {
    if (!ready || poolSize === 0) { ensureReady(); return }
    // A pool past poolRefreshHours is rebuilt in the background; this
    // change still comes from the one on disk. Deferred: changeNow can run
    // from a gates change handler, and refreshPool flips `indexing`, which
    // gates reads.
    if (Model.poolStale(pool, settings, Date.now() / 1000)) Qt.callLater(function() { root.refreshPool(false) })
    dispatch({ type: "showNext" })
  }

  // ------------------------------------------------------------ downloads

  function fetchDone(job, r) {
    // The script prints the file it wrote: it must be directly in the cache
    // and named for the asset that was asked for, or the result is not used.
    var path = r.ok ? String(r.text) : ""
    var placed = Model.cachedAssetId(path, cacheDir) === String(job.id)
    if (!r.ok || !placed) {
      var why = "Download failed: " + (Model.plain(r.stderr, limits.text) || (r.ok ? "unexpected result" : ""))
      // A rejected key is not a server outage: no backoff retries.
      if (r.reason === "server" || r.ok) serverFailed(why)
      else fail(why)
      dispatch({ type: "fetchFailed", id: job.id, reason: r.reason })
      return
    }
    serverOk()
    dispatch({ type: "fetched", id: job.id, path: path })
  }

  // Polled once a minute while rotating so the download gate is current
  // before a change, not discovered in the middle of one.
  Timer {
    interval: 60000
    repeat: true
    running: root.rotating && root.settings.pauseOnMetered
    triggeredOnStart: true
    onTriggered: if (!meteredProc.running) meteredProc.running = true
  }

  // NetworkManager's metered flag: 1 = yes, 3 = guessed yes.
  Process {
    id: meteredProc
    command: ["busctl", "get-property", "org.freedesktop.NetworkManager", "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager", "Metered"]
    stdout: Bounded { proc: meteredProc }
    onExited: function(code) {
      var value = stdout.value().trim().split(/\s+/).pop()
      root.metered = code === 0 && (value === "1" || value === "3")
    }
  }

  // ------------------------------------------------------------ cache

  function refreshCachedFiles() {
    if (!listCacheProc.running) listCacheProc.running = true
  }

  Process {
    id: listCacheProc
    command: ["bash", "-c", 'ls -t "$1"/*.* 2>/dev/null', "_", root.cacheDir]
    stdout: Bounded {
      proc: listCacheProc
      cap: 1048576
      onStreamFinished: {
        var lines = value().split("\n")
        var out = []
        for (var i = 0; i < lines.length; i++) {
          var p = lines[i].trim()
          var id = Model.cachedAssetId(p, root.cacheDir)
          if (id !== "") out.push({ path: p, id: id })
        }
        root.dispatch({ type: "cacheListed", files: out })
      }
    }
  }

  // ------------------------------------------------------------ display

  // Executes a display command: photo = a pool photo with the configured
  // transition, lock-screen link and notification; restore = a surface
  // catching up silently; external = something outside the plugin chose it.
  function display(c) {
    if (c.mode === "restore") { showOnTarget(c.target, c.path, "none", 0); return }
    if (c.mode === "external") { showOnTarget("*", c.path, c.instant ? "none" : settings.transition, settings.transitionMs); return }
    showOnTarget(c.target, c.path, settings.transition, settings.transitionMs)
    if (!c.primary) return
    if (settings.lockScreen === "follow") linkCurrent(c.path)
    if (settings.notifyOnChange) {
      var asset = Model.findAsset(pool ? pool.assets : [], c.id)
      var text = Model.caption(asset, formatDate)
      notify(text ? "Now showing: " + text : "Background changed")
    }
  }

  // Keep Omarchy's notion of "the current background" pointing at what is on
  // screen: the lock screen and theme switcher read this symlink.
  function linkCurrent(path) {
    pointLinkAt(path)
    relinkTimer.restart()
  }

  function pointLinkAt(path) {
    linkProc.command = ["ln", "-nsf", path, currentBackgroundLink]
    linkProc.running = true
  }

  Process { id: linkProc }

  // omarchy-theme-set re-points the symlink at the theme wallpaper right
  // after its IPC call; re-assert ours once that has settled.
  Timer {
    id: relinkTimer
    interval: 2500
    onTriggered: if (root.settings.lockScreen === "follow" && root.currentAssetId !== "" && root.currentPath !== "") root.pointLinkAt(root.currentPath)
  }

  function reportImageError(path) {
    fail("Could not decode " + Model.fileName(path))
    dispatch({ type: "decodeFailed", path: path })
  }

  function setPaused(value) {
    paused = value === true
  }

  // ---- actions on the photo currently on screen (primary target)

  // Per photo, by asset id: the panel's cards call these for the photo on
  // each screen. The *Current* forms act on the primary screen's photo and
  // back the keyboard and IPC verbs.
  function openPhoto(id) {
    var url = Model.photoUrl(settings.serverUrl, assetById(id))
    if (url !== "") Util.execArgv(["xdg-open", url])
  }

  // wl-copy reads the text from stdin: a shared link's URL carries its key,
  // which must not appear on a command line.
  property string clipText: ""
  Process {
    id: clipProc
    command: ["wl-copy"]
    onStarted: { write(root.clipText); stdinEnabled = false; root.clipText = "" }
  }

  function copyPhotoLink(id) {
    var url = Model.photoUrl(settings.serverUrl, assetById(id))
    if (url === "" || clipProc.running) return
    clipText = url
    clipProc.stdinEnabled = true
    clipProc.running = true
    notify("Link copied")
  }

  function excludePhoto(id) {
    if (!id) return
    dispatch({ type: "exclude", ids: [String(id)] })
    schedule({ type: "reschedule" })
  }

  function openCurrent() { openPhoto(currentAssetId) }
  function copyCurrentLink() { copyPhotoLink(currentAssetId) }
  function excludeCurrent() { excludePhoto(currentAssetId) }

  function clearExcluded() {
    dispatch({ type: "clearExcluded" })
  }

  // Something outside the plugin chose a background (omarchy-theme-bg-set,
  // a theme change with no albums configured). Show it; rotation carries on.
  function showExternal(path, instant) {
    dispatch({ type: "external", path: path, instant: instant === true })
  }

  Process {
    id: readlinkProc
    command: ["readlink", "-f", root.currentBackgroundLink]
    stdout: Bounded {
      proc: readlinkProc
      onStreamFinished: {
        var path = value().trim()
        if (path === "") return
        // Our own cached photo survives a shell restart as the current one.
        var id = Model.cachedAssetId(path, root.cacheDir)
        if (id !== "") root.dispatch({ type: "restored", path: path, id: id })
        else root.showExternal(path, true)
      }
    }
  }

  function applyThemePayload(colorsB64, shellB64) {
    Color.loadColors(Util.decodeBase64(colorsB64))
    Color.loadShell(Util.decodeBase64(shellB64))
    Style.scheduleRefresh()
  }

  function openThemeSwitcher() {
    Util.execDetached("theme=$(omarchy-theme-switcher); [[ -n $theme ]] && omarchy-theme-set \"$theme\" >/dev/null 2>&1")
  }

  function openOmarchySwitcher() {
    Util.execDetached("background=$(omarchy-theme-bg-switcher); [[ -n $background ]] && omarchy-theme-bg-set \"$background\"")
  }

  // Quickshell binds an IPC target to the first handler registered for it.
  // When the stock renderer is switched off after this one loaded, the
  // handler is re-registered so the target lands here.
  function reclaimBackgroundIpc() {
    backgroundIpc.enabled = false
    Qt.callLater(function() { backgroundIpc.enabled = true })
  }

  Timer {
    id: reclaimTimer
    interval: 1200
    onTriggered: root.reclaimBackgroundIpc()
  }

  // Same contract as omarchy.background, so omarchy-theme-set and
  // omarchy-theme-bg-set keep working unchanged.
  IpcHandler {
    id: backgroundIpc
    target: "background"

    function refresh(): void { readlinkProc.running = true }
    function set(path: string): void { root.showExternal(path, false) }
    function setInstant(path: string): void { root.showExternal(path, true) }
    function transition(fromPath: string, path: string): void { root.showExternal(path, false) }
    function themeTransition(fromPath: string, path: string, finalPath: string, colorsB64: string, shellB64: string): void {
      root.applyThemePayload(colorsB64, shellB64)
      // With photos configured the new theme gets a fresh one rather than
      // the theme's own wallpaper; otherwise behave exactly like Omarchy.
      if (root.ready && root.poolSize > 0) root.showNext()
      else root.showExternal(finalPath || path, false)
    }
  }

  IpcHandler {
    target: "immich-background"

    function next(): void { root.showNext() }
    function pause(): void { root.setPaused(true) }
    function resume(): void { root.setPaused(false) }
    function toggle(): void { root.setPaused(!root.paused) }
    function refreshPool(): void { root.refreshPool(true) }
    function status(): string { return root.statusText }
    function current(): string { return root.currentPath }
    function link(): string { return root.currentUrl }
    function open(): void { root.openCurrent() }
    function copy(): void { root.copyCurrentLink() }
    function exclude(): void { root.excludeCurrent() }
  }

  // ------------------------------------------------------------ takeover

  // Two services drawing the background layer would fight over the same
  // IPC target and double the render work, so the stock renderer is switched
  // off while this plugin is enabled. handBack() reverses it.
  readonly property bool stockBackgroundEnabled: {
    pluginRegistry && pluginRegistry.registryRevision
    return pluginRegistry && typeof pluginRegistry.isEnabled === "function"
      ? pluginRegistry.isEnabled("omarchy.background") : false
  }

  function takeOver() {
    if (!pluginRegistry || typeof pluginRegistry.setEnabled !== "function") return
    if (!pluginRegistry.isEnabled("omarchy.background")) return
    pluginRegistry.setEnabled("omarchy.background", false)
    reclaimTimer.restart()
    notify("Immich now draws the desktop background")
  }

  function handBack() {
    if (!pluginRegistry || typeof pluginRegistry.setEnabled !== "function") return
    pluginRegistry.setEnabled("omarchy.background", true)
    Qt.callLater(function() { pluginRegistry.setEnabled(root.pluginId, false) })
  }

  Timer {
    id: startupTimer
    interval: 400
    running: true
    onTriggered: {
      root.takeOver()
      reclaimTimer.restart()
      root.refreshKeyState()
      root.refreshCachedFiles()
      root.loadState()
      root.loadPool()
    }
  }

  // Deferred: this runs inside the gates → ready propagation, and
  // checkConnection moves `link`, which gates reads.
  onReadyChanged: if (ready) Qt.callLater(function() { root.checkConnection(); root.ensureReady() })

  // Runs once the plugin directory is known (the scripts live there):
  // makes the state and cache directories ours and private, then reads the
  // settings. The files lane runs these in order. Deferred from the change
  // handler: it can fire while the component is still being built, before
  // the client's own bindings hold the script paths.
  property bool booted: false
  onPluginDirChanged: Qt.callLater(function() { root.bootstrap() })
  function bootstrap() {
    if (booted || pluginDir === "") return
    booted = true
    client.ensureDir(stateDir)
    client.ensureDir(cacheDir)
    loadSettings()
  }

  Component.onCompleted: {
    bootstrap()
    dispatch({ type: "screensChanged", screens: screenNames })
    readlinkProc.running = true
  }
}
