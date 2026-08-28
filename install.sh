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
  command -v node >/dev/null 2>&1 || { echo "node not found; skipping Model.js and Engine.js tests"; return 0; }
  node --test "$here/tests/model.test.js" "$here/tests/engine.test.js" >/dev/null 2>&1 \
    || { node --test "$here/tests/model.test.js" "$here/tests/engine.test.js" 2>&1 | tail -40; return 1; }
  echo "Model.js and Engine.js tests passed"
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
