// The words of Pi Roam's own kinds, in one place: what each is called and what its switches are, as Pi Roam's own page
// says it, for a project's Settings on the phone; and in our words what making one does, for approvals. The values alone
// don't say that: a tools thing with nothing switched off turns on every tool, `bash` too, and a file's switch can start
// programs. A kind that isn't here, that says nothing of what it does, or that has other fields by now, can't be approved
// on the phone.

import type { Kinds } from "../phone/items.ts";

export type Kind = NonNullable<ReturnType<Kinds["kinds"]["value"]["get"]>>["value"];
type Values = Readonly<Record<string, unknown>>;
/** The parts of a project's Settings on the phone that Pi Roam's own kinds stand in. */
export type Part = "instructions" | "skills" | "prompts" | "mcp" | "tools";
type Effect = {
  /** What a person reads for one, as Pi Roam calls it. */
  readonly title: string;
  readonly part: Part;
  readonly does?: string | ((values: Values) => string);
  /** Its fields besides `switches`, `limits` and the list `disabled`. */
  readonly fields?: readonly string[];
  /** Its numbers, by what each limits, and one in words. */
  readonly limits?: Readonly<Record<string, readonly [label: string, inWords: (value: number) => string]>>;
  /** Its fields that turn something on or off: what, how it is when the field is left out, and what a list of them calls it. */
  readonly switches?: Readonly<Record<string, readonly [what: string, leftOut: boolean, label: string]>>;
  /** The tools its list `disabled` turns off, by what each lets agents do. A tool that isn't here goes by its name. */
  readonly tools?: Readonly<Record<string, string>>;
};
const number = (value: number) => value.toLocaleString("en");
const SHARED = "People and agents there can read and change it, as far as their role lets them.";

