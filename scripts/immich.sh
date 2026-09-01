#!/usr/bin/env bash
# Thin Immich API client for the Omarchy background plugin. Everything the
# plugin needs from the server goes through here so the QML side only ever
# parses small, capped JSON documents and never sees the API key.
#
#   immich.sh check  <url>
#       -> {"ok":true,"version":"3.1.0","name":"...","email":"..."}
#   immich.sh permissions <url>
#       -> {"album.read":true,"asset.read":true,"asset.view":true,"asset.download":false,
#           "user.read":false,"person.read":true,"tag.read":null}
#          true/false from the server's answer (403 = missing), null when the
#          probe could not tell (unreachable, or no asset to try a download on).
#   immich.sh albums <url>     -> [{"id","name","count","shared"}, ...]   (at most 2000)
#   immich.sh people <url>     -> [{"id","name"}, ...]     (person.read; at most 1000)
#   immich.sh tags   <url>     -> [{"id","name"}, ...]     (tag.read; at most 5000)
#   immich.sh pool   <url> <out-file>                        filters JSON on stdin
#       -> writes {"fetchedAt","filterKey","assets":[{id,w,h,taken,city,country,name,album[,shareUrl,shareKey]}]}
#          (at most 20000 assets) and prints the asset count. The filters
#          object is Model.poolFilters(); it can hold shared links, whose
#          keys are credentials, which is why it arrives on stdin, not argv.
#   immich.sh fetch  <url> <asset-id> <preview|fullsize|original> <cache-dir> [--share]
#       -> downloads the image into cache-dir, prints the resulting path.
#          With --share, {"url","key"} for the shared link is read from stdin.
#   immich.sh prune  <cache-dir> <keep>
#
# Environment: IMMICH_BG_INSECURE=1 skips TLS verification, IMMICH_BG_CACERT
# names a CA bundle, IMMICH_BG_TIMEOUT overrides the connect/API timeout,
# IMMICH_BG_DOWNLOAD_TIMEOUT the ceiling for one image download,
# IMMICH_BG_MAX_RESPONSE the byte cap on one API response (16 MiB) and
# IMMICH_BG_MAX_DOWNLOAD the cap on one image (256 MiB).
#
# Boundaries:
# - No request follows a redirect. curl forwards custom headers such as
#   x-api-key across hosts, so a redirecting server could otherwise be handed
#   the key; a 3xx is an error, and the version probe reports where the
#   server wanted to send us so the user can enter that address instead.
# - The key reaches curl as a config document on stdin (--config -): never
#   argv, never the environment, never a file. Shared-link keys and the
#   filters document that carries them reach jq on stdin too: no credential
#   is ever an argument to any process this script starts.
# - curl runs with --disable (-q), so a ~/.curlrc cannot re-enable
#   redirects or switch on verbose output behind these guarantees.
# - Every response is capped with --max-filesize, which aborts a transfer the
#   moment it passes the limit, with or without a Content-Length. On top of
#   that every list is truncated and every string field cut to 200
#   characters before it leaves this script.
# - Only http and https, with URL globbing off, so a URL is only ever a URL.
# - pool.json and the cache directory are written through state.py, which
#   checks the directory's owner and mode on a descriptor and never follows
#   a symlink.
# Exit codes: 0 ok, 1 request failed, 2 usage, 3 no API key stored.
set -euo pipefail
shopt -s inherit_errexit
umask 077

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CURL_TIMEOUT="${IMMICH_BG_TIMEOUT:-20}"
DOWNLOAD_TIMEOUT="${IMMICH_BG_DOWNLOAD_TIMEOUT:-600}"
API_MAX_BYTES="${IMMICH_BG_MAX_RESPONSE:-16777216}"
DOWNLOAD_MAX_BYTES="${IMMICH_BG_MAX_DOWNLOAD:-268435456}"
# Total time and size allowed for one api() call; cmd_fetch raises both.
API_MAX_TIME="$CURL_TIMEOUT"
MAX_BYTES="$API_MAX_BYTES"
MAX_ALBUMS=2000
MAX_PEOPLE=1000
MAX_TAGS=5000
MAX_ASSETS=20000
MAX_PAGES=100
MAX_IDS=200
MAX_LINKS=50
MAX_STDIN=1048576
POOL_MAX_BYTES=16777216
FIELD=200
RE_UUID='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
RE_SHARE_HOST='^https?://[A-Za-z0-9.-]+(:[0-9]+)?$'
RE_SHARE_KEY='^[A-Za-z0-9_-]{1,128}$'
RE_DATE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
url=""
SHARE_KEY=""

