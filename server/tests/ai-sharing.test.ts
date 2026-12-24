import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from "vitest";
import type { Api, Model } from "@earendil-works/pi-ai";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";

import {
  modelRecipient,
  readAiSharing,
  requireSharing,
  sharedModels,
  sharingCovers,
  voiceRecipient,
  type RequestModels,
} from "../src/shared/ai-sharing.js";
import { DictationManager } from "../src/dictation-manager.js";
import type { DictationServerMessage } from "../src/dictation-types.js";
import { SessionInputCoordinator } from "../src/session-input.js";
import { listSideModels } from "../src/side-models.js";
import type { AiSharing } from "../src/shared/types/protocol.js";
import type { SttProvider } from "../src/stt-provider.js";
import type { ClientMessage, ServerMessage, Session } from "../src/types.js";
import { WsMessageHandler, type WsMessageHandlerDeps } from "../src/ws-message-handler.js";

const model = (fields: Partial<Model<Api>>): Model<Api> =>
  ({
    id: "m",
    name: "M",
    provider: "lab",
    api: "openai-completions",
    baseUrl: "https://a.example.com/v1",
    ...fields,
  }) as Model<Api>;

/** A runtime whose providers sign in with `auth`; `fails` stands for one that cannot. */
const runtime = (
  auth?: { baseUrl?: string; env?: Record<string, string> } | "fails",
): RequestModels & { getAuth: ReturnType<typeof vi.fn> } => ({
  isUsingOAuth: () => auth !== undefined,
  getAuth: vi.fn(async () => {
    if (auth === "fails") throw new Error("sign-in refresh failed");
    return { auth: { apiKey: "k", baseUrl: auth?.baseUrl }, env: auth?.env };
  }),
});

const lab = (...hosts: string[]): AiSharing => ({
  providers: [{ id: "lab", ...(hosts.length ? { hosts } : {}) }],
});
const NOTHING: AiSharing = { providers: [] };

describe("where a model's requests go", () => {
  beforeEach(() => {
    vi.stubEnv("AZURE_OPENAI_BASE_URL", undefined);
    vi.stubEnv("AZURE_OPENAI_RESOURCE_NAME", undefined);
  });
  afterEach(() => vi.unstubAllEnvs());

  it.each([
    ["its base URL", model({}), runtime(), "a.example.com"],
    ["this computer", model({ baseUrl: "http://127.0.0.1:8080/v1" }), runtime(), "localhost"],
    [
      "the address the sign-in names",
      model({ provider: "github-copilot", baseUrl: "https://api.individual.githubcopilot.com" }),
      runtime({ baseUrl: "https://api.business.githubcopilot.com" }),
      "api.business.githubcopilot.com",
    ],
    ["nowhere known, for a sign-in that fails", model({}), runtime("fails"), undefined],
    [
      "Azure's resource over the listed address",
      model({ provider: "azure", api: "azure-openai-responses" }),
      runtime({ env: { AZURE_OPENAI_RESOURCE_NAME: "mine" } }),
      "mine.openai.azure.com",
    ],
    [
      "Azure's base URL over its resource",
      model({ provider: "azure", api: "openai-completions" }),
      runtime({
        env: {
          AZURE_OPENAI_BASE_URL: "https://proxy.example.com/openai/v1",
          AZURE_OPENAI_RESOURCE_NAME: "mine",
        },
      }),
      "proxy.example.com",
    ],
    [
      "nowhere known, for Azure without settings",
      model({ provider: "azure", api: "azure-openai-responses", baseUrl: "" }),
      runtime({}),
      undefined,
    ],
    [
      "one Bedrock, whatever the region",
      model({ baseUrl: "https://bedrock-runtime.eu-west-1.amazonaws.com" }),
      runtime(),
      "bedrock-runtime.amazonaws.com",
    ],
    [
      "a Bedrock proxy by its own name",
      model({ baseUrl: "https://bedrock.example.com" }),
      runtime(),
      "bedrock.example.com",
    ],
    [
      "nowhere known, for a template",
      model({ baseUrl: "https://{location}-aiplatform.googleapis.com" }),
      runtime(),
      undefined,
    ],
  ])("is %s", async (_name, listed, models, host) => {
    expect((await modelRecipient(models, listed)).host).toBe(host);
  });

  it("asks for a key only where it says the address: resolving one can run a command", async () => {
    const models = { ...runtime({}), isUsingOAuth: () => false };
    await modelRecipient(models, model({}));
    expect(models.getAuth).not.toHaveBeenCalled();
  });
});

