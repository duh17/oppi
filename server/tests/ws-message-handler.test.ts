import { describe, expect, it, vi } from "vitest";

import {
  clearRecordedE2EUIResponses,
  getRecordedE2EUIResponses,
  recordSyntheticE2EUIRequest,
} from "../src/e2e-ui-harness-state.js";
import { VoiceCallController } from "../src/continuous-voice-call.js";
import type { ClientMessage, ServerMessage, Session } from "../src/types.js";
import { WsMessageHandler, type WsMessageHandlerDeps } from "../src/ws-message-handler.js";

interface HandlerHarness {
  handler: WsMessageHandler;
  session: Session;
  sent: ServerMessage[];
  sessions: {
    sendPrompt: ReturnType<typeof vi.fn>;
    sendSteer: ReturnType<typeof vi.fn>;
    sendFollowUp: ReturnType<typeof vi.fn>;
    getMessageQueue: ReturnType<typeof vi.fn>;
    removeQueuedMessage: ReturnType<typeof vi.fn>;
    takeMessageQueue: ReturnType<typeof vi.fn>;
    sendAbort: ReturnType<typeof vi.fn>;
    stopSession: ReturnType<typeof vi.fn>;
    getActiveSession: ReturnType<typeof vi.fn>;
    respondToUIRequest: ReturnType<typeof vi.fn>;
    forwardClientCommand: ReturnType<typeof vi.fn>;
    isSessionConnected: ReturnType<typeof vi.fn>;
    setInactiveSessionModel: ReturnType<typeof vi.fn>;
    subscribe: ReturnType<typeof vi.fn>;
  };
  ensureSessionContextWindow: ReturnType<typeof vi.fn>;
  emitSessionSummary: ReturnType<typeof vi.fn>;
  ownerStop: ReturnType<typeof vi.fn>;
}

function makeSession(id = "s1"): Session {
  const now = Date.now();
  return {
    id,
    workspaceId: "w1",
    status: "ready",
    createdAt: now,
    lastActivity: now,
    messageCount: 0,
    tokens: { input: 0, output: 0 },
    cost: 0,
  };
}

function makeHarness(): HandlerHarness {
  const session = makeSession();
  const sent: ServerMessage[] = [];

  const sessions = {
    sendPrompt: vi.fn(async () => {}),
    sendSteer: vi.fn(async () => {}),
    sendFollowUp: vi.fn(async () => {}),
    getMessageQueue: vi.fn(() => ({ version: 0, steering: [], followUp: [] })),
    removeQueuedMessage: vi.fn(async () => ({ version: 0, steering: [], followUp: [] })),
    takeMessageQueue: vi.fn(async () => ({ version: 0, steering: [], followUp: [] })),
    sendAbort: vi.fn(async () => {}),
    stopSession: vi.fn(async () => {}),
    getActiveSession: vi.fn(() => undefined as Session | undefined),
    respondToUIRequest: vi.fn(() => true),
    forwardClientCommand: vi.fn(async () => {}),
    isSessionConnected: vi.fn(() => true),
    subscribe: vi.fn(() => () => {}),
    setInactiveSessionModel: vi.fn(async (_id: string, model: string) => ({ ...session, model })),
    supportsLiveVoice: vi.fn(() => true),
  };

  const ensureSessionContextWindow = vi.fn((value: Session) => value);
  const emitSessionSummary = vi.fn();
  const ownerStop = vi.fn(async () => {});

  const deps = {
    sessions,
    ensureSessionContextWindow,
    ownerStop,
    getModelCatalog: () => [
      { id: "openai/gpt-6.1-sol", name: "GPT-6.1 Sol", provider: "openai", contextWindow: 272_000 },
    ],
    emitSessionSummary,
  } as unknown as WsMessageHandlerDeps;

  const handler = new WsMessageHandler(deps);

  return {
    handler,
    session,
    sent,
    sessions,
    ensureSessionContextWindow,
    emitSessionSummary,
    ownerStop,
  };
}

function dispatch(harness: HandlerHarness, msg: ClientMessage): Promise<void> {
  return harness.handler.handleClientMessage(harness.session, msg, (outbound) => {
    harness.sent.push(outbound);
  });
}

/** A voice command from a paired phone, the way the bound call stream sends it. */
function voiceCommand(harness: HandlerHarness, msg: ClientMessage): Promise<void> {
  return harness.handler.handleClientMessage(
    harness.session,
    msg,
    (outbound) => {
      harness.sent.push(outbound);
    },
    { connId: "connection-1", authenticatedDeviceId: "paired-device-1" },
  );
}

