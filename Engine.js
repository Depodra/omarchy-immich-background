.pragma library
.import "Model.js" as Model

// The photo pipeline as a pure reducer: which photo goes on which screen,
// what to download next, what to remember. Service.qml feeds it events and
// executes the commands it returns; nothing here touches a file, a process
// or a clock, which is what makes tests/engine.test.js possible.
//
//   var r = Engine.step(state, event)   // -> { state, commands }
//
// Events (type + fields):
//   stateLoaded { history, excluded }        persisted state.json arrived
//   poolLoaded { pool }                      a fresh, non-stale pool.json
//   settingsChanged { settings }             normalised settings
//   screensChanged { screens }               names of every connected screen
//   screenAttached { screen }                a wallpaper surface was created
//   cacheListed { files: [{path,id}] }       contents of the cache directory
//   gates { download, cacheOnly }            may download / prefer the cache
//   showNext                                 change the photo on every target
//   pump                                     retry the fetch queue (after backoff)
//   fetched { id, path }                     the in-flight download landed
//   fetchFailed { id, reason }               the in-flight download failed
//   decodeFailed { path }                    a downloaded file would not decode
//   exclude { ids } · clearExcluded          "never show again"
//   external { path, instant }               something outside chose a background
//   restored { path, id }                    our own photo survived a restart
//
// Commands:
//   fetch { id, purpose, target, share }     start one download (only when idle)
//   display { target, path, id, mode, primary [, instant] }
//                                            mode: photo | restore | external; primary is true
//                                            for "*" or the first screen; instant only for external
//   persist { history, excluded }            history or excluded changed
//   prune { keep }                           trim the cache after a photo shows
//   removeFile { path }                      delete a file that would not decode

var HISTORY_MAX = 50

function initial(rand) {
  return {
    settings: Model.normalize({}),
    pool: null,
    screens: [],
    targets: ["*"],
    assignments: {},
    readyQueue: [],
    fetchQueue: [],
    inFlight: null,
    history: [],
    excluded: [],
    cachedFiles: [],
    gates: { download: true, cacheOnly: false },
    settingsLoaded: false,
    rand: rand || Math.random
  }
}

// ------------------------------------------------------------ queries

function assets(s) { return s.pool && Model.isArray(s.pool.assets) ? s.pool.assets : [] }
function poolSize(s) { return assets(s).length }

function currentIds(s) {
  var out = []
  for (var k in s.assignments) if (s.assignments[k] && s.assignments[k].id) out.push(String(s.assignments[k].id))
  return out
}

function assignmentFor(s, screen) {
  return s.assignments["*"] || s.assignments[screen] || null
}

function primaryAssignment(s) {
  return s.assignments["*"] || (s.screens.length ? s.assignments[s.screens[0]] : null) || null
}

function queuedIds(s) {
  var out = []
  for (var i = 0; i < s.readyQueue.length; i++) out.push(s.readyQueue[i].id)
  for (var j = 0; j < s.fetchQueue.length; j++) out.push(s.fetchQueue[j].id)
  if (s.inFlight) out.push(s.inFlight.id)
  return out
}

function targetsFor(settings, screens) {
  return settings.perMonitor && screens.length > 0 ? screens.slice() : ["*"]
}

function isPrimary(s, target) {
  return target === "*" || (s.screens.length > 0 && target === s.screens[0])
}

function pruneKeep(s) {
  return Math.max(s.settings.cacheKeep, s.settings.prefetchCount + s.targets.length + 2)
}

// ------------------------------------------------------------ step

function step(state, event) {
  var ctx = { s: clone(state), cmds: [] }
  var handler = HANDLERS[event.type]
  if (!handler) throw new Error("Engine: unknown event " + String(event.type))
  handler(ctx, event)
  return { state: ctx.s, commands: ctx.cmds }
}

function clone(s) {
  var out = {}
  for (var k in s) out[k] = s[k]
  return out
}

