#!/usr/bin/env bash
# Thin Immich API client for the Omarchy background plugin. Everything the
# plugin needs from the server goes through here so the QML side only ever
# parses small JSON documents and never sees the API key.
#
#   immich.sh check  <url>
#       -> {"ok":true,"version":"3.1.0","name":"...","email":"..."}
#   immich.sh permissions <url>
#       -> {"album.read":true,"asset.read":true,"asset.view":true,"asset.download":false,
#           "user.read":false,"person.read":true,"tag.read":null}
#          true/false from the server's answer (403 = missing), null when the
#          probe could not tell (unreachable, or no asset to try a download on).
#   immich.sh albums <url>     -> [{"id","name","count","shared"}, ...]
#   immich.sh people <url>     -> [{"id","name"}, ...]           (person.read)
#   immich.sh tags   <url>     -> [{"id","name"}, ...]           (tag.read)
#   immich.sh pool   <url> <out-file> <filters-json>
#       -> writes {"fetchedAt","filterKey","assets":[{id,w,h,taken,city,country,name,album[,shareUrl,shareKey]}]}
#          and prints the asset count. filters-json is Model.poolFilters().
#   immich.sh fetch  <url> <asset-id> <preview|fullsize|original> <cache-dir> [share-url share-key]
#       -> downloads the image into cache-dir, prints the resulting path
#   immich.sh prune  <cache-dir> <keep>
#
# Environment: IMMICH_BG_INSECURE=1 skips TLS verification, IMMICH_BG_CACERT
# names a CA bundle, IMMICH_BG_TIMEOUT overrides the connect/API timeout and
# IMMICH_BG_DOWNLOAD_TIMEOUT the ceiling for one image download.
#
# Authenticated requests never follow redirects: curl forwards custom headers
# such as x-api-key across hosts, so a redirecting server could otherwise be
# handed the key. Only the unauthenticated /server/version probe follows one.
# Exit codes: 0 ok, 1 request failed, 2 usage, 3 no API key stored.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CURL_TIMEOUT="${IMMICH_BG_TIMEOUT:-20}"
DOWNLOAD_TIMEOUT="${IMMICH_BG_DOWNLOAD_TIMEOUT:-600}"
# Total time allowed for one api() call; cmd_fetch raises it for downloads.
API_MAX_TIME="$CURL_TIMEOUT"
url=""

die() { echo "immich.sh: $*" >&2; exit "${2:-1}"; }

API_CFG=""
POOL_TMP=""
cleanup() { [[ -n ${API_CFG:-} ]] && rm -f "$API_CFG" "$API_CFG.hdr"; [[ -n ${POOL_TMP:-} ]] && rm -f "$POOL_TMP" "$POOL_TMP.next"; return 0; }
trap cleanup EXIT

