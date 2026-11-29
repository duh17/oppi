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
