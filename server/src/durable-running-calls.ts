import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import {
  createRegistry,
  type ConversationId,
  type Extension,
  type RegistryReader,
  type RegistrySnapshot,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";

/** One tool call running now: its `execute`, or a parked call's `cancel`. */
interface RunningCall {
  /** Stop told it to stop: its signal fired, or it is the cleanup of a call being aborted. */
  readonly stopping: () => boolean;
  readonly signal: AbortSignal | undefined;
  readonly abandon: () => void;
}

/**
 * The tool calls one store runs, so that a Stop past its deadline can end the ones that ignore
 * their abort (`SessionHost.abandonStoppedCalls`).
 *
 * pi-durable ends a call only when its `execute` settles, and a Stop waits for that:
 * `Conversation.abort` resolves once the conversation is idle. A plugin tool that never reads its
 * AbortSignal (one waiting on a child process, or on its own timer) held the Stop, the run and the
 * store until it chose to return. Every tool the store's Harness runs comes through `registry`,
 * which races the call against an abandonment. An abandoned call ends aborted, as one that honored
 * its signal would: what it returns later goes nowhere, and each `api` operation it makes then
 * rejects, because its invocation has ended (its `env` excepted).
 *
 * Its processes: a host call's environment is its own `NodeExecutionEnv` (the store builds one per
 * call), which knows the commands the call runs, so abandoning the call kills their process groups
 * (`cleanup`). Known limits: `cleanup` runs once, so a command the call starts after it lives on,
 * as does a process plugin code spawns itself (`child_process`), which belongs to no call this can
 * see; a sandbox call runs its commands in the conversation's VM env, which its background jobs
 * share, so that env is left alone; and a hook (`beforeTool`, `afterTool`) or the code a tool wrap
 * (`wrapTool`) runs around its base is no call, so Stop only stops waiting for it.
 */
export class RunningToolCalls {
  private readonly byConversation = new Map<ConversationId, Set<RunningCall>>();
  private readonly extensions = new WeakMap<Extension, Extension>();
  private readonly snapshots = new WeakMap<RegistrySnapshot, RegistrySnapshot>();

  /** `reader` with every tool's calls tracked here; a snapshot is rebuilt only when `reader`'s is. */
  registry(reader: RegistryReader): RegistryReader {
    return {
      snapshot: () => {
        const source = reader.snapshot();
        let tracked = this.snapshots.get(source);
        if (!tracked) {
          const registry = createRegistry();
          for (const extension of source.installed()) registry.install(this.extension(extension));
          tracked = registry.snapshot();
          this.snapshots.set(source, tracked);
        }
        return tracked;
      },
      subscribe: (listener) => reader.subscribe(listener),
    };
  }

  /**
   * Ends the calls running in conversations `ids` that Stop told to stop, now or, for a call whose
   * abort has not reached it yet, once it does. Returns how many it ended now.
   */
  abandon(ids: ReadonlySet<ConversationId>): number {
    let ended = 0;
    for (const id of ids)
      for (const call of this.byConversation.get(id) ?? []) {
        if (call.stopping()) {
          call.abandon();
          ended++;
        } else call.signal?.addEventListener("abort", call.abandon, { once: true });
      }
    return ended;
  }

  private extension(extension: Extension): Extension {
    if (!extension.tools?.length) return extension;
    let tracked = this.extensions.get(extension);
    if (!tracked) {
      tracked = { ...extension, tools: extension.tools.map((tool) => this.tool(tool)) };
      this.extensions.set(extension, tracked);
    }
    return tracked;
  }

  private tool(tool: ToolRegistration): ToolRegistration {
    const { cancel } = tool;
    return {
      ...tool,
      execute: (args, api, context) =>
        this.run(api.conversationId, api.env, context, false, () =>
          tool.execute(args, api, context),
        ),
      ...(cancel
        ? {
            cancel: (args, api, context) =>
              this.run(api.conversationId, api.env, context, true, () =>
                cancel.call(tool, args, api, context),
              ),
          }
        : {}),
    };
  }

  private async run<T>(
    conversationId: ConversationId,
    env: ExecutionEnv | undefined,
    context: Context,
    cleanup: boolean,
    start: () => Promise<T>,
  ): Promise<T> {
    const signal = context.abortSignal;
    let reject!: (reason: unknown) => void;
    const abandoned = new Promise<never>((_resolve, rejectAbandoned) => (reject = rejectAbandoned));
    const call: RunningCall = {
      stopping: () => cleanup || signal?.aborted === true,
      signal: cleanup ? undefined : signal,
      abandon: () => {
        reject(signal?.aborted ? signal.reason : new Error("Stop abandoned this tool's cleanup"));
        if (env instanceof NodeExecutionEnv) void env.cleanup(BACKGROUND_CONTEXT).catch(() => {});
      },
    };
    let calls = this.byConversation.get(conversationId);
    if (!calls) this.byConversation.set(conversationId, (calls = new Set()));
    calls.add(call);
    try {
      return await Promise.race([start(), abandoned]);
    } finally {
      call.signal?.removeEventListener("abort", call.abandon);
      calls.delete(call);
      if (calls.size === 0 && this.byConversation.get(conversationId) === calls)
        this.byConversation.delete(conversationId);
    }
  }
}
