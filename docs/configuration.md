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

## Starting at login

```bash
figless autostart on      # or: make autostart
figless autostart off
figless autostart status
```

`on` writes `~/Library/LaunchAgents/com.figless.app.plist` and loads it, so
figless is running before your first terminal window opens. The agent names the
app bundle by path — move the app and `figless doctor` will say so — and it has
no `KeepAlive`, so `figless stop` still means stopped. `off` removes the agent
and leaves a running figless running.

## Installing outside the checkout

The app bundle is self-contained: the CLI, the specs and the shell integration
all ship inside it, and everything figless writes goes to `~/.config/figless`
and `~/.local/share/figless`. `make install` still leaves it in the checkout's
`out/`, which is what you want while working on it. To depend on the checkout
only for building:

```bash
make install-app          # copies the bundle to ~/Applications, links the CLI there
```

Re-run it after a pull, the same as `make install`. macOS may ask for
Accessibility again the first time, because the app changed location.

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