const EFFECTS: Readonly<Record<string, Effect>> = {
  "pi.prompt.instructions": { title: "Instructions", part: "instructions", does: "Every agent there is told this text, with each request.", fields: ["text"] },
  "pi.prompt.agents-files": {
    title: "AGENTS.md files",
    part: "instructions",
    does: "Which AGENTS.md files agents there are told. Who can write such a file decides what it says.",
    switches: {
      serverGlobal: ["the one of the computer Pi Roam runs on", true, "Home folder on this Pi's machine"],
      machineGlobal: ["the one of the computer they work on", true, "Home folder on the session's machine"],
      workingFolder: ["those of the folder they work in", true, "Working folder and parents"],
    },
  },
  "pi.prompt.skills": {
    title: "Skills",
    part: "skills",
    does: "Which skills agents there are told of. Who can write a skill decides what it says.",
    switches: { user: ["yours, on the computer they work on", true, "Home folder skills"], project: ["those of the folder they work in", true, "Project skills"] },
  },
  "pi.prompt.templates": {
    title: "Prompt templates",
    part: "prompts",
    does: "Which prompt templates are offered there.",
    switches: { user: ["yours, on the computer they work on", true, "Home folder templates"], project: ["those of the folder they work in", true, "Project templates"] },
  },
  "pi.mcp.server": {
    title: "MCP server",
    part: "mcp",
    does: ({ transport }) =>
      (transport as { kind?: unknown } | undefined)?.kind === "stdio"
        ? "It starts a program on the computer Pi Roam runs on, and gives its tools to agents there. Which program, stands below."
        : "It connects to the address below, and gives its tools to agents there. What they pass to those tools goes to that address.",
    fields: ["transport", "source"],
  },
  "pi.mcp.files": {
    title: "mcp.json",
    part: "mcp",
    does: "The servers these files name give agents there their tools. This can include programs that start with a session.",
    switches: {
      machineFile: ["mcp.json of the computer they work on", true, "The machine's file"],
      projectFile: [".pi/mcp.json of the folder they work in, whoever wrote it", false, "The project's file"],
    },
  },
  "pi.tools.coding": {
    title: "Coding tools",
    part: "tools",
    does: "Files and commands on the computer they work on. With “bash” an agent runs any command.",
    limits: { maxLines: ["Lines", number], maxBytes: ["Size", (bytes) => `${number(Math.round(bytes / 1024))} KB`] },
    tools: { read: "Read files", write: "Write files", edit: "Edit files", bash: "Run commands" },
  },
  "pi.terminals.tools": {
    title: "Terminal tools",
    part: "tools",
    does: "Terminals on the computer they work on. With “open” or “send” an agent runs any command, also in terminals you opened there.",
    tools: { open: "Open terminals", send: "Type into terminals", read: "Read new output", capture: "Read the screen and earlier output", list: "List terminals", close: "Close terminals" },
  },
  "pi.control.tools": {
    title: "Plugin tools",
    part: "tools",
    does: "Pi Roam's plugins and settings, for agents that may work on its computer. A plugin they install reaches all of this Pi's data.",
    tools: {
      apply: "Apply plugin changes",
      restart: "Restart the server",
      config: "Read configuration",
      errors: "Read page errors",
      list: "List plugins",
      switch: "Turn plugins on and off",
      sources: "List plugin sources",
      check_updates: "Check for updates",
      install: "Install plugins",
      remove: "Remove plugin sources",
      update: "Update plugins",
      retry: "Retry a failed install",
      new: "Create a plugin",
    },
  },
  "pi.harness.places": {
    title: "Places and things",
    part: "tools",
    does: "Places, things, roles and invites, as far as their role lets them.",
    tools: {
      things: "List things",
      workspaces: "List places",
      open: "Show things to people",
      rename: "Rename",
      remove: "Delete places and things",
      archive: "Archive places",
      restore: "Restore archived places",
      archived: "List archived places",
      move: "Move places and things",
      preview_move: "Preview a move",
      hide: "Disable inherited things",
      show_things: "Turn Inherit things on or off",
      roles: "See who has a role",
      candidates: "Find whom to give a role",
      set_role: "Give roles",
      set_role_extra: "Give plugin roles",
      unset_role: "Set roles back to inherited",
      set_private: "Make places Private",
      preview_private: "Preview Private",
      invite: "Make invite links",
      preview_invite: "Preview an invite",
      invites: "List invite links",
      invite_link: "Show an invite link again",
      revoke_invite: "Revoke invite links",
      groups: "List groups",
      group: "See a group's members",
      make_group: "Make groups",
      rename_group: "Rename groups",
      remove_group: "Delete groups",
      add_member: "Add group members",
      remove_member: "Remove group members",
      ask: "Ask people questions",
      ask_elevation: "Ask for Admin",
      drop_elevation: "Give up Admin",
      request: "Ask people to make a thing",
      request_schema: "Check request fields",
      requests: "List requests",
      withdraw: "Withdraw requests",
    },
  },
  "pi.agent-to-agent.messages": {
    title: "Agent to agent",
    part: "tools",
    does: "Other sessions' agents in their network: to write to them, read their answers and stop them.",
    tools: { send: "Message other sessions", answer: "Read other sessions' answers", stop: "Stop other sessions' work", list: "List the sessions it may message" },
  },
  "pi.ports.forwards": {
    title: "Port forwards",
    part: "tools",
    does: "To make a server on the computer they work on reachable from elsewhere, for you or for anyone.",
    tools: { list: "List forwards", open: "Open forwards", close: "Close forwards" },
  },
  "pi.model-tools.tools": {
    title: "Model tools",
    part: "tools",
    does: "Image and decision models, which your providers may charge for.",
    tools: { classifiers: "Classify text and images", images: "Generate images" },
  },
  "pi.context.tools": {
    title: "Context tools",
    part: "tools",
    does: "The earlier messages of their own conversation.",
    limits: { searchLimit: ["Default search limit", (results) => (results === 1 ? "1 result" : `${number(results)} results`)] },
    tools: { search: "Search earlier messages", read: "Read earlier messages", handoff: "Hand off to a fresh context" },
  },
  "pi.docs.tools": { title: "Docs", part: "tools", does: "Pi Roam's documentation.", tools: { list: "List docs and summaries", read: "Read docs and sections" } },
  "pi.vcs.tools": {
    title: "Review tools",
    part: "tools",
    does: "Comments on code changes.",
    tools: { comments: "Read comments", comment: "Comment on lines", reply: "Reply to comments", resolve: "Resolve threads" },
  },
  "pi.harness.codemode": {
    title: "Code mode",
    part: "tools",
    does: "Scripts that call their tools.",
    limits: { maxOutputTokens: ["Default output limit", (tokens) => `${number(tokens)} tokens`] },
    switches: { enabled: ["scripts", true, "Use tools in scripts"] },
    tools: {},
  },
  "pi.subagents.tools": { title: "Subagents", part: "tools", does: "Subagents that work beside them.", switches: { enabled: ["subagents", true, "Start and message subagents"] }, tools: {} },
  // This plugin's own. Who may turn them on is stricter than for the others, so they are not approved on a phone.
  "oppi.mobile.phone": { title: "Oppi Phone", part: "tools", tools: { ask: "Ask my phone" } },
  "oppi.mobile.notice": { title: "Oppi Notices", part: "tools", tools: { send: "Send me notices" } },
};
/** Content, which no project's Settings lists; for approvals alone. */
const CONTENT: Readonly<Record<string, Omit<Effect, "title" | "part">>> = {
  "pi.markdown-documents.document": { does: `A document. ${SHARED}`, fields: ["markdown"] },
  "pi.canvas.board": { does: `An empty board to draw on. ${SHARED}` },
  "pi.html-widgets.widget": { does: "A small web page. Its code runs for everybody who opens it, kept apart from Pi Roam's own page. Agents and people there can replace it later. It can contact any website and, in a session, write to the agent in the name of whoever has it open.", fields: ["html"] },
};
/** The switch every kind of tools has for the tools that change it. */
const MANAGE = "manage";

/** Settings the phone shows no more of than their name. */
const OTHERS: Readonly<Record<string, string>> = {
  "pi.sessions.defaults": "Session defaults",
  "pi.environments.this-device": "This device",
  "pi.ssh.host": "SSH host",
  "pi.providers.compatible": "Compatible endpoint",
  "pi.secrets.settings": "Vault",
  "pi.secrets.file": "Vault",
  "pi.secrets.macos-keychain": "Vault",
  "pi.public-address.address": "Public address",
  "pi.backup.backup": "Backup",
  "pi.radius.account": "Radius",
  "pi.radius.machine": "Radius machine",
  "pi.radius.models": "Radius models",
};

