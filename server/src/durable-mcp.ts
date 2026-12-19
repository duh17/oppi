/**
 * Pi's MCP servers for host server-durable sessions.
 *
 * Pi's built-in MCP extension is classic Pi code (`pi.registerTool`, exposure modes), which
 * a pi-durable registry cannot load. This module keeps Pi's config, connections, credentials,
 * naming, and result conversion, and only replaces the glue:
 *
 * - One pi-durable extension per server, `oppi.mcp/<sessionId>/<server>`, with the server's
 *   tools, rebuilt and reinstalled in place whenever its tool list changes, and one per session,
 *   `oppi.mcp/<sessionId>`, with `tool_search`, the resource tools, and the `mcp_servers`
 *   section. Conversations store extension and tool names, so a reinstall reaches the next
 *   request while running calls finish on old code.
 * - Exposure as in Pi (default `codemode`). Every tool but a `hidden` one is appended to the
 *   conversation's explicit tool list, so codemode scripts can call it. `direct` tools are
 *   offered to the model; `codemode` and `deferred` ones are pi-durable `deferred` tools, not
 *   offered until `tool_search` returns them in `control.addTools`, which pi-durable commits
 *   with the round. As Pi does, a `codemode` server turns codemode on (unless `mcp.json` sets
 *   `autoEnableCodemode: false`) and a `deferred` one turns `tool_search` on. A session with
 *   codemode offers none of them and has no `tool_search`: scripts find them with `api()` and
 *   call them (`durable-direct-tools.ts`).
 * - Each server's extension declares its codemode namespace (`mcp__<server>`), installed and
 *   selected at open, before the server has tools. While its first connection is still
 *   running, the namespace is `pending`, so the `codemode` section lists it as connecting and a
 *   script that calls one of its tools waits for it, a minute at most. Once the server connects
 *   or fails, the namespace stops being pending, so the section lists it plainly and a missing
 *   tool fails at once. Its one-line description is the owner's configured `description`; the
 *   server's own instructions are returned only by `describeNamespace()`.
 * - A tool reruns after a crash only when the server marks it read-only or idempotent.
 * - A server reached only through codemode connects at its first call, not at session start:
 *   `mcp-tool-cache.ts` keeps the last list it reported, and the session builds the server's
 *   tools, its namespace, and its resource tools from that, so the catalog and codemode's type
 *   declarations need no live connection. A server never connected with this config connects
 *   at attach (which fills the cache), as does one with a `direct` or `deferred` tool, which
 *   the model is offered or searches for. A connect that fails at first use fails that call.
 * - Sign-in stays in Oppi's MCP settings. Problems are reported once after startup, and a
 *   server whose stored credentials changed since it needed sign-in reconnects before the
 *   next prompt.
 *   A server that connects at first use reports its problem in the failed call instead.
 * - In a sandbox workspace, `sandbox` (from `sandboxMcpForWorkspace`) replaces config
 *   loading, transports, and the log, so the classic sandbox boundary applies unchanged.
 * - A server whose entry turns elicitation on (`oppi.elicitation`) may ask the person questions
 *   while its tool calls run (`durable-mcp-elicitation.ts`); any other server is never told it may.
 * - A tool with an `outputSchema` gives codemode scripts its `structuredContent`, not its text: a
 *   call resolves to that object, and a failure that carries `{ error: { code, message } }` resolves
 *   to it too, so a script can branch on the code. Other failures reject with their text.
 * - Host sessions also get the built-in `phone` server (`phone-tools.ts`) while a paired iPhone
 *   has phone tools on, under the same naming, exposure (`codemode`), Agent allow-list and tool
 *   policy as any server. A `phone` server in `mcp.json` takes its place. Its tools are script-only
 *   (`tool_search` never loads them for the model) and rerun after a crash only when read-only: a
 *   write never repeats, whatever else it is marked.
 */
import { join } from "node:path";
import type { Context } from "@earendil-works/chord/context";
import type { JsonValue } from "@earendil-works/chord/json";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { McpExposure, McpServerEntry, ToolDefinition } from "@earendil-works/pi-coding-agent";
import { num, obj, opt, str } from "@earendil-works/pi-schema";
import {
  AgentDoc,
  section,
  type Conversation,
  type Extension,
  type ToolNamespace,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { DURABLE_MCP_EXTENSION_PREFIX } from "./durable-mcp-extension.js";
import { createLogger } from "./logger.js";
import { recordMcpConnect } from "./mcp-connect-metrics.js";
import { McpToolCache, mcpToolCachePath, type McpServerSnapshot } from "./mcp-tool-cache.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import {
  searchCatalog,
  type DiscoveryNamespace,
  type DiscoveryTool,
} from "@earendil-works/pi-codemode/discovery";
import {
  loadPiMcpInternals,
  type McpOAuthCredentialStore,
  type McpServerConnection,
  type McpTool,
  type PiMcpInternals,
} from "./pi-mcp-internals.js";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import type { AgentMcpSelection, AgentMcpServerFact } from "./agent-definition.js";
import type { SandboxMcpOptions } from "./sandbox-mcp.js";
import {
  cachedPhoneToolNames,
  PHONE_CALL_TIMEOUT_MS,
  PHONE_TOOLS_SERVER,
  runAsPhoneCaller,
  type PhoneTools,
} from "./phone-tools.js";
import type { PhoneToolsCaller } from "./types.js";
import { elicitationOf } from "./mcp-config.js";
import {
  McpServerElicitation,
  withdrawStaleQuestions,
  type EndCall,
} from "./durable-mcp-elicitation.js";

const log = createLogger({ base: { component: "durable_mcp" } });

/** How long the first prompt waits for the servers whose tools it must declare; crash recovery waits the same. */
export const DURABLE_MCP_STARTUP_WAIT_MS = 10_000;
export const DURABLE_TOOL_SEARCH_NAME = "tool_search";

interface Server {
  entry: McpServerEntry;
  /** The built-in `phone` server, reached in process (`PhoneTools.sessionTransport`). */
  phone?: true;
  /** Its tools and codemode namespace; none when every configured exposure is `hidden`. */
  extension?: Extension;
  /** The `McpToolCache` key of this entry's config. */
  key: string;
  /** Only codemode reaches its tools, so a cached list serves them and the connect can wait. */
  cacheable: boolean;
  /**
   * What the server's tools, resource tools, and `mcp_servers` line are built from: the cached
   * list until a connection reports one, then that. A `cacheable` server that starts with one
   * connects at first use instead of at attach.
   */
  snapshot?: McpServerSnapshot;
  connection?: McpServerConnection;
  /**
   * Its namespace's tools may still arrive: the server has no cached list and is in its first
   * connect, which starts at attach. A script's call to one of them waits until the connect ends
   * and the namespace is installed without `pending`.
   */
  pending?: boolean;
  /** Settles when the first connection attempt connected or failed; not set for a lazy server. */
  ready?: Promise<void>;
  /** When the first connection attempt began; undefined before it. */
  connectStartedAt?: number;
  connectRecorded: boolean;
  /** The MCP tool names an Agent lets this server offer; undefined offers every one. */
  tools?: ReadonlySet<string>;
  /** Its questions, from attach on, when its entry turns elicitation on. */
  elicitation?: McpServerElicitation;
}