function emit(ctx, cmd) { ctx.cmds.push(cmd) }

function remember(ctx, id) {
  ctx.s.history = Model.pushHistory(ctx.s.history, id, HISTORY_MAX)
  persist(ctx)
}

function persist(ctx) {
  // One persist per step, carrying the final values.
  ctx.cmds = ctx.cmds.filter(function(c) { return c.type !== "persist" })
  emit(ctx, { type: "persist", history: ctx.s.history, excluded: ctx.s.excluded })
}

function setAssignment(ctx, target, path, id) {
  var next = {}
  if (target === "*") next["*"] = { path: path, id: id }
  else {
    for (var k in ctx.s.assignments) if (k !== "*") next[k] = ctx.s.assignments[k]
    next[target] = { path: path, id: id }
  }
  ctx.s.assignments = next
}

// A photo from the pool goes on screen: remembered, persisted, displayed,
// and the cache trimmed behind it.
function displayPhoto(ctx, target, path, id) {
  setAssignment(ctx, target, path, id)
  remember(ctx, id)
  emit(ctx, { type: "display", target: target, path: path, id: id, mode: "photo", primary: isPrimary(ctx.s, target) })
  emit(ctx, { type: "prune", keep: pruneKeep(ctx.s) })
}

function popReady(ctx, avoid) {
  var s = ctx.s
  for (var i = 0; i < s.readyQueue.length; i++) {
    var e = s.readyQueue[i]
    if (avoid.indexOf(e.id) !== -1 || s.excluded.indexOf(e.id) !== -1) continue
    var next = s.readyQueue.slice()
    next.splice(i, 1)
    s.readyQueue = next
    return e
  }
  return null
}

// Offline fallback: something already on disk that is not on screen,
// preferring files not seen recently.
function pickCached(s, avoid) {
  var candidates = s.cachedFiles.filter(function(f) { return avoid.indexOf(f.id) === -1 && s.excluded.indexOf(f.id) === -1 })
  if (candidates.length === 0) return null
  var fresh = candidates.filter(function(f) { return s.history.indexOf(f.id) === -1 })
  var list = fresh.length ? fresh : candidates
  return list[Math.floor(s.rand() * list.length)] || null
}

function enqueue(ctx, id, purpose, target) {
  var next = ctx.s.fetchQueue.slice()
  next.push({ id: id, purpose: purpose, target: target || "*" })
  ctx.s.fetchQueue = next
}

function shareFor(s, id) {
  var asset = Model.findAsset(assets(s), id)
  return asset && asset.shareUrl && asset.shareKey ? { url: String(asset.shareUrl), key: String(asset.shareKey) } : null
}

// Starts the next download when nothing is in flight. Without the download
// gate, "show" requests are served from the cache and prefetches dropped.
function pump(ctx) {
  var s = ctx.s
  if (s.inFlight || s.fetchQueue.length === 0) return
  if (!s.gates.download) {
    var pending = s.fetchQueue
    s.fetchQueue = []
    for (var i = 0; i < pending.length; i++) {
      if (pending[i].purpose !== "show") continue
      var cached = pickCached(s, currentIds(s))
      if (cached) displayPhoto(ctx, pending[i].target, cached.path, cached.id)
    }
    return
  }
  var job = s.fetchQueue[0]
  s.fetchQueue = s.fetchQueue.slice(1)
  s.inFlight = job
  emit(ctx, { type: "fetch", id: job.id, purpose: job.purpose, target: job.target, share: shareFor(s, job.id) })
}

