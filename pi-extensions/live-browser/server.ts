/**
 * live-browser: an example Oppi plugin for durable sessions. The agent drives a private headless
 * Chromium with tools shaped like the browser tools models know (navigate, an accessibility
 * snapshot with refs, click and type by ref or pixel, keys, scroll, screenshot), and while it
 * acts, the page streams to an Oppi live stream that each tool row shows as a live view.
 *
 * It uses only Oppi's public extension API, so it is also the reference for "stream your tool's
 * work live":
 * - `oppiHost().liveStreams(api.env).publish(name)` takes the FLV that ffmpeg makes from the
 *   page's frames; the server keeps the stream's publish key (`live-view.ts`).
 * - `details.liveStream: { name, label }` on a tool's running details and its result names the
 *   stream, and the app shows it live under the newest row that names it while the turn runs.
 *
 * One browser per conversation, started by its first tool call and closed by `browser_close`, by
 * `CLOSE_AFTER_MS` without a call, or with the server. The live view starts with an action and
 * stops 20 s after the last one or at the turn's final answer (`onYield`). Host runtime only: it runs
 * Chromium and ffmpeg as the server's children. Not offered to code mode scripts (`callers`), so
 * every action is its own row with the live view under it.
 */
import {
  defineExtension,
  defineFacet,
  defineTool,
  Extensions,
  GenerationTask,
  hook,
  oppiHost,
  type Context,
  type ExecutionEnv,
  type JsonValue,
  type OppiLiveStreams,
  type ToolExecutionApi,
  type ToolExecutionResult,
} from "oppi/v1";
import { bool, num, obj, oneOf, opt, str } from "oppi/v1/schema";
import {
  findChromium,
  KEY_NAMES,
  LiveBrowser,
  VIEWPORT,
  type PageState,
  type Target,
} from "./browser.ts";
import { findFfmpeg, IDLE_STOP_MS, LiveView, type LiveViewStart } from "./live-view.ts";

const LABEL = "Browser";
const CLOSE_AFTER_MS = 10 * 60_000;
const WATCH_WAIT_MS = 20_000;

interface BrowserSession {
  readonly browser: LiveBrowser;
  readonly view: LiveView;
  closeTimer?: NodeJS.Timeout;
}

/** Each conversation's browser, by conversation id. */
const sessions = new Map<string, Promise<BrowserSession>>();
/**
 * The browsers running now, for a server that exits: it kills them without waiting. One set and
 * one exit listener per process, shared by every load of this module (each plugin reload is one).
 */
const RUNNING = Symbol.for("oppi.live-browser.running");
const running = ((globalThis as { [RUNNING]?: Set<BrowserSession> })[RUNNING] ??= (() => {
  const set = new Set<BrowserSession>();
  process.once("exit", () => {
    for (const session of set) {
      session.view.kill();
      session.browser.kill();
    }
  });
  return set;
})());

function sessionFor(key: string): Promise<BrowserSession> {
  const existing = sessions.get(key);
  if (existing) return existing;
  const chrome = findChromium();
  if (!chrome)
    return Promise.reject(
      new Error(
        "No Chromium to run. Install Playwright's headless shell (`npx playwright install chromium-headless-shell`), or set LIVE_BROWSER_CHROME.",
      ),
    );
  const created = LiveBrowser.launch(chrome).then((browser) => {
    const session: BrowserSession = { browser, view: new LiveView(browser, findFfmpeg()) };
    running.add(session);
    void browser.exited.then(() => {
      running.delete(session);
      clearTimeout(session.closeTimer);
      void session.view.stop();
      if (sessions.get(key) === created) sessions.delete(key);
    });
    return session;
  });
  sessions.set(key, created);
  created.catch(() => sessions.delete(key));
  return created;
}

async function closeSession(key: string): Promise<boolean> {
  const entry = sessions.get(key);
  if (!entry) return false;
  sessions.delete(key);
  const session = await entry.catch(() => undefined);
  if (!session) return false;
  clearTimeout(session.closeTimer);
  await session.view.stop();
  await session.browser.close();
  return true;
}

/** The server's live streams; undefined on an Oppi server from before `liveStreams`. */
function liveStreams(env: ExecutionEnv | undefined): OppiLiveStreams | undefined {
  const host = oppiHost();
  return typeof host.liveStreams === "function" ? host.liveStreams(env) : undefined;
}

interface Action {
  /** For the model. */
  text: string;
  image?: { data: string; mimeType: string };
}

/**
 * Runs one browser action with the live view held open around it. The row names the stream in its
 * running details before the action starts, so the app shows the page while it loads.
 */