base_url() {
  local u="${1:-}"
  u="${u%/}"
  [[ -n $u ]] || die "server URL is empty" 2
  [[ $u == http://* || $u == https://* ]] || u="https://$u"
  u="${u%/api}"
  printf '%s' "$u"
}

api_key() {
  local key
  key=$("$here/secret.sh" get 2>/dev/null) || die "no API key stored" 3
  printf '%s' "$key"
}

tls_args() {
  [[ ${IMMICH_BG_INSECURE:-0} == 1 ]] && printf '%s\n' "--insecure"
  [[ -n ${IMMICH_BG_CACERT:-} ]] && printf '%s\n' "--cacert" "$IMMICH_BG_CACERT"
  return 0
}

# curl with the auth header taken from a temp config file, so the key never
# appears in the process table. With SHARE_KEY set, the request authenticates
# as a shared link instead and needs no API key. No -L (see the header).
api() {
  local rc=0 key
  local -a tls
  mapfile -t tls < <(tls_args)
  # A missing key must surface as exit 3, not as a curl 401 later.
  [[ -n ${SHARE_KEY:-} ]] || key=$(api_key)
  API_CFG=$(mktemp)
  if [[ -n ${SHARE_KEY:-} ]]; then
    printf 'header = "x-immich-share-key: %s"\nheader = "Accept: application/json"\n' "$SHARE_KEY" > "$API_CFG"
  else
    printf 'header = "x-api-key: %s"\nheader = "Accept: application/json"\n' "$key" > "$API_CFG"
  fi
  if curl -fsS --connect-timeout "$CURL_TIMEOUT" --max-time "$API_MAX_TIME" --speed-limit 1 --speed-time 30 \
      --dump-header "$API_CFG.hdr" --config "$API_CFG" "${tls[@]}" "$@"; then rc=0; else rc=$?; fi
  # -f only fails on 4xx/5xx; a redirect (which we refuse to follow) would
  # otherwise pass as an empty success.
  if (( rc == 0 )) && grep -qE '^HTTP/[0-9.]+ 3[0-9][0-9]' "$API_CFG.hdr" 2>/dev/null; then
    echo "immich.sh: server redirected the request; the plugin does not follow redirects on authenticated calls" >&2
    rc=1
  fi
  rm -f "$API_CFG" "$API_CFG.hdr"
  API_CFG=""
  return "$rc"
}

version_string() { jq -r '"\(.major).\(.minor).\(.patch)"' <<<"$1"; }

# Like api, but prints the HTTP status instead of the body and never fails:
# 000 when the request did not complete. Used by the permission probes, where
# a 403 is the answer rather than an error.
api_status() {
  local key
  local -a tls
  mapfile -t tls < <(tls_args)
  key=$(api_key)
  API_CFG=$(mktemp)
  printf 'header = "x-api-key: %s"\nheader = "Accept: application/json"\n' "$key" > "$API_CFG"
  curl -sS -o /dev/null -w '%{http_code}' --connect-timeout "$CURL_TIMEOUT" --max-time "$CURL_TIMEOUT" --config "$API_CFG" "${tls[@]}" "$@" 2>/dev/null || printf '000'
  rm -f "$API_CFG"
  API_CFG=""
}

# Maps a probe's status to JSON: 2xx yes, 401/403 no, anything else unknown.
verdict() {
  case "$1" in
    2*) printf 'true' ;;
    401|403) printf 'false' ;;
    *) printf 'null' ;;
  esac
}

# One request per permission the plugin can use. asset.view/asset.download
# need a real asset id, taken from the search probe; without one they stay
# null. Only the first byte of the image is asked for.
cmd_permissions() {
  local album asset user person tag view download search_resp asset_id
  url=$(base_url "$1")
  album=$(verdict "$(api_status "$url/api/albums")")
  user=$(verdict "$(api_status "$url/api/users/me")")
  person=$(verdict "$(api_status "$url/api/people?withHidden=false&size=1")")
  tag=$(verdict "$(api_status "$url/api/tags")")
  asset_id=""
  if search_resp=$(api -X POST -H 'Content-Type: application/json' \
      --data '{"type":"IMAGE","size":1,"page":1}' "$url/api/search/metadata" 2>/dev/null); then
    asset=true
    asset_id=$(jq -r '.assets.items[0].id // empty' <<<"$search_resp")
  else
    asset=$(verdict "$(api_status -X POST -H 'Content-Type: application/json' \
      --data '{"type":"IMAGE","size":1,"page":1}' "$url/api/search/metadata")")
  fi
  view=null; download=null
  if [[ -n $asset_id ]]; then
    view=$(verdict "$(api_status -r 0-0 "$url/api/assets/$asset_id/thumbnail?size=preview")")
    download=$(verdict "$(api_status -r 0-0 "$url/api/assets/$asset_id/original")")
  fi
  jq -nc --argjson album "$album" --argjson asset "$asset" --argjson view "$view" --argjson download "$download" \
    --argjson user "$user" --argjson person "$person" --argjson tag "$tag" \
    '{"album.read":$album,"asset.read":$asset,"asset.view":$view,"asset.download":$download,
      "user.read":$user,"person.read":$person,"tag.read":$tag}'
}

