#!/usr/bin/env bash
# Exercises scripts/immich.sh, secret.sh and state.py against the mock
# server. No compositor needed.
#   tests/run.sh          (uses ports 2299-2304; leaves your real key alone by
#                          pointing the secret store at a temp XDG_STATE_HOME)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
port=2299
export XDG_STATE_HOME="$(mktemp -d)"
export PATH="$here/fake-bin:$PATH"   # secret-tool stand-in: force the file fallback
mkdir -p "$here/fake-bin"; printf '#!/bin/sh\nexit 1\n' > "$here/fake-bin/secret-tool"; chmod +x "$here/fake-bin/secret-tool"
python3 "$here/mock-immich/server.py" "$port" >"$XDG_STATE_HOME/server.log" 2>&1 &
server=$!
trap 'kill $server 2>/dev/null; rm -rf "$XDG_STATE_HOME" "$here/fake-bin"' EXIT
sleep 1
U="http://127.0.0.1:$port"; S="$root/scripts"; P="$XDG_STATE_HOME/pool.json"; C="$XDG_STATE_HOME/cache"
pass=0; failn=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "ok   $1"; else failn=$((failn+1)); echo "FAIL $1: got '$2' want '$3'"; fi; }
ids() { jq -r '[.assets[].id[7:8]] | join(",")' "$P"; }
# The filters object goes to `pool` on stdin, as the shell sends it.
pool() { printf '%s' "$2" | "$S/immich.sh" pool "$1" "$P"; }
f() { jq -nc "$1"; }
A=a0000000-0000-4000-8000-00000000000a; B=b0000000-0000-4000-8000-00000000000b

# ---- key storage
"$S/secret.sh" has >/dev/null 2>&1 && check "has: nothing stored" "0" "1" || check "has: nothing stored" "$?" "1"
printf 'bad"key' | "$S/secret.sh" set 2>/dev/null && check "set rejects a quote" "0" "2" || check "set rejects a quote" "$?" "2"
printf 'test-key-123' | "$S/secret.sh" set
check "has: key stored"  "$("$S/secret.sh" has; echo $?)" "0"
check "has prints nothing" "$("$S/secret.sh" has)" ""
check "fallback key file private" "$(stat -c %a "$XDG_STATE_HOME/immich-background/api-key")" "600"

# ---- server
check "check ok"        "$("$S/immich.sh" check "$U" | jq -r .ok)" "true"
check "permissions all" "$("$S/immich.sh" permissions "$U" | jq -c '[to_entries[].value] | unique')" "[true]"
MOCK_DENY=asset.download,person.read,tag.read python3 "$here/mock-immich/server.py" "$((port+1))" >"$XDG_STATE_HOME/server2.log" 2>&1 &
server2=$!; sleep 1
check "permissions denied" "$("$S/immich.sh" permissions "http://127.0.0.1:$((port+1))" | jq -r '[to_entries[] | select(.value == false) | .key] | join(",")')" "asset.download,person.read,tag.read"
check "permissions denied still sees assets" "$("$S/immich.sh" permissions "http://127.0.0.1:$((port+1))" | jq -r '"\(.["asset.read"]),\(.["asset.view"])"')" "true,true"
kill $server2
check "albums"          "$("$S/immich.sh" albums "$U" | jq -r 'map(.name) | join(",")')" "Holidays,Wallpapers"
check "people"          "$("$S/immich.sh" people "$U" | jq -r 'map(.name) | join(",")')" "Alice,Bob"
check "tags"            "$("$S/immich.sh" tags "$U" | jq -r 'map(.name) | join(",")')" "beach,city"