async function act(
  api: ToolExecutionApi,
  context: Context,
  run: (
    session: BrowserSession,
    live: LiveViewStart,
    streams: OppiLiveStreams | undefined,
  ) => Promise<Action>,
): Promise<ToolExecutionResult> {
  const key = String(api.conversationId);
  let session: BrowserSession;
  try {
    session = await sessionFor(key);
  } catch (error) {
    return { output: [{ type: "text", text: (error as Error).message }], isError: true };
  }
  clearTimeout(session.closeTimer);
  const streams = liveStreams(api.env);
  const live = await session.view.actionStarted(streams);
  const details: JsonValue | undefined =
    "name" in live ? { liveStream: { name: live.name, label: LABEL } } : undefined;
  try {
    if (details) await api.details(details, context);
    const action = await run(session, live, streams);
    const notes: string[] = [];
    // Say when it stops, or the model tells the user to watch a stream that has already ended.
    if ("name" in live && live.started)
      notes.push(
        `Live view: the user can watch this browser at oppi://stream/${live.name} while you work. It stops ${IDLE_STOP_MS / 1000} s after your last browser action, and when your turn ends.`,
      );
    if ("unavailable" in live) notes.push(`No live view: ${live.unavailable}.`);
    const text = [action.text, ...notes].join("\n");
    return {
      output: [
        { type: "text", text },
        ...(action.image
          ? [{ type: "image" as const, data: action.image.data, mimeType: action.image.mimeType }]
          : []),
      ],
      ...(details ? { details } : {}),
    };
  } catch (error) {
    return {
      output: [{ type: "text", text: (error as Error).message }],
      isError: true,
      ...(details ? { details } : {}),
    };
  } finally {
    session.view.actionEnded();
    session.closeTimer = setTimeout(() => void closeSession(key), CLOSE_AFTER_MS);
  }
}

function describe(state: PageState): string {
  const lines = [`${state.title || "(untitled)"} — ${state.url}`];
  for (const dialog of state.dialogs) lines.push(`The page opened a dialog: ${dialog}.`);
  return lines.join("\n");
}

/** A ref, or both pixel coordinates, from a tool's arguments. */
function targetOf(
  args: { ref?: string; x?: number; y?: number },
  optional: boolean,
): Target | undefined {
  if (args.ref) return { ref: args.ref };
  if (args.x !== undefined && args.y !== undefined) return { x: args.x, y: args.y };
  if (args.x !== undefined || args.y !== undefined) throw new Error("Give both x and y, or a ref.");
  if (optional) return undefined;
  throw new Error("Give a ref from the last snapshot, or x and y in screenshot pixels.");
}

const ref = opt(
  str({ description: "An element's ref from the last browser_snapshot, such as e12." }),
);
const x = opt(
  num({ description: `Horizontal position in screenshot pixels (0–${VIEWPORT.width - 1}).` }),
);
const y = opt(
  num({ description: `Vertical position in screenshot pixels (0–${VIEWPORT.height - 1}).` }),
);