interface Registered {
  tool: ToolRegistration;
  exposure: McpExposure;
  /** Reached only by scripts: `tool_search` never loads it for the model (the `phone` server). */
  scriptOnly?: true;
  discovery: DiscoveryTool;
  namespace?: DiscoveryNamespace;
}

export interface DurableMcpOptions {
  sessionId: string;
  /**
   * The MCP root every server sees (`roots/list`), and the base the host project
   * `.pi/mcp.json` resolves from. Sandbox callers MUST pass the guest path, never the
   * host mount: a sandbox loads no project file, and its servers must not learn host paths.
   */
  cwd: string;
  agentDir: string;
  /** Host sessions only; a sandbox never loads the project's `mcp.json`. */
  projectTrusted: boolean;
  /** A sandbox workspace's servers, transports, and log; host Pi defaults when absent. */
  sandbox?: SandboxMcpOptions;
  /**
   * The servers this session may reach, by `mcp.json` name; undefined admits every configured
   * server. A server not admitted is dropped before it connects or declares a codemode
   * namespace, so a blocked server cannot appear in the MCP section or the codemode prompt.
   */
  servers?: readonly string[];
  /**
   * An Agent's per-server tool lists, keyed by `mcp.json` name (`compiled.mcp.tools`). A server
   * with a list registers only those tools, so the model, codemode scripts and `tool_search`
   * never see the rest, also before its tool list is known and the Agent's compile could name
   * them. A server with no entry, or `"all"`, offers every tool.
   */
  tools?: AgentMcpSelection;
  /**
   * Pi's effective `allowedToolNames` for this session (`effectiveAllowedTools`): the policy's
   * allow list, undefined when it names none. The empty list allows nothing, so no server opens.
   */
  allowed?: readonly string[];
  /** The policy's `excludeTools`, matched by name or `*` pattern as Pi matches them. */
  excluded?: readonly string[];
  /**
   * The Pi tools this session runs with: the Pi Tools setting, edited by a `+name` / `-name`
   * launch policy (`selectedPiTools`). They decide whether `tool_search` is on.
   */
  piTools: ReadonlySet<string>;
  providerToken: (provider: string) => Promise<string | undefined>;
  /** Last-known tool lists, shared by the sessions of this one scope: the host or one sandbox. */
  toolCache: McpToolCache;
  install: (extension: Extension) => void;
  uninstall: (extension: Extension) => void;
  metrics?: ServerTelemetry;
  /** Phone tools, for a host session; the `phone` server is offered while a phone has a record. */
  phone?: {
    tools: PhoneTools;
    /** Who is calling, read at each call; the call's model is added from its agent. */
    caller: () => Omit<PhoneToolsCaller, "model">;
  };
}

/**
 * The MCP facts a capability compile needs: which servers this launch would load, how each is
 * exposed, and the tool names its last-known list reports. One loader for both engines, so a
 * server is admitted (or excluded) by the same name on either side.
 */
export async function mcpServerFacts(input: {
  agentDir: string;
  cwd: string;
  projectTrusted: boolean;
  /** A sandbox's servers: its owner's picks, as that sandbox loads them. */
  sandbox?: SandboxMcpOptions;
  dataDir?: string;
  /** `host`, or one sandbox workspace: which cached tool lists this session may read. */
  toolScope?: string;
}): Promise<AgentMcpServerFact[]> {
  const internals = await loadPiMcpInternals();
  const loaded = input.sandbox
    ? // The sandbox loader reads only `ctx.cwd` of Pi's extension context.
      input.sandbox.loadConfig({ cwd: input.cwd } as never)
    : internals.loadMcpConfig({
        agentDir: input.agentDir,
        cwd: input.cwd,
        projectTrusted: input.projectTrusted,
      });
  const cache = input.dataDir
    ? new McpToolCache(mcpToolCachePath(input.dataDir), input.toolScope ?? "host")
    : undefined;
  const cached = cache?.load();
  const facts = loaded.servers.map((entry) => {
    const snapshot = cache && cached ? cached.get(cache.key(entry)) : undefined;
    return {
      name: entry.name,
      enabled: entry.config.enabled !== false,
      exposures: [exposureOf(entry), ...Object.values(entry.config.toolExposure ?? {})],
      tools: (snapshot?.tools ?? []).map((tool) => tool.name),
    };
  });
  // The built-in `phone` server, as a host session would load it.
  const phone =
    input.dataDir && !input.sandbox && !configuresPhone(internals, loaded.servers)
      ? cachedPhoneToolNames(input.dataDir)
      : undefined;
  if (phone)
    facts.push({
      name: PHONE_TOOLS_SERVER,
      enabled: true,
      exposures: [exposureOf(phoneEntry())],
      tools: phone,
    });
  return facts;
}

/** The user's own `mcp.json` names a `phone` server, which takes the built-in's place. */
function configuresPhone(internals: PiMcpInternals, entries: readonly McpServerEntry[]): boolean {
  return entries.some((entry) => internals.mcpNamespace(entry.name) === PHONE_TOOLS_SERVER);
}

/** The built-in `phone` server's entry; its transport is in process, so `command` never runs. */
function phoneEntry(): McpServerEntry {
  return {
    name: PHONE_TOOLS_SERVER,
    config: {
      command: "oppi-phone-tools",
      description: "Tools on the owner's iPhone, run in the Oppi app after the owner approves.",
      // Script-only, whatever the default: scripts get each tool's structured result and wait
      // in place for the owner's approval.
      exposure: "codemode",
      // Past the phone's own bound, so a call that waits for approval ends with its `timeout`.
      timeout: PHONE_CALL_TIMEOUT_MS / 1000 + 10,
    },
    source: "oppi:phone-tools",
    scope: "extension",
  };
}

function exposureOf(entry: McpServerEntry): McpExposure {
  return entry.config.exposure ?? "codemode";
}

/** Exposures the server's tools can have, known from its config before it connects. */
function configuredExposures(entry: McpServerEntry): Set<McpExposure> {
  return new Set([exposureOf(entry), ...Object.values(entry.config.toolExposure ?? {})]);
}

/** Codemode scripts, or `tool_search` without codemode, reach these tools; nothing offers them directly. */
function reachedOnlyByCodemode(entry: McpServerEntry): boolean {
  return [...configuredExposures(entry)].every(
    (exposure) => exposure === "codemode" || exposure === "hidden",
  );
}

