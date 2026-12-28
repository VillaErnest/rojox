# Codebase map

A reading guide for this repo. Rojox is a fork of [Rojo](https://github.com/rojo-rbx/rojo), the tool that syncs a
folder of files into Roblox Studio. Most of the code here is upstream Rojo, unchanged. This map says which parts are
upstream, which parts were added by the fork, and how a sync runs through both.

## Upstream and fork at a glance

- Base: upstream Rojo v7.7.1 (commit `26b6cc6`, "Release v7.7.1"). Nothing newer from upstream has been merged. One
  later upstream fix has been ported by hand ahead of that merge, in `src/change_processor.rs` (see below).
- Fork work: the commits on top of the base, the feature code from 2026-10-14 to 2026-11-08. The first 10 (the last
  of them rewrites the README) touch 60 files and add about 3,650 lines. 20 of those files are serve test snapshots
  that only gained the new `rojox` block. Later commits are fixes and this map.
- The wire protocol is unchanged. The server adds one optional `rojox` table to its info response and two new routes
  under `/api/rojox`. The plugin turns a fork feature on only when the server's info response offers it.
- The binary is named `rojox` (a `[[bin]]` entry in `Cargo.toml`). The library crate is still `librojo`.
- Fork settings for a project live in a `rojox.toml` file next to that project's project file, never in the
  project file itself. This repo has no such file of its own; it is read from whichever project is being served.

To list exactly what the fork changed, run:

```bash
git log --oneline 26b6cc6..main
git diff --stat 26b6cc6 main
```

Fork files are easy to spot by name: every new file has `rojox` or `Rojox` in its name, except
`plugin/src/DeletionGuard.lua`, `plugin/src/App/Components/SyncHistory.lua`, `src/cli/build_scripts.rs` and
`src/cli/switch.rs`.

## Entry points and boot order

Server and command line:

1. `src/main.rs` installs the panic hook, parses the command line into `Options` and calls `Options::run`.
2. `src/cli/mod.rs` lists the subcommands and dispatches to one file per command in `src/cli/`.
3. For `rojox serve`, `src/cli/serve.rs` builds a `ServeSession` (`src/serve_session.rs`), which loads the project
   file, reads the fork's settings file through `src/rojox.rs`, snapshots the file tree and starts the change processor.
4. `src/cli/serve.rs` then starts the optional sourcemap writer and `LiveServer` (`src/web/mod.rs`), which answers
   the plugin through `src/web/api.rs`. Once the server has bound its port, the start callback records the serve for
   `rojox switch` and prints the start message, so a serve that fails to bind leaves no record.

Studio plugin:

1. `plugin/src/init.server.lua` mounts the Roact app as "Rojox UI".
2. `plugin/src/App/init.lua` owns the toolbar button, the pages, the plugin actions, auto connect and the signal.
3. Pressing Connect (or auto connect, or a signal order) creates a `ServeSession` (`plugin/src/ServeSession.lua`),
   which talks to the server through `plugin/src/ApiContext.lua` and applies patches with `plugin/src/Reconciler/`.

The plugin source is packed into the server binary at compile time by `build.rs`, so `rojox plugin install` writes
the plugin that matches the binary.

## Upstream areas (unchanged unless noted)

Server, in `src/`:

- `project.rs`, `glob.rs`, `resolution.rs`, `json.rs`: project file parsing. Fork change: `glob.rs` gained `as_str`.
- `snapshot_middleware/`: turns files into instance snapshots, one file per format (Luau, JSON models, binary
  and XML models, CSV, TOML, YAML, text, meta files, nested projects).
- `snapshot/`: the in-memory `RojoTree`, patch computing and patch applying.
- `change_processor.rs`, `message_queue.rs`: watch the file system, turn changes into patches and queue them for
  connected plugins. Ported ahead of the merge, not a fork change: `change_processor.rs` resolves the path of a file
  event through `canonicalize_path`, which walks up to the nearest folder that still exists, so removing a folder
  before its files no longer stops the serve. This is upstream's fix #1381 (commit `1b7c43d` in rojo-rbx/rojo, newer
  than the base) with its two tests at the bottom of the file, copied word for word. It stops being a difference from
  upstream once the newer upstream releases are merged.
- `serve_session.rs`: holds the tree, the queue and the project for one serve. Fork change: loads the settings file,
  adds its place ids to the allowed place ids, and exposes the config, the project file name and the ignore globs.
