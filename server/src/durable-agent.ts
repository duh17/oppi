import {
  type AgentChange,
  type Extension,
  type ModelRef,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME, namespacesOf } from "@earendil-works/pi-durable/codemode";
import { DURABLE_DIRECT_TOOL_NAMES } from "./pi-tool-names.js";

import type { AgentDefinition } from "./agent-definition.js";
import {
  agentPiTools,
  durablePluginNames,
  type CompiledAgentCapabilities,
} from "./agent-capabilities.js";
import type { LoadedPlugin } from "./plugin-host.js";
import { DURABLE_MCP_EXTENSION_PREFIX } from "./durable-mcp-extension.js";
import {
  applyPiToolModifiers,
  isPiToolModifier,
  PI_BUILTIN_TOOL_NAMES,
  PI_DEFAULT_TOOL_NAMES,
  piToolListError,
  type DurableBasePrompt,
} from "./pi-global-config.js";
import { piToolNameMatcher } from "./pi-mcp-internals.js";
import type { ThinkingLevel } from "./shared/thinking-levels.js";
import { LIVE_VOICE_EXTENSION } from "../plugins/live-voice/contract.js";
import type { BasePrompt } from "../plugins/project-context/contract.js";
import type { DurableToolPolicy, OppiAgentState } from "./durable-agent-doc.js";

/** A resolved agent: always an exact extension and tool selection. */
type DurableAgentChange = AgentChange & {
  readonly extensions: readonly Extension[];
  readonly tools: readonly ToolRegistration[];
};

/** A saved Agent pinned to the version a launch uses. */
export interface SavedAgent {
  id: string;
  version: number;
  definition: AgentDefinition;
}

/**
 * A durable session's `BasePromptDoc`: Pi's base prompt sections, then the `addendum` of
 * `APPEND_SYSTEM.md` and the Agent's `append` text. A `replace` Agent's text is the whole base
 * prompt (`preamble`), with no `APPEND_SYSTEM.md` or default Pi sections.
 */
function durableBasePrompt(
  base: DurableBasePrompt,
  instructions: AgentDefinition["instructions"] | undefined,
): BasePrompt {
  if (instructions?.mode === "replace") return { preamble: instructions.text };
  const addendum = [base.append, instructions?.mode === "append" ? instructions.text : undefined]
    .filter(Boolean)
    .join("\n\n");
  return addendum ? { ...base.sections, addendum } : { ...base.sections };
}

/**
 * A durable conversation's `instructions`: its runtime facts, the working directory. pi-durable
 * renders `instructions` after every extension's sections, so they close the prompt; the base
 * prompt, AGENTS files, Agent text, and Skills open it (`PROMPT_SECTIONS`).
 */
export function runtimeInstructions(cwd: string): string {
  return `Working directory: ${cwd}`;
}

/**
 * The tools Pi's `defaultTools` setting (the Pi Tools page) turns on and off: Pi's built-in tools
 * and the tools of its built-in `codemode` and `tool-search` extensions. Every other tool, an
 * extension's or an MCP server's, is on unless a tool policy says otherwise.
 */
const PI_TOOLS_SETTING_NAMES: ReadonlySet<string> = new Set([
  ...PI_BUILTIN_TOOL_NAMES,
  "codemode",
  "tool_search",
]);

/**
 * The tools Pi's `defaultTools` enables for a session whose settings are `settings`, as
 * `createAgentSession` reads it: plain names replace Pi's defaults, `+name` and `-name` edit them.
 */
export function piDefaultTools(settings: {
  getDefaultTools(): string[] | undefined;
}): ReadonlySet<string> {
  return new Set(settings.getDefaultTools() ?? PI_DEFAULT_TOOL_NAMES);
}

/**
 * `compiled` as a durable session runs it: an Agent with its own tool set that reaches a tool
 * only codemode scripts call while the request offers codemode (a switch's, a plugin's, an MCP
 * server's: every tool but `DURABLE_DIRECT_TOOL_NAMES`) gets codemode with it, as an Agent naming
 * a codemode MCP server does. Classic sessions offer those tools directly and keep the plan as
 * compiled.
 *
 * An Agent cannot exclude codemode itself: its own set only leaves it out, and that absence is
 * the `excluded` entry this drops. An explicit exclusion of codemode (a spawn's `excludeTools`)
 * is applied past this plan and wins: the session then has no codemode, so its tools stay direct.
 */
