import QtQuick
import Quickshell.Io

// The one place the plugin talks to scripts/immich.sh and scripts/secret.sh.
// Every call runs the script in a Process, decodes its exit code and output
// once, and hands the caller a result:
//
//   { ok, code, reason, json, text, stderr }
//   reason: null when ok, else "auth" (exit 3: no key stored or rejected),
//           "usage" (exit 2), "parse" (exit 0 but not the JSON expected),
//           "server" (anything else: unreachable, HTTP error, timeout)
//
// Two lanes, each one Process at a time: the query lane (check, lists, key
// storage) is coalesced per verb so a panel that asks twice gets one run;
// the transfer lane (pool, fetch, prune) never drops a job. A slow download
// therefore never blocks loading albums. Exit 3 clears the caller's notion
// of a stored key through keyMissing, so no call site checks for it.
Item {
  id: client

  property string scriptPath: ""
  property string secretPath: ""
  property string serverUrl: ""
  property var env: ({})

  readonly property bool busy: query.active || transfer.active
  readonly property bool fetching: transfer.active && transfer.current !== null && transfer.current.verb === "fetch"

  signal keyMissing()

  // ------------------------------------------------------------ lanes

  component Lane: Process {
    id: lane
    property bool coalesce: false
    property var queue: []
    property var current: null
    readonly property bool active: current !== null

    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }

    function submit(job) {
      if (coalesce && (matches(current, job) || queue.some(function(q) { return matches(q, job) }))) return
      var next = queue.slice()
      next.push(job)
      queue = next
      pump()
    }

    function matches(a, b) { return a !== null && a !== undefined && a.verb === b.verb }

    function pump() {
      if (current !== null || queue.length === 0) return
      var job = queue[0]
      queue = queue.slice(1)
      current = job
      environment = job.environment || ({})
      command = job.command
      running = true
    }

    onExited: function(code) {
      var job = current
      current = null
      var text = String(stdout.text || "").trim()
      var err = String(stderr.text || "").trim()
      var result = client.decode(code, text, err, job.expectJson === true)
      if (result.reason === "auth") client.keyMissing()
      if (typeof job.cb === "function") job.cb(result)
      pump()
    }
  }

  Lane { id: query; coalesce: true }
  Lane { id: transfer }

  function decode(code, text, stderr, expectJson) {
    var json = null
    try { json = text !== "" ? JSON.parse(text) : null } catch (e) { json = null }
    var reason = null
    if (code === 3) reason = "auth"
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
      cb: cb
    }
  }

  // ------------------------------------------------------------ query lane

  function check(cb)       { query.submit(script("check", [serverUrl], { expectJson: true }, cb)) }
  function permissions(cb) { query.submit(script("permissions", [serverUrl], { expectJson: true }, cb)) }
  function albums(cb)      { query.submit(script("albums", [serverUrl], { expectJson: true }, cb)) }
  function people(cb)      { query.submit(script("people", [serverUrl], { expectJson: true }, cb)) }
  function tags(cb)        { query.submit(script("tags", [serverUrl], { expectJson: true }, cb)) }

  function hasKey(cb) {
    query.submit({ verb: "secret-get", command: [secretPath, "get"], cb: cb })
  }

  // The key travels through the environment, never argv.
  function storeKey(key, cb) {
    query.submit({
      verb: "secret-set",
      command: ["bash", "-c", 'printf "%s" "$IMMICH_BG_KEY" | "$0" set', secretPath],
      environment: ({ IMMICH_BG_KEY: String(key) }),
      cb: cb
    })
  }

  function forgetKey(cb) {
    query.submit({ verb: "secret-clear", command: [secretPath, "clear"], cb: cb })
  }

  // ------------------------------------------------------------ transfer lane

  function pool(filters, outPath, cb) {
    transfer.submit(script("pool", [serverUrl, outPath, JSON.stringify(filters)], {}, cb))
  }

  // Shared-link assets carry their own server and key; immich.sh still wants
  // a url argument in that case, so a placeholder stands in for it.
  function fetch(assetId, quality, cacheDir, share, cb) {
    var args = [serverUrl || "http://shared", assetId, quality, cacheDir]
    if (share && share.url && share.key) args = args.concat([String(share.url), String(share.key)])
    transfer.submit(script("fetch", args, {}, cb))
  }

  function prune(cacheDir, keep, cb) {
    transfer.submit(script("prune", [cacheDir, String(keep)], {}, cb))
  }
}
