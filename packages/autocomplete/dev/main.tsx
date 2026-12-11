/**
 * The dev page: the real popup, in a browser, on a terminal-coloured backdrop.
 *
 * Type into the field and the popup responds exactly as it does in a terminal,
 * because it is the same code talking to the same protobuf API — only the host
 * behind that API is `BrowserHarness` rather than the macOS app.
 *
 * Query parameters: ?buffer=git%20 ?theme=dark|light ?height=180 ?log=debug
 */

// Must come first: it installs window.ipc before the popup's modules load.
import { harness } from "./bootstrap";

import React from "react";
import ReactDOM from "react-dom/client";
import logger from "loglevel";
import App from "../src/App";
import ErrorBoundary from "../src/components/ErrorBoundary";

const params = new URLSearchParams(window.location.search);
const initialBuffer = params.get("buffer") ?? "";

window.logger = logger;
logger.setDefaultLevel((params.get("log") as "warn") ?? "warn");

function Chrome() {
  const [buffer, setBuffer] = React.useState(initialBuffer);
  const [, force] = React.useReducer((n: number) => n + 1, 0);

  React.useEffect(() => harness.onChange(force), []);

  // Feed the popup, and pick up anything it inserted.
  React.useEffect(() => {
    if (harness.state.buffer !== buffer) {
      harness.setBuffer(buffer, buffer.length);
    }
  }, [buffer]);

  React.useEffect(
    () =>
      harness.onChange(() => {
        if (harness.state.buffer !== buffer) setBuffer(harness.state.buffer);
      }),
    [buffer],
  );

  const onKeyDown = (event: React.KeyboardEvent) => {
    const map: Record<string, string> = {
      ArrowUp: "up",
      ArrowDown: "down",
      Tab: "tab",
      Enter: "enter",
      Escape: "esc",
    };
    const key = map[event.key];
    if (!key) return;
    event.preventDefault();
    harness.press(key);
  };

  return (
    <div id="harness">
      <div id="harness-bar">
        <span id="harness-prompt">~ %</span>
        <input
          id="harness-input"
          value={buffer}
          spellCheck={false}
          autoComplete="off"
          autoFocus
          onChange={(event) => setBuffer(event.target.value)}
          onKeyDown={onKeyDown}
          onPaste={() => harness.paste()}
        />
      </div>
      <div id="harness-popup">
        <ErrorBoundary>
          <App />
        </ErrorBoundary>
      </div>
      <div id="harness-status">
        <span data-testid="suggestion-state">
          {harness.state.visible ? "suggestions" : "no suggestions"}
        </span>
        {" · "}
        <span data-testid="frame">
          {Math.round(harness.state.frame.width)}×{Math.round(harness.state.frame.height)}
        </span>
        {harness.state.insertions.length > 0 && (
          <span data-testid="last-insertion">
            {" · inserted "}
            {JSON.stringify(harness.state.insertions.at(-1))}
          </span>
        )}
      </div>
    </div>
  );
}

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(<Chrome />);

// The initial buffer has to go out after the popup has subscribed.
requestAnimationFrame(() => {
  if (initialBuffer) harness.setBuffer(initialBuffer, initialBuffer.length);
});