export function durableCapabilities(
  compiled: CompiledAgentCapabilities,
): CompiledAgentCapabilities {
  const scriptOnly =
    compiled.ask ||
    compiled.notify ||
    compiled.subagent ||
    compiled.plugins.length > 0 ||
    (compiled.mcp.servers?.length ?? 0) > 0;
  if (compiled.tools === undefined || !scriptOnly || compiled.discovery.includes("codemode"))
    return compiled;
  return {
    ...compiled,
    discovery: [...compiled.discovery, "codemode"],
    excluded: compiled.excluded.filter((name) => name !== CODEMODE_TOOL_NAME),
  };
}

/**
 * The Pi tools a durable session runs with: the Agent's own set when it states one (plus
 * `codemode` when an admitted MCP server is reached through it, so such a server stays reachable),
 * else `fallback` (the Pi Tools setting for a top-level session, or the parent's tools for a
 * child). `tool_search` is deliberately omitted from exposure additions: the search reaches every
 * tool a plugin defers, and an Agent that stated its tools reaches only what it named
 * (`durable-mcp.ts`, `discoveryTools`).
 */
export function sessionPiTools(
  compiled: CompiledAgentCapabilities | undefined,
  fallback: ReadonlySet<string>,
): ReadonlySet<string> {
  const own = agentPiTools(compiled);
  return own === undefined ? fallback : new Set(own);
}

/** Whether a name list matches a tool, by its name or its code-mode namespace's. */
type ToolNameMatcher = (name: string, namespace?: string) => boolean;

/**
 * Pi's matcher for one name list, built once per list: a policy is asked about every tool a
 * session offers, and Pi's matcher compiles a pattern per entry. An entry equal to a tool's
 * code-mode namespace (`subagent`, `background_job`, `mcp__github`) also matches that tool, so a
 * list naming a tool that became a namespace of per-action tools still names all of them.
 */
const toolNameMatchers = new WeakMap<readonly string[], ToolNameMatcher>();

function toolNameMatcher(entries: readonly string[]): ToolNameMatcher {
  let matcher = toolNameMatchers.get(entries);
  if (matcher === undefined) {
    const byName = piToolNameMatcher(entries);
    const named = new Set(entries);
    matcher = (name, namespace) =>
      byName(name) || (namespace !== undefined && named.has(namespace));
    toolNameMatchers.set(entries, matcher);
  }
  return matcher;
}

/** Each tool's code-mode namespace name, by tool name, for `toolAllowed`. */
export function toolNamespaces(extensions: readonly Extension[]): ReadonlyMap<string, string> {
  return new Map([...namespacesOf(extensions)].map(([tool, namespace]) => [tool, namespace.name]));
}

/**
 * Pi's effective `allowedToolNames` for a policy (`createAgentSession` in dist/core/sdk.js): the
 * allow list, `undefined` when the policy names none, or `[]` when nothing may be allowed. A list
 * of only `+name` / `-name` entries is no allow list at all: it edits the session's Pi tools, so
 * under `noTools: "all"` the result is that edited selection and otherwise it filters nothing. A
 * list Pi refuses (`piToolListError`) allows nothing, since a resumed session cannot report it.
 */
export function effectiveAllowedTools(
  policy: DurableToolPolicy | undefined,
): readonly string[] | undefined {
  const allowed = policy?.allowed;
  if (allowed === undefined) return policy?.noTools === "all" ? [] : undefined;
  if (piToolListError(allowed) !== undefined) return [];
  if (allowed.length > 0 && allowed.every(isPiToolModifier)) {
    return policy?.noTools === "all" ? applyPiToolModifiers([], allowed) : undefined;
  }
  return allowed;
}

