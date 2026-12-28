# rojox

A fork of [Rojo](https://github.com/rojo-rbx/rojo) 7.7.1 that guards Studio work from destructive syncs. It installs
as a separate `rojox` binary with its own Studio plugin, and stays compatible with stock Rojo, so a project can keep
pinning upstream Rojo while one developer runs rojox.

## What it adds

The plugin settings below are on by default. Studio Mirror and Balance Mode do nothing until `rojox.toml` lists
folders for them.

| Feature | What it does |
| --- | --- |
| Deletion Guard | Asks before a sync deletes many instances or empties a folder. The threshold is a plugin setting |
| Place Guard | When the server lists no place ids, asks before syncing into a place the project has not synced to before |
| Archive Studio Work | Copies Studio work a sync deletes or overwrites into `ServerStorage.RojoxArchive` |
| Script port | Copies scripts from Studio to the repo on connect, before the sync would overwrite them |
| Sync Heartbeat | Checks the server every few seconds and reports a lost connection |
| Reconnect On Loss | Keeps retrying for two minutes after the connection is lost |
| Sync Log | Prints what each sync changed to Output |
| Auto Connect | Connects on its own when a server lists the open place in its place ids |
| Studio Mirror | Writes the folders listed under `[mirror]` to disk as they change in Studio |
| Balance Mode | Scripts under the `[owned]` paths are edited in Studio, written back to disk and kept over disk changes |
| Sourcemap while serving | With `--sourcemap` or the `sourcemap` key, `rojox serve` keeps a sourcemap current by itself |
| `rojox build-scripts` | Packs script files into one model file, named and typed the way Rojo would sync them |
| `rojox switch` | Restarts a running serve with a different project file; a connected plugin reconnects by itself |

## Settings file

`rojox.toml` sits next to the project file and is meant to stay out of git, so the project file never gains
fork-only keys. Keys are camelCase.

| Table | Keys |
| --- | --- |
| `[serve]` | `sourcemap` (file to write), `sourcemapNonScripts`, `placeIds` (added to the serve place ids) |
| `[mirror]` | `roots` (folders to write to disk), `dir` (where to write them, default `studio`) |
| `[owned]` | `paths` (folders whose scripts Studio owns) |

A missing file means defaults. A file that fails to parse is ignored with a warning.

## Compatibility with Rojo

- The sync protocol version is unchanged. The server adds one optional field to its info response, which a stock
  plugin ignores.
- Studio Mirror, Balance Mode and the script port are used only when the server reports them, so they stay off
  against a stock Rojo server. The guards, the archive, the heartbeat, reconnecting and Auto Connect live in the
  plugin and also work against a stock server.
- The plugin shows as Rojox, with its own toolbar button, and saves its settings under a `Rojox_` prefix, apart from
  a stock plugin's settings.
- `rojox plugin install` writes the same managed plugin file as `rojo plugin install`, so it replaces a stock plugin
  that was installed that way.

## Install

Rust 1.88 or newer is needed. The plugin's packages are git submodules.

```sh
git submodule update --init --recursive
cargo install --path .
rojox plugin install
```

Building and testing work as in Rojo; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Credit

rojox is built on Rojo, by the Rojo authors and contributors. It is a personal fork and is not affiliated with the
Rojo project. For Rojo itself, and its documentation, go to [rojo.space](https://rojo.space).

## Licence

Mozilla Public License 2.0, the same as Rojo. See [LICENSE.txt](LICENSE.txt).