cmd_check() {
  local version me major minor
  local -a tls
  mapfile -t tls < <(tls_args)
  url=$(base_url "$1")
  # /server/version is unauthenticated: distinguishes a wrong URL from a bad key.
  version=$(curl -fsSL --max-time "$CURL_TIMEOUT" "${tls[@]}" -H 'Accept: application/json' "$url/api/server/version" 2>/dev/null) \
    || { jq -nc --arg m "Could not reach $url (is the URL right? self-signed certificate?)" '{ok:false,error:$m}'; exit 1; }
  major=$(jq -r '.major // 0' <<<"$version"); minor=$(jq -r '.minor // 0' <<<"$version")
  if (( major < 3 || (major == 3 && minor < 1) )); then
    jq -nc --arg v "$(version_string "$version")" '{ok:false,error:("Immich \($v) is older than the supported 3.1")}'
    exit 1
  fi
  # /users/me needs user.read, which the plugin does not otherwise use; fall
  # back to /albums (album.read, required anyway) so a minimal key still works.
  if ! me=$(api "$url/api/users/me" 2>/dev/null); then
    me='{}'
    api "$url/api/albums" >/dev/null 2>&1 \
      || { jq -nc --arg v "$(version_string "$version")" \
            '{ok:false,version:$v,error:"Server reached but the API key was rejected or lacks album.read"}'; exit 1; }
  fi
  jq -nc --argjson v "$version" --argjson me "$me" \
    '{ok:true,version:"\($v.major).\($v.minor).\($v.patch)",name:($me.name // ""),email:($me.email // "")}'
}

cmd_albums() {
  url=$(base_url "$1")
  api "$url/api/albums" | jq -c '[ .[] | {id, name: .albumName, count: (.assetCount // 0), shared: (.shared // false)} ] | sort_by(.name | ascii_downcase)'
}

cmd_people() {
  url=$(base_url "$1")
  api "$url/api/people?withHidden=false&size=1000" \
    | jq -c '[ (.people // [])[] | select((.name // "") != "") | {id, name} ] | sort_by(.name | ascii_downcase)'
}

cmd_tags() {
  url=$(base_url "$1")
  api "$url/api/tags" | jq -c '[ .[] | {id, name: (.value // .name)} ] | sort_by(.name | ascii_downcase)'
}

