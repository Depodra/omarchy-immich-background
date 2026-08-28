// Loads the plugin's `.pragma library` JS files in node, honouring their
// `.import "X.js" as Name` lines, so the same code runs in tests and QML.
"use strict"
const fs = require("fs")
const path = require("path")
const cache = {}
function load(file) {
  const abs = path.resolve(__dirname, "..", file)
  if (cache[abs]) return cache[abs]
  let src = fs.readFileSync(abs, "utf8").replace(/^\.pragma library\s*$/m, "")
  const deps = {}
  src = src.replace(/^\.import\s+"([^"]+)"\s+as\s+(\w+)\s*$/mg, (_, dep, name) => { deps[name] = load(dep); return "" })
  const names = Object.keys(deps)
  const exportsList = [...src.matchAll(/^function\s+(\w+)/mg)].map(m => m[1])
  const vars = [...src.matchAll(/^var\s+(\w+)/mg)].map(m => m[1])
  const body = src + "\nreturn {" + exportsList.concat(vars).map(n => `${n}: ${n}`).join(", ") + "};"
  cache[abs] = new Function(...names, body)(...names.map(n => deps[n]))
  return cache[abs]
}
module.exports = { load }
