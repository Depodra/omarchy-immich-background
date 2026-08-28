#!/usr/bin/env bash
# Developer sync: validate the working copy, copy it into the Omarchy plugin
# directory and enable it, so edits can be tried in the live shell. End users
# should use
#   omarchy plugin add https://github.com/Depodra/omarchy-immich-background.git --enable
#
#   scripts/dev-sync.sh            copy + enable
#   scripts/dev-sync.sh --check    run the node suites and the script tests only
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
plugin_id="io.github.depodra.omarchy-immich-background"
target="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/$plugin_id"

check_model() {
  command -v node >/dev/null 2>&1 || { echo "node not found; skipping node tests"; return 0; }
  node --test "$here"/tests/*.test.js >/dev/null 2>&1 \
    || { node --test "$here"/tests/*.test.js 2>&1 | tail -40; return 1; }
  echo "node tests passed"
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
