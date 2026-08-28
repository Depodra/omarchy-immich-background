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
new Function(src + ";this.normalize=normalize;this.pickIds=pickIds;this.poolStale=poolStale;this.parseJson=parseJson;this.intervalMs=intervalMs;this.parseSharedLink=parseSharedLink;this.configured=configured;this.backoffMs=backoffMs;this.caption=caption").call(m)
const assert = require("assert")
const s = m.normalize({ serverUrl: "https://x/", albumIds: ["a", " b "], intervalMinutes: "5", transition: "nope", landscapeOnly: "false", takenAfter: "bad", minRating: 9 })
assert.deepStrictEqual(s.albumIds, ["a", "b"]); assert.strictEqual(s.serverUrl, "https://x")
assert.strictEqual(s.intervalMinutes, 5); assert.strictEqual(s.transition, "fade"); assert.strictEqual(s.landscapeOnly, false)
assert.strictEqual(s.takenAfter, ""); assert.strictEqual(s.minRating, 5)
const A = [{ id: "1", taken: "2024-01-01" }, { id: "2", taken: "2022-01-01" }, { id: "3", taken: "2023-01-01" }]
assert.deepStrictEqual(m.pickIds(A, ["1", "2"], [], [], 1, "random", () => 0.5), ["3"])
assert.deepStrictEqual(m.pickIds(A, ["1", "2", "3"], [], ["3"], 1, "random", () => 0.9), ["2"])
assert.deepStrictEqual(m.pickIds(A, [], ["1"], [], 5, "random", () => 0), ["2", "3"])
assert.deepStrictEqual(m.pickIds(A, ["1"], [], [], 2, "newest", () => 0), ["3", "2"])
assert.deepStrictEqual(m.pickIds(A, ["1"], [], [], 1, "oldest", () => 0), ["3"])
assert.deepStrictEqual(m.pickIds(A, ["1"], [], ["1"], 3, "oldest", () => 0), ["2", "3", "1"])
const base = m.normalize({ albumIds: ["a"], landscapeOnly: true })
assert.strictEqual(m.poolStale({ fetchedAt: 1000, filterKey: "x", assets: [] }, base, 2000), true)
assert.strictEqual(m.intervalMs(m.normalize({ intervalMinutes: 10, onBattery: "slow" }), true), 1200000)
assert.strictEqual(m.intervalMs(m.normalize({ intervalMinutes: 10, onBattery: "pause" }), true), 0)
assert.strictEqual(m.parseJson("{bad"), null)
assert.deepStrictEqual(m.parseSharedLink("https://photos.example.com/share/AbC-12_3?x=1"), { url: "https://photos.example.com", key: "AbC-12_3" })
assert.strictEqual(m.parseSharedLink("https://photos.example.com/photos/1"), null)
assert.strictEqual(m.configured(m.normalize({ sharedLinks: ["https://h/share/k"] })), true)
assert.strictEqual(m.configured(m.normalize({ serverUrl: "https://h", minRating: 4 })), true)
assert.strictEqual(m.configured(m.normalize({ serverUrl: "https://h" })), false)
assert.strictEqual(m.backoffMs(1), 30000); assert.strictEqual(m.backoffMs(3), 120000); assert.strictEqual(m.backoffMs(20), 600000)
assert.strictEqual(m.caption({ city: "Oslo", country: "Norway", taken: "2025-05-20T10:00:00Z" }, d => d.getFullYear()), "Oslo, Norway · 2025")
console.log("Model.js smoke test passed")
EOF
}

if [[ ${1:-} == --check ]]; then
  check_model
  [[ -x "$here/tests/run.sh" ]] && "$here/tests/run.sh" | tail -1
  exit 0
fi

command -v omarchy >/dev/null 2>&1 || { echo "omarchy is required" >&2; exit 1; }
omarchy plugin validate "$here"
check_model
[[ -x "$here/tests/run.sh" ]] && "$here/tests/run.sh" | tail -1

mkdir -p "$(dirname "$target")"
rsync -a --delete --exclude .git "$here/" "$target/"
omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true
omarchy plugin enable "$plugin_id"
echo "Installed to $target. Click the picture icon in the bar to configure."
