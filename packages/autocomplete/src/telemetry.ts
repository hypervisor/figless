/**
 * figless collects nothing. This is the no-op that replaces the upstream
 * telemetry client, kept as a function so the call sites in the vendored
 * UI stay untouched and any future reintroduction is a single visible edit.
 */
// eslint-disable-next-line @typescript-eslint/no-unused-vars
export const trackEvent = (
  _event: string,
  _props: Record<string, string | boolean | number | null>,
): void => {};
