# Domain glossary

Names the plugin's concepts so code, tests and reviews use the same words.

- **Pool** — the indexed list of candidate photos (`pool.json`) built by `immich.sh pool` from the configured sources and filters. Stale when its `filterKey` no longer matches the settings or it is older than `poolRefreshHours`.
- **Source** — where photos come from: albums, favourites, loose photos (not in any album), shared links.
- **Filter** — narrows every source: people, tags, minimum rating, date range, landscape only.
- **Target** — where a photo is shown: `"*"` (every screen) or one screen name when *per-monitor* is on.
- **Assignment** — what a target is currently showing: `{ path, id }`.
- **Fetch job** — a request to download one asset: `{ id, purpose, target }`. Purpose `show` displays it as soon as it lands; `next` parks it in the ready queue.
- **Ready queue** — downloaded photos waiting to be shown next; refilled by *prefetch* up to `prefetchCount` or one per target, whichever is more.
- **History** — the last 50 asset ids shown or skipped; `pickIds` avoids them until the pool is exhausted. Persisted in `state.json`.
- **Excluded** — ids marked *Never show again*. Persisted in `state.json`.
- **Cache** — downloaded files in `~/.cache/immich-background`, pruned to the newest `cacheKeep`; the offline fallback.
- **Gates** — whether the plugin may download or rotate right now: metered network, unreachable server, battery profile, paused.
- **Lane** — one of the three serialised script queues in `ImmichClient`: *query* (check, permissions, lists, key storage; coalesced per verb), *transfer* (pool, fetch, prune; never dropped) and *files* (state-file reads and writes through `state.py`; coalesced, so one save's several change events become one read). Each lane holds at most 32 waiting jobs; the rest fail with `busy`.
- **ImmichClient** — the only module that runs `immich.sh`/`secret.sh`/`state.py`; decodes exit codes into `{ ok, reason }`. Anything secret goes to a script on stdin (a *payload*), never argv or the environment.
- **State file** — one of the plugin's own files (`settings.json`, `state.json`, `pool.json`, `ui.json`, the key fallback). Only ever read or written through `scripts/state.py`, which checks the directory and the file on the descriptors it then uses (ours, private, regular, no symlink, within the file's byte cap) and writes via an `O_EXCL` temp file renamed over the name.
- **Cap** — a limit applied at a boundary: `Model.LIMITS` names the shell's own (bytes per state file and per script output, items per list, characters per string); `immich.sh` applies its own to what it fetches (`--max-filesize`) and emits. The two sides never rely on each other. A script whose output passes its cap is killed and reported as `overflow`.
- **Sanitiser** — `Model.sanitizePool/sanitizeList/sanitizePermissions/sanitizeCheck`: reduce what a script returned to known fields, UUID ids, plain cut strings and capped lists before the service keeps it.
- **Plain** — `Model.plain`: a string for display, cut and with `<` `>` swapped for `‹` `›`, so nothing from a server or a script can read as rich text in a `Text` (or a shell component) left in `AutoText`. Every server string and every script's stderr goes through it.
- **Cached path** — `Model.cachedAssetId(path, cacheDir)`: the one admission check for a path that names a download — directly in the cache, `<uuid>.<ext>`, no further segments. Fetch results, the restored current background, the cache listing and `removeFile` all use it.
- **Link** — the server link as one value (`Link.js`): `{ phase, since, failures, detail }` with phase `unconfigured | no-key | checking | online | unreachable`. Service moves it through `keyFound/keyLost/checking/ok/failed` (and `note` for input messages that are not server results); `gates(link, …)` derives rotate/download/cacheOnly and the status line from it.
- **Scheduler** — the pure reducer (`Scheduler.js`) that decides when the next change happens: `step(state, event, ctx) -> { state, action }` over `{ nextChangeAt, deferredUntil, wokeAt }`. Service's timers only send it `tick`, `hiddenChecked`, `wake`, `manual`, `reschedule`; it answers `change`, `check` or `idle`.
- **Engine** — the pure reducer (`Engine.js`) that turns events (pool loaded, tick, fetched, …) into commands (fetch, display, persist, prune, removeFile). Service executes the commands.
- **UiState** — panel-only layout (which settings group is open, if any) in `ui.json`, owned by `UiState.qml`; never part of settings.
- **Shelf** — the panel's overview: six tiles, one per settings group, each showing the group's `*SummaryParts` as tokens and flagged (`Link.serverAttention`, `!Model.hasSource`) while it needs attention. Opening a tile replaces the shelf with that group's controls; a *forced* group is one the panel opened itself because nothing usable is configured, never written to `ui.json`.
- **Stage** — the cards for what is on screen (`Service.showing`): thumbnail with the screen badge and the place · date caption on it, file name and actions under it.
- **Caption overlay** — the optional photo-details pill drawn on the desktop by `Wallpaper.qml` from `Model.overlayLines(asset)` for the file actually on screen: place · date, file name, album. Position is the `captionOverlay` setting (`off` or a corner).
- **Shared-only** — a configuration whose only sources are shared links: it works without an API key even when a server URL is saved (`Model.needsServer`).
- **Takeover** — disabling Omarchy's own `omarchy.background` renderer while this plugin draws the desktop; *hand back* reverses it.
