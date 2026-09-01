.pragma library

// Pure logic for the Immich background plugin: settings normalisation,
// option tables for the panel, and the picking rules. No QML state lives
// here so it can be reasoned about (and tested with node) without a
// compositor. ES5 only — this is the QML engine's dialect.

// Reverse-DNS, as the marketplace asks of third-party plugins. The IPC
// target stays the short "immich-background" for the command line.
var PLUGIN_ID = "io.github.depodra.omarchy-immich-background"

// Caps applied on the shell's side of every boundary, independent of the
// limits the scripts apply to what they emit: bytes a state file or a
// script's output may hold before it is parsed, items a list may carry,
// characters a string may keep.
var LIMITS = {
  settingsBytes: 1048576,
  stateBytes: 1048576,
  poolBytes: 16777216,
  uiBytes: 65536,
  albumsBytes: 4194304,
  peopleBytes: 1048576,
  tagsBytes: 4194304,
  ids: 200,
  links: 50,
  albums: 2000,
  people: 1000,
  tags: 5000,
  assets: 20000,
  excluded: 10000,
  field: 200,
  text: 512
}

var UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/
var SHARE_HOST_RE = /^https?:\/\/[A-Za-z0-9.\-]+(:[0-9]+)?$/
var SHARE_KEY_RE = /^[A-Za-z0-9_\-]{1,128}$/

function isUuid(v) { return UUID_RE.test(String(v || "")) }

// A string cut to `max` characters; null and undefined read as "".
function clip(v, max) {
  var s = v === undefined || v === null ? "" : String(v)
  return s.length > max ? s.substring(0, max) : s
}

// A string for display: cut to `max`, with angle brackets swapped for their
// single-quote look-alikes. A Qt Text left in AutoText treats any tag on
// the first line as rich text (and would fetch an <img>), and the shell's
// own components cannot be told otherwise, so nothing a server or a script
// sends can hold a tag by the time it reaches one.
function plain(v, max) {
  return clip(v, max).replace(/</g, "‹").replace(/>/g, "›")
}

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
  captionOverlay: "off",
  notifyOnChange: false,
  // ---- network / cache
  quality: "preview",
  prefetchCount: 2,
  cacheKeep: 30,
  poolRefreshHours: 12,
  insecureTls: false,
  caCertPath: ""
}

// Every API permission the plugin can use, in the order the panel lists
// them, with the feature each one unlocks. `required` ones stop the plugin
// working at all; the rest only remove an option.
var PERMISSIONS = [
  { id: "album.read",     required: true,  feature: "Listing your albums",            without: "Cannot list albums or verify the key" },
  { id: "asset.read",     required: true,  feature: "Indexing photos from every source and filter", without: "Cannot find any photos" },
  { id: "asset.view",     required: true,  feature: "Preview and Full size downloads", without: "Cannot download previews" },
  { id: "asset.download", required: false, feature: "The Original image size (and the full-size fallback)", without: "Original quality unavailable" },
  { id: "user.read",      required: false, feature: "Naming the account in the panel", without: "Account name not shown" },
  { id: "person.read",    required: false, feature: "The People filter",              without: "People filter disabled" },
  { id: "tag.read",       required: false, feature: "The Tags filter",                without: "Tags filter disabled" }
]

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