- `web/`: the HTTP and WebSocket server. `api.rs` holds the routes, `interface.rs` the request and response types,
  `origin.rs` the Host and Origin check, `ui.rs` the small browser page. Fork changes are listed below.
- `syncback/`: pulls a place or model file back into project files (`rojox syncback`).
- `cli/`: `build`, `init`, `serve`, `sourcemap`, `syncback`, `upload`, `plugin`, `fmt-project`, `doc`. Fork changes:
  `serve.rs` and `sourcemap.rs`, plus two new commands.

Other upstream folders:

- `crates/memofs/`: the virtual file system layer the server reads through. `crates/rojo-insta-ext/`: snapshot test
  helpers.
- `plugin/src/`: the Studio plugin. `Reconciler/` applies and diffs patches, `ChangeBatcher/` collects Studio edits
  for two-way sync, `App/` is the Roact interface, `PatchSet.lua` and `PatchTree.lua` describe and display patches.
- `plugin/Packages/`, `plugin/fmt/`, `plugin/http/`, `plugin/log/`, `plugin/rbx_dom_lua/`: plugin dependencies.
- `tests/`, `rojo-test/`, `test-projects/`, `benches/`: end-to-end tests, their fixtures and snapshots, benchmarks.
- `assets/`: plugin images, the project templates used by `init`, and brand images. `assets/rojox/` holds the
  fork's blue toolbar icons.

## Fork features, in the order a session meets them

Each feature has a server half, a plugin half, or both.

### Naming and handshake

- `Cargo.toml`: the `rojox` binary. `src/cli/mod.rs`: the command line names itself Rojox.
- `src/cli/serve.rs`: the start message reads "Rojox <version> server listening".
- `src/web/interface.rs`: `RojoxInfo`, the optional `rojox` table in the info response. It carries the version, the
  project file name, the ignore globs, the mirror roots, the ids of the owned roots and a `port` flag.
- `src/web/api.rs` (`handle_api_rojo`, `owned_roots`): fills that table.
- `plugin/src/Settings.lua`: saves settings under a `Rojox_` prefix so they never collide with a stock Rojo plugin,
  and adds the fork's settings with their defaults.
- `plugin/src/App/StatusPages/Settings/init.lua`: the rows for those settings.
- `plugin/src/Assets.lua`, `plugin/src/App/Theme.lua`, `plugin/src/soundPlayer.lua`: blue icons and brand colour,
  and no notification sound.

### Project settings file

- `src/rojox.rs`: loads `rojox.toml`. Keys are camelCase. `[serve]` takes `sourcemap`, `sourcemapNonScripts` and
  `placeIds`. `[mirror]` takes `roots` and `dir` (default `studio`). `[owned]` takes `paths`. A missing file means
  defaults; a file that fails to parse is ignored with a warning.

### Sourcemap while serving

- `src/cli/serve.rs` (`spawn_sourcemap_writer`): when `--sourcemap` or the `sourcemap` key is set, writes the
  sourcemap once and rewrites it whenever a patch changes it, so a separate `sourcemap --watch` process is not needed.
- `src/cli/sourcemap.rs`: four helper functions were made visible to the rest of the crate for this.

### Connecting: auto connect, place guard, signal

- `plugin/src/App/init.lua` (`startAutoConnect`, `isAutoConnectTarget`, `isListedPlace`): connects on its own when a
  running server lists the open place in its place ids.
- `plugin/src/App/init.lua` (`isStrangePlace`, `rememberPlace`): when the project lists no place ids and has already
  been synced into some other place, asks before syncing it into a place it has not been synced to before. Known
  places are saved in the `knownPlaces` setting, and the `placeGuard` setting turns the question off.
- `plugin/src/RojoxSignal.lua`: creates a BindableFunction named `__Rojox_Signal` in ServerStorage while in edit
  mode, with the user id appended in a team session. Other plugins or scripts invoke it with an action. The handlers
  in `plugin/src/App/init.lua` are `connect`, `disconnect`, `target`, `status`, `accept` and `abort`.
- `src/serve_session.rs`: adds the `placeIds` from the settings file to the project's serve place ids.

### Copying listed Studio scripts to disk before the first sync

This is the "port" step. A ModuleScript named `RojoPortFormat` in ServerStorage lists script paths that were changed
in Studio. On connect those scripts are written to the repo before the sync could overwrite them.

