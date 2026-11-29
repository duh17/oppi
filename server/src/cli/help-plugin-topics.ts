import type { HelpTopic } from "./help.js";

/** Help for the nouns that read what plugins offer: data sources and views. */
export const PLUGIN_HELP_TOPICS: HelpTopic[] = [
  {
    path: ["datasource"],
    title: "Data sources",
    summary:
      "List the data sources this server's plugins offer to charts, tables, maps and audio cards in documents.",
    usage: "oppi datasource list [--json]",
    subcommands: [
      { name: "list", summary: "each enabled data source: path, params, columns (default)" },
    ],
    examples: [{ command: "oppi datasource list" }, { command: "oppi datasource list --json" }],
  },
  {
    path: ["datasource", "list"],
    title: "List data sources",
    summary:
      "Print each enabled data source: the path a document writes, its description, its params (values, default) and its columns.",
    usage: "oppi datasource list [--json]",
    flags: [{ name: "--json", summary: "write the standard JSON envelope, params as JSON Schema" }],
    notes: [
      "A document reads a data source by its path, as a chart's data.url or an embed: datasource:usage/daily.csv?range=7d (a map ends in .geojson, a track the app plays in .audio: ![Jazz](datasource:radio/now.audio)). Params go in the query; a document's control of the same name feeds a param the path leaves out. Columns are the CSV header: the names a chart's fields use.",
      "JSON data: dataSources, as GET /data-sources answers: name, kind (rows|geojson|audio), description, params (JSON Schema), columns, extension.",
      "Only enabled extensions' data sources are listed; 'oppi extensions enable <name>' turns one on.",
      "In the app a document reads its data sources once the person taps Load live data. A read that is refused shows the server's reason in the block's place.",
    ],
    examples: [{ command: "oppi datasource list" }, { command: "oppi datasource list --json" }],
  },
  {
    path: ["view"],
    title: "Views",
    summary:
      "Print a page the app draws from this server's plugins (MCP Servers, Skills, Dictation Dictionary, Server Metrics, Usage) as plain text.",
    usage: "oppi view show <id> [--scope server|workspace:<id>] [--page <path>] [--json]",
    subcommands: [{ name: "show", summary: "one page as text" }],
    examples: [{ command: "oppi view show oppi.mcp" }],
  },
  {
    path: ["view", "show"],
    title: "Show a view",
    summary:
      "Print one page as text: its title, each section's header and footer, and each row's text, as an app that cannot draw a row shows it.",
    usage: "oppi view show <id> [--scope server|workspace:<id>] [--page <path>] [--json]",
    flags: [
      {
        name: "--scope",
        summary: "server (default), or workspace:<id> for a view with a workspace page",
      },
      { name: "--page", summary: "the page's path, as a row opens it (default: list)" },
      { name: "--json", summary: "write the standard JSON envelope: id, scope, page, text" },
    ],
    notes: [
      "An unknown id names the ids this server serves; the server menu's pages (oppi.server-metrics, oppi.usage) are among them.",
      "--page takes the path a row opens in the app, such as server/<name> on oppi.mcp; an unknown path says the view has no such page.",
      "A document row prints its Markdown, clipped; a secret field prints its label only.",
    ],
    examples: [
      { command: "oppi view show oppi.mcp" },
      { command: "oppi view show oppi.mcp --page server/docs" },
      { command: "oppi view show oppi.dictionary --scope workspace:<id>" },
      { command: "oppi view show oppi.skills --json" },
    ],
  },
];
