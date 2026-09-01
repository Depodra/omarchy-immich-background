// Scenario tests for Engine.js: drive the reducer with events and assert
// the commands it returns. Run with `node --test tests/`.
"use strict"
const { test } = require("node:test")
const assert = require("node:assert/strict")
const { load } = require("./load-qml-js.js")
const Engine = load("Engine.js")

const U = n => `0000000${n}-0000-4000-8000-00000000000${n}`
const asset = (n, extra) => Object.assign({ id: U(n), w: 1920, h: 1080, taken: `202${n}-01-01`, name: `${n}.jpg` }, extra)
const pool = (...ns) => ({ fetchedAt: 1, filterKey: "k", assets: ns.map(n => asset(n)) })
const cachePath = id => `/cache/${id}.jpg`

// A small harness: applies events in order, collects every command.
function run(events, opts = {}) {
  let state = Engine.initial(opts.rand || (() => 0))
  const all = []
  for (const e of events) {
    const r = Engine.step(state, e)
    state = r.state
    all.push(...r.commands)
  }
  return { state, commands: all }
}
const settings = extra => ({ type: "settingsChanged", settings: Object.assign({ serverUrl: "https://x", albumIds: ["a0000000-0000-4000-8000-00000000000a"], order: "newest", prefetchCount: 2 }, extra) })
const ofType = (cmds, t) => cmds.filter(c => c.type === t)

test("first pool: shows one photo and prefetches the next two", () => {
  const { state, commands } = run([settings(), { type: "poolLoaded", pool: pool(1, 2, 3, 4) }])
  const fetches = ofType(commands, "fetch")
  assert.equal(fetches.length, 1, "only one download in flight")
  assert.equal(fetches[0].purpose, "show")
  assert.equal(fetches[0].id, U(4), "newest first")
  assert.equal(state.inFlight.id, U(4))
  assert.deepEqual(state.fetchQueue.map(j => j.id), [U(3), U(2)], "prefetch continues the order from the queued id")
})

test("fetched show job displays, remembers, persists and prunes; next fetch starts", () => {
  const { state, commands } = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetched", id: U(3), path: cachePath(U(3)) }
  ])
  const display = ofType(commands, "display")
  assert.equal(display.length, 1)
  assert.deepEqual(display[0], { type: "display", target: "*", path: cachePath(U(3)), id: U(3), mode: "photo", primary: true })
  assert.deepEqual(state.assignments, { "*": { path: cachePath(U(3)), id: U(3) } })
  assert.deepEqual(state.history, [U(3)])
  const persists = ofType(commands, "persist")
  assert.deepEqual(persists[persists.length - 1].history, [U(3)])
  assert.equal(ofType(commands, "prune").length, 1)
  assert.equal(state.inFlight.purpose, "next")
})

test("prefetched photos are served from the ready queue without a download", () => {
  const r = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetched", id: U(3), path: cachePath(U(3)) },
    { type: "fetched", id: U(2), path: cachePath(U(2)) },
    { type: "fetched", id: U(1), path: cachePath(U(1)) }
  ])
  assert.deepEqual(r.state.readyQueue.map(e => e.id), [U(2), U(1)])
  const next = Engine.step(r.state, { type: "showNext", force: true })
  const display = ofType(next.commands, "display")
  assert.equal(display[0].id, U(2))
  assert.ok(ofType(next.commands, "fetch").every(f => f.purpose === "next"), "the change itself needed no download")
  assert.deepEqual(next.state.readyQueue.map(e => e.id), [U(1)])
})

test("fetch failure remembers the asset and is persisted immediately", () => {
  const { state, commands } = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetchFailed", id: U(3), reason: "server" }
  ])
  assert.deepEqual(state.history, [U(3)])
  const persists = ofType(commands, "persist")
  assert.deepEqual(persists[persists.length - 1].history, [U(3)], "history pushed on failure reaches state.json")
  assert.equal(state.inFlight, null)
  assert.equal(ofType(commands, "fetch").length, 1, "queue waits for a pump instead of hammering")
  const pumped = Engine.step(state, { type: "pump" })
  assert.equal(ofType(pumped.commands, "fetch").length, 1)
})

