.pragma library

// Pure logic for the Immich background plugin: settings normalisation,
// option tables for the panel, and the picking rules. No QML state lives
// here so it can be reasoned about (and tested with node) without a
// compositor. ES5 only — this is the QML engine's dialect.

var PLUGIN_ID = "immich-background"

var DEFAULTS = {
  serverUrl: "",
  // ---- sources
  albumIds: [],
  includeFavorites: false,
  notInAlbum: false,
  sharedLinks: [],
  // ---- filters (applied to every source)
  personIds: [],
  tagIds: [],
  minRating: 0,
  takenAfter: "",
  takenBefore: "",
  landscapeOnly: true,
  // ---- rotation
  intervalMinutes: 30,
  order: "random",
  onBattery: "slow",
  skipWhenHidden: true,
  changeOnWake: false,
  pauseOnMetered: true,
  // ---- display
  transition: "fade",
  transitionMs: 800,
  fillMode: "crop",
  kenBurns: false,
  perMonitor: false,
  lockScreen: "follow",
  notifyOnChange: false,
  // ---- network / cache
  quality: "preview",
  prefetchCount: 2,
  cacheKeep: 30,
  poolRefreshHours: 12,
  insecureTls: false,
  caCertPath: ""
}

var TRANSITIONS = [
  { value: "fade",  label: "Crossfade" },
  { value: "slide", label: "Slide in from the right" },
  { value: "wipe",  label: "Wipe left to right" },
  { value: "zoom",  label: "Zoom and fade" },
  { value: "none",  label: "Instant (no animation)" }
]

var INTERVALS = [
  { value: "1",    label: "Every minute" },
  { value: "5",    label: "Every 5 minutes" },
  { value: "10",   label: "Every 10 minutes" },
  { value: "15",   label: "Every 15 minutes" },
  { value: "30",   label: "Every 30 minutes" },
  { value: "60",   label: "Every hour" },
  { value: "120",  label: "Every 2 hours" },
  { value: "240",  label: "Every 4 hours" },
  { value: "1440", label: "Once a day" }
]

var DURATIONS = [
  { value: "300",  label: "Quick (0.3s)" },
  { value: "600",  label: "Brisk (0.6s)" },
  { value: "800",  label: "Normal (0.8s)" },
  { value: "1200", label: "Relaxed (1.2s)" },
  { value: "2000", label: "Slow (2s)" }
]

var QUALITIES = [
  { value: "preview",  label: "Preview (~1440px, lightest)" },
  { value: "fullsize", label: "Full size (server-rendered)" },
  { value: "original", label: "Original file" }
]

var BATTERY = [
  { value: "normal", label: "Rotate as usual" },
  { value: "slow",   label: "Rotate half as often" },
  { value: "pause",  label: "Pause rotation" }
]

var ORDERS = [
  { value: "random", label: "Shuffle" },
  { value: "newest", label: "Newest first" },
  { value: "oldest", label: "Oldest first" }
]

var FILL_MODES = [
  { value: "crop", label: "Fill the screen (crop)" },
  { value: "fit",  label: "Fit whole photo, soft backdrop" }
]

var LOCK_MODES = [
  { value: "follow", label: "Same photo as the desktop" },
  { value: "fixed",  label: "Keep a fixed lock-screen image" }
]

var RATINGS = [
  { value: "0", label: "Any rating" },
  { value: "1", label: "1 star or more" },
  { value: "2", label: "2 stars or more" },
  { value: "3", label: "3 stars or more" },
  { value: "4", label: "4 stars or more" },
  { value: "5", label: "5 stars only" }
]

var PREFETCH = [
  { value: "1",  label: "1 photo ahead" },
  { value: "2",  label: "2 photos ahead" },
  { value: "5",  label: "5 photos ahead" },
  { value: "10", label: "10 photos ahead" },
  { value: "20", label: "20 photos ahead (offline stash)" }
]