# ---- pool: sources and filters
pool "$U" "$(f '{albumIds:["'$A'","'$B'"],landscapeOnly:true}')" >/dev/null;  check "albums landscape (pagination, rotated 5)" "$(ids)" "1,2,4,5,6"
pool "$U" "$(f '{includeFavorites:true,landscapeOnly:false}')" >/dev/null;       check "favourites only" "$(ids)" "1,3,6"
pool "$U" "$(f '{albumIds:["'$A'"],includeFavorites:true,landscapeOnly:false}')" >/dev/null; check "album + favourites dedup" "$(ids)" "1,2,3,6"
pool "$U" "$(f '{notInAlbum:true,landscapeOnly:false}')" >/dev/null;             check "not in album" "$(ids)" "7"
pool "$U" "$(f '{minRating:3,landscapeOnly:false}')" >/dev/null;                 check "rating >= 3 over whole library" "$(ids)" "1,2,4"
pool "$U" "$(f '{albumIds:["'$A'","'$B'"],minRating:4,landscapeOnly:false}')" >/dev/null; check "rating >= 4 within albums" "$(ids)" "1,4"
pool "$U" "$(f '{personIds:["c0000000-0000-4000-8000-000000000002"],landscapeOnly:false}')" >/dev/null; check "person filter" "$(ids)" "4,6"
pool "$U" "$(f '{tagIds:["d0000000-0000-4000-8000-000000000001"],landscapeOnly:false}')" >/dev/null;    check "tag filter" "$(ids)" "1,3"
pool "$U" "$(f '{takenAfter:"2023-01-01",takenBefore:"2024-12-31",landscapeOnly:false}')" >/dev/null;  check "date range" "$(ids)" "1,2"
pool "$U" "$(f '{sharedLinks:["'$U'/share/SHARE123"],landscapeOnly:true}')" >/dev/null;                  check "shared link (album, landscape)" "$(ids)" "4,5,6"
check "shared link assets tagged" "$(jq -r '.assets[0].shareKey' "$P")" "SHARE123"
pool "" "$(f '{sharedLinks:["'$U'/share/SHARE123"],landscapeOnly:false}')" >/dev/null;                   check "shared link without server url" "$(ids)" "4,5,6"
check "asset metadata" "$(jq -r '.assets[0] | "\(.city)|\(.taken[0:4])"' "$P")" "Oslo|2025"
check "shared link album name" "$(jq -r '.assets[0].album' "$P")" "Wallpapers"
filters='{"albumIds":["'$A'","'$B'"],"includeFavorites":true,"landscapeOnly":false}'
pool "$U" "$filters" >/dev/null
check "album names per asset" "$(jq -r '[.assets[] | "\(.id[7:8])=\(.album)"] | join(",")' "$P")" "1=Holidays,2=Holidays,3=Holidays,4=Wallpapers,5=Wallpapers,6=Wallpapers"
check "filterKey is the stdin document verbatim" "$(jq -r '.filterKey' "$P")" "$filters"
check "pool file private" "$(stat -c %a "$P")" "600"
pool "$U" "$(f '{landscapeOnly:false}')" >/dev/null 2>&1 && check "no source rejected" "0" "2" || check "no source rejected" "$?" "2"
pool "$U" 'not json' >/dev/null 2>&1 && check "filters must be JSON" "0" "2" || check "filters must be JSON" "$?" "2"
pool "$U" "$(f '{albumIds:["not-a-uuid","'$A'"],landscapeOnly:false}')" >/dev/null; check "non-UUID ids dropped before sending" "$(ids)" "1,2,3"
check "bad shared link refused" "$(pool "" "$(f '{sharedLinks:["'$U'/share/bad key"]}')" >/dev/null 2>&1; echo $?)" "2"

# ---- fetch
p1=$("$S/immich.sh" fetch "$U" "00000001-0000-4000-8000-000000000001" preview "$C");   check "fetch preview" "$(basename "$p1")" "00000001-0000-4000-8000-000000000001.jpg"
p2=$("$S/immich.sh" fetch "$U" "00000001-0000-4000-8000-000000000001" preview "$C");   check "fetch cached reuse" "$p2" "$p1"
p4=$(printf '{"url":"%s","key":"SHARE123"}' "$U" | "$S/immich.sh" fetch "" "00000004-0000-4000-8000-000000000004" original "$C" --share)
check "fetch via share key on stdin" "$(basename "$p4")" "00000004-0000-4000-8000-000000000004.jpg"
check "share document malformed refused" "$(printf '{"url":"%s","key":"bad key"}' "$U" | "$S/immich.sh" fetch "" "00000005-0000-4000-8000-000000000005" preview "$C" --share >/dev/null 2>&1; echo $?)" "2"
check "share key on argv refused" "$("$S/immich.sh" fetch "" "00000005-0000-4000-8000-000000000005" preview "$C" "$U" SHARE123 >/dev/null 2>&1; echo $?)" "2"
check "bad asset id refused" "$("$S/immich.sh" fetch "$U" "../../etc/passwd" preview "$C" >/dev/null 2>&1; echo $?)" "2"
"$S/immich.sh" prune "$C" 1; check "prune keeps newest" "$(ls "$C" | wc -l)" "1"
check "cache dir private" "$(stat -c %a "$C")" "700"
check "downloaded photo private" "$(stat -c %a "$C"/*.jpg)" "600"