// Keeps the ready queue topped up so a change never waits on the network.
function prefetch(ctx) {
  var s = ctx.s
  if (poolSize(s) < 2 || s.gates.cacheOnly || !s.gates.download) return
  var want = Math.max(s.settings.prefetchCount, s.targets.length)
  var have = s.readyQueue.length
  for (var i = 0; i < s.fetchQueue.length; i++) if (s.fetchQueue[i].purpose === "next") have++
  if (s.inFlight && s.inFlight.purpose === "next") have++
  if (have >= want) return
  var queued = queuedIds(s)
  var avoid = currentIds(s).concat(queued)
  // Sequential orders continue from the last queued id, not the last shown.
  var ids = Model.pickIds(assets(s), s.history.concat(queued), s.excluded, avoid, want - have, s.settings.order, s.rand)
  for (var k = 0; k < ids.length; k++) enqueue(ctx, ids[k], "next", "*")
  pump(ctx)
}

// A fresh photo for each of `targets`, none of them in `avoid` or on another
// of these targets: from the ready queue, else the cache when offline, else
// a download.
function showOn(ctx, targets, avoid) {
  var s = ctx.s
  var shownNow = []
  for (var t = 0; t < targets.length; t++) {
    var target = targets[t]
    var entry = popReady(ctx, avoid.concat(shownNow))
    if (entry) {
      displayPhoto(ctx, target, entry.path, entry.id)
      shownNow.push(entry.id)
      continue
    }
    if (s.gates.cacheOnly) {
      var cached = pickCached(s, avoid.concat(shownNow))
      if (cached) { displayPhoto(ctx, target, cached.path, cached.id); shownNow.push(cached.id); continue }
    }
    var id = Model.pickIds(assets(s), s.history, s.excluded, avoid.concat(shownNow), 1, s.settings.order, s.rand)[0] || ""
    if (id === "") continue
    shownNow.push(id)
    enqueue(ctx, id, "show", target)
  }
  pump(ctx)
  prefetch(ctx)
}

function showNext(ctx) {
  var s = ctx.s
  if (poolSize(s) === 0) return
  showOn(ctx, s.targets, currentIds(s))
}

// A restart restores one photo on every screen ("*"). With a photo per
// screen wanted, the first screen keeps it and every other screen gets its
// own as soon as the pool is known, instead of waiting for the next change.
function spreadRestored(ctx) {
  var s = ctx.s
  var star = s.assignments["*"]
  if (!star || !star.id || poolSize(s) === 0 || s.targets.length < 2) return
  var next = {}
  next[s.targets[0]] = star
  s.assignments = next
  showOn(ctx, s.targets.slice(1), [star.id])
}

// First photo after startup or a pool rebuild, when nothing is on screen.
function ensureShowing(ctx) {
  var s = ctx.s
  if (poolSize(s) > 0 && currentIds(s).length === 0 && s.fetchQueue.length === 0 && !s.inFlight) showNext(ctx)
}

// ------------------------------------------------------------ handlers

