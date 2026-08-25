# Build a standalone Fig-style terminal autocomplete for macOS

You are building a standalone replacement for the original Fig terminal autocomplete experience.

The goal is very specific: I want the excellent graphical autocomplete dropdown that Fig used to provide in normal terminals, without Kiro CLI, Amazon Q, login requirements, AI/chat features, telemetry-heavy product baggage, or unrelated terminal tooling.

This should feel like **Fig before the acquisition**, not like a generic shell completion plugin.

## Context

Fig was acquired by AWS, became part of Amazon Q Developer CLI, and is now effectively part of Kiro CLI. I currently keep Kiro installed **exclusively** because I want the old Fig autocomplete dropdown.

That is no longer acceptable. Kiro inserts itself into terminal/shell execution, has recently produced `MallocStackLogging` noise and other unwanted behavior, and requires Amazon product/account machinery for a feature that should be a small local utility.

I want to replace it entirely.

There is already a substantial open-source implementation of the thing I want. Treat that code as the starting point, not merely as inspiration:

- `aws/amazon-q-developer-cli-autocomplete`
  - This repository contains, among other things:
    - `autocomplete` — the autocomplete React app
    - `figterm` — the headless terminal/pseudoterminal component that intercepts the terminal edit buffer
    - `fig_desktop` — desktop app/windowing code
    - `fig_input_method` — macOS input/cursor-position integration
    - IPC/protocol code
- `withfig/autocomplete`
  - The full open-source Fig completion-spec collection.
  - Specs describe commands, subcommands, options, arguments, descriptions, icons, templates, and dynamic generators.

**Reuse as much of the existing Fig/Amazon autocomplete implementation as is practical.** I am explicitly fine with copying substantial portions of that repository into this project if doing so gives us a result that behaves and looks more like the original Fig.

Do not default to rewriting mature Fig components from scratch. In particular, if the existing source already contains the popup UI, popup styling, cursor-position logic, keyboard interaction, edit-buffer integration, parser/runtime, generator runtime, or IPC needed for autocomplete, prefer using that implementation directly and removing the unrelated Amazon/Kiro parts around it.

If the current version has drifted visually or behaviorally from old Fig, inspect repository history and older relevant commits before building an approximation. I would rather reuse an older real Fig implementation than spend hours recreating something that ends up subtly worse.

A custom replacement for an existing Fig component should require a concrete engineering reason: for example, the component cannot reasonably be separated from unrelated product machinery, is broken on current macOS, or creates unacceptable shell behavior. “It is easier to rewrite” is not a sufficient reason when the rewrite would reduce UX fidelity.

## Product goal

Build a lightweight, local-first macOS application that provides a graphical contextual autocomplete dropdown while I type in a terminal.

Initial target terminals:

1. iTerm2 — primary target and must work extremely well.
2. Apple Terminal — must also work.

Initial shell:

- zsh is required.
- Design the internal boundaries so bash/fish support could be added later, but do not let that delay the zsh implementation.

Initial platform:

- macOS only.
- Apple Silicon is the primary target.
- Supporting Intel Macs is nice if it comes nearly for free, but not required for the first working version.

I do **not** need Windows or Linux support.

## Core UX

The autocomplete popup is the product. Its UI and interaction model are non-negotiable.

I do not want a curses/TUI dropdown, ANSI-rendered menu, or text drawn into terminal rows. I want a **real graphical floating popup window positioned next to the terminal cursor**, like Fig.

This distinction matters. A tool that provides the same completion data but renders it as terminal text is not an acceptable replacement. The old Fig popup is a major part of why I use the product.

If the real Fig popup implementation or its styling exists in the open-source source tree or repository history, reuse it as directly as possible rather than approximating it from a description.

A rough visual description of the Fig UI I want:

- Floating dark charcoal panel.
- Rounded corners.
- Subtle shadow.
- Width large enough to show useful command descriptions without feeling cramped.
- Rows are compact but not dense.
- Each completion can have:
  - small icon on the left
  - completion value/name
  - optional description or metadata
- Selected row uses a strong blue selection background.
- Text should look native and crisp on Retina displays.
- At the bottom there can be a thin metadata/footer area showing context such as `folder`, `option`, `argument`, etc., and keyboard hints if useful.
- Popup appears immediately adjacent to the shell cursor, not at a fixed place on screen.
- It must follow the cursor as the command line wraps or the terminal moves.
- It should look polished enough that it could plausibly be the original Fig popup.

Do not substitute a terminal-rendered menu because it is easier.

