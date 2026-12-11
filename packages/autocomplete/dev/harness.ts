/**
 * A host for the popup that runs in a browser.
 *
 * The popup talks to the app over one narrow interface — base64 protobuf in
 * through `window.ipc.postMessage`, base64 protobuf out through a
 * `FigProtoMessageReceived` event — so anything that speaks it can host the
 * popup. This implements it in the page, backed by the dev server for
 * filesystem and process access.
 *
 * What that buys: the real popup, the real parser, the real spec collection and
 * real generators, in a browser, with no app, no accessibility permission and
 * no terminal. That is the difference between iterating on the UI in seconds
 * and iterating on it in minutes, and it is what the screenshot tests drive.
 */

import { create, fromBinary, toBinary } from "@bufbuild/protobuf";
import {
  ClientOriginatedMessageSchema,
  ServerOriginatedMessageSchema,
  type ClientOriginatedMessage,
  type ServerOriginatedMessage,
  NotificationType,
  NotificationSchema,
  EditBufferChangedNotificationSchema,
  KeybindingPressedNotificationSchema,
  KeyEventSchema,
  EventNotificationSchema,
  SettingsChangedNotificationSchema,
  PositionWindowResponseSchema,
  RunProcessResponseSchema,
  ReadFileResponseSchema,
  ContentsOfDirectoryResponseSchema,
  DestinationOfSymbolicLinkResponseSchema,
  GetSettingsPropertyResponseSchema,
  GetLocalStateResponseSchema,
  HistoryQueryResponseSchema,
  GetPlatformInfoResponseSchema,
  PingResponseSchema,
  FilePathSchema,
} from "@figless/proto/fig";
import { ShellContextSchema } from "@figless/proto/fig_common";

type Submessage = ClientOriginatedMessage["submessage"];
type ResponseCase = ServerOriginatedMessage["submessage"];

const SESSION_ID = "browser-harness";

export interface HarnessState {
  buffer: string;
  cursor: number;
  cwd: string;
  /** Reported by the popup whenever the suggestion list changes. */
  hasSuggestions: boolean;
  /**
   * Whether the popup would be on screen.
   *
   * Same signal the app uses: the popup collapses its root element to nothing
   * when it has been dismissed or has nothing to show, and the resize observer
   * reports that as a 1x1 frame.
   */
  visible: boolean;
  /** The last window frame the popup asked for. */
  frame: { width: number; height: number };
  /** Insertions the popup performed, in order. Drives the tests. */
  insertions: string[];
}

export class BrowserHarness {
  readonly state: HarnessState = {
    buffer: "",
    cursor: 0,
    cwd: "",
    hasSuggestions: false,
    visible: false,
    frame: { width: 0, height: 0 },
    insertions: [],
  };

  /** notification type -> the request id that subscribed */
  private subscriptions = new Map<NotificationType, bigint>();
  private settings: Record<string, unknown> = {};
  private listeners = new Set<() => void>();

  constructor(cwd: string, settings: Record<string, unknown> = {}) {
    this.state.cwd = cwd;
    this.settings = settings;
  }

  install() {
    window.ipc = { postMessage: (message: string) => this.receive(message) };
    // Tests and the dev page poke at this.
    (window as unknown as { figlessHarness: BrowserHarness }).figlessHarness = this;
  }

