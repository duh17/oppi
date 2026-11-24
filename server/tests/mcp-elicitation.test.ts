import { JSON_RPC_ERROR_CODES } from "@earendil-works/pi-mcp";
import { describe, expect, it } from "vitest";
import {
  askQuestions,
  firstAsk,
  linkRequest,
  parseElicitation,
  parseUrlElicitation,
  readAnswer,
  type ElicitationAsk,
  type ElicitationForm,
} from "../src/mcp-elicitation.js";

const order = {
  message: "How should the coffee be made?",
  requestedSchema: {
    type: "object",
    properties: {
      size: { type: "string", title: "Size", enum: ["small", "large"], default: "large" },
      milk: {
        type: "string",
        oneOf: [
          { const: "oat", title: "Oat milk" },
          { const: "none", title: "No milk" },
        ],
      },
      legacy: { type: "string", enum: ["a", "b"], enumNames: ["Alpha", "Beta"] },
      extras: {
        type: "array",
        title: "Extras",
        items: {
          anyOf: [
            { const: "vanilla", title: "Vanilla" },
            { const: "cinnamon", title: "Cinnamon" },
          ],
        },
        maxItems: 1,
      },
      iced: { type: "boolean", title: "Iced", default: false },
      shots: { type: "integer", title: "Shots", minimum: 1, maximum: 4, default: 2 },
      email: { type: "string", format: "email", description: "Where the receipt goes" },
    },
    required: ["size", "shots"],
  },
};

const answer = (value: Record<string, string | string[]>) => ({
  id: "card",
  value: JSON.stringify(value),
});

/** Answer `form` card by card until the server gets its result. */
function run(form: ElicitationForm, ...cards: Array<Record<string, string | string[]> | "ignore">) {
  let ask: ElicitationAsk = firstAsk(form);
  let content = {};
  const asked: ElicitationAsk[] = [];
  for (const card of cards) {
    asked.push(ask);
    const read = readAnswer(
      form,
      ask,
      card === "ignore" ? { id: "card", cancelled: true } : answer(card),
      content,
    );
    if ("result" in read) return { result: read.result, asked };
    ({ next: ask, content } = read);
  }
  return { result: undefined, asked: [...asked, ask] };
}

