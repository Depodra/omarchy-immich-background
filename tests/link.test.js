// Table-driven tests for Link.js: the server-link transitions and the
// status ladder that gates() derives from them.
"use strict"
const { test } = require("node:test")
const assert = require("node:assert/strict")
const { load } = require("./load-qml-js.js")
const Link = load("Link.js")
const Model = load("Model.js")

const at = (phase, extra) => Object.assign({ phase, since: "", failures: 0, detail: "" }, extra)

test("transitions", () => {
  const cases = [
    ["keyFound from unconfigured", Link.keyFound(Link.initial()), at("checking")],
    ["keyFound from no-key keeps the note", Link.keyFound(at("no-key", { detail: "x" })), at("checking", { detail: "x" })],
    ["keyFound while online is a no-op", Link.keyFound(at("online")), at("online")],
    ["keyLost clears the outage", Link.keyLost(at("unreachable", { since: "10:00", failures: 3 })), at("no-key")],
    ["checking clears the detail, keeps the outage", Link.checking(at("unreachable", { since: "10:00", failures: 2, detail: "boom" })), at("checking", { since: "10:00", failures: 2 })],
    ["ok resets everything", Link.ok(at("unreachable", { since: "10:00", failures: 5, detail: "boom" })), at("online")],
    ["first server failure starts the outage", Link.failed(at("online"), "server", "10:05"), at("unreachable", { since: "10:05", failures: 1 })],
    ["later server failures keep the first clock", Link.failed(at("unreachable", { since: "10:05", failures: 1 }), "server", "10:09"), at("unreachable", { since: "10:05", failures: 2 })],
    ["server failure without a key stays no-key", Link.failed(at("no-key"), "server", "10:05"), at("no-key", { since: "10:05", failures: 1 })],
    ["auth failure means no key", Link.failed(at("online"), "auth", "10:05", "rejected"), at("no-key", { detail: "rejected" })],
    ["parse failure shows the message, counts no outage", Link.failed(at("checking"), "parse", "10:05", "Not JSON"), at("unreachable", { detail: "Not JSON" })],
    ["unreachable check counts an outage and keeps the message", Link.failed(at("checking"), "server", "10:05", "Connection refused"), at("unreachable", { since: "10:05", failures: 1, detail: "Connection refused" })],
    ["note only changes the detail", Link.note(at("online"), "Enter the server URL"), at("online", { detail: "Enter the server URL" })]
  ]
  for (const [name, got, want] of cases) assert.deepEqual(got, want, name)
})

test("queries: hasKey, keyChecked, ready", () => {
  const s = Model.normalize({ serverUrl: "https://x", albumIds: ["a0000000-0000-4000-8000-00000000000a"] })
  assert.equal(Link.hasKey(Link.initial()), false)
  assert.equal(Link.keyChecked(Link.initial()), false)
  assert.equal(Link.hasKey(at("no-key")), false)
  assert.equal(Link.keyChecked(at("no-key")), true)
  assert.equal(Link.hasKey(at("checking")), true)
  assert.equal(Link.ready(at("checking"), s), true)
  assert.equal(Link.ready(at("no-key"), s), false)
  assert.equal(Link.ready(at("no-key"), Model.normalize({ sharedLinks: ["https://p/share/k"] })), true, "shared links need no key")
  assert.equal(Link.ready(at("online"), Model.normalize({ serverUrl: "https://x" })), false, "no source")
})

// The status ladder: each row is the highest-priority condition present.
const base = { serverUrl: "https://x", albumIds: ["a0000000-0000-4000-8000-00000000000a"], intervalMinutes: 30 }
const args = (link, settings, o = {}) => [link, Model.normalize(Object.assign({}, base, settings)),
  { onBattery: o.onBattery === true }, { metered: o.metered === true }, o.paused === true,
  { size: o.size === undefined ? 12 : o.size, loaded: o.loaded !== false, indexing: o.indexing === true }]
const G = (link, settings, o) => Link.gates(...args(link, settings, o))
const S = (link, settings, o = {}) => Link.statusText(...args(link, settings, o),
  { now: 1000000, nextChangeAt: o.nextChangeAt === undefined ? 1000000 + 5 * 60000 : o.nextChangeAt })