die() { echo "immich.sh: $*" >&2; exit "${2:-1}"; }

CURL_ERR=""
POOL_TMP=""
FETCH_TMP=""
cleanup() {
  [[ -n $CURL_ERR ]] && rm -f "$CURL_ERR"
  [[ -n $POOL_TMP ]] && rm -f "$POOL_TMP" "$POOL_TMP.next"
  [[ -n $FETCH_TMP ]] && rm -f "$FETCH_TMP"
  return 0
}
trap cleanup EXIT

# Options every curl call gets: no ~/.curlrc (--disable has to come first,
# so a user's own "location" or "verbose" cannot undo what follows), quiet
# but with errors, no URL globbing, http(s) only, the connect timeout, and
# the TLS choices from the panel.
curl_base() {
  printf '%s\n' --disable --silent --show-error --globoff --proto '=http,https' --connect-timeout "$CURL_TIMEOUT"
  [[ ${IMMICH_BG_INSECURE:-0} == 1 ]] && printf '%s\n' --insecure
  [[ -n ${IMMICH_BG_CACERT:-} ]] && printf '%s\n' --cacert "$IMMICH_BG_CACERT"
  return 0
}

base_url() {
  local u="${1:-}"
  u="${u%/}"
  [[ -n $u ]] || die "server URL is empty" 2
  [[ $u == http://* || $u == https://* ]] || u="https://$u"
  u="${u%/api}"
  printf '%s' "$u"
}

well_formed() { [[ ${#1} -le 256 && $1 =~ ^[[:graph:]]+$ && $1 != *[\"\\]* ]]; }

api_key() {
  local key
  key=$("$here/secret.sh" get) || die "no API key stored" 3
  well_formed "$key" || die "stored API key is malformed" 3
  printf '%s' "$key"
}

# The curl config carrying the auth header, written to curl's stdin. With
# SHARE_KEY set the request authenticates as a shared link instead.
auth_config() {
  if [[ -n $SHARE_KEY ]]; then printf 'header = "x-immich-share-key: %s"\n' "$SHARE_KEY"
  else printf 'header = "x-api-key: %s"\n' "$1"; fi
  printf 'header = "Accept: application/json"\n'
}

# Reads the HTTP status and redirect target that --write-out left on stderr.
read_status() { sed -n 's/^immich-status=\([0-9]*\) .*$/\1/p' "$1" | tail -n 1; }
read_where() { sed -n 's/^immich-status=[0-9]* //p' "$1" | tail -n 1 | head -c "$FIELD"; }
read_message() { grep -v '^immich-status=' "$1" | head -c 500 || true; }

# An authenticated request. Body to stdout (or wherever -o points), capped at
# MAX_BYTES and API_MAX_TIME. The status arrives on stderr via --write-out,
# so a 3xx — which -f would let through as an empty success — is refused
# and a 4xx/5xx is an error with the code.
api() {
  local rc=0 key="" status where msg
  local -a base
  mapfile -t base < <(curl_base)
  # A missing key must surface as exit 3 before anything is sent.
  [[ -n $SHARE_KEY ]] || key=$(api_key) || return 3
  CURL_ERR=$(mktemp)
  auth_config "$key" | curl "${base[@]}" --config - --max-time "$API_MAX_TIME" --max-filesize "$MAX_BYTES" \
      --speed-limit 1 --speed-time 30 \
      --write-out '%{stderr}immich-status=%{http_code} %{redirect_url}\n' "$@" 2>"$CURL_ERR" || rc=$?
  status=$(read_status "$CURL_ERR"); where=$(read_where "$CURL_ERR"); msg=$(read_message "$CURL_ERR")
  rm -f "$CURL_ERR"; CURL_ERR=""
  if (( rc == 63 )); then echo "immich.sh: the server's response exceeded the $MAX_BYTES-byte limit" >&2; return 1; fi
  if (( rc != 0 )); then echo "immich.sh: ${msg:-request failed (curl $rc)}" >&2; return 1; fi
  case "$status" in
    2*) return 0 ;;
    3*) echo "immich.sh: the server redirected the request${where:+ to $where}; the plugin never follows redirects" >&2; return 1 ;;
    *)  echo "immich.sh: HTTP ${status:-000}" >&2; return 1 ;;
  esac
}

# Like api, but prints the HTTP status instead of the body and never fails:
# 000 when the request did not complete. Used by the permission probes, where
# a 403 is the answer rather than an error.
api_status() {
  local key code
  local -a base
  mapfile -t base < <(curl_base)
  key=$(api_key)
  code=$(auth_config "$key" | curl "${base[@]}" --config - --max-time "$CURL_TIMEOUT" --max-filesize 65536 \
    -o /dev/null -w '%{http_code}' "$@" 2>/dev/null) || true
  printf '%s' "${code:-000}"
}

# Maps a probe's status to JSON: 2xx yes, 401/403 no, anything else unknown.
verdict() {
  case "$1" in
    2*) printf 'true' ;;
    401|403) printf 'false' ;;
    *) printf 'null' ;;
  esac
}