describe("a sign-in that takes too long", () => {
  afterEach(() => vi.restoreAllMocks());

  it("sends nothing, and says to try again instead of asking about another host", async () => {
    const copilot = model({
      provider: "github-copilot",
      baseUrl: "https://api.individual.githubcopilot.com",
    });
    vi.spyOn(AbortSignal, "timeout").mockReturnValue(AbortSignal.abort());
    const slow = runtime("fails");
    const recipient = modelRecipient(slow, copilot);
    await expect(recipient).rejects.toThrow("GitHub Copilot is taking too long to sign in");
    await expect(recipient).rejects.not.toHaveProperty("code");
    // A title or a suggestion goes to the chat's own provider meanwhile.
    expect(await sharedModels(slow, { providers: [{ id: "github-copilot" }] })(copilot)).toBe(
      false,
    );

    const sent: ServerMessage[] = [];
    const forwardClientCommand = vi.fn();
    const handler = new WsMessageHandler({
      sessions: { forwardClientCommand, modelRecipient: () => modelRecipient(slow, copilot) },
    } as unknown as WsMessageHandlerDeps);
    await handler.handleClientMessage(
      { id: "s1" } as Session,
      { type: "compact", requestId: "r1", sharing: NOTHING },
      (reply) => sent.push(reply),
    );
    expect(forwardClientCommand).not.toHaveBeenCalled();
    expect(sent).toEqual([
      {
        type: "command_result",
        command: "compact",
        requestId: "r1",
        success: false,
        error: expect.stringContaining("Try again"),
      },
    ]);
  });
});

describe("what a permission covers", () => {
  const recipient = {
    provider: "lab",
    name: "Lab",
    destination: { kind: "cloud", name: "Lab" },
  } as const;
  const at = (host: string) => ({ ...recipient, host });

  it.each([
    ["the provider at an allowed host", lab("a.example.com"), at("a.example.com"), true],
    ["the provider at another host", lab("a.example.com"), at("b.example.com"), false],
    [
      "one of several allowed hosts",
      lab("a.example.com", "b.example.com"),
      at("b.example.com"),
      true,
    ],
    ["a provider allowed without a host", lab(), at("b.example.com"), true],
    ["a host the server does not know", lab("a.example.com"), recipient, true],
    ["another provider", { providers: [{ id: "other" }] }, at("a.example.com"), false],
    ["nothing", NOTHING, at("a.example.com"), false],
  ])("%s", (_name, sharing, to, covered) => {
    expect(sharingCovers(sharing, to)).toBe(covered);
    if (covered) return expect(() => requireSharing(sharing, to)).not.toThrow();
    expect(() => requireSharing(sharing, to)).toThrow(
      expect.objectContaining({ code: "ai_sharing_required", required: to }),
    );
  });

  it("checks nothing that no app sent, and a voice service by its target", () => {
    expect(() => requireSharing(undefined, at("b.example.com"))).not.toThrow();
    const proxy = voiceRecipient("dictation", "wss://proxy.example.com")!;
    expect(sharingCovers({ providers: [], dictation: ["xAI"] }, proxy)).toBe(false);
    expect(sharingCovers({ providers: [], liveVoice: [proxy.target] }, proxy)).toBe(false);
    expect(sharingCovers({ providers: [], dictation: [proxy.target] }, proxy)).toBe(true);
  });

  it.each([
    null,
    [],
    {},
    { providers: "lab" },
    { providers: [{}] },
    { providers: [{ id: 1 }] },
    { providers: [{ id: "lab", hosts: "a" }] },
    { providers: [], dictation: [1] },
  ])("a malformed one is refused, never read as no `sharing`: %j", (value) => {
    expect(() => readAiSharing(value)).toThrow("Invalid payload");
  });
});

