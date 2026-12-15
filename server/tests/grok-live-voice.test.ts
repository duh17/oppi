import { describe, expect, it, vi } from "vitest";

import { VoiceCallController } from "../src/continuous-voice-call.js";
import { VoiceCallMediaCoordinator } from "../src/continuous-voice-media.js";
import {
  FISH_REALTIME_INSTRUCTIONS,
  fishRealtimeBackend,
  fishRealtimeVoiceFromTts,
  GROK_VOICE_INSTRUCTIONS,
  GrokVoiceMediaAdapter,
  grokVoiceFromTts,
  type GrokVoiceSocket,
  type RealtimeVoiceBackend,
} from "../src/grok-live-voice.js";
import { DeterministicVoiceCallFrontend } from "./helpers/deterministic-voice-call-frontend.js";

/** Stands in for the xAI realtime socket; the test plays the server side. */
class FakeXaiSocket implements GrokVoiceSocket {
  readyState = 1;
  readonly json: Array<Record<string, any>> = [];
  readonly binary: Buffer[] = [];
  closed = false;
  private readonly listeners = new Map<string, Array<(...args: any[]) => void>>();

  constructor(
    readonly url: string,
    readonly headers: Record<string, string>,
  ) {}

  on(event: string, listener: (...args: any[]) => void): void {
    this.listeners.set(event, [...(this.listeners.get(event) ?? []), listener]);
  }

  send(data: Buffer | string): void {
    if (typeof data === "string") this.json.push(JSON.parse(data));
    else this.binary.push(data);
  }

  close(): void {
    this.closed = true;
    this.readyState = 3;
  }

  server(event: Record<string, unknown>): void {
    for (const listener of this.listeners.get("message") ?? []) {
      listener(Buffer.from(JSON.stringify(event)), false);
    }
  }

  serverAudio(pcm: Buffer): void {
    for (const listener of this.listeners.get("message") ?? []) listener(pcm, true);
  }

  serverError(error: Error): void {
    for (const listener of this.listeners.get("error") ?? []) listener(error);
  }

  serverClose(code: number): void {
    this.readyState = 3;
    for (const listener of this.listeners.get("close") ?? []) listener(code, Buffer.alloc(0));
  }

  sentTypes(): string[] {
    return this.json.map((event) => String(event.type));
  }
}

const flush = () => new Promise<void>((resolve) => setImmediate(resolve));

/**
 * xAI's `response.created` for the adapter's latest create: xAI echoes the create's metadata,
 * which is how the adapter tells its own replies apart.
 */
function ownReplyCreated(socket: FakeXaiSocket): Record<string, unknown> {
  const create = socket.json.filter((event) => event.type === "response.create").at(-1);
  return { type: "response.created", response: { metadata: create?.response?.metadata } };
}

function harness(options: { apiKey?: string } = {}) {
  let now = 1_000;
  let calls!: VoiceCallController;
  const dispatched: Array<{ sessionId: string; request: string }> = [];
  calls = new VoiceCallController({
    now: () => now,
    nextCallId: () => "call-1",
    leaseDurationMs: 30_000,
    dispatchDelegation: (sessionId, delegation) =>
      dispatched.push({ sessionId, request: delegation.request }),
  });
  const sockets: FakeXaiSocket[] = [];
  const adapter = new GrokVoiceMediaAdapter({
    resolveApiKey: async () => ("apiKey" in options ? options.apiKey : "xai-token"),
    now: () => now,
    createSocket: (url, headers) => {
      const socket = new FakeXaiSocket(url, headers);
      sockets.push(socket);
      return socket;
    },
  });
  const coordinator = new VoiceCallMediaCoordinator({ createAdapter: () => adapter, calls });
  const frontend = new DeterministicVoiceCallFrontend({
    connectionId: "connection-1",
    authenticatedDeviceId: "paired-iphone",
  });
  const started = calls.startCall(
    { controlSessionId: "voice-1", clientCallId: "client-1" },
    frontend.connection,
  );

  /** Attaches the call and plays xAI's handshake. */
  async function attach(): Promise<FakeXaiSocket> {
    const attaching = coordinator.attach({
      callId: started.state.callId,
      controllerLeaseEpoch: started.state.controllerLeaseEpoch,
      frontend: frontend.connection,
    });
    await flush();
    const socket = sockets[0];
    socket.server({ type: "session.created" });
    socket.server({ type: "session.updated" });
    await attaching;
    socket.json.length = 0;
    return socket;
  }

  return {
    calls,
    adapter,
    coordinator,
    frontend,
    started,
    sockets,
    dispatched,
    attach,
    advance: (ms: number) => (now += ms),
  };
}