const own = <T>(table: Readonly<Record<string, T>>, key: string): T | undefined => (Object.hasOwn(table, key) ? table[key] : undefined);
/** What Pi Roam calls a setting of `kind`, and the part of a project's Settings it stands in, as far as these words know. */
export const titled = (kind: string): Partial<Pick<Effect, "title" | "part">> => own(EFFECTS, kind) ?? { title: own(OTHERS, kind) };

type Schema = { readonly properties?: Readonly<Record<string, { readonly items?: { readonly anyOf?: readonly { readonly const?: unknown }[]; readonly const?: unknown } }>> };
/** One switch of a thing: what approvals and what lists call it, and whether it is on. */
export type Switch = { readonly name: string; readonly what: string; readonly label: string; readonly on: boolean };

/** What these words say of a thing of `kind` with `values`; undefined when they may not say all, as once the kind has other fields. */
function wordsOf(kind: Kind, values: Values): { readonly effect: Omit<Effect, "title" | "part">; readonly switches: readonly Switch[] } | undefined {
  const effect = own(EFFECTS, kind.name) ?? own(CONTENT, kind.name);
  if (effect === undefined) return undefined;
  const { fields = [], limits = {}, switches = {}, tools } = effect;
  const { properties = {} } = kind.input as Schema;
  const known = [...fields, ...Object.keys(limits), ...Object.keys(switches), ...(tools ? ["disabled"] : [])];
  if (Object.keys(properties).sort().join() !== known.sort().join()) return undefined;
  const items = properties.disabled?.items;
  const names = (items?.anyOf ?? (items ? [items] : [])).map((each) => each.const);
  // Without the names, "all but these" would hide what is on.
  if (tools && (names.length === 0 || names.includes(undefined))) return undefined;
  const disabled = (values.disabled ?? []) as readonly unknown[];
  const toolOf = (name: string): Omit<Switch, "on"> =>
    name === MANAGE ? { name, what: "changing these switches", label: "Agents pick their own tools" } : { name, what: `“${name}”`, label: own(tools!, name) ?? name };
  return {
    effect,
    switches: [
      ...Object.entries(switches).map(([name, [what, leftOut, label]]) => ({ name, what, label, on: (values[name] ?? leftOut) === true })),
      ...names.map((name) => ({ ...toolOf(String(name)), on: !disabled.includes(name) })),
    ],
  };
}

/** What a thing of `kind` with `values` does, and what it turns on and off; undefined when these words may not say all. */
export function effectOf(kind: Kind, values: Values): { does: string; on?: string; off?: string } | undefined {
  const words = wordsOf(kind, values);
  if (words?.effect.does === undefined) return undefined;
  const { does } = words.effect;
  const listed = (on: boolean) => words.switches.flatMap((each) => (each.on === on ? [each.what] : [])).join(", ") || "Nothing";
  return { does: typeof does === "string" ? does : does(values), ...(words.switches.length ? { on: listed(true), off: listed(false) } : {}) };
}

/** The switches of a thing that is there, as its `values` have them, and its limits; none of a kind that has none or that changed. */
export type Switches = { readonly does?: string; readonly switches: readonly Switch[]; readonly pick?: Switch; readonly limits: readonly { readonly label: string; readonly value: string }[] };
/** The names of the values `switchesOf` needs of a thing of `kind`; undefined for one without switches or limits. */
export function switchFields(kind: string): readonly string[] | undefined {
  const { switches = {}, limits = {}, tools } = own(EFFECTS, kind) ?? {};
  const names = [...Object.keys(switches), ...Object.keys(limits), ...(tools ? ["disabled"] : [])];
  return names.length ? names : undefined;
}
export function switchesOf(kind: Kind, values: Values): Switches | undefined {
  const { switches = {}, limits = {}, tools, does } = own(EFFECTS, kind.name) ?? {};
  const sound =
    Object.keys(switches).every((name) => typeof values[name] === "boolean") &&
    Object.keys(limits).every((name) => typeof values[name] === "number") &&
    (!tools || (Array.isArray(values.disabled) && values.disabled.every((name) => typeof name === "string")));
  const words = sound ? wordsOf(kind, values) : undefined;
  if (words === undefined) return undefined;
  const pick = words.switches.find(({ name }) => tools !== undefined && name === MANAGE);
  // Said of the place it is read at, and with the tools as they are called beside it.
  const here = typeof does === "string" ? does.replace(/\b(agents|offered) there\b/g, "$1 here").replace(/“(\w+)”/g, (_, name: string) => `“${own(tools ?? {}, name) ?? name}”`) : undefined;
  return {
    ...(here ? { does: here } : {}),
    switches: words.switches.filter((each) => each !== pick),
    ...(pick ? { pick } : {}),
    limits: Object.entries(limits).map(([name, [label, inWords]]) => ({ label, value: inWords(values[name] as number) })),
  };
}
