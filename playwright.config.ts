import { defineConfig, devices } from "@playwright/test";

/**
 * The visual tests drive the popup harness, so they need the dev server and a
 * predictable working directory for the generators to look at.
 *
 * `tests/visual/fixture-repo` is a small git repository with known branches:
 * screenshotting `git switch` against whatever repo happened to be checked out
 * would change every time someone made a branch.
 */
export default defineConfig({
  testDir: "./tests/visual",
  fullyParallel: false,
  workers: 1,
  retries: process.env.CI ? 1 : 0,
  reporter: process.env.CI ? "line" : "list",
  timeout: 60_000,

  use: {
    baseURL: "http://127.0.0.1:3124",
    colorScheme: "dark",
    // A fixed viewport and scale factor: the reference images are compared
    // pixel for pixel, and a Retina run would otherwise never match a CI one.
    viewport: { width: 900, height: 600 },
    deviceScaleFactor: 1,
    trace: "retain-on-failure",
  },

  expect: {
    toHaveScreenshot: {
      // Font rasterisation differs slightly between machines and OS versions.
      // Tight enough to catch a colour or layout change, loose enough not to
      // fail on antialiasing.
      maxDiffPixelRatio: 0.02,
      threshold: 0.25,
      animations: "disabled",
    },
  },

  projects: [{ name: "chromium", use: { ...devices["Desktop Chrome"] } }],

  webServer: {
    command: "node scripts/dev-server.mjs",
    url: "http://127.0.0.1:3124",
    reuseExistingServer: !process.env.CI,
    timeout: 60_000,
    env: {
      FIGLESS_HARNESS_CWD: new URL("./tests/visual/fixture-repo", import.meta.url).pathname,
    },
  },
});