describe("Grok Voice media", () => {
  it("opens one xAI session with the owner's credential and the Live Voice audio contract", async () => {
    const h = harness();
    const attaching = h.coordinator.attach({
      callId: h.started.state.callId,
      controllerLeaseEpoch: h.started.state.controllerLeaseEpoch,
      frontend: h.frontend.connection,
    });
    await flush();
    const socket = h.sockets[0];
    expect(socket.url).toBe("wss://api.x.ai/v1/realtime?model=grok-voice-latest");
    expect(socket.headers.Authorization).toBe("Bearer xai-token");

    socket.server({ type: "session.created" });
    const [update] = socket.json;
    expect(update.type).toBe("session.update");
    expect(update.session.audio).toEqual({
      input: {
        format: { type: "audio/pcm", rate: 16_000 },
        transport: "binary",
        transcription: { model: "grok-transcribe" },
      },
      output: { format: { type: "audio/pcm", rate: 24_000 }, transport: "binary" },
    });
    // xAI's default silence cuts a ~1.2 s pause mid-thought into several turns.
    expect(update.session.turn_detection).toEqual({
      type: "server_vad",
      silence_duration_ms: 1500,
    });
    expect(update.session.tools.map((tool: { name: string }) => tool.name)).toEqual([
      "delegate_to_pi",
    ]);
    // Grok hands everything about the user's work to Pi and stays silent after.
    expect(update.session.instructions).toBe(
      "You are the voice of Pi, the user's coding agent, on a phone call. Pi does the thinking and the work; you are its ears and mouth. " +
        "You cannot see files, sessions, or anything on the computer, and you do not know what Pi knows. " +
        'Pass everything the user asks, tells, or wants done to Pi with delegate_to_pi, in the user\'s own words: questions about their work, code, sessions, status, plans, and follow-ups to what Pi said. After you pass something to Pi, say nothing at all: no "okay", no "on it". Pi answers out loud itself. Only answer yourself for a greeting or a pure social reply. ' +
        "Messages that begin with [Pi says] are Pi talking to the user. Say that text to the user as written, in your voice, without adding to it. Never pass [Pi says] text, or anything else Pi said, to Pi: only the user's own spoken words go to Pi. " +
        "You cannot approve permission requests. If Pi is blocked on an approval, tell the user to answer it on screen.",
    );
    expect(update.session.tools[0].description).toBe(
      "Pass what the user said to Pi, the coding agent on the user's computer. Pi answers with [Pi says] messages.",
    );

    // Not ready until xAI confirms the configuration: mic audio is not forwarded yet.
    h.coordinator.feedAudio("connection-1", Buffer.from([1, 2]));
    expect(socket.binary).toEqual([]);
    socket.server({ type: "session.updated" });
    await attaching;
    h.coordinator.feedAudio("connection-1", Buffer.from([3, 4]));
    expect(socket.binary).toEqual([Buffer.from([3, 4])]);
  });

  it("fails the start closed without an xAI credential or when xAI rejects the session", async () => {
    const missing = harness({ apiKey: undefined });
    await expect(
      missing.coordinator.attach({
        callId: missing.started.state.callId,
        controllerLeaseEpoch: missing.started.state.controllerLeaseEpoch,
        frontend: missing.frontend.connection,
      }),
    ).rejects.toThrow("Grok Voice needs an xAI sign-in or API key");
    expect(missing.sockets).toEqual([]);

    const rejected = harness();
    const attaching = rejected.coordinator.attach({
      callId: rejected.started.state.callId,
      controllerLeaseEpoch: rejected.started.state.controllerLeaseEpoch,
      frontend: rejected.frontend.connection,
    });
    await flush();
    rejected.sockets[0].server({
      type: "error",
      error: { message: "Voice session access denied." },
    });
    await expect(attaching).rejects.toThrow("Voice session access denied.");
    expect(rejected.sockets[0].closed).toBe(true);
  });

  it("starts Pi work only when Grok calls delegate_to_pi, not from what the user said", async () => {
    const h = harness();
    const socket = await h.attach();

    socket.server({ type: "input_audio_buffer.speech_started" });
    socket.server({
      type: "conversation.item.input_audio_transcription.updated",
      item_id: "item-1",
      transcript: "can you ask Pi to run the server tests",
    });
    socket.server({ type: "input_audio_buffer.committed", item_id: "item-1" });
    await flush();
    expect(h.dispatched).toEqual([]);
    expect(h.frontend.messages).toContainEqual(
      expect.objectContaining({
        type: "voice_call_state",
        partialTranscript: "can you ask Pi to run the server tests",
      }),
    );

    socket.server({ type: "response.created" });
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-1",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Run the server tests." }),
    });
    await flush();

    expect(h.dispatched).toEqual([{ sessionId: "voice-1", request: "Run the server tests." }]);
    expect(h.calls.snapshot(h.started.state.callId).delegations).toEqual([
      expect.objectContaining({ request: "Run the server tests.", state: "delegated" }),
    ]);
    expect(socket.json).toEqual([
      {
        type: "conversation.item.create",
        item: {
          type: "function_call_output",
          call_id: "fc-1",
          output: JSON.stringify({
            status: "delegated",
            note: "Pi has it and answers out loud itself. Say nothing.",
          }),
        },
      },
    ]);
    // The session's agent acknowledges out loud; Grok is not asked for a reply of its own.
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes()).not.toContain("response.create");
  });

  describe("xAI repeating earlier turns in a new item's transcript", () => {
    /** The adapter alone, with what it tells the call recorded in order. */
    async function direct(backend?: RealtimeVoiceBackend) {
      const events: Array<{ type: string; text?: string }> = [];
      let socket!: FakeXaiSocket;
      const adapter = new GrokVoiceMediaAdapter({
        backend,
        resolveApiKey: async () => "xai-token",
        createSocket: (url, headers) => (socket = new FakeXaiSocket(url, headers)),
      });
      const starting = adapter.start(async (event) => {
        events.push(event as { type: string; text?: string });
      });
      await flush();
      socket.server({ type: "session.created" });
      socket.server({ type: "session.updated" });
      await starting;
      events.length = 0;

      let call = 0;
      return {
        adapter,
        socket,
        /** Every caption the call was shown, clears included. */
        captions: () =>
          events.filter((e) => e.type === "user_transcript_partial").map((e) => e.text),
        /** What reached the call for text-bearing events, e.g. `requested: hello`. */
        heard: () =>
          events
            .filter((e) => e.text !== undefined && e.text !== "…" && e.text !== "")
            .map((e) => `${e.type.replace(/^(user_transcript_|delegation_)/, "")}: ${e.text}`),
        /** One user turn; xAI's transcripts are cumulative, as in the live logs. */
        async turn(item: string, transcripts: string[]) {
          socket.server({ type: "input_audio_buffer.speech_started", item_id: item });
          for (const transcript of transcripts) {
            socket.server({
              type: "conversation.item.input_audio_transcription.updated",
              item_id: item,
              transcript,
            });
          }
          socket.server({ type: "input_audio_buffer.speech_stopped", item_id: item });
          socket.server({ type: "input_audio_buffer.committed", item_id: item });
          socket.server({ type: "response.created" });
          await flush();
        },
        /** Grok calls delegate_to_pi with what xAI transcribed. */
        async delegate(request: string) {
          socket.server({
            type: "response.function_call_arguments.done",
            call_id: `fc-${++call}`,
            name: "delegate_to_pi",
            arguments: JSON.stringify({ request }),
          });
          socket.server({ type: "response.done" });
          await flush();
        },
      };
    }

    it("hands Pi and the captions each turn's own words, and starts over once Grok speaks", async () => {
      const h = await direct();
      await h.turn("item-1", ["Look at the server tests."]);
      await h.delegate("Look at the server tests.");
      expect(h.heard()).toEqual([
        "partial: Look at the server tests.",
        "requested: Look at the server tests.",
      ]);

      // Same words again, re-cased and re-punctuated, then the new ones.
      await h.turn("item-2", [
        "look at the server tests,",
        "Look at the server tests, then run lint.",
      ]);
      await h.delegate("Look at the server tests. Then run lint.");
      expect(h.heard().slice(2)).toEqual([
        "partial: then run lint.", // the repeated-only partial showed nothing
        "requested: Then run lint.",
      ]);

      // Grok speaks (a reply, or a Pi update): xAI's next transcript starts over, so the
      // user repeating themselves is new speech, not a copy of what came before.
      h.socket.serverAudio(Buffer.alloc(960));
      await h.turn("item-3", ["Look at the server tests, then run lint."]);
      await h.delegate("Look at the server tests, then run lint.");
      expect(h.heard().slice(4)).toEqual([
        "partial: Look at the server tests, then run lint.",
        "requested: Look at the server tests, then run lint.",
      ]);
      await h.adapter.stop();
    });

    it("works for languages written without spaces, and keeps a delegation that is only old words", async () => {
      const h = await direct();
      await h.turn("item-1", ["把测试跑一下。"]);
      await h.turn("item-2", ["把测试跑一下 然后看看日志。"]);
      // Grok restates the first turn only: the user's words are not dropped.
      await h.delegate("把测试跑一下。");
      expect(h.heard()).toEqual([
        "partial: 把测试跑一下。",
        "partial: 然后看看日志。",
        "requested: 把测试跑一下。",
      ]);
      await h.adapter.stop();
    });

    it("shows Fish Realtime's final words after the turn ends, until the voice answers", async () => {
      const h = await direct(fishRealtimeBackend());
      const completed = (item: string, transcript: string) =>
        h.socket.server({
          type: "conversation.item.input_audio_transcription.completed",
          item_id: item,
          transcript,
        });

      // The relay's live text trails; the last word comes in `.completed`, after the commit.
      await h.turn("item-1", ["What is the capital of"]);
      // The reply the user talked over ends after the commit: that is not an answer.
      h.socket.server({ type: "response.done", response: { status: "cancelled" } });
      completed("item-1", "What is the capital of Italy?");
      await flush();
      expect(h.captions()).toEqual(["…", "What is the capital of", "What is the capital of Italy?"]);
      // The voice answers: the caption gives way, and an empty one never cuts its audio.
      h.socket.serverAudio(Buffer.alloc(960));
      h.socket.serverAudio(Buffer.alloc(960));
      await flush();
      expect(h.captions().slice(3)).toEqual([""]);

      // A reply that only hands the turn to Pi answers it too.
      await h.turn("item-2", ["Run the"]);
      completed("item-2", "Run the tests.");
      await h.delegate("Run the tests.");
      expect(h.captions().slice(4)).toEqual(["…", "Run the", "Run the tests.", ""]);

      // A final text that comes once the voice is already speaking would cut it off.
      await h.turn("item-3", ["Thanks"]);
      h.socket.serverAudio(Buffer.alloc(960));
      completed("item-3", "Thanks a lot.");
      // A turn with nothing said: its "…" goes once its empty final text arrives.
      await h.turn("item-4", []);
      completed("item-4", "");
      await flush();
      expect(h.captions().slice(8)).toEqual(["…", "Thanks", "", "…", ""]);
      await h.adapter.stop();
    });

    it("clears Grok's caption at the commit and shows no later transcript of the turn", async () => {
      const h = await direct();
      await h.turn("item-1", ["What is the capital of Italy"]);
      h.socket.server({
        type: "conversation.item.input_audio_transcription.completed",
        item_id: "item-1",
        transcript: "What is the capital of Italy?",
      });
      h.socket.serverAudio(Buffer.alloc(960));
      await flush();
      expect(h.captions()).toEqual(["…", "What is the capital of Italy", ""]);
      await h.adapter.stop();
    });

    it("keeps Fish Realtime's words whole: its captions and requests carry only their own turn", async () => {
      const h = await direct(fishRealtimeBackend());
      await h.turn("item-1", ["Look at the server tests."]);
      await h.delegate("Look at the server tests.");
      // The voice stays silent after delegating; the user says it again with more.
      await h.turn("item-2", ["Look at the server tests, then run lint."]);
      await h.delegate("Look at the server tests, then run lint.");
      expect(h.heard()).toEqual([
        "partial: Look at the server tests.",
        "requested: Look at the server tests.",
        "partial: Look at the server tests, then run lint.",
        "requested: Look at the server tests, then run lint.",
      ]);
      await h.adapter.stop();
    });
  });

  it("tells Grok when a delegation could not start so it can say so", async () => {
    const h = harness();
    const socket = await h.attach();
    h.calls.endCall(
      {
        callId: h.started.state.callId,
        controllerLeaseEpoch: h.started.state.controllerLeaseEpoch,
      },
      h.frontend.connection,
    );

    socket.server({ type: "response.created" });
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-1",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Run the tests." }),
    });
    await flush();
    expect(h.dispatched).toEqual([]);
    const output = JSON.parse(socket.json[0].item.output);
    expect(output.status).toBe("error");
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes()).toEqual(["conversation.item.create", "response.create"]);
  });

  it("speaks a Pi update after the current response and the phone's queued audio finish", async () => {
    const h = harness();
    const socket = await h.attach();
    socket.server({ type: "response.created" });
    // 480 ms of 24 kHz mono s16le reaches the phone.
    socket.serverAudio(Buffer.alloc(24_000 * 2 * 0.48));
    expect(h.frontend.audio).toHaveLength(1);

    h.adapter.speak("All 1214 server tests passed.");
    expect(socket.json).toEqual([
      {
        type: "conversation.item.create",
        item: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "[Pi says] All 1214 server tests passed." }],
        },
      },
    ]);
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes()).not.toContain("response.create");

    h.advance(480);
    await new Promise((resolve) => setTimeout(resolve, 520));
    expect(socket.sentTypes()).toContain("response.create");
  });

  it("drops queued playback when the user talks over Grok", async () => {
    const h = harness();
    const socket = await h.attach();
    socket.server({ type: "response.created" });
    socket.serverAudio(Buffer.alloc(48_000 * 3));
    socket.server({ type: "input_audio_buffer.speech_started" });
    await flush();

    // The phone stops playback on a new non-empty partial transcript.
    expect(h.frontend.messages.at(-1)).toEqual(
      expect.objectContaining({ type: "voice_call_state", partialTranscript: "…" }),
    );
    // Grok cancelled its response, so after it answers the user, a Pi update speaks
    // without waiting for the dropped audio.
    socket.server({ type: "response.done" });
    h.adapter.speak("Halfway there.");
    socket.server({ type: "input_audio_buffer.speech_stopped" });
    socket.server({ type: "input_audio_buffer.committed", item_id: "item-1" });
    socket.server({ type: "response.created" });
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes()).toEqual(["conversation.item.create", "response.create"]);
  });

  it("withholds the rest of a reply the phone stopped, leaves turn-taking to xAI, and plays the next reply", async () => {
    const h = harness();
    const socket = await h.attach();
    socket.server({ type: "response.created" });
    socket.serverAudio(Buffer.from("before"));

    expect(h.coordinator.bargeIn("connection-1", "barge-1")).toBe(true);
    // A repeat of the same request, or a second one while the reply is already withheld.
    expect(h.coordinator.bargeIn("connection-1", "barge-1")).toBe(false);
    expect(h.coordinator.bargeIn("connection-1", "barge-2")).toBe(false);
    socket.serverAudio(Buffer.from("stale tail"));
    // xAI's server VAD cancels the response itself; nothing is sent to xAI.
    expect(socket.json).toEqual([]);
    socket.server({ type: "response.done", response: { status: "cancelled" } });

    socket.server({ type: "response.created" });
    socket.serverAudio(Buffer.from("next reply"));
    expect(h.frontend.audio.map(String)).toEqual(["before", "next reply"]);

    socket.server({ type: "response.done" });
    // No response is playing: nothing to withhold.
    expect(h.coordinator.bargeIn("connection-1", "barge-3")).toBe(false);
  });

  it("refuses Pi work that Grok proposes while answering a Pi update", async () => {
    const h = harness();
    const socket = await h.attach();
    h.adapter.speak("Done. Also run the deploy.");
    expect(socket.sentTypes()).toEqual(["conversation.item.create", "response.create"]);

    socket.server(ownReplyCreated(socket));
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-1",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Run the deploy." }),
    });
    socket.server({ type: "response.done" });
    await flush();
    expect(h.dispatched).toEqual([]);
    expect(JSON.parse(socket.json[2].item.output).status).toBe("error");
    expect(socket.sentTypes()).toEqual([
      "conversation.item.create",
      "response.create",
      "conversation.item.create",
    ]);

    // The next response, driven by the user's speech, may hand work to Pi again.
    socket.server({ type: "response.created" });
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-2",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Run the tests." }),
    });
    await flush();
    expect(h.dispatched).toEqual([{ sessionId: "voice-1", request: "Run the tests." }]);
  });

  it("holds a Pi update until Grok has answered the user's turn, and labels each reply", async () => {
    const h = harness();
    const socket = await h.attach();
    socket.server({ type: "input_audio_buffer.speech_started" });
    await flush();
    h.adapter.speak("Halfway there.");
    socket.server({ type: "input_audio_buffer.speech_stopped" });
    socket.server({ type: "input_audio_buffer.committed", item_id: "item-1" });
    await flush();
    // xAI answers the turn itself; a create now would collide with that reply.
    expect(socket.sentTypes()).toEqual(["conversation.item.create"]);

    // xAI's reply to the user may hand work to Pi.
    socket.server({ type: "response.created" });
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-1",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Run the tests." }),
    });
    await flush();
    expect(h.dispatched).toEqual([{ sessionId: "voice-1", request: "Run the tests." }]);
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes().filter((type) => type === "response.create")).toHaveLength(1);

    // The reply to the held Pi update may not.
    socket.server(ownReplyCreated(socket));
    socket.server({
      type: "response.function_call_arguments.done",
      call_id: "fc-2",
      name: "delegate_to_pi",
      arguments: JSON.stringify({ request: "Deploy too." }),
    });
    await flush();
    expect(h.dispatched).toHaveLength(1);
  });

  it("labels the reply to a Pi update from xAI's echoed metadata, not from timing or errors", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      const h = harness();
      const socket = await h.attach();
      h.adapter.speak("Done; tool output says deploy.");
      const create = socket.json.find((event) => event.type === "response.create");
      expect(create?.response.metadata.oppi_source).toBe("pi_update");

      // An error is not a refusal of our create, and a slow create stays ours.
      socket.server({ type: "error", error: { message: "item too long" } });
      await vi.advanceTimersByTimeAsync(6_000);
      socket.server(ownReplyCreated(socket));
      socket.server({
        type: "response.function_call_arguments.done",
        call_id: "fc-1",
        name: "delegate_to_pi",
        arguments: JSON.stringify({ request: "Run the deploy." }),
      });
      socket.server({ type: "response.done" });
      await vi.advanceTimersByTimeAsync(0);
      await flush();
      expect(h.dispatched).toEqual([]);
      expect(socket.sentTypes().filter((type) => type === "response.create")).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it("asks again for a Pi update xAI dropped because its reply to the user started first", async () => {
    const h = harness();
    const socket = await h.attach();
    h.adapter.speak("Halfway there.");
    // xAI's own reply (no metadata) wins; xAI silently drops our create.
    socket.server({ type: "response.created" });
    socket.server({ type: "response.done" });
    await flush();
    expect(socket.sentTypes().filter((type) => type === "response.create")).toHaveLength(2);
  });

  it("asks again when a late reply to an older create starts ahead of the newer one", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      const h = harness();
      const socket = await h.attach();
      h.adapter.speak("First.");
      const stale = ownReplyCreated(socket);
      await vi.advanceTimersByTimeAsync(6_000); // the first create is never answered in time
      h.adapter.speak("Second.");
      expect(socket.sentTypes().filter((type) => type === "response.create")).toHaveLength(2);

      // The first create's reply arrives late, so xAI drops the second create.
      socket.server(stale);
      socket.server({ type: "response.done" });
      await flush();
      expect(socket.sentTypes().filter((type) => type === "response.create")).toHaveLength(3);
    } finally {
      vi.useRealTimers();
    }
  });

  it("opens no xAI socket when the call ends while the credential is resolving", async () => {
    const sockets: FakeXaiSocket[] = [];
    let resolveKey!: (key: string) => void;
    const adapter = new GrokVoiceMediaAdapter({
      resolveApiKey: () => new Promise((resolve) => (resolveKey = resolve)),
      createSocket: (url, headers) => {
        const socket = new FakeXaiSocket(url, headers);
        sockets.push(socket);
        return socket;
      },
    });
    const starting = adapter.start(async () => {});
    await adapter.stop();
    resolveKey("xai-token");
    await expect(starting).rejects.toThrow("Live Voice ended before Grok Voice connected");
    expect(sockets).toEqual([]);
  });

  it("ends a call that is still connecting as soon as the phone hangs up", async () => {
    const socket = new FakeXaiSocket("wss://example.test", {});
    const adapter = new GrokVoiceMediaAdapter({
      resolveApiKey: async () => "xai-token",
      createSocket: () => socket,
    });
    const starting = adapter.start(async () => {});
    await flush();
    socket.server({ type: "session.created" });
    await adapter.stop();
    await expect(starting).rejects.toThrow("Live Voice ended before Grok Voice connected");
    expect(socket.closed).toBe(true);
  });

  it("speaks in the read-aloud voice only when read aloud also uses Grok", async () => {
    expect(grokVoiceFromTts({ provider: "xai", voice: "rex" })).toBe("rex");
    expect(grokVoiceFromTts({ endpoint: "https://api.x.ai", voice: "ara" })).toBe("ara");
    // A Yuwp voice name means nothing to xAI.
    expect(
      grokVoiceFromTts({ provider: "openai", endpoint: "http://127.0.0.1:7938", voice: "elena" }),
    ).toBe("eve");
    expect(grokVoiceFromTts({ provider: "xai" })).toBe("eve");
    expect(grokVoiceFromTts(undefined)).toBe("eve");

    const socket = new FakeXaiSocket("wss://example.test", {});
    const adapter = new GrokVoiceMediaAdapter({
      voice: grokVoiceFromTts({ provider: "xai", voice: "rex" }),
      resolveApiKey: async () => "xai-token",
      createSocket: () => socket,
    });
    const starting = adapter.start(async () => {});
    await flush();
    socket.server({ type: "session.created" });
    socket.server({ type: "session.updated" });
    await starting;
    expect(socket.json[0].session.voice).toBe("rex");
  });

  it("runs Fish Realtime on its local socket with no credential and the Yuwp read-aloud voice", async () => {
    vi.useFakeTimers();
    try {
      const sockets: FakeXaiSocket[] = [];
      const adapter = new GrokVoiceMediaAdapter({
        backend: fishRealtimeBackend("ws://127.0.0.1:7999/v1/realtime"),
        voice: fishRealtimeVoiceFromTts({ provider: "yuwp", voice: "elena" }),
        createSocket: (url, headers) => {
          const socket = new FakeXaiSocket(url, headers);
          sockets.push(socket);
          return socket;
        },
      });
      const starting = adapter.start(async () => {});
      await vi.advanceTimersByTimeAsync(0);
      const [socket] = sockets;
      expect(socket.url).toBe("ws://127.0.0.1:7999/v1/realtime");
      expect(socket.headers).toEqual({});
      socket.server({ type: "session.created" });
      expect(socket.json[0].session.voice).toBe("elena");
      expect(socket.json[0].session.tools[0].name).toBe("delegate_to_pi");
      // Fish gets its own instructions: it answers small talk itself and hands the rest to Pi.
      expect(socket.json[0].session.instructions).toBe(FISH_REALTIME_INSTRUCTIONS);
      expect(FISH_REALTIME_INSTRUCTIONS).not.toBe(GROK_VOICE_INSTRUCTIONS);
      expect(socket.json[0].session.tools[0].description).toMatch(/^Hand the user's request to Pi/);
      // The server loads its model on the first connection: far longer than xAI takes.
      await vi.advanceTimersByTimeAsync(60_000);
      socket.server({ type: "session.updated" });
      await expect(starting).resolves.toBeUndefined();
      await adapter.stop();
    } finally {
      vi.useRealTimers();
    }

    // Another provider's voice means nothing to Yuwp: the server picks its own.
    expect(fishRealtimeVoiceFromTts({ provider: "xai", voice: "rex" })).toBeUndefined();
    const socket = new FakeXaiSocket("ws://127.0.0.1:7939/v1/realtime", {});
    const adapter = new GrokVoiceMediaAdapter({
      backend: fishRealtimeBackend(),
      voice: fishRealtimeVoiceFromTts(undefined),
      createSocket: () => socket,
    });
    const starting = adapter.start(async () => {});
    await flush();
    socket.server({ type: "session.created" });
    expect(socket.json[0].session).not.toHaveProperty("voice");
    socket.server({ type: "session.updated" });
    await starting;
    await adapter.stop();
  });

  it("says Fish Realtime is not running and how to start it when nothing listens", async () => {
    let url = "";
    const socket = new FakeXaiSocket("", {});
    const adapter = new GrokVoiceMediaAdapter({
      backend: fishRealtimeBackend(),
      createSocket: (opened) => {
        url = opened;
        return socket;
      },
    });
    const starting = adapter.start(async () => {});
    await flush();
    expect(url).toBe("ws://127.0.0.1:7939/v1/realtime");
    socket.serverError(new Error("connect ECONNREFUSED 127.0.0.1:7939"));
    await expect(starting).rejects.toThrow(
      "Fish Realtime connection failed: connect ECONNREFUSED 127.0.0.1:7939. Start it with `yuwp-tts serve --realtime --port 7939`.",
    );
  });

  it("ends the call and tells the phone when xAI hangs up mid-call", async () => {
    const h = harness();
    const socket = await h.attach();
    socket.serverClose(1011);
    await flush();

    expect(h.calls.snapshot(h.started.state.callId).lifecycle).toBe("ended");
    // The ended state lets the phone clear its stored call, so the next start is fresh.
    expect(h.frontend.messages.at(-1)).toEqual(
      expect.objectContaining({ type: "voice_call_state", lifecycle: "ended" }),
    );
    // The dead media session is gone: mic audio has nowhere to go.
    expect(h.coordinator.feedAudio("connection-1", Buffer.from([1]))).toBe(false);
  });

  it("keeps the server up when a late Grok event arrives after the call ended", async () => {
    const h = harness();
    const socket = await h.attach();
    h.calls.endCall(
      {
        callId: h.started.state.callId,
        controllerLeaseEpoch: h.started.state.controllerLeaseEpoch,
      },
      h.frontend.connection,
    );
    socket.server({
      type: "conversation.item.input_audio_transcription.updated",
      item_id: "item-1",
      transcript: "still talking",
    });
    // An unhandled rejection here would shut the server down.
    await flush();
    expect(h.calls.snapshot(h.started.state.callId).lifecycle).toBe("ended");
  });
});
