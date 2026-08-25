# Configuration

Settings live in `~/.config/figless/settings.json` and are re-read whenever the
file changes, so there is nothing to restart.

```json
{
  "autocomplete.enabled": true,
  "autocomplete.theme": "dark",
  "autocomplete.height": 140,
  "autocomplete.width": 320,
  "autocomplete.disableForCommands": ["ssh", "vim"],
  "autocomplete.fontSize": 12.8,
  "autocomplete.keybindings.tab": "insertCommonPrefixOrInsertSelected",
  "figless.verboseLogging": false
}
```

`figless settings set <key> <value>` writes the same file, and
`figless settings path` prints where it is.

The popup understands the whole upstream Fig settings vocabulary, so anything
from an old Fig config still applies. The keys above are the ones figless
itself acts on.

## Keybindings

`autocomplete.keybindings.<key>` overrides what a key does while the popup is
up. Keys are `up`, `down`, `tab`, `enter`, `esc`, `shift+tab`, `control+p`,
`control+n`, `control+k`, `control+r` and `command+1` through `command+0`.
Setting one to `""` or `"ignore"` unbinds it.

Actions include `navigateUp`, `navigateDown`, `insertSelected`,
`insertCommonPrefix`, `insertCommonPrefixOrInsertSelected`,
`insertSelectedAndExecute`, `execute`, `hideAutocomplete`, `toggleDescription`,
`toggleHistoryMode` and `toggleFuzzySearch`.

The defaults are Fig's, with one change: Tab is
`insertCommonPrefixOrInsertSelected` rather than `insertCommonPrefix`. Fig's
version shakes the popup when there is no shared prefix left to insert; this
one accepts the highlighted row instead.

## Your own specs

Drop a `withfig/autocomplete`-format spec in `~/.config/figless/specs/` and it
takes precedence over the bundled one. `mytool.js` there provides completions
for `mytool`; `@scope/tool.js` for `@scope/tool`; `bigtool/index.js` for
`bigtool`.

They are compiled JavaScript modules, the same shape as the bundled collection,
so a spec written against Fig's TypeScript API works once compiled.

## Updating the bundled specs

```bash
figless update-specs            # reinstall the collection shipped in the app
figless update-specs --latest   # fetch and rebuild from upstream main
figless update-specs --rev <sha>
```

Only `--latest` and `--rev` touch the network, and both need node. The pinned
revision lives in [`specs/upstream.json`](../specs/upstream.json); rebuilding
moves the pin, so a spec update is a reviewable change rather than something
that drifts.

## Turning it off

`figless disable` stops the popup without uninstalling anything, and
`figless enable` brings it back — neither needs a restart.

`FIGLESS_DISABLE=1` in the environment makes the shell integration skip itself
entirely for that session.

`FIGLESS_NO_ESCAPE_BINDING=1` stops figless binding Escape while the popup is
up, for anyone who would rather it left `KEYTIMEOUT` alone.

## Logs

Off by default. `figless settings set figless.verboseLogging true` turns them
on and `figless logs` prints the path. Errors always go to the unified log
(Console.app), never to your terminal.
