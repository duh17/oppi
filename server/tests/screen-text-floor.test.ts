import { describe, expect, it } from "vitest";
import { metricsPage } from "../plugins/metrics-screen/pages.js";
import { USAGE_SCREEN_PAGE } from "../plugins/usage-screen/pages.js";
import {
  SCREEN_PAGE_MAX_BYTES,
  SCREEN_ROW_FLOOR_MAX,
  screenPageText,
  screenPageToSend,
  screenRowFloor,
} from "../src/shared/plugin-screens.js";
import type { ScreenPage, ScreenRow } from "../src/types.js";

// The text floor: each row kind's plain text, which an app that does not know the kind draws in
// its place and `oppi view show` prints. The stream sends an author's fallback as written, and a
// computed one only for kinds added after the text floor: none of today's eight.

const sent = (page: unknown): ScreenPage => {
  const checked = screenPageToSend(page);
  if (checked.problem !== undefined) throw new Error(checked.problem);
  return checked.page;
};

const onePage = (rows: unknown[], extra: Record<string, unknown> = {}): ScreenPage =>
  ({ title: "Things", sections: [{ id: "main", rows }], ...extra }) as ScreenPage;

describe("screen text floors", () => {
  it("computes each kind's floor as plain text", () => {
    const rows: ScreenRow[] = [
      {
        kind: "item",
        id: "item",
        title: "release",
        subtitle: "Use when releasing.\n@acme/release",
        status: { text: "Enabled", tone: "success" },
        push: "skill/release",
      },
      { kind: "value", id: "value", label: "Status", value: "Connected" },
      { kind: "text", id: "text", text: "https://example.test/mcp", mono: true },
      { kind: "toggle", id: "toggle", label: "Enabled", value: false, action: "enabled" },
      {
        kind: "choice",
        id: "choice",
        label: "Transport",
        value: "stdio",
        options: [
          { value: "http", title: "HTTP" },
          { value: "stdio", title: "Command" },
        ],
      },
      { kind: "button", id: "button", title: "Sign In", action: "login" },
      { kind: "field", id: "field", label: "Name", value: "docs" },
      { kind: "field", id: "secret", label: "Token", value: "sk-not-for-text", input: "secret" },
      { kind: "field", id: "empty", placeholder: "https://…" },
      { kind: "markdown", id: "markdown", markdown: "# Load\n\nCPU is fine." },
    ];
    expect(Object.fromEntries(rows.map((row) => [row.id, screenRowFloor(row)]))).toEqual({
      item: "release · Use when releasing. · @acme/release · Enabled",
      value: "Status: Connected",
      text: "https://example.test/mcp",
      toggle: "Enabled: Off",
      choice: "Transport: Command",
      button: "Sign In",
      field: "Name: docs",
      secret: "Token",
      empty: "https://…",
      markdown: "# Load\n\nCPU is fine.",
    });
  });

  it("drops a live document's front matter from a markdown row's floor", () => {
    const markdown = "---\ncontrols:\n  range: {type: range, default: 24h}\n---\n\n## Load\n\nCPU.";
    expect(screenRowFloor({ kind: "markdown", id: "m", markdown })).toBe("## Load\n\nCPU.");
    // A rule later in the document is not front matter.
    const rule = "Intro\n\n---\n\nmore";
    expect(screenRowFloor({ kind: "markdown", id: "m", markdown: rule })).toBe(rule);
    const usage = screenPageText(USAGE_SCREEN_PAGE);
    expect(usage).not.toContain("controls:");
    expect(usage.split("\n\n")[1]?.startsWith("---")).toBe(false);
  });

  it("clips a long floor at its bound with an ellipsis, never inside a surrogate pair", () => {
    const markdown = "a".repeat(SCREEN_ROW_FLOOR_MAX - 2) + "😀".repeat(10);
    const floor = screenRowFloor({ kind: "markdown", id: "m", markdown });
    expect(floor).toBe(`${"a".repeat(SCREEN_ROW_FLOOR_MAX - 2)}…`);
    const short = "b".repeat(SCREEN_ROW_FLOOR_MAX);
    expect(screenRowFloor({ kind: "text", id: "t", text: short })).toBe(short);
  });

  it("sends today's kinds without computed floors, so built-in pages cost no extra bytes", () => {
    const rows = [
      { kind: "text", id: "t", text: "hello" },
      { kind: "toggle", id: "s", label: "On", value: true, action: "s" },
    ];
    expect(sent(onePage(rows))).toEqual(onePage(rows));
    for (const page of [
      USAGE_SCREEN_PAGE,
      metricsPage({ enabled: true, intervalMs: 30_000 }),
      metricsPage({ enabled: false, intervalMs: 30_000 }),
    ])
      expect([page.title, sent(page)]).toEqual([page.title, page]);
  });

  it("sends the author's fallback, an empty one too, on a row and on the page", () => {
    const page = sent(
      onePage(
        [
          { kind: "text", id: "mine", text: "Started 2 minutes ago", fallback: "Started at 09:41" },
          { kind: "button", id: "quiet", title: "Cancel", action: "cancel", fallback: "" },
        ],
        { fallback: "Build: running" },
      ),
    );
    expect(page.sections[0]?.rows.map((row) => row.fallback)).toEqual(["Started at 09:41", ""]);
    expect(page.fallback).toBe("Build: running");
    expect(screenPageText(page)).toBe("Build: running");
  });

  it("refuses a fallback that is not text, on a row or on the page", () => {
    expect(screenPageToSend(onePage([{ kind: "text", id: "t", text: "x", fallback: 42 }]))).toEqual(
      { problem: "a text row's fallback is wrong" },
    );
    expect(screenPageToSend(onePage([], { fallback: ["x"] }))).toEqual({
      problem: "the page's fallback is not text",
    });
  });

  it("sends a page's note and reads it under the title, refusing one that is not text", () => {
    const note = "A test-only page note.";
    const page = sent(onePage([{ kind: "text", id: "t", text: "Known" }], { note }));
    expect(page.note).toBe(note);
    expect(screenPageText(page)).toBe("Things\nA test-only page note.\n\nKnown");
    expect(screenPageToSend(onePage([], { note: 42 }))).toEqual({
      problem: "the page's note is not text",
    });
    expect(screenPageToSend(onePage([], { note: "" }))).toEqual({
      problem: "the page's note is not text",
    });
  });

  it("budgets the page as sent, the author's fallbacks included", () => {
    const rows = (fallback?: string) =>
      Array.from({ length: 200 }, (_, i) => ({
        kind: "text",
        id: `r${i}`,
        text: "x".repeat(200),
        ...(fallback ? { fallback } : {}),
      }));
    expect(screenPageToSend(onePage(rows())).problem).toBeUndefined();
    expect(screenPageToSend(onePage(rows("y".repeat(200)))).problem).toMatch(
      new RegExp(`^the page is \\d+ bytes; the budget is ${SCREEN_PAGE_MAX_BYTES}$`),
    );
  });

  it("reads a page as text: title, state, the sections a form shows, headers, floors, footers", () => {
    const page = sent({
      title: "Add Server",
      sections: [
        {
          id: "configuration",
          header: "Server",
          rows: [
            { kind: "field", id: "name", label: "Name", value: "docs" },
            {
              kind: "choice",
              id: "transport",
              label: "Transport",
              value: "http",
              options: [
                { value: "http", title: "HTTP" },
                { value: "stdio", title: "Command" },
              ],
            },
          ],
        },
        {
          id: "http",
          when: { field: "transport", is: "http" },
          rows: [{ kind: "field", id: "url", label: "URL", value: "https://example.test/mcp" }],
          footer: "The server's MCP endpoint.",
        },
        {
          id: "stdio",
          when: { field: "transport", is: "stdio" },
          rows: [{ kind: "field", id: "command", label: "Command" }],
        },
      ],
      submit: { title: "Add", action: "add" },
    });
    expect(screenPageText(page)).toBe(
      [
        "Add Server",
        "Server\nName: docs\nTransport: HTTP",
        "URL: https://example.test/mcp\nThe server's MCP endpoint.",
      ].join("\n\n"),
    );
    expect(
      screenPageText({
        title: "MCP Servers",
        state: { kind: "failed", title: "Couldn't Load", message: "Busy." },
        sections: [],
      }),
    ).toBe("MCP Servers\n\nCouldn't Load\nBusy.");
    // A newer server's kind reads as its own fallback, or not at all without one.
    const newer = [
      { kind: "gauge", id: "g", fallback: "CPU: 42%" },
      { kind: "timeline", id: "t" },
      { kind: "text", id: "x", text: "Known" },
    ] as unknown as ScreenRow[];
    expect(screenPageText(onePage(newer))).toBe("Things\n\nCPU: 42%\nKnown");
  });
});

