// Which agent each session runs as, for one person: what their sidebar's pictures go by. One object for all rows.

import { arr, method, nul, obj, Server, type Static, str, union, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { AgentId, Picture } from "./contract.ts";
import { agentsPlugin } from "./plugin.ts";

export const FaceRows = obj({
  /** Only sessions their reader has a role in, and only agents they may see. */
  sessions: arr(obj({ session: WorkspaceId, agent: AgentId })),
  /** `picture` changes with its bytes; null: it has none. */
  agents: arr(obj({ id: AgentId, name: str(), picture: union([str(), nul()]) })),
});
export type FaceRows = Static<typeof FaceRows>;

export const Faces = agentsPlugin.remote("faces", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({}),
  /** Null until it is known. */
  state: { rows: union([FaceRows, nul()]) },
  methods: { picture: method(obj({ agent: AgentId }), Picture) },
});
