// Reads a folder of agents: `agents/` and `agents/standalone/` with a JSON and its role text for each, and `roam.json`
// beside them, which says how each is used in Pi Roam. It is read whole each time, so nothing here is ever out of date,
// and nothing of it is written. What is wrong with one agent is said in words, and stops that one alone.

import { createHash } from "node:crypto";
import { readdir } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, normalize } from "node:path";
import { arr, bool, checkValue, type Schema, str } from "@earendil-works/pi-roam/v1";
import { type ModelChoice, ThinkingLevel } from "@earendil-works/pi-roam/v1/harness";
import { type Agent, AgentId, WhenAgentStarts } from "./contract.ts";
import { fileIn } from "./files.ts";
import { PICTURE_NAME, pictureIn } from "./pictures.ts";

export type Thinking = ModelChoice["thinking"];
/** An agent Pi Roam offers, as its files say it now. */
export type Saved = Pick<Agent, "id" | "name" | "purpose" | "whenAgentStarts" | "tools" | "without" | "picture" | "chatStyle" | "cant"> & {
  readonly role: string;
  readonly file: string;
  /** `provider/model`, and with what thinking level. */
  readonly model: { readonly id: string; readonly thinking: Thinking };
  /** Its tools by Roam's names. */
  readonly allowed: readonly string[];
  /** Its file lets it start others: in a session of its own it then has no list, since Roam takes the tools for that from every agent with one. */
  readonly starts: boolean;
  /** Full paths, or everywhere outside a closed project. */
  readonly worksIn: "everywhere" | readonly string[];
  readonly mayStart: readonly string[];
  readonly otherModels: readonly string[];
  readonly pictureFile: string | undefined;
  /** A person keeps one session with it, named after it alone. */
  readonly lasting: boolean;
};
export type Read = { readonly agents: readonly Saved[]; readonly problem: string | null; readonly revision: string };

const TOOLS = { read: "Read files", write: "Write files", edit: "Edit files", bash: "Run commands", codemode: "Scripts" } as const;
const ModelName = str({ pattern: "^[^/\\s]+/\\S+$" });
const TEXT_MAX = 100_000;
const CONTROL: readonly string[] = ["pi__control__plugins", "pi__control__tools"];

type Fields = Readonly<Record<string, { readonly is: Schema; readonly words: string; readonly needed?: true }>>;
const ENTRY: Fields = {
  offered: { is: bool(), words: "true or false", needed: true },
  whenAgentStarts: { is: WhenAgentStarts, words: "“session” or “subagent”", needed: true },
  mayStart: { is: arr(AgentId), words: "a list of agents, by the names of their files" },
  picture: { is: str({ pattern: PICTURE_NAME.source }), words: "the plain name of a file in the folder pictures" },
  chatStyle: { is: str({ pattern: "^(chat|full)$" }), words: "“chat” or “full”" },
  lasting: { is: bool(), words: "true or false" },
  otherModels: { is: arr(ModelName), words: "a list of models such as “provider/model”" },
};
const FILE: Fields = {
  name: { is: str({ pattern: "^\\S(.{0,78}\\S)?$" }), words: "a name of one line, at most 80 characters", needed: true },
  description: { is: str({ min: 1, max: 1_000 }), words: "a text of at most 1,000 characters", needed: true },
  chatStyle: ENTRY.chatStyle!,
};
const CAPABILITIES: Fields = {
  tools: { is: arr(str({ min: 1 })), words: "a list of tools", needed: true },
  plugins: { is: arr(str({ min: 1 })), words: "a list of names" },
  ask: { is: bool(), words: "true or false" },
  notify: { is: bool(), words: "true or false" },
  subagent: { is: bool(), words: "true or false" },
};
const DEFAULTS: Fields = {
  model: { is: ModelName, words: "a model such as “provider/model”", needed: true },
  thinkingLevel: { is: ThinkingLevel, words: "a thinking level such as “medium”", needed: true },
};

type Json = Readonly<Record<string, unknown>>;
const isObject = (value: unknown): value is Json => typeof value === "object" && value !== null && !Array.isArray(value);
/** What is wrong with `value`, which `where` names, or undefined. */
function wrongIn(where: string, value: unknown, fields: Fields): string | undefined {
  if (!isObject(value)) return `${where} is missing or has the wrong form.`;
  for (const [name, { is, words, needed }] of Object.entries(fields)) {
    if (value[name] === undefined ? needed : checkValue(is, value[name]) !== undefined) return `${where}: “${name}” has to be ${words}.`;
  }
  return undefined;
}
const pathOf = (path: string) => normalize(path.startsWith("~/") ? join(homedir(), path.slice(2)) : path);
const pathsOf = (value: unknown): Saved["worksIn"] | undefined =>
  value === "everywhere" ? value : Array.isArray(value) && value.length > 0 && value.every((path) => typeof path === "string" && fullPath(path) !== undefined) ? value.map(pathOf) : undefined;

