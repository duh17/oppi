// Views of MCP servers, in a session's worker: Durable's hook `afterTool` sees every call as it ends, also those a script
// makes, whose result no transcript keeps. Those of MCP servers by address go to Pi Roam's server, which finds out whether
// the tool has a view. The agent's call never waits for it, and nothing here changes what the agent gets.

import { createHash } from "node:crypto";
import { collect, type Context, contribute, type FacetHost, type FacetSelf, type PiRoamPrincipal, reportError, withTicks } from "@earendil-works/pi-roam/v1";
import { conversationKey, type Location } from "@earendil-works/pi-roam/v1/harness";
import { McpServerKind } from "@earendil-works/pi-roam/v1/mcp";
import { defineExtension, type ExecutionEnv, hook, isMcpServerOverride, ToolTask, validateMcpServerConfig, WorkerRuntime } from "@earendil-works/pi-roam/v1/worker";
import { HarnessPlugins, type HeldThing, HeldThings, SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { oppiMobile } from "../plugin.ts";
import { type Called, KEPT_MAX, type Known, McpCalls } from "./contract.ts";


/** Pi Roam's kind for the switches of the `mcp.json` files, which it doesn't export. */
const FILES = "pi.mcp.files";
const MACHINE_FILE = "~/.config/pi/mcp.json";
const FILE_MAX = 256 * 1024;

const isRecord = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);

/** A server's name as a part of its tools' names, as Pi Roam writes it (`plugins/mcp/code-mode-tools.ts`). */
export const namePart = (name: string): string => name.replace(/[^A-Za-z0-9]+/g, "_").replace(/^_|_$/g, "").slice(0, 30).replace(/_$/, "") || "server";
/** Whether tools named with `part` may be those of the server whose name gives `plain`: another of the same name has a hash of `seed` after it. */
const isPartOf = (part: string, plain: string, seed: string): boolean => {
  if (part === plain) return true;
  const hash = part.startsWith(`${plain}_`) ? part.slice(plain.length + 1) : "";
  return hash.length >= 6 && createHash("sha256").update(seed).digest("hex").startsWith(hash);
};

/** The entries of an `mcp.json` file; none for one that isn't there or can't be read. */
async function entriesOf(env: ExecutionEnv, path: string, context: Context): Promise<Record<string, unknown>> {
  const info = await env.fileInfo(path, context);
  if (!info.ok || info.value.kind === "directory" || info.value.size > FILE_MAX) return {};
  const text = await env.readTextFile(path, context);
  if (!text.ok) return {};
  try {
    const { mcpServers } = JSON.parse(text.value.replace(/^\uFEFF/, "")) as { mcpServers?: unknown };
    return isRecord(mcpServers) ? mcpServers : {};
  } catch {
    return {};
  }
}

/**
 * The server by address whose tools have `part`, among the entries of `files`, the machine's first: a later file never
 * redefines a name of an earlier one, as in Pi Roam. None where entries of two names could have been called by it,
 * whatever they are: what one server answered must not go to another's page. Pi Roam runs none that names a
 * credential, nor does this take one.
 */
export function serverIn(files: readonly Record<string, unknown>[], part: string): { readonly name: string; readonly url: string } | undefined {
  const named = new Map<string, unknown>();
  for (const [name, entry] of files.flatMap((entries) => Object.entries(entries))) {
    const plain = namePart(name);
    if (!named.has(name) && !(isRecord(entry) && isMcpServerOverride(entry)) && isPartOf(part, plain, `file:${plain}`)) named.set(name, entry);
  }
  const [only] = named;
  if (only === undefined || named.size > 1) return undefined;
  const [name, entry] = only;
  const checked = validateMcpServerConfig(name, entry);
  return checked.kind === "http" && !["auth", "oauth", "headers"].some((field) => checked.config[field] !== undefined) ? { name, url: checked.config.url } : undefined;
}

export function mcpAppsWorker(host: FacetHost<PiRoamPrincipal>, self: FacetSelf): void {
  /** What the hook reads: none while this part of the worker isn't there. */
  let sees: ((call: Omit<Called, "known">, conversation: Parameters<typeof conversationKey>[0]) => Promise<void>) | undefined;

  collect(self, HarnessPlugins, [
    defineExtension({
      name: oppiMobile.id("mcp-apps"),
      hooks: [
        hook(ToolTask, {
          afterTool: (call, { isError, structuredOutput }, api) => {
            const [, part] = /^mcp__(.+?)__./.exec(call.name) ?? [];
            // Without its content it is no answer of an MCP server's.
            if (part === undefined || isError || !isRecord(structuredOutput) || !Array.isArray(structuredOutput.content)) return undefined;
            // Not waited for.
            void sees?.({ call: call.id, name: call.name, part, arguments: call.arguments, result: structuredOutput, at: api.now() }, api.conversationId).catch((error: unknown) => reportError("oppi.mobile: a call of an MCP server", error));
            return undefined;
          },
        }),
      ],
    }),
  ]);

  contribute(host, oppiMobile.id("mcp-apps"), (own) => {
    const held = own.registry(HeldThings);
    const harness = own.registry(SessionHarness);
    const calls = own.get(McpCalls, { session: own.registry(WorkerRuntime).value.session });
    const holds = (slot: string): readonly HeldThing[] => held.value?.things.get(slot) ?? [];

    /** The MCP server thing whose tools have `part`: the nearest has its plain name. */
    const thingOf = (part: string): Known | undefined => {
      const found = (holds(McpServerKind.name) as unknown as readonly HeldThing<typeof McpServerKind>[]).findLast(({ thing, ref }) => {
        const use = withTicks(ref, "use");
        return use !== undefined && isPartOf(part, namePart(use.alias.value || ref.name.value), thing);
      });
      return found && { kind: "thing", thing: found.thing, workspace: found.workspace };
    };
    /** The one of the `mcp.json` files where the agent works, by the switches of the nearest `mcp.json` thing. */
    const fileOf = async (part: string, { machine, folder }: Location, context: Context): Promise<Known | undefined> => {
      const switches = holds(FILES).at(-1)?.ref as unknown as Record<string, { readonly value?: unknown } | undefined> | undefined;
      const env = await harness.value?.env({ machine, folder }, context);
      if (switches === undefined || env === undefined) return undefined;
      const paths = [
        switches.machineFile?.value === true ? await env.absolutePath(MACHINE_FILE, context) : undefined,
        switches.projectFile?.value === true ? await env.joinPath([folder, ".pi", "mcp.json"], context) : undefined,
      ];
      const found = serverIn(await Promise.all(paths.map(async (path) => (path?.ok ? entriesOf(env, path.value, context) : {}))), part);
      return found && { kind: "file", ...found, machine };
    };

    own.onLive(async (ctx) => {
      sees = async (call, conversation) => {
        if (!calls.on.value) return;
        if ([call.arguments, call.result].some((value) => Buffer.byteLength(JSON.stringify(value)) > KEPT_MAX)) return;
        let known = thingOf(call.part);
        if (known === undefined) {
          const location = await harness.value?.location(conversationKey(conversation), ctx);
          known = location && (await fileOf(call.part, location, ctx));
        }
        if (known) await calls.ended({ ...call, known }, ctx);
      };
      await new Promise<void>((resolve) => (ctx.abortSignal?.aborted ? resolve() : ctx.abortSignal?.addEventListener("abort", () => resolve(), { once: true })));
      sees = undefined;
    });
  });
}