- `plugin/src/RojoxPortFormat.lua`: creates and parses the list, collects each listed script's source, builds the
  request, and afterwards removes written paths from the list, records them in an archive batch and puts errors in
  the script's `Errors` attribute.
- `plugin/src/ApiContext.lua` (`port`): posts to `/api/rojox/port`.
- `src/web/rojox_port.rs`: `plan` decides per path whether it is an edit, an addition, a removal or unchanged and
  which file that means; `apply` writes or deletes the file; `met` checks that the tree has picked the change up.
  `plan` refuses an edit or a removal, with an error for that path, when the file behind the instance does not have
  a `luau` or `lua` extension (`script_file`, `is_script_file`), so only script files are written or deleted.
- `src/web/api.rs` (`handle_rojox_port`): runs plan and apply for every entry, then polls up to 50 times, 100 ms
  apart, until the tree matches.
- `plugin/src/ServeSession.lua` (`__portStudioWork`, `__initialSync`): runs the step first and stops the connect
  when a listed path could not be written.

### Protecting Studio work during a sync

- `plugin/src/DeletionGuard.lua`: flags a patch that removes at least `deletionGuardThreshold` instances (default
  10) or empties a folder. On connect the confirm page gains a "Keep Studio's" button
  (`plugin/src/App/StatusPages/Confirming.lua`). During a live session the rest of the patch is applied and the
  removals are held until answered (`setHeldRemovalsCallback`, `applyHeldRemovals` in `plugin/src/ServeSession.lua`).
- `plugin/src/RojoxArchive.lua`: copies instances or script text into dated folders under `RojoxArchive` in
  ServerStorage. `__protectStudioWork` in `plugin/src/ServeSession.lua` calls it for instances the first sync removes
  and for scripts whose Studio edits a sync deletes or overwrites.

### Studio-owned folders (Balance Mode)

Folders listed under `[owned]` are edited in Studio and written back to disk, instead of being overwritten from disk.

- `src/web/api.rs` (`owned_roots`): maps the listed paths to instance ids for the info response.
- `plugin/src/RojoxOwned.lua`: tells whether an instance is under an owned root and queues an edited script, then
  sends it 3 seconds after the last edit. Nothing is queued during a play test.
- `plugin/src/ServeSession.lua`: `__startOwned` wires it up, `__keepOwnedOnConnect` keeps Studio's version of an owned
  script that differs from disk on connect (the disk version goes to the archive), and `__keepOwnedEdits` drops
  incoming disk changes for a script with a pending Studio edit. The write itself uses upstream's `/api/write` route.
- `plugin/src/App/StatusPages/Connected.lua`: shows the project file name and the owned folders on the card.

### Studio mirror

Folders listed under `[mirror]` are saved from Studio to disk as model files, so instance work is in the repo too.

- `plugin/src/RojoxMirror.lua`: watches each listed root, encodes each direct child with its descendants, and posts a
  child when its content changed. It waits 3 seconds after the last change and checks once a second.
- `plugin/src/ApiContext.lua` (`mirror`): posts to `/api/rojox/mirror`.
- `src/web/rojox_mirror.rs`: `target_path` maps a root and child to `<dir>/<root segments>/<child>.rbxmx` and
  rejects roots that are not listed; `write` rebuilds the tree, remaps references inside it and writes the file;
  `remove` deletes the file of a child that is gone.
- `src/web/api.rs` (`handle_rojox_mirror`): the route.

### Sync health

- `plugin/src/ApiContext.lua` (`ping`) and `plugin/src/ServeSession.lua` (`__startHeartbeat`): ask the server for its
  info every 5 seconds and end the session after 2 misses or when the session id changed (the server restarted).
- `plugin/src/App/init.lua` (`reconnectAfterLoss`): retries every 3 seconds for up to 2 minutes.
- `plugin/src/ServeSession.lua` (`verify`) and the "Rojox: Verify sync" action: read every synced script from the
  server and report which differ from Studio.
- `plugin/src/App/Components/SyncHistory.lua` and the "Rojox: Sync history" action: a list of what each sync changed.
  The same summaries are printed to Output when the `syncLog` setting is on.

### Extra commands

- `src/cli/build_scripts.rs`: `rojox build-scripts <files> --output <model>` packs script files into one model under
  a Folder named Scripts, named and typed the way a sync would.
