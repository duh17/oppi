// A made-up folder of agents: the Foreman starts Growers, a Grower starts Pickers and Tasters.

import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

type Made = { readonly file?: object; readonly entry?: object | null; readonly role?: string; readonly at?: string };
const agent = (name: string, model: string, thinkingLevel: string, tools: string[], more: object = {}) => ({
  name, description: `${name} of the orchard.`, instructions: { mode: "append", files: [`${name.toLowerCase()}.md`] },
  capabilities: { tools, ask: false, notify: false, subagent: false, plugins: [], mcp: {}, ...more }, sessionDefaults: { model, thinkingLevel }, launchConstraints: { requiredEngine: "durable" },
});
const ALL = ["read", "bash", "edit", "write", "codemode"];

export const WORLD: Readonly<Record<string, { file: any; entry: any; at?: string }>> = {
  foreman: { at: "agents/standalone", file: agent("Foreman", "orchard/apple", "medium", ALL, { subagent: true, notify: true, plugins: ["almanac", "radio"] }), entry: { offered: true, whenAgentStarts: "session", worksIn: "everywhere", mayStart: ["grower", "taster"] } },
  grower: { file: agent("Grower", "orchard/pear", "low", ALL, { subagent: true }), entry: { offered: true, whenAgentStarts: "session", worksIn: "everywhere", mayStart: ["picker", "taster"] } },
  picker: { file: agent("Picker", "orchard/apple", "high", ["read", "bash", "edit"], { plugins: ["almanac", "radio"], mcp: { weather: ["read"] } }), entry: { offered: true, whenAgentStarts: "subagent", worksIn: "everywhere", otherModels: ["meadow/clover"] } },
  taster: { file: agent("Taster", "meadow/clover", "medium", ["read"]), entry: { offered: true, whenAgentStarts: "subagent", worksIn: "everywhere" } },
  hermit: { file: agent("Hermit", "orchard/apple", "low", ["read"]), entry: { offered: false, whenAgentStarts: "session", worksIn: "everywhere" } },
};
export const roleOf = (id: string) => `ROLE-${id.toUpperCase()} You work in the orchard.`;

/** Writes the world into `folder`, with `changes` to some of it. */
export function writeWorld(folder: string, changes: Readonly<Record<string, Made>> = {}, plugins: object = { almanac: ["pi__docs__tools"] }): void {
  const write = (path: string, text: string) => {
    mkdirSync(dirname(join(folder, path)), { recursive: true });
    writeFileSync(join(folder, path), text);
  };
  const entries: Record<string, object> = {};
  for (const id of new Set([...Object.keys(WORLD), ...Object.keys(changes)])) {
    const [is, change] = [WORLD[id], changes[id] ?? {}];
    const file = change.file ?? is?.file;
    if (file) write(`${change.at ?? is?.at ?? "agents"}/${id}.json`, JSON.stringify({ ...is?.file, ...file }));
    if (file) write(`${change.at ?? is?.at ?? "agents"}/${id}.md`, change.role ?? roleOf(id));
    if (change.entry !== null && (is?.entry || change.entry)) entries[id] = { ...is?.entry, ...change.entry };
  }
  write("roam.json", JSON.stringify({ agents: entries, plugins }));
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
