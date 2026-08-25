// Globals the figless host injects into the popup webview.
//
// Derived from `packages/types/global.d.ts` in aws/amazon-q-developer-cli-autocomplete.
// The `Constants` shape is produced by `WebviewBootstrap.swift` in the host —
// keep the two in sync.

interface FiglessConstants {
  /** figless version string */
  version: string;
  /** absolute path to the figless CLI, when it is on PATH */
  cli?: string;
  /** absolute path to Figless.app, when running from a bundle */
  bundlePath?: string;
  /** $HOME */
  home?: string;
  /** ~/.local/share/figless */
  dataDir?: string;
  /** ~/.config/figless */
  configDir?: string;
  /** directory the host writes logs to */
  logsDir?: string;
  /** $USER */
  user?: string;
  /** the PATH the host will use when running generator processes */
  defaultPath?: string;
  /** ~/.config/figless/themes */
  themesFolder?: string;
  /** names of available themes */
  themes?: string[];
  /** "macos" */
  os?: string;
  /** "arm64" | "x86_64" */
  arch?: string;
  /** environment the host will use when running generator processes */
  env?: Record<string, string>;
  /** always true: figless only ever emits the `fig://<domain>/<path>` asset form */
  newUriFormat?: boolean;
  /** whether the api: scheme is available for protobuf transport */
  supportApiProto?: boolean;
  /** e.g. "api://localhost" */
  apiProtoUrl?: string;
  /**
   * Base URL specs are loaded from, default `spec://localhost/`. Set by the
   * host only, and only the browser dev harness sets it to anything else.
   */
  specBaseUrl?: string;
  /**
   * Base URL for `fig://` assets (icons and templates). Set by the host only;
   * unset means the host's own `fig:` scheme.
   */
  assetBaseUrl?: string;
  macosVersion?: string;
}

declare global {
  namespace fig {
    const constants: FiglessConstants | undefined;
    let settings: Record<string, unknown>;
    let __inited__: boolean;
  }

  // eslint-disable-next-line no-var
  var fig:
    | {
        constants: FiglessConstants | undefined;
        quiet: boolean | undefined;
      }
    | undefined;

  // eslint-disable-next-line no-var
  var ipc:
    | {
        postMessage?: (message: string) => void;
      }
    | undefined;

  interface Window {
    fig?: {
      constants: FiglessConstants | undefined;
      quiet: boolean | undefined;
    };
    globalTerminalSessionId: string | undefined;
    globalCWD: string;
    globalSSHString: string | undefined;
    logger: unknown;
    resetCaches?: () => void;
    listCache?: () => void;

    ipc?: {
      postMessage?: (message: string) => void;
    };
  }

  const __APP_VERSION__: string;
}

export {};