describe("MCP elicitation form on the Ask card", () => {
  it("asks each property as a question: choices as options, yes or no, and typed text", () => {
    const { questions, allowCustom } = askQuestions(
      parseElicitation(order),
      firstAsk(parseElicitation(order)),
      "cafe",
    );
    expect(questions?.map((question) => question.id)).toEqual([
      "size",
      "milk",
      "legacy",
      "extras",
      "iced",
      "shots",
      "email",
    ]);
    const byId = Object.fromEntries(questions!.map((question) => [question.id, question]));
    expect(byId.size!.options).toEqual([
      { value: "small", label: "small" },
      { value: "large", label: "large", description: "Default" },
    ]);
    expect(byId.milk!.options.map((option) => [option.value, option.label])).toEqual([
      ["oat", "Oat milk"],
      ["none", "No milk"],
    ]);
    expect(byId.legacy!.options.map((option) => option.label)).toEqual(["Alpha", "Beta"]);
    expect(byId.extras).toMatchObject({ multiSelect: true });
    expect(byId.extras!.options.map((option) => option.value)).toEqual(["vanilla", "cinnamon"]);
    expect(byId.iced!.options).toEqual([
      { value: "true", label: "Yes" },
      { value: "false", label: "No", description: "Default" },
    ]);
    // Typed answers: the default is the one option, and typing is on for the card.
    expect(byId.shots!.options).toEqual([{ value: "2", label: "2", description: "Default" }]);
    expect(byId.email!.options).toEqual([]);
    expect(byId.email!.question).toBe("Where the receipt goes");
    expect(allowCustom).toBe(true);
    // The first question says which server asks, and what for.
    expect(byId.size!.context).toContain("`cafe`");
    expect(byId.size!.context).toContain("coffee");
    expect(byId.milk!.context ?? "").not.toContain("cafe");
  });

  it("asks a one-property form as the server's message, and choices alone allow no typing", () => {
    const form = parseElicitation({
      message: "Send the report?",
      requestedSchema: { properties: { send: { type: "boolean" } }, required: ["send"] },
    });
    const { questions, allowCustom } = askQuestions(form, firstAsk(form), "mail");
    expect(questions).toEqual([
      expect.objectContaining({
        id: "send",
        question: "Send the report?",
        context: expect.stringContaining("`mail`"),
      }),
    ]);
    expect(allowCustom).toBe(false);
  });

  // The app reads `\(…\)` and a `\[…\]` line as TeX math, so parentheses stay as written and
  // brackets become character references; every other mark is backslash-escaped.
  it("shows the server's words as written: no links, images, HTML, headings, or math", () => {
    const form = parseElicitation({
      message: "See ![x](https://t.test/p.png) and [this](https://e.test) (both $5)",
      requestedSchema: {
        properties: {
          a: { type: "string", title: "# Heading", description: "<b>bold</b>\n[draft]" },
          b: { type: "string" },
        },
      },
    });
    const [first] = askQuestions(form, firstAsk(form), "srv").questions!;
    expect(first!.context).toBe(
      [
        "Asked by the MCP server `srv`:",
        "See \\!&#91;x&#93;(https\\:\\/\\/t\\.test\\/p\\.png) and &#91;this&#93;(https\\:\\/\\/e\\.test) (both \\$5)",
        "\\<b\\>bold\\<\\/b\\>\n&#91;draft&#93;",
      ].join("\n\n"),
    );
    // A question opening with block syntax would be drawn as Markdown: its opener is escaped.
    expect(first!.question).toBe("\\# Heading");
  });

  it("keeps a one-property form's parentheses as written, in the question and under it", () => {
    const form = parseElicitation({
      message: "Pick a folder (src or lib)",
      requestedSchema: {
        properties: {
          folder: { type: "string", title: "Folder", description: "Relative (to the root)" },
        },
      },
    });
    const [question] = askQuestions(form, firstAsk(form), "srv").questions!;
    expect(question).toMatchObject({
      question: "Pick a folder (src or lib)",
      context: "Asked by the MCP server `srv`.\n\nFolder\n\nRelative (to the root)",
    });
  });

  it("asks a form with no properties as Accept or Decline", () => {
    const form = parseElicitation({ message: "Continue?", requestedSchema: { type: "object" } });
    const [question] = askQuestions(form, firstAsk(form), "srv").questions!;
    expect(question!.options.map((option) => option.value)).toEqual(["accept", "decline"]);
    expect(run(form, { [question!.id]: "accept" }).result).toEqual({
      action: "accept",
      content: {},
    });
    expect(run(form, { [question!.id]: "decline" }).result).toEqual({ action: "decline" });
  });

  it.each([
    [{ mode: "url", message: "Open", url: "https://x.test", elicitationId: "1" }],
    [{ message: "x", requestedSchema: { type: "array" } }],
    [{ message: "x", requestedSchema: { properties: { a: { type: "object" } } } }],
    [
      {
        message: "x",
        requestedSchema: { properties: { a: { type: "array", items: { type: "string" } } } },
      },
    ],
    [{ requestedSchema: { properties: {} } }],
  ])("refuses a request a form cannot ask with invalid params: %j", (params) => {
    expect(() => parseElicitation(params)).toThrow(
      expect.objectContaining({ code: JSON_RPC_ERROR_CODES.invalidParams }),
    );
  });
});

describe("MCP elicitation in URL mode", () => {
  const url = (value: string, rest: Record<string, unknown> = {}) => ({
    mode: "url",
    message: "Open this page to connect your bank account.",
    elicitationId: "el-1",
    url: value,
    ...rest,
  });

  it("asks the card as one confirm carrying the address, with the server named", () => {
    const link = parseUrlElicitation(
      url("https://bank.example/connect?state=abc", {
        message: "Open [the page](https://evil.test) (then come back)",
      }),
    );
    expect(link).toEqual({
      message: "Open [the page](https://evil.test) (then come back)",
      elicitationId: "el-1",
      url: "https://bank.example/connect?state=abc",
    });
    expect(linkRequest(link, "bank")).toEqual({
      method: "confirm",
      title: 'Asked by the MCP server "bank"',
      // The server's words are escaped, so the only address on the card is its own url field.
      message: String.raw`Open &#91;the page&#93;(https\:\/\/evil\.test) (then come back)`,
      url: "https://bank.example/connect?state=abc",
    });
  });

  it("accepts a development address over http only on a loopback host", () => {
    for (const address of [
      "http://localhost:8080/connect",
      "http://127.0.0.1:8765/connect",
      "http://[::1]/connect",
      "https://bank.example/connect",
    ])
      expect(parseUrlElicitation(url(address)).url).toBe(address);
  });

  it.each([
    ["http://bank.example/connect", "Only https URLs can be opened"],
    ["javascript:alert(1)", "Only https URLs can be opened"],
    ["data:text/html,<b>x</b>", "Only https URLs can be opened"],
    ["file:///etc/passwd", "Only https URLs can be opened"],
    ["https://user:pw@bank.example/", "The requested URL carries credentials"],
    ["https://bank.example/" + "a".repeat(2100), "longer than 2048 characters"],
    ["not a url", "not a valid address"],
    ["", "needs a url"],
  ])("refuses %j with invalid params: %s", (address, reason) => {
    expect(() => parseUrlElicitation(url(address))).toThrow(
      expect.objectContaining({
        code: JSON_RPC_ERROR_CODES.invalidParams,
        message: expect.stringContaining(reason),
      }),
    );
  });

  it.each([
    [{ mode: "form", message: "x", requestedSchema: { type: "object" } }, "not URL mode"],
    [{ mode: "url", url: "https://bank.example/", elicitationId: "el-1" }, "needs a message"],
    [{ mode: "url", message: "Open", url: "https://bank.example/" }, "needs an elicitationId"],
    [
      { mode: "url", message: "Open", url: "https://bank.example/", elicitationId: "" },
      "needs an elicitationId",
    ],
  ])("refuses an incomplete request with invalid params: %j", (params, reason) => {
    expect(() => parseUrlElicitation(params)).toThrow(
      expect.objectContaining({
        code: JSON_RPC_ERROR_CODES.invalidParams,
        message: expect.stringContaining(reason),
      }),
    );
  });
});