The popup must behave as part of the terminal typing experience without becoming a normal focus-stealing app window. While suggestions are active I need to be able to control them naturally with `Escape`, `Enter`, `Tab`, and the arrow keys, just as with Fig.

**Prefer the actual existing Fig/Amazon autocomplete UI over recreating an approximation.** Copying/adapting the real popup component, layout, styles, icons, interaction logic, and window behavior is desirable if that produces the closest result.

## Interaction requirements

Autocomplete should update interactively on every relevant edit to the command line.

Required behavior:

- Type a command and suggestions appear contextually.
- Arrow Up / Arrow Down moves selection.
- Tab accepts the selected completion.
- Enter should accept a selected completion when the popup owns the interaction, while preserving normal shell behavior when it does not.
- Escape dismisses the popup.
- Typing continues filtering/updating suggestions.
- Backspace updates context correctly.
- Cursor movement inside the command line must not corrupt parsing.
- Quoted arguments must be handled.
- Escaped spaces must be handled.
- Multi-token commands must be handled.
- Shell aliases should behave sensibly.
- File and directory completion must work.
- Completion must not interfere with normal zsh editing when there are no applicable suggestions.
- The terminal must remain fully usable if the background app crashes or is quit.

Latency matters. The dropdown should feel instantaneous. Aim for updates that are visually immediate during normal typing.

## Completion data

Use the **entire existing `withfig/autocomplete` completion-spec collection**. Do not start with a hand-picked subset of commands.

The project should install, vendor, clone, build, or otherwise make the full upstream spec collection available locally so that the application inherits Fig's broad CLI support immediately. I want all of those existing specs available for free from the start, subject only to genuine runtime incompatibilities that need to be fixed.

The application should support the `withfig/autocomplete` spec format as fully as practical.

At minimum support:

- command specs
- subcommands
- options
- option aliases
- arguments
- descriptions
- icons where practical
- static suggestions
- file/folder templates
- optional/variadic args
- insertion values
- common parser directives
- dynamic generators

Dynamic generators matter. Examples include things like:

- Git branches
- npm/pnpm scripts
- Docker containers/images
- Kubernetes contexts/resources
- project-specific values

Investigate the existing Fig/Amazon runtime before implementing this yourself. It already solved much of this problem.

The completion specs are TypeScript and may contain executable generator logic. Do not assume they can simply be converted to static JSON without losing important functionality.

Use the full upstream completion-spec repository as a real project dependency/data source, not as a reference to selectively copy from.

Design a clean way to:

1. install or vendor the complete upstream spec collection locally,
2. update it later without manually curating hundreds of commands,
3. build/cache all required specs,
4. load them efficiently,
5. execute dynamic generators safely and quickly,
6. invalidate caches when cwd/project context changes.

A network connection must **not** be required for ordinary autocomplete. Once installed, the full spec collection needed for normal use should be local. Spec updates can be an explicit or periodic background operation.

## Architecture

Do not pick a language because it sounds fashionable. Choose based on the simplest reliable architecture and maximum useful reuse of the existing Fig implementation.

Start by inspecting the existing Amazon/Fig source and repository history. The default strategy should be to preserve the original autocomplete architecture and components wherever they still work, while stripping away unrelated product features.

I expect the best solution may resemble the original Fig architecture:

- shell/PTY integration obtains the current edit buffer and shell state,
- local completion engine resolves suggestions,
- a native/desktop overlay window renders the popup,
- macOS accessibility/input APIs locate the terminal cursor,
- IPC connects these pieces.

But verify this against the source instead of treating it as predetermined.

Important architectural requirements:

- No dependency on Kiro CLI.
- No dependency on Amazon Q.
- No Amazon login.
- No cloud account.
- No AI model.
- No chat feature.
- No remote execution.
- No requirement to route normal commands through an online service.
- No modification of command output.
- No global debug environment variables.
- No allocator/debug instrumentation.
- No weird persistent wrapper that changes unrelated process behavior.
- No telemetry by default.
- Prefer no telemetry at all for the first version.

If using a PTY wrapper such as the old `figterm`, ensure it is transparent and does not alter the environment of arbitrary child processes beyond what is strictly required.

## macOS integration

The application can request Accessibility permission if needed to position/interact with the popup.

It should work when the user:

- moves an iTerm2 window,
- switches tabs,
- switches panes,
- resizes the terminal,
- changes font size,
- changes display,
- uses a Retina display,
- uses multiple monitors.

The popup should belong visually to the active terminal session and disappear when focus leaves the relevant terminal.

