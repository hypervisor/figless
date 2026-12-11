/**
 * Screenshot regression tests for the popup.
 *
 * The popup looking right is the whole point of this project, and the ways it
 * can go wrong are visual: a Tailwind glob that stops matching, a colour token
 * that loses its value, a row that changes height. None of those fail a unit
 * test. These take a picture of the real popup — real specs, real generators —
 * and compare it against a committed reference.
 *
 *   pnpm run test:visual              run against the references
 *   pnpm run test:visual -- --update-snapshots   accept new references
 *
 * The dev server is started automatically; see playwright.config.ts.
 */

import { expect, test, type Page } from "@playwright/test";

/** Type into the harness one character at a time.
 *
 * Not `fill()`: the popup treats a whole-buffer replacement as a paste and
 * deliberately stays hidden, which is exactly the behaviour that stops the
 * menu appearing when you scroll through history.
 */
async function typeCommand(page: Page, text: string) {
  const input = page.locator("#harness-input");
  await input.click();
  await input.press("Control+a");
  await input.press("Delete");
  await input.pressSequentially(text, { delay: 25 });
}

/** Wait until the popup reports it has suggestions and has stopped resizing. */
async function waitForSuggestions(page: Page) {
  await expect(page.getByTestId("suggestion-state")).toHaveText("suggestions", {
    timeout: 15_000,
  });
  await expect(page.locator("#autocompleteWindow .bg-main-bg")).toBeVisible();

  // The list settles after generators finish; wait for the frame to hold still.
  let previous = "";
  await expect
    .poll(
      async () => {
        const current = (await page.getByTestId("frame").textContent()) ?? "";
        const stable = current === previous && current !== "";
        previous = current;
        return stable;
      },
      { timeout: 15_000, intervals: [150] },
    )
    .toBe(true);
}

const popup = (page: Page) => page.locator("#autocompleteWindow");

/** Tell the popup that a paste is starting, as the app does on the shell's word. */
async function announcePaste(page: Page) {
  await page.evaluate(() =>
    (window as unknown as { figlessHarness: { paste(): void } }).figlessHarness.paste(),
  );
}

test.beforeEach(async ({ page }) => {
  await page.goto("/");
  await expect(page.locator("#harness-input")).toBeVisible();
});

test("subcommands for a bare command", async ({ page }) => {
  await typeCommand(page, "git ");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("git-subcommands.png");
});

test("filtering underlines the matched prefix", async ({ page }) => {
  await typeCommand(page, "git ch");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("git-ch-filtered.png");
});

test("options are shown with their argument hints", async ({ page }) => {
  await typeCommand(page, "git commit --");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("git-commit-options.png");
});

test("directory completion", async ({ page }) => {
  await typeCommand(page, "cd ");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("cd-directories.png");
});

test("a dynamic generator's results", async ({ page }) => {
  await typeCommand(page, "git switch ");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("git-switch-branches.png");
});

test("selection moves with the arrow keys", async ({ page }) => {
  await typeCommand(page, "git ");
  await waitForSuggestions(page);
  await page.locator("#harness-input").press("ArrowDown");
  await page.locator("#harness-input").press("ArrowDown");
  await expect(popup(page)).toHaveScreenshot("git-third-row-selected.png");
});

test("light theme", async ({ page }) => {
  await page.goto("/?theme=light");
  await typeCommand(page, "git ");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("git-light-theme.png");
});

test("a long description truncates rather than breaking the layout", async ({ page }) => {
  await typeCommand(page, "git rebase --autosquash");
  await waitForSuggestions(page);
  await expect(popup(page)).toHaveScreenshot("long-description.png");
});

test("nothing is shown for a command with no spec", async ({ page }) => {
  await typeCommand(page, "notacommand-xyz ");
  await expect(page.getByTestId("suggestion-state")).toHaveText("no suggestions", {
    timeout: 10_000,
  });
  await expect(popup(page)).toBeEmpty();
});

test("Tab extends to the common prefix, then accepts the selection", async ({ page }) => {
  await typeCommand(page, "git ch");
  await waitForSuggestions(page);

  // "checkout" and "cherry-pick" share "che", so the first Tab extends to it
  // rather than picking one — the behaviour a shell user expects.
  await page.locator("#harness-input").press("Tab");
  await expect(page.locator("#harness-input")).toHaveValue("git che");

  // With no prefix left to extend, the next Tab accepts the highlighted row.
  await page.locator("#harness-input").press("Tab");
  await expect(page.locator("#harness-input")).toHaveValue(/^git checkout/);
});

test("Escape dismisses the popup", async ({ page }) => {
  await typeCommand(page, "git ");
  await waitForSuggestions(page);
  await page.locator("#harness-input").press("Escape");
  await expect(page.getByTestId("suggestion-state")).toHaveText("no suggestions");
});

test("a paste hides the popup until the next keystroke", async ({ page }) => {
  await typeCommand(page, "git ");
  await waitForSuggestions(page);

  // The pasted line itself can arrive much later, so the popup must not wait
  // for it.
  await announcePaste(page);
  await expect(page.getByTestId("suggestion-state")).toHaveText("no suggestions");

  await page.locator("#harness-input").pressSequentially("c", { delay: 25 });
  await waitForSuggestions(page);
});

test("a key that arrives once the popup has hidden changes nothing", async ({ page }) => {
  const pasted = "git worktree remove /Users/someone/code/project";
  const input = page.locator("#harness-input");

  await typeCommand(page, "git worktree remove ");
  await waitForSuggestions(page);

  // A whole-buffer change hides the popup, which keeps its previous list.
  await input.fill(pasted);
  await expect(page.getByTestId("suggestion-state")).toHaveText("no suggestions");

  // The app decides who gets a key from what the popup last told it, so a key
  // can still be forwarded just after the popup has gone.
  await input.press("Enter");
  await page.waitForTimeout(300);
  await expect(input).toHaveValue(pasted);
  await expect(page.getByTestId("last-insertion")).toHaveCount(0);
});
