// What a person sees of their agents, and how they start one: the kind `oppi.agents.agents`, one of it in Global, whose
// page lists them. Data only. What a session's own agents may do is in `crew.ts`.

import { arr, bytes, EpochMs, method, nul, obj, oneOf, opt, SessionId, type Static, str, union, viewer, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ConversationKey, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { ModelId, ProviderId } from "@earendil-works/pi-roam/v1/providers";
import { messages } from "./messages.ts";
import { agentsPlugin } from "./plugin.ts";

/** The name of an agent's file without its ending: it stays when the agent is renamed. */
export const AgentId = str({ min: 1, max: 100, pattern: "^[a-z0-9][a-z0-9-]*$" });
export type AgentId = Static<typeof AgentId>;

/** What another agent gets when it starts this one: a session of its own, or a subagent in its own session. A person always gets a session. */
export const WhenAgentStarts = oneOf("session", "subagent");
export type WhenAgentStarts = Static<typeof WhenAgentStarts>;

/** An agent as its reader may see it. Every text is meant to be read as it is. */
export const Agent = obj({
  id: AgentId,
  name: str(),
  /** What it is for; "" while its file can't be read. */
  purpose: str(),
  whenAgentStarts: WhenAgentStarts,
  /** "Every project outside a closed one", "Orchard, Website", or without a project "~/orchard (none of your projects)". */
  worksIn: str(),
  /** The projects its reader may start it in now, by name; none for one that can't start. */
  projects: arr(obj({ workspace: WorkspaceId, name: str() })),
  mayStart: arr(obj({ id: AgentId, name: str() })),
  /** "Claude Opus 5.6"; the model's id where Global doesn't offer it. "" while its file can't be read. */
  model: str(),
  /** "Medium thinking". */
  thinking: str(),
  /** "Read files", "Run commands". */
  tools: arr(str()),
  /** What to know of `tools`, below them: with a shell or file writes they are rules it follows. Null: they hold, or there are none, as it gets every tool. */
  limits: union([str(), nul()]),
  /** What its file asks for and it doesn't get in Pi Roam: "browser", "MCP server mail". */
  without: arr(str()),
  /** Its role text, and where its file is; null for a reader who isn't Admin of Global. */
  instructions: union([str(), nul()]),
  file: union([str(), nul()]),
  /** The SHA-256 of the picture's bytes, which `picture` gives, in base64url; null: it has none. */
  picture: union([str(), nul()]),
  chatStyle: union([oneOf("chat", "full"), nul()]),
  /** Why it can't start, in whole sentences, also when only a project is missing; null: it can, in each of `projects`. */
  cant: union([str(), nul()]),
});
export type Agent = Static<typeof Agent>;

export const Agents = obj({
  agents: arr(Agent),
  /** Why there may be fewer than expected, such as a file that can't be read; for an Admin of Global, else null. */
  problem: union([str(), nul()]),
});
export type Agents = Static<typeof Agents>;

export const Picture = obj({ type: oneOf("image/webp", "image/png"), bytes: bytes() });
export type Picture = Static<typeof Picture>;

/**
 * `request`: chosen by the page once for each session it wants. Asked again with it, the same session comes back, so keep
 * it through refusals and lost connections until the session is there, but only for the same message: by then that session
 * may be at work.
 */
export const Start = obj({
  agent: AgentId,
  project: WorkspaceId,
  request: str({ min: 1, max: 100 }),
  /** What the person wrote, or its beginning, only to name the session: "Lead: Fix the stamps". */
  about: opt(str({ max: 2_000 })),
  /** What the person chose instead of the agent's own; one that isn't offered in the project is refused. */
  model: opt(obj({ provider: ProviderId, model: ModelId })),
  thinking: opt(ThinkingLevel),
});
export type Start = Static<typeof Start>;

/** `needsYou`: something it asked waits for an answer, also while it or a subagent goes on. */
export const WorkState = oneOf("working", "needsYou", "failed", "stopped", "done");
export type WorkState = Static<typeof WorkState>;

/** A session started with an agent, as its reader may see it. */
export const Work = obj({
  session: SessionId,
  /** "Lead: Fix the stamps". */
  name: str(),
  /** Whose picture it has; the list may no longer have that agent. */
  agent: AgentId,
  /** The name of the project it is in. */
  project: str(),
  state: WorkState,
  /** When something last happened there. */
  at: EpochMs,
  /** The session that started it, which is in the same answer; null: a person did, or its reader may not see it. */
  starter: union([SessionId, nul()]),
  /** What became of the report to its starter, where that isn't told; else null. */
  note: union([str(), nul()]),
  /** `agent` null: one started without a name of an agent. */
  subagents: arr(obj({ conversation: ConversationKey, name: str(), agent: union([AgentId, nul()]), state: WorkState })),
});
export type Work = Static<typeof Work>;

/** How a session ended that another agent started. `cutOff`: Pi Roam stopped in the middle; `gone`: it was put away. */
export const Outcome = oneOf("done", "failed", "stopped", "cutOff", "gone");
export type Outcome = Static<typeof Outcome>;
/** What a person sees of a report in the starter's chat. The app on the phone shows `name` and `note` of any plugin's entry. */
export type Report = { readonly session: SessionId; readonly name: string; readonly outcome: Outcome; readonly note: string };
/** Its message for the model names the session by its id, which only the model needs, to answer it. */
export const ReportEntry = agentsPlugin.entry<Report>("report");

export const AgentsView = agentsPlugin.view("agents");

/**
 * Empty: Roam 1.11.0 lists a kind without an interface with a field left undefined, and then fails to tell an open page of
 * the kinds that came when the plugin is switched on.
 */
export const Part = agentsPlugin.interface("part", { version: 1, ticks: {} });

export const AgentsKind = agentsPlugin.thing("agents", {
  implements: Part,
  version: 1,
  /** Changes when a file does. Roles and projects may change without it, so a page that opens asks anew. */
  state: { revision: str() },
  methods: {
    /** Those Pi Roam offers and the caller may start somewhere; for an Admin of Global all that Pi Roam offers. */
    list: method(obj({}), Agents),
    /** Who needs the caller, works or failed, and who was done in the last hour, in that order. A page that shows it asks again every few seconds. */
    working: method(obj({}), arr(Work)),
    picture: method(obj({ agent: AgentId }), Picture),
    /**
     * Makes the session as the caller, with the agent's role, model, thinking level and tools, and sends nothing: the first
     * message comes from Roam's `Composer`, by the `handOver` of its `send`. A refusal carries words for the caller.
     */
    start: method(Start, obj({ session: SessionId })),
  },
  ticks: {
    see: { label: messages.message("tickSee"), for: "people", gives: ["revision", "list", "working", "picture", "start"], atLeast: viewer },
    use: { label: messages.message("tickUse"), for: "agents", gives: [], atLeast: viewer },
  },
  seed: { name: "Agents", input: {} },
});