// Rows for running work: an item's `since`, `progress`, `action`, `detail` and `link`, a section's
// `collapsed`, and the page's `summary`.
describe("rows for running work", () => {
  const item = (fields: Record<string, unknown>) => ({
    kind: "item",
    id: "job",
    title: "npm test",
    ...fields,
  });
  const problem = (rows: unknown[], extra: Record<string, unknown> = {}) =>
    screenPageToSend(onePage(rows, extra)).problem;

  it("checks each new item field, and refuses a second place to open", () => {
    expect(problem([item({ since: 1_764_316_800_000, progress: 0.42, link: "oppi://pins" })])).toBe(
      undefined,
    );
    expect(problem([item({ since: -1 })])).toBe("a item row's since is wrong");
    expect(problem([item({ since: "now" })])).toBe("a item row's since is wrong");
    expect(problem([item({ progress: 1.5 })])).toBe("a item row's progress is wrong");
    expect(problem([item({ progress: Number.NaN })])).toBe("a item row's progress is wrong");
    expect(problem([item({ link: "https://example.test/" })])).toBe("a item row's link is wrong");
    // A pane link holds to its own rules.
    expect(problem([item({ link: "oppi://file?path=a.md" })])).toBe("a item row's link is wrong");
    expect(problem([item({ link: "oppi://sessions", push: "list" })])).toBe(
      "an item opens one of push, url, file, link or place",
    );
  });

  it("checks an item's place and past time, and a section's first rows", () => {
    expect(problem([item({ place: "p-orchard", at: 1_764_316_800_000 })])).toBe(undefined);
    expect(problem([item({ place: "p-orchard", placeItem: "i-plan" })])).toBe(undefined);
    expect(problem([item({ place: "p-orchard", push: "list" })])).toMatch(/opens one of/);
    expect(problem([item({ placeItem: "i-plan" })])).toBe("an item's placeItem needs its place");
    expect(problem([item({ at: "today" })])).toBe("a item row's at is wrong");
    expect(problem([item({ at: 1, since: 1 })])).toBe("an item has one of at or since");
    const more = (value: unknown) =>
      screenPageToSend({
        title: "Orchard",
        sections: [{ id: "main", rows: [item({})], more: value }],
      }).problem;
    expect(more({ after: 5, title: "Load more" })).toBe(undefined);
    expect(more({ title: "Load more", page: "p-orchard/sessions/100" })).toBe(undefined);
    expect(more({ after: 5 })).toBe("a section's more needs a title");
    expect(more({ title: "Load more" })).toMatch(/or the page the next are on/);
    expect(more({ title: "Load more", page: "a/b/c/d" })).toBe("a section's more names a page id");
    for (const after of [0, 2.5, "5"])
      expect(more({ after, title: "Load more" })).toBe(
        "a section's more shows a count of rows first",
      );
  });

  it("checks a session's row, and sends its words to an app from before it", () => {
    const session = (fields: Record<string, unknown>) => ({
      kind: "session",
      id: "s-pump",
      title: "Fix the pump",
      at: 1_764_316_800_000,
      ...fields,
    });
    const failed = session({ mark: "failed", reason: "Its sign-in has expired." });
    expect(sent(onePage([failed])).sections[0]?.rows[0]?.fallback).toBe(
      "Fix the pump · Failed · Its sign-in has expired.",
    );
    expect(sent(onePage([session({})])).sections[0]?.rows[0]?.fallback).toBe("Fix the pump");
    expect(problem([session({ at: undefined })])).toBe("a session row's at is missing or wrong");
    expect(problem([session({ mark: "toString" })])).toBe("a session row's mark is wrong");
    expect(problem([session({ mark: "unread", reason: "No" })])).toMatch(/reason says why/);
  });

  it("checks an item's button: an action, a title, and values of text or switches", () => {
    const action = (fields: Record<string, unknown>) =>
      item({ action: { id: "stop", title: "Stop", ...fields } });
    expect(
      problem([
        action({
          values: { job: "test", force: true },
          role: "destructive",
          confirm: { title: "Stop npm test?", message: "Its output is kept.", button: "Stop" },
          disabled: false,
        }),
      ]),
    ).toBe(undefined);
    for (const bad of [
      { values: { job: 1 } },
      { values: ["test"] },
      { role: "primary" },
      { confirm: { title: "Stop?" } },
      { disabled: "yes" },
      { id: "" },
      { title: undefined },
    ])
      expect([bad, problem([action(bad)])]).toEqual([bad, "a item row's action is wrong"]);
    expect(problem([item({ action: "stop" })])).toBe("a item row's action is wrong");
  });

  it("checks an item's swipe actions: one to three item actions, an allowed symbol, one values per id", () => {
    const stop = { id: "stop", title: "Stop", values: { job: "test" }, symbol: "stop" };
    const remove = { id: "remove", title: "Remove", values: { job: "test" }, role: "destructive" };
    expect(
      problem([item({ action: stop, actions: [stop, { ...remove, fullSwipe: false }] })]),
    ).toBe(undefined);
    for (const bad of [
      [],
      [stop, remove, { ...remove, id: "a" }, { ...remove, id: "b" }],
      [{ ...stop, symbol: "not.a.symbol" }],
      [{ ...stop, title: "" }],
      [{ ...stop, fullSwipe: true }],
      stop,
    ])
      expect([bad, problem([item({ actions: bad })])]).toEqual([
        bad,
        "a item row's actions is wrong",
      ]);
    // The server finds an act's values by the row and the action: one id, one set of values.
    const other = { ...stop, values: { job: "dev" } };
    const twice = 'an item names action "stop" twice with different values';
    expect(problem([item({ action: stop, actions: [other] })])).toBe(twice);
    expect(problem([item({ actions: [stop, other] })])).toBe(twice);
    expect(problem([item({ actions: [stop, { ...stop, values: undefined }] })])).toBe(twice);
  });

  it("checks detail rows as rows of the page, one level deep, counted in their section", () => {
    const tail = { kind: "text", id: "job.output", text: "ok", mono: true };
    expect(problem([item({ detail: [tail] })])).toBe(undefined);
    expect(problem([item({ detail: [{ ...tail, mono: "yes" }] })])).toBe(
      "a text row's mono is wrong",
    );
    expect(problem([item({ detail: [{ kind: "gauge", id: "g" }] })])).toBe(
      'row kind "gauge" is not one this server knows',
    );
    expect(problem([item({ detail: [item({ id: "inner", detail: [] })] })])).toBe(
      "a detail row carries no detail of its own",
    );
    expect(problem([item({ detail: tail })])).toBe("a item row's detail is not a list of rows");
    // Ids are the page's: a detail row may not reuse another row's.
    expect(problem([item({ detail: [{ ...tail, id: "other" }] }), { ...tail, id: "other" }])).toBe(
      'row id "other" is used twice',
    );
    const many = Array.from({ length: 199 }, (_, i) => ({ ...tail, id: `line${i}` }));
    expect(problem([item({ detail: many })])).toBe(undefined);
    expect(problem([item({ detail: [...many, { ...tail, id: "more" }] })])).toBe(
      "section main has 201 rows; the budget is 200",
    );
  });

  it("checks a section's fold and the page's summary", () => {
    expect(problem([], { sections: [{ id: "done", collapsed: true, rows: [] }] })).toBe(undefined);
    expect(problem([], { sections: [{ id: "done", collapsed: "yes", rows: [] }] })).toBe(
      "a section's collapsed must be true or false",
    );
    const summary = {
      title: "2 jobs running",
      subtitle: "npm test",
      symbol: "terminal",
      status: { text: "Running", tone: "accent" },
      since: 1_764_316_800_000,
      progress: 0.42,
    };
    expect(problem([], { summary })).toBe(undefined);
    for (const bad of [{ title: "" }, { symbol: "not.a.symbol" }, { progress: 2 }, { since: "1" }])
      expect([bad, problem([], { summary: { ...summary, ...bad } })]).toEqual([
        bad,
        "the page's summary needs a title, and its other fields as an item has them",
      ]);
  });

  it("floors an item with its progress", () => {
    expect(
      screenRowFloor({
        kind: "item",
        id: "job",
        title: "npm test",
        status: { text: "Running" },
        since: 1_764_316_800_000,
        progress: 0.424,
      }),
    ).toBe("npm test · Running · 42%");
  });

  it("reads the summary under the title, and an item's detail rows under it, in the page text", () => {
    const page = sent({
      title: "Background Jobs",
      summary: {
        title: "1 job running",
        subtitle: "npm test",
        status: { text: "Running" },
        progress: 0.42,
      },
      sections: [
        {
          id: "running",
          header: "Running",
          rows: [
            item({
              progress: 0.42,
              action: { id: "stop", title: "Stop", values: { job: "test" } },
              detail: [{ kind: "text", id: "tail", text: "✓ a.test.ts\n❯ b.test.ts", mono: true }],
            }),
          ],
        },
        {
          id: "finished",
          header: "Finished",
          collapsed: true,
          rows: [item({ id: "lint", title: "lint" })],
        },
      ],
    });
    expect(screenPageText(page)).toBe(
      [
        "Background Jobs\n1 job running · npm test · Running · 42%",
        "Running\nnpm test · 42%\n  ✓ a.test.ts\n  ❯ b.test.ts",
        "Finished\nlint",
      ].join("\n\n"),
    );
  });
});