test("failed show request falls back to a cached photo", () => {
  const { commands } = run([
    settings(), { type: "cacheListed", files: [{ path: cachePath(U(9)), id: U(9) }] },
    { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetchFailed", id: U(3), reason: "server" }
  ])
  const display = ofType(commands, "display")
  assert.equal(display.length, 1)
  assert.equal(display[0].id, U(9))
})

test("metered: show requests come from the cache, prefetches are dropped", () => {
  const { state, commands } = run([
    settings(), { type: "cacheListed", files: [{ path: cachePath(U(9)), id: U(9) }] },
    { type: "gates", download: false, cacheOnly: true },
    { type: "poolLoaded", pool: pool(1, 2, 3) }
  ])
  assert.equal(ofType(commands, "fetch").length, 0)
  assert.equal(ofType(commands, "display")[0].id, U(9))
  assert.deepEqual(state.fetchQueue, [])
  const online = Engine.step(state, { type: "gates", download: true, cacheOnly: false })
  assert.equal(ofType(online.commands, "fetch").length, 0, "nothing queued to resume")
})

test("regaining the download gate resumes a waiting queue", () => {
  const r = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetched", id: U(3), path: cachePath(U(3)) }
  ])
  // Pretend the in-flight prefetch failed while metered, leaving one queued.
  let s = Engine.step(r.state, { type: "gates", download: false, cacheOnly: true }).state
  s = Engine.step(s, { type: "fetchFailed", id: s.inFlight.id, reason: "server" }).state
  assert.equal(s.fetchQueue.length, 1)
  const back = Engine.step(s, { type: "gates", download: true, cacheOnly: false })
  assert.equal(ofType(back.commands, "fetch").length, 1)
})

test("per-monitor: one photo per screen, each avoiding the other", () => {
  const { state, commands } = run([
    { type: "screensChanged", screens: ["DP-1", "DP-2"] },
    settings({ perMonitor: true }),
    { type: "poolLoaded", pool: pool(1, 2, 3, 4) }
  ])
  assert.deepEqual(state.targets, ["DP-1", "DP-2"])
  const f = ofType(commands, "fetch")
  assert.equal(f.length, 1)
  assert.equal(f[0].target, "DP-1")
  assert.deepEqual(state.fetchQueue.filter(j => j.purpose === "show").map(j => [j.id, j.target]), [[U(3), "DP-2"]])
})

test("restored photo with per-monitor on: the first screen keeps it, the others get their own once the pool is known", () => {
  const { state, commands } = run([
    { type: "screensChanged", screens: ["DP-1", "DP-2"] },
    { type: "restored", path: cachePath(U(1)), id: U(1) },
    settings({ perMonitor: true }),
    { type: "poolLoaded", pool: pool(1, 2, 3) }
  ])
  assert.deepEqual(state.assignments, { "DP-1": { path: cachePath(U(1)), id: U(1) } }, "the restored photo stays on the first screen, nothing on \"*\"")
  assert.deepEqual(ofType(commands, "display").map(c => c.target), ["*"], "the first screen is not redrawn")
  const f = ofType(commands, "fetch")
  assert.equal(f.length, 1)
  assert.equal(f[0].target, "DP-2")
  assert.equal(f[0].id, U(3), "a photo the first screen is not showing")
  const landed = Engine.step(state, { type: "fetched", id: U(3), path: cachePath(U(3)) })
  assert.deepEqual(landed.state.assignments["DP-2"], { path: cachePath(U(3)), id: U(3) })
  assert.equal(landed.state.assignments["DP-1"].id, U(1))

  // Same restore without per-monitor: one photo everywhere, nothing fetched to show.
  const one = run([
    { type: "screensChanged", screens: ["DP-1", "DP-2"] },
    { type: "restored", path: cachePath(U(1)), id: U(1) },
    settings(), { type: "poolLoaded", pool: pool(1, 2, 3) }
  ])
  assert.deepEqual(one.state.assignments, { "*": { path: cachePath(U(1)), id: U(1) } })
  assert.equal(ofType(one.commands, "fetch").filter(c => c.purpose === "show").length, 0)

  // Restore arriving after the pool spreads just the same.
  const late = run([
    { type: "screensChanged", screens: ["DP-1", "DP-2"] },
    settings({ perMonitor: true }),
    { type: "poolLoaded", pool: pool(1, 2, 3) },
    { type: "fetched", id: U(3), path: cachePath(U(3)) },
    { type: "fetched", id: U(2), path: cachePath(U(2)) },
    { type: "restored", path: cachePath(U(1)), id: U(1) }
  ])
  assert.deepEqual(late.state.assignments, { "DP-1": { path: cachePath(U(1)), id: U(1) } })
  const jobs = late.state.fetchQueue.concat(late.state.inFlight ? [late.state.inFlight] : [])
  assert.ok(jobs.some(j => j.purpose === "show" && j.target === "DP-2" && j.id !== U(1)), "a photo of its own is on the way for the second screen")
})

