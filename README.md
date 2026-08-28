# Immich Background for Omarchy

**Your own photos as the desktop background — pulled from Immich, changed on a
schedule, with the animation you choose.**

An [Omarchy](https://omarchy.org) shell plugin that rotates the desktop
background through photos from one or more albums on your
[Immich](https://immich.app) server. It runs inside the `omarchy-shell` process
you already have, follows the active theme, and is built to sit quietly on a
laptop battery.

## Features

- **Albums, not folders.** Pick any number of albums — yours or ones shared
  with you — and the plugin draws a random photo from across all of them. New
  photos in an album are picked up automatically at the next re-index.
- **Favourites too.** One toggle adds every photo you have marked as a
  favourite, wherever it lives, to the pool — or use favourites on their own
  without picking an album at all.
- **Your choice of animation.** Crossfade, slide, wipe, zoom, or an instant
  cut, at the speed you like. Every transition is a plain property animation:
  no shader effects, no offscreen layers, nothing that keeps the GPU busy once
  the change is done.
- **Laptop-friendly.** Nothing polls. One timer fires per interval; the *next*
  photo is fetched right after the current one is shown, so a change never
  waits on the network. On battery the plugin can rotate half as often or
  pause entirely (it listens to UPower rather than reading sysfs). Images are
  decoded at the screen's pixel size, never at the original's, and the default
  download is Immich's server-rendered preview rather than a 20 MB original.
- **Landscape only, if you want.** Portrait shots crop badly on a wide screen;
  skip them with one toggle. Orientation is read from EXIF, so a rotated
  photo counts correctly.
- **Plays nicely with Omarchy.** `omarchy theme set`, `omarchy theme bg set`,
  the lock screen and the background switcher all keep working: the plugin
  implements the same `background` IPC contract as the stock renderer and
  keeps Omarchy's current-background symlink pointing at what is on screen.
  A theme change simply gets a fresh photo.
- **Keyring-backed.** The API key lives in your login keyring via
  `secret-tool`, not in a config file, and is never passed on a command line.

## Requirements

- Omarchy 4 or newer (Quickshell shell).
- Immich **3.1 or newer**.
- `curl`, `jq`, `file`, `secret-tool` — all shipped with Omarchy.

## Install

```bash
omarchy plugin add https://github.com/Depodra/omarchy-immich-background.git --enable
```

Enabling the plugin switches Omarchy's own background renderer
(`omarchy.background`) off, because two services drawing the same layer
would fight over it. The panel's last button hands it back and disables this
plugin again; your settings are kept.

Then click the picture icon in the bar:

1. **Server** → *Edit…* — enter your Immich URL and an API key. Create the key
   in Immich under *Account settings → API keys* with the permissions listed
   under [API key permissions](#api-key-permissions) below.
2. **Albums** — tick one or more. The list loads from the server once the
   connection succeeds. *Include favourites* adds your favourited photos from
   the whole library (and works with no album selected).
3. **Rotation** and **Animation** — interval, battery behaviour, image size,
   transition style and duration.

The first photo appears as soon as an album is chosen.

### From the keyboard and the command line

| What | How |
|------|-----|
| Next photo | double-click the desktop, middle-click the bar icon, `n` in the panel, or `omarchy-shell immich-background next` |
| Pause / resume | right-click the bar icon, `p` in the panel, or `omarchy-shell immich-background toggle` |
| Theme switcher | right double-click the desktop |
| Omarchy's own background picker | middle double-click the desktop |
| Re-index the albums | *Re-index* in the panel, or `omarchy-shell immich-background refreshPool` |
| Status line | `omarchy-shell immich-background status` |

A Hyprland binding for the panel, in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + SHIFT + I", "Immich background", "omarchy shell shell toggle immich-background '{}'")
```

## API key permissions

Create the key in Immich under **Account settings → API keys** and tick only
these permissions. Each one maps to a single endpoint the plugin calls:

| Permission | Used for |
|------------|----------|
| `album.read` | `GET /api/albums` — listing your albums in the panel (and verifying the key) |
| `asset.read` | `POST /api/search/metadata` — indexing the photos in the chosen albums and, if enabled, your favourites |
| `asset.view` | `GET /api/assets/{id}/thumbnail?size=preview\|fullsize` — the *Preview* and *Full size* downloads |
| `asset.download` | `GET /api/assets/{id}/original` — the *Original* download, and the fallback when a full-size rendition is unavailable |

Optional: `user.read` lets the panel show which account the key belongs to
(`GET /api/users/me`). Without it the connection check verifies the key
against `/api/albums` instead. `GET /api/server/version` is public and needs
no permission.

Nothing is ever written to the server: no upload, update, delete or album
permission is required, and a key restricted to the four above cannot do more
than read the albums it can see.

## How it works

```
Panel.qml      bar icon + settings popout           writes  ~/.local/state/immich-background/settings.json
Service.qml    background layer on every screen,    reads   settings.json (watched), pool.json
               rotation timer, cache, IPC           runs    scripts/immich.sh, scripts/secret.sh
Wallpaper.qml  one layer-shell surface per screen; owns the two-image crossover
Model.js       pure logic: settings, picking, option tables (testable without a compositor)
scripts/       curl + jq client for the Immich API; keyring wrapper
```

- The **pool** is the list of candidate asset ids for the chosen albums, built
  with `POST /api/search/metadata` (paginated, `type: IMAGE`, EXIF for
  orientation; a second `isFavorite: true` query when favourites are included,
  de-duplicated by id). It is cached in `pool.json` and rebuilt when the
  albums, favourites toggle or orientation rule change, or every 12 hours.
- Each change picks a random id that has not been shown recently, downloads it
  into `~/.cache/immich-background/` (the newest 30 files are kept), shows it,
  then prefetches the following one.
- `preview` downloads Immich's ~1440 px server-side rendition; `fullsize` the
  server-rendered full-resolution image (falls back to the original);
  `original` the file as uploaded.

## Development

```bash
git clone https://github.com/Depodra/omarchy-immich-background.git
cd omarchy-immich-background
./install.sh          # validates, copies into ~/.config/omarchy/plugins, enables
```

The shell hot-reloads plugin code on save when the plugin lives directly under
`~/.config/omarchy/plugins/` (a symlinked checkout is not watched). Logs:

```bash
quickshell log -p /usr/share/omarchy/shell -t 100
```

`Model.js` is plain ES5 (the QML engine's dialect) and can be exercised with
node — see the smoke test in `install.sh --check`.

## Uninstall

Open the panel and choose *Hand the background back to Omarchy…*, or:

```bash
omarchy plugin enable omarchy.background
omarchy plugin remove immich-background
rm -rf ~/.cache/immich-background ~/.local/state/immich-background
secret-tool clear service omarchy-immich-background kind api-key
```

## License

MIT — see [LICENSE](LICENSE).