# "major.minor.patch" from the version document, each part reduced to a
# whole number in 0..999999: a field the server did not send as one cannot
# reach the arithmetic in cmd_check or the panel.
VERSION_JQ='def n: (. // 0) | tonumber? // 0 | floor | if . < 0 then 0 elif . > 999999 then 999999 else . end;'
version_string() { jq -r "$VERSION_JQ"'"\(.major | n).\(.minor | n).\(.patch | n)"' <<<"$1"; }
version_part() { jq -r --arg k "$2" "$VERSION_JQ"'.[$k] | n' <<<"$1"; }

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
    asset_id=$(jq -r --arg re "$RE_UUID" '(.assets.items[0].id // "") | tostring | select(test($re))' <<<"$search_resp" 2>/dev/null || true)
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
  local version me major minor status where
  local -a base
  mapfile -t base < <(curl_base)
  url=$(base_url "$1")
  # /server/version is unauthenticated: distinguishes a wrong URL from a bad
  # key. It does not follow a redirect either; where the server wanted to
  # send us is reported so the user can enter that address.
  CURL_ERR=$(mktemp)
  version=$(curl "${base[@]}" --max-time "$CURL_TIMEOUT" --max-filesize 65536 -H 'Accept: application/json' \
      --write-out '%{stderr}immich-status=%{http_code} %{redirect_url}\n' "$url/api/server/version" 2>"$CURL_ERR") || true
  status=$(read_status "$CURL_ERR"); where=$(read_where "$CURL_ERR")
  rm -f "$CURL_ERR"; CURL_ERR=""
  case "$status" in
    2*) ;;
    3*) jq -nc --arg m "The server redirected to ${where:-another address}; enter that address as the server URL" '{ok:false,error:$m}'; exit 1 ;;
    *)  jq -nc --arg m "Could not reach $url (is the URL right? self-signed certificate?)" '{ok:false,error:$m}'; exit 1 ;;
  esac
  jq -e 'type == "object" and (.major | type) == "number"' <<<"$version" >/dev/null 2>&1 \
    || { jq -nc --arg m "$url did not answer like an Immich server" '{ok:false,error:$m}'; exit 1; }
  major=$(version_part "$version" major); minor=$(version_part "$version" minor)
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
  jq -c --arg v "$(version_string "$version")" --argjson f "$FIELD" \
    '{ok:true, version:$v, name:((.name // "") | tostring | .[:$f]), email:((.email // "") | tostring | .[:$f])}' <<<"$me"
}