Do not steal application focus merely to show suggestions.

The popup window should:

- be borderless,
- not appear in the Dock as a separate normal window,
- not steal focus,
- float above the terminal,
- position correctly around screen edges,
- preferably open below the cursor and flip above when there is insufficient space.

Dark mode is the priority. Light mode can be added later.

## Installation and shell integration

Make installation simple and reversible.

Desired eventual UX:

```sh
brew install --cask <project>
```

or, during development:

```sh
./scripts/install-dev.sh
```

If zsh integration is needed, installation may add a small clearly delimited block to `.zshrc` or another appropriate zsh integration file.

Requirements:

- minimal shell code,
- idempotent installation,
- idempotent uninstall,
- preserve the user's existing `.zshrc`,
- never overwrite unrelated shell configuration,
- easy `uninstall` command,
- app can report whether integration is correctly installed.

Do not require oh-my-zsh.

It must work with oh-my-zsh, though.

## Configuration

Keep configuration small.

For v1, support at least:

- enable/disable autocomplete,
- popup theme: dark/system if easy,
- popup max rows,
- optional disabled commands list,
- spec update command,
- diagnostic command.

A CLI companion is fine, for example:

```sh
figless status
figless doctor
figless enable
figless disable
figless update-specs
figless uninstall
```

The name `figless` is only a placeholder. Pick a neutral temporary project name in code if needed, but make renaming easy.

Do not spend significant time on branding.

## Diagnostics

Build diagnostics from the beginning.

A `doctor` command should report things such as:

- app running?
- accessibility permission?
- shell integration installed?
- detected shell?
- detected terminal?
- edit-buffer connection working?
- spec database available?
- spec version/date?
- popup renderer reachable?
- round-trip IPC latency?

Diagnostics should be explicit and useful without dumping enormous logs.

Logging should default to quiet.

No repetitive stderr spam during normal shell use.

## Safety / transparency requirements

This tool sits in a sensitive place: between my keyboard, shell, and terminal.

Therefore:

- It must never upload command history or shell contents.
- It must never transmit typed commands to a remote server.
- Dynamic completion generators may run local commands when required by a completion spec, but this behavior must be understandable from the architecture.
- Avoid executing arbitrary completion generators from untrusted sources.
- Only load specs from the bundled/trusted upstream source by default.
- Do not persist full command buffers unnecessarily.
- Do not log secrets or command contents by default.

## Performance targets

Treat these as engineering targets rather than hard scientific benchmarks:

- Idle CPU approximately 0%.
- Idle memory should be reasonable for a small desktop helper.
- No polling loop that continuously burns CPU.
- Static suggestion response should normally be below ~30 ms after receiving the edit-buffer update.
- Popup rendering should feel immediate.
- Dynamic generators should be cancellable.
- Slow generator work from an old keystroke must not replace newer results.
- Cache expensive generator results when safe.
- Starting a shell should not noticeably slow down.

Measure these rather than guessing.


## Visual acceptance criteria

This part is critical.

I am not willing to switch to a replacement whose popup is materially worse than Fig. Functional completion alone is insufficient. The popup must actually be a polished graphical overlay and should preserve the old Fig interaction feel as closely as practical.

Do not treat the visual description below as permission to approximate the UI if the original implementation is available. First try to reuse the original popup code/styles or recover the closest version from source history.

The first serious UI pass should include:

- macOS-quality typography,
- correct padding,
- consistent row height,
- restrained icon sizing,
- rounded popup corners,
- high-quality shadow,
- proper blue selected-row state,
- smooth appearance/disappearance,
- no flicker while results update,
- no visible window chrome,
- correct Retina scaling,
- sensible width based on contents,
- truncation rather than broken layout for long descriptions.

Build a small visual test/debug mode that can show the popup with mock completion data without requiring a terminal. This makes UI iteration much faster.

If useful, create screenshot-based regression tests for the popup.

## Reuse strategy

Treat `aws/amazon-q-developer-cli-autocomplete` as source material for the implementation, not merely documentation.

Investigate and reuse as much as practical of:

- `figterm`
- completion parser/runtime
- generator execution
- `autocomplete` React UI
- popup styling and assets
- keyboard interaction logic
- `fig_input_method`
- cursor positioning
- desktop overlay/window management
- protobuf/IPC messages necessary for autocomplete
- any other component that directly contributes to the original Fig autocomplete experience

The desired result is effectively:

> the autocomplete part of Fig, detached from the rest of the Amazon/Kiro product.

