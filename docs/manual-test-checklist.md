# Manual test checklist

Most of figless is covered by automated tests. What is left is what needs eyes:
where the popup lands on screen, how it looks, and how it feels to type with.

Run through this in iTerm2 first, then Terminal.app. Start from a clean state:

```bash
./scripts/build.sh && ./scripts/install-dev.sh
figless doctor        # everything should be [ok]
```

## Does it work at all

- [ ] Open a new tab. Type `git ` — the popup appears next to the cursor within
      a blink.
- [ ] `git switch ` lists your branches, current one first with a star.
- [ ] `cd ` lists directories, with folder icons.
- [ ] `npm run ` in a project lists that project's scripts.
- [ ] `docker exec ` lists your running containers, if Docker is running.
- [ ] Typing more characters narrows the list, and the matched prefix is
      underlined.
- [ ] The description strip at the bottom shows the selected suggestion's
      description, and `folder` / `option` / `argument` for those types.

## Keyboard

- [ ] ↑ and ↓ move the selection; the list scrolls when the selection passes
      the edge.
- [ ] Tab inserts. With one match it inserts the whole thing; with several
      sharing a prefix it extends to the prefix.
- [ ] Enter accepts the highlighted suggestion.
- [ ] Escape dismisses the popup, and typing brings it back.
- [ ] Backspace narrows back correctly rather than getting stuck.
- [ ] ← and → move the cursor and the suggestions follow the token the cursor
      is in.
- [ ] Ctrl-K toggles the description into its own panel beside the list.
- [ ] Type `git worktree remove `, then paste a path with Cmd-V: the popup
      disappears at once, the pasted text stays highlighted, and Enter runs
      the command.

## And when the popup is not there

Each of these must behave exactly as it did before figless was installed.

- [ ] ↑ with an empty line recalls the previous command.
- [ ] Ctrl-R still opens history search.
- [ ] Tab on a path with no popup runs zsh's own completion.
- [ ] Enter runs the command.
- [ ] Escape, then `b` or `f`, still moves by word (Alt-b / Alt-f users: check
      those too — the Escape binding is only active while the popup is up).
- [ ] Ctrl-C abandons the line.

## Where the popup goes

- [ ] Move the terminal window — the popup follows.
- [ ] Resize the terminal — the popup follows.
- [ ] Type near the bottom of the screen — the popup flips above the cursor.
- [ ] Type near the right edge — the popup shifts left to stay on screen.
- [ ] Type a long command that wraps to a second line — the popup tracks the
      cursor onto the new line.
- [ ] Change the terminal's font size — the popup still lands on the cursor.
- [ ] Switch tabs — the popup disappears with the old tab and reappears for the
      new one.
- [ ] Split into panes and type in each — the popup follows the focused pane.
- [ ] Drag the window to a second display, and a display with a different
      scale factor.
- [ ] Full-screen the terminal — the popup still shows above it.
- [ ] Click on another app — the popup disappears.
- [ ] Click back on the terminal — typing brings it back.

## Focus

- [ ] The popup never takes focus. While it is up, keep typing: every character
      goes to the shell.
- [ ] figless has no Dock icon and no entry in the app switcher (Cmd-Tab).
- [ ] Clicking a suggestion inserts it without the terminal losing focus.

## How it looks

Compare against a screenshot of old Fig if you have one.

- [ ] Dark charcoal panel, rounded corners, a soft shadow against the terminal.
- [ ] The selected row is a strong blue.
- [ ] Text is crisp on a Retina display, and on an external non-Retina one.
- [ ] Row height is even; icons are the same size and vertically centred.
- [ ] A long description truncates rather than breaking the layout.
- [ ] The list does not flicker while generators are still running — a spinner
      appears instead.
- [ ] Appearing and disappearing has no visible flash of an empty panel.

## Quiet

- [ ] `env | grep -i fig` in a figless shell prints nothing.
- [ ] `zsh -c 'env' | grep -i fig` prints nothing.
- [ ] `env`, `git status`, `dirname /tmp/foo`, `grep foo file` produce their
      normal output and nothing else.
- [ ] No `MallocStackLogging` or other allocator noise, ever.
- [ ] Your prompt is unchanged. `echo $PROMPT` matches what it was.
- [ ] Open Activity Monitor, leave the terminal idle for a minute: Figless
      should sit at 0% CPU.

## When things go wrong

- [ ] `figless stop`, then keep using the terminal: typing, Tab, ↑, Enter all
      behave as if figless were never installed.
- [ ] `figless start` again, then open a new tab: the popup is back.
- [ ] `kill -9` the app mid-typing: the shell keeps working, and the next
      prompt reconnects once the app is restarted.
- [ ] `figless disable`, type: no popup, keys pass through. `figless enable`
      brings it back without a restart.
- [ ] Edit `~/.config/figless/settings.json` by hand while the app is running:
      the change takes effect without restarting.

## Uninstall

- [ ] `cp ~/.zshrc /tmp/zshrc.before` first.
- [ ] `figless uninstall`.
- [ ] `diff /tmp/zshrc.before ~/.zshrc` prints nothing.
- [ ] Open a new tab: no popup, no errors, no missing widgets.

## Speed

Nothing here needs a stopwatch; you are checking that none of it is noticeable.

- [ ] `time zsh -i -c exit` before and after installing — the difference should
      be in the noise.
- [ ] Type quickly through a long command: no lag, no dropped characters, and
      the popup keeps up rather than falling behind.
- [ ] `git switch ` in a repository with hundreds of branches still feels
      immediate.
- [ ] Type in a directory on a slow network mount: the popup may be empty, but
      the shell must never stall.
