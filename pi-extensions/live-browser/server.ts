/**
 * live-browser: an example Oppi plugin for durable sessions. It adds no way to drive a browser:
 * the agent keeps the tools it has (the Chrome DevTools MCP, agent-browser, a code mode script
 * using either), and while it works in a watched browser, the owner watches that browser live
 * under the tool row doing the work. The rules for when, which tab, and which row are in
 * `controller.ts`; the browser side is observe-only (`cdp.ts`, `watch.ts`).
 *
 * It uses only Oppi's public extension API, so it is also the reference for streaming work an
 * extension watches rather than does:
 * - `ToolTask` hooks see every call start and end, a code mode script's nested calls included
 *   (`call.parent`).
 * - `oppiHost().sessionLiveStreams(api, context)` publishes FLV into a stream (`live-view.ts`) and
 *   names it on the row of whatever call runs (`showOnRunningCall`); an `afterTool` hook keeps it
 *   in that call's stored result.
 * - `browser_live_view` starts or stops it by hand, naming the stream in its own result.
 *
 * Host runtime only: it runs ffmpeg as the server's child and reaches the browsers on this Mac.
 */
import {
  defineExtension,
  definePlugin,
  defineTool,
  DurableSessionDoc,
  GenerationTask,
  hook,
  oppiHost,
  ToolTask,
  type Context,
  type ConversationId,
  type DocumentReader,
  type ExecutionEnv,
  type JsonValue,
  type OppiLiveStreams,
  type OppiSessionLiveStreams,
} from "oppi/v1";
import { obj, oneOf, opt, str } from "oppi/v1/schema";
import { agentBrowserSession, findAgentBrowser } from "./agent-browser.ts";
import { readConfig } from "./config.ts";
import { LABEL, LiveBrowserController } from "./controller.ts";
import { findFfmpeg } from "./live-view.ts";

/**
 * One controller per server process, shared by every load of this module (each plugin reload is
 * one), so a reload never leaves a second view streaming the same browser.
 */
const CONTROLLER = Symbol.for("oppi.live-browser.controller");
const controller = ((globalThis as { [CONTROLLER]?: LiveBrowserController })[CONTROLLER] ??=
  (() => {
    const created = new LiveBrowserController({
      config: () => readConfig(),
      ffmpeg: findFfmpeg(),
      agentBrowser: () => {
        const setting = readConfig().agentBrowser;
        if (setting === false) return undefined;
        return agentBrowserSession(typeof setting === "string" ? setting : findAgentBrowser());
      },
    });
    process.once("exit", () => created.view.kill());
    return created;
  })());

/**
 * The Oppi Session a hook's or tool's conversation belongs to: the controller's key. A
 * conversation id is unique only within its store, and every Session has a store of its own, so
 * most Sessions share one. Undefined until the server binds the conversation to a Session.
 */
async function sessionOf(
  api: DocumentReader & { readonly conversationId: ConversationId },
  context: Context,
): Promise<string | undefined> {
  return (await api.snapshot(DurableSessionDoc, api.conversationId, context))?.sessionId;
}

/** The server's live streams; undefined on an Oppi server from before `liveStreams`. */
function liveStreams(env: ExecutionEnv | undefined): OppiLiveStreams | undefined {
  const host = oppiHost();
  return typeof host.liveStreams === "function" ? host.liveStreams(env) : undefined;
}

/** The Session's live streams for a hook; undefined on an Oppi server from before them. */
async function sessionLiveStreams(
  ...args: Parameters<NonNullable<ReturnType<typeof oppiHost>["sessionLiveStreams"]>>
): Promise<OppiSessionLiveStreams | undefined> {
  const host = oppiHost();
  if (typeof host.sessionLiveStreams !== "function") return undefined;
  return host.sessionLiveStreams(...args).catch(() => undefined);
}

const liveView = defineTool({
  name: "browser_live_view",
  description:
    "Start or stop the user's live view of the browser you drive (the Chrome DevTools MCP's or agent-browser's). It starts by itself while you work in that browser and stops 20 s after you stop, so call this only when the user asks: start to show a tab before you act, stop to end it now.",
  parameters: obj({
    action: oneOf(["start", "stop"], { description: "start or stop the live view." }),
    tab: opt(
      str({
        description:
          "start only: the tab to show, by target id or by text of its address or title. Default: the tab you used last, else the tab in front.",
      }),
    ),
  }),
  callers: ["model"],
  executionMode: "sequential",
  async execute(args, api, context) {
    const session = await sessionOf(api, context);
    if (!session)
      return {
        output: [{ type: "text", text: "No live view: this chat is not an Oppi session." }],
        isError: true,
      };
    if (args.action === "stop") {
      const stopped = await controller.stopByHand(session);
      return {
        output: [
          {
            type: "text",
            text: `${stopped ? "Stopped the live view." : "The live view was not on."} It will not start by itself again until your turn ends.`,
          },
        ],
      };
    }
    const live = await controller.startByHand(session, liveStreams(api.env), args.tab);
    if ("unavailable" in live)
      return {
        output: [{ type: "text", text: `No live view: ${live.unavailable}.` }],
        isError: true,
      };
    const details: JsonValue = { liveStream: { name: live.name, label: LABEL } };
    await api.details(details, context);
    return {
      output: [
        {
          type: "text",
          text: `Live view on: the user watches ${live.tab} at oppi://stream/${live.name}. It follows the tab you work in and stays on until you stop it or your turn ends.`,
        },
      ],
      details,
    };
  },
});

export const LiveBrowserExtension = defineExtension({
  name: "live-browser",
  runtimes: ["host"],
  tools: [liveView],
  hooks: [
    hook(ToolTask, {
      async beforeTool(call, api, context) {
        const session = await sessionOf(api, context);
        if (!session) return undefined;
        // A model-issued call's row is where activity shows: find the Session's streams for it.
        const streams = call.parent ? undefined : await sessionLiveStreams(api, context);
        controller.callStarted(
          session,
          {
            id: call.id,
            name: call.name,
            arguments: call.arguments,
            ...(call.parent ? { parentCallId: call.parent.callId } : {}),
          },
          streams,
        );
        return undefined;
      },
      async afterTool(call, result, api, context) {
        const session = await sessionOf(api, context);
        if (!session) return undefined;
        const shown = controller.callEnded(session, {
          id: call.id,
          name: call.name,
          arguments: call.arguments,
          ...(call.parent ? { parentCallId: call.parent.callId } : {}),
        });
        if (!shown) return undefined;
        const own = result.details;
        const details = own !== null && typeof own === "object" && !Array.isArray(own) ? own : {};
        if ("liveStream" in details) return undefined;
        return {
          ...result,
          details: {
            ...details,
            liveStream: { name: shown.name, ...(shown.label ? { label: shown.label } : {}) },
          },
        };
      },
    }),
    // The final answer ends the turn: stop streaming now instead of 20 s later. Not `afterRun`: a
    // selected `afterRun` hook holds every run open after its answer.
    hook(GenerationTask, {
      async onYield(_answer, api, context) {
        const session = await sessionOf(api, context);
        if (session) controller.turnEnded(session);
        return undefined;
      },
    }),
  ],
});

export default definePlugin({ extension: LiveBrowserExtension });
