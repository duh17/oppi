// The `oppi.agent` document: what a durable conversation was launched as. Free of Node and
// server-only imports, so the device runtime bundle can read it beside the server.
import { defineDoc } from "@earendil-works/pi-durable";

import type { AgentDefinition } from "./agent-definition.js";
import type { Session } from "./types.js";

export type DurableToolPolicy = NonNullable<NonNullable<Session["launch"]>["tools"]>;

/** The Skills and context an Agent selected, as its conversation stores them. */
export type DurableAgentResources = {
  /** Skill names, the folder of each `SKILL.md`; unset means Pi discovery. */
  skills?: string[];
  /** False turns AGENTS.md and the workspace prompt off. */
  contextFiles?: boolean;
};

/**
 * What a conversation was launched as, read when it attaches instead of the saved Agent:
 * after launch nothing reads the definition again, so editing an Agent changes later launches,
 * not running sessions. A child starts with a copy of its parent's and keeps it for life.
 */
export type OppiAgentState = {
  /** The saved Agent, as it was at launch; for the session row's name and icon. */
  agent?: {
    id: string;
    version: number;
    name: string;
    icon?: NonNullable<AgentDefinition["icon"]>;
    description?: string;
  };
  /** May use `subagent spawn`: a top-level session, or a child granted `allowNestedDelegation`. */
  spawn: boolean;
  /** Holds the `allowNestedDelegation` grant; it passes down to every child. */
  grant: boolean;
  /** Selected AGENTS files and Skills for the project-context sections. */
  resources?: DurableAgentResources;
  /**
   * True when the Agent's instructions replace the base prompt, so Oppi's appends stand in for
   * Pi's discovered `APPEND_SYSTEM.md`. AGENTS.md is `resources.contextFiles`, never this.
   */
  replacePrompt?: true;
  /**
   * False when the Agent turns off `history://` and `agent://` reads; true when it turned them on,
   * which is what lets the prompt name them. Unset (a session without an Agent) reads but is not
   * told.
   */
  sessionHistory?: boolean;
  /**
   * The plugins this Agent selected by name, whether it reaches MCP at all, and whether it is
   * offered codemode (an Agent that never named it gets it only through an admitted server).
   */
  extensions?: { packages: string[]; mcp: boolean; codemode: boolean };
  /**
   * The built-in feature extensions a saved Agent chose, by extension name: the ones it names in
   * `plugins` and those its `ask`, `subagent` and `notify` switches turn on. Each attach selects
   * exactly these of the feature built-ins, whatever the server's switches for sessions without
   * an Agent say; `oppi.sessions` still needs `spawn`, and `oppi.notify` push. Unset (a session
   * without a saved Agent, or one launched before Agents chose built-ins) follows those switches.
   */
  builtIns?: string[];
  /** The tool policy, also applied to tools added when the session attaches again. */
  tools?: DurableToolPolicy;
};

export const OppiAgentDoc = defineDoc<OppiAgentState>({
  kind: "oppi.agent",
  version: 1,
  scope: "conversation",
  history: "latest",
  // A fork is launched as what its source was.
  fork: "current",
  initial: () => ({ spawn: true, grant: false }),
  // Written at launch and on an Agent change.
  checkpointWhen: () => false,
});
