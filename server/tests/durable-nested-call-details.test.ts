import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { Extension, ToolRegistration } from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import { withNestedCallDetails } from "../src/durable-nested-call-details.js";

/** A script's result listing `count` calls, each call's details `size` characters, and the reads. */
async function wrapped(count: number, size: number) {
  const calls = Array.from({ length: count }, (_, index) => ({ id: index + 1, status: "ok" }));
  const codemode = {
    name: "codemode",
    tools: [
      {
        name: CODEMODE_TOOL_NAME,
        execute: async () => ({ output: [], details: { calls } }),
      } as unknown as ToolRegistration,
    ],
  } as Extension;
  let reads = 0;
  const api = {
    taskId: 1,
    snapshot: async () => {
      reads++;
      return { result: { details: { note: "x".repeat(size) } } };
    },
  };
  const tool = withNestedCallDetails(codemode).tools![0]!;
  const result = (await tool.execute({ code: "" } as never, api as never, context)) as {
    details: { calls: Array<{ id: number; details?: unknown }> };
  };
  const rows = result.details.calls;
  return { reads, rows, withDetails: rows.filter((row) => row.details !== undefined).length };
}

describe("script calls' details on the codemode result", () => {
  it("reads at most the 256 calls clients show, and keeps every row", async () => {
    const { reads, rows, withDetails } = await wrapped(300, 10);
    expect(reads).toBe(256);
    expect(rows.map((row) => row.id)).toEqual(Array.from({ length: 300 }, (_, i) => i + 1));
    expect(withDetails).toBe(256);
  });

  it("stops reading once the details budget is spent", async () => {
    // About 6 KB each: five fit in 32 KiB, the sixth does not.
    const { reads, rows, withDetails } = await wrapped(100, 6_000);
    expect(reads).toBe(6);
    expect(rows).toHaveLength(100);
    expect(withDetails).toBe(5);
  });
});
