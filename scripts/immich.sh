#!/usr/bin/env bash
# Thin Immich API client for the Omarchy background plugin. Everything the
# plugin needs from the server goes through here so the QML side only ever
# parses small JSON documents and never sees the API key.
#
#   immich.sh check  <url>
#       -> {"ok":true,"version":"3.1.0","name":"...","email":"..."}
#   immich.sh albums <url>
#       -> [{"id":..,"name":..,"count":N,"shared":bool}, ...]
#   immich.sh pool   <url> <album-ids-csv> <landscape 0|1> <out-file> [favorites 0|1]
#       -> writes {"fetchedAt":epoch,"albumIds":[..],"landscape":bool,"favorites":bool,
#                  "assets":[{"id":..,"w":..,"h":..}]} to out-file, prints count.
#          With favorites=1 every favourite image in the library is added to
#          the album photos (album-ids may then be empty).
#   immich.sh fetch  <url> <asset-id> <preview|fullsize|original> <cache-dir>
#       -> downloads the image into cache-dir, prints the resulting path
#
# Requires curl and jq (both shipped with Omarchy). Exit codes: 0 ok,
# 1 request failed, 2 usage, 3 no API key stored.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CURL_TIMEOUT="${IMMICH_BG_TIMEOUT:-20}"

die() { echo "immich.sh: $*" >&2; exit "${2:-1}"; }