describe("WsMessageHandler", () => {
  it("rejects legacy raw image prompt transport", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "prompt",
      message: "hello",
      images: [{ data: "base64data", mimeType: "image/png" }],
      clientTurnId: "turn-1",
      requestId: "req-1",
      streamingBehavior: "steer",
    } as unknown as ClientMessage);

    expect(harness.sessions.sendPrompt).not.toHaveBeenCalled();

    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "prompt",
        requestId: "req-1",
        success: false,
        error:
          "Raw base64 image transport is not supported; upload images as chat attachments first",
      },
    ]);
  });

  it("returns command_result failure when prompt handler throws and requestId exists", async () => {
    const harness = makeHarness();
    harness.sessions.sendPrompt.mockRejectedValueOnce(new Error("prompt failed"));

    await dispatch(harness, {
      type: "prompt",
      message: "hello",
      requestId: "req-2",
    });

    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "prompt",
        requestId: "req-2",
        success: false,
        error: "prompt failed",
      },
    ]);
  });

  it("rethrows prompt handler errors when requestId is absent", async () => {
    const harness = makeHarness();
    harness.sessions.sendPrompt.mockRejectedValueOnce(new Error("prompt failed"));

    await expect(
      dispatch(harness, {
        type: "prompt",
        message: "hello",
      }),
    ).rejects.toThrow("prompt failed");

    expect(harness.sent).toEqual([]);
  });

  it("hydrates get_state through ensureSessionContextWindow", async () => {
    const harness = makeHarness();
    const activeSession: Session = {
      ...harness.session,
      model: "openai-codex/gpt-5.3-codex",
      contextWindow: 200000,
    };
    const normalizedSession: Session = {
      ...activeSession,
      contextWindow: 272000,
    };

    harness.sessions.getActiveSession.mockReturnValue(activeSession);
    harness.ensureSessionContextWindow.mockReturnValue(normalizedSession);

    await dispatch(harness, { type: "get_state", requestId: "req-3" });

    expect(harness.sessions.getActiveSession).toHaveBeenCalledWith("s1");
    expect(harness.ensureSessionContextWindow).toHaveBeenCalledWith(activeSession);
    expect(harness.sent).toEqual([
      {
        type: "state",
        session: normalizedSession,
      },
    ]);
  });

  it("returns queue_state and command_result for get_queue", async () => {
    const harness = makeHarness();
    const queue = {
      version: 3,
      steering: [{ id: "q1", message: "steer", createdAt: 1 }],
      followUp: [{ id: "q2", message: "follow", createdAt: 2 }],
    };
    harness.sessions.getMessageQueue.mockReturnValue(queue);

    await dispatch(harness, {
      type: "get_queue",
      requestId: "req-queue-1",
    });

    expect(harness.sessions.getMessageQueue).toHaveBeenCalledWith("s1");
    expect(harness.sent).toEqual([
      { type: "queue_state", queue },
      {
        type: "command_result",
        command: "get_queue",
        requestId: "req-queue-1",
        success: true,
        data: queue,
      },
    ]);
  });

  it("forwards remove by id and returns the current queue", async () => {
    const harness = makeHarness();
    await dispatch(harness, { type: "remove_queued_message", itemId: "q1", requestId: "remove" });
    expect(harness.sessions.removeQueuedMessage).toHaveBeenCalledWith("s1", "q1");
    expect(harness.sent).toContainEqual(
      expect.objectContaining({ command: "remove_queued_message", success: true }),
    );
    expect(harness.sent).toContainEqual(expect.objectContaining({ type: "queue_state" }));
  });

  it("returns withdrawn items separately from authoritative queue state", async () => {
    const harness = makeHarness();
    const withdrawn = {
      version: 1,
      steering: [{ id: "q1", message: "edit", createdAt: 1 }],
      followUp: [],
    };
    harness.sessions.takeMessageQueue.mockResolvedValue(withdrawn);
    await dispatch(harness, { type: "take_queue", requestId: "take" });
    expect(harness.sessions.takeMessageQueue).toHaveBeenCalledWith("s1");
    expect(harness.sent).toContainEqual(
      expect.objectContaining({ command: "take_queue", data: withdrawn }),
    );
    expect(harness.sent).toContainEqual({
      type: "queue_state",
      queue: { version: 0, steering: [], followUp: [] },
    });
  });

  it("reports missing extension UI requests", async () => {
    const harness = makeHarness();
    harness.sessions.respondToUIRequest.mockReturnValueOnce(false);

    await dispatch(harness, {
      type: "extension_ui_response",
      id: "ui-1",
      value: "approved",
      confirmed: true,
      requestId: "req-4",
    });

    expect(harness.sessions.respondToUIRequest).toHaveBeenCalledWith("s1", {
      type: "extension_ui_response",
      id: "ui-1",
      value: "approved",
      confirmed: true,
      cancelled: undefined,
    });

    expect(harness.sent).toEqual([
      {
        type: "error",
        error: "UI request not found: ui-1",
      },
    ]);
  });

  it("records harness extension UI responses without reporting synthetic missing requests", async () => {
    const originalFlag = process.env.OPPI_E2E_UI_HARNESS;
    process.env.OPPI_E2E_UI_HARNESS = "1";
    clearRecordedE2EUIResponses("s1");

    try {
      const harness = makeHarness();
      harness.sessions.respondToUIRequest.mockReturnValueOnce(false);
      recordSyntheticE2EUIRequest("s1", "ui-1");

      await dispatch(harness, {
        type: "extension_ui_response",
        id: "ui-1",
        value: "approved",
        requestId: "req-4",
      });

      expect(getRecordedE2EUIResponses("s1")).toMatchObject([
        {
          type: "extension_ui_response",
          sessionId: "s1",
          id: "ui-1",
          value: "approved",
          requestId: "req-4",
        },
      ]);
      expect(harness.sent).toEqual([]);
    } finally {
      clearRecordedE2EUIResponses("s1");
      if (originalFlag === undefined) {
        delete process.env.OPPI_E2E_UI_HARNESS;
      } else {
        process.env.OPPI_E2E_UI_HARNESS = originalFlag;
      }
    }
  });

  it("routes continuous voice control only for the authenticated stream device", async () => {
    const harness = makeHarness();
    const voiceCalls = new VoiceCallController({ nextCallId: () => "call-1" });
    harness.handler = new WsMessageHandler({
      sessions: harness.sessions as unknown as WsMessageHandlerDeps["sessions"],
      ensureSessionContextWindow: harness.ensureSessionContextWindow,
      voiceCalls,
    });

    const voiceSession = makeSession("voice-1");
    await harness.handler.handleClientMessage(
      voiceSession,
      { type: "voice_call_start", clientCallId: "client-call-1", requestId: "voice-1" },
      (message) => harness.sent.push(message),
      { connId: "connection-1" },
    );
    expect(harness.sent).toEqual([
      expect.objectContaining({
        type: "command_result",
        command: "voice_call_start",
        success: false,
        error: "Continuous voice requires an authenticated paired device",
      }),
    ]);

    harness.sent.length = 0;
    await harness.handler.handleClientMessage(
      voiceSession,
      { type: "voice_call_start", clientCallId: "client-call-1", requestId: "voice-2" },
      (message) => harness.sent.push(message),
      { connId: "connection-1", authenticatedDeviceId: "paired-device-1" },
    );

    expect(harness.sent).toEqual([
      expect.objectContaining({
        type: "voice_call_state",
        callId: "call-1",
        controlSessionId: "voice-1",
        lifecycle: "active",
        frontend: "attached",
        controllerLeaseEpoch: 1,
      }),
      expect.objectContaining({
        type: "command_result",
        command: "voice_call_start",
        requestId: "voice-2",
        success: true,
      }),
    ]);
  });

  it("forwards RPC commands with request IDs", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "set_model",
      provider: "anthropic",
      modelId: "claude-sonnet-4-0",
      requestId: "req-5",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "set_model",
        provider: "anthropic",
        modelId: "claude-sonnet-4-0",
        requestId: "req-5",
      },
      "req-5",
    );
  });

  it("retargets a session without a live runtime instead of failing set_model", async () => {
    const harness = makeHarness();
    harness.sessions.isSessionConnected.mockReturnValue(false);

    await dispatch(harness, {
      type: "set_model",
      provider: "openai",
      modelId: "gpt-6.1-sol",
      requestId: "req-offline",
    });

    expect(harness.sessions.setInactiveSessionModel).toHaveBeenCalledWith(
      "s1",
      "openai/gpt-6.1-sol",
    );
    expect(harness.sessions.forwardClientCommand).not.toHaveBeenCalled();
    expect(harness.emitSessionSummary).toHaveBeenCalledWith(
      expect.objectContaining({ id: "s1", model: "openai/gpt-6.1-sol" }),
    );
    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "set_model",
        requestId: "req-offline",
        success: true,
        data: { provider: "openai", id: "gpt-6.1-sol", name: "GPT-6.1 Sol" },
      },
    ]);
  });

  it("rejects an offline set_model outside the picker catalog without touching the session", async () => {
    const harness = makeHarness();
    harness.sessions.isSessionConnected.mockReturnValue(false);

    await dispatch(harness, {
      type: "set_model",
      provider: "openai-codex",
      modelId: "gpt-6.1-sol",
      requestId: "req-missing",
    });

    expect(harness.sessions.setInactiveSessionModel).not.toHaveBeenCalled();
    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "set_model",
        requestId: "req-missing",
        success: false,
        error:
          'Model "openai-codex/gpt-6.1-sol" is not in the model catalog. Close matches: openai/gpt-6.1-sol',
      },
    ]);
  });

  it("forwards set_model when the session goes live before the offline retarget lands", async () => {
    const harness = makeHarness();
    harness.sessions.isSessionConnected.mockReturnValue(false);
    harness.sessions.setInactiveSessionModel.mockResolvedValueOnce(undefined);

    await dispatch(harness, {
      type: "set_model",
      provider: "openai",
      modelId: "gpt-6.1-sol",
      requestId: "req-race",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sent).toEqual([]);
  });

  it("tells an HTTP caller when the runtime returned without a result instead of an empty success", async () => {
    const harness = makeHarness();

    await harness.handler.handleClientMessage(
      harness.session,
      { type: "compact", requestId: "http-compact" },
      (outbound) => harness.sent.push(outbound),
      { captureRuntimeResult: true },
    );

    expect(harness.sent).toEqual([
      expect.objectContaining({
        type: "command_result",
        command: "compact",
        requestId: "http-compact",
        success: false,
      }),
    ]);
  });

  it("forwards get_commands requests", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "get_commands",
      requestId: "req-commands-1",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "get_commands",
        requestId: "req-commands-1",
      },
      "req-commands-1",
    );
  });

  it("forwards share_session requests", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "share_session",
      requestId: "req-share-1",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "share_session",
        requestId: "req-share-1",
      },
      "req-share-1",
    );
  });

  it("forwards get_fork_messages requests", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "get_fork_messages",
      requestId: "req-forks-1",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "get_fork_messages",
        requestId: "req-forks-1",
      },
      "req-forks-1",
    );
  });

  it("forwards get_session_tree requests", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "get_session_tree",
      filterMode: "no-tools",
      requestId: "req-tree-1",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "get_session_tree",
        filterMode: "no-tools",
        requestId: "req-tree-1",
      },
      "req-tree-1",
    );
  });

  it("returns command_result when passthrough forwarding throws", async () => {
    const harness = makeHarness();
    harness.sessions.forwardClientCommand.mockRejectedValueOnce(
      new Error("Session not active: s1"),
    );

    await dispatch(harness, {
      type: "get_session_tree",
      filterMode: "default",
      requestId: "req-tree-err",
    });

    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "get_session_tree",
        requestId: "req-tree-err",
        success: false,
        error: "Session not active: s1",
      },
    ]);
  });

  it("forwards navigate_tree requests", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "navigate_tree",
      targetId: "entry-42",
      summarize: true,
      customInstructions: "Focus on TODOs",
      replaceInstructions: false,
      label: "Branch summary",
      requestId: "req-navigate-1",
    });

    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledTimes(1);
    expect(harness.sessions.forwardClientCommand).toHaveBeenCalledWith(
      "s1",
      {
        type: "navigate_tree",
        targetId: "entry-42",
        summarize: true,
        customInstructions: "Focus on TODOs",
        replaceInstructions: false,
        label: "Branch summary",
        requestId: "req-navigate-1",
      },
      "req-navigate-1",
    );
  });

  it("returns command_result error for unsupported command types", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "future_command_v99",
      requestId: "req-unknown",
    } as unknown as ClientMessage);

    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "future_command_v99",
        requestId: "req-unknown",
        success: false,
        error: "Unsupported command type: future_command_v99",
      },
    ]);
  });

  it("logs media attach failures with callId, sessionId, and error, then fail-closes", async () => {
    const harness = makeHarness();
    const voiceCalls = new VoiceCallController({ nextCallId: () => "call-attach-fail" });
    const voiceMedia = {
      attach: vi.fn(async () => {
        throw new Error("Create session HTTP 500: boom");
      }),
      detach: vi.fn(async () => {}),
    };
    harness.handler = new WsMessageHandler({
      sessions: harness.sessions as unknown as WsMessageHandlerDeps["sessions"],
      ensureSessionContextWindow: harness.ensureSessionContextWindow,
      voiceCalls,
      voiceMedia: voiceMedia as unknown as WsMessageHandlerDeps["voiceMedia"],
    });

    const lines: string[] = [];
    const stderr = vi.spyOn(process.stderr, "write").mockImplementation(((chunk: unknown) => {
      lines.push(String(chunk));
      return true;
    }) as typeof process.stderr.write);

    try {
      const voiceSession = makeSession("voice-control-1");
      await harness.handler.handleClientMessage(
        voiceSession,
        { type: "voice_call_start", clientCallId: "client-call-1", requestId: "voice-attach-1" },
        (message) => harness.sent.push(message),
        { connId: "connection-1", authenticatedDeviceId: "paired-device-1" },
      );

      expect(harness.sent).toEqual([
        expect.objectContaining({
          type: "command_result",
          command: "voice_call_start",
          requestId: "voice-attach-1",
          success: false,
          error: "Create session HTTP 500: boom",
        }),
      ]);
      expect(voiceCalls.snapshot("call-attach-fail").lifecycle).toBe("ended");
      const payload = lines.join("\n");
      expect(payload).toContain('"event":"ws.voice_media.attach_failed"');
      expect(payload).toContain('"callId":"call-attach-fail"');
      expect(payload).toContain('"sessionId":"voice-control-1"');
      expect(payload).toContain("Create session HTTP 500: boom");
    } finally {
      stderr.mockRestore();
    }
  });

  it("handles stop aliases through sendAbort and emits command_result", async () => {
    const harness = makeHarness();

    await dispatch(harness, {
      type: "stop",
      requestId: "req-6",
    });

    expect(harness.sessions.sendAbort).toHaveBeenCalledWith("s1");
    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "stop",
        requestId: "req-6",
        success: true,
      },
    ]);
  });

  it("emits stop_session command_result failure when the owner's Stop throws", async () => {
    const harness = makeHarness();
    harness.ownerStop.mockRejectedValueOnce(new Error("stop failed"));

    await dispatch(harness, {
      type: "stop_session",
      requestId: "req-7",
    });

    expect(harness.sent).toEqual([
      {
        type: "command_result",
        command: "stop_session",
        requestId: "req-7",
        success: false,
        error: "stop failed",
      },
    ]);
  });

  it("answers a hang-up for a call the server already ended with success, not an error", async () => {
    const harness = makeHarness();
    const voiceCalls = new VoiceCallController({ nextCallId: () => "call-ended" });
    harness.handler = new WsMessageHandler({
      sessions: harness.sessions as unknown as WsMessageHandlerDeps["sessions"],
      ensureSessionContextWindow: harness.ensureSessionContextWindow,
      voiceCalls,
      voiceMedia: {
        attach: vi.fn(async () => {}),
        detach: vi.fn(async () => {}),
      } as unknown as WsMessageHandlerDeps["voiceMedia"],
    });

    await voiceCommand(harness, {
      type: "voice_call_start",
      clientCallId: "client-call-1",
      requestId: "req-start",
    });
    const started = harness.sent.find((message) => message.type === "voice_call_state");
    if (started?.type !== "voice_call_state") throw new Error("no call state");
    const end = {
      type: "voice_call_end" as const,
      callId: started.callId,
      controllerLeaseEpoch: started.controllerLeaseEpoch,
    };
    await voiceCommand(harness, { ...end, requestId: "req-end" });
    harness.sent.length = 0;

    // The phone hangs up again: its start had already failed into an ended call, or a server
    // restart forgot it. Either way the call is over and the phone's hang-up is not an error.
    await voiceCommand(harness, { ...end, requestId: "req-end-again" });

    expect(harness.sent).toEqual([
      expect.objectContaining({
        type: "voice_call_state",
        callId: "call-ended",
        lifecycle: "ended",
      }),
      expect.objectContaining({
        type: "command_result",
        command: "voice_call_end",
        requestId: "req-end-again",
        success: true,
      }),
    ]);
  });

  it("answers a hang-up for a call the server never had with success, not an error", async () => {
    const harness = makeHarness();
    harness.handler = new WsMessageHandler({
      sessions: harness.sessions as unknown as WsMessageHandlerDeps["sessions"],
      ensureSessionContextWindow: harness.ensureSessionContextWindow,
      voiceCalls: new VoiceCallController({ nextCallId: () => "call-1" }),
    });

    await voiceCommand(harness, {
      type: "voice_call_end",
      callId: "call-forgotten",
      controllerLeaseEpoch: 1,
      requestId: "req-end",
    });

    expect(harness.sent).toEqual([
      expect.objectContaining({
        type: "command_result",
        command: "voice_call_end",
        requestId: "req-end",
        success: true,
      }),
    ]);
  });
});