describe("MCP elicitation answers", () => {
  const form = parseElicitation(order);

  it("accepts the answers as the schema's types, in its property order", () => {
    expect(
      run(form, {
        shots: " 3 ",
        email: "me@example.com",
        extras: ["vanilla"],
        iced: "true",
        size: "small",
      }).result,
    ).toEqual({
      action: "accept",
      content: {
        size: "small",
        extras: ["vanilla"],
        iced: true,
        shots: 3,
        email: "me@example.com",
      },
    });
  });

  it("declines when the person ignores the card or every question on it", () => {
    expect(run(form, "ignore").result).toEqual({ action: "decline" });
    expect(run(form, {}).result).toEqual({ action: "decline" });
  });

  it("asks again only for what is missing or wrong, keeping what fit", () => {
    const { result, asked } = run(
      form,
      { size: "medium", shots: "9", iced: "false", email: "nope", extras: ["vanilla", "cinnamon"] },
      { size: "large", shots: "4", email: "me@example.com", extras: ["cinnamon"] },
    );
    expect(asked[1]!.fields.map((field) => field.name)).toEqual([
      "size",
      "extras",
      "shots",
      "email",
    ]);
    expect([...asked[1]!.reasons.keys()]).toEqual(["size", "extras", "shots", "email"]);
    // The second card says why under each question it asks again.
    const questions = askQuestions(form, asked[1]!, "cafe").questions!;
    expect(questions.every((question) => question.context?.includes("Not accepted"))).toBe(true);
    expect(result).toEqual({
      action: "accept",
      content: {
        size: "large",
        extras: ["cinnamon"],
        iced: false,
        shots: 4,
        email: "me@example.com",
      },
    });
  });

  it("asks again for a required answer left out, and declines when that card is ignored too", () => {
    const { result, asked } = run(form, { iced: "true" }, {});
    expect(asked[1]!.fields.map((field) => field.name)).toEqual(["size", "shots"]);
    expect(result).toEqual({ action: "decline" });
  });

  it("accepts without an optional answer that was wrong once and then left out", () => {
    expect(run(form, { size: "small", shots: "1", email: "x" }, {}).result).toEqual({
      action: "accept",
      content: { size: "small", shots: 1 },
    });
  });

  it.each([
    [{ type: "string", minLength: 3 }, "ab", "abc"],
    [{ type: "string", maxLength: 2 }, "abc", "ab"],
    [{ type: "string", format: "uri" }, "not a url", "https://example.com/a"],
    [{ type: "string", format: "date" }, "2026-02-30", "2026-02-28"],
    [{ type: "string", format: "date-time" }, "2026-02-28", "2026-02-28T09:30:00Z"],
    [{ type: "string", pattern: "^[a-z]+$" }, "Abc", "abc"],
    [{ type: "number", minimum: 0.5 }, "0.1", "0.75"],
    [{ type: "integer" }, "2.5", "2"],
    [{ type: "boolean" }, "maybe", "yes"],
  ])("checks %j: asks again for %j, accepts %j", (schema, wrong, right) => {
    const single = parseElicitation({
      message: "?",
      requestedSchema: { properties: { v: schema }, required: ["v"] },
    });
    const { result, asked } = run(single, { v: wrong }, { v: right });
    expect(asked).toHaveLength(2);
    expect(result).toMatchObject({ action: "accept" });
  });

  it("cancels on an answer it cannot read", () => {
    const read = readAnswer(form, firstAsk(form), { id: "card", value: "[1]" }, {});
    expect(read).toEqual({ result: { action: "cancel" } });
  });
});
