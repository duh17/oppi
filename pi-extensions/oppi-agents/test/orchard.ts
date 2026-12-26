// The made-up agents: the Foreman starts Growers, a Grower starts Pickers and Tasters. Hermit is put away.

import { createHash } from "node:crypto";
import type { Ctx, EpochMs, PersonId } from "@earendil-works/pi-roam/v1";
import { type AgentRow, AgentStore } from "../agents-store.ts";

/** What a test changes of one; `picture`: its bytes. */
export type Changes = Readonly<Record<string, Partial<Omit<AgentRow, "picture">> & { readonly picture?: Uint8Array }>>;
export const roleOf = (id: string) => `ROLE-${id.toUpperCase()} You work in the orchard.`;
const LIST = ["read", "bash", "edit"];
const WORLD: Changes = {
  foreman: { model: "orchard/apple", mayStart: ["grower", "taster"] },
  grower: { model: "orchard/pear", thinking: "low", mayStart: ["picker", "taster"] },
  picker: { model: "orchard/apple", thinking: "high", tools: [...LIST, "pi__docs__tools"], whenAgentStarts: "subagent", otherModels: ["meadow/clover"] },
  taster: { model: "meadow/clover", tools: ["read"], whenAgentStarts: "subagent" },
  hermit: { model: "orchard/apple", thinking: "low", tools: ["read"], away: true },
};
/** Makes the agents that, with `changes` to some, past all rules. */
export async function writeWorld(ctx: Ctx, person: PersonId, changes: Changes = {}): Promise<void> {
  const store = await ctx.get(AgentStore, {});
  const versions = new Map((await store.all({}, ctx)).map(({ agent, version }) => [agent, version]));
  for (const { row, bytes } of worldOf(person, changes)) {
    const was = versions.get(row.agent) ?? 0;
    const done = await store.put({ row: { ...row, version: was + 1 }, was, ...(bytes ? { picture: { type: "image/webp" as const, bytes: bytes as never } } : {}) }, ctx);
    if (done !== "done") throw new Error(`${row.name}: ${done}`);
  }
}
function worldOf(person: PersonId, changes: Changes): { row: AgentRow; bytes: Uint8Array | undefined }[] {
  return Object.entries(WORLD).map(([agent, is], at) => {
    const { picture: bytes, ...more } = { ...is, ...changes[agent] };
    const name = agent[0]!.toUpperCase() + agent.slice(1);
    return {
      bytes,
      row: {
        agent, person, name, purpose: `${name} of the orchard.`, role: roleOf(agent), model: "", thinking: "medium", tools: null, projects: null, mayStart: [], otherModels: [], whenAgentStarts: "session", lasting: false, chatStyle: "", away: false,
        changedBy: person, changedAt: 1 as EpochMs, createdAt: (at + 1) as EpochMs, ...more, version: 1, picture: bytes === undefined ? "" : createHash("sha256").update(bytes).digest("base64url"),
      },
    };
  });
}

const webpChunk = (name: string, data: Buffer) => {
  const head = Buffer.alloc(8);
  head.write(name, "latin1");
  head.writeUInt32LE(data.length, 4);
  return Buffer.concat([head, data, Buffer.alloc(data.length % 2)]);
};
/** An animated WebP as far as its header goes. */
export const webp = (side: number, frames: number, padding = 0) => {
  const size = Buffer.alloc(10);
  size.writeUIntLE(side - 1, 4, 3);
  size.writeUIntLE(side - 1, 7, 3);
  const body = Buffer.concat([Buffer.from("WEBP", "latin1"), webpChunk("VP8X", size), ...Array.from({ length: frames }, () => webpChunk("ANMF", Buffer.alloc(16))), ...(padding ? [webpChunk("EXIF", Buffer.alloc(padding))] : [])]);
  const head = Buffer.alloc(8);
  head.write("RIFF", "latin1");
  head.writeUInt32LE(body.length, 4);
  return Buffer.concat([head, body]);
};
