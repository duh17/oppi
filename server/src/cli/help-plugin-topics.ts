import type { HelpTopic } from "./help.js";

/** Help for the nouns that read what plugins offer, and draw what documents say: data sources, views, render. */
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
      "Print a page the app draws from this server's plugins (MCP Servers, Skills, Dictation Dictionary, Server Metrics, Usage, a chat's views) as plain text.",
    usage:
      "oppi view show|run <id> … [--scope server|workspace:<id>|session:<id>] [--page <path>] [--json]",
    subcommands: [
      { name: "show", summary: "one page as text" },
      { name: "run", summary: "run one of a page's actions, as a tap in the app does" },
    ],
    examples: [
      { command: "oppi view show oppi.mcp" },
      { command: "oppi view run example-groups move --row p-swift group=g-docs" },
    ],
  },
  {
    path: ["view", "show"],
    title: "Show a view",
    summary:
      "Print one page as text: its title, each section's header and footer, and each row's text, as an app that cannot draw a row shows it.",
    usage:
      "oppi view show <id> [--scope server|workspace:<id>|session:<id>] [--page <path>] [--json]",
    flags: [
      {
        name: "--scope",
        summary:
          "server (default), workspace:<id> for a view with a workspace page, or session:<id> (a unique prefix too) for a chat view and the chat's index, oppi.chat",
      },
      { name: "--page", summary: "the page's path, as a row opens it (default: list)" },
      {
        name: "--json",
        summary:
          "write the standard JSON envelope: id, scope, page, text, and value, the page as the app gets it (row, section and action ids, menu entries' values)",
      },
    ],
    notes: [
      "An unknown id names the ids this server serves; the server menu's pages (oppi.server-metrics, oppi.usage) are among them.",
      "--page takes the path a row opens in the app, such as server/<name> on oppi.mcp; an unknown path says the view has no such page.",
      "A document row prints its Markdown, clipped; a secret field prints its label only.",
      "oppi.chat with --scope session:<id> lists the chat's views as the app's pills do: each enabled chat view whose page has something to show.",
    ],
    examples: [
      { command: "oppi view show oppi.mcp" },
      { command: "oppi view show oppi.mcp --page server/docs" },
      { command: "oppi view show oppi.dictionary --scope workspace:<id>" },
      { command: "oppi view show oppi.chat --scope session:<id>" },
      { command: "oppi view show oppi.skills --json" },
    ],
  },
  {
    path: ["view", "run"],
    title: "Run a view's action",
    summary:
      "Run one of a page's actions as the app's tap does, on the page the server serves now, then print the page as the action left it.",
    usage:
      "oppi view run <id> <action> [<field>=<value> | <field>:=true|false ...] [--row <id> | --section <id>] [--order <json>] [--scope server|workspace:<id>|session:<id>] [--page <path>] [--json]",
    flags: [
      {
        name: "<field>=<value>",
        summary: "input, as a form sends its fields; <field>:=true|false for a switch",
      },
      { name: "--row", summary: "the row whose button, swipe action or menu entry runs it" },
      { name: "--section", summary: "the section whose header menu entry runs it" },
      {
        name: "--order",
        summary:
          'Edit\'s new order, for the page\'s edit action: [{"section":"<id>","items":["<id>", …]}, …]',
      },
      { name: "--scope", summary: "as for show" },
      { name: "--page", summary: "the page the action runs on (default: list)" },
      {
        name: "--json",
        summary: "write the standard JSON envelope: id, scope, page, action, nav, text",
      },
    ],
    notes: [
      "An action a row or a section's menu offers runs only with values one of its entries on --page carries, and is refused on a page that offers no such entry: the input only chooses among them (Move to ▸ each group). Without input, the row's button or swipe action runs.",
      "--order lists ids the page shows, each once, in sections the page lets Edit move; items it leaves out stay where they are.",
      "'oppi view show <id> --json' prints the page with every id and menu entry an action needs.",
      "A failed action prints the plugin's words and exits 1.",
    ],
    examples: [
      { command: "oppi view run example-groups layout --section g-reading layout=tiles" },
      { command: "oppi view run example-groups move --row p-swift group=g-docs" },
      {
        command:
          'oppi view run example-groups reorder --order \'[{"section":"g-docs","items":["p-collection","p-hig"]}]\'',
      },
    ],
  },
  {
    path: ["render"],
    title: "Render a document",
    summary:
      "Check how the app draws a Markdown document: a verdict per chart, table and map, with the app's own reasons, and PNG pages when a connected Oppi app draws it.",
    usage:
      "oppi render <file | -> [--root <dir>] [--width phone|ipad|mac|<points>] [--surface chat|page] [--device <name | id | phone | ipad | mac>] [--pages <1-8>] [--out <dir>] [--timeout <5-30>] [--json] [--no-image]",
    flags: [
      {
        name: "--root",
        summary:
          "the workspace root: relative paths and bare wiki embeds read from it (default: the file's folder, and for bare wiki embeds its git checkout; the working folder for -)",
      },
      {
        name: "--width",
        summary:
          "the window to draw in: phone (393 pt, the default), ipad (744), mac (1024), or a width in points; the app subtracts the surface's own insets",
      },
      {
        name: "--surface",
        summary:
          "chat (a reply in the chat column, the default) or page (a plugin page's Markdown row)",
      },
      {
        name: "--device",
        summary:
          "ask this device only: its name or id, or phone, ipad or mac (default: an iPhone or iPad with Oppi in the foreground, the width's idiom first, else the Mac app; a device whose Draw Previews for Agents is off is never asked)",
      },
      { name: "--pages", summary: "at most this many pages, 1 to 8 (default 4)" },
      {
        name: "--out",
        summary: "write the pages here (default: a folder of its own under the temp folder)",
      },
      { name: "--timeout", summary: "seconds the app may take to draw, 5 to 30 (default 10)" },
      {
        name: "--json",
        summary:
          "print the report as JSON: v, file, picture, renderer, pages, blocks, uncheckedBlocks, controls, links, layouts, pathWarnings, warnings",
      },
      { name: "--no-image", summary: "do not ask for a picture; the report alone" },
    ],
    notes: [
      "The first line says what became of the picture: its pages, the device and how it drew them, or 'picture: none.' and why, naming each device that was passed over. Without a picture the report is the check.",
      "The app draws without asking anyone, off screen; nothing shows on the device.",
      "The device draws in its own theme and text size. An iPhone or iPad picture is exact for both; the Mac app's is labelled Mac text metrics unless --width mac.",
      "Where the app drew a block differently from the checker's verdict, the block says 'checker says <x>, the app drew <y>', and what the app drew counts.",
      "Verdicts: ok draws natively; draws via Vega is valid Vega-Lite outside the native subset, drawn by the app's Vega engine; card shows the app's card (data off the device, over a cap); invalid is broken for every renderer.",
      "A datasource: path is read from the running server, with the document's control defaults; a server that is not reached leaves those paths unchecked, with a warning.",
      "Exits 1 when a block draws as a card or is invalid or a control has an error, 2 for usage; no picture is never a failure.",
    ],
    examples: [
      { command: "oppi render notes/training.md" },
      { command: "oppi render - --root . < reply.md" },
      { command: "oppi render notes/training.md --width ipad --pages 2" },
      { command: "oppi render notes/training.md --json" },
    ],
    usageExitCode: 2,
  },
];
