import { createHash } from "node:crypto";
import { once } from "node:events";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { MOBILE_OUTPUT_GUIDE, oppiAppendSystemPrompt } from "../src/oppi-docs.js";
import { readOppiPromptText } from "../src/oppi-prompt-texts.js";
import { createHostFileRoutes } from "../src/routes/host-files.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createServerResourceRoutes } from "../src/routes/server-resources.js";
import type { RouteContext } from "../src/routes/types.js";
import { makeRawRequest, MockWritableResponse } from "./harness/route-test-helpers.js";

// Oppi's prompt texts (the Mobile Output Guide, the docs and CLI hints) are the owner's to change:
// Oppi's default until a file in the data directory replaces it, edited through
// `/files/current?origin=oppi`, reset by deleting the file.

const roots: string[] = [];
afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function dataDir(): string {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "oppi-prompt-texts-")));
  roots.push(dir);
  writeFileSync(join(dir, "config.json"), '{"token":"secret"}\n');
  return dir;
}

function context(dir: string): RouteContext {
  return { storage: { getDataDir: () => dir } } as unknown as RouteContext;
}

async function currentFile(
  dir: string,
  method: "GET" | "PUT",
  path: string,
  body?: Buffer,
  headers: Record<string, string> = {},
): Promise<MockWritableResponse> {
  const dispatch = createHostFileRoutes(context(dir), createRouteHelpers());
  const res = new MockWritableResponse();
  const finished = once(res, "finish");
  const url = new URL(
    `https://localhost/files/current?${new URLSearchParams({ origin: "oppi", path })}`,
  );
  const req = body ? makeRawRequest(body) : ({} as IncomingMessage);
  req.headers = body ? { "content-length": String(body.length), ...headers } : headers;
  expect(
    await dispatch({ method, path: url.pathname, url, req, res: res as unknown as ServerResponse }),
  ).toBe(true);
  if (!res.writableEnded) await finished;
  return res;
}

async function promptTexts(dir: string, method: "GET" | "DELETE", path: string) {
  const dispatch = createServerResourceRoutes(context(dir), createRouteHelpers());
  const res = new MockWritableResponse();
  const finished = once(res, "finish");
  const url = new URL(`https://localhost${path}`);
  expect(
    await dispatch({
      method,
      path: url.pathname,
      url,
      req: {} as IncomingMessage,
      res: res as unknown as ServerResponse,
    }),
  ).toBe(true);
  if (!res.writableEnded) await finished;
  return { status: res.statusCode, body: JSON.parse(res.body.toString("utf8")) as unknown };
}

describe("Oppi's prompt texts", () => {
  it("shows Oppi's default, edits it as a file, and resets it", async () => {
    const dir = dataDir();
    const listed = await promptTexts(dir, "GET", "/server/prompt-texts");
    expect(listed.body).toMatchObject({
      texts: [
        {
          name: "output-guide",
          path: "prompts/output-guide.md",
          source: "default",
          content: MOBILE_OUTPUT_GUIDE,
        },
        { name: "docs-hint", source: "default" },
        { name: "cli-hint", source: "default" },
      ],
    });

    // A text that is still the default reads as a document the first save creates.
    const missing = await currentFile(dir, "GET", "prompts/output-guide.md");
    expect(missing.statusCode).toBe(200);
    expect(missing.headers["X-Oppi-Creatable"]).toBe("1");
    const mine = Buffer.from("Answer in short paragraphs.\n");
    const created = await currentFile(dir, "PUT", "prompts/output-guide.md", mine, {
      "if-none-match": "*",
    });
    expect(created.statusCode).toBe(200);
    expect(readFileSync(join(dir, "prompts", "output-guide.md")).equals(mine)).toBe(true);
    const read = await currentFile(dir, "GET", "prompts/output-guide.md");
    expect(read.headers.ETag).toBe(`"sha256-${createHash("sha256").update(mine).digest("hex")}"`);

    // Sessions get it in place of Oppi's guide.
    const appends = oppiAppendSystemPrompt({
      target: "host",
      promptHints: undefined,
      workspacePrompt: undefined,
      mobileOutputGuide: true,
      replace: false,
      promptText: (name) => readOppiPromptText(dir, name).content,
    });
    expect(appends).toEqual([{ part: "output-guide", text: mine.toString("utf8") }]);

    const reset = await promptTexts(dir, "DELETE", "/server/prompt-texts/output-guide");
    expect(reset.body).toMatchObject({
      name: "output-guide",
      source: "default",
      content: MOBILE_OUTPUT_GUIDE,
    });
    expect(existsSync(join(dir, "prompts", "output-guide.md"))).toBe(false);
    expect((await promptTexts(dir, "DELETE", "/server/prompt-texts/config")).status).toBe(404);
  });

  it("never reads or writes anything else in the data directory", async () => {
    const dir = dataDir();
    mkdirSync(join(dir, "prompts"));
    writeFileSync(join(dir, "prompts", "other.md"), "other\n");
    for (const path of [
      "config.json",
      "prompts/other.md",
      "prompts/../config.json",
      "/etc/hosts",
    ]) {
      expect((await currentFile(dir, "GET", path)).statusCode).toBe(404);
      const write = await currentFile(dir, "PUT", path, Buffer.from("owned\n"), {
        "if-none-match": "*",
      });
      expect(write.statusCode).toBe(404);
    }
    expect(readFileSync(join(dir, "config.json"), "utf8")).toBe('{"token":"secret"}\n');
  });
});