function isArray(v) {
  return Object.prototype.toString.call(v) === "[object Array]" || (v && typeof v.length === "number" && typeof v !== "string")
}

function stringList(v) {
  var out = []
  if (!isArray(v)) return out
  for (var i = 0; i < v.length; i++) {
    var s = String(v[i] || "").trim()
    if (s !== "") out.push(s)
  }
  return out
}

function clampInt(v, fallback, min, max) {
  var n = parseInt(String(v), 10)
  if (!isFinite(n)) n = fallback
  if (n < min) n = min
  if (n > max) n = max
  return n
}

function bool(v, fallback) {
  if (v === undefined || v === null) return fallback
  return v === true || String(v) === "true"
}

function oneOf(v, table, fallback) {
  var s = String(v || "")
  for (var i = 0; i < table.length; i++) if (table[i].value === s) return s
  return fallback
}

// "YYYY-MM-DD" or empty; anything else is dropped rather than sent to the API.
function dateString(v) {
  var s = String(v || "").trim()
  return /^\d{4}-\d{2}-\d{2}$/.test(s) ? s : ""
}

function normalize(raw) {
  var src = raw || {}
  var d = DEFAULTS
  return {
    serverUrl: String(src.serverUrl || "").trim().replace(/\/+$/, ""),
    albumIds: stringList(src.albumIds),
    includeFavorites: bool(src.includeFavorites, d.includeFavorites),
    notInAlbum: bool(src.notInAlbum, d.notInAlbum),
    sharedLinks: stringList(src.sharedLinks).filter(function(u) { return parseSharedLink(u) !== null }),
    personIds: stringList(src.personIds),
    tagIds: stringList(src.tagIds),
    minRating: clampInt(src.minRating, d.minRating, 0, 5),
    takenAfter: dateString(src.takenAfter),
    takenBefore: dateString(src.takenBefore),
    landscapeOnly: bool(src.landscapeOnly, d.landscapeOnly),
    intervalMinutes: clampInt(src.intervalMinutes, d.intervalMinutes, 1, 10080),
    order: oneOf(src.order, ORDERS, d.order),
    onBattery: oneOf(src.onBattery, BATTERY, d.onBattery),
    skipWhenHidden: bool(src.skipWhenHidden, d.skipWhenHidden),
    changeOnWake: bool(src.changeOnWake, d.changeOnWake),
    pauseOnMetered: bool(src.pauseOnMetered, d.pauseOnMetered),
    transition: oneOf(src.transition, TRANSITIONS, d.transition),
    transitionMs: clampInt(src.transitionMs, d.transitionMs, 0, 10000),
    fillMode: oneOf(src.fillMode, FILL_MODES, d.fillMode),
    kenBurns: bool(src.kenBurns, d.kenBurns),
    perMonitor: bool(src.perMonitor, d.perMonitor),
    lockScreen: oneOf(src.lockScreen, LOCK_MODES, d.lockScreen),
    notifyOnChange: bool(src.notifyOnChange, d.notifyOnChange),
    quality: oneOf(src.quality, QUALITIES, d.quality),
    prefetchCount: clampInt(src.prefetchCount, d.prefetchCount, 1, 20),
    cacheKeep: clampInt(src.cacheKeep, d.cacheKeep, 5, 500),
    poolRefreshHours: clampInt(src.poolRefreshHours, d.poolRefreshHours, 1, 720),
    insecureTls: bool(src.insecureTls, d.insecureTls),
    caCertPath: String(src.caCertPath || "").trim()
  }
}