test("statusText ladder keeps today's wording and priority", () => {
  const rows = [
    ["no key beats everything", at("no-key"), {}, { indexing: true, paused: true }, "No API key stored"],
    ["no key is silent for shared-only", at("no-key"), { albumIds: [], sharedLinks: ["https://p/share/k"] }, {}, "12 photos · next in 5 min"],
    ["no key with a shared link and an album needs the key", at("no-key"), { sharedLinks: ["https://p/share/k"] }, {}, "No API key stored"],
    ["no server url", at("checking"), { serverUrl: "", albumIds: [] }, {}, "Not configured"],
    ["server but no source", at("online"), { albumIds: [] }, { indexing: true }, "Choose an album, favourites or a filter"],
    ["connection error", at("unreachable", { detail: "Connection refused" }), {}, { indexing: true }, "Connection refused"],
    ["indexing", at("online"), {}, { indexing: true, size: 0, loaded: false }, "Indexing photos…"],
    ["empty pool", at("online"), {}, { size: 0 }, "No photos match"],
    ["empty pool not yet loaded", at("online"), {}, { size: 0, loaded: false }, "0 photos"],
    ["unreachable", at("unreachable", { since: "10:05", failures: 2 }), {}, { paused: true }, "Server unreachable since 10:05 · 12 photos"],
    ["paused", at("online"), {}, { paused: true, onBattery: true }, "Paused · 12 photos"],
    ["paused on battery", at("online"), { onBattery: "pause" }, { onBattery: true, metered: true }, "Paused on battery · 12 photos"],
    ["battery slow still rotates", at("online"), { onBattery: "slow" }, { onBattery: true }, "12 photos · next in 5 min"],
    ["metered", at("online"), {}, { metered: true }, "Metered connection · showing cached photos"],
    ["metered but allowed", at("online"), { pauseOnMetered: false }, { metered: true }, "12 photos · next in 5 min"],
    ["rotating", at("online"), {}, {}, "12 photos · next in 5 min"],
    ["rotating, change overdue", at("online"), {}, { nextChangeAt: 0 }, "12 photos · next in soon"],
    ["not rotating: no key checked yet", at("unconfigured"), {}, {}, "12 photos"]
  ]
  for (const [name, link, settings, o, want] of rows) assert.equal(S(link, settings, o), want, name)
})

test("gates: rotate, download, cacheOnly", () => {
  const online = G(at("online"), {})
  assert.deepEqual([online.ready, online.rotate, online.download, online.cacheOnly], [true, true, true, false])
  assert.equal(online.intervalMs, 30 * 60000)
  const metered = G(at("online"), {}, { metered: true })
  assert.deepEqual([metered.rotate, metered.download, metered.cacheOnly], [true, false, true])
  const meteredOk = G(at("online"), { pauseOnMetered: false }, { metered: true })
  assert.deepEqual([meteredOk.download, meteredOk.cacheOnly], [true, false])
  const down = G(at("unreachable", { since: "1", failures: 1 }), {})
  assert.deepEqual([down.rotate, down.download, down.cacheOnly], [true, true, true], "an outage rotates through the cache")
  assert.equal(G(at("online"), {}, { paused: true }).rotate, false)
  assert.equal(G(at("online"), {}, { size: 0 }).rotate, false)
  assert.equal(G(at("online"), { onBattery: "pause" }, { onBattery: true }).rotate, false)
  assert.equal(G(at("online"), { onBattery: "slow" }, { onBattery: true }).intervalMs, 60 * 60000)
  assert.equal(G(at("no-key"), {}).rotate, false)
  assert.equal(G(at("no-key"), { albumIds: [], sharedLinks: ["https://p/share/k"] }).rotate, true, "shared links alone need no key, even with a saved URL")
  assert.equal(G(at("no-key"), { sharedLinks: ["https://p/share/k"] }).rotate, false, "an album source still needs the key")
})

test("serverSummary: host plus the most useful thing about the link", () => {
  const s = Model.normalize({ serverUrl: "https://photos.example.com" })
  const rows = [
    [at("online"), Model.normalize({}), null, "not configured"],
    [at("unreachable", { detail: "Connection refused" }), s, null, "photos.example.com · Connection refused"],
    [at("no-key"), s, null, "photos.example.com · no API key"],
    [at("unconfigured"), s, null, "photos.example.com · no API key"],
    [at("checking"), s, null, "photos.example.com"],
    [at("unreachable", { since: "10:05", failures: 1 }), s, null, "photos.example.com · unreachable since 10:05"],
    [at("unreachable", { failures: 1 }), s, null, "photos.example.com"],
    [at("online"), s, null, "photos.example.com · connected"],
    [at("online"), s, { "album.read": true, "asset.read": true }, "photos.example.com · connected"],
    [at("online"), s, { "album.read": true, "person.read": false }, "photos.example.com · connected · 1 optional permission missing"],
    [at("online"), s, { "asset.read": false }, "photos.example.com · connected · missing asset.read"]
  ]
  for (const [link, settings, perms, want] of rows) {
    assert.equal(Link.serverSummary(link, settings, perms), want)
    assert.equal(Link.serverSummaryParts(link, settings, perms).join(" · "), want, "the tile's tokens are the summary")
  }
})

test("serverAttention: flags the Server tile whenever the link is unusable, unless shared links carry the rotation", () => {
  const s = Model.normalize({ serverUrl: "https://photos.example.com" })
  const shared = Model.normalize({ sharedLinks: ["https://p/share/k"] })
  assert.equal(Link.serverAttention(at("online"), Model.normalize({})), true, "no server at all")
  assert.equal(Link.serverAttention(at("online"), s), false)
  assert.equal(Link.serverAttention(at("checking"), s), false)
  assert.equal(Link.serverAttention(at("unconfigured"), s), false, "the key has not been looked up yet")
  assert.equal(Link.serverAttention(at("no-key"), s), true)
  assert.equal(Link.serverAttention(at("unreachable", { since: "10:05" }), s), true)
  assert.equal(Link.serverAttention(at("online", { detail: "Enter an API key" }), s), true)
  assert.equal(Link.serverAttention(at("no-key"), shared), false, "shared-only never needs the server")
  assert.equal(Link.serverAttention(at("no-key", { detail: "Could not reach" }), shared), true, "but an explicit error still shows")
})