test("screen attached: restores its assignment without touching history", () => {
  const r = run([
    { type: "screensChanged", screens: ["DP-1"] },
    settings(), { type: "poolLoaded", pool: pool(1, 2) },
    { type: "fetched", id: U(2), path: cachePath(U(2)) }
  ])
  const again = Engine.step(r.state, { type: "screenAttached", screen: "DP-1" })
  assert.deepEqual(again.commands, [{ type: "display", target: "DP-1", path: cachePath(U(2)), id: U(2), mode: "restore", primary: true }])
  assert.deepEqual(again.state.history, r.state.history)
})

test("decode failure: removes the file, remembers the id, re-picks if on screen", () => {
  const r = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2) },
    { type: "fetched", id: U(2), path: cachePath(U(2)) }
  ])
  const bad = Engine.step(r.state, { type: "decodeFailed", path: cachePath(U(2)) })
  assert.deepEqual(ofType(bad.commands, "removeFile"), [{ type: "removeFile", path: cachePath(U(2)) }])
  assert.ok(bad.state.history.includes(U(2)))
  const shown = ofType(bad.commands, "display").concat(ofType(bad.commands, "fetch"))
    .concat(bad.state.fetchQueue.filter(j => j.purpose === "show"))
  assert.ok(shown.length >= 1, "a replacement is on its way (behind the in-flight prefetch)")
  assert.ok(shown.every(c => c.id !== U(2)))
})

test("exclude: never shows the id again and changes immediately", () => {
  const r = run([
    settings(), { type: "poolLoaded", pool: pool(1, 2) },
    { type: "fetched", id: U(2), path: cachePath(U(2)) },
    { type: "fetched", id: U(1), path: cachePath(U(1)) }
  ])
  const ex = Engine.step(r.state, { type: "exclude", ids: [U(2)] })
  assert.deepEqual(ex.state.excluded, [U(2)])
  assert.deepEqual(ofType(ex.commands, "persist").pop().excluded, [U(2)])
  assert.equal(ofType(ex.commands, "display")[0].id, U(1))
  const cleared = Engine.step(ex.state, { type: "clearExcluded" })
  assert.deepEqual(cleared.state.excluded, [])
  assert.deepEqual(cleared.commands, [{ type: "persist", history: cleared.state.history, excluded: [] }])
})

test("changing the sources clears history and queues; the first load does not", () => {
  const first = run([{ type: "stateLoaded", history: [U(1)], excluded: [] }, settings()])
  assert.deepEqual(first.state.history, [U(1)], "saved settings arriving is not a change")
  assert.equal(ofType(first.commands, "persist").length, 0)
  const changed = Engine.step(first.state, settings({ albumIds: ["b0000000-0000-4000-8000-00000000000b"] }))
  assert.deepEqual(changed.state.history, [])
  assert.deepEqual(ofType(changed.commands, "persist"), [{ type: "persist", history: [], excluded: [] }])
})

test("external background replaces the assignment without history", () => {
  const r = run([settings(), { type: "poolLoaded", pool: pool(1) }, { type: "fetched", id: U(1), path: cachePath(U(1)) }])
  const ext = Engine.step(r.state, { type: "external", path: "/theme/bg.png", instant: true })
  assert.deepEqual(ext.commands, [{ type: "display", target: "*", path: "/theme/bg.png", id: "", mode: "external", instant: true, primary: true }])
  assert.deepEqual(ext.state.assignments, { "*": { path: "/theme/bg.png", id: "" } })
  assert.deepEqual(ext.state.history, r.state.history)
})

test("shared-link assets carry their share credentials into the fetch command", () => {
  const p = { fetchedAt: 1, filterKey: "k", assets: [asset(1, { shareUrl: "https://s", shareKey: "K" })] }
  const { commands } = run([settings({ serverUrl: "", sharedLinks: ["https://s/share/K"] }), { type: "poolLoaded", pool: p }])
  assert.deepEqual(ofType(commands, "fetch")[0].share, { url: "https://s", key: "K" })
})

test("a stale fetched event for an unknown job is ignored", () => {
  const r = run([settings(), { type: "poolLoaded", pool: pool(1, 2) }])
  const stray = Engine.step(r.state, { type: "fetched", id: U(7), path: "/x" })
  assert.deepEqual(stray.commands, [])
  assert.equal(stray.state.inFlight, null, "the in-flight slot is freed either way")
})