function snapshotOf(connection: McpServerConnection): McpServerSnapshot {
  return {
    tools: connection.tools,
    hasResources: connection.hasResources,
    instructions: connection.instructions,
  };
}

/** `readOnly`: only a read-only tool reruns (the `phone` server's rule). */
function replayOf(definition: ToolDefinition, readOnly = false): "safe" | "unsafe" {
  const hints = definition.annotations;
  return hints?.readOnlyHint === true || (!readOnly && hints?.idempotentHint === true)
    ? "safe"
    : "unsafe";
}

/** A failure's `structuredContent`, which every MCP tool with an `outputSchema` may return. */
const MCP_ERROR_SCHEMA = {
  type: "object",
  properties: {
    error: {
      type: "object",
      properties: { code: { type: "string" }, message: { type: "string" } },
      required: ["code", "message"],
    },
  },
  required: ["error"],
} as const;

function isMcpError(value: unknown): boolean {
  if (typeof value !== "object" || value === null || !("error" in value)) return false;
  const error = (value as { error: unknown }).error;
  return (
    typeof error === "object" &&
    error !== null &&
    typeof (error as { code?: unknown }).code === "string" &&
    typeof (error as { message?: unknown }).message === "string"
  );
}

/**
 * What a script's call resolves to: the tool's `structuredContent`, or a failure's
 * `{ error: { code, message } }`. The output schema's definitions stay at the root, so its local
 * `#/$defs/…` references still resolve.
 */
function scriptSchemaOf(outputSchema: Record<string, unknown>): object {
  const { $defs, definitions, $schema: _schema, $id: _id, ...value } = outputSchema;
  return {
    ...($defs !== undefined ? { $defs } : {}),
    ...(definitions !== undefined ? { definitions } : {}),
    anyOf: [value, MCP_ERROR_SCHEMA],
  };
}

function firstLine(text: string): string {
  return text.split("\n", 1)[0] ?? "";
}

/**
 * A server's codemode namespace. Its description, shown in the `codemode` section, comes from
 * config only, so the section does not change when the server connects or sends instructions.
 */
function namespaceOf(
  internals: PiMcpInternals,
  entry: McpServerEntry,
  instructions: string | undefined,
  pending: boolean,
): ToolNamespace {
  const summary = firstLine(entry.config.description?.trim() ?? "").trim();
  return {
    name: internals.mcpNamespace(entry.name),
    description: summary || `Tools of the MCP server "${entry.name}".`,
    ...(instructions ? { instructions } : {}),
    ...(pending ? { pending: true } : {}),
  };
}

/**
 * Whether a conversation tool name is one of a server's: Pi names tools `mcp__<server>__<tool>`
 * with everything but `[A-Za-z0-9_]` replaced, and a name over 64 characters keeps its first 55
 * plus `_<8 hex>`, which hides the rest of the server's name.
 */
function namesToolOf(name: string, server: string): boolean {
  const prefix = `mcp__${server}__`.replace(/[^A-Za-z0-9_]/g, "_");
  if (name.startsWith(prefix)) return true;
  return (
    name.length === 64 && /_[0-9a-f]{8}$/.test(name) && name.slice(0, 55) === prefix.slice(0, 55)
  );
}

/** Starts a tool call its server may ask questions in; undefined when it may not. */
type OpenCall = (
  api: Parameters<ToolRegistration["execute"]>[1],
  context: Context,
) => EndCall | undefined;

/** Runs before a tool's own work; the resource tools use it to wait for the servers they reach. */
type BeforeExecute = (signal: AbortSignal | undefined) => Promise<void>;

/** Runs a tool's work in a scope of its own; the `phone` server's tools name their caller. */
type CallScope = <T>(
  api: Parameters<ToolRegistration["execute"]>[1],
  context: Context,
  run: () => Promise<T>,
) => Promise<T>;

interface DurableToolOptions {
  openCall?: OpenCall;
  beforeExecute?: BeforeExecute;
  /** The MCP tool's `outputSchema`: scripts get its `structuredContent`. */
  outputSchema?: Record<string, unknown>;
  scope?: CallScope;
  /** Rerun after a crash only when read-only. */
  replayReadOnly?: boolean;
}

/**
 * A classic Pi tool definition as a pi-durable tool. MCP definitions use only signal and
 * onUpdate. Only a `direct` tool is offered to the model before `tool_search` loads it.
 */
function durableTool(
  definition: ToolDefinition,
  exposure: McpExposure,
  { openCall, beforeExecute, outputSchema, scope, replayReadOnly }: DurableToolOptions = {},
): ToolRegistration {
  return {
    name: definition.name,
    description: definition.description,
    // MCP input schemas are JSON Schema; pi-durable validates them with pi-schema, through pi-ai.
    parameters: definition.parameters,
    ...(outputSchema ? { structuredOutputSchema: scriptSchemaOf(outputSchema) } : {}),
    replay: replayOf(definition, replayReadOnly),
    ...(exposure === "direct" ? {} : { deferred: true }),
    async execute(args, api, context) {
      await beforeExecute?.(context.abortSignal);
      // A question the server asks during the call shows until the call ends, Stop included.
      const end = openCall?.(api, context);
      try {
        const run = (): Promise<Awaited<ReturnType<ToolDefinition["execute"]>>> =>
          untilAborted(
            definition.execute(
              api.callId,
              args,
              context.abortSignal,
              (partial) => {
                const text = partial.content
                  .flatMap((block) => (block.type === "text" ? [block.text] : []))
                  .join("");
                if (text) api.output(`${text}\n`);
              },
              // Pi's MCP tool and resource definitions never read the extension context.
              undefined as never,
            ),
            context.abortSignal,
          );
        const result = await (scope ? scope(api, context, run) : run());
        const isError = (result as { isError?: boolean }).isError === true;
        // Pi's script value is the whole `CallToolResult`; a script reads its `structuredContent`.
        const structured = outputSchema
          ? (result as { structuredContent?: { structuredContent?: unknown } }).structuredContent
              ?.structuredContent
          : undefined;
        // A failure gives scripts only the error shape; anything else would break the schema.
        const value = structured !== undefined && (!isError || isMcpError(structured));
        const details = JSON.parse(JSON.stringify(result.details ?? null)) as JsonValue;
        // A failure's code (`phone_offline`) reaches clients, which show the call by it.
        const errorCode =
          isError && isMcpError(structured)
            ? (structured as { error: { code: string } }).error.code
            : undefined;
        return {
          output: result.content,
          details:
            errorCode !== undefined &&
            details &&
            typeof details === "object" &&
            !Array.isArray(details)
              ? { ...details, errorCode }
              : details,
          ...(value ? { structuredOutput: structured as JsonValue } : {}),
          ...(isError ? { isError } : {}),
        };
      } finally {
        await end?.();
      }
    },
  };
}