  onChange(listener: () => void) {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private notifyListeners() {
    this.listeners.forEach((listener) => listener());
  }

  // --- driving the popup ----------------------------------------------------

  setBuffer(buffer: string, cursor = buffer.length) {
    this.state.buffer = buffer;
    this.state.cursor = cursor;
    this.sendNotification(NotificationType.NOTIFY_ON_EDITBUFFFER_CHANGE, {
      case: "editBufferNotification",
      value: create(EditBufferChangedNotificationSchema, {
        sessionId: SESSION_ID,
        buffer,
        cursor,
        context: this.shellContext(),
      }),
    });
  }

  press(key: string) {
    const action = KEY_ACTIONS[key];
    if (!action) return;
    this.sendNotification(NotificationType.NOTIFY_ON_KEYBINDING_PRESSED, {
      case: "keybindingPressedNotification",
      value: create(KeybindingPressedNotificationSchema, {
        action,
        keypress: create(KeyEventSchema, {
          appleKeyCode: APPLE_KEY_CODES[key],
          characters: key,
        }),
        context: this.shellContext(),
      }),
    });
  }

  /** What the app relays when the shell says a paste is starting. */
  paste() {
    this.sendNotification(NotificationType.NOTIFY_ON_EVENT, {
      case: "eventNotification",
      value: create(EventNotificationSchema, { eventName: "paste", payload: "{}" }),
    });
  }

  private shellContext() {
    return create(ShellContextSchema, {
      sessionId: SESSION_ID,
      currentWorkingDirectory: this.state.cwd,
      shellPath: "/bin/zsh",
      processName: "zsh",
      terminal: "browser-harness",
    });
  }

  // --- the wire -------------------------------------------------------------

  private receive(base64: string) {
    const request = fromBinary(ServerOriginatedMessageSchema, new Uint8Array(0));
    void request;
    const bytes = base64ToBytes(base64);
    const message = fromBinary(ClientOriginatedMessageSchema, bytes);
    void create(ClientOriginatedMessageSchema, {});
    this.handle(message);
  }

  private async handle(message: ClientOriginatedMessage) {
    const id = message.id ?? 0n;
    const submessage: Submessage = message.submessage;
    if (!submessage) return;

    const respond = (response: ResponseCase) => this.send(id, response);

    switch (submessage.case) {
      case "pingRequest":
        respond({ case: "pingResponse", value: create(PingResponseSchema, {}) });
        break;

      case "positionWindowRequest": {
        const size = submessage.value.size;
        if (size && !submessage.value.dryrun) {
          this.state.frame = { width: size.width, height: size.height };
          this.state.visible = size.width > 1 && size.height > 1;
          this.notifyListeners();
        }
        respond({
          case: "positionWindowResponse",
          value: create(PositionWindowResponseSchema, { isAbove: false, isClipped: false }),
        });
        break;
      }

      case "updateApplicationPropertiesRequest":
        this.state.hasSuggestions = Boolean(
          submessage.value.interceptGlobalKeystrokes,
        );
        this.notifyListeners();
        respond({ case: "success", value: true });
        break;

      case "notificationRequest": {
        const type = submessage.value.type ?? NotificationType.ALL;
        if (submessage.value.subscribe) {
          this.subscriptions.set(type, id);
        } else {
          this.subscriptions.delete(type);
        }
        respond({ case: "success", value: true });
        break;
      }

      case "insertTextRequest": {
        const text =
          submessage.value.type?.case === "text"
            ? submessage.value.type.value
            : (submessage.value.type?.value?.insertion ?? "");
        this.state.insertions.push(text);
        this.applyInsertion(text);
        respond({ case: "success", value: true });
        break;
      }

      case "getSettingsPropertyRequest": {
        const key = submessage.value.key;
        respond({
          case: "getSettingsPropertyResponse",
          value: create(GetSettingsPropertyResponseSchema, {
            jsonBlob: key
              ? JSON.stringify(this.settings[key] ?? null)
              : JSON.stringify(this.settings),
          }),
        });
        break;
      }

      case "updateSettingsPropertyRequest":
        if (submessage.value.key) {
          this.settings[submessage.value.key] = submessage.value.value
            ? JSON.parse(submessage.value.value)
            : undefined;
        }
        respond({ case: "success", value: true });
        break;

      case "getLocalStateRequest":
        respond({
          case: "getLocalStateResponse",
          value: create(GetLocalStateResponseSchema, { jsonBlob: "{}" }),
        });
        break;

      case "updateLocalStateRequest":
        respond({ case: "success", value: true });
        break;

      case "readFileRequest": {
        const path = resolvePath(submessage.value.path?.path ?? "", this.state.cwd);
        const result = await api<{ text?: string; error?: string }>("read", { path });
        if (result.error) {
          respond({ case: "error", value: result.error });
        } else {
          respond({
            case: "readFileResponse",
            value: create(ReadFileResponseSchema, {
              type: { case: "text", value: result.text ?? "" },
            }),
          });
        }
        break;
      }

      case "contentsOfDirectoryRequest": {
        const path = resolvePath(submessage.value.directory?.path ?? "", this.state.cwd);
        const result = await api<{ names?: string[]; error?: string }>("list", { path });
        if (result.error) {
          respond({ case: "error", value: result.error });
        } else {
          respond({
            case: "contentsOfDirectoryResponse",
            value: create(ContentsOfDirectoryResponseSchema, {
              fileNames: result.names ?? [],
            }),
          });
        }
        break;
      }

      case "destinationOfSymbolicLinkRequest": {
        const path = resolvePath(submessage.value.path?.path ?? "", this.state.cwd);
        const result = await api<{ destination?: string; error?: string }>("readlink", { path });
        if (result.error) {
          respond({ case: "error", value: result.error });
        } else {
          respond({
            case: "destinationOfSymbolicLinkResponse",
            value: create(DestinationOfSymbolicLinkResponseSchema, {
              destination: create(FilePathSchema, { path: result.destination ?? "" }),
            }),
          });
        }
        break;
      }

      case "runProcessRequest": {
        const result = await api<{ stdout: string; stderr: string; exitCode: number }>("run", {
          executable: submessage.value.executable,
          arguments: submessage.value.arguments,
          cwd: submessage.value.workingDirectory || this.state.cwd,
        });
        respond({
          case: "runProcessResponse",
          value: create(RunProcessResponseSchema, {
            stdout: result.stdout ?? "",
            stderr: result.stderr ?? "",
            exitCode: result.exitCode ?? 0,
          }),
        });
        break;
      }

      case "historyQueryRequest":
        respond({
          case: "historyQueryResponse",
          value: create(HistoryQueryResponseSchema, { jsonArray: "[]" }),
        });
        break;

      case "getPlatformInfoRequest":
        respond({
          case: "getPlatformInfoResponse",
          value: create(GetPlatformInfoResponseSchema, { os: 0 }),
        });
        break;

      default:
        respond({ case: "success", value: true });
        break;
    }
  }

  /**
   * Apply the popup's insertion the way the host does: leading `\b` are
   * characters to delete, trailing `ESC [ D` walk the cursor back.
   */
  private applyInsertion(raw: string) {
    let text = raw;
    let deleteBefore = 0;
    while (text.startsWith("\b")) {
      deleteBefore += 1;
      text = text.slice(1);
    }
    let cursorLeft = 0;
    while (text.endsWith("[D")) {
      cursorLeft += 1;
      text = text.slice(0, -3);
    }
    text = text.replace(/\n+$/, "");

    const before = this.state.buffer.slice(0, Math.max(0, this.state.cursor - deleteBefore));
    const after = this.state.buffer.slice(this.state.cursor);
    const next = before + text + after;
    this.setBuffer(next, before.length + text.length - cursorLeft);
    this.notifyListeners();
  }

  private sendNotification(type: NotificationType, notification: Parameters<typeof create<typeof NotificationSchema>>[1]["type"]) {
    const id = this.subscriptions.get(type) ?? this.subscriptions.get(NotificationType.ALL);
    if (id === undefined) return;
    this.send(id, {
      case: "notification",
      value: create(NotificationSchema, { type: notification }),
    });
  }

  pushSettings(settings: Record<string, unknown>) {
    this.settings = settings;
    this.sendNotification(NotificationType.NOTIFY_ON_SETTINGS_CHANGE, {
      case: "settingsChangedNotification",
      value: create(SettingsChangedNotificationSchema, {
        jsonBlob: JSON.stringify(settings),
      }),
    });
  }

  private send(id: bigint, submessage: ResponseCase) {
    const message = create(ServerOriginatedMessageSchema, { id, submessage });
    const bytes = toBinary(ServerOriginatedMessageSchema, message);
    document.dispatchEvent(
      new CustomEvent("FigProtoMessageReceived", { detail: bytesToBase64(bytes) }),
    );
  }
}

const KEY_ACTIONS: Record<string, string> = {
  up: "navigateUp",
  down: "navigateDown",
  tab: "insertCommonPrefixOrInsertSelected",
  enter: "insertSelected",
  esc: "hideAutocomplete",
};

const APPLE_KEY_CODES: Record<string, number> = {
  up: 126,
  down: 125,
  tab: 48,
  enter: 36,
  esc: 53,
};

function resolvePath(path: string, cwd: string): string {
  if (path.startsWith("/") || path.startsWith("~")) return path;
  return `${cwd.replace(/\/$/, "")}/${path}`;
}

async function api<T>(action: string, body: unknown): Promise<T> {
  const response = await fetch(`/api/${action}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  return (await response.json()) as T;
}

function base64ToBytes(base64: string): Uint8Array {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 1) binary += String.fromCharCode(bytes[i]);
  return btoa(binary);
}