async function jsonIn(folder: string, path: string): Promise<{ readonly value: unknown } | { readonly wrong: string }> {
  const bytes = await fileIn(folder, path);
  if (typeof bytes === "string") return { wrong: bytes };
  try {
    return { value: JSON.parse(bytes.toString("utf8")) as unknown };
  } catch {
    return { wrong: "is no valid JSON" };
  }
}

type FromFile = Pick<Saved, "name" | "purpose" | "role" | "model" | "starts" | "chatStyle"> & { readonly tools: readonly string[]; readonly plugins: readonly string[]; readonly missing: readonly string[] };
/** What the agent's own files say, the JSON at `path` from `folder` on, or in words what is wrong with them. */
async function fromFile(folder: string, path: string, value: unknown): Promise<FromFile | string> {
  const found =
    wrongIn("Its file", value, FILE) ?? wrongIn("“capabilities” in its file", (value as Json).capabilities, CAPABILITIES) ?? wrongIn("“sessionDefaults” in its file", (value as Json).sessionDefaults, DEFAULTS);
  if (found !== undefined) return found;
  const { name, description, instructions, capabilities, sessionDefaults, context, chatStyle } = value as { name: string; description: string } & Record<string, any>;
  const files: unknown = instructions?.files;
  if (instructions?.mode !== "append") return "“instructions” in its file: only the mode “append” works in Pi Roam.";
  if (!Array.isArray(files) || files.length === 0 || !files.every((each) => typeof each === "string" && basename(each) === each)) return "“instructions” in its file has to name its role texts, which lie beside it.";
  const texts: string[] = [];
  for (const file of files as string[]) {
    const text = await fileIn(folder, join(dirname(path), file));
    if (typeof text === "string") return `Its role text ${file} ${text}.`;
    texts.push(text.toString("utf8").trim());
  }
  const role = texts.join("\n\n");
  if (role.trim() === "" || role.length > TEXT_MAX) return "Its role text is empty or longer than 100,000 characters.";
  const { tools, plugins = [], ask, notify, subagent, mcp } = capabilities;
  if (mcp !== undefined && !isObject(mcp)) return "“capabilities” in its file: “mcp” has the wrong form.";
  return {
    name, role, purpose: description, chatStyle: chatStyle ?? null, tools, plugins, starts: subagent === true, model: { id: sessionDefaults.model, thinking: sessionDefaults.thinkingLevel },
    missing: [
      ...Object.keys(mcp ?? {}).map((server) => `MCP server ${server}`),
      ...(ask === true && subagent !== true ? ["asking you a question"] : []),
      ...(notify === true ? ["sending you a notice"] : []),
      ...(context?.sessionHistory === true ? ["searching and reading other sessions"] : []),
    ],
  };
}

/** Every agent file from `folder` on, by the agent's id. */
async function filesIn(folder: string): Promise<Map<string, string[]>> {
  const files = new Map<string, string[]>();
  for (const at of ["agents", "agents/standalone"]) {
    const names = await readdir(join(folder, at)).catch((error: NodeJS.ErrnoException) => {
      if (error.code === "ENOENT") return [];
      throw error;
    });
    for (const name of names) if (name.endsWith(".json") && !name.startsWith(".")) files.set(name.slice(0, -5), [...(files.get(name.slice(0, -5)) ?? []), join(at, name)]);
  }
  return files;
}
const plain = (name: string) => name.normalize("NFKC").trim().toLowerCase();