/**
 * Settle on abort. Pi passes the signal to the request but not to the connect before it, and a
 * server that connects at its first call can hang there for its whole timeout, so Stop would wait
 * it out. The connect goes on and serves the next call.
 */
function untilAborted<T>(work: Promise<T>, signal: AbortSignal | undefined): Promise<T> {
  if (!signal) return work;
  return new Promise<T>((resolve, reject) => {
    const onAbort = (): void => reject(signal.reason ?? new Error("aborted"));
    if (signal.aborted) onAbort();
    else signal.addEventListener("abort", onAbort, { once: true });
    void work.then(resolve, reject).finally(() => signal.removeEventListener("abort", onAbort));
  });
}

type ToolSearchArgs = { query: string; limit?: number };

/** What a published extension may use of its session while the session is open. */
interface LiveMcp {
  connectionOf(server: string): McpServerConnection | undefined;
  elicitationOf(server: string): McpServerElicitation | undefined;
  resourceConnections(): McpServerConnection[];
  /** Wait (bounded) for every server still in its first connect, so `resourceConnections` is complete. */
  waitForResources(signal?: AbortSignal): Promise<void>;
  /** `listed`: namespaces the request's `codemode` section already describes. */
  renderServersSection(listed: ReadonlySet<string>): string | undefined;
  searchTools(
    args: ToolSearchArgs,
    api: Parameters<ToolRegistration["execute"]>[1],
    context: Context,
  ): ReturnType<ToolRegistration["execute"]>;
}

/**
 * The only way the published extensions reach their session: their tools and section read it at
 * each call, and `DurableMcp.close()` empties it. Registry snapshots outlive an uninstall (a
 * running task invocation keeps the snapshot it was reserved with), so an extension that held the session
 * or a connection kept the whole stopped session alive; one that holds this cell keeps only its
 * tool definitions, and a call on it after close fails like a shut-down server.
 *
 * The closures an extension holds are made by the functions below, never in a `DurableMcp`
 * method: V8 gives all closures of one function call a shared context, so a closure made next to
 * one that uses `this` holds `this` as well.
 */
interface LiveCell {
  mcp?: LiveMcp;
}

function liveToolClient(
  live: LiveCell,
  server: string,
): { getClient: () => Promise<McpServerConnection>; readableResources: () => boolean } {
  return {
    getClient: async () => {
      const connection = live.mcp?.connectionOf(server);
      if (!connection) throw new Error(`MCP server "${server}" is shut down`);
      // A server left to connect at its first call connects here; a connected one answers at once.
      try {
        await connection.getClient();
      } catch (error) {
        // Pi's own text sends the user to `/mcp`, which Oppi sessions do not have.
        if (connection.state === "needs-auth")
          throw new Error(
            `MCP server "${server}" needs sign-in. Sign in from MCP Servers in Oppi's settings, then call it again.`,
            { cause: error },
          );
        throw error;
      }
      return connection;
    },
    readableResources: () =>
      live.mcp?.resourceConnections().some((connection) => connection.name === server) ?? false,
  };
}

function liveResourceServers(live: LiveCell): () => McpServerConnection[] {
  return () => live.mcp?.resourceConnections() ?? [];
}

function liveResourceWait(live: LiveCell): BeforeExecute {
  return (signal) => live.mcp?.waitForResources(signal) ?? Promise.resolve();
}

/** A `phone` tool's call names its caller: the session's names, and the model making the call. */
function phoneCallScope(caller: () => Omit<PhoneToolsCaller, "model">): CallScope {
  return async (api, context, run) => {
    // Read per call: after a model switch the call names the new model.
    const model = (await api.agent(context)).model;
    return runAsPhoneCaller(
      { ...caller(), ...(model ? { model: { provider: model.provider, id: model.modelId } } : {}) },
      run,
    );
  };
}

function liveCalls(live: LiveCell, server: string): OpenCall {
  return (api, context) => live.mcp?.elicitationOf(server)?.open(api, context);
}

/**
 * The `mcp_servers` section. A request that offers codemode lists every selected server's
 * namespace and description in the `codemode` section, so those servers are left out here.
 */
function liveServersSection(live: LiveCell): ReturnType<typeof section> {
  return section("mcp_servers", (input) => {
    const codemode = input.agent.tools.some((tool) => tool.name === CODEMODE_TOOL_NAME);
    const listed = new Set(
      codemode
        ? input.agent.extensions.flatMap((extension) => extension.namespace?.name ?? [])
        : [],
    );
    return live.mcp?.renderServersSection(listed);
  });
}

function liveToolSearch(live: LiveCell, internals: PiMcpInternals): ToolRegistration {
  const parameters = obj({
    query: str({ description: "Search query for deferred tools." }),
    limit: opt(
      num({
        description: `Maximum number of tools to return. Defaults to ${internals.DEFAULT_TOOL_SEARCH_LIMIT}.`,
      }),
    ),
  });
  return {
    name: DURABLE_TOOL_SEARCH_NAME,
    description: internals.TOOL_SEARCH_DESCRIPTION,
    parameters,
    // Loading the same tools again is harmless.
    replay: "safe",
    execute: (args, api, context: Context) => {
      const mcp = live.mcp;
      if (!mcp) throw new Error("MCP tool search is shut down with its session");
      return mcp.searchTools(args as ToolSearchArgs, api, context);
    },
  };
}

export class DurableMcp {
  readonly extensionName: string;
  private readonly live: LiveCell = {};
  private readonly servers: Server[];
  private readonly configErrors: string[];
  /** Tool names the conversation offers once it attaches: codemode and tool search as needed. */
  private readonly discoveryTools: string[];
  private conversation?: Conversation;
  private startup?: Promise<void>;
  private waitedForPromptServers = false;
  private offers: Promise<void> = Promise.resolve();
  /** The latest failed tool-list commit; cleared by the next commit that lands. */
  private offerError?: Error;
  /** Names from failed commits, offered again with the next commit. */
  private readonly unoffered = new Set<string>();
  private closed = false;
  private extension: Extension;
  /** Pi tool name to the `<server>\0<tool>` it was assigned to, so names stay unique and stable. */
  private readonly toolOwners = new Map<string, string>();
  private readonly serverTools = new Map<string, Map<string, Registered>>();
  private resourceTools: Registered[] = [];
  /** Stored tokens of servers waiting for a sign-in, as they were when the sign-in was needed. */
  private readonly tokensAtSignIn = new Map<McpServerConnection, string>();
  private readonly credentials: McpOAuthCredentialStore;
  private readonly serverLog: object;
  private readonly toolSearch: ToolRegistration | undefined;
  private readonly excluded: ((name: string) => boolean) | undefined;
  private readonly allowed: ((name: string) => boolean) | undefined;
  /** An allow list that is empty or names `mcp__` entries filters MCP tools like any other. */
  private readonly allowlistFiltersMcp: boolean;