describe("a turn is checked before anything of it is kept", () => {
  it.each(["prompt", "steer", "follow_up"] as const)("%s", async (kind) => {
    const sendCommand = vi.fn();
    const beginTurnIntent = vi.fn(() => ({ duplicate: false }));
    const resolveWorkspaceRoot = vi.fn(() => "/tmp");
    const active = {
      session: { id: "s1", status: kind === "prompt" ? "ready" : "busy" } as Session,
      sdkBackend: { isStreaming: kind !== "prompt" },
      turnCache: undefined,
    };
    const coordinator = new SessionInputCoordinator({
      config: { dataDir: tmpdir() } as never,
      getActiveSession: () => active as never,
      modelRecipient: async () => modelRecipient(runtime(), model({})),
      turnCoordinator: {
        beginTurnIntent,
        isDuplicateTurnIntent: () => false,
        markTurnDispatched: vi.fn(),
      },
      sendCommand,
      resolveWorkspaceRoot,
    });
    const send = (opts: { sharing?: AiSharing; attachments?: never[] }) =>
      kind === "prompt"
        ? coordinator.sendPrompt("s1", "hello", opts)
        : kind === "steer"
          ? coordinator.sendSteer("s1", "hello", opts)
          : coordinator.sendFollowUp("s1", "hello", opts);

    await expect(send({ sharing: lab("b.example.com") })).rejects.toMatchObject({
      code: "ai_sharing_required",
      required: { provider: "lab", host: "a.example.com" },
    });
    expect(beginTurnIntent).not.toHaveBeenCalled();
    expect(resolveWorkspaceRoot).not.toHaveBeenCalled();
    expect(sendCommand).not.toHaveBeenCalled();

    await send({ sharing: lab("a.example.com") });
    expect(sendCommand.mock.lastCall?.[1]).toMatchObject({ sharing: lab("a.example.com") });
    // A schedule, an agent, the CLI, an older app.
    await send({});
    expect(sendCommand.mock.lastCall?.[1]).not.toHaveProperty("sharing");
  });
});

describe("the other commands that give a model a person's words", () => {
  const session = { id: "s1", workspaceId: "w1" } as Session;

  it.each<[string, Partial<ClientMessage> & { type: string }, boolean]>([
    ["compact", { type: "compact" }, true],
    ["a branch summary", { type: "navigate_tree", targetId: "1", summarize: true }, true],
    ["a branch switch without one", { type: "navigate_tree", targetId: "1" }, false],
    [
      "Switch model on a card",
      { type: "run_card_action", entry: 1, action: "a", model: "lab/m" },
      true,
    ],
    ["an answer to an extension", { type: "extension_ui_response", id: "q", value: "x" }, true],
    ["a dismissed question", { type: "extension_ui_response", id: "q", cancelled: true }, false],
    ["a yes or no", { type: "extension_ui_response", id: "q", confirmed: true }, false],
  ])("%s", async (_name, message, isChecked) => {
    const sent: ServerMessage[] = [];
    const forwardClientCommand = vi.fn(async () => {});
    const respondToUIRequest = vi.fn(() => true);
    const asked: (string | undefined)[] = [];
    const handler = new WsMessageHandler({
      sessions: {
        forwardClientCommand,
        respondToUIRequest,
        isSessionConnected: () => true,
        modelRecipient: async (_id: string, picked?: string) => {
          asked.push(picked);
          return modelRecipient(runtime(), model({}));
        },
      },
    } as unknown as WsMessageHandlerDeps);
    const send = (sharing?: AiSharing) =>
      handler.handleClientMessage(
        session,
        { ...message, requestId: "r1", ...(sharing ? { sharing } : {}) } as ClientMessage,
        (reply) => sent.push(reply),
      );
    const ran = () => forwardClientCommand.mock.calls.length + respondToUIRequest.mock.calls.length;

    await send(NOTHING);
    expect(ran()).toBe(isChecked ? 0 : 1);
    if (isChecked)
      expect(sent).toEqual([
        expect.objectContaining({
          type: "command_result",
          command: message.type,
          requestId: "r1",
          success: false,
          code: "ai_sharing_required",
          sharingRequired: expect.objectContaining({ provider: "lab", host: "a.example.com" }),
        }),
      ]);
    if (message.type === "run_card_action") expect(asked).toEqual(["lab/m"]);

    const before = ran();
    await send(lab("a.example.com"));
    await send();
    expect(ran()).toBe(before + 2);
    // A terminal session's own Pi would get it with the command.
    expect(JSON.stringify(forwardClientCommand.mock.calls)).not.toContain("a.example.com");
  });
});

