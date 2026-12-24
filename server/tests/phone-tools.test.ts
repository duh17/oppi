import { afterEach, describe, expect, it, vi } from "vitest";

import { PHONE_CALL_TIMEOUT_MS, type PhoneMcpEvent } from "../src/shared/phone-relay.js";
import { PhoneTools } from "../src/phone-tools.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { PHONE_TOOLS } from "./phone-tools-fixtures.js";

afterEach(() => {
  vi.useRealTimers();
});

/** A hub with one enabled, active phone that answers `initialize` and `tools/list` and holds every call. */
async function phoneThatNeverAnswers() {
  const dataDir = makeTempDir("oppi-phone-tools-unit-");
  const hub = new PhoneTools(
    { getDataDir: () => dataDir, listDevices: () => [{ id: "dev-phone" }] },
    "test",
  );
  const sent: Record<string, unknown>[] = [];
  const link = hub.attach("dev-phone", (event: PhoneMcpEvent) => {
    const message = event.message;
    sent.push(message);
    const reply = (result: unknown): void =>
      queueMicrotask(() =>
        link.frame({ type: "phone_mcp", message: { jsonrpc: "2.0", id: message.id, result } }),
      );
    if (message.method === "initialize")
      reply({
        protocolVersion: (message.params as { protocolVersion: string }).protocolVersion,
        capabilities: { tools: {} },
        serverInfo: { name: "phone", version: "1" },
      });
    else if (message.method === "tools/list") reply({ tools: PHONE_TOOLS });
    return true;
  });
  link.frame({ type: "phone_tools_provider", enabled: true, phase: "active" });
  await vi.waitFor(() => expect(hub.tools()).toEqual(PHONE_TOOLS));
  return { hub, sent };
}

describe("PhoneTools", () => {
  it("fails a call the phone never answers with a typed timeout after 150 s, and tells the phone", async () => {
    const { hub, sent } = await phoneThatNeverAnswers();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    const call = hub.call("calendar_events", {}, { sessionId: "s1" });
    await vi.advanceTimersByTimeAsync(PHONE_CALL_TIMEOUT_MS - 1);
    const early = await Promise.race([call.then(() => "settled"), Promise.resolve("waiting")]);
    expect(early).toBe("waiting");
    await vi.advanceTimersByTimeAsync(1);
    expect(await call).toEqual({
      content: [{ type: "text", text: "The iPhone did not answer within 150 seconds." }],
      structuredContent: {
        error: { code: "timeout", message: "The iPhone did not answer within 150 seconds." },
      },
      isError: true,
    });
    const request = sent.find((message) => message.method === "tools/call");
    expect(sent.at(-1)).toMatchObject({
      method: "notifications/cancelled",
      params: { requestId: request?.id },
    });
  });

  it("never calls a phone whose MCP session failed to initialize, while another phone works", async () => {
    const { hub, sent } = await phoneThatNeverAnswers();
    // A second phone became active later, but refuses `initialize` (and the client's fallback).
    const brokenSent: Record<string, unknown>[] = [];
    const broken = hub.attach("dev-phone", (event: PhoneMcpEvent) => {
      const message = event.message;
      brokenSent.push(message);
      if (message.id !== undefined)
        queueMicrotask(() =>
          broken.frame({
            type: "phone_mcp",
            message: {
              jsonrpc: "2.0",
              id: message.id,
              error: { code: -32603, message: "not ready" },
            },
          }),
        );
      return true;
    });
    broken.frame({ type: "phone_tools_provider", enabled: true, phase: "active" });
    await vi.waitFor(() => expect(broken.readsLargeFrames()).toBe(false));

    void hub.call("calendar_events", {}, { sessionId: "s1" });
    await vi.waitFor(() =>
      expect(sent.some((message) => message.method === "tools/call")).toBe(true),
    );
    expect(brokenSent.some((message) => message.method === "tools/call")).toBe(false);
    hub.dispose();
  });
});