  /** Undefined when no server is enabled, no config error needs reporting, or the policy allows no tools. */
  static async open(options: DurableMcpOptions): Promise<DurableMcp | undefined> {
    // An allow list that allows nothing (`noTools: "all"` included) leaves no tool to reach.
    if (options.allowed?.length === 0) return undefined;
    const internals = await loadPiMcpInternals();
    const loaded = options.sandbox
      ? // The sandbox loader reads only `ctx.cwd` of Pi's extension context.
        options.sandbox.loadConfig({ cwd: options.cwd } as never)
      : internals.loadMcpConfig({
          agentDir: options.agentDir,
          cwd: options.cwd,
          projectTrusted: options.projectTrusted,
        });
    const admitted = options.servers
      ? new Set(options.servers.map((name) => internals.mcpNamespace(name)))
      : undefined;
    const entries = loaded.servers.filter(
      (entry) =>
        entry.config.enabled !== false &&
        (admitted === undefined || admitted.has(internals.mcpNamespace(entry.name))),
    );
    // The built-in `phone` server: host sessions only, while a phone has a record.
    const phone =
      !options.sandbox &&
      options.phone?.tools.available() === true &&
      !configuresPhone(internals, loaded.servers) &&
      (admitted === undefined || admitted.has(PHONE_TOOLS_SERVER));
    if (phone) entries.push(phoneEntry());
    if (!entries.length && !loaded.errors.length) return undefined;
    const mcp = new DurableMcp(
      internals,
      options,
      entries,
      loaded.errors,
      loaded.autoEnableCodemode !== false,
    );
    for (const extension of mcp.selection) options.install(extension);
    return mcp;
  }

  private constructor(
    private readonly internals: PiMcpInternals,
    private readonly options: DurableMcpOptions,
    entries: McpServerEntry[],
    configErrors: string[],
    autoEnableCodemode: boolean,
  ) {
    this.extensionName = `${DURABLE_MCP_EXTENSION_PREFIX}${options.sessionId}`;
    this.live.mcp = {
      connectionOf: (server) => this.connectionOf(server),
      elicitationOf: (server) =>
        this.servers.find((candidate) => candidate.entry.name === server)?.elicitation,
      resourceConnections: () => this.resourceConnections(),
      waitForResources: (signal) =>
        this.waitFor(
          this.servers.filter((server) => server.pending),
          DURABLE_MCP_STARTUP_WAIT_MS,
          signal,
        ),
      renderServersSection: (listed) => this.renderServersSection(listed),
      searchTools: (args, api, context) => this.searchTools(args, api, context),
    };
    const cached = entries.some(reachedOnlyByCodemode)
      ? options.toolCache.load()
      : new Map<string, McpServerSnapshot>();
    this.servers = entries.map((entry) => {
      const key = options.toolCache.key(entry);
      const phone = entry.source === phoneEntry().source;
      // The phone's list is kept by `PhoneTools`, and its in-process connect is instant.
      const cacheable = !phone && reachedOnlyByCodemode(entry);
      const snapshot = cacheable ? cached.get(key) : undefined;
      // Matched by namespace, as `servers` is: `chrome-devtools` and `chrome_devtools` are one.
      const namespace = internals.mcpNamespace(entry.name);
      const selected = Object.entries(options.tools ?? {}).find(
        ([name]) => internals.mcpNamespace(name) === namespace,
      )?.[1];
      return {
        entry,
        ...(phone ? { phone: true as const } : {}),
        key,
        cacheable,
        connectRecorded: false,
        ...(snapshot ? { snapshot } : { pending: true }),
        ...(selected && selected !== "all" ? { tools: new Set(selected) } : {}),
      };
    });
    this.configErrors = configErrors;
    this.credentials = new internals.McpOAuthCredentialStore();
    this.serverLog = new internals.McpServerLog(
      options.sandbox?.logPath ?? join(options.agentDir, "mcp.log"),
    );
    const { allowed, excluded } = options;
    this.excluded = excluded?.length ? internals.createToolNameMatcher(excluded) : undefined;
    this.allowed = allowed ? internals.createToolNameMatcher(allowed) : undefined;
    this.allowlistFiltersMcp =
      allowed !== undefined && allowed.some((entry) => entry.startsWith("mcp__"));
    const exposures = new Set(
      this.servers.flatMap((server) => [...configuredExposures(server.entry)]),
    );
    // Pi's `ensureDiscoveryActive`: the tool the servers' exposure asks for is on, as is one the
    // Pi Tools setting (or the allow list) enables.
    const enabled = (name: string): boolean =>
      this.allowed ? this.allowed(name) : options.piTools.has(name);
    const codemodePermitted = this.permitted(CODEMODE_TOOL_NAME, "direct");
    const exposureCodemode = exposures.has("codemode") && autoEnableCodemode && codemodePermitted;
    // Tool search reaches every tool the model is not offered: `codemode` and `deferred` ones. A
    // session with codemode has none: its request offers no MCP tool, and a script finds tools
    // with `api()`.
    const codemode = exposureCodemode || (codemodePermitted && enabled(CODEMODE_TOOL_NAME));
    this.toolSearch =
      !codemode &&
      (exposures.has("deferred") || exposures.has("codemode")) &&
      this.permitted(DURABLE_TOOL_SEARCH_NAME, "direct")
        ? liveToolSearch(this.live, internals)
        : undefined;
    this.discoveryTools = [
      ...(exposureCodemode ? [CODEMODE_TOOL_NAME] : []),
      ...(this.toolSearch && (exposures.has("deferred") || enabled(DURABLE_TOOL_SEARCH_NAME))
        ? [DURABLE_TOOL_SEARCH_NAME]
        : []),
    ];
    this.extension = this.buildExtension();
    for (const server of this.servers)
      if ([...configuredExposures(server.entry)].some((exposure) => exposure !== "hidden"))
        server.extension = this.buildServerExtension(server);
    if (configErrors.length > 0) {
      recordMcpConnect(options.metrics, {
        sessionId: options.sessionId,
        startedAt: Date.now(),
        configError: true,
      });
    }
  }

  /** The extensions to select on the conversation: the session's, then each server's; the same names across reinstalls. */
  get selection(): Extension[] {
    return [
      this.extension,
      ...this.servers.flatMap((server) => (server.extension ? [server.extension] : [])),
    ];
  }