var HANDLERS = {
  // state.json as read from disk, cut to what the engine keeps anyway: the
  // newest HISTORY_MAX ids and at most LIMITS.excluded exclusions.
  stateLoaded: function(ctx, e) {
    ctx.s.history = Model.stringList(e.history, Model.LIMITS.excluded, 64).slice(-HISTORY_MAX)
    ctx.s.excluded = Model.stringList(e.excluded, Model.LIMITS.excluded, 64)
  },

  poolLoaded: function(ctx, e) {
    ctx.s.pool = e.pool && Model.isArray(e.pool.assets) ? e.pool : null
    ensureShowing(ctx)
    spreadRestored(ctx)
  },

  settingsChanged: function(ctx, e) {
    var s = ctx.s
    var prev = s.settings
    var next = Model.normalize(e.settings)
    var first = !s.settingsLoaded
    s.settingsLoaded = true
    s.settings = next
    s.targets = targetsFor(next, s.screens)
    // The first settings to arrive are the saved ones, not a change.
    if (!first && Model.poolKey(next) !== Model.poolKey(prev)) {
      s.history = []
      s.readyQueue = []
      s.fetchQueue = []
      persist(ctx)
    }
    if (!first && next.quality !== prev.quality) s.readyQueue = []
    // Staleness is Service's call: it re-sends poolLoaded once the pool is
    // known good, so nothing is picked from an old pool here.
    if (!first && next.perMonitor !== prev.perMonitor && poolSize(s) > 0) showNext(ctx)
    else spreadRestored(ctx)
  },

  screensChanged: function(ctx, e) {
    var s = ctx.s
    s.screens = Model.stringList(e.screens)
    s.targets = targetsFor(s.settings, s.screens)
    if (s.settings.perMonitor && poolSize(s) > 0) showNext(ctx)
  },

  // A surface that has just been created asks for whatever its screen
  // should be showing; a brand-new per-monitor target gets a pick.
  screenAttached: function(ctx, e) {
    var s = ctx.s
    var a = assignmentFor(s, e.screen)
    if (a && a.path) emit(ctx, { type: "display", target: e.screen, path: a.path, id: a.id || "", mode: "restore", primary: isPrimary(s, e.screen) })
    else if (s.settings.perMonitor && poolSize(s) > 0) showNext(ctx)
  },

  cacheListed: function(ctx, e) {
    ctx.s.cachedFiles = Model.isArray(e.files) ? e.files : []
  },

  gates: function(ctx, e) {
    var s = ctx.s
    var could = s.gates.download
    s.gates = { download: e.download !== false, cacheOnly: e.cacheOnly === true }
    if (!could && s.gates.download) pump(ctx)
  },

  showNext: function(ctx) { showNext(ctx) },

  pump: function(ctx) { pump(ctx) },

  fetched: function(ctx, e) {
    var s = ctx.s
    var job = s.inFlight
    s.inFlight = null
    if (!job || job.id !== e.id) return
    if (job.purpose === "show") displayPhoto(ctx, job.target, e.path, job.id)
    else {
      var next = s.readyQueue.slice()
      next.push({ id: job.id, path: e.path })
      s.readyQueue = next
    }
    pump(ctx)
  },

  // Skip the asset next time round rather than retrying it forever; a
  // "show" request falls back to the cache. The queue waits for a pump
  // (Service retries after backoff) rather than hammering a failing server.
  fetchFailed: function(ctx, e) {
    var s = ctx.s
    var job = s.inFlight
    s.inFlight = null
    if (!job || job.id !== e.id) return
    remember(ctx, job.id)
    if (job.purpose === "show") {
      var cached = pickCached(s, currentIds(s))
      if (cached) displayPhoto(ctx, job.target, cached.path, cached.id)
    }
  },

  decodeFailed: function(ctx, e) {
    var s = ctx.s
    var id = Model.assetIdFromPath(e.path)
    if (id === "") return
    remember(ctx, id)
    emit(ctx, { type: "removeFile", path: e.path })
    s.readyQueue = s.readyQueue.filter(function(r) { return r.id !== id })
    if (currentIds(s).indexOf(id) !== -1) showNext(ctx)
  },

  exclude: function(ctx, e) {
    var s = ctx.s
    var ids = Model.stringList(e.ids)
    if (ids.length === 0) return
    var next = s.excluded.slice()
    for (var i = 0; i < ids.length; i++) if (next.indexOf(ids[i]) === -1) next.push(ids[i])
    s.excluded = next
    persist(ctx)
    showNext(ctx)
  },

  clearExcluded: function(ctx) {
    ctx.s.excluded = []
    persist(ctx)
  },

  external: function(ctx, e) {
    var path = String(e.path || "").trim()
    if (path === "") return
    ctx.s.assignments = { "*": { path: path, id: "" } }
    emit(ctx, { type: "display", target: "*", path: path, id: "", mode: "external", instant: e.instant === true, primary: true })
  },

  restored: function(ctx, e) {
    ctx.s.assignments = { "*": { path: e.path, id: e.id } }
    remember(ctx, e.id)
    emit(ctx, { type: "display", target: "*", path: e.path, id: e.id, mode: "restore", primary: true })
    spreadRestored(ctx)
  }
}
