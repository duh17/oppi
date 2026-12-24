// Between a session's worker and our server: which agents this session's own may start, and the starts themselves. What
// the worker says counts for nothing but the request; who asks, Roam says.

import { arr, method, nul, obj, opt, Server, Session, SessionId, type Static, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ModelChoice, ThinkingLevel, ToolsAllowlist } from "@earendil-works/pi-roam/v1/harness";
import { WhenAgentStarts } from "./contract.ts";
import { agentsPlugin } from "./plugin.ts";

export const Mate = obj({ name: str(), purpose: str(), whenAgentStarts: WhenAgentStarts });
export type Mate = Static<typeof Mate>;

/** `agent`: the one this session runs as; null: none of ours. `mates`: those it may start. */
export const Now = obj({ agent: union([str(), nul()]), mates: arr(Mate) });

/** For the session's own agents only. */
export const Crew = agentsPlugin.remote("crew", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: { now: Now },
  methods: {
    /** Starts an agent in a session of its own, once for each `request`. */
    start: method(obj({ agent: str({ min: 1 }), project: WorkspaceId, title: str({ min: 1, max: 100 }), task: str({ min: 1, max: 1_000_000 }), request: str({ min: 1, max: 100 }) }), obj({ session: SessionId })),
    /** What a subagent of that name gets, or a refusal. `model`: another than its own, when it may go there. */
    subagent: method(obj({ agent: str({ min: 1 }), model: opt(ModelChoice), thinking: opt(ThinkingLevel) }), obj({ role: str(), tools: ToolsAllowlist, model: ModelChoice })),
  },
});

/** For our server only: writes the role text into the main conversation, where it stays without this plugin. */
export const Role = agentsPlugin.remote("role", {
  version: 1,
  params: { session: SessionId },
  hostAddress: ({ session }) => Session({ session }),
  admission: obj({}),
  methods: { give: method(obj({ text: str() })) },
});
