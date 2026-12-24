// What making a thing of one of Pi Roam's own kinds does, in our words. The values alone don't say it: a tools thing with
// nothing switched off turns on every tool, `bash` too, and a file's switch can start programs. A kind that isn't here, or
// that has other fields by now, can't be approved on the phone.

import type { Kinds } from "../phone/items.ts";

type Kind = NonNullable<ReturnType<Kinds["kinds"]["value"]["get"]>>["value"];
type Values = Readonly<Record<string, unknown>>;
type Effect = {
  readonly does: string | ((values: Values) => string);
  /** Its fields besides `switches` and the list `disabled`. */
  readonly fields?: readonly string[];
  /** Its fields that turn something on or off: what, and how it is when the field is left out. */
  readonly switches?: Readonly<Record<string, readonly [what: string, leftOut: boolean]>>;
  /** Whether it has a list `disabled` of the tools it turns off. */
  readonly tools?: true;
};
const SHARED = "People and agents there can read and change it, as far as their role lets them.";

const EFFECTS: Readonly<Record<string, Effect>> = {
  "pi.markdown-documents.document": { does: `A document. ${SHARED}`, fields: ["markdown"] },
  "pi.canvas.board": { does: `An empty board to draw on. ${SHARED}` },
  "pi.html-widgets.widget": { does: "A small web page. Its code runs for everybody who opens it, kept apart from Pi Roam's own page. Agents and people there can replace it later. It can contact any website and, in a session, write to the agent in the name of whoever has it open.", fields: ["html"] },
  "pi.prompt.instructions": { does: "Every agent there is told this text, with each request.", fields: ["text"] },
  "pi.prompt.agents-files": {
    does: "Which AGENTS.md files agents there are told. Who can write such a file decides what it says.",
    switches: { serverGlobal: ["the one of the computer Pi Roam runs on", true], machineGlobal: ["the one of the computer they work on", true], workingFolder: ["those of the folder they work in", true] },
  },
  "pi.prompt.skills": {
    does: "Which skills agents there are told of. Who can write a skill decides what it says.",
    switches: { user: ["yours, on the computer they work on", true], project: ["those of the folder they work in", true] },
  },
  "pi.prompt.templates": {
    does: "Which prompt templates are offered there.",
    switches: { user: ["yours, on the computer they work on", true], project: ["those of the folder they work in", true] },
  },
  "pi.mcp.server": {
    does: ({ transport }) =>
      (transport as { kind?: unknown } | undefined)?.kind === "stdio"
        ? "It starts a program on the computer Pi Roam runs on, and gives its tools to agents there. Which program, stands below."
        : "It connects to the address below, and gives its tools to agents there. What they pass to those tools goes to that address.",
    fields: ["transport", "source"],
  },
  "pi.mcp.files": {
    does: "The servers these files name give agents there their tools. This can include programs that start with a session.",
    switches: { machineFile: ["mcp.json of the computer they work on", true], projectFile: [".pi/mcp.json of the folder they work in, whoever wrote it", false] },
  },
  "pi.tools.coding": { does: "Files and commands on the computer they work on. With “bash” an agent runs any command.", fields: ["maxLines", "maxBytes"], tools: true },
  "pi.terminals.tools": { does: "Terminals on the computer they work on. With “open” or “send” an agent runs any command, also in terminals you opened there.", tools: true },
  "pi.control.tools": { does: "Pi Roam's plugins and settings, for agents that may work on its computer. A plugin they install reaches all of this Pi's data.", tools: true },
  "pi.harness.places": { does: "Places, things, roles and invites, as far as their role lets them.", tools: true },
  "pi.agent-to-agent.messages": { does: "Other sessions' agents in their network: to write to them, read their answers and stop them.", tools: true },
  "pi.ports.forwards": { does: "To make a server on the computer they work on reachable from elsewhere, for you or for anyone.", tools: true },
  "pi.model-tools.tools": { does: "Image and decision models, which your providers may charge for.", tools: true },
  "pi.context.tools": { does: "The earlier messages of their own conversation.", fields: ["searchLimit"], tools: true },
  "pi.docs.tools": { does: "Pi Roam's documentation.", tools: true },
  "pi.vcs.tools": { does: "Comments on code changes.", tools: true },
  "pi.harness.codemode": { does: "Scripts that call their tools.", fields: ["maxOutputTokens"], switches: { enabled: ["scripts", true] }, tools: true },
  "pi.subagents.tools": { does: "Subagents that work beside them.", switches: { enabled: ["subagents", true] }, tools: true },
};

type Schema = { readonly properties?: Readonly<Record<string, { readonly items?: { readonly anyOf?: readonly { readonly const?: unknown }[]; readonly const?: unknown } }>> };
const toolWord = (name: unknown) => (name === "manage" ? "changing these switches" : `“${String(name)}”`);

/** What a thing of `kind` with `values` does, and what it turns on and off; undefined when these words may not say all. */
export function effectOf(kind: Kind, values: Values): { does: string; on?: string; off?: string } | undefined {
  const effect = Object.hasOwn(EFFECTS, kind.name) ? EFFECTS[kind.name] : undefined;
  if (effect === undefined) return undefined;
  const { does, fields = [], switches = {}, tools } = effect;
  const { properties = {} } = kind.input as Schema;
  const known = [...fields, ...Object.keys(switches), ...(tools ? ["disabled"] : [])];
  if (Object.keys(properties).sort().join() !== known.sort().join()) return undefined;
  const items = properties.disabled?.items;
  const names = (items?.anyOf ?? (items ? [items] : [])).map((each) => each.const);
  // Without the names, "all but these" would hide what is on.
  if (tools && (names.length === 0 || names.includes(undefined))) return undefined;
  const disabled = (values.disabled ?? []) as readonly unknown[];
  const states = [
    ...Object.entries(switches).map(([field, [what, leftOut]]) => [what, (values[field] ?? leftOut) === true] as const),
    ...names.map((name) => [toolWord(name), !disabled.includes(name)] as const),
  ];
  const listed = (on: boolean) => states.flatMap(([what, is]) => (is === on ? [what] : [])).join(", ") || "Nothing";
  return { does: typeof does === "string" ? does : does(values), ...(states.length ? { on: listed(true), off: listed(false) } : {}) };
}