# ---- redirects
MOCK_REDIRECT=1 python3 "$here/mock-immich/server.py" "$((port+2))" >"$XDG_STATE_HOME/server3.log" 2>&1 &
server3=$!; sleep 1
"$S/immich.sh" albums "http://127.0.0.1:$((port+2))" >/dev/null 2>&1 && check "redirect not followed" "followed" "refused" || check "redirect not followed" "refused" "refused"
check "redirect target never requested" "$(grep -c 'albums-moved' "$XDG_STATE_HOME/server3.log")" "0"
kill $server3
MOCK_VERSION_REDIRECT=1 python3 "$here/mock-immich/server.py" "$((port+3))" >"$XDG_STATE_HOME/server4.log" 2>&1 &
server4=$!; sleep 1
vr=$("$S/immich.sh" check "http://127.0.0.1:$((port+3))" || true)
check "version probe refuses the redirect" "$(jq -r .ok <<<"$vr")" "false"
check "version probe names the target" "$(jq -r .error <<<"$vr" | grep -c 'redirected to https://photos.example.invalid')" "1"
check "version probe: one request only" "$(grep -c 'server/version' "$XDG_STATE_HOME/server4.log")" "1"
kill $server4

# ---- size and list caps
MOCK_HUGE=2000000 python3 "$here/mock-immich/server.py" "$((port+4))" >"$XDG_STATE_HOME/server5.log" 2>&1 &
server5=$!; sleep 1
huge_err=$(IMMICH_BG_MAX_RESPONSE=200000 "$S/immich.sh" albums "http://127.0.0.1:$((port+4))" 2>&1 >/dev/null || true)
check "oversized response aborted" "$(grep -c 'exceeded the 200000-byte limit' <<<"$huge_err")" "1"
check "oversized response exit 1" "$(IMMICH_BG_MAX_RESPONSE=200000 "$S/immich.sh" albums "http://127.0.0.1:$((port+4))" >/dev/null 2>&1; echo $?)" "1"
kill $server5
MOCK_ALBUMS=2100 python3 "$here/mock-immich/server.py" "$((port+5))" >"$XDG_STATE_HOME/server6.log" 2>&1 &
server6=$!; sleep 1
check "album list capped at 2000" "$("$S/immich.sh" albums "http://127.0.0.1:$((port+5))" | jq 'length')" "2000"
kill $server6

# ---- key gone
"$S/secret.sh" clear
"$S/immich.sh" albums "$U" >/dev/null 2>&1 && check "no key" "0" "3" || check "no key exit 3" "$?" "3"
printf '{"url":"%s","key":"SHARE123"}' "$U" | "$S/immich.sh" fetch "" "00000006-0000-4000-8000-000000000006" preview "$C" --share >/dev/null; check "share fetch needs no key" "$?" "0"