  /**
   * Offer codemode and tool search as the servers' exposure asks. A server with a cached tool
   * list gets its tools now and connects at its first call; each of the others starts connecting,
   * and its tools are appended to the conversation's tool list as it connects.
   */
  attach(conversation: Conversation): void {
    if (this.conversation) throw new Error("Durable MCP is already attached");
    this.conversation = conversation;
    this.offerTools(this.discoveryTools);
    const lazy = this.servers.filter((server) => server.snapshot);
    const readies: Promise<void>[] = [];
    const defaultTransport =
      this.options.sandbox?.createTransport ?? this.internals.createDefaultTransport;
    const phone = this.options.phone?.tools;
    const sessionId = this.options.sessionId;
    for (const server of this.servers) {
      const createTransport: typeof defaultTransport =
        server.phone && phone ? () => phone.sessionTransport(sessionId) : defaultTransport;
      const elicitation = elicitationOf(server.entry.config);
      const ask =
        elicitation !== "off"
          ? new McpServerElicitation({
              sessionId: this.options.sessionId,
              server: server.entry.name,
              timeoutMs: () => connection.timeoutMs,
              conversation,
              links: elicitation === "form-and-links",
            })
          : undefined;
      const connection = new this.internals.McpServerConnection({
        entry: server.entry,
        cwd: this.options.cwd,
        createTransport: ask
          ? (entry, cwd, authProvider) => ask.transport(createTransport(entry, cwd, authProvider))
          : createTransport,
        credentials: this.credentials,
        providerToken: this.options.providerToken,
        log: this.serverLog,
        onTools: (changed) => this.onTools(server, changed),
        onChange: (changed) => this.onConnectionChange(server, changed),
      });
      server.connection = connection;
      if (ask) server.elicitation = ask;
      if (server.snapshot) continue;
      server.ready = connection.getClient().then(
        () => undefined,
        () => undefined,
      );
      readies.push(server.ready);
    }
    // Each server without a cached list built its namespace pending at open, so a script that
    // names one of its tools waits instead of the first prompt waiting for the server. Its
    // resources are unknown until it connects, so the resource tools are registered now and
    // connect it when one of them is called. Cached servers' tools land here.
    this.registerTools(lazy);
    this.startup = Promise.all(readies).then(() => undefined);
    if (this.servers.some((server) => server.elicitation))
      withdrawStaleQuestions(conversation).catch((error: unknown) =>
        log.warn("durable_mcp.stale_questions_failed", {
          sessionId: this.options.sessionId,
          error: error instanceof Error ? error.message : String(error),
        }),
      );
  }

  /** Wait (bounded) until every server's first connection attempt settled, for crash recovery. */
  async waitForStartup(timeoutMs = DURABLE_MCP_STARTUP_WAIT_MS): Promise<void> {
    await this.waitFor(this.servers, timeoutMs);
  }

  /**
   * Startup problems for one report: config errors, servers needing sign-in, and failures.
   * Resolves after every first connection attempt settled.
   */
  async startupProblems(): Promise<string | undefined> {
    await this.startup;
    const lines = this.configErrors.map((error) => `config: ${error}`);
    for (const server of this.servers) {
      const connection = server.connection;
      if (connection?.state === "needs-auth") lines.push(`${server.entry.name}: needs sign-in`);
      else if (connection?.state === "failed")
        lines.push(
          `${server.entry.name}: failed: ${firstLine(connection.error ?? "unknown error")}`,
        );
    }
    if (!lines.length || this.closed) return undefined;
    return `MCP servers need attention:\n${lines.map((line) => `  ${line}`).join("\n")}\nSign in or fix them in Oppi's MCP settings.`;
  }

  /**
   * Before a prompt: surface a failed tool-list commit, reconnect servers whose credentials
   * were stored since they needed a sign-in, and on the first prompt wait (bounded) for the
   * servers whose tools the request must declare: those with `direct` tools, and those with a
   * tool the conversation already loaded (`tool_search` before a restart). Other connecting
   * servers do not hold up the prompt: a codemode script that calls one waits through the
   * server's pending namespace.
   */
  async beforePrompt(): Promise<void> {
    await this.reconnectSignedIn();
    await this.waitForPromptServers();
    // Connections that settled during the waits chained their tool-list commits; land them
    // before admission so this request offers the tools.
    await this.offers;
    if (this.offerError) {
      // Retry what failed: a transient store error must not fail every later prompt.
      this.offerTools([]);
      await this.offers;
    }
    if (this.offerError) throw this.offerError;
  }

  private async waitForPromptServers(): Promise<void> {
    const conversation = this.conversation;
    if (this.waitedForPromptServers || !conversation) return;
    this.waitedForPromptServers = true;
    // Codemode and tool search, as `attach` offered them.
    await this.offers;
    // Loaded deferred tools are in `modelTools` (`control.addTools`), direct ones are not.
    const loaded = await conversation.commit(async (tx) => {
      const modelTools = (await tx.doc(AgentDoc, conversation.id)).modelTools;
      return Array.isArray(modelTools) ? [...modelTools] : [...(modelTools?.add ?? [])];
    }, BACKGROUND_CONTEXT);
    const declared = this.servers.filter((server) => {
      if (configuredExposures(server.entry).has("direct")) return true;
      return loaded.some((name) => namesToolOf(name, server.entry.name));
    });
    await this.waitFor(declared, DURABLE_MCP_STARTUP_WAIT_MS);
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    this.live.mcp = undefined;
    for (const extension of this.selection) this.options.uninstall(extension);
    for (const server of this.servers) server.elicitation?.close();
    await Promise.allSettled(this.servers.map((server) => server.connection?.close()));
  }

  /**
   * Pi's tool policy (`AgentSession._isAllowedTool` and `_isActivatable`): exclusions and the
   * allow list match exact names or `*` patterns, and an allow list that names no `mcp__` entry
   * keeps the MCP tools codemode and tool search reach (not `direct` ones).
   */
  private permitted(name: string, exposure: McpExposure): boolean {
    if (this.excluded?.(name)) return false;
    if (!this.allowed || this.allowed(name)) return true;
    if (this.allowlistFiltersMcp || !this.internals.isMcpToolName(name)) return false;
    return exposure !== "direct";
  }

  private async waitFor(
    servers: readonly Server[],
    timeoutMs: number,
    signal?: AbortSignal,
  ): Promise<void> {
    const ready = servers.flatMap((server) => (server.ready ? [server.ready] : []));
    if (!ready.length || signal?.aborted) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let onAbort: (() => void) | undefined;
    await Promise.race([
      Promise.all(ready),
      new Promise<void>((resolve) => {
        if (Number.isFinite(timeoutMs)) timer = setTimeout(resolve, timeoutMs);
        onAbort = resolve;
        signal?.addEventListener("abort", onAbort, { once: true });
      }),
    ]);
    clearTimeout(timer);
    if (onAbort) signal?.removeEventListener("abort", onAbort);
  }

  private storedTokens(connection: McpServerConnection): string {
    const url = connection.oauthUrl;
    return url ? JSON.stringify(this.credentials.tokens(connection.name, url) ?? null) : "null";
  }

