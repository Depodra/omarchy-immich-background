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
- **Lane** — one of the two serialised script queues in `ImmichClient`: *query* (check, permissions, lists, key storage; coalesced per verb) and *transfer* (pool, fetch, prune; never dropped).
- **ImmichClient** — the only module that runs `immich.sh`/`secret.sh`; decodes exit codes into `{ ok, reason }`.
- **Link** — the server link as one value (`Link.js`): `{ phase, since, failures, detail }` with phase `unconfigured | no-key | checking | online | unreachable`. Service moves it through `keyFound/keyLost/checking/ok/failed` (and `note` for input messages that are not server results); `gates(link, …)` derives rotate/download/cacheOnly and the status line from it.
- **Scheduler** — the pure reducer (`Scheduler.js`) that decides when the next change happens: `step(state, event, ctx) -> { state, action }` over `{ nextChangeAt, deferredUntil, wokeAt }`. Service's timers only send it `tick`, `hiddenChecked`, `wake`, `manual`, `reschedule`; it answers `change`, `check` or `idle`.
- **Engine** — the pure reducer (`Engine.js`) that turns events (pool loaded, tick, fetched, …) into commands (fetch, display, persist, prune, removeFile). Service executes the commands.
- **UiState** — panel-only layout (which sections are open) in `ui.json`, owned by `UiState.qml`; never part of settings.
- **Caption overlay** — the optional photo-details pill drawn on the desktop by `Wallpaper.qml` from `Model.overlayLines(asset)` for the file actually on screen: place · date, file name, album. Position is the `captionOverlay` setting (`off` or a corner).
- **Shared-only** — a configuration whose only sources are shared links: it works without an API key even when a server URL is saved (`Model.needsServer`).
- **Takeover** — disabling Omarchy's own `omarchy.background` renderer while this plugin draws the desktop; *hand back* reverses it.