/**
 * The Pi tools a policy leaves this session with (`createAgentSession`'s `selectedToolNames`): a
 * modifier-only list edits the selection (`+name` adds, `-name` removes), and `noTools` leaves
 * nothing to edit. Any other list names tools, so it answers `piTools` itself, unchanged.
 */
export function selectedPiTools(
  policy: DurableToolPolicy | undefined,
  piTools: ReadonlySet<string>,
): ReadonlySet<string> {
  const modifiers = policy?.allowed;
  if (!modifiers?.length || !modifiers.every(isPiToolModifier)) return piTools;
  return new Set(applyPiToolModifiers(policy?.noTools ? [] : [...piTools], modifiers));
}

/**
 * Pi's tool policy (`createAgentSession` in `pi-coding-agent` dist/core/sdk.js): the allow list
 * (`effectiveAllowedTools`) is the enabled set and overrides `noTools` and `defaultTools`;
 * otherwise `noTools: "all"` enables nothing, `"builtin"` drops only Pi's built-in tools, keeping
 * extension and MCP tools, and a tool the Pi Tools setting governs is on only when the session's
 * Pi tools (`piTools`, edited by a modifier-only list) name it. `excluded` always applies.
 *
 * Entries are matched as Pi matches them (`toolNameMatcher`): a name exactly, or a `*` pattern,
 * and also the tool's namespace (`namespaces`, from `toolNamespaces`).
 */
export function toolAllowed(
  policy: DurableToolPolicy | undefined,
  name: string,
  piTools: ReadonlySet<string>,
  namespaces?: ReadonlyMap<string, string>,
): boolean {
  const namespace = namespaces?.get(name);
  if (policy?.excluded?.length && toolNameMatcher(policy.excluded)(name, namespace)) return false;
  const allowed = effectiveAllowedTools(policy);
  if (allowed !== undefined) return toolNameMatcher(allowed)(name, namespace);
  // No allow list: the session's Pi tools are its selection, which a modifier-only list may have
  // edited. `builtin` drops the built-in ones unless that list names one back (`+read`).
  const selected = selectedPiTools(policy, piTools);
  const edited = selected !== piTools;
  if (policy?.noTools === "builtin" && PI_BUILTIN_TOOL_NAMES.has(name) && !edited) return false;
  return !PI_TOOLS_SETTING_NAMES.has(name) || selected.has(name);
}

/**
 * Whether a session of `runtime` may select the owner plugin `loaded`: it declares the runtime
 * (`runtimes`), or the session is a sandbox one that opted into it — by plugin name (an Agent's
 * own `plugins` selection) or by the classic extension ID a workspace lists in
 * `sandboxConfig.hostExtensions`. A plugin that does not declare `sandbox` acts on the host, past
 * the VM, so a sandbox gets it only by opt-in.
 */
export function pluginAllowedIn(
  loaded: LoadedPlugin,
  runtime: "host" | "sandbox",
  optedIn: readonly string[],
): boolean {
  if (loaded.runtimes.includes(runtime)) return true;
  return (
    runtime === "sandbox" &&
    (optedIn.includes(loaded.name) || loaded.extensionIds.some((id) => optedIn.includes(id)))
  );
}

/**
 * How `subagent spawn` narrows the tools a child gets: an intersection only, never a widening.
 * `parentTools` is what the spawning session's own agent offers.
 */
export type DurableToolNarrowing = {
  readonly parentTools: readonly string[];
  /** Only these tools. */
  readonly tools?: readonly string[];
  /** Never these tools. */
  readonly excludeTools?: readonly string[];
  /** Read and run commands only. */
  readonly readOnly?: boolean;
};

/** What `readOnly: true` leaves: Pi's `read` and `bash` (`bash` is not a sandbox). */
const READ_ONLY_TOOL_NAMES: ReadonlySet<string> = new Set(["read", "bash"]);

/** The tools a request that offers codemode offers directly; scripts reach every other one. */
const DIRECT_TOOLS: ReadonlySet<string> = new Set(DURABLE_DIRECT_TOOL_NAMES);

