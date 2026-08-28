#!/usr/bin/env bash
# Developer install: validate the plugin, copy it into the Omarchy plugin
# directory and enable it. End users should prefer
#   omarchy plugin add https://github.com/Depodra/omarchy-immich-background.git --enable
#
#   ./install.sh            copy + enable
#   ./install.sh --check    run the Model.js smoke test only
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_id="immich-background"
target="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/$plugin_id"

check_model() {
  command -v node >/dev/null 2>&1 || { echo "node not found; skipping Model.js smoke test"; return 0; }
  node - "$here/Model.js" <<'EOF'
const fs = require("fs")
const src = fs.readFileSync(process.argv[2], "utf8").replace(".pragma library", "")
const m = {}
new Function(src + ";this.normalize=normalize;this.pickNext=pickNext;this.poolStale=poolStale;this.parseJson=parseJson;this.intervalMs=intervalMs").call(m)
const assert = require("assert")
const s = m.normalize({ serverUrl: "https://x/", albumIds: ["a", " b "], intervalMinutes: "5", transition: "nope", landscapeOnly: "false" })
assert.deepStrictEqual(s.albumIds, ["a", "b"]); assert.strictEqual(s.serverUrl, "https://x")
assert.strictEqual(s.intervalMinutes, 5); assert.strictEqual(s.transition, "fade"); assert.strictEqual(s.landscapeOnly, false)
assert.strictEqual(m.pickNext([{ id: "1" }, { id: "2" }, { id: "3" }], ["1", "2"], () => 0.5), "3")
assert.strictEqual(m.pickNext([{ id: "1" }, { id: "2" }], ["1", "2"], () => 0.9), "1")
assert.strictEqual(m.poolStale({ fetchedAt: 1000, albumIds: ["a"], landscape: true, assets: [] }, m.normalize({ albumIds: ["a"], landscapeOnly: true }), 2000), false)
assert.strictEqual(m.poolStale({ fetchedAt: 1000, albumIds: ["a"], landscape: true, assets: [] }, m.normalize({ albumIds: ["a", "b"] }), 2000), true)
assert.strictEqual(m.intervalMs(m.normalize({ intervalMinutes: 10, onBattery: "slow" }), true), 1200000)
assert.strictEqual(m.intervalMs(m.normalize({ intervalMinutes: 10, onBattery: "pause" }), true), 0)
assert.strictEqual(m.parseJson("{bad"), null)
console.log("Model.js smoke test passed")
EOF
}

if [[ ${1:-} == --check ]]; then
  check_model
  exit 0
fi

command -v omarchy >/dev/null 2>&1 || { echo "omarchy is required" >&2; exit 1; }
omarchy plugin validate "$here"
check_model

mkdir -p "$(dirname "$target")"
rsync -a --delete --exclude .git "$here/" "$target/"
omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true
omarchy plugin enable "$plugin_id"
echo "Installed to $target. Click the picture icon in the bar to configure."