var CAPTION_POSITIONS = [
  { value: "off",          label: "Off" },
  { value: "bottom-right", label: "Bottom right" },
  { value: "bottom-left",  label: "Bottom left" },
  { value: "top-right",    label: "Top right" },
  { value: "top-left",     label: "Top left" }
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

// Non-empty trimmed strings from `v`: at most maxItems of them, each cut
// to maxLen characters. Anything that is not an array yields [].
function stringList(v, maxItems, maxLen) {
  var out = []
  if (!isArray(v)) return out
  var items = maxItems === undefined ? LIMITS.excluded : maxItems
  var len = maxLen === undefined ? LIMITS.text : maxLen
  for (var i = 0; i < v.length && out.length < items; i++) {
    var s = clip(v[i], len).trim()
    if (s !== "") out.push(s)
  }
  return out
}

function uuidList(v, maxItems) {
  return stringList(v, maxItems, 64).filter(isUuid)
}

function uniqueStrings(list) {
  var out = []
  for (var i = 0; i < list.length; i++) if (out.indexOf(list[i]) === -1) out.push(list[i])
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
    serverUrl: clip(src.serverUrl, LIMITS.text).trim().replace(/\/+$/, ""),
    albumIds: uuidList(src.albumIds, LIMITS.ids),
    includeFavorites: bool(src.includeFavorites, d.includeFavorites),
    notInAlbum: bool(src.notInAlbum, d.notInAlbum),
    sharedLinks: uniqueStrings(stringList(src.sharedLinks, LIMITS.links).map(canonicalSharedLink).filter(function(u) { return u !== "" })),
    personIds: uuidList(src.personIds, LIMITS.ids),
    tagIds: uuidList(src.tagIds, LIMITS.ids),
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
    captionOverlay: oneOf(src.captionOverlay, CAPTION_POSITIONS, d.captionOverlay),
    notifyOnChange: bool(src.notifyOnChange, d.notifyOnChange),
    quality: oneOf(src.quality, QUALITIES, d.quality),
    prefetchCount: clampInt(src.prefetchCount, d.prefetchCount, 1, 20),
    cacheKeep: clampInt(src.cacheKeep, d.cacheKeep, 5, 500),
    poolRefreshHours: clampInt(src.poolRefreshHours, d.poolRefreshHours, 1, 720),
    insecureTls: bool(src.insecureTls, d.insecureTls),
    caCertPath: clip(src.caCertPath, 1024).trim()
  }
}

// ---- what comes back from the scripts, reduced to the shape the plugin
// uses: known fields only, ids that are UUIDs, strings cut with their angle
// brackets neutralised (plain), lists capped. The scripts already emit no
// more than this; these are the shell's own checks, so a script's output is
// never trusted for its shape, size or content.

function finiteInt(v, fallback) {
  var n = parseInt(String(v), 10)
  return isFinite(n) ? n : fallback
}

// An album, person or tag list: [{id, name, count, shared}].
function sanitizeList(raw, maxItems) {
  var out = []
  if (!isArray(raw)) return out
  for (var i = 0; i < raw.length && out.length < maxItems; i++) {
    var item = raw[i]
    if (!item || typeof item !== "object" || !isUuid(item.id)) continue
    out.push({
      id: String(item.id),
      name: plain(item.name, LIMITS.field),
      count: Math.max(0, finiteInt(item.count, 0)),
      shared: item.shared === true
    })
  }
  return out
}

// One pool asset, or null when it is not one.
function sanitizeAsset(raw) {
  if (!raw || typeof raw !== "object" || !isUuid(raw.id)) return null
  var asset = {
    id: String(raw.id),
    w: Math.max(0, finiteInt(raw.w, 0)),
    h: Math.max(0, finiteInt(raw.h, 0)),
    taken: plain(raw.taken, 64),
    city: plain(raw.city, LIMITS.field),
    country: plain(raw.country, LIMITS.field),
    name: plain(raw.name, LIMITS.field),
    album: plain(raw.album, LIMITS.field)
  }
  if (SHARE_HOST_RE.test(String(raw.shareUrl || "")) && SHARE_KEY_RE.test(String(raw.shareKey || ""))) {
    asset.shareUrl = String(raw.shareUrl)
    asset.shareKey = String(raw.shareKey)
  }
  return asset
}

// pool.json as read from disk: { fetchedAt, filterKey, assets } or null.
function sanitizePool(raw) {
  if (!raw || typeof raw !== "object" || !isArray(raw.assets)) return null
  var assets = []
  for (var i = 0; i < raw.assets.length && assets.length < LIMITS.assets; i++) {
    var a = sanitizeAsset(raw.assets[i])
    if (a) assets.push(a)
  }
  return {
    fetchedAt: Math.max(0, finiteInt(raw.fetchedAt, 0)),
    filterKey: clip(raw.filterKey, 65536),
    assets: assets
  }
}

// The permission map: only the ids the plugin knows, each true/false/null.
function sanitizePermissions(raw) {
  if (!raw || typeof raw !== "object") return null
  var out = {}
  for (var i = 0; i < PERMISSIONS.length; i++) {
    var v = raw[PERMISSIONS[i].id]
    out[PERMISSIONS[i].id] = v === true ? true : v === false ? false : null
  }
  return out
}