# Lists come back already cut down: ids must be UUIDs, names are truncated,
# and the list itself is capped.
cmd_albums() {
  local resp
  url=$(base_url "$1")
  resp=$(api "$url/api/albums") || exit $?
  jq -c --arg re "$RE_UUID" --argjson max "$MAX_ALBUMS" --argjson f "$FIELD" '
    [ (if type == "array" then . else [] end)[]
      | select(((.id // "") | tostring) | test($re))
      | {id: (.id | tostring), name: ((.albumName // "") | tostring | .[:$f]),
         count: (((.assetCount // 0) | tonumber? // 0) | floor), shared: (.shared == true)} ]
    | sort_by(.name | ascii_downcase) | .[:$max]' <<<"$resp"
}

cmd_people() {
  local resp
  url=$(base_url "$1")
  resp=$(api "$url/api/people?withHidden=false&size=$MAX_PEOPLE") || exit $?
  jq -c --arg re "$RE_UUID" --argjson max "$MAX_PEOPLE" --argjson f "$FIELD" '
    [ ((.people // []) | if type == "array" then . else [] end)[]
      | select(((.id // "") | tostring) | test($re)) | select((.name // "") != "")
      | {id: (.id | tostring), name: (.name | tostring | .[:$f])} ]
    | sort_by(.name | ascii_downcase) | .[:$max]' <<<"$resp"
}

cmd_tags() {
  local resp
  url=$(base_url "$1")
  resp=$(api "$url/api/tags") || exit $?
  jq -c --arg re "$RE_UUID" --argjson max "$MAX_TAGS" --argjson f "$FIELD" '
    [ (if type == "array" then . else [] end)[]
      | select(((.id // "") | tostring) | test($re))
      | {id: (.id | tostring), name: ((.value // .name // "") | tostring | .[:$f])} ]
    | sort_by(.name | ascii_downcase) | .[:$max]' <<<"$resp"
}

# One asset record per matching image, orientation-corrected, as a jq
# program fragment shared by every source. Strings are cut to $f characters.
ASSET_JQ='
  def str: (. // "") | tostring | .[:$f];
  def num: (. // 0) | tonumber? // 0 | floor;
  def dims: (.exifInfo // {}) as $e
    | ($e.exifImageWidth | num) as $w
    | ($e.exifImageHeight | num) as $h
    | (($e.orientation // "1") | tostring) as $o
    | if ($o | test("^[5-8]$")) then {w: $h, h: $w} else {w: $w, h: $h} end;
  def record: {id: (.id | tostring)} + dims + {
      taken: ((.exifInfo // {}).dateTimeOriginal // .fileCreatedAt | str),
      city: ((.exifInfo // {}).city | str),
      country: ((.exifInfo // {}).country | str),
      name: (.originalFileName | str)
    };
  def keep($landscape): select(.type == "IMAGE") | select(((.id // "") | tostring) | test($re))
    | record | select($landscape == 0 or .w == 0 or .w >= .h);
'

pool_count() { jq 'length' "$POOL_TMP"; }

# Walks every page of one /search/metadata query, appending matching images
# to $POOL_TMP. $1 is the JSON object of extra filter fields, $3 the album
# name the query is scoped to ("" for favourites, loose photos, library).
# Stops after MAX_PAGES pages or once the pool holds MAX_ASSETS.
search_pages() {
  local extra="$1" landscape="$2" album="${3:-}" page body resp
  page=1
  while [[ -n $page ]] && (( page <= MAX_PAGES )) && (( $(pool_count) < MAX_ASSETS )); do
    body=$(jq -nc --argjson extra "$extra" --argjson page "$page" \
      '$extra + {type: "IMAGE", withExif: true, size: 1000, page: $page}')
    resp=$(api -X POST -H 'Content-Type: application/json' --data "$body" "$url/api/search/metadata") || die "search failed" "$?"
    jq -c --argjson landscape "$landscape" --arg album "$album" --arg re "$RE_UUID" --argjson f "$FIELD" --argjson max "$MAX_ASSETS" \
      --slurpfile acc "$POOL_TMP" "$ASSET_JQ"'
      ($acc[0] + [ ((.assets.items // []) | if type == "array" then . else [] end)[] | keep($landscape) | . + {album: $album} ]) | .[:$max]' \
      <<<"$resp" > "$POOL_TMP.next"
    mv "$POOL_TMP.next" "$POOL_TMP"
    page=$(jq -r '(.assets.nextPage // empty) | tostring | select(test("^[0-9]{1,6}$"))' <<<"$resp")
  done
}

# A shared link is its own source with its own server and auth. Its assets
# are tagged with the link so fetch knows how to authenticate.
shared_link_assets() {
  local link="$1" landscape="$2" share_url share_key resp shown=""
  # A refusal names the host alone (no userinfo either): everything after
  # it is the key, and stderr ends up in the panel and the shell log.
  [[ $link == *://* ]] && { shown="${link#*://}"; shown="${shown%%/*}"; shown="${shown##*@}"; }
  [[ $link =~ ^(https?://[A-Za-z0-9.-]+(:[0-9]+)?)/share/([A-Za-z0-9_-]{1,128})$ ]] \
    || die "not a shared link: ${shown:-?}/share/… (expected https://host[:port]/share/<key>)" 2
  share_url="${BASH_REMATCH[1]}"; share_key="${BASH_REMATCH[3]}"
  local saved_url="$url"
  url="$share_url"; SHARE_KEY="$share_key"
  resp=$(api "$url/api/shared-links/me") || die "shared link failed: $share_url/share/…"
  url="$saved_url"; SHARE_KEY=""
  # The key reaches jq on stdin, ahead of the response, never as --arg: a
  # jq argument is a command line like any other. It matched
  # [A-Za-z0-9_-]+ above, so quoting it makes a JSON string literal.
  { printf '"%s"\n' "$share_key"; printf '%s\n' "$resp"; } \
    | jq -c --argjson landscape "$landscape" --arg su "$share_url" --arg re "$RE_UUID" --argjson f "$FIELD" --argjson max "$MAX_ASSETS" \
      --slurpfile acc "$POOL_TMP" "$ASSET_JQ"'
      . as $sk | input
      | ((.album // {}).albumName | str) as $album
      | ($acc[0] + [ ((.assets // []) + ((.album // {}).assets // []))[] | keep($landscape) | . + {album: $album, shareUrl: $su, shareKey: $sk} ]) | .[:$max]' \
      > "$POOL_TMP.next"
  mv "$POOL_TMP.next" "$POOL_TMP"
}

cmd_pool() {
  local out raw filters landscape base count link source extra star min names album_id
  local -a sources ratings
  [[ -n ${1:-} ]] && url=$(base_url "$1") || url=""
  out="${2:-}"
  [[ -n $out ]] || die "pool needs an output file" 2
  # The filters arrive on stdin (they may hold shared-link keys) and are
  # stored verbatim as the pool's filterKey, which the shell compares with
  # its own serialisation to decide whether the pool is stale.
  raw=$(head -c "$((MAX_STDIN + 1))")
  (( $(printf '%s' "$raw" | wc -c) <= MAX_STDIN )) || die "filters larger than $MAX_STDIN bytes" 2
  jq -e 'type == "object"' <<<"$raw" >/dev/null 2>&1 || die "filters are not a JSON object" 2
  # Everything sent to the server is reduced to its valid shape first: ids
  # to UUIDs, dates to YYYY-MM-DD, the rating to 0-5, lists to their caps.
  filters=$(jq -c --arg re "$RE_UUID" --arg date "$RE_DATE" --argjson ids "$MAX_IDS" --argjson links "$MAX_LINKS" '
    def ids: (. // []) | if type == "array" then [ .[] | strings | select(test($re)) ] | .[:$ids] else [] end;
    def day: (. // "") | tostring | if test($date) then . else "" end;
    { albumIds: (.albumIds | ids), personIds: (.personIds | ids), tagIds: (.tagIds | ids),
      sharedLinks: ((.sharedLinks // []) | if type == "array" then [ .[] | strings ] | .[:$links] else [] end),
      includeFavorites: (.includeFavorites == true), notInAlbum: (.notInAlbum == true),
      landscapeOnly: (.landscapeOnly == true),
      minRating: (((.minRating // 0) | tonumber? // 0) | floor | if . < 0 then 0 elif . > 5 then 5 else . end),
      takenAfter: (.takenAfter | day), takenBefore: (.takenBefore | day) }' <<<"$raw")
  landscape=$(jq -r 'if .landscapeOnly then 1 else 0 end' <<<"$filters")
  # Filters that apply to every server-side query.
  base=$(jq -c '{}
    + (if (.personIds | length) > 0 then {personIds: .personIds} else {} end)
    + (if (.tagIds | length) > 0 then {tagIds: .tagIds} else {} end)
    + (if .takenAfter != "" then {takenAfter: (.takenAfter + "T00:00:00.000Z")} else {} end)
    + (if .takenBefore != "" then {takenBefore: (.takenBefore + "T23:59:59.999Z")} else {} end)' <<<"$filters")
  # Each source is {album: name, filter: {...}}; one query per album so
  # every asset knows which album it came from.
  sources=()
  if [[ -n $url ]]; then
    if jq -e '(.albumIds | length) > 0' <<<"$filters" >/dev/null; then
      names=$(cmd_albums "$url" 2>/dev/null | jq -c 'map({key: .id, value: .name}) | from_entries' 2>/dev/null) || names='{}'
      while IFS= read -r album_id; do
        [[ -n $album_id ]] || continue
        sources+=("$(jq -nc --arg id "$album_id" --argjson names "$names" '{album: ($names[$id] // ""), filter: {albumIds: [$id]}}')")
      done < <(jq -r '.albumIds[]' <<<"$filters")
    fi
    jq -e '.includeFavorites' <<<"$filters" >/dev/null && sources+=('{"album": "", "filter": {"isFavorite": true}}')
    jq -e '.notInAlbum' <<<"$filters" >/dev/null && sources+=('{"album": "", "filter": {"isNotInAlbum": true}}')
    # Filters alone: the whole library, narrowed by them.
    if (( ${#sources[@]} == 0 )) && jq -e '($base != {}) or (.minRating > 0)' --argjson base "$base" <<<"$filters" >/dev/null; then
      sources+=('{"album": "", "filter": {}}')
    fi
  fi
  # The API matches an exact rating, so "N stars or more" is one query per level.
  min=$(jq -r '.minRating' <<<"$filters")
  ratings=()
  if (( min > 0 )); then for (( star = min; star <= 5; star++ )); do ratings+=("$star"); done; else ratings=(0); fi
  # The working list carries shared-link keys, so it lives beside the
  # destination in the private state directory (made ours and 0700 by
  # state.py), not in the shared temp directory; the EXIT trap removes it.
  "$here/state.py" mkdir "$(dirname "$out")"
  POOL_TMP=$(mktemp -p "$(dirname "$out")" .pool.XXXXXXXX)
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
  done < <(jq -r '.sharedLinks[]' <<<"$filters")
  (( count > 0 )) || die "no photo source configured" 2
  count=$(jq 'unique_by(.id) | length' "$POOL_TMP")
  # The filters document becomes filterKey verbatim. It can hold shared-link
  # keys, so it reaches jq as one raw string on stdin (-Rs), never as --arg;
  # the asset list comes in by file.
  printf '%s' "$raw" | jq -Rsc --arg now "$(date +%s)" --argjson max "$MAX_ASSETS" --slurpfile pool "$POOL_TMP" \
    '{fetchedAt: ($now | tonumber), filterKey: ., assets: ($pool[0] | unique_by(.id) | .[:$max])}' \
    | "$here/state.py" write "$out" "$POOL_MAX_BYTES"
  echo "$count"
}

cmd_fetch() {
  local id quality dir mode share share_url share_key tmp mime ext dest f
  id="${2:-}"; quality="${3:-preview}"; dir="${4:-}"; mode="${5:-}"
  [[ -n $id && -n $dir ]] || die "fetch needs an asset id and a cache dir" 2
  [[ $id =~ $RE_UUID ]] || die "asset id does not look like a UUID" 2
  case "$quality" in preview|fullsize|original) ;; *) die "unknown image size $quality" 2 ;; esac
  if [[ $mode == --share ]]; then
    # The shared link's server and key come on stdin, never on the command line.
    share=$(head -c 4097)
    (( $(printf '%s' "$share" | wc -c) <= 4096 )) || die "share document larger than 4096 bytes" 2
    share_url=$(jq -r '.url // empty' <<<"$share" 2>/dev/null) || die "share document is not JSON" 2
    share_key=$(jq -r '.key // empty' <<<"$share")
    [[ $share_url =~ $RE_SHARE_HOST && $share_key =~ $RE_SHARE_KEY ]] || die "share document is malformed" 2
    url=$(base_url "$share_url"); SHARE_KEY="$share_key"
  elif [[ -n $mode ]]; then
    die "unknown option $mode" 2
  else
    url=$(base_url "$1")
  fi
  # Personal photos: the cache is ours and private, checked on a descriptor.
  "$here/state.py" mkdir "$dir"
  API_MAX_TIME="$DOWNLOAD_TIMEOUT"
  MAX_BYTES="$DOWNLOAD_MAX_BYTES"
  for f in "$dir/$id".*; do
    [[ -s $f ]] && { touch "$f"; printf '%s\n' "$f"; exit 0; }
  done
  tmp="$dir/.$id.part"
  rm -f "$tmp"
  FETCH_TMP="$tmp"
  case "$quality" in
    original) api -o "$tmp" "$url/api/assets/$id/original" ;;
    fullsize) api -o "$tmp" "$url/api/assets/$id/thumbnail?size=fullsize" \
      || api -o "$tmp" "$url/api/assets/$id/original" ;;
    *)        api -o "$tmp" "$url/api/assets/$id/thumbnail?size=preview" ;;
  esac
  [[ -s $tmp ]] || die "empty download"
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
    *) die "server returned $mime, which is not a supported image type" ;;
  esac
  dest="$dir/$id.$ext"
  mv "$tmp" "$dest"
  FETCH_TMP=""
  printf '%s\n' "$dest"
}

# Keep the cache bounded: newest N files (by last use) survive.
cmd_prune() {
  local dir keep
  dir="${1:-}"; keep="${2:-30}"
  [[ -d $dir ]] || exit 0
  [[ $keep =~ ^[0-9]{1,6}$ ]] || die "keep must be a number" 2
  find "$dir" -maxdepth 1 -type f ! -name '.*' -printf '%T@ %p\0' \
    | sort -z -rn | tail -z -n +"$((keep + 1))" | cut -z -d' ' -f2- | xargs -0 -r rm -f
}

case "${1:-}" in
  check)  cmd_check "${2:-}" ;;
  permissions) cmd_permissions "${2:-}" ;;
  albums) cmd_albums "${2:-}" ;;
  people) cmd_people "${2:-}" ;;
  tags)   cmd_tags "${2:-}" ;;
  pool)   cmd_pool "${2:-}" "${3:-}" ;;
  fetch)  cmd_fetch "${2:-}" "${3:-}" "${4:-preview}" "${5:-}" "${6:-}" ;;
  prune)  cmd_prune "${2:-}" "${3:-30}" ;;
  *) die "usage: immich.sh check|permissions|albums|people|tags|pool|fetch|prune ..." 2 ;;
esac
