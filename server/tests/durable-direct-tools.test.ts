import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage } from "@earendil-works/pi-ai/providers/faux";
import { obj } from "@earendil-works/pi-schema";
import {
  AgentDoc,
  Harness,
  createRegistry,
  defineExtension,
  defineTool,
} from "@earendil-works/pi-durable";
import { createCodemodeExtension } from "@earendil-works/pi-durable/codemode";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { syncDirectTools } from "../src/durable-direct-tools.js";
import { fixture, installDurableSessionsHooks, model } from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

const tool = (name: string, callers?: Array<"model" | "tools">) =>
  defineTool({
    name,
    description: name,
    parameters: obj({}),
    ...(callers ? { callers } : {}),
    async execute() {
      return { output: [{ type: "text" as const, text: name }] };
    },
  });

describe("direct tools beside codemode", () => {
  it("offers a model-only tool selected after the conversation's first sync", async () => {
    const f = await fixture(model(async () => fauxAssistantMessage("unused")));
    const sandbox = new CodemodeSandbox();
    const codemode = createCodemodeExtension({ sandbox, models: false });
    const Base = defineExtension({ name: "base-for-test", tools: [tool("lookup")] });
    // As `fresh_start`: only a model's call applies it, so scripts cannot call it.
    const Late = defineExtension({
      name: "late-for-test",
      tools: [tool("hand_off", ["model"])],
    });
    const registry = createRegistry();
    for (const extension of [codemode, Base, Late]) registry.install(extension);
    const harness = await Harness.open(
      await openNodeSqliteStorage(join(f.dir, "direct.sqlite")),
      { models: f.models, registry, settings: { compaction: { enabled: false } } },
      context,
    );
    try {
      const conversation = await harness.createConversation(
        {
          ownership: { kind: "ownerless" },
          agent: {
            model: { provider: "faux", modelId: "faux-1" },
            extensions: [codemode, Base],
            tools: [...(codemode.tools ?? []), ...(Base.tools ?? [])],
            cwd: f.dir,
          },
        },
        context,
      );
      await syncDirectTools(conversation);
      const offered = async () =>
        (await conversation.agent(context)).tools.map((offer) => offer.name);
      expect(await offered()).toEqual(["codemode"]);

      // The owner turns it on, then `/reload` selects it as `selectBoundExtensions` does.
      await conversation.configure({ extensions: { add: [Late] } }, context);
      await conversation.commit(async (tx) => {
        const state = await tx.doc(AgentDoc, conversation.id);
        if (Array.isArray(state.tools)) state.tools.push("hand_off");
      }, context);
      await syncDirectTools(conversation);
      expect(await offered()).toEqual(["codemode", "hand_off"]);
    } finally {
      await harness.close(context);
      await sandbox.close();
    }
  }, 30_000);
});
