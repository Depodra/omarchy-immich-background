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
// fires once per interval, plus a once-a-minute clock check that notices a
// resume from sleep. Downloads run one at a time through a queue; the next
// photos are fetched right after the current ones are shown so a change
// never waits on the network. Battery state comes from UPower events.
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
    var previous = settings
    settings = next
    if (Model.poolKey(next) !== Model.poolKey(previous)) { history = []; readyQueue = []; fetchQueue = [] }
    if (next.quality !== previous.quality) readyQueue = []
    if (next.perMonitor !== previous.perMonitor && ready && poolSize > 0) Qt.callLater(function() { root.showNext(true) })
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

  // ------------------------------------------------------------ persisted state

  property var history: []
  property var excluded: []
  readonly property int excludedCount: excluded.length

  FileView {
    id: stateFile
    path: root.statePath
    printErrors: false
    onLoaded: {
      var parsed = Model.parseJson(text()) || {}
      root.history = Model.stringList(parsed.history)
      root.excluded = Model.stringList(parsed.excluded)
    }
  }

  function persistState() {
    writeJson(stateWriter, statePath, { history: history, excluded: excluded })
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
  property double meteredCheckedAt: 0
  property var cachedFiles: []

  readonly property bool onBattery: UPower.onBattery
  readonly property bool kenBurnsActive: settings.kenBurns && !onBattery
  readonly property bool sharedOnly: settings.serverUrl === "" && settings.sharedLinks.length > 0
  readonly property bool ready: settingsComplete && (hasApiKey || sharedOnly)
  readonly property int tickMs: Model.intervalMs(settings, onBattery)
  readonly property bool rotating: rotateTimer.running
  readonly property bool busy: checkProc.running || albumsProc.running || poolProc.running || fetchProc.running
  readonly property bool networkPaused: metered && settings.pauseOnMetered

  readonly property string statusText: {
    if (!hasApiKey && keyChecked && !sharedOnly) return "No API key stored"
    if (!settingsComplete) return settings.serverUrl === "" ? "Not configured" : "Choose an album, favourites or a filter"
    if (connectionError !== "") return connectionError
    if (poolProc.running) return "Indexing photos…"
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
      else root.pumpFetch()
    }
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
    // Set explicitly rather than trusting a binding: a change handler can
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
    albums = []; albumsLoaded = false
    people = []; peopleLoaded = false
    tags = []; tagsLoaded = false
    permissions = null
    serverVersion = ""
    accountName = ""
  }

  // ------------------------------------------------------------ server

  function checkConnection() {
    if (checkProc.running || settings.serverUrl === "" || !hasApiKey) return
    checkProc.environment = scriptEnv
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
        root.serverOk()
        root.loadAlbums()
        root.checkPermissions()
        root.ensureReady()
      } else {
        root.connected = false
        root.connectionError = parsed && parsed.error ? String(parsed.error)
          : (String(stderr.text || "").trim() || "Connection failed")
      }
    }
  }

  // Seven cheap requests that tell the panel which features the stored key
  // can back. Runs after every successful connection check and on demand.
  function checkPermissions() {
    if (permsProc.running || settings.serverUrl === "" || !hasApiKey) return
    permissionsChecking = true
    permsProc.environment = scriptEnv
    permsProc.command = [immichScript, "permissions", settings.serverUrl]
    permsProc.running = true
  }

  function can(permission) { return Model.permitted(permissions, permission) }

  Process {
    id: permsProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      root.permissionsChecking = false
      var parsed = null
      try { parsed = JSON.parse(String(stdout.text || "").trim()) } catch (e) { parsed = null }
      if (code === 0 && parsed && typeof parsed === "object") root.permissions = parsed
      else root.fail("Permission check failed: " + (String(stderr.text || "").trim() || "no answer"))
    }
  }

  function loadList(proc, verb) {
    if (proc.running || settings.serverUrl === "" || !hasApiKey) return
    proc.environment = scriptEnv
    proc.command = [immichScript, verb, settings.serverUrl]
    proc.running = true
  }

  function loadAlbums() { loadList(albumsProc, "albums") }
  function loadPeople() { loadList(peopleProc, "people") }
  function loadTags() { loadList(tagsProc, "tags") }

  function parseList(proc, code, label) {
    if (code !== 0) { fail(label + " failed: " + String(proc.stderr.text || "").trim()); return null }
    try {
      var list = JSON.parse(String(proc.stdout.text || "").trim())
      return Model.isArray(list) ? list : []
    } catch (e) {
      fail(label + " was not valid JSON")
      return null
    }
  }

  Process {
    id: albumsProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var list = root.parseList(albumsProc, code, "Album list")
      if (list) { root.albums = list; root.albumsLoaded = true }
    }
  }

  Process {
    id: peopleProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var list = root.parseList(peopleProc, code, "People list (needs person.read)")
      if (list) { root.people = list; root.peopleLoaded = true }
    }
  }

  Process {
    id: tagsProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var list = root.parseList(tagsProc, code, "Tag list (needs tag.read)")
      if (list) { root.tags = list; root.tagsLoaded = true }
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
    poolProc.environment = scriptEnv
    poolProc.command = [immichScript, "pool", settings.serverUrl, poolPath, JSON.stringify(Model.poolFilters(settings))]
    poolProc.running = true
  }

  Process {
    id: poolProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      if (code !== 0) {
        if (code === 3) root.hasApiKey = false
        if (code === 2) root.fail("Could not index photos: " + String(stderr.text || "").trim())
        else root.serverFailed("Could not index photos: " + String(stderr.text || "").trim())
        return
      }
      root.lastError = ""
      root.connected = true
      root.connectionError = ""
      root.serverOk()
      poolFile.reload()
    }
  }

  // Called whenever an input changes: settings, key, pool. Decides whether
  // the pool needs (re)building and whether a first photo should go up.
  function ensureReady() {
    if (!ready || !poolLoaded || !keyChecked) return
    if (Model.poolStale(pool, settings, Date.now() / 1000)) {
      refreshPool(false)
      return
    }
    if (poolSize > 0 && currentIds().length === 0 && fetchQueue.length === 0) showNext(true)
  }

  // ------------------------------------------------------------ screens

  readonly property var screenNames: {
    var out = []
    var list = Quickshell.screens
    for (var i = 0; i < list.length; i++) out.push(String(list[i].name))
    return out
  }
  readonly property var targets: settings.perMonitor && screenNames.length > 0 ? screenNames : ["*"]

  // What each target is showing: { "*": {path, id} } or one entry per screen.
  property var assignments: ({})
  readonly property var primaryAssignment: assignments["*"] || (screenNames.length ? assignments[screenNames[0]] : null) || null
  readonly property string currentPath: primaryAssignment ? String(primaryAssignment.path) : ""
  readonly property string currentAssetId: primaryAssignment ? String(primaryAssignment.id) : ""
  readonly property var currentAsset: currentAssetId !== "" && pool ? Model.findAsset(pool.assets, currentAssetId) : null
  readonly property string currentCaption: Model.caption(currentAsset, function(d) { return Qt.formatDate(d, Qt.DefaultLocaleShortDate) })
  readonly property string currentUrl: Model.photoUrl(settings.serverUrl, currentAsset)

  function currentIds() {
    var out = []
    for (var k in assignments) if (assignments[k] && assignments[k].id) out.push(String(assignments[k].id))
    return out
  }

  function assignmentFor(screenName) {
    return assignments["*"] || assignments[screenName] || null
  }

  function setAssignment(target, path, id) {
    var next = ({})
    if (target === "*") next["*"] = { path: path, id: id }
    else {
      for (var k in assignments) if (k !== "*") next[k] = assignments[k]
      next[target] = { path: path, id: id }
    }
    assignments = next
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
    var a = assignmentFor(surface.screenName)
    if (a && a.path) surface.show(a.path, "none", 0)
    else if (settings.perMonitor && ready && poolSize > 0) Qt.callLater(function() { root.showNext(true) })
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
    var shownNow = []
    var avoid = currentIds()
    for (var t = 0; t < targets.length; t++) {
      var target = targets[t]
      var entry = popReady(avoid.concat(shownNow))
      if (entry) {
        displayOn(target, entry.path, entry.id)
        shownNow.push(entry.id)
        continue
      }
      if (networkPaused || unreachableSince !== "") {
        var cached = pickCached(avoid.concat(shownNow))
        if (cached) { displayOn(target, cached.path, cached.id); shownNow.push(cached.id); continue }
      }
      var id = Model.pickIds(pool.assets, history, excluded, avoid.concat(shownNow), 1, settings.order, Math.random)[0] || ""
      if (id === "") continue
      shownNow.push(id)
      enqueueFetch(id, "show", target)
    }
    if (rotateTimer.running) { rotateTimer.restart(); nextChangeAt = Date.now() + rotateTimer.interval }
    prefetch()
  }

  // ------------------------------------------------------------ fetch queue

  property var readyQueue: []
  property var fetchQueue: []

  function popReady(avoid) {
    for (var i = 0; i < readyQueue.length; i++) {
      var e = readyQueue[i]
      if (avoid.indexOf(e.id) !== -1 || excluded.indexOf(e.id) !== -1) continue
      var next = readyQueue.slice()
      next.splice(i, 1)
      readyQueue = next
      return e
    }
    return null
  }

  function queuedIds() {
    var out = []
    for (var i = 0; i < readyQueue.length; i++) out.push(readyQueue[i].id)
    for (var j = 0; j < fetchQueue.length; j++) out.push(fetchQueue[j].id)
    return out
  }

  function enqueueFetch(id, purpose, target) {
    var next = fetchQueue.slice()
    next.push({ id: id, purpose: purpose, target: target || "*" })
    fetchQueue = next
    pumpFetch()
  }

  function prefetch() {
    if (!ready || poolSize < 2 || networkPaused || unreachableSince !== "") return
    var want = Math.max(settings.prefetchCount, targets.length)
    var have = readyQueue.length
    for (var i = 0; i < fetchQueue.length; i++) if (fetchQueue[i].purpose === "next") have++
    if (have >= want) return
    var avoid = currentIds().concat(queuedIds())
    var ids = Model.pickIds(pool.assets, history.concat(queuedIds()), excluded, avoid, want - have, settings.order, Math.random)
    for (var k = 0; k < ids.length; k++) enqueueFetch(ids[k], "next", "*")
  }

  function pumpFetch() {
    if (fetchProc.running || fetchQueue.length === 0 || !ready) return
    if (settings.pauseOnMetered && Date.now() - meteredCheckedAt > 60000) {
      if (!meteredProc.running) meteredProc.running = true
      return
    }
    if (networkPaused) {
      // Serve "show" requests from the cache; drop prefetches until unmetered.
      var pending = fetchQueue.slice()
      fetchQueue = []
      for (var i = 0; i < pending.length; i++) {
        if (pending[i].purpose !== "show") continue
        var cached = pickCached(currentIds())
        if (cached) displayOn(pending[i].target, cached.path, cached.id)
      }
      return
    }
    var job = fetchQueue[0]
    fetchQueue = fetchQueue.slice(1)
    var asset = Model.findAsset(pool ? pool.assets : [], job.id)
    var args = [immichScript, "fetch", settings.serverUrl || "http://shared", job.id, settings.quality, cacheDir]
    if (asset && asset.shareUrl && asset.shareKey) args = args.concat([String(asset.shareUrl), String(asset.shareKey)])
    fetchProc.job = job
    fetchProc.environment = scriptEnv
    fetchProc.command = args
    fetchProc.running = true
  }

  Process {
    id: fetchProc
    property var job: ({})
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var path = String(stdout.text || "").trim()
      var finished = job
      if (code !== 0 || path === "") {
        if (code === 3) root.hasApiKey = false
        root.serverFailed("Download failed: " + String(stderr.text || "").trim())
        // Skip this asset next time round rather than retrying it forever.
        root.history = Model.pushHistory(root.history, finished.id, 50)
        if (finished.purpose === "show") {
          var cached = root.pickCached(root.currentIds())
          if (cached) root.displayOn(finished.target, cached.path, cached.id)
        }
        return
      }
      root.lastError = ""
      root.serverOk()
      if (finished.purpose === "show") root.displayOn(finished.target, path, finished.id)
      else {
        var next = root.readyQueue.slice()
        next.push({ id: finished.id, path: path })
        root.readyQueue = next
      }
      root.pumpFetch()
    }
  }

  // NetworkManager's metered flag: 1 = yes, 3 = guessed yes.
  Process {
    id: meteredProc
    command: ["busctl", "get-property", "org.freedesktop.NetworkManager", "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager", "Metered"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      var value = String(stdout.text || "").trim().split(/\s+/).pop()
      root.metered = code === 0 && (value === "1" || value === "3")
      root.meteredCheckedAt = Date.now()
      root.pumpFetch()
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
        root.cachedFiles = out
      }
    }
  }

  // Offline fallback: something already on disk that is not on screen.
  function pickCached(avoid) {
    var candidates = cachedFiles.filter(function(f) { return avoid.indexOf(f.id) === -1 && excluded.indexOf(f.id) === -1 })
    if (candidates.length === 0) return null
    var fresh = candidates.filter(function(f) { return history.indexOf(f.id) === -1 })
    var list = fresh.length ? fresh : candidates
    return list[Math.floor(Math.random() * list.length)] || null
  }

  Process { id: pruneProc; onExited: root.refreshCachedFiles() }

  // ------------------------------------------------------------ display

  function displayOn(target, path, assetId) {
    setAssignment(target, path, assetId)
    history = Model.pushHistory(history, assetId, 50)
    persistState()
    showOnTarget(target, path, settings.transition, settings.transitionMs)
    var primary = target === "*" || (screenNames.length && target === screenNames[0])
    if (primary) {
      if (settings.lockScreen === "follow") linkCurrent(path)
      if (settings.notifyOnChange) {
        var asset = Model.findAsset(pool ? pool.assets : [], assetId)
        var text = Model.caption(asset, function(d) { return Qt.formatDate(d, Qt.DefaultLocaleShortDate) })
        notify(text ? "Now showing: " + text : "Background changed")
      }
    }
    pruneProc.command = [immichScript, "prune", cacheDir, String(Math.max(settings.cacheKeep, settings.prefetchCount + targets.length + 2))]
    pruneProc.running = true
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
    var id = Model.assetIdFromPath(path)
    if (id !== "") {
      history = Model.pushHistory(history, id, 50)
      Util.execArgv(["rm", "-f", path])
      if (currentIds().indexOf(id) !== -1) showNext(true)
    }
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
    var ids = currentIds()
    if (ids.length === 0) return
    var next = excluded.slice()
    for (var i = 0; i < ids.length; i++) if (next.indexOf(ids[i]) === -1) next.push(ids[i])
    excluded = next
    persistState()
    showNext(true)
  }

  function clearExcluded() {
    excluded = []
    persistState()
  }

  // Something outside the plugin chose a background (omarchy-theme-bg-set,
  // a theme change with no albums configured). Show it; rotation carries on.
  function showExternal(path, instant) {
    path = String(path || "").trim()
    if (path === "") return
    assignments = ({ "*": { path: path, id: "" } })
    showOnTarget("*", path, instant ? "none" : settings.transition, settings.transitionMs)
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
          root.assignments = ({ "*": { path: path, id: id } })
          root.history = Model.pushHistory(root.history, id, 50)
          root.showOnTarget("*", path, "none", 0)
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
  onScreenNamesChanged: if (settings.perMonitor && ready && poolSize > 0) Qt.callLater(function() { root.showNext(true) })

  Component.onCompleted: {
    Util.execArgv(["mkdir", "-p", stateDir, cacheDir])
    readlinkProc.running = true
  }
}