// The connection check: { ok, version, name, email, error }. The version is
// kept only as three numbers of at most six digits, which is all the script
// emits; anything else is "".
function sanitizeCheck(raw) {
  if (!raw || typeof raw !== "object") return null
  var version = clip(raw.version, 32)
  return {
    ok: raw.ok === true,
    version: /^\d{1,6}\.\d{1,6}\.\d{1,6}$/.test(version) ? version : "",
    name: plain(raw.name, LIMITS.field),
    email: plain(raw.email, LIMITS.field),
    error: plain(raw.error, LIMITS.text)
  }
}

// `perms` is the map from `immich.sh permissions` (true/false/null per id)
// or null before it has run. Unknown reads as allowed so nothing is greyed
// out on a guess; only a definite false gates a feature.
function permitted(perms, id) {
  return !(perms && perms[id] === false)
}

// Rows for the panel readout: {id, feature, required, state} where state is
// "yes", "no" or "unknown".
function permissionRows(perms) {
  return PERMISSIONS.map(function(p) {
    var v = perms ? perms[p.id] : null
    return { id: p.id, feature: p.feature, without: p.without, required: p.required,
      state: v === true ? "yes" : v === false ? "no" : "unknown" }
  })
}

// One line for the Server summary: "" when nothing is missing.
function permissionSummary(perms) {
  if (!perms) return ""
  var missing = PERMISSIONS.filter(function(p) { return perms[p.id] === false })
  if (missing.length === 0) return "all permissions granted"
  var required = missing.filter(function(p) { return p.required })
  if (required.length) return "missing " + required.map(function(p) { return p.id }).join(", ")
  return missing.length + (missing.length === 1 ? " optional permission" : " optional permissions") + " missing"
}

// Image-size choices the key can actually fetch. The current value is kept
// even when it is not permitted so the dropdown still shows what is set.
function qualityOptions(perms, current) {
  return QUALITIES.filter(function(q) {
    return q.value === current || q.value !== "original" || permitted(perms, "asset.download")
  })
}

