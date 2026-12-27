// Between a session's worker and Pi Roam's server: each call of an MCP server's tool as it ends, for the views some have
// (`docs/reference.md`, "Views of MCP servers"). Both load this file, so it holds data only.

import { bool, int, lit, map, method, nul, obj, Server, SessionId, type Static, str, ThingId, union, unknown, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MachineId } from "@earendil-works/pi-roam/v1/environments";
import { oppiMobile } from "../plugin.ts";

/** The longest a call's arguments and its result may be, each as JSON. A larger one has no view. */
export const KEPT_MAX = 1024 * 1024;

/** How Pi Roam knows a server: an MCP server thing, or an entry of an `mcp.json` file on the computer the agent works on. */
export const Known = union([
  obj({ kind: lit("thing"), thing: ThingId, workspace: WorkspaceId }),
  obj({ kind: lit("file"), name: str({ min: 1, max: 200 }), url: str({ min: 1, max: 2048 }), machine: MachineId }),
]);
export type Known = Static<typeof Known>;

export const Called = obj({
  /** The call's id in the transcript; a script's call has `<the script's>/c<n>`. */
  call: str({ min: 1, max: 300 }),
  /** The tool as agents call it, `mcp__<part>__<tool>`, and that part. */
  name: str({ min: 1, max: 300 }),
  part: str({ min: 1, max: 100 }),
  known: Known,
  arguments: map(unknown()),
  result: unknown(),
  at: int({ min: 0 }),
});
export type Called = Static<typeof Called>;

/** On the server, for a session's own worker. */
export const McpCalls = oppiMobile.remote("mcp-calls", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  /** Whether the owner lets this Pi have views (`pairing/extras.ts`). While not, no call is told. */
  state: { on: bool() },
  methods: { ended: method(Called, nul()) },
});