// A shared link pasted from Immich: https://host/share/<key>. Returns
// { url, key } with the server base URL, or null when it is not one.
function parseSharedLink(text) {
  var s = String(text || "").trim()
  var m = /^(https?:\/\/[^\/\s]+)(?:\/[^\s?#]*)?\/share\/([A-Za-z0-9_\-]+)\/?(?:[?#].*)?$/.exec(s)
  if (!m) return null
  return { url: m[1], key: m[2] }
}

// True when there is at least one source of photos to draw from. Filters
// alone (rating, people, tags, dates) make the whole library the source.
function hasSource(settings) {
  return settings.albumIds.length > 0 || settings.includeFavorites || settings.notInAlbum
    || settings.sharedLinks.length > 0 || settings.personIds.length > 0 || settings.tagIds.length > 0
    || settings.minRating > 0 || settings.takenAfter !== "" || settings.takenBefore !== ""
}

function configured(settings) {
  return (settings.serverUrl !== "" && hasSource(settings)) || settings.sharedLinks.length > 0
}

// The subset of settings that decides which photos are in the pool. The
// script receives it verbatim; a change to any of it rebuilds the pool.
function poolFilters(settings) {
  return {
    albumIds: settings.albumIds,
    includeFavorites: settings.includeFavorites,
    notInAlbum: settings.notInAlbum,
    sharedLinks: settings.sharedLinks,
    personIds: settings.personIds,
    tagIds: settings.tagIds,
    minRating: settings.minRating,
    takenAfter: settings.takenAfter,
    takenBefore: settings.takenBefore,
    landscapeOnly: settings.landscapeOnly
  }
}

function poolKey(settings) {
  return JSON.stringify(poolFilters(settings))
}

function poolStale(pool, settings, nowSec) {
  if (!pool || !isArray(pool.assets)) return true
  if (String(pool.filterKey || "") !== poolKey(settings)) return true
  var age = nowSec - (parseInt(String(pool.fetchedAt), 10) || 0)
  return age > settings.poolRefreshHours * 3600 || age < 0
}

// Milliseconds between changes, after the battery rule. 0 = do not tick.
function intervalMs(settings, onBattery) {
  var ms = settings.intervalMinutes * 60000
  if (!onBattery) return ms
  if (settings.onBattery === "pause") return 0
  if (settings.onBattery === "slow") return ms * 2
  return ms
}

function takenMs(asset) {
  var t = Date.parse(String(asset && asset.taken || ""))
  return isFinite(t) ? t : 0
}

function sortedForOrder(assets, order) {
  var list = assets.slice()
  if (order === "newest") list.sort(function(a, b) { return takenMs(b) - takenMs(a) })
  else if (order === "oldest") list.sort(function(a, b) { return takenMs(a) - takenMs(b) })
  return list
}

// Picks `count` distinct asset ids. Random order avoids the recent history
// and the exclusion list; a sequential order walks the sorted list from the
// last shown id. When every asset is recent the history is ignored, except
// for whatever is on screen right now (`avoid`).
function pickIds(assets, history, excluded, avoid, count, order, rand) {
  var out = []
  if (!isArray(assets) || assets.length === 0 || count <= 0) return out
  var banned = {}
  for (var e = 0; e < excluded.length; e++) banned[excluded[e]] = true
  var avoidSet = {}
  for (var a = 0; a < avoid.length; a++) avoidSet[avoid[a]] = true
  var allowed = assets.filter(function(x) { return x && x.id && !banned[String(x.id)] })
  if (allowed.length === 0) return out

  if (order !== "random") {
    var sorted = sortedForOrder(allowed, order)
    var last = history.length ? history[history.length - 1] : ""
    var start = 0
    for (var s = 0; s < sorted.length; s++) if (String(sorted[s].id) === last) { start = s + 1; break }
    for (var k = 0; k < sorted.length && out.length < count; k++) {
      var cand = String(sorted[(start + k) % sorted.length].id)
      if (!avoidSet[cand] || sorted.length <= count) out.push(cand)
    }
    return out
  }

  var seen = {}
  for (var h = 0; h < history.length; h++) seen[history[h]] = true
  var fresh = allowed.filter(function(x) { return !seen[String(x.id)] && !avoidSet[String(x.id)] })
  if (fresh.length < count) fresh = allowed.filter(function(x) { return !avoidSet[String(x.id)] })
  if (fresh.length === 0) fresh = allowed
  while (out.length < count && fresh.length > 0) {
    var index = Math.floor(rand() * fresh.length)
    if (index >= fresh.length) index = fresh.length - 1
    out.push(String(fresh[index].id))
    fresh.splice(index, 1)
  }
  return out
}

function pushHistory(history, id, max) {
  var out = history.filter(function(h) { return h !== id })
  out.push(id)
  while (out.length > max) out.shift()
  return out
}

function findAsset(assets, id) {
  if (!isArray(assets)) return null
  for (var i = 0; i < assets.length; i++) if (String(assets[i].id) === String(id)) return assets[i]
  return null
}

function albumOptions(albums) {
  var out = []
  if (!isArray(albums)) return out
  for (var i = 0; i < albums.length; i++) {
    var a = albums[i]
    var count = parseInt(String(a.count), 10) || 0
    out.push({
      value: String(a.id),
      label: String(a.name || a.id),
      description: count + (count === 1 ? " item" : " items") + (a.shared ? " · shared" : "")
    })
  }
  return out
}

function namedOptions(list, countLabel) {
  var out = []
  if (!isArray(list)) return out
  for (var i = 0; i < list.length; i++) {
    var item = list[i]
    var count = parseInt(String(item.count), 10)
    out.push({
      value: String(item.id),
      label: String(item.name || item.id),
      description: isFinite(count) && countLabel ? count + " " + countLabel : ""
    })
  }
  return out
}

function labelFor(table, value) {
  for (var i = 0; i < table.length; i++) if (table[i].value === String(value)) return table[i].label
  return String(value)
}

function fileName(path) {
  var s = String(path || "")
  var slash = s.lastIndexOf("/")
  return slash === -1 ? s : s.substring(slash + 1)
}

function assetIdFromPath(path) {
  var name = fileName(path)
  var m = /^([0-9a-fA-F-]{36})\./.exec(name)
  return m ? m[1] : ""
}

// Tolerant JSON read for the plugin's own state files.
function parseJson(raw) {
  var text = String(raw || "").trim()
  if (text === "") return null
  try { return JSON.parse(text) } catch (e) { return null }
}

function formatCountdown(msLeft) {
  if (msLeft <= 0) return "soon"
  var mins = Math.round(msLeft / 60000)
  if (mins < 1) return "under a minute"
  if (mins < 60) return mins + " min"
  var hours = Math.floor(mins / 60)
  var rem = mins % 60
  return rem ? hours + " h " + rem + " min" : hours + " h"
}

function formatTaken(asset, formatDate) {
  var ms = takenMs(asset)
  return ms ? formatDate(new Date(ms)) : ""
}

// "Lisbon, Portugal · 12 Mar 2024" style caption for a pool asset.
function caption(asset, formatDate) {
  if (!asset) return ""
  var parts = []
  var place = [asset.city, asset.country].filter(function(p) { return p && String(p) !== "" }).join(", ")
  if (place) parts.push(place)
  var when = formatTaken(asset, formatDate)
  if (when) parts.push(when)
  if (parts.length === 0 && asset.name) parts.push(String(asset.name))
  return parts.join(" · ")
}

// Where this photo lives in the Immich web app.
function photoUrl(serverUrl, asset) {
  if (!asset) return ""
  if (asset.shareUrl && asset.shareKey) return String(asset.shareUrl) + "/share/" + String(asset.shareKey) + "/photos/" + String(asset.id)
  if (!serverUrl) return ""
  return String(serverUrl) + "/photos/" + String(asset.id)
}

// Exponential backoff for a failing server: 30s, 60s, ... capped at 10 min.
function backoffMs(failures) {
  var n = Math.max(0, failures - 1)
  return Math.min(600000, 30000 * Math.pow(2, n))
}

function formatClock(date) {
  function two(n) { return (n < 10 ? "0" : "") + n }
  return two(date.getHours()) + ":" + two(date.getMinutes())
}
