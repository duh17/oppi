import type { HelpTopic } from "./help.js";

/** Help for `oppi pin`: the owner's pins, the app's Pinned list. */
export const PIN_HELP_TOPICS: HelpTopic[] = [
  {
    path: ["pin"],
    title: "Pins",
    summary:
      "Manage the owner's pins: the Pinned list in the app's sidebar, the same on every paired device.",
    usage:
      "oppi pin list | add <target> [--label <text>] | rename <pin> <label> | move <pin> --to <position> | remove <pin> [--json]",
    subcommands: [
      { name: "list", summary: "list pins in order, each with its position and status" },
      {
        name: "add <target>",
        summary: "pin an oppi:// link, a file or folder, a web page, or a session",
      },
      { name: "rename <pin> <label>", summary: "set the name the app shows for a pin" },
      { name: "move <pin>", summary: "put a pin at a position in the list (--to)" },
      { name: "remove <pin>", summary: "unpin" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    notes: [
      "A <pin> is its id, its label, or a unique prefix of its id.",
      "Status is what the server finds at the target now: ok, missing, unreadable, workspaceMissing, or unknown (the check took too long).",
      "A pin opens its target the way its oppi:// link does and grants no access of its own.",
      "Changes write the whole list at the revision they read; when another device changed it first, the command reads it again, up to 3 times.",
    ],
    examples: [
      { command: "oppi pin add ~/notebook/plan.md --label Plan" },
      { command: "oppi pin list --json" },
      { command: "oppi pin move Plan --to 1" },
      { command: "oppi pin remove Plan" },
    ],
  },
  {
    path: ["pin", "list"],
    title: "List pins",
    summary: "List the pins in the app's order, with each one's position, id, status, and target.",
    usage: "oppi pin list [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope: revision and pins" }],
    notes: [
      "Status: ok; missing (the session, file, folder, or stream is gone); unreadable (the server may not read it); workspaceMissing; unknown (the check took too long). A web page or a worktree's file always reads ok.",
    ],
    examples: [{ command: "oppi pin list" }],
  },
  {
    path: ["pin", "add"],
    title: "Add a pin",
    summary: "Pin a place the app can show; it appears in Pinned on every paired device.",
    usage: "oppi pin add <target> [--label <text>] [--json]",
    arguments: [
      {
        name: "<target>",
        summary:
          "an oppi:// pane link (session, thread, sessions, file, files, panel, read, browser, stream); an http or https URL; a path to a file or folder in the home folder; or a session id or unique prefix of at least 8 hex characters",
      },
    ],
    flags: [
      {
        name: "--label",
        value: "<text>",
        summary: "the name the app shows, at most 40 characters",
      },
      { name: "--json", summary: "write the standard JSON envelope: the list and pinId" },
    ],
    notes: [
      "A relative path resolves from the current folder. A path outside the home folder cannot be pinned; pin a workspace's file or folder with its oppi://file?workspace=… or oppi://files?workspace=… link.",
      "The server checks the target first: a session, file, folder, or live stream must exist. Git and commit links, links that name a server=, and loopback web pages cannot be pinned.",
      "A link's #L<line> is dropped: a pin names the file. Pinning a place that is already pinned answers that pin and keeps its label.",
    ],
    examples: [
      { command: "oppi pin add ~/notebook --label Notebook" },
      { command: "oppi pin add ./report.html" },
      { command: "oppi pin add https://example.com/status" },
      { command: "oppi pin add 11111111" },
      { command: "oppi pin add 'oppi://files?workspace=ws_123&path=docs'" },
      { command: "oppi pin add oppi://stream/sim --label Simulator" },
    ],
  },
  {
    path: ["pin", "rename"],
    title: "Rename a pin",
    summary: "Set the name the app shows for a pin, in place of its target's own.",
    usage: "oppi pin rename <pin> <label> [--json]",
    arguments: [
      { name: "<pin>", summary: "pin id, label, or unique id prefix" },
      { name: "<label>", summary: "at most 40 characters" },
    ],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi pin rename pin_Ab3 'Release notes'" }],
  },
  {
    path: ["pin", "move"],
    title: "Move a pin",
    summary: "Put a pin at a position in the Pinned list; the others keep their order.",
    usage: "oppi pin move <pin> --to <position> [--json]",
    arguments: [{ name: "<pin>", summary: "pin id, label, or unique id prefix" }],
    flags: [
      {
        name: "--to",
        value: "<position>",
        summary: "1 for the first place, as oppi pin list numbers them",
        required: true,
      },
      { name: "--json", summary: "write the standard JSON envelope" },
    ],
    examples: [{ command: "oppi pin move Notebook --to 1" }],
  },
  {
    path: ["pin", "remove"],
    title: "Remove a pin",
    summary: "Unpin: the pin leaves the Pinned list; its target is untouched.",
    usage: "oppi pin remove <pin> [--json]",
    arguments: [{ name: "<pin>", summary: "pin id, label, or unique id prefix" }],
    flags: [{ name: "--json", summary: "write the standard JSON envelope" }],
    examples: [{ command: "oppi pin remove Notebook" }],
  },
];