async function readAll(folder: string): Promise<Omit<Read, "revision">> {
  const none = (problem: string) => ({ agents: [], problem: `${problem} No agent is offered.` });
  const roam = await jsonIn(folder, "roam.json");
  if ("wrong" in roam) return none(`roam.json in the folder of agents ${roam.wrong}.`);
  const { agents: entries, plugins = {}, ...rest } = isObject(roam.value) ? roam.value : {};
  const namespaces = arr(str({ min: 1, max: 200 }));
  if (!isObject(entries) || !isObject(plugins) || Object.keys(rest).length > 0 || Object.values(plugins).some((each) => checkValue(namespaces, each) !== undefined))
    return none("roam.json may hold only “agents”, and “plugins” with a list of Pi Roam's names for each.");
  const files = await filesIn(folder).catch(() => undefined);
  if (files === undefined) return none("The folder agents can't be read.");

  const parsed = new Map(await Promise.all([...files].map(async ([id, paths]) => [id, await jsonIn(folder, paths[0]!)] as const)));
  const nameOf = (id: string) => {
    const read = parsed.get(id);
    const name = read && "value" in read && isObject(read.value) ? read.value.name : undefined;
    return typeof name === "string" ? name : undefined;
  };
  /** How many files give an agent this name, offered or not. */
  const named = new Map<string, number>();
  for (const id of files.keys()) named.set(plain(nameOf(id) ?? id), (named.get(plain(nameOf(id) ?? id)) ?? 0) + 1);

  const problems: string[] = [];
  const agents = await Promise.all(
    Object.entries(entries).map(async ([id, entry]): Promise<Saved | undefined> => {
      // Whatever else is wrong: one that says it isn't offered isn't.
      if (isObject(entry) && entry.offered === false) return undefined;
      const paths = files.get(id) ?? [];
      const read = parsed.get(id);
      const found = read && "value" in read ? await fromFile(folder, paths[0]!, read.value) : undefined;
      const said = typeof found === "object" ? found : undefined;
      const { whenAgentStarts, worksIn, mayStart = [], picture, chatStyle, otherModels = [], lasting } = (isObject(entry) ? entry : {}) as Record<string, any>;
      const unknown = isObject(entry) ? Object.keys(entry).find((field) => field !== "worksIn" && !Object.hasOwn(ENTRY, field)) : undefined;
      const works = pathsOf(worksIn);
      const inRoam = (tool: string) => Object.hasOwn(TOOLS, tool);
      const all = said?.starts === true;
      const mapped = (said?.plugins ?? []).filter((each) => Object.hasOwn(plugins, each));
      const namespacesOf = mapped.flatMap((each) => plugins[each] as string[]);
      const cant =
        (checkValue(AgentId, id) !== undefined ? "Its file's name may have only small letters, digits and hyphens." : undefined) ??
        (read === undefined ? `There is no file ${id}.json.` : paths.length > 1 ? `There are two files ${id}.json.` : "wrong" in read ? `Its file ${read.wrong}.` : undefined) ??
        (typeof found === "string" ? found : undefined) ??
        (named.get(plain(said?.name ?? id))! > 1 ? `Two agents are named ${said?.name}.` : undefined) ??
        (unknown === undefined ? undefined : `roam.json: “${unknown}” is no field Pi Roam knows.`) ??
        wrongIn("roam.json", entry, ENTRY) ??
        (works === undefined ? "roam.json: “worksIn” has to be “everywhere” or a list of full folder paths." : undefined) ??
        (mayStart.length > 0 && !said!.starts ? "roam.json lets it start others, but its own file doesn't (“subagent”)." : undefined) ??
        (mayStart as string[]).filter((other) => !Object.hasOwn(entries, other)).map((other) => `roam.json lets it start “${other}”, which has no entry there.`)[0] ??
        // With these it could switch off what limits it. An agent that starts others has a list only as a subagent.
        (!all || whenAgentStarts === "subagent" ? namespacesOf.filter((each) => CONTROL.includes(each)).map((each) => `roam.json: “plugins” gives it ${each}, which no agent with a tool list may have.`)[0] : undefined) ??
        null;
      let version: string | null = null;
      if (typeof picture === "string") {
        const shown = await pictureIn(folder, picture);
        if (typeof shown === "string") problems.push(`The picture of ${said?.name ?? id}: ${shown}.`);
        else version = createHash("sha256").update(shown.bytes).digest("base64url").slice(0, 16);
      }
      return {
        id, name: said?.name ?? nameOf(id) ?? id, purpose: said?.purpose ?? "", role: said?.role ?? "", file: paths[0] === undefined ? "" : join(folder, paths[0]), cant,
        whenAgentStarts: whenAgentStarts === "subagent" ? "subagent" : "session",
        model: said?.model ?? { id: "", thinking: "off" },
        allowed: [...(said?.tools ?? []).filter(inRoam), ...namespacesOf],
        starts: all,
        tools: all ? ["Every tool of its project"] : [...(said?.tools ?? []).filter(inRoam).map((tool) => TOOLS[tool as keyof typeof TOOLS]), ...mapped],
        without: [...(said?.tools ?? []).filter((tool) => !inRoam(tool)), ...(said?.plugins ?? []).filter((each) => !mapped.includes(each)), ...(said?.missing ?? [])],
        worksIn: works ?? [], mayStart: cant === null ? mayStart : [], otherModels: cant === null ? otherModels : [],
        picture: version, pictureFile: version === null ? undefined : picture, lasting: lasting === true, chatStyle: (chatStyle === "chat" || chatStyle === "full" ? chatStyle : undefined) ?? said?.chatStyle ?? null,
      };
    }),
  );
  return { agents: agents.filter((each) => each !== undefined), problem: problems.length > 0 ? problems.join(" ") : null };
}

const revisionOf = (read: Omit<Read, "revision">): Read => ({ ...read, revision: createHash("sha256").update(JSON.stringify(read)).digest("base64url") });
/** `folder` undefined: none is set. */
export async function readFolder(folder: string | undefined): Promise<Read> {
  if (folder === undefined) return revisionOf({ agents: [], problem: "No folder of agents is set: give its full path as “folder” in oppi.agents.json, in Pi Roam's config folder." });
  return revisionOf(await readAll(folder));
}
/** A full path, `~/` for the home folder; undefined: it is none. */
export const fullPath = (path: string | undefined): string | undefined => (path !== undefined && (path.startsWith("~/") || isAbsolute(path)) ? pathOf(path) : undefined);