/**
 * The child's tools: those the parent has and the child's own policy allows, then the spawn's
 * ask. `tools` and `readOnly` name an exact set (together, only their intersection), so the
 * document's policy becomes that allow list. Every list matches as `toolAllowed` does, a
 * code-mode namespace (`subagent`, `mcp__github`) naming every tool in it, and a set with a tool
 * that is not a direct one brings `codemode` along when the parent has it, as the scripts that
 * call such a tool need it. `excludeTools` alone only adds exclusions: the
 * policy keeps its shape, so a tool the child gets later, such as an MCP or `notify` tool that
 * only exists at attach, is not dropped for being outside a list nobody asked for. Either way
 * every tool of the child's extensions absent from the parent is excluded by name, so the stored
 * policy also caps what an attach would add: a saved Agent's package tools, and Pi tools the Pi
 * Tools setting enables (`selectable`, before the setting filters them out of `tools`).
 */
function narrowTools(
  tools: readonly ToolRegistration[],
  selectable: readonly ToolRegistration[],
  policy: DurableToolPolicy | undefined,
  narrowing: DurableToolNarrowing,
  piTools: ReadonlySet<string>,
  namespaces: ReadonlyMap<string, string>,
): { tools: ToolRegistration[]; policy: DurableToolPolicy } {
  const offered = new Set(narrowing.parentTools);
  const asked = narrowing.tools === undefined ? undefined : toolNameMatcher(narrowing.tools);
  const named =
    asked === undefined
      ? undefined
      : new Set(
          selectable.map((tool) => tool.name).filter((name) => asked(name, namespaces.get(name))),
        );
  const wanted = narrowing.readOnly
    ? named
      ? new Set([...READ_ONLY_TOOL_NAMES].filter((name) => named.has(name)))
      : READ_ONLY_TOOL_NAMES
    : named;
  // A package extension the child starts with may offer tools the parent never had: the cap is
  // the parent's set, so store them as exclusions too and a later attach cannot bring them back.
  const unoffered = selectable.filter((tool) => !offered.has(tool.name)).map((tool) => tool.name);
  const excluded = [
    ...new Set([...(policy?.excluded ?? []), ...(narrowing.excludeTools ?? []), ...unoffered]),
  ];
  // The spawn's own exclusions are matched as Pi matches them, `*` patterns included.
  const isExcluded = toolNameMatcher(excluded);
  const available = (tool: ToolRegistration): boolean =>
    offered.has(tool.name) &&
    toolAllowed(policy, tool.name, piTools, namespaces) &&
    !isExcluded(tool.name, namespaces.get(tool.name));
  const kept = tools.filter(
    (tool) => available(tool) && (wanted === undefined || wanted.has(tool.name)),
  );
  const codemode = tools.find((tool) => tool.name === CODEMODE_TOOL_NAME);
  if (
    wanted !== undefined &&
    codemode !== undefined &&
    available(codemode) &&
    !kept.includes(codemode) &&
    kept.some((tool) => !DIRECT_TOOLS.has(tool.name))
  )
    kept.push(codemode);
  return {
    tools: kept,
    policy: wanted
      ? { allowed: kept.map((tool) => tool.name) }
      : { ...policy, ...(excluded.length ? { excluded } : {}) },
  };
}

/**
 * `instructions` with its `Working directory` line pointing at `cwd`: `runtimeInstructions(cwd)`
 * for a conversation in the current layout, and the same edit for one an attach has yet to lay
 * out again (`convergePromptLayout`), whose other text must survive until then.
 */
export function retargetInstructions(
  instructions: string | undefined,
  cwd: string,
): string | undefined {
  if (instructions === undefined) return undefined;
  const line = /^Working directory: .*$/m;
  return line.test(instructions)
    ? instructions.replace(line, runtimeInstructions(cwd))
    : instructions;
}