base_url() {
  local url="${1:-}"
  url="${url%/}"
  [[ -n $url ]] || die "server URL is empty" 2
  [[ $url == http://* || $url == https://* ]] || url="https://$url"
  url="${url%/api}"
  printf '%s' "$url"
}

api_key() {
  local key
  key=$("$here/secret.sh" get 2>/dev/null) || die "no API key stored" 3
  printf '%s' "$key"
}

# curl with the auth header taken from a temp config file, so the key never
# appears in the process table.
API_CFG=""
cleanup() { [[ -n ${API_CFG:-} ]] && rm -f "$API_CFG"; [[ -n ${POOL_TMP:-} ]] && rm -f "$POOL_TMP" "$POOL_TMP.next"; return 0; }
trap cleanup EXIT

api() {
  local key rc=0
  key=$(api_key)
  API_CFG=$(mktemp)
  printf 'header = "x-api-key: %s"\nheader = "Accept: application/json"\n' "$key" > "$API_CFG"
  if curl -fsSL --max-time "$CURL_TIMEOUT" --config "$API_CFG" "$@"; then rc=0; else rc=$?; fi
  rm -f "$API_CFG"
  API_CFG=""
  return "$rc"
}

cmd_check() {
  local url version me major minor
  url=$(base_url "$1")
  # /server/version is unauthenticated: distinguishes a wrong URL from a bad key.
  version=$(curl -fsSL --max-time "$CURL_TIMEOUT" -H 'Accept: application/json' "$url/api/server/version" 2>/dev/null) \
    || { jq -nc --arg m "Could not reach $url (is the URL right?)" '{ok:false,error:$m}'; exit 1; }
  major=$(jq -r '.major // 0' <<<"$version"); minor=$(jq -r '.minor // 0' <<<"$version")
  if (( major < 3 || (major == 3 && minor < 1) )); then
    jq -nc --arg v "$(jq -r '"\(.major).\(.minor).\(.patch)"' <<<"$version")" \
      '{ok:false,error:("Immich \($v) is older than the supported 3.1")}'
    exit 1
  fi
  # /users/me needs user.read, which the plugin does not otherwise use; fall
  # back to /albums (album.read, required anyway) so a minimal key still works.
  if ! me=$(api "$url/api/users/me" 2>/dev/null); then
    me='{}'
    api "$url/api/albums" >/dev/null 2>&1 \
      || { jq -nc --arg v "$(jq -r '"\(.major).\(.minor).\(.patch)"' <<<"$version")" \
            '{ok:false,version:$v,error:"Server reached but the API key was rejected or lacks album.read"}'; exit 1; }
  fi
  jq -nc --argjson v "$version" --argjson me "$me" \
    '{ok:true,version:"\($v.major).\($v.minor).\($v.patch)",name:($me.name // ""),email:($me.email // "")}'
}

cmd_albums() {
  local url
  url=$(base_url "$1")
  api "$url/api/albums" | jq -c '[ .[] | {id, name: .albumName, count: (.assetCount // 0), shared: (.shared // false)} ] | sort_by(.name | ascii_downcase)'
}

# Walks every page of one /search/metadata query, appending matching images
# to $tmp. $1 is the JSON filter object (albumIds or isFavorite).
search_pages() {
  local filter="$1" landscape="$2" tmp="$3" page body resp
  page=1
  while [[ -n $page ]] && (( page <= 100 )); do
    body=$(jq -nc --argjson filter "$filter" --argjson page "$page" \
      '$filter + {type: "IMAGE", withExif: true, size: 1000, page: $page}')
    resp=$(api -X POST -H 'Content-Type: application/json' --data "$body" "$url/api/search/metadata") || die "search failed"
    jq -c --argjson landscape "$landscape" --slurpfile acc "$tmp" '
      def dims: (.exifInfo // {}) as $e
        | (($e.exifImageWidth // 0) | tonumber? // 0) as $w
        | (($e.exifImageHeight // 0) | tonumber? // 0) as $h
        | (($e.orientation // "1") | tostring) as $o
        | if ($o | test("^[5-8]$")) then {w: $h, h: $w} else {w: $w, h: $h} end;
      $acc[0] + [ .assets.items[]
        | select(.type == "IMAGE")
        | {id} + dims
        | select($landscape == 0 or .w == 0 or .w >= .h) ]' <<<"$resp" > "$tmp.next"
    mv "$tmp.next" "$tmp"
    page=$(jq -r '.assets.nextPage // empty' <<<"$resp")
  done
}

cmd_pool() {
  local url ids landscape out favorites tmp count
  url=$(base_url "$1")
  ids="${2:-}"; landscape="${3:-0}"; out="${4:-}"; favorites="${5:-0}"
  [[ -n $out ]] || die "pool needs an output file" 2
  [[ -n $ids || $favorites == 1 ]] || die "pool needs album ids or favorites=1" 2
  POOL_TMP=$(mktemp)
  tmp="$POOL_TMP"
  printf '[]' > "$tmp"
  if [[ -n $ids ]]; then
    search_pages "$(jq -nc --arg ids "$ids" '{albumIds: ($ids | split(",") | map(select(length > 0)))}')" "$landscape" "$tmp"
  fi
  if [[ $favorites == 1 ]]; then
    search_pages '{"isFavorite": true}' "$landscape" "$tmp"
  fi
  count=$(jq 'unique_by(.id) | length' "$tmp")
  jq -c --arg ids "$ids" --argjson landscape "$landscape" --argjson favorites "$favorites" --arg now "$(date +%s)" \
    '{fetchedAt: ($now | tonumber), albumIds: ($ids | split(",") | map(select(length > 0))), landscape: ($landscape == 1), favorites: ($favorites == 1), assets: unique_by(.id)}' \
    "$tmp" > "$out.tmp"
  mv "$out.tmp" "$out"
  echo "$count"
}

cmd_fetch() {
  local url id quality dir tmp mime ext dest
  url=$(base_url "$1")
  id="${2:-}"; quality="${3:-preview}"; dir="${4:-}"
  [[ -n $id && -n $dir ]] || die "fetch needs an asset id and a cache dir" 2
  [[ $id =~ ^[0-9a-fA-F-]{36}$ ]] || die "asset id does not look like a UUID" 2
  mkdir -p "$dir"
  # Already cached under any extension? Reuse it.
  for f in "$dir/$id".*; do
    [[ -s $f ]] && { printf '%s\n' "$f"; exit 0; }
  done
  tmp="$dir/.$id.part"
  case "$quality" in
    original) api -o "$tmp" "$url/api/assets/$id/original" ;;
    fullsize) api -o "$tmp" "$url/api/assets/$id/thumbnail?size=fullsize" \
      || api -o "$tmp" "$url/api/assets/$id/original" ;;
    *)        api -o "$tmp" "$url/api/assets/$id/thumbnail?size=preview" ;;
  esac
  [[ -s $tmp ]] || { rm -f "$tmp"; die "empty download"; }
  mime=$(file -b --mime-type "$tmp" 2>/dev/null || echo "")
  case "$mime" in
    image/jpeg) ext=jpg ;;
    image/png) ext=png ;;
    image/webp) ext=webp ;;
    image/gif) ext=gif ;;
    image/bmp) ext=bmp ;;
    image/*) ext="${mime#image/}" ;;
    *) rm -f "$tmp"; die "server returned $mime, not an image" ;;
  esac
  dest="$dir/$id.$ext"
  mv "$tmp" "$dest"
  printf '%s\n' "$dest"
}

# Keep the cache bounded: newest N files survive. The currently shown image is
# also the newest-touched one, so it always survives.
cmd_prune() {
  local dir keep
  dir="${1:-}"; keep="${2:-30}"
  [[ -d $dir ]] || exit 0
  find "$dir" -maxdepth 1 -type f ! -name '.*' -printf '%T@ %p\0' \
    | sort -z -rn | tail -z -n +"$((keep + 1))" | cut -z -d' ' -f2- | xargs -0 -r rm -f
}

case "${1:-}" in
  check)  cmd_check "${2:-}" ;;
  albums) cmd_albums "${2:-}" ;;
  pool)   cmd_pool "${2:-}" "${3:-}" "${4:-0}" "${5:-}" "${6:-0}" ;;
  fetch)  cmd_fetch "${2:-}" "${3:-}" "${4:-preview}" "${5:-}" ;;
  prune)  cmd_prune "${2:-}" "${3:-30}" ;;
  *) die "usage: immich.sh check|albums|pool|fetch|prune ..." 2 ;;
esac
