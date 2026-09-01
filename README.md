# Immich Background for Omarchy

**Your own photos as the desktop background — pulled from Immich, changed on a
schedule, with the animation you choose.**

An [Omarchy](https://omarchy.org) shell plugin that rotates the desktop
background through photos from your [Immich](https://immich.app) server. It
runs inside the `omarchy-shell` process you already have, follows the active
theme, and is built to sit quietly on a laptop battery.

## Features

**Where the photos come from**
- **Albums** — any number of them, yours or shared with you.
- **Favourites** — everything you have starred, from anywhere in the library.
- **Photos not in any album**, and **shared links** someone sent you
  (`https://…/share/…`), which need no account or API key at all.
- **Filters** on top of any source: people, tags, minimum star rating, a
  date range, landscape-only. Filters alone turn the whole library into the
  source.
- **Never show again** for a photo you would rather not see, and an order
  choice: shuffle, newest first, or oldest first.
- **Check permissions** in the panel lists what your API key can do, feature
  by feature, and greys out what it cannot.

**How it looks**
- **Animation** — crossfade, slide, wipe, zoom, or an instant cut, at the
  speed you like. Every transition is a plain property animation: no shader
  effects, no offscreen layers.
- **Fit** — fill the screen (crop), or show the whole photo over a soft
  backdrop made from a 32 px decode of the same file (a blur without a blur
  shader).
- **A different photo on each screen**, optional.
- **Ken Burns** slow zoom, optional — and only while on mains power.
- **Lock screen** follows the desktop or keeps a fixed image of your choice.
- **Notify on change** with where and when the photo was taken, off by default.
- **Photo details on the background** — where and when it was taken, the
  file name and the album, in a corner of the desktop; off by default.
- **Now showing** in the panel: the photo with where and when it was taken
  on it, the file name, *Open in Immich*, *Copy link* and *Never show
  again* — one card per screen when each has its own photo.
- A panel that reads at a glance: the settings sit on a shelf of six tiles
  whose values are shown as tokens; a tile that needs attention is flagged;
  opening one takes the shelf's place and remembers where you were.

**Laptop-friendly**
- Almost nothing polls. One timer fires per interval; the next photos are
  fetched right after the current ones are shown, so a change never waits on
  the network. A once-a-minute clock check notices a resume from sleep, and
  while rotating with *Pause downloads on metered connections* on, the
  NetworkManager metered flag is read once a minute.
- **On battery** rotate half as often or pause (UPower events, not sysfs).
- **Only change when the desktop can be seen** — no download while the screen
  is off or a window is fullscreen.
- **Metered connections** (NetworkManager's flag) pause downloads and rotate
  through what is already on disk. **Download ahead** keeps up to 20 photos
  ready for the train.
- Images are decoded at the screen's pixel size, never the original's; the
  default download is Immich's server-rendered preview, not a 20 MB original.
- A failing server — whether the connection check, the index or a download
  failed — backs off (30 s → 10 min) and the status line says *Server
  unreachable since 09:12*; cached photos keep rotating meanwhile. A rejected
  key is reported, not retried.

**Plays nicely with Omarchy**
- `omarchy theme set`, `omarchy theme bg set`, the lock screen and the
  background switcher keep working: the plugin implements the same
  `background` IPC contract as the stock renderer and keeps Omarchy's
  current-background symlink pointing at what is on screen. A theme change
  simply gets a fresh photo.
- Self-signed servers are supported (CA file or skip verification); the panel
  warns when a server is reached over plain http.

**Boundaries**
- The API key lives in your login keyring via `secret-tool`, never in a config
  file. It reaches `curl` as a config document on stdin — never a command
  line, never the environment, never a file — and the shell process itself
  only ever asks *whether* a key is stored.
- Shared-link keys travel the same way: the filters that index a link and the
  credentials that download from it go to `immich.sh` on stdin, `immich.sh`
  hands them on to `jq` on stdin (a `--arg` is a command line too), the
  settings file that holds them is written through stdin, and *Copy link*
  hands the URL to `wl-copy` on stdin. The one deliberate exception is *Open
  in Immich*, which passes the link to `xdg-open` — the browser has to
  receive it, as it would from any other app. The test suite runs the scripts
  with `jq` and `curl` shims that log every argument they are given and
  asserts that no key ever appears.
- No request follows a redirect: `curl` forwards custom headers such as
  `x-api-key` across hosts, so a redirecting server could otherwise be handed
  the key. The unauthenticated version probe does not follow one either; it
  reports the address the server wanted so you can enter that instead. `curl`
  runs with `--disable`, so a `location` or `verbose` line in your own
  `~/.curlrc` cannot quietly undo either guarantee.
- Every response is capped — 16 MiB per API call, 256 MiB per image, and
  `--max-filesize` aborts a transfer the moment it passes the limit, with or
  without a `Content-Length`. Every list is cut (2000 albums, 1000 people,
  5000 tags, 20000 photos) and every string field to 200 characters before it
  leaves the script. The shell then applies its own, independent caps to what
  it receives, kills a script that exceeds them before anything is parsed, and
  holds at most 32 waiting calls per lane.
- The plugin's own files (`settings.json`, `state.json`, `pool.json`,
  `ui.json`, the key fallback) are only read and written through
  `scripts/state.py`: the directory and the file are checked on the
  descriptors then used — owned by you, private, a regular file, never a
  symlink, at most the file's byte cap — and a write is an `O_EXCL` temp file
  renamed over the name, so a symlink planted there is replaced, never
  written through.
- Downloaded photos and the photo index are user-only (mode 700 / 600); only
  JPEG, PNG, WebP, GIF and BMP downloads are accepted; asset ids must be
  UUIDs; and a file name a script hands back is used only if it lies directly
  in the cache and names the asset that was asked for.
- Server-supplied strings render as plain text everywhere: the overlay, the
  panel and notifications. Angle brackets are neutralised at the boundary as
  well, so a component that auto-detects rich text never sees a tag.

## Requirements

- Omarchy 4 or newer (Quickshell shell).
- Immich **3.1 or newer**.
- `curl`, `jq`, `file`, `secret-tool`, `wl-copy`, `xdg-open` and `python3`
  (for `scripts/state.py`) — all part of Omarchy's base install.

## Install

```bash
omarchy plugin add https://github.com/Depodra/omarchy-immich-background.git --enable
```

Enabling the plugin switches Omarchy's own background renderer
(`omarchy.background`) off, because two services drawing the same layer
would fight over it. The panel's last button hands it back and disables this
plugin again; your settings are kept.

Then click the picture icon in the bar. What is on screen sits at the top
with the status line and the pause/next buttons; anything that needs you
(a connection error, Omarchy's own renderer still on) takes the slot under
it; the settings sit on a shelf of six tiles below:

1. **Server** — your Immich URL and an API key (permissions below), with
   the permissions listed as a checklist to tick in Immich's key dialog.
   *Check permissions* lists what the stored key can do, feature by feature;
   it also runs on its own after every successful connection. Shared links
   alone need neither.
2. **Photos to draw from** — tick albums, favourites, loose photos, or paste a
   shared link. Narrow with **Filters** if you like.
3. **Rotation**, **Display** and **Downloads** — interval, order, battery
   behaviour, animation, fit, per-screen photos, lock screen, photo details
   overlay (where and when it was taken, file name, album — in a corner of
   the desktop), image size.

Each tile shows the group's values as tokens; a tile that needs attention
is flagged. Opening a tile takes the shelf's place — the breadcrumb at the
top leads back — and the panel remembers which group you left open. On a
first run it opens straight in **Server**.

The first photo appears as soon as a source is chosen.

### From the keyboard and the command line

| What | How |
|------|-----|
| Next photo | double-click the desktop, middle-click the bar icon, `n` in the panel, or `omarchy-shell immich-background next` |
| Pause / resume | right-click the bar icon, `p` in the panel, or `omarchy-shell immich-background toggle` (also `pause` · `resume`) |
| Open this photo in Immich | `o` in the panel, or `omarchy-shell immich-background open` |
| Copy its link | *Copy link* in the panel, or `omarchy-shell immich-background copy` |
| Never show this photo again | *Never show again* on its card, or `omarchy-shell immich-background exclude` (the first screen's photo) |
| Theme switcher | right double-click the desktop |
| Omarchy's own background picker | middle double-click the desktop |
| Re-index the sources | *Re-index* in the panel, or `omarchy-shell immich-background refreshPool` |
| Status / current file / link | `omarchy-shell immich-background status` · `current` · `link` |

A Hyprland binding for the panel, in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + SHIFT + I", "Immich background", "omarchy shell shell toggle io.github.depodra.omarchy-immich-background '{}'")
```

## API key permissions

Create the key in Immich under **Account settings → API keys** and tick only
what you use. Each permission maps to a single endpoint the plugin calls:

| Permission | Used for |
|------------|----------|
| `album.read` | `GET /api/albums` — listing your albums in the panel (and verifying the key) |
| `asset.read` | `POST /api/search/metadata` — indexing photos from albums, favourites, loose photos and every filter |
| `asset.view` | `GET /api/assets/{id}/thumbnail?size=preview\|fullsize` — the *Preview* and *Full size* downloads |

Optional:

| Permission | Enables |
|------------|---------|
| `asset.download` | `GET /api/assets/{id}/original` — the *Original* image size, and the fallback when a full-size rendition is unavailable |
| `user.read` | the panel naming the account the key belongs to (`GET /api/users/me`); without it the key is verified against `/api/albums` |
| `person.read` | the *People* filter (`GET /api/people`) |
| `tag.read` | the *Tags* filter (`GET /api/tags`) |

*Check permissions* probes each of these with one request (a `403` means
missing; a request that could not complete shows as unknown and never
disables anything). Options a key cannot back are disabled with the
permission they need: the *People* and *Tags* filters are greyed out, and
*Original file* disappears from the image-size choices.

`GET /api/server/version` is public. Shared links authenticate with their own
key (`x-immich-share-key`) and need no API key.

Nothing is ever written to the server: no upload, update, delete or album
permission is required, and a key restricted to the three required
permissions cannot do more than read the albums it can see.

## How it works

```
Panel.qml        bar icon + settings popout           writes  ~/.local/state/immich-background/settings.json
UiState.qml      which settings group is open         writes  ~/.local/state/immich-background/ui.json
Service.qml      background layer on every screen,    reads   settings.json (watched), pool.json, state.json
                 timers, backoff, IPC; feeds Engine.js, Link.js and Scheduler.js and acts on what they return
Engine.js        the photo pipeline as a pure reducer: step(state, event) -> { state, commands }
                 (which photo goes on which screen, what to download next, what to remember)
Link.js          the server link as one value { phase, since, failures, detail }; gates() and the status line
Scheduler.js     when the next change happens: step(state, event, ctx) -> { state, action }
                 (interval, defer while hidden, wake/unlock)
ImmichClient.qml the only caller of the scripts: three serialised lanes (query, transfer, files),
                 one result shape; payloads on stdin, capped collectors, a capped queue
Wallpaper.qml    one layer-shell surface per screen; owns the two-photo crossover
Photo.qml        one photo: crop, or fit over a soft backdrop; Ken Burns
Model.js         pure helpers: settings schema, picking, option tables, summaries, the caps
                 and the sanitisers for everything that comes back from a script
scripts/         immich.sh: curl + jq client for the Immich API · secret.sh: keyring wrapper ·
                 state.py: descriptor-checked reads and symlink-safe atomic writes of the state files
tests/           mock Immich server + script runner; node:test suites for Model, Engine, Link and Scheduler
CONTEXT.md       the vocabulary (pool, target, fetch job, gates, lane, …)
```

- The **pool** is the list of candidate assets for the chosen sources and
  filters, built from `POST /api/search/metadata` (paginated, `type: IMAGE`,
  EXIF for orientation, date and place; one query per source, one per star
  level for a minimum rating; `GET /api/shared-links/me` for shared links),
  de-duplicated by id, each asset tagged with the album it came from. It is
  cached in `pool.json` and rebuilt whenever a source or filter changes, or
  in the background at the first change after it turns 12 hours old.
- Each change picks ids that have not been shown recently (or the next ones in
  date order), downloads them into `~/.cache/immich-background/` through a
  one-at-a-time queue, shows them, then tops the queue back up to *Download
  ahead* (or one per screen, whichever is more). The newest 30 files (or
  more, if you download further ahead) are kept.
- `state.json` remembers the last 50 photos shown and the *never show again*
  list across restarts; `ui.json` remembers which settings group is open.
- `preview` downloads Immich's ~1440 px rendition; `fullsize` the
  server-rendered full-resolution image (falls back to the original);
  `original` the file as uploaded.

## Development

Check out the repository, then from its root:

```bash
scripts/dev-sync.sh --check  # node suites + script tests against the mock server
scripts/dev-sync.sh          # validates, copies the working copy into ~/.config/omarchy/plugins, enables
```

The shell hot-reloads plugin code on save when the plugin lives directly under
`~/.config/omarchy/plugins/` (a symlinked checkout is not watched). A change to
`Service.qml` is safest applied with `omarchy restart shell`. Logs:

```bash
quickshell log -p /usr/share/omarchy/shell -t 100
```

`tests/mock-immich/server.py` is a small Immich 3.1 stand-in (API key
`test-key-123`, shared link key `SHARE123`) that generates its own test images
and can misbehave on request (redirects, an oversized or over-long album
list, slow answers); `tests/run.sh` drives `scripts/immich.sh` through every
source, filter and download path against it, checks the boundaries above
(redirect refusal with and without a `~/.curlrc`, response and list caps,
credentials absent from every `jq` and `curl` argument list and from `/proc`
mid-request, every `state.py` refusal), then runs the node
suites. `node --test tests/*.test.js`
runs just those: `engine.test.js` replays scenarios (metered, failed download,
per-monitor, decode failure, exclude…) against the reducer and asserts the
commands it returns, with no compositor or server involved.

## Uninstall

Open the panel and choose *Hand the background back to Omarchy…*, or:

```bash
omarchy plugin enable omarchy.background
omarchy plugin remove io.github.depodra.omarchy-immich-background
rm -rf ~/.cache/immich-background ~/.local/state/immich-background
secret-tool clear service omarchy-immich-background kind api-key
```

## License

MIT — see [LICENSE](LICENSE).
