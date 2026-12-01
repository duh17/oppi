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
  GenerationTask,
  hook,
  oppiHost,
  ToolTask,
  type OppiSessionLiveStreams,
} from "oppi/v1";
import { readConfig } from "./config.ts";
import { LiveBlenderController } from "./controller.ts";
import { findFfmpeg } from "./live-view.ts";

/**
 * One controller per server process, shared by every load of this module (each plugin reload is
 * one), so a reload never leaves a second stream drawing the same Blender.
 */
const CONTROLLER = Symbol.for("oppi.live-blender.controller");
const controller = ((globalThis as { [CONTROLLER]?: LiveBlenderController })[CONTROLLER] ??=
  (() => {
    const created = new LiveBlenderController({ config: () => readConfig(), ffmpeg: findFfmpeg() });
    process.once("exit", () => created.view.kill());
    return created;
  })());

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
        if (!controller.isBlenderCall(call.name)) return undefined;
        controller.callStarted(
          String(api.conversationId),
          {
            id: call.id,
            name: call.name,
            ...(call.parent ? { parentCallId: call.parent.callId } : {}),
          },
          await sessionLiveStreams(api, context),
        );
        return undefined;
      },
      afterTool(call, result, api) {
        const outcome = controller.callEnded(String(api.conversationId), {
          id: call.id,
          name: call.name,
          ...(call.parent ? { parentCallId: call.parent.callId } : {}),
        });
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
      onYield(_answer, api) {
        controller.turnEnded(String(api.conversationId));
        return undefined;
      },
    }),
  ],
});

export default definePlugin({ extension: LiveBlenderExtension });
