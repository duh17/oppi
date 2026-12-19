import { describe, expect, it } from "vitest";
import type { Extension, PromptInput } from "@earendil-works/pi-durable";
import { DurableAsk } from "../plugins/ask/server.js";
import { POLL_RULE } from "../plugins/background-jobs/jobs.js";
import { DurableBackgroundJobs } from "../plugins/background-jobs/server.js";
import { createDurableSessions } from "../plugins/subagents/server.js";

/**
 * A saved Agent can load a plugin's extension without the plugin's tools (a read-only Agent, or
 * `ask: false`). Its prompt must then carry no guidance for the tools it does not have. A request
 * that offers codemode reaches the plugins' tools from scripts only (`callable`): the guidance
 * then says how a script calls them.
 */
async function render(
  extension: Extension,
  key: string,
  tools: string[],
  scripts: string[] = [],
): Promise<string | undefined> {
  const section = extension.sections?.find((s) => s.key === key);
  if (!section) throw new Error(`${extension.name} has no ${key} section`);
  const named = (names: string[]) => names.map((name) => ({ name }));
  const input = {
    agent: { tools: named(tools), callable: named([...tools, ...scripts]) },
  } as unknown as PromptInput;
  return section.render(input, {} as never);
}

describe("tool guideline sections", () => {
  it("ask guidance appears only when the request reaches ask, with the script call when only scripts do", async () => {
    expect(await render(DurableAsk, "ask-guidelines", ["read", "bash"])).toBeUndefined();
    const direct = await render(DurableAsk, "ask-guidelines", ["read", "ask"]);
    expect(direct).toBeTruthy();
    expect(direct).not.toContain("tools.ask");
    expect(await render(DurableAsk, "ask-guidelines", ["read", "codemode"], ["ask"])).toContain(
      "await tools.ask(",
    );
  });

  it("background guidance names the job tools only when the request reaches them", async () => {
    const bashOnly = await render(DurableBackgroundJobs, "background-jobs", ["read", "bash"]);
    expect(bashOnly).toBeTruthy();
    expect(bashOnly).not.toContain("background_job");
    expect(
      await render(DurableBackgroundJobs, "background-jobs", ["bash", "background_job__start"]),
    ).toContain("or background_job__start");
    expect(
      await render(
        DurableBackgroundJobs,
        "background-jobs",
        ["bash", "codemode"],
        ["background_job__start"],
      ),
    ).toContain("`tools.background_job__start`");
    expect(await render(DurableBackgroundJobs, "background-jobs", ["read"])).toBeUndefined();
  });

  it("either job tool alone carries the rule not to poll", async () => {
    for (const tool of ["bash", "background_job__start"])
      expect(await render(DurableBackgroundJobs, "background-jobs", [tool])).toContain(POLL_RULE);
    expect(
      await render(
        DurableBackgroundJobs,
        "background-jobs",
        ["codemode"],
        ["background_job__start"],
      ),
    ).toContain(POLL_RULE);
  });

  it("subagent guidance appears only when the request reaches the tools, with the script calls when only scripts do", async () => {
    const sessions = createDurableSessions(() => undefined);
    expect(await render(sessions, "sessions", ["read"])).toBeUndefined();
    const direct = await render(sessions, "sessions", ["subagent__spawn", "subagent__wait"]);
    expect(direct).toContain("do not poll");
    expect(direct).not.toContain("tools.subagent__spawn");
    expect(
      await render(sessions, "sessions", ["codemode"], ["subagent__spawn", "subagent__wait"]),
    ).toContain("await tools.subagent__spawn(");
  });
});
