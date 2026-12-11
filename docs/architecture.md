# Architecture

figless exists to keep one thing from Fig — the graphical completion popup —
and drop everything that grew around it. This is what was kept, what was
replaced, and why.

## What came from upstream

The valuable, hard-won part of Fig is not the window; it is the completion
engine and the interaction design, and almost all of it is TypeScript. Those
packages are vendored from
[aws/amazon-q-developer-cli-autocomplete](https://github.com/aws/amazon-q-developer-cli-autocomplete)
with the Amazon package scope renamed and nothing else of substance changed:

| package | what it does |
| --- | --- |
| `packages/autocomplete` | the popup: components, stylesheet, state machine, keyboard handling, suggestion sorting, generator scheduling and caching |
| `packages/autocomplete-parser` | resolves a command line to a spec, then to the current subcommand, option or argument |
| `packages/shell-parser` | tokenises a command line, handling quoting, escaping and aliases |
| `packages/api-bindings` | the protobuf request layer the popup talks through |
| `packages/shared`, `packages/fuzzysort` | matching and utilities |
| `proto/fig.proto` | the wire format, with the unused half removed |
| `assets/icons` | the suggestion glyphs, from `withfig/autocomplete` |

`packages/autocomplete/src/index.css` is byte-identical to the one in the
original source release. The popup is not an approximation of the Fig look; it
is the Fig look.

## What was replaced, and why

Three things could not be carried over. Each replacement is here because the
original was unusable, not because rewriting was easier.

### figterm, replaced by ZLE hooks

Fig captured the edit buffer with `figterm`: `~/.zshrc` ran `exec figterm`,
which replaced your shell process with a pseudoterminal wrapper that then
started zsh inside itself, scraped the rendered screen to reconstruct what you
had typed, rewrote `PS1`, `PROMPT`, `RPROMPT` and their variants with OSC
escape sequences on every prompt, and exported variables that every child
process inherited.

That is the behaviour this project exists to remove. It is also unnecessary:
ZLE already knows the buffer exactly. `shell/figless.zsh` uses a
`line-pre-redraw` hook, which fires with `$BUFFER` and `$CURSOR` set, and sends
them over a unix socket. No wrapper process, no prompt rewriting, no exported
variables, and the buffer is exact rather than recovered from a screen scrape.

The same choice pays off again when a completion is accepted. Upstream wrote a
run of `\b` bytes, the completion text, then `ESC [ D` sequences into the pty
and let the line editor interpret them. figless decodes that into positions —
"delete 2, insert this, cursor back 1" — and applies it to `$BUFFER` directly.
A keymap, a bracketed-paste setting or a completion containing an escape
character cannot change the result.

Verified by [tests/test_environment_preservation.py](../tests/test_environment_preservation.py),
which runs two shells side by side, one with figless and one without, and
requires their environments, prompts, output and process trees to match.

### The spec CDN, replaced by an on-disk store

`crates/fig_desktop/src/protocol/spec.rs` serves the `spec://` scheme by
fetching from `https://specs.q.us-east-1.amazonaws.com` and an internal Amazon
CDN, with a Midway-authenticated fallback. Every unfamiliar command was a
network request.

figless compiles the whole `withfig/autocomplete` collection at build time and
serves `spec://` from `~/.local/share/figless/specs`. The loader's https
fallback was deleted rather than disabled, so there is no code path from typing
a command to a network request. Typed icons moved the same way: upstream
rewrote `fig://icon?type=git` to an https URL, and figless serves the same PNG
from the app bundle.

### fig_desktop, replaced by a Swift app

`fig_desktop` is a `tao`/`wry` application that hosts the popup — and also the
dashboard, the onboarding flow, a tray icon, an auth watcher, the updater and
the telemetry client. Its request handling lives in `fig_desktop_api`, which
depends on `fig_auth`, `fig_api_client`, `fig_telemetry` and `fig_install`,
which pull in the AWS SDK. Extracting the popup from that is not a matter of
deleting a few files.

What the popup actually needs from a host is small: a floating window that
never takes focus, the cursor position, a socket, a scheme handler and a
subprocess runner. On macOS that is a few hundred lines of AppKit, and AppKit
is where the right window type lives — an `NSPanel` with `.nonactivatingPanel`
is the one thing macOS will show above another app without moving focus, which
`tao` does not expose and `fig_desktop` reaches into Objective-C to force.

The parts of `fig_desktop` worth keeping were ported rather than reinvented,
and each says so at the top of the file:

| figless | ported from |
| --- | --- |
| `CaretTracker.swift` | `crates/macos-utils/src/caret_position.rs`, including both of its guards |
| `AutocompleteWindow.swift` | `update_window_geometry` in `crates/fig_desktop/src/webview/window.rs` |
| `AssetProvider.swift` | `crates/fig_desktop/src/protocol/icons.rs` and the macOS `icon_lookup` |
| `APIDispatcher.swift` | the request surface of `fig_desktop_api`, minus everything unrelated |

## The pieces at runtime

```
   zsh                          Figless.app                     WKWebView
    │                                │                              │
    │  {"t":"edit","buffer":"git c"} │                              │
    ├───────────────────────────────►│                              │
    │            unix socket         │  EditBufferChangedNotification
    │                                ├─────────────────────────────►│
    │                                │            protobuf          │
    │                                │                    parse, load spec,
    │                                │                    run generators,
    │                                │                    render
    │                                │◄─────────────────────────────┤
    │                                │  PositionWindowRequest       │
    │                                │  UpdateApplicationProperties │
    │                          move the panel                       │
    │                          to the caret                         │
    │                                │                              │
    │  {"t":"key","key":"tab"}       │                              │
    ├───────────────────────────────►│                              │
    │◄───────────────────────────────┤  answered from state the app │
    │  {"consumed":true}             │  already has — no round trip │
    │                                │  through the webview         │
    │                                ├─────────────────────────────►│
    │                                │  KeybindingPressedNotification
    │                                │◄─────────────────────────────┤
    │◄───────────────────────────────┤  InsertTextRequest           │
    │  {"t":"apply","del":1,…}       │                              │
  apply to $BUFFER                   │                              │
```

### Why the key round trip is one hop

When you press Tab, zsh has to decide immediately whether to run its own
completion or let the popup have it, and it cannot ask a React app and wait.

It does not have to. The popup already reports its state: `App.tsx` sends
`UpdateApplicationPropertiesRequest` with `interceptBoundKeystrokes` every time
the suggestion list changes, which is exactly the flag Fig used for this. The
app holds it, so a key message is answered from memory on the socket queue —
one write and one read on a unix socket, no thread hop, no rendering in the
loop. Only after answering does it forward the keypress to the popup, and any
resulting edit comes back asynchronously through a `zle -F -w` watcher.

One class of edit cannot be left to the watcher: one that executes. ZLE only
honours `zle .accept-line` from a widget a keypress invoked; called from a
`zle -F` handler it sits unnoticed until the next keystroke, which would turn
Enter on the `↪` auto-execute row into "press Enter twice". So when the
consumed key's action is one that replies with an edit — the insert family and
`execute` — the verdict carries `"expectEdit":true`, and the shell keeps the
key's widget alive (bounded, 300ms) until the edit lands and is applied there.

If the app is wedged, the shell gives up after 150ms and runs the original
widget. A shell that stops responding to Enter is worse than a popup that
misses a keystroke.

### Why a paste is announced before it happens

The shell reports the line from zsh's `line-pre-redraw` hook, which runs when a
widget returns. A paste widget does not have to return when the paste is done.
`bracketed-paste-magic`, which oh-my-zsh installs, inserts the text, redraws
the line itself and then waits for the next key, so that the pasted text stays
highlighted until then. zsh runs no hook during that wait. The app would keep
showing suggestions for the line as it was before the paste, and would answer
the next key from them.

So the widget bound to the terminal's paste sequence is wrapped as well, and
its wrapper sends `{"t":"paste"}` before it runs the original. The app hides
the popup and passes the event on to it, and the popup stays hidden until the
line next changes by typing. The pasted line is reported as usual once the
widget returns.

The popup also ignores keys that act on the suggestion list while it is hidden.
A hidden popup keeps its last list, and the app's answer to a key can be a few
milliseconds older than the popup's state. Without that check, Enter could
apply a suggestion that is not on screen.

### Why Escape is only bound while the popup is up

In emacs mode `\e` is a prefix: binding it permanently makes every `Alt-<key>`
wait for `KEYTIMEOUT` before resolving. So the shell binds `\e` only while the
popup is actually showing, and lowers `KEYTIMEOUT` for exactly that window,
restoring the user's value when it hides. `FIGLESS_NO_ESCAPE_BINDING=1` turns
that off for anyone who would rather it did not touch the setting at all.

### Nothing polls

The caret can only move when you type, when the focused window changes, or when
a window is moved or resized. macOS reports all three, so `TerminalObserver`
subscribes to `NSWorkspace` activation notifications and an `AXObserver` on the
frontmost terminal, and there is no timer anywhere. With no terminal in front,
the app is doing nothing at all.

## Layout

```
packages/          the popup and its libraries (TypeScript, vendored)
  autocomplete/    the popup itself; dev/ is the browser harness
proto/             the wire format, and the generated TypeScript
host/              the macOS app and the CLI (Swift)
  Sources/FiglessCore/   paths, settings, the shell protocol, spec store
  Sources/FiglessKit/    window, webview, accessibility, IPC, dispatch
  Sources/FiglessApp/    the app entry point
  Sources/FiglessCLI/    the figless command
shell/figless.zsh  the entire shell integration
assets/icons/      suggestion glyphs
specs/             the pinned upstream spec revision
scripts/           build, install, spec pipeline, tests
tests/             zsh integration tests, under a real pseudoterminal
```