describe("a model switch", () => {
  const switchModel = async (
    session: Partial<Session>,
    modelId: string,
    sharing?: AiSharing,
    connected = true,
    provider = "lab",
  ) => {
    const sent: ServerMessage[] = [];
    const forwardClientCommand = vi.fn(async () => {});
    const setInactiveSessionModel = vi.fn(async (id: string, picked: string) => ({
      id,
      model: picked,
    }));
    const switchRecipient = vi.fn(async (provider: string, id: string) =>
      modelRecipient(runtime(), model({ provider, id })),
    );
    const handler = new WsMessageHandler({
      sessions: {
        forwardClientCommand,
        setInactiveSessionModel,
        isSessionConnected: () => connected,
      },
      switchRecipient,
      // `lab/gone` has left the list, and a router lists the same model under that very id.
      getModelCatalog: () => [
        { id: "lab/m", name: "M", provider: "lab" },
        { id: "router/lab/gone", name: "Gone", provider: "router" },
        { id: "my/prov/x", name: "X", provider: "my/prov" },
      ],
    } as unknown as WsMessageHandlerDeps);
    await handler.handleClientMessage(
      { id: "s1", workspaceId: "w1", ...session } as Session,
      {
        type: "set_model",
        provider,
        modelId,
        requestId: "r1",
        ...(sharing ? { sharing } : {}),
      },
      (reply) => sent.push(reply),
    );
    return { sent, forwardClientCommand, setInactiveSessionModel, switchRecipient };
  };
  const REFUSED = [
    expect.objectContaining({
      command: "set_model",
      requestId: "r1",
      code: "ai_sharing_required",
      sharingRequired: expect.objectContaining({ provider: "lab", host: "a.example.com" }),
    }),
  ];

  it("of a terminal session is refused here, and its Pi never gets the permissions", async () => {
    const refused = await switchModel({ runtime: "pi-tui" }, "m", NOTHING);
    expect(refused.sent).toEqual(REFUSED);
    expect(refused.forwardClientCommand).not.toHaveBeenCalled();
    const allowed = await switchModel({ runtime: "pi-tui" }, "m", lab("a.example.com"));
    expect(allowed.forwardClientCommand).toHaveBeenCalledOnce();
    expect(JSON.stringify(allowed.forwardClientCommand.mock.calls)).not.toContain("a.example.com");
  });

  it("of a stopped session is refused, or takes the exact model", async () => {
    const refused = await switchModel({}, "m", NOTHING, false);
    expect(refused.sent).toEqual(REFUSED);
    expect(refused.setInactiveSessionModel).not.toHaveBeenCalled();
    const allowed = await switchModel({}, "m", lab("a.example.com"), false);
    expect(allowed.setInactiveSessionModel).toHaveBeenCalledWith("s1", "lab/m");
  });

  it("of a stopped session finds the host of a provider with a slash in its id", async () => {
    const moved = { providers: [{ id: "my/prov", hosts: ["old.example.com"] }] };
    const refused = await switchModel({}, "x", moved, false, "my/prov");
    expect(refused.switchRecipient).toHaveBeenCalledWith("my/prov", "x");
    expect(refused.setInactiveSessionModel).not.toHaveBeenCalled();
  });

  it("of a stopped session never takes another provider's near match unasked", async () => {
    const gone = await switchModel({}, "gone", lab("a.example.com"), false);
    expect(gone.setInactiveSessionModel).not.toHaveBeenCalled();
    expect(gone.sent).toEqual([expect.objectContaining({ success: false })]);
    expect(gone.sent[0]).not.toHaveProperty("code");
    // As before for what sends no permissions: the near match.
    const older = await switchModel({}, "gone", undefined, false);
    expect(older.setInactiveSessionModel).toHaveBeenCalledWith("s1", "router/lab/gone");
  });
});

