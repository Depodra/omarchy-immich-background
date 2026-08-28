// Fake-clock scenarios for Scheduler.js: drive it with the events Service
// would send and check when it says "change".
"use strict"
const { test } = require("node:test")
const assert = require("node:assert/strict")
const { load } = require("./load-qml-js.js")
const S = load("Scheduler.js")

const MIN = 60000
const ctx = extra => Object.assign({ rotate: true, showable: true, intervalMs: 10 * MIN, skipWhenHidden: true, changeOnWake: false, locked: false }, extra)

// A tiny clock-driven harness: `run` advances to the due time and fires
// the timer the way Service does, answering visibility probes from `hidden`.
function harness(c, start = 1000000) {
  const h = { state: S.initial(), now: start, ctx: c, changes: [], checks: 0 }
  h.send = e => {
    const r = S.step(h.state, Object.assign({ now: h.now }, e), h.ctx)
    h.state = r.state
    if (r.action === "change") h.changes.push(h.now)
    return r.action
  }
  // Fire the timer at its due time, answering a "check" with `hidden`.
  h.fire = hidden => {
    const due = S.due(h.state)
    assert.ok(due > 0, "a timer is armed")
    h.now = Math.max(h.now, due)
    if (h.send({ type: "tick" }) === "check") { h.checks++; h.send({ type: "hiddenChecked", hidden }) }
  }
  return h
}

test("reschedule arms the countdown, clamped to a minute; a closed gate drops it", () => {
  const h = harness(ctx({ intervalMs: 5000 }))
  h.send({ type: "reschedule" })
  assert.equal(h.state.nextChangeAt, h.now + MIN)
  h.ctx = ctx({ rotate: false })
  h.send({ type: "reschedule" })
  assert.equal(S.due(h.state), 0)
})

test("battery multiplier and interval changes come through intervalMs", () => {
  const h = harness(ctx({ intervalMs: 20 * MIN }))
  h.send({ type: "reschedule" })
  assert.equal(h.state.nextChangeAt, h.now + 20 * MIN)
})

test("tick without the hidden check changes and reschedules", () => {
  const h = harness(ctx({ skipWhenHidden: false }))
  h.send({ type: "reschedule" })
  h.fire(false)
  assert.deepEqual(h.changes, [1000000 + 10 * MIN])
  assert.equal(h.state.nextChangeAt, h.now + 10 * MIN)
  assert.equal(h.checks, 0)
})

test("defer loop: a hidden desktop delays the change but cannot starve it", () => {
  const h = harness(ctx())
  h.send({ type: "reschedule" })
  const due = h.state.nextChangeAt
  for (let i = 0; i < 30; i++) h.fire(true)
  assert.deepEqual(h.changes, [], "nothing shown while hidden")
  assert.equal(h.state.nextChangeAt, due, "the change stays due")
  assert.equal(h.now, due + 29 * MIN, "one look per minute, not a tight loop")
  h.fire(false)
  assert.deepEqual(h.changes, [due + 30 * MIN], "changes the minute the desktop is visible")
  assert.equal(h.state.deferredUntil, 0)
  assert.equal(h.state.nextChangeAt, h.now + 10 * MIN, "the full interval restarts from the change")
})

test("a check that never gets answered is retried a minute later, not every second", () => {
  const h = harness(ctx())
  h.send({ type: "reschedule" })
  h.now = h.state.nextChangeAt
  assert.equal(h.send({ type: "tick" }), "check")
  assert.equal(S.due(h.state), h.now + MIN)
})

test("wake: changes at most once per unlock, skips the visibility check", () => {
  const h = harness(ctx({ changeOnWake: true }))
  h.send({ type: "reschedule" })
  h.now += 3 * MIN
  // Clock jump noticed while still locked: wait for the unlock.
  h.ctx = ctx({ changeOnWake: true, locked: true })
  assert.equal(h.send({ type: "wake", source: "clock" }), "idle")
  h.now += 20000
  h.ctx = ctx({ changeOnWake: true })
  assert.equal(h.send({ type: "wake", source: "unlock" }), "change")
  assert.equal(h.state.nextChangeAt, h.now + 10 * MIN, "the countdown restarts from the wake")
  // A second wake signal seconds later (unlock after clock) is one wake.
  h.now += 5000
  assert.equal(h.send({ type: "wake", source: "clock" }), "idle")
  assert.equal(h.send({ type: "wake", source: "unlock" }), "idle")
  assert.equal(h.changes.length, 1)
  assert.equal(h.checks, 0, "a wake never asks whether the desktop is hidden")
  // A later unlock is a new wake.
  h.now += 5 * MIN
  assert.equal(h.send({ type: "wake", source: "unlock" }), "change")
})

test("wake without changeOnWake, or with nothing to show, does nothing", () => {
  const h = harness(ctx())
  h.send({ type: "reschedule" })
  const before = h.state
  assert.equal(h.send({ type: "wake", source: "unlock" }), "idle")
  assert.deepEqual(h.state, before)
  h.ctx = ctx({ changeOnWake: true, showable: false, rotate: false })
  assert.equal(h.send({ type: "wake", source: "unlock" }), "idle")
})

test("wake changes even while paused (showable but not rotating), without arming a timer", () => {
  const h = harness(ctx({ changeOnWake: true, rotate: false }))
  assert.equal(h.send({ type: "wake", source: "unlock" }), "change")
  assert.equal(S.due(h.state), 0)
})

test("manual next changes now and restarts the countdown; while deferred it clears the deferral", () => {
  const h = harness(ctx())
  h.send({ type: "reschedule" })
  h.fire(true)
  assert.ok(h.state.deferredUntil > 0)
  assert.equal(h.send({ type: "manual" }), "change")
  assert.equal(h.state.deferredUntil, 0)
  assert.equal(h.state.nextChangeAt, h.now + 10 * MIN)
})

test("a tick after the gate closed only drops the schedule", () => {
  const h = harness(ctx())
  h.send({ type: "reschedule" })
  h.ctx = ctx({ rotate: false })
  h.now = h.state.nextChangeAt
  assert.equal(h.send({ type: "tick" }), "idle")
  assert.equal(S.due(h.state), 0)
})