# One asset record per matching image, orientation-corrected, as a jq
# program fragment shared by every source.
ASSET_JQ='
  def dims: (.exifInfo // {}) as $e
    | (($e.exifImageWidth // 0) | tonumber? // 0) as $w
    | (($e.exifImageHeight // 0) | tonumber? // 0) as $h
    | (($e.orientation // "1") | tostring) as $o
    | if ($o | test("^[5-8]$")) then {w: $h, h: $w} else {w: $w, h: $h} end;
  def record: {id} + dims + {
      taken: ((.exifInfo // {}).dateTimeOriginal // .fileCreatedAt // ""),
      city: ((.exifInfo // {}).city // ""),
      country: ((.exifInfo // {}).country // ""),
      name: (.originalFileName // "")
    };
  def keep($landscape): select(.type == "IMAGE") | record | select($landscape == 0 or .w == 0 or .w >= .h);
'

# Walks every page of one /search/metadata query, appending matching images
# to $POOL_TMP. $1 is the JSON object of extra filter fields, $3 the album
# name the query is scoped to ("" for favourites, loose photos, library).
search_pages() {
  local extra="$1" landscape="$2" album="${3:-}" page body resp
  page=1
  while [[ -n $page ]] && (( page <= 100 )); do
    body=$(jq -nc --argjson extra "$extra" --argjson page "$page" \
      '$extra + {type: "IMAGE", withExif: true, size: 1000, page: $page}')
    resp=$(api -X POST -H 'Content-Type: application/json' --data "$body" "$url/api/search/metadata") || die "search failed"
    jq -c --argjson landscape "$landscape" --arg album "$album" --slurpfile acc "$POOL_TMP" "$ASSET_JQ"'
      $acc[0] + [ .assets.items[] | keep($landscape) | . + {album: $album} ]' <<<"$resp" > "$POOL_TMP.next"
    mv "$POOL_TMP.next" "$POOL_TMP"
    page=$(jq -r '.assets.nextPage // empty' <<<"$resp")
  done
}

# A shared link is its own source with its own server and auth. Its assets
# are tagged with the link so fetch knows how to authenticate.
shared_link_assets() {
  local link="$1" landscape="$2" share_url share_key resp
  share_url=$(sed -E 's#^(https?://[^/]+).*$#\1#' <<<"$link")
  share_key=$(sed -E 's#^.*/share/([A-Za-z0-9_-]+).*$#\1#' <<<"$link")
  [[ -n $share_url && -n $share_key && $share_key != "$link" ]] || die "not a shared link: $link" 2
  local saved_url="$url"
  url="$share_url"
  resp=$(SHARE_KEY="$share_key" api "$url/api/shared-links/me") || die "shared link failed: $link"
  url="$saved_url"
  jq -c --argjson landscape "$landscape" --arg su "$share_url" --arg sk "$share_key" --slurpfile acc "$POOL_TMP" "$ASSET_JQ"'
    ((.album // {}).albumName // "") as $album
    | $acc[0] + [ ((.assets // []) + ((.album // {}).assets // []))[] | keep($landscape) | . + {album: $album, shareUrl: $su, shareKey: $sk} ]' \
    <<<"$resp" > "$POOL_TMP.next"
  mv "$POOL_TMP.next" "$POOL_TMP"
}

cmd_pool() {
  local out filters landscape base count link source extra star min names album_id
  local -a sources ratings
  [[ -n ${1:-} ]] && url=$(base_url "$1") || url=""
  out="${2:-}"; filters="${3:-}"
  [[ -n $out && -n $filters ]] || die "pool needs an output file and a filters object" 2
  jq -e . <<<"$filters" >/dev/null 2>&1 || die "filters are not valid JSON" 2
  landscape=$(jq -r 'if .landscapeOnly == true then 1 else 0 end' <<<"$filters")
  # Filters that apply to every server-side query.
  base=$(jq -c '{}
    + (if (.personIds // [] | length) > 0 then {personIds: .personIds} else {} end)
    + (if (.tagIds // [] | length) > 0 then {tagIds: .tagIds} else {} end)
    + (if (.takenAfter // "") != "" then {takenAfter: (.takenAfter + "T00:00:00.000Z")} else {} end)
    + (if (.takenBefore // "") != "" then {takenBefore: (.takenBefore + "T23:59:59.999Z")} else {} end)' <<<"$filters")
  # Each source is one extra filter object merged onto the base.
  # Each source is {album: name, filter: {...}}; one query per album so
  # every asset knows which album it came from.
  sources=()
  if [[ -n $url ]]; then
    if jq -e '(.albumIds // [] | length) > 0' <<<"$filters" >/dev/null; then
      names=$(api "$url/api/albums" 2>/dev/null | jq -c 'map({key: .id, value: .albumName}) | from_entries' 2>/dev/null) || names='{}'
      while IFS= read -r album_id; do
        [[ -n $album_id ]] || continue
        sources+=("$(jq -nc --arg id "$album_id" --argjson names "$names" '{album: ($names[$id] // ""), filter: {albumIds: [$id]}}')")
      done < <(jq -r '.albumIds[]' <<<"$filters")
    fi
    jq -e '.includeFavorites == true' <<<"$filters" >/dev/null && sources+=('{"album": "", "filter": {"isFavorite": true}}')
    jq -e '.notInAlbum == true' <<<"$filters" >/dev/null && sources+=('{"album": "", "filter": {"isNotInAlbum": true}}')
    # Filters alone: the whole library, narrowed by them.
    if (( ${#sources[@]} == 0 )) && jq -e '($base != {}) or ((.minRating // 0) > 0)' --argjson base "$base" <<<"$filters" >/dev/null; then
      sources+=('{"album": "", "filter": {}}')
    fi
  fi
  # The API matches an exact rating, so "N stars or more" is one query per level.
  min=$(jq -r '.minRating // 0' <<<"$filters")
  ratings=()
  if (( min > 0 )); then for (( star = min; star <= 5; star++ )); do ratings+=("$star"); done; else ratings=(0); fi
  POOL_TMP=$(mktemp)
  printf '[]' > "$POOL_TMP"
  count=0
  for source in "${sources[@]}"; do
    for star in "${ratings[@]}"; do
      extra=$(jq -c --argjson b "$base" --argjson s "$star" '$b + .filter + (if $s > 0 then {rating: $s} else {} end)' <<<"$source")
      search_pages "$extra" "$landscape" "$(jq -r '.album' <<<"$source")"
      count=$((count + 1))
    done
  done
  while IFS= read -r link; do
    [[ -n $link ]] || continue
    shared_link_assets "$link" "$landscape"
    count=$((count + 1))
  done < <(jq -r '(.sharedLinks // [])[]' <<<"$filters")
  (( count > 0 )) || die "no photo source configured" 2
  count=$(jq 'unique_by(.id) | length' "$POOL_TMP")
  jq -c --arg key "$filters" --arg now "$(date +%s)" \
    '{fetchedAt: ($now | tonumber), filterKey: $key, assets: unique_by(.id)}' "$POOL_TMP" > "$out.tmp"
  mv "$out.tmp" "$out"
  echo "$count"
}

cmd_fetch() {
  local id quality dir share_url share_key tmp mime ext dest f
  id="${2:-}"; quality="${3:-preview}"; dir="${4:-}"; share_url="${5:-}"; share_key="${6:-}"
  [[ -n $id && -n $dir ]] || die "fetch needs an asset id and a cache dir" 2
  [[ $id =~ ^[0-9a-fA-F-]{36}$ ]] || die "asset id does not look like a UUID" 2
  if [[ -n $share_url && -n $share_key ]]; then url=$(base_url "$share_url"); export SHARE_KEY="$share_key"; else url=$(base_url "$1"); fi
  # Personal photos: keep the cache and every file in it private to the user.
  umask 077
  mkdir -p "$dir" && chmod 700 "$dir"
  API_MAX_TIME="$DOWNLOAD_TIMEOUT"
  for f in "$dir/$id".*; do
    [[ -s $f ]] && { touch "$f"; printf '%s\n' "$f"; exit 0; }
  done
  tmp="$dir/.$id.part"
  case "$quality" in
    original) api -o "$tmp" "$url/api/assets/$id/original" ;;
    fullsize) api -o "$tmp" "$url/api/assets/$id/thumbnail?size=fullsize" \
      || api -o "$tmp" "$url/api/assets/$id/original" ;;
    *)        api -o "$tmp" "$url/api/assets/$id/thumbnail?size=preview" ;;
  esac
  [[ -s $tmp ]] || { rm -f "$tmp"; die "empty download"; }
  # Only formats Qt's built-in decoders handle. Anything else (SVG, TIFF,
  # HEIC via plugins) is refused rather than handed to a less-tested decoder;
  # Immich's preview and fullsize renditions are always JPEG or WebP anyway.
  mime=$(file -b --mime-type "$tmp" 2>/dev/null || echo "")
  case "$mime" in
    image/jpeg) ext=jpg ;;
    image/png) ext=png ;;
    image/webp) ext=webp ;;
    image/gif) ext=gif ;;
    image/bmp) ext=bmp ;;
    *) rm -f "$tmp"; die "server returned $mime, which is not a supported image type" ;;
  esac
  dest="$dir/$id.$ext"
  mv "$tmp" "$dest"
  printf '%s\n' "$dest"
}

# Keep the cache bounded: newest N files (by last use) survive.
cmd_prune() {
  local dir keep
  dir="${1:-}"; keep="${2:-30}"
  [[ -d $dir ]] || exit 0
  find "$dir" -maxdepth 1 -type f ! -name '.*' -printf '%T@ %p\0' \
    | sort -z -rn | tail -z -n +"$((keep + 1))" | cut -z -d' ' -f2- | xargs -0 -r rm -f
}

case "${1:-}" in
  check)  cmd_check "${2:-}" ;;
  permissions) cmd_permissions "${2:-}" ;;
  albums) cmd_albums "${2:-}" ;;
  people) cmd_people "${2:-}" ;;
  tags)   cmd_tags "${2:-}" ;;
  pool)   cmd_pool "${2:-}" "${3:-}" "${4:-}" ;;
  fetch)  cmd_fetch "${2:-}" "${3:-}" "${4:-preview}" "${5:-}" "${6:-}" "${7:-}" ;;
  prune)  cmd_prune "${2:-}" "${3:-30}" ;;
  *) die "usage: immich.sh check|permissions|albums|people|tags|pool|fetch|prune ..." 2 ;;
esac
