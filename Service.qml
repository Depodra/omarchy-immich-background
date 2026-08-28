import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import "Model.js" as Model
import "Engine.js" as Engine

// The background engine. It owns the wallpaper layer on every screen
// (standing in for Omarchy's own `omarchy.background` service and honouring
// the same `background` IPC contract, so theme switching keeps working), the
// pool of candidate photos, the rotation timer, and the on-disk cache.
//
// Which photo goes where, and what to download next, is decided by
// Engine.js, a pure reducer: this file feeds it events (settings, pool,
// screens, fetch results, gates) and executes the commands it returns
// (fetch, display, persist, prune, removeFile). Everything with a side
// effect lives here; everything with a decision lives there.
//
// The only periodic work is the rotation Timer, a once-a-minute clock check
// that notices a resume from sleep, and a metered-network poll while
// rotating. Battery state comes from UPower events.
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
  readonly property string pluginDir: manifest && manifest.__sourceDir ? String(manifest.__sourceDir) : ""
  readonly property string home: Quickshell.env("HOME")
  readonly property string stateDir: home + "/.local/state/immich-background"
  readonly property string cacheDir: home + "/.cache/immich-background"
  readonly property string settingsPath: stateDir + "/settings.json"
  readonly property string statePath: stateDir + "/state.json"
  readonly property string poolPath: stateDir + "/pool.json"
  readonly property string currentBackgroundLink: home + "/.local/state/omarchy/current/background"
  readonly property string immichScript: pluginDir + "/scripts/immich.sh"
  readonly property string secretScript: pluginDir + "/scripts/secret.sh"

  // ------------------------------------------------------------ settings

  property var settings: Model.normalize({})
  readonly property bool settingsComplete: Model.configured(settings)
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
    serverUrl: root.settings.serverUrl
    env: root.scriptEnv
    onKeyMissing: { root.hasApiKey = false; root.keyChecked = true }
  }

  FileView {
    id: settingsFile
    path: root.settingsPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: root.applySettings(Model.parseJson(text()) || {})
    onLoadFailed: root.applySettings({})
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
    writeJson(settingsWriter, settingsPath, next)
    applySettings(next)
  }

  function writeJson(proc, path, value) {
    proc.command = ["bash", "-c",
      'mkdir -p "$1" && printf \'%s\\n\' "$2" > "$3.tmp" && mv -f "$3.tmp" "$3"',
      "_", stateDir, JSON.stringify(value), path]
    proc.running = true
  }

  Process { id: settingsWriter }
  Process { id: stateWriter }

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
        writeJson(stateWriter, statePath, { history: c.history, excluded: c.excluded })
        break
      case "prune":
        client.prune(cacheDir, c.keep, function() { root.refreshCachedFiles() })
        break
      case "removeFile":
        Util.execArgv(["rm", "-f", c.path])
        break
    }
  }

  FileView {
    id: stateFile
    path: root.statePath
    printErrors: false
    onLoaded: {
      var parsed = Model.parseJson(text()) || {}
      root.dispatch({ type: "stateLoaded", history: parsed.history, excluded: parsed.excluded })
    }
  }

  // ------------------------------------------------------------ status

  property bool hasApiKey: false
  property bool keyChecked: false
  property bool connected: false
  property string serverVersion: ""
  property string accountName: ""
  property string connectionError: ""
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
  property int failures: 0
  property string unreachableSince: ""
  property bool metered: false

  readonly property bool onBattery: UPower.onBattery
  readonly property bool kenBurnsActive: settings.kenBurns && !onBattery
  readonly property bool sharedOnly: settings.serverUrl === "" && settings.sharedLinks.length > 0
  readonly property bool ready: settingsComplete && (hasApiKey || sharedOnly)
  readonly property int tickMs: Model.intervalMs(settings, onBattery)
  readonly property bool rotating: rotateTimer.running
  property bool indexing: false
  readonly property bool busy: client.busy
  readonly property bool networkPaused: metered && settings.pauseOnMetered
  readonly property bool cacheOnly: networkPaused || unreachableSince !== ""
  onNetworkPausedChanged: syncGates()
  onCacheOnlyChanged: syncGates()
  function syncGates() { dispatch({ type: "gates", download: !networkPaused, cacheOnly: cacheOnly }) }

  readonly property string statusText: {
    if (!hasApiKey && keyChecked && !sharedOnly) return "No API key stored"
    if (!settingsComplete) return settings.serverUrl === "" ? "Not configured" : "Choose an album, favourites or a filter"
    if (connectionError !== "") return connectionError
    if (indexing) return "Indexing photos…"
    if (poolLoaded && poolSize === 0) return "No photos match"
    if (unreachableSince !== "") return "Server unreachable since " + unreachableSince + " · " + poolSize + " photos"
    if (paused) return "Paused · " + poolSize + " photos"
    if (onBattery && settings.onBattery === "pause") return "Paused on battery · " + poolSize + " photos"
    if (networkPaused) return "Metered connection · showing cached photos"
    if (rotating) return poolSize + " photos · next in " + Model.formatCountdown(nextChangeAt - Date.now())
    return poolSize + " photos"
  }

  function notify(message) {
    Util.execArgv(["omarchy-notification-send", String(message), "-t", "3000"])
  }

  function fail(message) {
    lastError = String(message || "").trim()
    if (lastError !== "") console.warn("immich-background: " + lastError)
  }

  function serverFailed(message) {
    failures += 1
    if (unreachableSince === "") unreachableSince = Model.formatClock(new Date())
    fail(message)
    retryTimer.interval = Model.backoffMs(failures)
    retryTimer.restart()
  }

  function serverOk() {
    failures = 0
    unreachableSince = ""
    retryTimer.stop()
  }

  // Retries the whole pipeline after a failure, with exponential backoff.
  Timer {
    id: retryTimer
    interval: 30000
    onTriggered: {
      if (!root.ready) return
      if (Model.poolStale(root.pool, root.settings, Date.now() / 1000)) root.refreshPool(true)
      else root.dispatch({ type: "pump" })
    }
  }

  // ------------------------------------------------------------ api key

  function refreshKeyState() {
    if (pluginDir === "") return
    client.hasKey(function(r) {
      root.hasApiKey = r.ok
      root.keyChecked = true
      root.ensureReady()
    })
  }

  // Stores the key (via the environment, never argv) then verifies the
  // server with it. `url` is saved at the same time so one click does both.
  function connect(url, key) {
    var cleanUrl = String(url || "").trim().replace(/\/+$/, "")
    var cleanKey = String(key || "").trim()
    if (cleanUrl === "") { connectionError = "Enter the server URL"; return }
    connectionError = ""
    if (cleanUrl !== settings.serverUrl) saveSettings({ serverUrl: cleanUrl })
    if (cleanKey !== "") {
      client.storeKey(cleanKey, function(r) {
        if (!r.ok) { root.connectionError = "Could not store the API key"; return }
        root.hasApiKey = true
        root.keyChecked = true
        root.checkConnection()
      })
    } else if (hasApiKey) {
      checkConnection()
    } else {
      connectionError = "Enter an API key"
    }
  }

  function forgetKey() {
    client.forgetKey()
    hasApiKey = false
    connected = false
    albums = []; albumsLoaded = false
    people = []; peopleLoaded = false
    tags = []; tagsLoaded = false
    permissions = null
    serverVersion = ""
    accountName = ""
  }

  // ------------------------------------------------------------ server

  function checkConnection() {
    if (settings.serverUrl === "" || !hasApiKey) return
    client.check(function(r) {
      var parsed = r.json
      if (parsed && parsed.ok === true) {
        root.connected = true
        root.connectionError = ""
        root.serverVersion = String(parsed.version || "")
        root.accountName = String(parsed.name || parsed.email || "")
        root.serverOk()
        root.loadAlbums()
        root.checkPermissions()
        root.ensureReady()
      } else {
        root.connected = false
        root.connectionError = parsed && parsed.error ? String(parsed.error) : (r.stderr || "Connection failed")
      }
    })
  }

  // Seven cheap requests that tell the panel which features the stored key
  // can back. Runs after every successful connection check and on demand.
  function checkPermissions() {
    if (settings.serverUrl === "" || !hasApiKey) return
    permissionsChecking = true
    client.permissions(function(r) {
      root.permissionsChecking = false
      if (r.ok && r.json && typeof r.json === "object") root.permissions = r.json
      else root.fail("Permission check failed: " + (r.stderr || "no answer"))
    })
  }

  function can(permission) { return Model.permitted(permissions, permission) }

  // A list from the server, or null (with lastError set) when it failed.
  function parseList(r, label) {
    if (!r.ok) {
      fail(r.reason === "parse" ? label + " was not valid JSON" : label + " failed: " + r.stderr)
      return null
    }
    return Model.isArray(r.json) ? r.json : []
  }

  function loadAlbums() {
    if (settings.serverUrl === "" || !hasApiKey) return
    client.albums(function(r) {
      var list = root.parseList(r, "Album list")
      if (list) { root.albums = list; root.albumsLoaded = true }
    })
  }

  function loadPeople() {
    if (settings.serverUrl === "" || !hasApiKey) return
    client.people(function(r) {
      var list = root.parseList(r, "People list (needs person.read)")
      if (list) { root.people = list; root.peopleLoaded = true }
    })
  }

  function loadTags() {
    if (settings.serverUrl === "" || !hasApiKey) return
    client.tags(function(r) {
      var list = root.parseList(r, "Tag list (needs tag.read)")
      if (list) { root.tags = list; root.tagsLoaded = true }
    })
  }

  // ------------------------------------------------------------ pool

  FileView {
    id: poolFile
    path: root.poolPath
    watchChanges: false
    printErrors: false
    onLoaded: {
      root.pool = Model.parseJson(text())
      root.poolLoaded = true
      root.ensureReady()
    }
    onLoadFailed: {
      root.pool = null
      root.poolLoaded = true
      root.ensureReady()
    }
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
        if (r.reason === "server") root.serverFailed("Could not index photos: " + r.stderr)
        else root.fail("Could not index photos: " + r.stderr)
        return
      }
      root.lastError = ""
      root.connected = true
      root.connectionError = ""
      root.serverOk()
      poolFile.reload()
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
  readonly property string currentCaption: Model.caption(currentAsset, function(d) { return Qt.formatDate(d, Qt.DefaultLocaleShortDate) })
  readonly property string currentUrl: Model.photoUrl(settings.serverUrl, currentAsset)

  function currentIds() { return Engine.currentIds(engine) }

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

  Timer {
    id: rotateTimer
    interval: Math.max(60000, root.tickMs)
    repeat: true
    running: root.ready && !root.paused && root.tickMs > 0 && root.poolSize > 0
    onTriggered: root.rotateTick()
    onRunningChanged: root.nextChangeAt = running ? Date.now() + interval : 0
    onIntervalChanged: if (running) { restart(); root.nextChangeAt = Date.now() + interval }
  }

  // A scheduled change first asks whether anyone would see it.
  function rotateTick() {
    if (settings.skipWhenHidden && !visibilityProc.running) {
      visibilityProc.running = true
      return
    }
    showNext(false)
  }

  Process {
    id: visibilityProc
    command: ["bash", "-c",
      'if hyprctl -j monitors 2>/dev/null | jq -e \'any(.[]; .dpmsStatus == false)\' >/dev/null; then echo hidden; ' +
      'elif hyprctl -j activewindow 2>/dev/null | jq -e \'(.fullscreen // 0) != 0 and (.fullscreen // 0) != false\' >/dev/null; then echo hidden; ' +
      'else echo visible; fi']
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (String(text || "").trim() === "hidden") deferTimer.restart()
        else root.showNext(false)
      }
    }
  }

  // Screen off or a fullscreen window: try again in a minute rather than
  // downloading a photo nobody sees.
  Timer {
    id: deferTimer
    interval: 60000
    onTriggered: root.rotateTick()
  }

  // Once a minute, compare the clock with the last tick: a jump means the
  // machine slept. Also fires the change-on-wake behaviour after an unlock.
  property double lastClockTick: Date.now()
  Timer {
    interval: 60000
    repeat: true
    running: true
    onTriggered: {
      var now = Date.now()
      var woke = now - root.lastClockTick > 180000
      root.lastClockTick = now
      if (woke) root.onWake()
    }
  }

  readonly property var lockService: shell && typeof shell.serviceFor === "function" ? shell.serviceFor("omarchy.lock") : null
  property bool wasLocked: false
  Connections {
    target: root.lockService
    ignoreUnknownSignals: true
    function onLockedChanged() {
      var locked = root.lockService.locked === true
      if (root.wasLocked && !locked) root.onWake()
      root.wasLocked = locked
    }
  }

  function onWake() {
    if (!settings.changeOnWake || !ready || poolSize === 0) return
    showNext(true)
  }

  function showNext(force) {
    if (!ready || poolSize === 0) { ensureReady(); return }
    dispatch({ type: "showNext", force: force === true })
    if (rotateTimer.running) { rotateTimer.restart(); nextChangeAt = Date.now() + rotateTimer.interval }
  }

  // ------------------------------------------------------------ downloads

  function fetchDone(job, r) {
    if (!r.ok || r.text === "") {
      // A rejected key is not a server outage: no backoff retries.
      if (r.reason === "server" || r.ok) serverFailed("Download failed: " + r.stderr)
      else fail("Download failed: " + r.stderr)
      dispatch({ type: "fetchFailed", id: job.id, reason: r.reason })
      return
    }
    lastError = ""
    serverOk()
    dispatch({ type: "fetched", id: job.id, path: r.text })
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
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var value = String(stdout.text || "").trim().split(/\s+/).pop()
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
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").split("\n")
        var out = []
        for (var i = 0; i < lines.length; i++) {
          var p = lines[i].trim()
          var id = Model.assetIdFromPath(p)
          if (p !== "" && id !== "") out.push({ path: p, id: id })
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
      var text = Model.caption(asset, function(d) { return Qt.formatDate(d, Qt.DefaultLocaleShortDate) })
      notify(text ? "Now showing: " + text : "Background changed")
    }
  }

  // Keep Omarchy's notion of "the current background" pointing at what is on
  // screen: the lock screen and theme switcher read this symlink.
  function linkCurrent(path) {
    linkProc.command = ["ln", "-nsf", path, currentBackgroundLink]
    linkProc.running = true
    relinkTimer.restart()
  }

  Process { id: linkProc }

  // omarchy-theme-set re-points the symlink at the theme wallpaper right
  // after its IPC call; re-assert ours once that has settled.
  Timer {
    id: relinkTimer
    interval: 2500
    onTriggered: if (root.settings.lockScreen === "follow" && root.currentAssetId !== "" && root.currentPath !== "") {
      linkProc.command = ["ln", "-nsf", root.currentPath, root.currentBackgroundLink]
      linkProc.running = true
    }
  }

  function reportImageError(path, screenName) {
    fail("Could not decode " + Model.fileName(path))
    dispatch({ type: "decodeFailed", path: path })
  }

  function setPaused(value) {
    paused = value === true
  }

  // ---- actions on the photo currently on screen (primary target)

  function openCurrent() {
    if (currentUrl !== "") Util.execArgv(["xdg-open", currentUrl])
  }

  function copyCurrentLink() {
    if (currentUrl === "") return
    Util.execArgv(["wl-copy", "--", currentUrl])
    notify("Link copied")
  }

  function excludeCurrent() {
    dispatch({ type: "exclude", ids: currentIds() })
    if (rotateTimer.running) { rotateTimer.restart(); nextChangeAt = Date.now() + rotateTimer.interval }
  }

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
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var path = String(text || "").trim()
        if (path === "") return
        // Our own cached photo survives a shell restart as the current one.
        var id = Model.assetIdFromPath(path)
        if (id !== "" && path.indexOf(root.cacheDir) === 0) {
          root.dispatch({ type: "restored", path: path, id: id })
        } else {
          root.showExternal(path, true)
        }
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
      if (root.ready && root.poolSize > 0) root.showNext(true)
      else root.showExternal(finalPath || path, false)
    }
  }

  IpcHandler {
    target: "immich-background"

    function next(): void { root.showNext(true) }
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
      stateFile.reload()
      poolFile.reload()
    }
  }

  onReadyChanged: if (ready) { checkConnection(); ensureReady() }

  Component.onCompleted: {
    Util.execArgv(["mkdir", "-p", stateDir, cacheDir])
    dispatch({ type: "screensChanged", screens: screenNames })
    readlinkProc.running = true
  }
}