  /** The first attempt's duration and outcome, wherever it began: at attach or a first call. */
  private recordFirstConnect(server: Server, connection: McpServerConnection): void {
    const { state } = connection;
    if (server.connectRecorded) return;
    if (state === "connecting") server.connectStartedAt ??= Date.now();
    else if (
      server.connectStartedAt !== undefined &&
      (state === "connected" || state === "failed" || state === "needs-auth")
    ) {
      server.connectRecorded = true;
      recordMcpConnect(this.options.metrics, {
        sessionId: this.options.sessionId,
        startedAt: server.connectStartedAt,
        state,
      });
    }
  }

  private onConnectionChange(server: Server, connection: McpServerConnection): void {
    this.recordFirstConnect(server, connection);
    // A first connect that failed or needs a sign-in brings no tools: stop marking its
    // namespace pending, so a script calling one of them fails at once instead of waiting.
    if (connection.state === "failed" || connection.state === "needs-auth")
      this.settlePending(server);
    // Pi reports a connect after it holds the new client and before any call can use it.
    const elicitation = server.elicitation;
    if (elicitation && connection.state === "connected")
      void connection.getClient().then(
        (client) => elicitation.serve(client),
        () => undefined,
      );
    if (connection.state !== "needs-auth") this.tokensAtSignIn.delete(connection);
    else if (!this.tokensAtSignIn.has(connection))
      this.tokensAtSignIn.set(connection, this.storedTokens(connection));
    // The `mcp_servers` section renders server instructions once a server connects.
    this.publish();
  }

  private async reconnectSignedIn(): Promise<void> {
    const signedIn = [...this.tokensAtSignIn].filter(
      ([connection, tokens]) => this.storedTokens(connection) !== tokens,
    );
    for (const [connection] of signedIn) this.tokensAtSignIn.delete(connection);
    await Promise.allSettled(signedIn.map(([connection]) => connection.reconnect()));
  }

  /** A connection reported its tools: a new list rebuilds the server's tools, and a cacheable one is saved. */
  private onTools(server: Server, connection: McpServerConnection): void {
    const wasPending = server.pending === true;
    const snapshot = snapshotOf(connection);
    // A first connect after a cached list, or a refresh, that changed nothing leaves the tools as
    // built: rebuilding would reinstall the published extension mid-run for nothing.
    if (JSON.stringify(snapshot) === JSON.stringify(server.snapshot)) {
      // A second report before the first settle waits for the commit that offers its tools, so
      // settling now would wake a parked call without them.
      if (wasPending) void this.offers.then(() => this.settlePending(server));
      return;
    }
    server.snapshot = snapshot;
    if (server.cacheable) this.options.toolCache.save(server.key, snapshot);
    this.registerTools([server]);
    // A parked call resolves against the conversation's tool list, so the namespace keeps saying
    // pending until the server's new names are offered. Then settling wakes the call, which finds
    // both the tool and a namespace that no longer waits.
    if (wasPending) void this.offers.then(() => this.settlePending(server));
  }

  /** Its first connect ended: its namespace is no longer pending, so a missing tool fails at once. */
  private settlePending(server: Server): void {
    if (!server.pending) return;
    server.pending = false;
    // Rebuild as settled: the namespace without `pending`, and the names it now offers (a policy
    // may reach them only through codemode). A failed or resource-less server leaves the
    // resource tools' reach with it.
    this.registerTools([server]);
  }

  /** Build a server's extension from its namespace and tools, and install it in place. */
  private installServerExtension(server: Server): void {
    if (this.closed || !server.extension) return;
    server.extension = this.buildServerExtension(server);
    this.options.install(server.extension);
  }

  /** Build the servers' tools from their snapshots; publish and offer once for all of them. */
  private registerTools(servers: readonly Server[]): void {
    if (this.closed) return;
    for (const server of servers) {
      this.setTools(server);
      this.installServerExtension(server);
    }
    this.syncResourceTools();
    this.publish();
    this.offerTools(this.enabledToolNames());
  }

  private setTools({ entry, connection, snapshot, tools, elicitation, phone }: Server): void {
    if (!connection || !snapshot) return;
    const server = entry.name;
    const openCall = elicitation ? liveCalls(this.live, server) : undefined;
    const caller = this.options.phone?.caller;
    const scope = phone && caller ? phoneCallScope(caller) : undefined;
    const description = entry.config.description?.trim();
    const namespace = {
      name: this.internals.mcpNamespace(server),
      ...(description ? { description } : {}),
      ...(snapshot.instructions ? { instructions: snapshot.instructions } : {}),
    };
    const current = new Map<string, Registered>();
    // Like Pi: every tool whose name sanitizes to the same name gets the hash suffix, so which
    // one keeps the plain name does not depend on the order of the list.
    const plain = [...new Set(snapshot.tools.map((tool) => tool.name))].map((tool) =>
      this.internals.createMcpToolName(server, tool),
    );
    const assignName = (tool: McpTool): string => {
      const owner = `${server}\0${tool.name}`;
      const name = this.internals.createMcpToolName(server, tool.name, (candidate) => {
        const existing = this.toolOwners.get(candidate);
        return (
          (existing !== undefined && existing !== owner) ||
          current.has(candidate) ||
          plain.indexOf(candidate) !== plain.lastIndexOf(candidate)
        );
      });
      this.toolOwners.set(name, owner);
      return name;
    };
    for (const tool of snapshot.tools) {
      // A tool the Agent did not name is never registered: nothing can offer, load or call it.
      if (tools && !tools.has(tool.name)) continue;
      const name = assignName(tool);
      const exposure = this.internals.getMcpToolExposure(entry.config, tool.name);
      if (exposure === "hidden") continue;
      const definition = this.internals.createMcpToolDefinition({
        server,
        tool,
        name,
        exposure,
        namespace,
        timeoutMs: connection.timeoutMs,
        ...liveToolClient(this.live, server),
      });
      current.set(name, {
        tool: durableTool(definition, exposure, {
          ...(openCall ? { openCall } : {}),
          ...(tool.outputSchema ? { outputSchema: tool.outputSchema } : {}),
          ...(scope ? { scope, replayReadOnly: true } : {}),
        }),
        exposure,
        ...(phone ? { scriptOnly: true as const } : {}),
        discovery: {
          name: definition.name,
          description: definition.description,
          inputSchema: definition.parameters as DiscoveryTool["inputSchema"],
          namespace: namespace.name,
        },
        namespace,
      });
    }
    this.serverTools.set(server, current);
  }

  private connectionOf(server: string): McpServerConnection | undefined {
    return this.servers.find((candidate) => candidate.entry.name === server)?.connection;
  }

  /**
   * Servers the resource tools reach whose exposure is not `hidden`: those that reported
   * resources. A resource tool waits for the servers still connecting first (`waitForResources`),
   * so every server that settled has a snapshot and this is complete.
   */
  private resourceConnections(): McpServerConnection[] {
    return this.servers.flatMap((server) =>
      server.connection && server.snapshot?.hasResources && exposureOf(server.entry) !== "hidden"
        ? [server.connection]
        : [],
    );
  }

