.pragma library

// When the next photo change happens. Service.qml owns the timers but
// they only deliver events here; every "restart the timer" and every
// write to nextChangeAt goes through step(), so the defer-while-hidden
// loop, the wake behaviour and the interval rules live in one place.
//
//   var r = Scheduler.step(state, event, ctx)   // -> { state, action }
//
// State:   { nextChangeAt, deferredUntil, wokeAt }   epoch ms, 0 = none
//   nextChangeAt   when the next scheduled change is due
//   deferredUntil  when to look again after the desktop was found hidden
//                  (the change stays due; nextChangeAt does not move)
//   wokeAt         the last wake that changed the photo, for de-duplication
//
// Events (type + fields):
//   reschedule { now }             rotation gate or interval changed
//   tick { now }                   the timer fired: due(state) has passed
//   hiddenChecked { now, hidden }  answer to a "check" action
//   wake { now, source }           source: clock (a jump in time) | unlock
//   manual { now }                 the user asked for the next photo
//
// Context (read, never written): { rotate, showable, intervalMs,
//   skipWhenHidden, changeOnWake, locked }
//   rotate    the rotation gate (ready, not paused, interval > 0, photos)
//   showable  a change can be shown at all (ready and photos), even paused
//
// Actions: "change" (show the next photo now), "check" (ask whether the
// desktop can be seen, then send hiddenChecked), "idle".

var MIN_INTERVAL_MS = 60000
var DEFER_MS = 60000
var WAKE_DEDUPE_MS = 60000

function initial() {
  return { nextChangeAt: 0, deferredUntil: 0, wokeAt: 0 }
}

// When the timer should next fire, or 0 for never.
function due(state) {
  return state.deferredUntil || state.nextChangeAt
}

function intervalMs(ctx) {
  return Math.max(MIN_INTERVAL_MS, ctx.intervalMs)
}

function scheduled(state, now, ctx) {
  return { nextChangeAt: ctx.rotate ? now + intervalMs(ctx) : 0, deferredUntil: 0, wokeAt: state.wokeAt }
}

function deferred(state, now) {
  return { nextChangeAt: state.nextChangeAt, deferredUntil: now + DEFER_MS, wokeAt: state.wokeAt }
}

function result(state, action) { return { state: state, action: action } }

function step(state, event, ctx) {
  var handler = HANDLERS[event.type]
  if (!handler) throw new Error("Scheduler: unknown event " + String(event.type))
  return handler(state, event, ctx)
}

var HANDLERS = {
  // A change in the gate or the interval restarts the countdown, as it
  // always has; a gate that closed drops the schedule.
  reschedule: function(state, e, ctx) {
    return result(scheduled(state, e.now, ctx), "idle")
  },

  // With skipWhenHidden the change waits for a visibility answer; the
  // deferral is set now so an answer that never comes just means another
  // look in a minute.
  tick: function(state, e, ctx) {
    if (!ctx.rotate) return result(scheduled(state, e.now, ctx), "idle")
    if (ctx.skipWhenHidden) return result(deferred(state, e.now), "check")
    return result(scheduled(state, e.now, ctx), "change")
  },

  // Hidden: look again in a minute, leaving the change due so it happens
  // the moment the desktop is visible. Rotation can be delayed by hiding
  // the desktop but never dropped.
  hiddenChecked: function(state, e, ctx) {
    if (!ctx.rotate) return result(scheduled(state, e.now, ctx), "idle")
    if (e.hidden) return result(deferred(state, e.now), "idle")
    return result(scheduled(state, e.now, ctx), "change")
  },

  // A wake changes the photo without asking whether the desktop is
  // visible (the user is looking at it), at most once per resume: a clock
  // jump behind the lock screen waits for the unlock that follows it.
  wake: function(state, e, ctx) {
    if (!ctx.changeOnWake || !ctx.showable) return result(state, "idle")
    if (e.source === "clock" && ctx.locked) return result(state, "idle")
    if (state.wokeAt && e.now - state.wokeAt < WAKE_DEDUPE_MS) return result(state, "idle")
    var next = scheduled(state, e.now, ctx)
    next.wokeAt = e.now
    return result(next, "change")
  },

  manual: function(state, e, ctx) {
    return result(scheduled(state, e.now, ctx), "change")
  }
}
