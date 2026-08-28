.pragma library

// Pure logic for the Immich background plugin: settings normalisation,
// option tables for the panel, and the picking rules. No QML state lives
// here so it can be reasoned about (and tested) without a compositor.

var PLUGIN_ID = "immich-background"

var DEFAULTS = {
  serverUrl: "",
  albumIds: [],
  intervalMinutes: 30,
  transition: "fade",
  transitionMs: 800,
  quality: "preview",
  onBattery: "slow",
  landscapeOnly: true,
  includeFavorites: false,
  poolRefreshHours: 12,
  cacheKeep: 30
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

function oneOf(v, table, fallback) {
  var s = String(v || "")
  for (var i = 0; i < table.length; i++) if (table[i].value === s) return s
  return fallback
}

function normalize(raw) {
  var src = raw || {}
  return {
    serverUrl: String(src.serverUrl || "").trim().replace(/\/+$/, ""),
    albumIds: stringList(src.albumIds),
    intervalMinutes: clampInt(src.intervalMinutes, DEFAULTS.intervalMinutes, 1, 10080),
    transition: oneOf(src.transition, TRANSITIONS, DEFAULTS.transition),
    transitionMs: clampInt(src.transitionMs, DEFAULTS.transitionMs, 0, 10000),
    quality: oneOf(src.quality, QUALITIES, DEFAULTS.quality),
    onBattery: oneOf(src.onBattery, BATTERY, DEFAULTS.onBattery),
    landscapeOnly: src.landscapeOnly === undefined || src.landscapeOnly === null ? DEFAULTS.landscapeOnly : (src.landscapeOnly === true || String(src.landscapeOnly) === "true"),
    includeFavorites: src.includeFavorites === true || String(src.includeFavorites) === "true",
    poolRefreshHours: clampInt(src.poolRefreshHours, DEFAULTS.poolRefreshHours, 1, 720),
    cacheKeep: clampInt(src.cacheKeep, DEFAULTS.cacheKeep, 5, 500)
  }
}

function sameSettings(a, b) {
  return JSON.stringify(normalize(a)) === JSON.stringify(normalize(b))
}

// Locate this plugin's entry in shell.json: a bar layout slot first, then the
// top-level plugins[] list. Returns the raw entry (or null).
function findEntry(config, id) {
  if (!config || typeof config !== "object") return null
  var bar = config.bar || {}
  var layout = bar.layout || {}
  var sections = ["left", "center", "right"]
  for (var s = 0; s < sections.length; s++) {
    var arr = layout[sections[s]] || []
    for (var i = 0; i < arr.length; i++) {
      var e = arr[i]
      if (typeof e === "string" && e === id) return { id: id }
      if (e && typeof e === "object" && String(e.id || "").replace(/#.*$/, "") === id) return e
    }
  }
  var plugins = config.plugins || []
  for (var p = 0; p < plugins.length; p++) {
    var pe = plugins[p]
    if (typeof pe === "string" && pe === id) return { id: id }
    if (pe && typeof pe === "object" && String(pe.id || "") === id) return pe
  }
  return null
}

function configured(settings) {
  return settings.serverUrl !== "" && (settings.albumIds.length > 0 || settings.includeFavorites)
}

// Milliseconds between changes, after the battery rule is applied. Returns 0
// when rotation should not tick at all.
function intervalMs(settings, onBattery) {
  var ms = settings.intervalMinutes * 60000
  if (!onBattery) return ms
  if (settings.onBattery === "pause") return 0
  if (settings.onBattery === "slow") return ms * 2
  return ms
}

// The pool on disk is reusable when it was built for the same albums and
// orientation rule and is younger than the refresh window.
function poolStale(pool, settings, nowSec) {
  if (!pool || !isArray(pool.assets)) return true
  var ids = stringList(pool.albumIds).slice().sort().join(",")
  if (ids !== settings.albumIds.slice().sort().join(",")) return true
  if ((pool.landscape === true) !== settings.landscapeOnly) return true
  if ((pool.favorites === true) !== settings.includeFavorites) return true
  var age = nowSec - (parseInt(String(pool.fetchedAt), 10) || 0)
  return age > settings.poolRefreshHours * 3600 || age < 0
}

// Random pick that avoids the recent history. When every asset has been shown
// recently the history is ignored, except for the one currently on screen.
function pickNext(assets, history, rand) {
  if (!isArray(assets) || assets.length === 0) return ""
  var seen = {}
  for (var h = 0; h < history.length; h++) seen[history[h]] = true
  var fresh = []
  for (var i = 0; i < assets.length; i++) {
    var id = String(assets[i].id || "")
    if (id !== "" && !seen[id]) fresh.push(id)
  }
  if (fresh.length === 0) {
    var last = history.length ? history[history.length - 1] : ""
    for (var j = 0; j < assets.length; j++) {
      var cid = String(assets[j].id || "")
      if (cid !== "" && cid !== last) fresh.push(cid)
    }
    if (fresh.length === 0) fresh.push(String(assets[0].id || ""))
  }
  var index = Math.floor(rand() * fresh.length)
  if (index >= fresh.length) index = fresh.length - 1
  return fresh[index]
}

function pushHistory(history, id, max) {
  var out = history.filter(function(h) { return h !== id })
  out.push(id)
  while (out.length > max) out.shift()
  return out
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
