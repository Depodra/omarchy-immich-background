.pragma library
.import "Model.js" as Model

// The server link as one value: is Immich usable right now, and if not,
// why. Service.qml holds one `link` and moves it through the transitions
// below from ImmichClient results; everything that used to re-derive the
// answer (status line, rotation, download gate, panel summary) reads
// gates() instead.
//
//   { phase, since, failures, detail }
//   phase:    unconfigured  the key has not been looked up yet
//             no-key        no key stored, or the server rejected it
//             checking      a key exists; the server is not verified yet
//             online        the last call succeeded
//             unreachable   the last call failed
//   since:    clock text of the first failure in the current outage, or ""
//   failures: consecutive server failures, drives Model.backoffMs
//   detail:   the connection error to show, or ""

function initial() {
  return { phase: "unconfigured", since: "", failures: 0, detail: "" }
}

function make(phase, since, failures, detail) {
  return { phase: phase, since: String(since || ""), failures: failures || 0, detail: String(detail || "") }
}

// ------------------------------------------------------------ transitions

// A key turned up in the keyring: the server is worth checking.
function keyFound(link) {
  if (link.phase === "unconfigured" || link.phase === "no-key") return make("checking", link.since, link.failures, link.detail)
  return link
}

// The keyring is empty, the key was forgotten, or the server said exit 3.
function keyLost(link) {
  return make("no-key", "", 0, link.detail)
}

// A connection check is about to run; the previous error is stale.
function checking(link) {
  return make("checking", link.since, link.failures, "")
}

function ok(link) {
  return make("online", "", 0, "")
}

// reason: "server"  a call timed out or the server answered with an error;
//                   counts towards backoff and marks the outage start.
//                   detail, when given, is shown as the connection error
//         "auth"    the key was rejected
//         anything else (bad JSON, usage): the link is unusable but no
//                   outage is counted
function failed(link, reason, clock, detail) {
  if (reason === "auth") return make("no-key", "", 0, detail || link.detail)
  if (reason === "server") {
    var phase = link.phase === "no-key" ? "no-key" : "unreachable"
    return make(phase, link.since || clock, link.failures + 1, detail || link.detail)
  }
  return make("unreachable", link.since, link.failures, detail || link.detail)
}

// A message for the Server section that is not a server result (input
// validation, keyring trouble).
function note(link, detail) {
  return make(link.phase, link.since, link.failures, detail)
}

// ------------------------------------------------------------ queries

function hasKey(link) {
  return link.phase !== "unconfigured" && link.phase !== "no-key"
}

function keyChecked(link) {
  return link.phase !== "unconfigured"
}

// Shared links carry their own key, so a configuration made only of them
// works without an API key even when a server URL is saved.
function sharedOnly(settings) {
  return settings.sharedLinks.length > 0 && !Model.needsServer(settings)
}

function ready(link, settings) {
  return Model.configured(settings) && (hasKey(link) || sharedOnly(settings))
}

// What the plugin may do right now.
//   power:   { onBattery }
//   network: { metered }
//   pool:    { size, loaded, indexing }
function gates(link, settings, power, network, paused, pool) {
  var isReady = ready(link, settings)
  var networkPaused = network.metered === true && settings.pauseOnMetered
  var intervalMs = Model.intervalMs(settings, power.onBattery === true)
  return {
    ready: isReady,
    rotate: isReady && !paused && intervalMs > 0 && pool.size > 0,
    intervalMs: intervalMs,
    download: !networkPaused,
    cacheOnly: networkPaused || link.phase === "unreachable"
  }
}

// The one status line for the current gates. Priority order and wording
// are the contract with the bar tooltip and `omarchy-shell
// immich-background status`. clock: { now, nextChangeAt } for the countdown.
// Kept apart from gates() so the countdown clock does not feed back into
// the rotation decision.
function statusText(link, settings, power, network, paused, pool, clock) {
  var g = gates(link, settings, power, network, paused, pool)
  var networkPaused = !g.download
  var rotate = g.rotate
  if (link.phase === "no-key" && !sharedOnly(settings)) return "No API key stored"
  if (!Model.configured(settings)) return settings.serverUrl === "" ? "Not configured" : "Choose an album, favourites or a filter"
  if (link.detail !== "") return link.detail
  if (pool.indexing) return "Indexing photos…"
  if (pool.loaded && pool.size === 0) return "No photos match"
  if (link.phase === "unreachable") return "Server unreachable since " + link.since + " · " + pool.size + " photos"
  if (paused) return "Paused · " + pool.size + " photos"
  if (power.onBattery === true && settings.onBattery === "pause") return "Paused on battery · " + pool.size + " photos"
  if (networkPaused) return "Metered connection · showing cached photos"
  if (rotate) return pool.size + " photos · next in " + Model.formatCountdown(clock.nextChangeAt - clock.now)
  return pool.size + " photos"
}

// The Server tile's value tokens: host, then the most useful thing about
// the link. perms is the permission map or null. serverSummary() is the
// same joined into one line.
function serverSummaryParts(link, settings, perms) {
  if (settings.serverUrl === "") return ["not configured"]
  var host = settings.serverUrl.replace(/^https?:\/\//, "")
  if (link.detail !== "") return [host, link.detail]
  if (!hasKey(link)) return [host, "no API key"]
  if (link.phase === "unreachable") return link.since !== "" ? [host, "unreachable since " + link.since] : [host]
  if (link.phase !== "online") return [host]
  var parts = [host, "connected"]
  var p = Model.permissionSummary(perms)
  if (p !== "" && p !== "all permissions granted") parts.push(p)
  return parts
}

function serverSummary(link, settings, perms) {
  return serverSummaryParts(link, settings, perms).join(" · ")
}

// Whether the Server group needs the user's attention: no usable link and
// nothing to fall back on. A shared-only configuration only cares about an
// explicit error, since it never needs the server.
function serverAttention(link, settings) {
  if (link.detail !== "") return true
  if (sharedOnly(settings)) return false
  return settings.serverUrl === "" || link.phase === "unreachable" || link.phase === "no-key"
}