- `src/cli/switch.rs`: `rojox switch <project file> [--port <port>]` stops the serve on a port and starts it again
  with another project file and the same options. `remember_serve` records each serve's pid, folder and arguments;
  `src/cli/serve.rs` calls it once the server is listening.

## How one connect flows

1. The plugin fetches `/api/rojo`. The response carries the usual fields plus the `rojox` table.
2. `__portStudioWork` reads `RojoPortFormat`. When it lists scripts, the plugin posts them to `/api/rojox/port`, the
   server writes the files and waits for its own tree to match. An error stops the connect here.
3. `__initialSyncFromServer` reads the whole tree, hydrates it against Studio and computes the catch-up patch.
   `__keepOwnedOnConnect` removes owned scripts from that patch when Studio wins on connect.
4. `plugin/src/App/init.lua` decides whether to ask: upstream's confirmation rules, plus the deletion guard and the
   place guard. The answer is Accept, Abort, or "Keep Studio's".
5. `__applyPatch` runs `__keepOwnedEdits` and `__protectStudioWork` (archive), then the upstream reconciler.
6. The session is connected. The heartbeat, the mirror and the owned-folder watcher start. From here each patch
   from the WebSocket passes the deletion guard and then step 5.
7. Studio edits to owned scripts go back through `/api/write`. Mirrored children go to `/api/rojox/mirror`.

## Where data lives

- The settings file, next to the served project file: the per-project fork settings described above.
- Plugin settings: saved per Studio install under `Rojox_<name>`. Defaults are in `plugin/src/Settings.lua`.
- ServerStorage in the open place: `RojoPortFormat` (the port list), `RojoxArchive` (archived work and a record
  of each port step, one folder per batch), `__Rojox_Signal` (the BindableFunction, not saved).
- `.cache/rojox` in the user's home folder: one `serve-<port>.json` record per serve that bound its port, and one
  `serve-<port>.log` per serve started by `rojox switch`.
- The mirror folder inside the served project (default `studio/`): one `.rbxmx` per mirrored child.
- `rojo-test/serve-test-snapshots/`: expected server responses for the end-to-end tests.
- Routes: all in the `call` function of `src/web/api.rs`. Types: `src/web/interface.rs`, plus the request and
  response types at the top of `src/web/rojox_port.rs` and `src/web/rojox_mirror.rs`.

## Tests that cover fork code

- `src/cli/build_scripts.rs`, `src/cli/switch.rs`, `src/web/rojox_mirror.rs` and `src/web/rojox_port.rs` have unit
  tests at the bottom. The four in `src/web/rojox_port.rs` plan an edit and a removal of a script file, and check
  that both are refused for a file that is not a script.
- `src/change_processor.rs` has the two tests that came with the ported upstream fix (`remove_child`, `write_child`).
- `src/rojox.rs` has none.
- The plugin's fork modules have no spec files. The upstream plugin tests run through `scripts/unit-test-plugin.sh`.
- `cargo test` runs everything on the Rust side, including the end-to-end serve tests in `tests/`.

## Suggested reading order

1. `src/cli/mod.rs`, then `src/cli/serve.rs`: the commands and how a serve starts.
2. `src/serve_session.rs` and `src/rojox.rs`: what a serve holds and what the settings file adds.
3. `src/web/api.rs` top to bottom: every route, with the two fork handlers in the middle.
4. `src/web/interface.rs`: the shape of the info response.
5. `plugin/src/ServeSession.lua`, `start` first, then `__initialSync` and `__applyPatch`: the plugin side of a sync
   and where each fork hook sits.
6. The fork's plugin modules, each short and self-contained: `plugin/src/DeletionGuard.lua`,
   `plugin/src/RojoxArchive.lua`, `plugin/src/RojoxOwned.lua`, `plugin/src/RojoxPortFormat.lua`,
   `plugin/src/RojoxMirror.lua`, `plugin/src/RojoxSignal.lua`.
7. `src/web/rojox_port.rs` and `src/web/rojox_mirror.rs`: the server halves of the port step and the mirror.
8. `plugin/src/App/init.lua`: long, mostly upstream. Search for `Rojox`, `autoConnect` and `DeletionGuard` to find
   the fork's parts.
9. For anything else (snapshots, middleware, syncback), the upstream layout above is the guide.
