/**
 * live-blender: an example Oppi plugin for durable sessions. While an agent drives Blender
 * through the Blender MCP, the owner watches Blender's 3D viewport live under the agent's tool
 * rows. It adds no tools: the agent keeps the Blender MCP and code mode scripts that call it.
 *
 * Blender draws its own frames (`viewport.py`, run through the add-on's socket, `blender.ts`), so
 * it needs no Screen Recording permission; they reach ffmpeg through a loopback listener with a
 * per-stream token (`frames.ts`), and ffmpeg's FLV goes into a live stream (`live-view.ts`). When
 * it streams and which row shows it: `controller.ts`.
 *
 * It uses only Oppi's public extension API:
 * - `ToolTask` hooks see every call start and end, a code mode script's nested calls included
 *   (`call.parent`).
 * - `oppiHost().sessionLiveStreams(api, context)` publishes FLV into a stream and names it on the
 *   running call's row (`showOnRunningCall`); an `afterTool` hook keeps it in that call's result.
 * - A `GenerationTask` `onYield` hook stops it at the turn's final answer.
 *
 * Host runtime only: it runs ffmpeg as the server's child and reaches Blender on this Mac.
 */
import {
  defineExtension,
  definePlugin,
  DurableSessionDoc,
  GenerationTask,
  hook,
  oppiHost,
  ToolTask,
  type Context,
  type ConversationId,
  type DocumentReader,
  type OppiSessionLiveStreams,
} from "oppi/v1";
import { readConfig } from "./config.ts";
import { LiveBlenders } from "./controller.ts";
import { findFfmpeg } from "./live-view.ts";

/**
 * One set of Blenders per server process, shared by every load of this module (each plugin reload
 * is one), so a reload never leaves a second stream drawing the same Blender.
 */
const BLENDERS = Symbol.for("oppi.live-blender.blenders");
const blenders = ((globalThis as { [BLENDERS]?: LiveBlenders })[BLENDERS] ??= (() => {
  const created = new LiveBlenders({ config: () => readConfig(), ffmpeg: findFfmpeg() });
  process.once("exit", () => created.kill());
  return created;
})());

/**
 * The Oppi Session a hook's conversation belongs to: the key to its Blender. A conversation id is
 * unique only within its store, and every Session has a store of its own, so most Sessions share
 * one. Undefined until the server binds the conversation to a Session.
 */
async function sessionOf(
  api: DocumentReader & { readonly conversationId: ConversationId },
  context: Context,
): Promise<string | undefined> {
  return (await api.snapshot(DurableSessionDoc, api.conversationId, context))?.sessionId;
}

/** The Session's live streams for a hook; undefined on an Oppi server from before them. */
async function sessionLiveStreams(
  ...args: Parameters<NonNullable<ReturnType<typeof oppiHost>["sessionLiveStreams"]>>
): Promise<OppiSessionLiveStreams | undefined> {
  const host = oppiHost();
  if (typeof host.sessionLiveStreams !== "function") return undefined;
  return host.sessionLiveStreams(...args).catch(() => undefined);
}

export const LiveBlenderExtension = defineExtension({
  name: "live-blender",
  runtimes: ["host"],
  hooks: [
    hook(ToolTask, {
      async beforeTool(call, api, context) {
        // Only a Blender call needs the Session's streams; every other call passes at once.
        if (!blenders.isBlenderCall(call.name)) return undefined;
        const session = await sessionOf(api, context);
        if (!session) return undefined;
        blenders.callStarted(
          session,
          {
            id: call.id,
            name: call.name,
            ...(call.parent ? { parentCallId: call.parent.callId } : {}),
          },
          await sessionLiveStreams(api, context),
        );
        return undefined;
      },
      async afterTool(call, result, api, context) {
        const session = await sessionOf(api, context);
        if (!session) return undefined;
        const outcome = blenders.callEnded(
          session,
          {
            id: call.id,
            name: call.name,
            ...(call.parent ? { parentCallId: call.parent.callId } : {}),
          },
          result.structuredOutput,
        );
        if (!outcome) return undefined;
        const own = result.details;
        const details = own !== null && typeof own === "object" && !Array.isArray(own) ? own : {};
        if (outcome.liveStream)
          return "liveStream" in details
            ? undefined
            : { ...result, details: { ...details, liveStream: { ...outcome.liveStream } } };
        // Why the owner sees no stream, where `oppi session inspect` shows the call.
        return {
          ...result,
          details: { ...details, liveBlender: { unavailable: outcome.unavailable ?? "" } },
        };
      },
    }),
    // The final answer ends the turn: stop streaming now instead of at the idle stop. Not
    // `afterRun`: a selected `afterRun` hook holds every run open after its answer.
    hook(GenerationTask, {
      async onYield(_answer, api, context) {
        const session = await sessionOf(api, context);
        if (session) blenders.turnEnded(session);
        return undefined;
      },
    }),
  ],
});

export default definePlugin({ extension: LiveBlenderExtension });
