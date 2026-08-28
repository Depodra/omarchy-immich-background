#!/usr/bin/env bash
# Exercises scripts/immich.sh against the mock server. No compositor needed.
#   tests/run.sh          (uses port 2299; leaves your real key alone by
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
A=a0000000-0000-4000-8000-00000000000a; B=b0000000-0000-4000-8000-00000000000b
printf 'test-key-123' | "$S/secret.sh" set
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
f() { jq -nc "$1"; }
"$S/immich.sh" pool "$U" "$P" "$(f '{albumIds:["'$A'","'$B'"],landscapeOnly:true}')" >/dev/null;  check "albums landscape (pagination, rotated 5)" "$(ids)" "1,2,4,5,6"
"$S/immich.sh" pool "$U" "$P" "$(f '{includeFavorites:true,landscapeOnly:false}')" >/dev/null;       check "favourites only" "$(ids)" "1,3,6"
"$S/immich.sh" pool "$U" "$P" "$(f '{albumIds:["'$A'"],includeFavorites:true,landscapeOnly:false}')" >/dev/null; check "album + favourites dedup" "$(ids)" "1,2,3,6"
"$S/immich.sh" pool "$U" "$P" "$(f '{notInAlbum:true,landscapeOnly:false}')" >/dev/null;             check "not in album" "$(ids)" "7"
"$S/immich.sh" pool "$U" "$P" "$(f '{minRating:3,landscapeOnly:false}')" >/dev/null;                 check "rating >= 3 over whole library" "$(ids)" "1,2,4"
"$S/immich.sh" pool "$U" "$P" "$(f '{albumIds:["'$A'","'$B'"],minRating:4,landscapeOnly:false}')" >/dev/null; check "rating >= 4 within albums" "$(ids)" "1,4"
"$S/immich.sh" pool "$U" "$P" "$(f '{personIds:["c0000000-0000-4000-8000-000000000002"],landscapeOnly:false}')" >/dev/null; check "person filter" "$(ids)" "4,6"
"$S/immich.sh" pool "$U" "$P" "$(f '{tagIds:["d0000000-0000-4000-8000-000000000001"],landscapeOnly:false}')" >/dev/null;    check "tag filter" "$(ids)" "1,3"
"$S/immich.sh" pool "$U" "$P" "$(f '{takenAfter:"2023-01-01",takenBefore:"2024-12-31",landscapeOnly:false}')" >/dev/null;  check "date range" "$(ids)" "1,2"
"$S/immich.sh" pool "$U" "$P" "$(f '{sharedLinks:["'$U'/share/SHARE123"],landscapeOnly:true}')" >/dev/null;                  check "shared link (album, landscape)" "$(ids)" "4,5,6"
check "shared link assets tagged" "$(jq -r '.assets[0].shareKey' "$P")" "SHARE123"
"$S/immich.sh" pool "" "$P" "$(f '{sharedLinks:["'$U'/share/SHARE123"],landscapeOnly:false}')" >/dev/null;                   check "shared link without server url" "$(ids)" "4,5,6"
check "asset metadata" "$(jq -r '.assets[0] | "\(.city)|\(.taken[0:4])"' "$P")" "Oslo|2025"
check "shared link album name" "$(jq -r '.assets[0].album' "$P")" "Wallpapers"
"$S/immich.sh" pool "$U" "$P" "$(f '{albumIds:["'$A'","'$B'"],includeFavorites:true,landscapeOnly:false}')" >/dev/null
check "album names per asset" "$(jq -r '[.assets[] | "\(.id[7:8])=\(.album)"] | join(",")' "$P")" "1=Holidays,2=Holidays,3=Holidays,4=Wallpapers,5=Wallpapers,6=Wallpapers"
"$S/immich.sh" pool "$U" "$P" "$(f '{landscapeOnly:false}')" >/dev/null 2>&1 && check "no source rejected" "0" "1" || check "no source rejected" "$?" "2"
p1=$("$S/immich.sh" fetch "$U" "00000001-0000-4000-8000-000000000001" preview "$C");   check "fetch preview" "$(basename "$p1")" "00000001-0000-4000-8000-000000000001.jpg"
p2=$("$S/immich.sh" fetch "$U" "00000001-0000-4000-8000-000000000001" preview "$C");   check "fetch cached reuse" "$p2" "$p1"
p4=$("$S/immich.sh" fetch "" "00000004-0000-4000-8000-000000000004" original "$C" "$U" SHARE123); check "fetch via share key" "$(basename "$p4")" "00000004-0000-4000-8000-000000000004.jpg"
"$S/immich.sh" prune "$C" 1; check "prune keeps newest" "$(ls "$C" | wc -l)" "1"
check "cache dir private" "$(stat -c %a "$C")" "700"
check "downloaded photo private" "$(stat -c %a "$C"/*.jpg)" "600"
MOCK_REDIRECT=1 python3 "$here/mock-immich/server.py" "$((port+2))" >"$XDG_STATE_HOME/server3.log" 2>&1 &
server3=$!; sleep 1
"$S/immich.sh" albums "http://127.0.0.1:$((port+2))" >/dev/null 2>&1 && check "redirect not followed" "followed" "refused" || check "redirect not followed" "refused" "refused"
check "redirect target never requested" "$(grep -c 'albums-moved' "$XDG_STATE_HOME/server3.log")" "0"
kill $server3
"$S/secret.sh" clear
"$S/immich.sh" albums "$U" >/dev/null 2>&1 && check "no key" "0" "3" || check "no key exit 3" "$?" "3"
"$S/immich.sh" fetch "" "00000006-0000-4000-8000-000000000006" preview "$C" "$U" SHARE123 >/dev/null; check "share fetch needs no key" "$?" "0"
echo
if command -v node >/dev/null 2>&1; then
  node --test "$here"/*.test.js >"$XDG_STATE_HOME/node.log" 2>&1 && check "node tests (engine, link, model)" "0" "0" || { check "node tests" "1" "0"; tail -40 "$XDG_STATE_HOME/node.log"; }
fi
echo; echo "$pass passed, $failn failed"; (( failn == 0 ))
