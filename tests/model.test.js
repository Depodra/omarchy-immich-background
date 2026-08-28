// Smoke tests for Model.js: settings normalisation and photo picking.
"use strict"
const { test } = require("node:test")
const assert = require("node:assert/strict")
const m = require("./load-qml-js.js").load("Model.js")

test("normalize clamps, trims and falls back", () => {
  const s = m.normalize({ serverUrl: "https://x/", albumIds: ["a", " b "], intervalMinutes: "5", transition: "nope", landscapeOnly: "false", takenAfter: "bad", minRating: 9 })
  assert.deepEqual(s.albumIds, ["a", "b"]); assert.equal(s.serverUrl, "https://x")
  assert.equal(s.intervalMinutes, 5); assert.equal(s.transition, "fade"); assert.equal(s.landscapeOnly, false)
  assert.equal(s.takenAfter, ""); assert.equal(s.minRating, 5)
  assert.equal("openSections" in m.normalize({ openSections: ["server"] }), false, "panel layout is not a setting")
})

const A = [{ id: "1", taken: "2024-01-01" }, { id: "2", taken: "2022-01-01" }, { id: "3", taken: "2023-01-01" }]
test("pickIds avoids history until exhausted, honours excluded and order", () => {
  assert.deepEqual(m.pickIds(A, ["1", "2"], [], [], 1, "random", () => 0.5), ["3"])
  assert.deepEqual(m.pickIds(A, ["1", "2", "3"], [], ["3"], 1, "random", () => 0.9), ["2"])
  assert.deepEqual(m.pickIds(A, [], ["1"], [], 5, "random", () => 0), ["2", "3"])
  assert.deepEqual(m.pickIds(A, ["1"], [], [], 2, "newest", () => 0), ["3", "2"])
  assert.deepEqual(m.pickIds(A, [], [], [], 2, "oldest", () => 0), ["2", "3"])
})

test("poolStale, intervalMs, parseSharedLink, configured, backoffMs, caption", () => {
  const s = m.normalize({ serverUrl: "https://x", albumIds: ["a"], intervalMinutes: 10, onBattery: "slow" })
  assert.equal(m.poolStale(null, s, 0), true)
  assert.equal(m.poolStale({ fetchedAt: 100, filterKey: m.poolKey(s), assets: [] }, s, 200), false)
  assert.equal(m.poolStale({ fetchedAt: 100, filterKey: "other", assets: [] }, s, 200), true)
  assert.equal(m.intervalMs(s, false), 600000); assert.equal(m.intervalMs(s, true), 1200000)
  assert.deepEqual(m.parseSharedLink("https://p.example.com/share/AbC_1?x=1"), { url: "https://p.example.com", key: "AbC_1" })
  assert.equal(m.parseSharedLink("https://p.example.com/albums/1"), null)
  assert.equal(m.configured(m.normalize({ sharedLinks: ["https://p/share/k"] })), true)
  assert.equal(m.configured(m.normalize({ serverUrl: "https://x" })), false)
  assert.ok(m.backoffMs(1) < m.backoffMs(4))
  assert.equal(m.caption({ city: "Oslo", country: "Norway", taken: "2025-05-20T10:00:00Z" }, d => "20/5/25"), "Oslo, Norway · 20/5/25")
})

test("overlayLines: place · date, file name, album; nothing for missing assets", () => {
  const fmt = () => "20 May 2025"
  assert.deepEqual(m.overlayLines({ city: "Oslo", country: "Norway", taken: "2025-05-20T10:00:00Z", name: "x.jpg", album: "Trips" }, fmt),
    ["Oslo, Norway · 20 May 2025", "x.jpg", "Trips"])
  assert.deepEqual(m.overlayLines({ name: "x.jpg" }, fmt), ["x.jpg"])
  assert.deepEqual(m.overlayLines(null, fmt), [])
  assert.equal(m.normalize({ captionOverlay: "nope" }).captionOverlay, "off")
  assert.equal(m.normalize({ captionOverlay: "top-left" }).captionOverlay, "top-left")
  assert.ok(m.displaySummary(m.normalize({ captionOverlay: "top-left" })).endsWith("caption"))
})

test("needsServer: shared links alone need no key, anything else does", () => {
  assert.equal(m.needsServer(m.normalize({ sharedLinks: ["https://p/share/k"] })), false)
  assert.equal(m.needsServer(m.normalize({ serverUrl: "https://x", sharedLinks: ["https://p/share/k"] })), false)
  assert.equal(m.needsServer(m.normalize({ serverUrl: "https://x", albumIds: ["a"] })), true)
  assert.equal(m.needsServer(m.normalize({ minRating: 3 })), true)
})
