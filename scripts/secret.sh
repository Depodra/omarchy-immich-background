#!/usr/bin/env bash
# Stores, reads and clears the Immich API key.
#
# The key lives in the login keyring (secret-tool / libsecret) so it never
# sits in shell.json. When no keyring is available it falls back to a
# mode-0600 file under ~/.local/state, which is still better than the config.
#
#   secret.sh set     (key on stdin)
#   secret.sh get     (prints key, exit 1 when absent)
#   secret.sh clear
set -eu

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/immich-background"
fallback="$state_dir/api-key"
attrs=(service omarchy-immich-background kind api-key)

have_keyring() {
  command -v secret-tool >/dev/null 2>&1
}

case "${1:-}" in
  set)
    IFS= read -r key || true
    key="${key//[$'\r\n']/}"
    [[ -n $key ]] || { echo "secret.sh: empty key" >&2; exit 2; }
    if have_keyring && printf '%s' "$key" | secret-tool store --label='Omarchy Immich background API key' "${attrs[@]}" 2>/dev/null; then
      rm -f "$fallback"
      exit 0
    fi
    mkdir -p "$state_dir"
    (umask 077; printf '%s' "$key" > "$fallback")
    ;;
  get)
    if have_keyring; then
      if key=$(secret-tool lookup "${attrs[@]}" 2>/dev/null) && [[ -n $key ]]; then
        printf '%s' "$key"
        exit 0
      fi
    fi
    if [[ -s $fallback ]]; then
      cat "$fallback"
      exit 0
    fi
    exit 1
    ;;
  clear)
    have_keyring && secret-tool clear "${attrs[@]}" 2>/dev/null || true
    rm -f "$fallback"
    ;;
  *)
    echo "usage: secret.sh set|get|clear" >&2
    exit 2
    ;;
esac