describe("a dictation take", () => {
  it.each([
    ["not allowed at the proxy", { providers: [], dictation: ["xAI"] }, false],
    ["allowed", { providers: [], dictation: ["wss://proxy.example.com"] }, true],
    ["from an older app", undefined, true],
  ])("%s", async (_name, sharing, starts) => {
    const start = vi.fn(async () => ({ contextApplied: false }));
    const provider = { name: "xai", model: "m", start, onToken: vi.fn(), stop: vi.fn() };
    const sent: DictationServerMessage[] = [];
    const manager = new DictationManager(
      provider as unknown as SttProvider,
      undefined,
      async () => "wss://proxy.example.com",
    );
    manager.handleControlMessage(
      { type: "dictation_start", contextualStrings: ["Oppi"], sharing },
      (message) => sent.push(message),
    );
    await vi.waitFor(() => expect(sent).toHaveLength(1));

    expect(start).toHaveBeenCalledTimes(starts ? 1 : 0);
    if (starts) return expect(sent[0]).toMatchObject({ type: "dictation_ready" });
    expect(sent[0]).toMatchObject({
      type: "dictation_error",
      fatal: true,
      code: "ai_sharing_required",
      sharingRequired: { feature: "dictation", target: "wss://proxy.example.com" },
    });
    expect(manager.isActive()).toBe(false);
  });
});

describe("the models for titles and suggestions in GET /models", () => {
  let dir: string;
  beforeEach(() => (dir = mkdtempSync(join(tmpdir(), "oppi-side-models-"))));
  afterEach(() => rmSync(dir, { recursive: true, force: true }));

  const plugins = (titles: boolean, suggestions: boolean) => [
    { extension: "auto-name", enabled: titles },
    { extension: "composer-suggestions", enabled: suggestions },
  ];
  const models = {
    ...runtime(),
    getModel: (provider: string, id: string) =>
      provider === "lab" && id === "m" ? model({}) : undefined,
  } as unknown as ModelRuntime;

  it.each([
    ["both set and on", plugins(true, true), ["titles", "suggestions"]],
    ["only the one that is on", plugins(false, true), ["suggestions"]],
    ["none while both are off", plugins(false, false), []],
  ])("%s", async (_name, listed, uses) => {
    for (const file of ["auto-name.json", "composer-suggestions.json"])
      writeFileSync(join(dir, file), JSON.stringify({ model: "lab/m" }));
    expect(await listSideModels(models, listed, dir)).toEqual(
      uses.map((use) => expect.objectContaining({ use, provider: "lab", host: "a.example.com" })),
    );
  });

  it("leaves out only the model whose sign-in is slow", async () => {
    vi.spyOn(AbortSignal, "timeout").mockReturnValue(AbortSignal.abort());
    onTestFinished(() => void vi.restoreAllMocks());
    const signingIn = {
      isUsingOAuth: () => true,
      getAuth: async ({ provider }: Model<Api>) => {
        if (provider === "slow") throw new Error("aborted");
        return { auth: { apiKey: "k" } };
      },
      getModel: (provider: string) => model({ provider }),
    } as unknown as ModelRuntime;
    writeFileSync(join(dir, "auto-name.json"), JSON.stringify({ model: "slow/m" }));
    writeFileSync(join(dir, "composer-suggestions.json"), JSON.stringify({ model: "lab/m" }));
    expect(await listSideModels(signingIn, plugins(true, true), dir)).toEqual([
      expect.objectContaining({ use: "suggestions", provider: "lab" }),
    ]);
  });

  it("lists nothing without a setting, or for a model the server lacks", async () => {
    expect(await listSideModels(models, plugins(true, true), dir)).toEqual([]);
    writeFileSync(join(dir, "auto-name.json"), JSON.stringify({ model: "lab/gone" }));
    expect(await listSideModels(models, plugins(true, true), dir)).toEqual([]);
  });
});
