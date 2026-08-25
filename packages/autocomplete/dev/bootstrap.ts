/**
 * Installs the browser host before anything else loads.
 *
 * Import order matters here. `api-bindings` looks for `window.ipc` the moment
 * it is imported, and ES module imports are hoisted, so the bridge has to be in
 * place in a module that runs before the popup's own modules. Hence a separate
 * file imported first, rather than a few lines at the top of `main.tsx`.
 */

import { BrowserHarness } from "./harness";

const params = new URLSearchParams(window.location.search);
const cwd = (window as unknown as { __FIGLESS_CWD__?: string }).__FIGLESS_CWD__ ?? "/";

export const harness = new BrowserHarness(cwd, {
  "autocomplete.theme": params.get("theme") ?? "dark",
  "autocomplete.height": Number(params.get("height") ?? 180),
  "autocomplete.width": Number(params.get("width") ?? 320),
  "autocomplete.alwaysShowDescription": params.get("description") === "popout",
});

harness.install();

window.globalCWD = cwd;
window.globalSSHString = "";
window.globalTerminalSessionId = "browser-harness";