  /**
   * Resource tools take the widest exposure of the servers they reach: those with resources, and
   * those still connecting, which may have them; none without either.
   */
  private syncResourceTools(): void {
    const exposures = new Set(
      this.servers
        .filter(
          (server) =>
            server.connection &&
            exposureOf(server.entry) !== "hidden" &&
            (server.snapshot ? server.snapshot.hasResources : server.pending === true),
        )
        .map((server) => exposureOf(server.entry)),
    );
    const exposure = (["direct", "codemode", "deferred"] as const).find((candidate) =>
      exposures.has(candidate),
    );
    if (!exposure) {
      this.resourceTools = [];
      return;
    }
    if (this.resourceTools[0]?.exposure === exposure) return;
    this.resourceTools = this.internals
      .createMcpResourceToolDefinitions({ exposure, servers: liveResourceServers(this.live) })
      .map((definition) => ({
        tool: durableTool(definition, exposure, { beforeExecute: liveResourceWait(this.live) }),
        exposure,
        discovery: {
          name: definition.name,
          description: definition.description,
          inputSchema: definition.parameters as DiscoveryTool["inputSchema"],
        },
      }));
  }

  /** The server that offers `toolName`; undefined for tool search and the resource tools. */
  serverOf(toolName: string): string | undefined {
    for (const [server, tools] of this.serverTools) if (tools.has(toolName)) return server;
    return undefined;
  }

  private registered(): Registered[] {
    return [
      ...[...this.serverTools.values()].flatMap((tools) => [...tools.values()]),
      ...this.resourceTools,
    ];
  }

  private buildServerExtension(server: Server): Extension {
    return {
      name: `${this.extensionName}/${server.entry.name}`,
      namespace: namespaceOf(
        this.internals,
        server.entry,
        server.snapshot?.instructions,
        server.pending === true,
      ),
      tools: [...(this.serverTools.get(server.entry.name)?.values() ?? [])].map(
        (item) => item.tool,
      ),
    };
  }

  /** Every tool the policy permits: offered when `direct`, else callable by scripts and loadable. */
  private enabledToolNames(): string[] {
    return this.registered()
      .filter((item) => this.permitted(item.tool.name, item.exposure))
      .map((item) => item.tool.name);
  }

  /** The session's extension: `tool_search`, the resource tools, and the `mcp_servers` section. */
  private buildExtension(): Extension {
    return {
      name: this.extensionName,
      tools: [
        ...this.resourceTools.map((item) => item.tool),
        ...(this.toolSearch ? [this.toolSearch] : []),
      ],
      sections: [liveServersSection(this.live)],
    };
  }

  private renderServersSection(listed: ReadonlySet<string>): string | undefined {
    return this.internals.renderServersSection(
      this.servers
        .filter((server) => !listed.has(this.internals.mcpNamespace(server.entry.name)))
        .map((server) => ({
          entry: server.entry,
          ...(server.snapshot
            ? { connection: { instructions: server.snapshot.instructions } }
            : {}),
        })),
    );
  }

  private publish(): void {
    if (this.closed) return;
    this.extension = this.buildExtension();
    this.options.install(this.extension);
  }

  /**
   * Append names to the conversation's explicit tool list; from the next request on. Runs
   * from connection callbacks, so a failure is kept and fails the next prompt, which retries it
   * first, instead of letting the prompt run without the tools. The names that failed ride on
   * the next commit, and a commit that lands clears the error.
   */
  private offerTools(names: readonly string[]): void {
    const conversation = this.conversation;
    if (!conversation || (!names.length && !this.unoffered.size) || this.closed) return;
    this.offers = this.offers.then(async () => {
      if (this.closed) return;
      const offering = [...new Set([...this.unoffered, ...names])];
      try {
        await conversation.commit(async (tx) => {
          const agent = await tx.doc(AgentDoc, conversation.id);
          if (!Array.isArray(agent.tools)) return;
          for (const name of offering) if (!agent.tools.includes(name)) agent.tools.push(name);
        }, BACKGROUND_CONTEXT);
        this.unoffered.clear();
        this.offerError = undefined;
      } catch (error) {
        if (this.closed) return;
        for (const name of offering) this.unoffered.add(name);
        this.offerError = new Error(
          `Could not offer MCP tools to this session: ${error instanceof Error ? error.message : String(error)}`,
        );
        log.error("durable_mcp.offer_tools_failed", {
          sessionId: this.options.sessionId,
          error: this.offerError.message,
        });
      }
    });
  }

  private async searchTools(
    { query, limit }: ToolSearchArgs,
    api: Parameters<ToolRegistration["execute"]>[1],
    context: Context,
  ): ReturnType<ToolRegistration["execute"]> {
    if (query.trim() === "") throw new Error("query must not be empty");
    const max = limit ?? this.internals.DEFAULT_TOOL_SEARCH_LIMIT;
    if (!Number.isInteger(max) || max <= 0) throw new Error("limit must be a positive integer");
    await this.reconnectSignedIn();
    await this.waitFor(
      this.servers.filter((server) =>
        [...configuredExposures(server.entry)].some(
          (exposure) => exposure === "deferred" || exposure === "codemode",
        ),
      ),
      Number.POSITIVE_INFINITY,
      context.abortSignal,
    );
    const offered = new Set((await api.agent(context)).tools.map((tool) => tool.name));
    const candidates = this.registered().filter(
      (item) =>
        item.exposure !== "direct" &&
        !item.scriptOnly &&
        !offered.has(item.tool.name) &&
        this.permitted(item.tool.name, item.exposure),
    );
    const namespaces = new Map<string, DiscoveryNamespace>();
    for (const item of candidates) {
      if (item.namespace) namespaces.set(item.namespace.name, item.namespace);
    }
    const matches = searchCatalog(
      {
        tools: candidates.map((item) => item.discovery),
        namespaces: [...namespaces.values()],
      },
      query,
      max,
    );
    const loaded = matches.flatMap((match) => {
      const item = candidates.find((candidate) => candidate.tool.name === match.name);
      return item ? [item.tool] : [];
    });
    const text =
      loaded.length === 0
        ? "No matching tools found."
        : `Loaded ${loaded.length} tool${loaded.length === 1 ? "" : "s"}. They are available from your next call:\n${loaded
            .map((tool) => `- ${tool.name}: ${firstLine(tool.description.trim())}`)
            .join("\n")}`;
    return {
      output: [{ type: "text", text }],
      details: { loaded: loaded.map((tool) => tool.name) },
      ...(loaded.length ? { control: { addTools: loaded.map((tool) => tool.name) } } : {}),
    };
  }
}