// Collections: the page's switcher and Edit, a section's layout, header menu and reorderable, and
// an item's menu. Older apps ignore every one of them, so none bumps the vocabulary.
describe("collections", () => {
  const item = (id: string, fields: Record<string, unknown> = {}) => ({
    kind: "item",
    id,
    title: id,
    ...fields,
  });
  const section = (fields: Record<string, unknown>) => ({
    id: "docs",
    header: "Docs",
    rows: [item("a")],
    ...fields,
  });
  const problem = (sections: unknown[], extra: Record<string, unknown> = {}) =>
    screenPageToSend({ title: "Groups", sections, ...extra }).problem;
  const switcher = {
    id: "segment",
    options: [
      { id: "all", title: "All", page: "list" },
      { id: "work", title: "Work", page: "segment/work" },
    ],
    selected: "all",
  };

  it("checks a switcher: two or more options with unique ids and page ids, one of them selected", () => {
    expect(problem([], { switcher })).toBeUndefined();
    expect(problem([], { switcher: { ...switcher, selected: "life" } })).toBe(
      "the switcher's selected names none of its options",
    );
    expect(problem([], { switcher: { ...switcher, options: switcher.options.slice(0, 1) } })).toBe(
      "the switcher needs 2 to 24 options",
    );
    const twice = [switcher.options[0], { ...switcher.options[1], id: "all" }];
    expect(problem([], { switcher: { ...switcher, options: twice } })).toBe(
      'switcher option "all" is used twice',
    );
    const deep = [switcher.options[0], { ...switcher.options[1], page: "a/b/c/d" }];
    expect(problem([], { switcher: { ...switcher, options: deep } })).toBe(
      'switcher option "work": the page is too deep',
    );
  });

  it("draws tiles from items only, whose links follow the pin rules", () => {
    const file = "oppi://file?workspace=ws-1&path=logs/test.log";
    expect(
      problem([section({ layout: "tiles", rows: [item("a", { link: file }), item("b")] })]),
    ).toBeUndefined();
    expect(problem([section({ layout: "grid" })])).toBe(
      'section "docs"\'s layout is neither rows nor tiles',
    );
    expect(
      problem([section({ layout: "tiles", rows: [{ kind: "text", id: "t", text: "x" }] })]),
    ).toBe('tiles section "docs" holds rows other than items');
    // A tile previews its place as it shows: another server's, Git, a path out of its root, never.
    for (const [link, words] of [
      ["oppi://git?workspace=ws-1", "link names a route a pin cannot name"],
      [
        "oppi://stream/sim?server=sha256:9f86d081884c7d65",
        "link names a server; a tile opens on its own",
      ],
    ])
      expect(problem([section({ layout: "tiles", rows: [item("a", { link })] })])).toBe(
        `tile "a" ${words}`,
      );
    // As rows, the same item may link anywhere an item may.
    expect(
      problem([
        section({ layout: "rows", rows: [item("a", { link: "oppi://git?workspace=ws-1" })] }),
      ]),
    ).toBeUndefined();
  });

  it("checks menus: actions, pages and submenus, on a heading's collection section and on items", () => {
    const menu = [
      { title: "Rename…", present: "rename/docs" },
      {
        title: "Layout",
        children: [
          { id: "layout", title: "Tiles", values: { layout: "tiles" }, checked: true },
          { id: "layout", title: "Rows", values: { layout: "rows" }, checked: false },
        ],
      },
      { inline: true, children: [{ id: "delete", title: "Delete", role: "destructive" }] },
    ];
    expect(problem([section({ layout: "rows", menu })])).toBeUndefined();
    expect(problem([section({ menu })])).toBe('section "docs"\'s menu needs a layout and a header');
    expect(problem([section({ layout: "rows", header: undefined, menu })])).toBe(
      'section "docs"\'s menu needs a layout and a header',
    );
    const bad: [unknown, string][] = [
      [[], 'section "docs"\'s menu has no entries'],
      [
        [{ title: "Open" }],
        'section "docs"\'s menu has an entry that is not an action, a page or a submenu',
      ],
      [
        [{ title: "Open", push: "a", present: "b" }],
        'section "docs"\'s menu has an entry that is not an action, a page or a submenu',
      ],
      [
        [{ children: [{ id: "x", title: "X" }] }],
        'section "docs"\'s menu has a submenu without a title',
      ],
      [
        [{ id: "x", title: "X", checked: "yes" }],
        'section "docs"\'s menu has an action entry that is wrong',
      ],
      [
        [{ id: "x", title: "X", symbol: "not.a.symbol" }],
        'section "docs"\'s menu\'s symbol "not.a.symbol" is not allowed',
      ],
      [
        [
          {
            title: "1",
            children: [
              {
                title: "2",
                children: [
                  { title: "3", children: [{ title: "4", children: [{ id: "x", title: "X" }] }] },
                ],
              },
            ],
          },
        ],
        'section "docs"\'s menu nests deeper than 3',
      ],
      [
        Array.from({ length: 65 }, (_, i) => ({ id: `a${i}`, title: "A" })),
        'section "docs"\'s menu has more than 64 entries',
      ],
    ];
    for (const [entries, words] of bad)
      expect([entries, problem([section({ layout: "rows", menu: entries })])]).toEqual([
        entries,
        words,
      ]);
    // An item's menu may name one action with other values in each entry (Move to ▸ each group).
    const move = (group: string) => ({ id: "move", title: group, values: { group } });
    expect(
      problem([
        section({
          rows: [item("a", { menu: [{ title: "Move to", children: [move("x"), move("y")] }] })],
        }),
      ]),
    ).toBeUndefined();
    expect(problem([section({ rows: [item("a", { menu: [] })] })])).toBe(
      "an item's menu has no entries",
    );
  });

  it("lets Edit move only item sections, and only on a page with an edit action", () => {
    const edit = { edit: { action: "reorder" } };
    expect(problem([section({ reorderable: true })], edit)).toBeUndefined();
    expect(problem([section({ reorderable: true })])).toBe(
      'section "docs" is reorderable on a page without edit',
    );
    expect(problem([section({})], edit)).toBe("edit needs a reorderable section");
    expect(problem([section({ reorderable: true })], { edit: { action: "" } })).toBe(
      "edit needs an action",
    );
    expect(
      problem([section({ reorderable: true, rows: [{ kind: "text", id: "t", text: "x" }] })], edit),
    ).toBe('reorderable section "docs" holds rows other than items');
    const more = (next: object) =>
      problem([section({ reorderable: true, more: { title: "More", ...next } })], edit);
    expect(more({ after: 1 })).toBeUndefined();
    expect(more({ page: "docs/2" })).toBe('reorderable section "docs" goes on on another page');
  });

  it("reads the switcher, each section's layout, Edit and header menu in the page text", () => {
    const page = sent({
      title: "Groups",
      switcher,
      edit: { action: "reorder" },
      sections: [
        { id: "loose", layout: "tiles", reorderable: true, rows: [item("Example")] },
        {
          id: "reading",
          header: "Reading",
          layout: "rows",
          reorderable: true,
          menu: [
            { title: "Rename…", present: "rename/reading" },
            {
              title: "Layout",
              children: [
                { id: "layout", title: "Tiles", values: { layout: "tiles" } },
                { id: "layout", title: "Rows", values: { layout: "rows" }, checked: true },
              ],
            },
            { inline: true, children: [{ id: "delete", title: "Delete Group" }] },
          ],
          rows: [item("Swift.org", { subtitle: "www.swift.org" })],
        },
      ],
    });
    expect(screenPageText(page)).toBe(
      [
        "Groups\n✓ All · Work",
        "[tiles, reorderable]\nExample",
        "Reading [rows, reorderable]\n⋯ Rename… · Layout ▸ (Tiles · ✓ Rows) · Delete Group\nSwift.org · www.swift.org",
      ].join("\n\n"),
    );
  });
});