interface DurableAgentInput {
  /** The saved Agent to launch as; without one a child is a copy of `inherited`. */
  saved?: SavedAgent;
  /** Explicit choices; they override the saved Agent's. */
  model?: ModelRef;
  thinkingLevel?: ThinkingLevel;
  /** An explicit tool policy (a top-level launch's); overrides the saved Agent's. */
  policy?: DurableToolPolicy;
  /** The parent's document, for a child without a saved Agent. */
  inherited?: OppiAgentState;
  /** A `subagent spawn`'s narrow-only asks; their result is never wider than the parent's tools. */
  narrow?: DurableToolNarrowing;
  runtime: "host" | "sandbox";
  /**
   * The extensions to start from: the parent's for a child, Oppi's defaults (built-ins and every
   * owner plugin's extension of the runtime) for a top-level session. MCP extensions are
   * per session and are dropped; the session attaches its own.
   */
  base: readonly Extension[];
  /** Every loaded owner plugin. */
  loaded: readonly LoadedPlugin[];
  /** A sandbox workspace's `sandboxConfig.hostExtensions`: host-only plugins it opted into. */
  hostExtensionIds?: readonly string[];
  /**
   * Whether the saved Agent's own plugin selection also opts a sandbox into the host-only plugins
   * it names: an owner's launch does. A sandbox parent's `subagent spawn` does not, because the
   * sandbox's model picked the Agent; only `hostExtensionIds` admit them for its child.
   */
  agentOptsIn?: boolean;
  /** What the Agent may do here, from `compileAgentCapabilities`. */
  compiled?: CompiledAgentCapabilities;
  /** Whether the server enables the durable extension of this name (`isExtensionEnabled`). */
  enabled: (name: string) => boolean;
  /**
   * The tools of the Pi Tools setting this session gets (`piDefaultTools`): the setting for a
   * top-level session, the parent's tools for a child.
   */
  piTools: ReadonlySet<string>;
  /** pi-durable's `codemode`; an Agent that did not name it gets it only through a named server. */
  codemode: Extension;
  /** Oppi's extension that offers `subagent`; none while the owner removed it. */
  sessions: Extension | undefined;
  /**
   * Oppi's built-in feature plugins (`DurableHarness.featureBuiltIns`): a saved Agent selects only
   * those it names, and none of them reaches it from `base`.
   */
  features?: readonly LoadedPlugin[];
  /** The installed `ask`, which a saved Agent's `ask` switch selects. */
  ask?: Extension | undefined;
  /**
   * Whether the owner left the extension `name` on (`DurableHarness.isExtensionAllowed`): a saved
   * Agent's own choice needs only that, not the switch sessions without an Agent follow.
   */
  allowed?: (name: string) => boolean;
  spawn: boolean;
  /**
   * Oppi's extension that offers `notify` (none while its plugin fails to load), and whether this
   * conversation selects it. A disabled one leaves with the other disabled extensions.
   */
  notify: Extension | undefined;
  notifies: boolean;
  grant: boolean;
  /**
   * The working directory `instructions` name and the base prompt `BasePromptDoc` starts from;
   * unset keeps the base agent's (a child without an Agent copies its parent's).
   */
  instructions?: { cwd: string; base: DurableBasePrompt };
}

/**
 * The one mapping from a saved Agent (or none) to pi-durable's `AgentChange` plus the
 * conversation's `oppi.agent` document. A top-level launch commits it when it creates its
 * conversation; `subagent spawn` commits it with the child conversation.
 *
 * The Agent itself is already compiled (`compileAgentCapabilities`): this function selects the
 * extensions the plan names, applies its tool policy, and records what the conversation runs as.
 */
