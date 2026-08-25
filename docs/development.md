# Development

```bash
pnpm install
python3 -m venv .venv && .venv/bin/pip install -r tests/requirements.txt
```

## Building

The Makefile wraps everything below; `make help` lists the targets.

```bash
make install   # build and install; idempotent, so it is also how you update
make build     # Figless.app into out/
make host      # host only, for a fast loop
make cert      # once
```

The scripts underneath still work on their own, and take flags the Makefile
does not expose:

```bash
./scripts/build.sh --debug --universal
```

`build.sh` reuses `dist/specs` when it holds actual spec files, and rebuilds it
when it does not. An index with nothing behind it is the shape a spec compile
leaves when it fails, and it produces a popup that comes up empty while every
other check passes.

Run the certificate script before you start rebuilding. macOS ties an
Accessibility grant to the app's code signature, and an ad-hoc signature is
derived from the binary's hash, so every rebuild looks like a different app and
the permission is revoked. `codesign -d -r- out/Figless.app` shows which you
have: `cdhash H"…"` changes every build, `certificate leaf = H"…"` does not.

## Working on the popup

```bash
pnpm run harness
```

serves the real popup at <http://127.0.0.1:3124/> with the real spec store and
real generators, driven by a text field. No app, no terminal, no accessibility
permission. `FIGLESS_HARNESS_CWD=/some/project` points its generators
somewhere else, and `?buffer=git%20&theme=light&log=debug` seed the page.

`figless preview` does the same thing inside the app itself, if you need to see
it in a real `NSPanel`.

## Tests

```bash
make test          # popup and parser (174) plus app and CLI (108)
make test-shell    # zsh under a real pty (73)
make test-visual   # screenshot regressions (11)
make test-all      # all of it
```

which run `pnpm vitest run`, `./scripts/test-host.sh`,
`.venv/bin/python -m pytest tests -q` and `pnpm run test:visual` respectively.

`test-host.sh` exists because `swift test` cannot find its test framework when
only the Command Line Tools are installed; it supplies the search paths.

The zsh tests run an actual interactive zsh under a pseudoterminal against a
mock host, so what they exercise is the shell code that ships.
`tests/test_environment_preservation.py` is the one that matters most: it runs
two shells side by side, one with figless and one without, and requires their
environments, prompts, output and process trees to be indistinguishable.

`tests/test_app_integration.py` goes further and runs a real zsh against a
running `Figless.app`, with a throwaway `ZDOTDIR` so it never touches your own
`.zshrc`. It skips itself when the app is not running.

The visual tests photograph the real popup against committed references, which
catches what unit tests cannot: a colour token losing its value, a row changing
height, a Tailwind glob quietly matching nothing. Update them with
`pnpm run test:visual -- --update-snapshots` and look at the diff before
accepting it.

[docs/manual-test-checklist.md](manual-test-checklist.md) covers what needs
eyes: where the popup lands, how it looks, how it feels to type with.

## Layout

```
packages/          the popup and its libraries (TypeScript, vendored from Fig)
  autocomplete/    the popup; dev/ is the browser harness
proto/             the wire format, and the generated TypeScript
host/              the macOS app and the CLI (Swift)
shell/figless.zsh  the entire shell integration
assets/icons/      suggestion glyphs
specs/             the pinned upstream spec revision
scripts/           build, install, spec pipeline, tests
tests/             zsh integration, under a real pseudoterminal
```

[architecture.md](architecture.md) explains what was reused and what was
replaced.

## Regenerating the protocol

```bash
pnpm --filter @figless/proto build     # TypeScript, via buf
protoc --swift_out=host/Sources/FiglessProto --swift_opt=Visibility=Public \
  -I proto proto/fig.proto proto/fig_common.proto
pnpm --filter @figless/api-bindings generate-requests
```

The Swift output is committed so a normal build needs no protoc.
