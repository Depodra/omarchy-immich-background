#!/usr/bin/env bash
# Stores, checks, reads and clears the Immich API key.
#
# The key lives in the login keyring (secret-tool / libsecret) so it never
# sits in a config file. When no keyring is available it falls back to a
# mode-0600 file under ~/.local/state, read and written through state.py
# (descriptor-checked, never through a symlink).
#
#   secret.sh set     (key on stdin)   exit 2 when empty or malformed
#   secret.sh has     exit 0 when a key is stored, 1 when not; prints nothing
#   secret.sh get     prints the key; exit 1 when absent. Only immich.sh
#                     calls this: the shell process itself never sees the key.
#   secret.sh clear
#
# A key is accepted only when it is printable, has no spaces, quotes or
# backslashes and is at most 256 characters (every Immich key is), so a
# tampered fallback file can never inject a line into curl's config.
set -eu
umask 077

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/immich-background"
fallback="$state_dir/api-key"
attrs=(service omarchy-immich-background kind api-key)

have_keyring() { command -v secret-tool >/dev/null 2>&1; }
well_formed() { [[ ${#1} -le 256 && $1 =~ ^[[:graph:]]+$ && $1 != *[\"\\]* ]]; }
keyring_get() { have_keyring && secret-tool lookup "${attrs[@]}" 2>/dev/null; }
# Exit 4 (no file) is silent; a refused file (symlink, wrong owner) is reported.
file_get() { "$here/state.py" read "$fallback" 1024; }

case "${1:-}" in
  set)
    IFS= read -r key || true
    key="${key//[$'\r\n']/}"
    [[ -n $key ]] || { echo "secret.sh: empty key" >&2; exit 2; }
    well_formed "$key" || { echo "secret.sh: the key contains characters an Immich API key never has" >&2; exit 2; }
    if have_keyring && printf '%s' "$key" | secret-tool store --label='Omarchy Immich background API key' "${attrs[@]}" 2>/dev/null; then
      rm -f "$fallback"
      exit 0
    fi
    "$here/state.py" mkdir "$state_dir"
    printf '%s' "$key" | "$here/state.py" write "$fallback" 1024
    ;;
  has)
    key=$(keyring_get) && [[ -n $key ]] && exit 0
    key=$(file_get) && [[ -n $key ]] && exit 0
    exit 1
    ;;
  get)
    { key=$(keyring_get) && [[ -n $key ]]; } || key=$(file_get) || exit 1
    [[ -n $key ]] || exit 1
    well_formed "$key" || { echo "secret.sh: the stored key is malformed" >&2; exit 1; }
    printf '%s' "$key"
    ;;
  clear)
    have_keyring && secret-tool clear "${attrs[@]}" 2>/dev/null || true
    rm -f "$fallback"
    ;;
  *)
    echo "usage: secret.sh set|has|get|clear" >&2
    exit 2
    ;;
esac
