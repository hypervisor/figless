# figless

The Fig autocomplete popup, on its own. A graphical completion dropdown next to
your shell cursor, backed by the full Fig spec collection — no account, no
cloud, no AI, no telemetry, and no wrapper process around your shell.

macOS 13+, zsh, iTerm2 or Terminal.app.

## Install

```bash
make install
```

That builds the app, installs the specs, adds the block to `.zshrc` and starts
the app. Re-run it any time — after a pull, or to repair an install; every step
is idempotent. `make help` lists the rest.

Grant Accessibility when macOS asks. Open a new tab, type `git ` and wait a
beat.

If nothing appears, `figless caret` will tell you why. Usually it is a stale
Accessibility entry: remove Figless from System Settings → Privacy & Security →
Accessibility with the minus button, add `out/Figless.app` back, then
`figless restart`.

To keep the app somewhere permanent instead of in the checkout, `make
install-app` copies it to `~/Applications` — the bundle carries the CLI, the
specs and the shell integration, so nothing at runtime looks at the checkout
again. `figless autostart on` starts figless at login.

`figless uninstall` (or `make uninstall`) reverses all of it.

## What you get

| you type | you get |
| --- | --- |
| `git ` | subcommands with descriptions |
| `git switch ` | your local branches |
| `cd ` | directories |
| `npm run ` | this project's scripts |

Arrows move, Tab inserts, Enter accepts, Escape dismisses. With no popup up,
every one of those keys does exactly what it did before.

`figless help` lists the rest.

## More

- [docs/configuration.md](docs/configuration.md) — settings and your own specs
- [docs/development.md](docs/development.md) — building, testing, the UI harness
- [docs/architecture.md](docs/architecture.md) — what was reused from Fig, what
  was replaced, and why

## Credit

The popup, parser, spec runtime and generators come from
[aws/amazon-q-developer-cli-autocomplete](https://github.com/aws/amazon-q-developer-cli-autocomplete)
(MIT OR Apache-2.0), the open-sourced descendant of Fig. The specs and icons
come from [withfig/autocomplete](https://github.com/withfig/autocomplete)
(MIT). See [NOTICE](NOTICE). figless itself is MIT.
