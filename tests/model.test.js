// Smoke tests for Model.js: settings normalisation and photo picking.
"use strict"
const { test } = require("node:test")
const assert = require("node:assert/strict")
const m = require("./load-qml-js.js").load("Model.js")

test("normalize clamps, trims and falls back", () => {
  const s = m.normalize({ serverUrl: "https://x/", albumIds: ["a0000000-0000-4000-8000-00000000000a", " b0000000-0000-4000-8000-00000000000b ", "not-a-uuid"], intervalMinutes: "5", transition: "nope", landscapeOnly: "false", takenAfter: "bad", minRating: 9 })
  assert.deepEqual(s.albumIds, ["a0000000-0000-4000-8000-00000000000a", "b0000000-0000-4000-8000-00000000000b"]); assert.equal(s.serverUrl, "https://x")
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
  const s = m.normalize({ serverUrl: "https://x", albumIds: ["a0000000-0000-4000-8000-00000000000a"], intervalMinutes: 10, onBattery: "slow" })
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

test("summary parts: one token per value, a fallback token when nothing is set, joined for the one-line form", () => {
  const empty = m.normalize({})
  assert.deepEqual(m.sourceSummaryParts(empty, []), ["nothing selected"])
  assert.equal(m.sourceSummary(empty, []), "nothing selected")
  const noFilters = m.normalize({ landscapeOnly: false })
  assert.deepEqual(m.filterSummaryParts(noFilters), ["none"])
  assert.equal(m.filterSummary(noFilters), "none")
  const albums = [{ id: "a0000000-0000-4000-8000-00000000000a", name: "Holidays" }, { id: "b0000000-0000-4000-8000-00000000000b", name: "Wallpapers" }]
  const s = m.normalize({ albumIds: albums.map(a => a.id), includeFavorites: true, personIds: ["c0000000-0000-4000-8000-00000000000c"], landscapeOnly: true,
    intervalMinutes: 30, order: "random", onBattery: "slow", fillMode: "crop", transition: "zoom", perMonitor: true, captionOverlay: "bottom-right", quality: "fullsize", prefetchCount: 2 })
  assert.deepEqual(m.sourceSummaryParts(s, albums), ["Holidays, Wallpapers", "favourites"])
  assert.deepEqual(m.filterSummaryParts(s), ["1 person", "landscape"])
  assert.deepEqual(m.rotationSummaryParts(s), ["every 30 minutes", "shuffle", "slower on battery"])
  assert.deepEqual(m.displaySummaryParts(s), ["crop", "zoom and fade", "per screen", "caption"])
  assert.deepEqual(m.downloadSummaryParts(s), ["full size", "2 ahead"])
  assert.equal(m.rotationSummary(s), "every 30 minutes · shuffle · slower on battery")
  assert.equal(m.displaySummary(s), "crop · zoom and fade · per screen · caption")
  assert.equal(m.downloadSummary(s), "full size · 2 ahead")
})

test("needsServer: shared links alone need no key, anything else does", () => {
  assert.equal(m.needsServer(m.normalize({ sharedLinks: ["https://p/share/k"] })), false)
  assert.equal(m.needsServer(m.normalize({ serverUrl: "https://x", sharedLinks: ["https://p/share/k"] })), false)
  assert.equal(m.needsServer(m.normalize({ serverUrl: "https://x", albumIds: ["a0000000-0000-4000-8000-00000000000a"] })), true)
  assert.equal(m.needsServer(m.normalize({ minRating: 3 })), true)
})

const UA = "a0000000-0000-4000-8000-00000000000a"
test("normalize caps every list and string it keeps", () => {
  const many = Array.from({ length: 500 }, (_, i) => "c0000000-0000-4000-8000-" + String(i).padStart(12, "0"))
  const s = m.normalize({ albumIds: many, personIds: many, tagIds: ["x", UA], sharedLinks: Array.from({ length: 80 }, (_, i) => "https://p/share/k" + i), serverUrl: "https://" + "h".repeat(2000), caCertPath: "/" + "c".repeat(5000) })
  assert.equal(s.albumIds.length, m.LIMITS.ids); assert.equal(s.personIds.length, m.LIMITS.ids)
  assert.deepEqual(s.tagIds, [UA], "ids that are not UUIDs are dropped")
  assert.equal(s.sharedLinks.length, m.LIMITS.links)
  assert.equal(s.serverUrl.length, m.LIMITS.text); assert.equal(s.caCertPath.length, 1024)
  assert.deepEqual(m.stringList(["a", "", " b ", 3, null], 2), ["a", "b"])
  assert.equal(m.stringList(["x".repeat(20)], 5, 4)[0], "xxxx")
  assert.deepEqual(m.stringList("not a list"), [])
})

test("sanitizePool keeps known fields, UUID ids, cut strings and the asset cap", () => {
  const raw = { fetchedAt: "123", filterKey: "k", assets: [
    { id: UA, w: "1920", h: 1080, taken: "2025-01-01", city: "x".repeat(500), name: "n", album: "al", shareUrl: "https://p.example.com:8443", shareKey: "AbC_1", extra: "dropped" },
    { id: "not-a-uuid", w: 1, h: 1 },
    "junk", null,
    { id: UA.replace("a0", "b0"), shareUrl: "javascript:alert(1)", shareKey: "AbC" },
    { id: UA.replace("a0", "c0"), shareUrl: "https://p", shareKey: "bad key" }
  ] }
  const p = m.sanitizePool(raw)
  assert.equal(p.fetchedAt, 123); assert.equal(p.filterKey, "k"); assert.equal(p.assets.length, 3)
  assert.deepEqual(Object.keys(p.assets[0]).sort(), ["album", "city", "country", "h", "id", "name", "shareKey", "shareUrl", "taken", "w"])
  assert.equal(p.assets[0].w, 1920); assert.equal(p.assets[0].city.length, m.LIMITS.field)
  assert.equal(p.assets[1].shareUrl, undefined, "a share url that is not http(s) host is dropped with its key")
  assert.equal(p.assets[2].shareKey, undefined, "a malformed share key is dropped")
  assert.equal(m.sanitizePool({ assets: "nope" }), null); assert.equal(m.sanitizePool(null), null)
  const big = { assets: Array.from({ length: m.LIMITS.assets + 5 }, () => ({ id: UA })) }
  assert.equal(m.sanitizePool(big).assets.length, m.LIMITS.assets)
})

test("sanitizeList, sanitizePermissions, sanitizeCheck, assetIdFromPath", () => {
  const list = m.sanitizeList([{ id: UA, name: "A", count: "3", shared: 1 }, { id: "x", name: "B" }, { id: UA, name: "C" }, 7], 2)
  assert.deepEqual(list, [{ id: UA, name: "A", count: 3, shared: false }, { id: UA, name: "C", count: 0, shared: false }])
  assert.deepEqual(m.sanitizeList({ not: "a list" }, 5), [])
  const perms = m.sanitizePermissions({ "album.read": true, "asset.read": "yes", "tag.read": false, "bogus": true })
  assert.deepEqual(Object.keys(perms), m.PERMISSIONS.map(p => p.id))
  assert.equal(perms["album.read"], true); assert.equal(perms["asset.read"], null); assert.equal(perms["tag.read"], false); assert.equal("bogus" in perms, false)
  assert.equal(m.sanitizePermissions("x"), null)
  const c = m.sanitizeCheck({ ok: true, version: "3.1.0", name: 5, error: null })
  assert.equal(c.ok, true); assert.equal(c.version, "3.1.0"); assert.equal(c.name, "5"); assert.equal(c.error, "")
  assert.equal(m.sanitizeCheck({ version: "3.1.0" + "9".repeat(100) }).version, "", "a version is three numbers of at most six digits")
  assert.equal(m.sanitizeCheck({ ok: "true" }).ok, false)
  assert.equal(m.assetIdFromPath("/c/" + UA + ".jpg"), UA)
  assert.equal(m.assetIdFromPath("/c/" + "0".repeat(36) + "-.jpg"), "", "36 chars is not enough, it must be a UUID")
  assert.equal(m.assetIdFromPath("/c/x.jpg"), "")
})

test("plain neutralises markup; shared links: script-compatible hosts, one canonical form, masked keys", () => {
  assert.equal(m.plain("<img src=x> & y", 100), "‹img src=x› & y")
  assert.equal(m.plain("x".repeat(10), 4), "xxxx"); assert.equal(m.plain(null, 4), "")
  assert.equal(m.parseSharedLink("https://user@p.example.com/share/AbC"), null, "userinfo is not a host")
  assert.equal(m.parseSharedLink("https://p.example.com/share/" + "k".repeat(129)), null, "a key over 128 characters")
  assert.deepEqual(m.parseSharedLink("https://p.example.com:8443/immich/share/AbC/"), { url: "https://p.example.com:8443", key: "AbC" })
  assert.equal(m.canonicalSharedLink("https://p.example.com/x/share/AbC?y#z"), "https://p.example.com/share/AbC")
  assert.equal(m.canonicalSharedLink("https://p.example.com/albums/1"), "")
  assert.deepEqual(m.normalize({ sharedLinks: ["https://p/x/share/k", "https://p/share/k", "https://u@p/share/k"] }).sharedLinks, ["https://p/share/k"],
    "stored in one form, once, and only when the script would accept it")
  assert.equal(m.maskKey("AbCdEfGhIj"), "AbCd…"); assert.equal(m.maskKey("short"), "…")
})

test("sanitizers neutralise markup; cachedAssetId admits only dir/<uuid>.<ext>", () => {
  assert.equal(m.sanitizeList([{ id: UA, name: "<b>A</b>" }], 5)[0].name, "‹b›A‹/b›")
  const a = m.sanitizePool({ assets: [{ id: UA, city: "<i>x", album: "a>b" }] }).assets[0]
  assert.equal(a.city, "‹i›x"); assert.equal(a.album, "a›b")
  assert.equal(m.sanitizeCheck({ ok: true, version: "3.<b>1</b>.0" }).version, "")
  assert.equal(m.sanitizeCheck({ error: "<a href=x>y</a>" }).error, "‹a href=x›y‹/a›")
  const dir = "/home/u/.cache/immich-background"
  assert.equal(m.cachedAssetId(dir + "/" + UA + ".jpg", dir), UA)
  assert.equal(m.cachedAssetId(dir + "-x/" + UA + ".jpg", dir), "", "a sibling directory sharing the prefix")
  assert.equal(m.cachedAssetId(dir + "/../x/" + UA + ".jpg", dir), "", "no path segments after the directory")
  assert.equal(m.cachedAssetId(dir + "/sub/" + UA + ".jpg", dir), "")
  assert.equal(m.cachedAssetId(dir + "/x.jpg", dir), ""); assert.equal(m.cachedAssetId(dir + "/", dir), "")
  assert.equal(m.cachedAssetId("", dir), ""); assert.equal(m.cachedAssetId(dir + "/" + UA + ".jpg", ""), "")
})
