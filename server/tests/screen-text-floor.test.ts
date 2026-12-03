import { describe, expect, it } from "vitest";
import { metricsPage } from "../plugins/metrics-screen/pages.js";
import { USAGE_SCREEN_PAGE } from "../plugins/usage-screen/pages.js";
import {
  SCREEN_PAGE_MAX_BYTES,
  SCREEN_ROW_FLOOR_MAX,
  screenPageText,
  screenPageToSend,
  screenRowFloor,
} from "../src/plugin-screens.js";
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
// `collapsed`, the page's `summary`, and `tiles`, the first kind newer than the text floor.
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
      "an item opens one of push, url, file or link",
    );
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
    expect(problem([item({ action: stop, actions: [stop, remove] })])).toBe(undefined);
    for (const bad of [
      [],
      [stop, remove, { ...remove, id: "a" }, { ...remove, id: "b" }],
      [{ ...stop, symbol: "not.a.symbol" }],
      [{ ...stop, title: "" }],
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

  it("checks a tiles row's places by the pin rules: a stream too, never another server or Git", () => {
    const tiles = (items: unknown) => ({ kind: "tiles", id: "places", items });
    const file = { id: "log", link: "oppi://file?workspace=ws-1&path=logs/test.log", title: "Log" };
    expect(problem([tiles([file, { id: "sim", link: "oppi://stream/sim" }])])).toBe(undefined);
    expect(problem([tiles([])])).toBe("a tiles row needs items");
    expect(problem([tiles([file, file])])).toBe('tile id "log" is used twice');
    expect(problem([tiles([{ id: "x", link: "https://example.test/" }])])).toBe(
      'tile "x" link is not an oppi:// pane link',
    );
    expect(problem([tiles([{ id: "x", link: "oppi://git?workspace=ws-1" }])])).toBe(
      'tile "x" link names a route a pin cannot name',
    );
    expect(
      problem([tiles([{ id: "x", link: "oppi://stream/sim?server=sha256:9f86d081884c7d65" }])]),
    ).toBe('tile "x" link names a server; a tile opens on its own');
    expect(
      problem([tiles([{ id: "x", link: "oppi://file?workspace=ws-1&path=../secret" }])]),
    ).toMatch(/^tile "x" link: A workspace file pin names a path inside the checkout/);
    expect(problem([tiles([{ ...file, title: "" }])])).toBe(`tile "log"'s title is empty`);
  });

  it("floors an item with its progress, and sends a tiles row's floor with it", () => {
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
    const tiles = {
      kind: "tiles" as const,
      id: "places",
      items: [
        { id: "log", link: "oppi://file?workspace=ws-1&path=logs/test.log", title: "Test log" },
        { id: "sim", link: "oppi://stream/sim" },
      ],
    };
    const floor = "Test log · oppi://stream/sim";
    // Sent with the row, inside an item's detail too; an author's own, an empty one included, wins.
    const page = sent(onePage([tiles, item({ detail: [{ ...tiles, id: "inner" }] })]));
    expect(page.sections[0]?.rows[0]).toEqual({ ...tiles, fallback: floor });
    expect(page.sections[0]?.rows[1]).toMatchObject({ detail: [{ id: "inner", fallback: floor }] });
    expect(sent(onePage([{ ...tiles, fallback: "" }])).sections[0]?.rows[0]?.fallback).toBe("");
  });

  it("budgets a tiles row with the floor it sends", () => {
    const tiles = {
      kind: "tiles",
      id: "places",
      items: Array.from({ length: 6 }, (_, i) => ({
        id: `t${i}`,
        link: `oppi://file?workspace=ws-1&path=out/${i}.log`,
        title: "x".repeat(60),
      })),
    };
    // Padding that leaves the page, as written, 100 bytes under budget; the floor is ~300 more.
    const page = (pad: number, fallback?: string) =>
      onePage([
        { kind: "text", id: "pad", text: "p".repeat(pad) },
        { ...tiles, ...(fallback === undefined ? {} : { fallback }) },
      ]);
    const written = Buffer.byteLength(JSON.stringify(page(0)));
    const pad = SCREEN_PAGE_MAX_BYTES - 100 - written;
    expect(Buffer.byteLength(JSON.stringify(page(pad)))).toBe(SCREEN_PAGE_MAX_BYTES - 100);
    expect(screenPageToSend(page(pad)).problem).toMatch(
      /^the page is \d+ bytes; the budget is 65536$/,
    );
    expect(screenPageToSend(page(pad, "")).problem).toBeUndefined();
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
