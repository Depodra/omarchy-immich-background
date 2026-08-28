import QtQuick
import Quickshell.Io
import "Model.js" as Model

// The one place the plugin runs scripts/immich.sh, scripts/secret.sh and
// scripts/state.py. Every call runs the script in a Process, decodes its
// exit code and output once, and hands the caller a result:
//
//   { ok, code, reason, json, text, stderr }
//   reason: null when ok, else "auth" (exit 3: no key stored or rejected),
//           "usage" (exit 2), "missing" (exit 4: no such file),
//           "parse" (exit 0 but not the JSON expected),
//           "overflow" (the script wrote more than the job's cap),
//           "busy" (the lane's queue is full),
//           "server" (anything else: unreachable, HTTP error, timeout)
//
// Three lanes, each one Process at a time. The query lane (check, lists,
// key storage) is coalesced — an identical call (same verb, arguments,
// environment and payload) already queued or running is shared, and every
// caller's callback still fires with the one result; a call with different
// arguments queues behind it. The transfer lane (pool, fetch, prune) never
// coalesces. The files lane (state.py reads and writes) coalesces, which
// folds the several change events one save produces into one read, and
// serialises writes so two saves can never race. A slow download therefore
// never blocks loading albums or saving a setting. Exit 3 clears the
// stored-key state through keyMissing, so no call site has to.
//
// Boundaries:
// - Anything secret (the API key, a shared link's key, the settings
//   document that may hold one) is written to the child's stdin, never put
//   on its command line or in its environment.
// - Each job names the most bytes it expects on stdout; stderr has a fixed
//   cap. The collectors are watched as data arrives and the child is
//   killed the moment either cap is passed, so nothing over the cap is ever
//   kept, let alone parsed. These caps are the shell's own, independent of
//   the limits the scripts apply to what they emit.
// - Each lane holds at most maxQueue waiting jobs; a call past that fails
//   at once with "busy" instead of growing the queue.
Item {
  id: client

  property string scriptPath: ""
  property string secretPath: ""
  property string statePath: ""
  property string serverUrl: ""
  property var env: ({})

  readonly property bool busy: query.active || transfer.active

  // Consumer-side caps: bytes of stdout a job may produce (per verb below),
  // bytes of stderr any job may produce, jobs a lane may hold.
  readonly property int maxStderr: 65536
  readonly property int maxQueue: 32
  readonly property int smallOutput: 65536

  signal keyMissing()

  // ------------------------------------------------------------ lanes

  component Lane: Process {
    id: lane
    property bool coalesce: false
    property var queue: []
    property var current: null
    property bool overflow: false
    readonly property bool active: current !== null

    stdout: StdioCollector {
      waitForEnd: false
      onDataChanged: lane.guard(data.byteLength, lane.current ? lane.current.maxOutput : 0)
    }
    stderr: StdioCollector {
      waitForEnd: false
      onDataChanged: lane.guard(data.byteLength, client.maxStderr)
    }

    // Called on every chunk: past the cap the child is killed and the job
    // is reported as an overflow when it exits.
    function guard(bytes, cap) {
      if (overflow || current === null || bytes <= cap) return
      overflow = true
      running = false
    }

    function submit(job) {
      job.cbs = typeof job.cb === "function" ? [job.cb] : []
      if (job.maxOutput === undefined) job.maxOutput = client.smallOutput
      if (coalesce) {
        var same = matches(current, job) ? current : null
        if (!same) for (var i = 0; i < queue.length; i++) if (matches(queue[i], job)) { same = queue[i]; break }
        if (same) { same.cbs = same.cbs.concat(job.cbs); return }
      }
      if (queue.length >= client.maxQueue) {
        var refused = client.decode(-1, "", "too many requests queued", false)
        for (var c = 0; c < job.cbs.length; c++) job.cbs[c](refused)
        return
      }
      var next = queue.slice()
      next.push(job)
      queue = next
      pump()
    }

    function matches(a, b) {
      return a !== null && a !== undefined && a.verb === b.verb
        && JSON.stringify(a.command) === JSON.stringify(b.command)
        && JSON.stringify(a.environment || {}) === JSON.stringify(b.environment || {})
        && String(a.stdin === undefined ? "" : a.stdin) === String(b.stdin === undefined ? "" : b.stdin)
    }

    function pump() {
      if (current !== null || queue.length === 0) return
      var job = queue[0]
      queue = queue.slice(1)
      current = job
      overflow = false
      stdinEnabled = job.stdin !== undefined && job.stdin !== null
      environment = job.environment || ({})
      command = job.command
      running = true
    }

    // The payload goes in once the child is up, then stdin is closed so the
    // child sees end-of-file. Without a payload stdin was never open.
    onStarted: {
      if (current !== null && stdinEnabled) write(String(current.stdin))
      stdinEnabled = false
    }

    onExited: function(code) {
      var job = current
      if (job === null) return
      var text = overflow ? "" : String(stdout.text || "").trim()
      var err = String(stderr.text || "").substring(0, 4096).trim()
      finish(job, client.decode(overflow ? -2 : code, text, overflow ? "output exceeded " + job.maxOutput + " bytes" : err, job.expectJson === true))
    }

    // A child that could not start at all (no such interpreter or script)
    // only reports running → false, never exited. Once the event loop has
    // turned with the job still current, that is what happened; the job
    // fails visibly instead of holding the lane forever.
    onRunningChanged: if (!running && current !== null) Qt.callLater(function() { lane.settleUnstarted() })
    function settleUnstarted() {
      var job = current
      if (job === null || running) return
      finish(job, client.decode(-3, "", "could not start " + String(job.command[0]), false))
    }

    function finish(job, result) {
      current = null
      if (result.reason === "auth") client.keyMissing()
      for (var i = 0; i < job.cbs.length; i++) job.cbs[i](result)
      pump()
    }
  }

  Lane { id: query; coalesce: true }
  Lane { id: transfer }
  Lane { id: files; coalesce: true }

  function decode(code, text, stderr, expectJson) {
    var json = null
    try { json = text !== "" ? JSON.parse(text) : null } catch (e) { json = null }
    var reason = null
    if (code === -3) reason = "server"
    else if (code === -2) reason = "overflow"
    else if (code === -1) reason = "busy"
    else if (code === 4) reason = "missing"
    else if (code === 3) reason = "auth"
    else if (code === 2) reason = "usage"
    else if (code !== 0) reason = "server"
    else if (expectJson && json === null) reason = "parse"
    return { ok: reason === null, code: code, reason: reason, json: json, text: text, stderr: stderr }
  }

  function script(verb, args, opts, cb) {
    return {
      verb: verb,
      command: [scriptPath, verb].concat(args),
      environment: env,
      expectJson: opts.expectJson === true,
      stdin: opts.stdin,
      maxOutput: opts.maxOutput,
      cb: cb
    }
  }

  // ------------------------------------------------------------ query lane

  function check(cb)       { query.submit(script("check", [serverUrl], { expectJson: true }, cb)) }
  function permissions(cb) { query.submit(script("permissions", [serverUrl], { expectJson: true }, cb)) }
  function albums(cb)      { query.submit(script("albums", [serverUrl], { expectJson: true, maxOutput: Model.LIMITS.albumsBytes }, cb)) }
  function people(cb)      { query.submit(script("people", [serverUrl], { expectJson: true, maxOutput: Model.LIMITS.peopleBytes }, cb)) }
  function tags(cb)        { query.submit(script("tags", [serverUrl], { expectJson: true, maxOutput: Model.LIMITS.tagsBytes }, cb)) }

  // Exit 0/1 and no output: the key itself never reaches this process.
  function hasKey(cb) {
    query.submit({ verb: "secret-has", command: [secretPath, "has"], cb: cb })
  }

  // The key travels through stdin, never argv or the environment.
  function storeKey(key, cb) {
    query.submit({ verb: "secret-set", command: [secretPath, "set"], stdin: String(key) + "\n", cb: cb })
  }

  function forgetKey(cb) {
    query.submit({ verb: "secret-clear", command: [secretPath, "clear"], cb: cb })
  }

  // ------------------------------------------------------------ transfer lane

  // The filters may hold shared links (whose keys are credentials): stdin.
  function pool(filters, outPath, cb) {
    transfer.submit(script("pool", [serverUrl, outPath], { stdin: JSON.stringify(filters) }, cb))
  }

  // Shared-link assets carry their own server and key, handed over on
  // stdin; immich.sh still wants a url argument, so a placeholder stands in.
  function fetch(assetId, quality, cacheDir, share, cb) {
    var args = [serverUrl || "http://shared", assetId, quality, cacheDir]
    var opts = {}
    if (share && share.url && share.key) {
      args.push("--share")
      opts.stdin = JSON.stringify({ url: String(share.url), key: String(share.key) })
    }
    transfer.submit(script("fetch", args, opts, cb))
  }

  function prune(cacheDir, keep, cb) {
    transfer.submit(script("prune", [cacheDir, String(keep)], {}, cb))
  }

  // ------------------------------------------------------------ files lane

  // state.py checks the directory and the file on the descriptors it then
  // uses (owner, mode, regular file, no symlink, at most maxBytes); the
  // collector cap here is the same number, applied on this side.
  function readFile(path, maxBytes, cb) {
    files.submit({ verb: "read", command: [statePath, "read", path, String(maxBytes)], maxOutput: maxBytes, cb: cb })
  }

  function writeFile(path, maxBytes, text, cb) {
    files.submit({ verb: "write", command: [statePath, "write", path, String(maxBytes)], stdin: String(text), cb: cb })
  }

  function ensureDir(path, cb) {
    files.submit({ verb: "mkdir", command: [statePath, "mkdir", path], cb: cb })
  }
}
