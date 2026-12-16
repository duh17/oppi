import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage } from "@earendil-works/pi-ai/providers/faux";
import { Subagents } from "../plugins/subagents/contract.js";
import type { DurableHarness } from "../src/durable-harness.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import {
  conversationOf,
  fixture,
  gate,
  installDurableSessionsHooks,
  managers,
  model,
  reports,
  spawnCall,
  until,
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

describe("durable session waking tasks across an idle store sweep", () => {
  it("keeps a reporter waiting on a running child when the store's last hold is released", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK long", name: "Long" });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("RESUMED_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    const harness = await f.harness();
    const reporter = (await harness.snapshot(Subagents, parentConversation, context))?.children
      .Long!.reporter!;
    const widget = (await harness.snapshot(Subagents, parentConversation, context))?.widget!;
    await until(
      async () => (await harness.getTask(reporter, context))?.state.status === "sleeping",
      "the reporter waiting on the child",
    );

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    // Open the parent's store with no attached Session, then release its last hold: the
    // sweep must retire tickers without aborting the reporter that is still waiting to report.
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    const runtime = await (restarted as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    const storeId = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const host = await runtime.openHost(storeId);
    const release = host.retain("test-hold");
    release();
    const reopened = (await host.open()).harness;
    await until(async () => {
      const watcher = await reopened.getTask(widget, context);
      return watcher?.abortRequested === true || watcher?.state.status === "terminal";
    }, "the sweep to retire the pill watcher");
    const kept = await reopened.getTask(reporter, context);
    expect(kept?.abortRequested).toBe(false);
    expect(kept?.state.status).not.toBe("terminal");

    await host.releaseResume();
    await until(
      async () => (await reports(reopened, parentConversation)).length === 1,
      "the resumed child's report",
    );
    expect(await reports(reopened, parentConversation)).toEqual([
      `[session Long (${child.id}) finished, no reply needed] RESUMED_ANSWER`,
    ]);
  });
});