# ---- state.py: descriptor-checked reads and symlink-safe writes
D="$XDG_STATE_HOME/st"
"$S/state.py" mkdir "$D"; check "mkdir private" "$(stat -c %a "$D")" "700"
chmod 755 "$D"; "$S/state.py" mkdir "$D"; check "mkdir tightens an open directory" "$(stat -c %a "$D")" "700"
printf '{"a":1}' | "$S/state.py" write "$D/a.json" 100
check "write then read" "$("$S/state.py" read "$D/a.json" 100)" '{"a":1}'
check "written file private" "$(stat -c %a "$D/a.json")" "600"
check "no temp file left" "$(ls -A "$D" | wc -l)" "1"
check "read missing exit 4" "$("$S/state.py" read "$D/none.json" 100 2>/dev/null; echo $?)" "4"
ln -s /etc/hostname "$D/link.json"
check "read refuses a symlink" "$("$S/state.py" read "$D/link.json" 100 2>&1 >/dev/null | grep -c 'symbolic link')" "1"
check "read refuses a file over the cap" "$("$S/state.py" read "$D/a.json" 3 >/dev/null 2>&1; echo $?)" "1"
check "write refuses a payload over the cap" "$(head -c 200 /dev/zero | "$S/state.py" write "$D/a.json" 100 >/dev/null 2>&1; echo $?)" "1"
check "refused write leaves the file" "$("$S/state.py" read "$D/a.json" 100)" '{"a":1}'
mkfifo "$D/fifo.json"
check "read refuses a fifo" "$("$S/state.py" read "$D/fifo.json" 100 2>&1 >/dev/null | grep -c 'not a regular file')" "1"
ln -s "$D/target.json" "$D/b.json"
printf 'x' | "$S/state.py" write "$D/b.json" 100
check "write replaces a symlink instead of following it" "$([[ -L "$D/b.json" ]] && echo link || echo file),$([[ -e "$D/target.json" ]] && echo written || echo untouched)" "file,untouched"
ln -s "$D" "$XDG_STATE_HOME/dirlink"
check "read refuses a symlinked directory" "$("$S/state.py" read "$XDG_STATE_HOME/dirlink/a.json" 100 2>&1 >/dev/null | grep -c 'symbolic link')" "1"
chmod 755 "$D"
check "read refuses a directory others can enter" "$("$S/state.py" read "$D/a.json" 100 2>&1 >/dev/null | grep -c 'accessible to other users')" "1"
check "write refuses a directory others can enter" "$(printf 'x' | "$S/state.py" write "$D/a.json" 100 >/dev/null 2>&1; echo $?)" "1"
chmod 700 "$D"

# ---- credentials never on a command line: looked at mid-request, against a
# server that answers slowly. Whatever launched this script (a terminal, a
# tool) may carry these literals on its own command line, so its ancestry
# is left out. The canary proves the scan can see argv.
ancestors() { local p=$$; while (( p > 1 )); do echo "$p"; p=$(awk '/^PPid:/{print $2}' "/proc/$p/status" 2>/dev/null || echo 1); done; }
argv_hits() {
  local pid hits=0 own
  own=$(for p in $(ancestors); do tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null; echo; done)
  for pid in $(pgrep -f "$1"); do
    grep -qxF -- "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null; echo)" <<<"$own" || hits=$((hits+1))
  done
  echo "$hits"
}
MOCK_SLOW=2 python3 "$here/mock-immich/server.py" "$((port+6))" >"$XDG_STATE_HOME/server7.log" 2>&1 &
server7=$!; sleep 1
printf 'test-key-123' | "$S/secret.sh" set
bash -c 'sleep 3; true' canary-SHARE123 & canary=$!
( printf '{"url":"http://127.0.0.1:%s","key":"SHARE123"}' "$((port+6))" | "$S/immich.sh" fetch "" "00000002-0000-4000-8000-000000000002" preview "$C" --share >/dev/null 2>&1 ) & bg1=$!
( "$S/immich.sh" albums "http://127.0.0.1:$((port+6))" >/dev/null 2>&1 ) & bg2=$!
sleep 1
check "argv scan sees the canary" "$(argv_hits 'canary-SHARE123')" "1"
check "share key never on a command line while fetching" "$(argv_hits 'SHARE123')" "1"
check "API key never on a command line while listing" "$(argv_hits 'test-key-123')" "0"
wait $bg1 $bg2 $canary || true
kill $server7

echo
if command -v node >/dev/null 2>&1; then
  node --test "$here"/*.test.js >"$XDG_STATE_HOME/node.log" 2>&1 && check "node tests (engine, link, model, scheduler)" "0" "0" || { check "node tests" "1" "0"; tail -40 "$XDG_STATE_HOME/node.log"; }
fi
echo; echo "$pass passed, $failn failed"; (( failn == 0 ))