I would prefer a project that contains a large amount of proven Fig autocomplete code and feels almost identical to old Fig over a smaller “clean-room” implementation with inferior UX.

Remove or bypass functionality that is unrelated to standalone autocomplete, such as:

- chat
- agents
- LLMs
- account/login flows
- cloud integrations unrelated to completion
- dashboards unrelated to autocomplete
- account management
- Kiro-specific features
- AI inline suggestions
- unrelated telemetry/product analytics
- unrelated service/update infrastructure

Do not rewrite mature terminal integration, popup behavior, completion parsing, or generator machinery merely to claim the project is “from scratch.”

If the current source has Amazon-specific coupling, first see whether the autocomplete pieces can simply be copied and the coupling removed. Rewrite a component only when separation is genuinely impractical or the existing implementation is technically unsuitable.

The graphical popup deserves especially aggressive reuse. If the original UI, CSS, assets, React components, native window code, input method, or historical implementation can be reused, do that. A newly invented popup that is merely “similar” is a fallback, not the preferred path.

## Upstream completion specs

Use the full `withfig/autocomplete` repository as the completion-spec source.

Do not manually curate a small list of supported commands. The installed application should have the complete available Fig spec collection locally so broad command support is present immediately.

Prefer a mechanism such as:

- vendoring or installing a pinned upstream revision as part of the app/build,
- compiling the complete spec collection into a local cache or runtime format,
- an update command that can move to a newer upstream revision,
- local caching of generated/compiled artifacts.

Do not reduce the spec system to static JSON if doing so breaks dynamic generators or other important Fig behavior.

Development should allow overriding a spec locally so I can add support for internal/private CLIs later.

A useful convention would be something like:

```text
~/.config/<app>/specs/
```

where local specs override bundled/upstream ones.

## Testing

Add automated tests around the pieces that can be tested reliably:

- command-line parser context
- token/cursor handling
- spec resolution
- option/subcommand filtering
- insertion text
- filesystem completion
- generator cancellation
- stale-result suppression
- caching
- IPC messages
- shell integration install/uninstall
- environment preservation

Also create an integration-test harness that can run a zsh instance under a pseudo-terminal and simulate edit-buffer states.

For UI behavior, provide:

- a popup preview/debug app mode,
- manual test checklist for iTerm2 and Terminal.app,
- automated tests where practical.

## Environment preservation test

This deserves its own regression test because it is one of the reasons I am replacing Kiro.

When launching commands through the integrated shell, verify that ordinary processes do not unexpectedly inherit debugging or product-specific environment variables.

In particular, normal execution of commands such as:

```sh
env
git status
dirname /tmp/foo
grep foo file
zsh -c 'env'
```

must not result in allocator logging, unexpected stderr output, or application-specific variables being injected unnecessarily.

The autocomplete app should be silent unless there is an actual error.


## What I care about most

In priority order:

1. **The popup should look, behave, and feel as close to old Fig as practical.**
2. **Reuse the real Fig autocomplete implementation wherever possible instead of recreating it.**
3. **Ship the full Fig completion-spec collection, including dynamic behavior.**
4. **It must work excellently in iTerm2.**
5. **It must be local, quiet, and independent from Kiro/Amazon product machinery.**
6. **It must not destabilize or pollute my shell environment.**
7. **It should be maintainable and reasonably lightweight.**
8. Implementation language is an engineering detail.

Do not optimize for novelty.

Do not replace the graphical popup with a terminal TUI, ANSI menu, or terminal-row rendering. That is a different and worse product for my use case.

Do not build an AI shell assistant.

Do not require an account.

Do not turn this into a giant cross-platform framework before the macOS/iTerm2 version is excellent.

## Definition of success

I should eventually be able to uninstall Kiro CLI completely, open iTerm2, type:

```sh
git 
```

and immediately get a polished Fig-style dropdown with contextually correct subcommands, descriptions, icons, keyboard navigation, and dynamic suggestions.

Then I should be able to type:

```sh
git switch 
```

and see local branches.

Or:

```sh
cd 
```

and see a polished list of directories.

Or:

```sh
npm run 
```

and see scripts from the current project's `package.json`.

The experience should be close enough to old Fig that I no longer miss Fig or have any reason to keep Kiro installed.

Start from the existing open-source Fig/Amazon autocomplete implementation and the complete `withfig/autocomplete` spec collection. Reuse/copy the proven autocomplete pieces aggressively, strip away the unrelated product machinery, and only invent replacements where the existing implementation genuinely cannot be used.

Do not stop at an architectural proposal or a mockup. Build the working product.
