import { describe, expect, it } from "vitest";
import type { Extension, PromptInput } from "@earendil-works/pi-durable";
import { DurableAsk } from "../plugins/ask/server.js";
import { POLL_RULE } from "../plugins/background-jobs/jobs.js";
import { DurableBackgroundJobs } from "../plugins/background-jobs/server.js";

/**
 * A saved Agent can load a plugin's extension without the plugin's tools (a read-only Agent, or
 * `ask: false`). Its prompt must then carry no guidance for the tools it does not have.
 */
async function render(
  extension: Extension,
  key: string,
  tools: string[],
): Promise<string | undefined> {
  const section = extension.sections?.find((s) => s.key === key);
  if (!section) throw new Error(`${extension.name} has no ${key} section`);
  const input = { agent: { tools: tools.map((name) => ({ name })) } } as unknown as PromptInput;
  return section.render(input, {} as never);
}

describe("tool guideline sections", () => {
  it("ask guidance appears only when the request offers ask", async () => {
    expect(await render(DurableAsk, "ask-guidelines", ["read", "bash"])).toBeUndefined();
    expect(await render(DurableAsk, "ask-guidelines", ["read", "ask"])).toBeTruthy();
  });

  it("background guidance names background_job only when the request offers it", async () => {
    const bashOnly = await render(DurableBackgroundJobs, "background-jobs", ["read", "bash"]);
    expect(bashOnly).toBeTruthy();
    expect(bashOnly).not.toContain("background_job");
    expect(
      await render(DurableBackgroundJobs, "background-jobs", ["bash", "background_job"]),
    ).toContain("background_job");
    expect(await render(DurableBackgroundJobs, "background-jobs", ["read"])).toBeUndefined();
  });

  it("either job tool alone carries the rule not to poll", async () => {
    for (const tool of ["bash", "background_job"])
      expect(await render(DurableBackgroundJobs, "background-jobs", [tool])).toContain(POLL_RULE);
  });
});