export function resolveDurableAgent(input: DurableAgentInput): {
  change: DurableAgentChange;
  doc: OppiAgentState;
  basePrompt?: BasePrompt;
} {
  const { saved, runtime, loaded, compiled } = input;
  const definition = saved?.definition;
  // A plugin is selected by its package name, but its extension carries its own name
  // (`digest-sources-v2` registers `digest-sources`): the base is matched by the extension's.
  const pluginExtensions = new Set(
    loaded.filter((entry) => entry.extension).map((entry) => entry.extension.name),
  );
  // A saved Agent picks its own built-in features, by plugin or extension name, and through its
  // three switches; `oppi.sessions` and `oppi.notify` join below under `spawn` and push.
  const features = input.features ?? [];
  const featureExtensions = new Set(features.map((plugin) => plugin.extension.name));
  const named = new Set(compiled?.plugins ?? []);
  const isNamed = (plugin: LoadedPlugin): boolean =>
    durablePluginNames(plugin).some((name) => named.has(name));
  const chosen: Extension[] = !saved
    ? []
    : [
        ...features
          .filter(
            (plugin) =>
              isNamed(plugin) &&
              plugin.extension.name !== input.ask?.name &&
              plugin.extension.name !== input.sessions?.name &&
              plugin.extension.name !== input.notify?.name,
          )
          .map((plugin) => plugin.extension),
        ...(compiled?.ask && input.ask ? [input.ask] : []),
      ];
  // Extensions declaring `selection: "named"` load only where a saved Agent names them; a child
  // without a saved Agent copying its parent drops them from both the copied base and stored doc.
  const namedOnlyExtensions = new Set(
    [...loaded, ...features]
      .filter((entry) => entry.selection === "named" && entry.extension)
      .map((entry) => entry.extension.name),
  );
  const namedOnlyPluginNames = new Set(
    loaded.filter((entry) => entry.selection === "named").map((entry) => entry.name),
  );
  const wantsSessions = !saved || compiled?.subagent === true;
  const wantsNotify = !saved || compiled?.notify === true;
  const kept = input.base.filter(
    (extension) =>
      !extension.name.startsWith(DURABLE_MCP_EXTENSION_PREFIX) &&
      extension.name !== input.sessions?.name &&
      extension.name !== input.notify?.name &&
      // A call belongs to the session it attached to; a child spawned during one has no voice.
      extension.name !== LIVE_VOICE_EXTENSION &&
      // A saved Agent picks its own plugins; a copy keeps the parent's except `selection: "named"`.
      !(saved && pluginExtensions.has(extension.name)) &&
      !(saved && featureExtensions.has(extension.name)) &&
      !(saved && extension.name === input.ask?.name) &&
      !(!saved && namedOnlyExtensions.has(extension.name)),
  );
  // An Agent with its own tool set gets codemode exactly when it names it or an admitted MCP
  // server is reached through it, even when the parent a child copies its base from dropped it;
  // one that follows the Pi Tools setting keeps the setting's.
  const hasCodemode = kept.some((extension) => extension.name === input.codemode.name);
  const base =
    compiled?.tools === undefined
      ? kept
      : !compiled.discovery.includes("codemode")
        ? kept.filter((extension) => extension.name !== input.codemode.name)
        : hasCodemode
          ? kept
          : [...kept, input.codemode];
  const namedPlugins = loaded.filter(isNamed);
  const optedIn = [
    ...(input.hostExtensionIds ?? []),
    ...(input.agentOptsIn && compiled
      ? [...compiled.plugins, ...namedPlugins.map((entry) => entry.name)]
      : []),
  ];
  // A saved Agent's owner plugins are the ones it names; a copy keeps the parent's.
  const selectedPlugins = !saved
    ? []
    : namedPlugins.filter((entry) => pluginAllowedIn(entry, runtime, optedIn));
  const packages = selectedPlugins.map((entry) => entry.extension);
  const agentChosen = new Set<Extension>([
    ...chosen,
    ...(saved && input.sessions && wantsSessions ? [input.sessions] : []),
    ...(saved && input.notify && wantsNotify ? [input.notify] : []),
  ]);
  // A disabled extension leaves every selection, a child's copy of its parent's included. A saved
  // Agent's own choice of a built-in that ships off needs only that the owner left it on.
  const extensions = [
    ...base,
    ...chosen,
    ...(input.spawn && input.sessions && wantsSessions ? [input.sessions] : []),
    ...(input.notifies && input.notify && wantsNotify ? [input.notify] : []),
    ...packages,
  ].filter((extension) =>
    agentChosen.has(extension)
      ? (input.allowed ?? input.enabled)(extension.name)
      : input.enabled(extension.name),
  );

  const policy: DurableToolPolicy | undefined =
    input.policy ??
    (compiled && saved ? compiledPolicy(compiled) : undefined) ??
    input.inherited?.tools;
  const namespaces = toolNamespaces(extensions);
  const resolved: ToolRegistration[] = extensions
    .flatMap((extension) => extension.tools ?? [])
    .filter((tool) => toolAllowed(policy, tool.name, input.piTools, namespaces));
  const narrowed = input.narrow
    ? narrowTools(
        resolved,
        extensions.flatMap((extension) => extension.tools ?? []),
        policy,
        input.narrow,
        input.piTools,
        namespaces,
      )
    : undefined;
  const tools: ToolRegistration[] = narrowed?.tools ?? resolved;
  const toolPolicy: DurableToolPolicy | undefined = narrowed?.policy ?? policy;

  const preset = definition?.sessionDefaults;
  const thinkingLevel = input.thinkingLevel ?? preset?.thinkingLevel;
  const change: DurableAgentChange = {
    ...(input.model ? { model: input.model } : {}),
    ...(thinkingLevel ? { thinkingLevel } : {}),
    extensions,
    tools,
    ...(input.instructions ? { instructions: runtimeInstructions(input.instructions.cwd) } : {}),
  };

  const inheritedDoc: Partial<OppiAgentState> = saved
    ? {}
    : (() => {
        const copy = structuredClone(input.inherited ?? {}) as Partial<OppiAgentState>;
        if (copy.extensions?.packages && namedOnlyPluginNames.size > 0) {
          copy.extensions = {
            ...copy.extensions,
            packages: copy.extensions.packages.filter((name) => !namedOnlyPluginNames.has(name)),
          };
        }
        if (copy.builtIns && namedOnlyExtensions.size > 0) {
          copy.builtIns = copy.builtIns.filter((name) => !namedOnlyExtensions.has(name));
        }
        return copy;
      })();

  const doc: OppiAgentState = saved
    ? {
        agent: {
          id: saved.id,
          version: saved.version,
          name: saved.definition.name,
          ...(saved.definition.icon ? { icon: saved.definition.icon } : {}),
          ...(saved.definition.description ? { description: saved.definition.description } : {}),
        },
        spawn: input.spawn,
        grant: input.grant,
        ...(compiled && (compiled.skills !== undefined || !compiled.contextFiles)
          ? {
              resources: {
                ...(compiled.skills !== undefined ? { skills: [...compiled.skills] } : {}),
                ...(compiled.contextFiles ? {} : { contextFiles: false }),
              },
            }
          : {}),
        ...(saved.definition.instructions?.mode === "replace"
          ? { replacePrompt: true as const }
          : {}),
        // Sticky: a sealed parent's child stays sealed whatever Agent it launches as.
        ...(compiled?.sessionHistory === false || input.inherited?.sessionHistory === false
          ? { sessionHistory: false }
          : compiled?.sessionHistory
            ? { sessionHistory: true }
            : {}),
        builtIns: [...agentChosen].map((extension) => extension.name),
        ...(compiled === undefined
          ? {}
          : {
              extensions: {
                // The packages this session actually selected: a host-only plugin a sandbox did
                // not opt into must not reach the document, or the next attach would load it.
                // By plugin name, as an attach matches them (`LoadedPlugin.name`).
                packages: selectedPlugins.map((entry) => entry.name),
                mcp: compiled.mcp.enabled,
                codemode: compiled.tools === undefined || compiled.discovery.includes("codemode"),
              },
            }),
        ...(toolPolicy ? { tools: toolPolicy } : {}),
      }
    : {
        // A copy of the parent, with its own delegation and without `selection: "named"` plugins.
        ...inheritedDoc,
        spawn: input.spawn,
        grant: input.grant,
        ...(toolPolicy ? { tools: toolPolicy } : {}),
      };
  return {
    change,
    doc,
    ...(input.instructions
      ? { basePrompt: durableBasePrompt(input.instructions.base, definition?.instructions) }
      : {}),
  };
}

/** The tool policy a compiled plan asks for: exclusions only, so the Pi Tools setting stays in force. */
function compiledPolicy(compiled: CompiledAgentCapabilities): DurableToolPolicy | undefined {
  return compiled.excluded.length ? { excluded: [...compiled.excluded] } : undefined;
}