// Section summaries: the value tokens a settings group shows on its shelf
// tile while it is closed (`*SummaryParts`), and the same joined into one
// line for tooltips and the CLI (`*Summary`). A group with nothing set
// still gets one token, so a tile is never blank.
function shortLabel(label) {
  return String(label).replace(/\s*\(.*$/, "").toLowerCase()
}

function joinParts(parts) { return parts.join(" · ") }

function sourceSummaryParts(settings, albums) {
  var parts = []
  if (settings.albumIds.length) {
    var names = settings.albumIds.map(function(id) {
      var a = albums ? findAsset(albums, id) : null
      return a ? String(a.name) : ""
    }).filter(function(n) { return n !== "" })
    parts.push(names.length === settings.albumIds.length && names.length <= 2 ? names.join(", ")
      : settings.albumIds.length + (settings.albumIds.length === 1 ? " album" : " albums"))
  }
  if (settings.includeFavorites) parts.push("favourites")
  if (settings.notInAlbum) parts.push("loose photos")
  if (settings.sharedLinks.length) parts.push(settings.sharedLinks.length + (settings.sharedLinks.length === 1 ? " shared link" : " shared links"))
  return parts.length ? parts : ["nothing selected"]
}

function sourceSummary(settings, albums) { return joinParts(sourceSummaryParts(settings, albums)) }

function filterSummaryParts(settings) {
  var parts = []
  if (settings.personIds.length) parts.push(settings.personIds.length + (settings.personIds.length === 1 ? " person" : " people"))
  if (settings.tagIds.length) parts.push(settings.tagIds.length + (settings.tagIds.length === 1 ? " tag" : " tags"))
  if (settings.minRating > 0) parts.push(settings.minRating + "+ stars")
  if (settings.takenAfter !== "" || settings.takenBefore !== "")
    parts.push((settings.takenAfter || "…") + " – " + (settings.takenBefore || "…"))
  if (settings.landscapeOnly) parts.push("landscape")
  return parts.length ? parts : ["none"]
}

function filterSummary(settings) { return joinParts(filterSummaryParts(settings)) }

function rotationSummaryParts(settings) {
  var parts = [labelFor(INTERVALS, String(settings.intervalMinutes)).toLowerCase(), labelFor(ORDERS, settings.order).toLowerCase()]
  if (settings.onBattery === "slow") parts.push("slower on battery")
  else if (settings.onBattery === "pause") parts.push("paused on battery")
  return parts
}

function rotationSummary(settings) { return joinParts(rotationSummaryParts(settings)) }

function displaySummaryParts(settings) {
  var parts = [settings.fillMode === "fit" ? "fit" : "crop", shortLabel(labelFor(TRANSITIONS, settings.transition))]
  if (settings.kenBurns) parts.push("Ken Burns")
  if (settings.perMonitor) parts.push("per screen")
  if (settings.captionOverlay !== "off") parts.push("caption")
  return parts
}

function displaySummary(settings) { return joinParts(displaySummaryParts(settings)) }

// The lines drawn over the photo when the caption overlay is on: place and
// date, the file name, the album. Empty lines are dropped; an asset with
// nothing known about it yields [].
function overlayLines(asset, formatDate) {
  if (!asset) return []
  var lines = []
  var first = [placeOf(asset), formatTaken(asset, formatDate)].filter(function(x) { return x !== "" }).join(" · ")
  if (first) lines.push(first)
  if (asset.name) lines.push(String(asset.name))
  if (asset.album) lines.push(String(asset.album))
  return lines
}

function downloadSummaryParts(settings) {
  return [shortLabel(labelFor(QUALITIES, settings.quality)), settings.prefetchCount + " ahead"]
}

function downloadSummary(settings) { return joinParts(downloadSummaryParts(settings)) }

// A shared link pasted from Immich: https://host[:port]/share/<key>, with
// any path before /share/ and anything after the key ignored. Returns
// { url, key } with the server base URL, or null when it is not one. The
// host and the key must satisfy the same rules immich.sh applies, so a
// link the panel accepts is never one the script then refuses.
function parseSharedLink(text) {
  var s = String(text || "").trim()
  var m = /^(https?:\/\/[^\/\s]+)(?:\/[^\s?#]*)?\/share\/([A-Za-z0-9_\-]+)\/?(?:[?#].*)?$/.exec(s)
  if (!m || !SHARE_HOST_RE.test(m[1]) || !SHARE_KEY_RE.test(m[2])) return null
  return { url: m[1], key: m[2] }
}

// The one form a shared link is stored and sent in, "https://host/share/<key>",
// or "" when the text is not a shared link.
function canonicalSharedLink(text) {
  var p = parseSharedLink(text)
  return p ? p.url + "/share/" + p.key : ""
}

// A share key as the panel shows it: enough to tell links apart, not
// enough to use.
function maskKey(key) {
  var k = String(key || "")
  return k.length > 6 ? k.substring(0, 4) + "…" : "…"
}

// True when there is at least one source of photos to draw from. Filters
// alone (rating, people, tags, dates) make the whole library the source.
// Sources and filters that need the API (and so a key), as opposed to
// shared links, which authenticate themselves.
function needsServer(settings) {
  return settings.albumIds.length > 0 || settings.includeFavorites || settings.notInAlbum
    || settings.personIds.length > 0 || settings.tagIds.length > 0
    || settings.minRating > 0 || settings.takenAfter !== "" || settings.takenBefore !== ""
}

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
  var dot = name.indexOf(".")
  if (dot === -1) return ""
  var id = name.substring(0, dot)
  return isUuid(id) ? id : ""
}

// The asset id of one of our own downloads: `dir/<uuid>.<ext>` exactly —
// directly in the cache directory, no further path segments (so no `..`),
// named for an asset — or "" for anything else. Every path a script or a
// symlink hands back is admitted to the cache through this.
function cachedAssetId(path, dir) {
  var s = String(path || ""), d = String(dir || "")
  if (d === "" || s.indexOf(d + "/") !== 0) return ""
  var rest = s.substring(d.length + 1)
  if (rest === "" || rest.indexOf("/") !== -1) return ""
  return assetIdFromPath(rest)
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
// "City, Country" from whatever parts the asset has, or "".
function placeOf(asset) {
  return [asset.city, asset.country].filter(function(p) { return p && String(p) !== "" }).join(", ")
}

function caption(asset, formatDate) {
  if (!asset) return ""
  var parts = []
  var place = placeOf(asset)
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