const tools = [
  defineTool({
    name: "browser_navigate",
    description:
      "Open a web page in your private browser (no logins, cookies or history of the user's). The user can watch it live. Start here; then use browser_snapshot to read the page and get element refs.",
    parameters: obj({
      url: str({ description: "A full http:// or https:// address." }),
      watch: opt(
        bool({
          description:
            "The user asked to watch: wait up to 20 s for them to open the live view before loading the page.",
          default: false,
        }),
      ),
    }),
    callers: ["model"],
    executionMode: "sequential",
    execute: (args, api, context) =>
      act(api, context, async ({ browser, view }, live, streams) => {
        let watching = "";
        if (args.watch && "name" in live && streams) {
          const viewers = await view.waitForViewer(streams, WATCH_WAIT_MS);
          watching =
            viewers > 0
              ? "The user is watching."
              : "Nobody opened the live view within 20 s; went ahead.";
        }
        const state = await browser.navigate(args.url);
        return { text: [`Opened ${describe(state)}`, watching].filter(Boolean).join("\n") };
      }),
  }),
  defineTool({
    name: "browser_snapshot",
    description:
      "Read the open page as an accessibility tree: one line per element, with a ref such as [ref=e12] on each one you can click or type into. Refs change when the page does, so take a new snapshot after navigating.",
    parameters: obj({}),
    callers: ["model"],
    executionMode: "sequential",
    execute: (_args, api, context) =>
      act(api, context, async ({ browser }) => {
        const { state, text } = await browser.snapshot();
        return { text: `${describe(state)}\n\n${text || "(the page shows nothing)"}` };
      }),
  }),
  defineTool({
    name: "browser_click",
    description:
      "Click an element by its ref from the last snapshot, or a point by screenshot pixel coordinates.",
    parameters: obj({ ref, x, y }),
    callers: ["model"],
    executionMode: "sequential",
    execute: (args, api, context) =>
      act(api, context, async ({ browser }) => {
        const state = await browser.click(targetOf(args, false)!);
        return { text: `Clicked ${args.ref ?? `(${args.x}, ${args.y})`}. Now: ${describe(state)}` };
      }),
  }),
  defineTool({
    name: "browser_type",
    description:
      "Type text into a field: by ref (it replaces what the field holds), or wherever the focus is. submit presses Enter after.",
    parameters: obj({
      text: str({ description: "What to type." }),
      ref,
      x,
      y,
      submit: opt(bool({ description: "Press Enter after typing.", default: false })),
    }),
    callers: ["model"],
    executionMode: "sequential",
    execute: (args, api, context) =>
      act(api, context, async ({ browser }) => {
        const state = await browser.type(targetOf(args, true), args.text, args.submit === true);
        return {
          text: `Typed ${JSON.stringify(args.text)}${args.submit ? " and pressed Enter" : ""}. Now: ${describe(state)}`,
        };
      }),
  }),
  defineTool({
    name: "browser_press",
    description:
      "Press a key in the page: Enter, Tab, Escape, Backspace, Delete, Space, an arrow, Home, End, PageUp or PageDown.",
    parameters: obj({ key: oneOf(KEY_NAMES, { description: "The key." }) }),
    callers: ["model"],
    executionMode: "sequential",
    execute: (args, api, context) =>
      act(api, context, async ({ browser }) => {
        const state = await browser.press(args.key);
        return { text: `Pressed ${args.key}. Now: ${describe(state)}` };
      }),
  }),
  defineTool({
    name: "browser_scroll",
    description: "Scroll the page, or the element under a ref or point, by a number of pixels.",
    parameters: obj({
      direction: oneOf(["down", "up", "left", "right"], { description: "Which way." }),
      pixels: opt(
        num({
          description: "How far; the viewport is 800 pixels tall.",
          minimum: 1,
          maximum: 10_000,
          default: 600,
        }),
      ),
      ref,
      x,
      y,
    }),
    callers: ["model"],
    executionMode: "sequential",
    execute: (args, api, context) =>
      act(api, context, async ({ browser }) => {
        const state = await browser.scroll(
          args.direction,
          args.pixels ?? 600,
          targetOf(args, true),
        );
        return {
          text: `Scrolled ${args.direction} ${args.pixels ?? 600} pixels. Now: ${describe(state)}`,
        };
      }),
  }),
  defineTool({
    name: "browser_screenshot",
    description: `See the open page as a ${VIEWPORT.width}×${VIEWPORT.height} image. Its pixels are the x and y that browser_click takes; prefer refs from browser_snapshot when the element has one.`,
    parameters: obj({}),
    callers: ["model"],
    executionMode: "sequential",
    execute: (_args, api, context) =>
      act(api, context, async ({ browser }) => {
        const shot = await browser.screenshot();
        return {
          text: `Screenshot of ${describe(shot.state)}`,
          image: { data: shot.data, mimeType: shot.mimeType },
        };
      }),
  }),
  defineTool({
    name: "browser_close",
    description:
      "Close your browser when the task is done: its pages and profile are deleted. The next browser_navigate starts a fresh one.",
    parameters: obj({}),
    callers: ["model"],
    executionMode: "sequential",
    async execute(_args, api) {
      const closed = await closeSession(String(api.conversationId));
      return {
        output: [{ type: "text", text: closed ? "Closed the browser." : "No browser was open." }],
      };
    },
  }),
];

export const LiveBrowserExtension = defineExtension({
  name: "live-browser",
  runtimes: ["host"],
  tools,
  hooks: [
    // The model's final answer ends the turn: stop streaming now instead of 20 s later. The browser
    // stays for the next turn. Not `afterRun`: a selected `afterRun` hook holds every run open after
    // its answer, and Oppi then reports the session busy until the next one.
    hook(GenerationTask, {
      onYield(_answer, api) {
        const entry = sessions.get(String(api.conversationId));
        if (entry) void entry.then((session) => session.view.stop()).catch(() => {});
        return undefined;
      },
    }),
  ],
});

export default defineFacet((_host, self) => self.contribute(Extensions, LiveBrowserExtension));
