import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import "Model.js" as Model

// The background engine. It owns the wallpaper layer on every screen
// (standing in for Omarchy's own `omarchy.background` service and honouring
// the same `background` IPC contract, so theme switching keeps working), the
// pool of candidate photos, the rotation timer, and the on-disk cache.
//
// Nothing here polls. The only periodic work is the rotation Timer, which
// fires once per interval; the next image is fetched right after the current
// one is shown so the change itself never waits on the network. Battery
// state comes from UPower events, not from reading sysfs.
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
  readonly property string poolPath: stateDir + "/pool.json"
  readonly property string currentBackgroundLink: home + "/.local/state/omarchy/current/background"
  readonly property string immichScript: pluginDir + "/scripts/immich.sh"
  readonly property string secretScript: pluginDir + "/scripts/secret.sh"

  // ------------------------------------------------------------ settings

  property var settings: Model.normalize({})
  readonly property bool settingsComplete: Model.configured(settings)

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
    var poolKeysChanged = next.albumIds.join(",") !== settings.albumIds.join(",")
      || next.landscapeOnly !== settings.landscapeOnly
      || next.includeFavorites !== settings.includeFavorites
    var qualityChanged = next.quality !== settings.quality
    settings = next
    if (qualityChanged) { nextPath = ""; nextAssetId = "" }
    if (poolKeysChanged) { history = []; nextPath = ""; nextAssetId = "" }
    ensureReady()
  }

  function saveSettings(patch) {
    var merged = ({})
    for (var k in settings) merged[k] = settings[k]
    for (var p in patch) merged[p] = patch[p]
    var next = Model.normalize(merged)
    writeProc.command = ["bash", "-c",
      'mkdir -p "$1" && printf \'%s\\n\' "$2" > "$3.tmp" && mv -f "$3.tmp" "$3"',
      "_", stateDir, JSON.stringify(next), settingsPath]
    writeProc.running = true
    applySettings(next)
  }

  Process { id: writeProc }

  // ------------------------------------------------------------ status

  property bool hasApiKey: false
  property bool keyChecked: false
  property bool connected: false
  property string serverVersion: ""
  property string accountName: ""
  property string connectionError: ""
  property var albums: []
  property bool albumsLoaded: false

  property var pool: null
  readonly property int poolSize: pool && Model.isArray(pool.assets) ? pool.assets.length : 0
  property bool poolLoaded: false
  property double lastPoolAttempt: 0

  property var history: []
  property string currentPath: ""
  property string currentAssetId: ""
  property string nextPath: ""
  property string nextAssetId: ""
  property bool paused: false
  property string lastError: ""
  property double nextChangeAt: 0

  readonly property bool onBattery: UPower.onBattery
  readonly property bool ready: settingsComplete && hasApiKey
  readonly property int tickMs: Model.intervalMs(settings, onBattery)
  readonly property bool rotating: rotateTimer.running
  readonly property bool busy: checkProc.running || albumsProc.running || poolProc.running || fetchProc.running

  readonly property string statusText: {
    if (!hasApiKey && keyChecked) return "No API key stored"
    if (!settingsComplete) return settings.serverUrl === "" ? "Not configured" : "Choose an album or include favourites"
    if (connectionError !== "") return connectionError
    if (poolProc.running) return "Indexing albums…"
    if (poolLoaded && poolSize === 0) return "No photos in the chosen albums"
    if (paused) return "Paused · " + poolSize + " photos"
    if (onBattery && settings.onBattery === "pause") return "Paused on battery · " + poolSize + " photos"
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

  // ------------------------------------------------------------ api key

  Process {
    id: keyProc
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      root.hasApiKey = code === 0
      root.keyChecked = true
      root.ensureReady()
    }
  }

  function refreshKeyState() {
    if (pluginDir === "" || keyProc.running) return
    // Set explicitly rather than trusting the binding: a change handler can
    // run before a dependent binding has re-evaluated.
    keyProc.command = [secretScript, "get"]
    keyProc.running = true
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
      storeKeyProc.command = ["bash", "-c", 'printf "%s" "$IMMICH_BG_KEY" | "$0" set', secretScript]
      storeKeyProc.environment = ({ IMMICH_BG_KEY: cleanKey })
      storeKeyProc.running = true
    } else if (hasApiKey) {
      checkConnection()
    } else {
      connectionError = "Enter an API key"
    }
  }

  Process {
    id: storeKeyProc
    onExited: function(code) {
      environment = ({})
      if (code !== 0) { root.connectionError = "Could not store the API key"; return }
      root.hasApiKey = true
      root.keyChecked = true
      root.checkConnection()
    }
  }

  function forgetKey() {
    Util.execArgv([secretScript, "clear"])
    hasApiKey = false
    connected = false
    albums = []
    albumsLoaded = false
    serverVersion = ""
    accountName = ""
  }

  // ------------------------------------------------------------ server

  function checkConnection() {
    if (checkProc.running || settings.serverUrl === "" || !hasApiKey) return
    checkProc.command = [immichScript, "check", settings.serverUrl]
    checkProc.running = true
  }

  Process {
    id: checkProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var parsed = null
      try { parsed = JSON.parse(String(stdout.text || "").trim()) } catch (e) { parsed = null }
      if (parsed && parsed.ok === true) {
        root.connected = true
        root.connectionError = ""
        root.serverVersion = String(parsed.version || "")
        root.accountName = String(parsed.name || parsed.email || "")
        root.loadAlbums()
        root.ensureReady()
      } else {
        root.connected = false
        root.connectionError = parsed && parsed.error ? String(parsed.error)
          : (String(stderr.text || "").trim() || "Connection failed")
      }
    }
  }

  function loadAlbums() {
    if (albumsProc.running || settings.serverUrl === "" || !hasApiKey) return
    albumsProc.command = [immichScript, "albums", settings.serverUrl]
    albumsProc.running = true
  }

  Process {
    id: albumsProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      if (code !== 0) { root.fail("Album list failed: " + String(stderr.text || "").trim()); return }
      try {
        var list = JSON.parse(String(stdout.text || "").trim())
        root.albums = Model.isArray(list) ? list : []
        root.albumsLoaded = true
      } catch (e) {
        root.fail("Album list was not valid JSON")
      }
    }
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
    if (!ready || poolProc.running) return
    var now = Date.now()
    if (!force && now - lastPoolAttempt < 60000) return
    lastPoolAttempt = now
    poolProc.command = [immichScript, "pool", settings.serverUrl, settings.albumIds.join(","),
      settings.landscapeOnly ? "1" : "0", poolPath, settings.includeFavorites ? "1" : "0"]
    poolProc.running = true
  }

  Process {
    id: poolProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      if (code !== 0) {
        root.fail("Could not index albums: " + String(stderr.text || "").trim())
        if (code === 3) { root.hasApiKey = false }
        return
      }
      root.lastError = ""
      root.connected = true
      root.connectionError = ""
      poolFile.reload()
    }
  }

  // Called whenever an input changes: settings, key, pool. Decides whether
  // the pool needs (re)building and whether a first image should go up.
  function ensureReady() {
    if (!ready || !poolLoaded || !keyChecked) return
    if (Model.poolStale(pool, settings, Date.now() / 1000)) {
      refreshPool(false)
      return
    }
    if (poolSize > 0 && currentAssetId === "" && !fetchProc.running) showNext()
  }

  // ------------------------------------------------------------ rotation

  Timer {
    id: rotateTimer
    interval: Math.max(60000, root.tickMs)
    repeat: true
    running: root.ready && !root.paused && root.tickMs > 0 && root.poolSize > 0
    onTriggered: root.showNext()
    onRunningChanged: root.nextChangeAt = running ? Date.now() + interval : 0
    onIntervalChanged: if (running) { restart(); root.nextChangeAt = Date.now() + interval }
  }

  function showNext() {
    if (!ready || poolSize === 0) { ensureReady(); return }
    if (nextPath !== "" && nextAssetId !== "") {
      var path = nextPath, id = nextAssetId
      nextPath = ""; nextAssetId = ""
      display(path, id)
      return
    }
    if (fetchProc.running) {
      // A prefetch is in flight; let it land and show that instead.
      fetchProc.purpose = "show"
      return
    }
    fetch(pickId(), "show")
  }

  function pickId() {
    return Model.pickNext(pool.assets, history, Math.random)
  }

  function fetch(id, purpose) {
    if (id === "" || fetchProc.running) return
    fetchProc.assetId = id
    fetchProc.purpose = purpose
    fetchProc.command = [immichScript, "fetch", settings.serverUrl, id, settings.quality, cacheDir]
    fetchProc.running = true
  }

  Process {
    id: fetchProc
    property string assetId: ""
    property string purpose: "next"
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var path = String(stdout.text || "").trim()
      if (code !== 0 || path === "") {
        root.fail("Download failed: " + String(stderr.text || "").trim())
        if (code === 3) root.hasApiKey = false
        // Skip this asset next time round rather than retrying it forever.
        root.history = Model.pushHistory(root.history, assetId, 50)
        return
      }
      root.lastError = ""
      if (purpose === "show") root.display(path, assetId)
      else { root.nextPath = path; root.nextAssetId = assetId }
    }
  }

  function prefetch() {
    if (!ready || poolSize < 2 || fetchProc.running || nextPath !== "") return
    var id = pickId()
    if (id === "" || id === currentAssetId) return
    fetch(id, "next")
  }

  function display(path, assetId) {
    currentPath = path
    currentAssetId = assetId
    history = Model.pushHistory(history, assetId, 50)
    showOnAllScreens(path, settings.transition, settings.transitionMs)
    linkCurrent(path)
    if (rotateTimer.running) { rotateTimer.restart(); nextChangeAt = Date.now() + rotateTimer.interval }
    prefetch()
    pruneProc.command = [immichScript, "prune", cacheDir, String(settings.cacheKeep)]
    pruneProc.running = true
  }

  Process { id: pruneProc }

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
    onTriggered: if (root.currentAssetId !== "" && root.currentPath !== "") {
      linkProc.command = ["ln", "-nsf", root.currentPath, root.currentBackgroundLink]
      linkProc.running = true
    }
  }

  function reportImageError(path) {
    fail("Could not decode " + Model.fileName(path))
    var id = Model.assetIdFromPath(path)
    if (id !== "") {
      history = Model.pushHistory(history, id, 50)
      Util.execArgv(["rm", "-f", path])
      if (id === currentAssetId) { currentAssetId = ""; showNext() }
    }
  }

  function setPaused(value) {
    paused = value === true
  }

  // ------------------------------------------------------------ screens

  function showOnAllScreens(path, kind, ms) {
    var list = wallpapers.instances
    for (var i = 0; i < list.length; i++) list[i].show(path, kind, ms)
  }

  Variants {
    id: wallpapers
    model: Quickshell.screens
    Wallpaper { service: root }
  }

  // Something outside the plugin chose a background (omarchy-theme-bg-set,
  // a theme change with no albums configured). Show it; rotation carries on.
  function showExternal(path, instant) {
    path = String(path || "").trim()
    if (path === "") return
    currentPath = path
    currentAssetId = ""
    showOnAllScreens(path, instant ? "none" : settings.transition, settings.transitionMs)
  }

  Process {
    id: readlinkProc
    command: ["readlink", "-f", root.currentBackgroundLink]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var path = String(text || "").trim()
        if (path === "") return
        // Our own cached image survives a shell restart as the current one.
        var id = Model.assetIdFromPath(path)
        if (id !== "" && path.indexOf(root.cacheDir) === 0) {
          root.currentPath = path
          root.currentAssetId = id
          root.history = Model.pushHistory(root.history, id, 50)
          root.showOnAllScreens(path, "none", 0)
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

  // Same contract as omarchy.background, so omarchy-theme-set and
  // omarchy-theme-bg-set keep working unchanged.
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

  IpcHandler {
    id: backgroundIpc
    target: "background"

    function refresh(): void { readlinkProc.running = true }
    function set(path: string): void { root.showExternal(path, false) }
    function setInstant(path: string): void { root.showExternal(path, true) }
    function transition(fromPath: string, path: string): void { root.showExternal(path, false) }
    function themeTransition(fromPath: string, path: string, finalPath: string, colorsB64: string, shellB64: string): void {
      root.applyThemePayload(colorsB64, shellB64)
      // With albums configured the new theme gets a fresh photo rather than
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
      poolFile.reload()
    }
  }

  onReadyChanged: if (ready) { checkConnection(); ensureReady() }

  Component.onCompleted: {
    Util.execArgv(["mkdir", "-p", stateDir, cacheDir])
    readlinkProc.running = true
  }
}
