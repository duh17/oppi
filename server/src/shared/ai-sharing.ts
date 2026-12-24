/**
 * What the person sending has allowed, checked where the server accepts what they send.
 *
 * An app puts this device's permissions on everything that carries a person's words or voice
 * (`AiSharing`). The server resolves the model at the address Pi would call now, on the runtime
 * the session itself uses, and refuses with `ai_sharing_required` before it stores anything when
 * no permission covers it. The app asks and sends again. Schedules, agents, the CLI and older apps
 * send no `sharing`, so nothing of theirs is checked.
 *
 * The check is at the send: a message that waits, or an answer that runs, goes to the model and
 * address of its own moment. So a model switch carries `sharing` too, and is refused the same way,
 * by the code that resolves the model it takes.
 */
import type { Api, Model } from "@earendil-works/pi-ai";
import { resolveAzureBaseUrl } from "@earendil-works/pi-ai/api/azure-openai-config";
import {
  destinationForProvider,
  endpointHost,
  isLoopbackBaseUrl,
  prettifyProviderName,
} from "./provider-destination.js";
import { asRecord } from "./json-shape.js";
import type {
  AiSharing,
  AiSharingRecipient,
  AiVoiceFeature,
  ModelRecipient,
  VoiceRecipient,
} from "./types/protocol.js";

/** `command_result.code` of a send this device has not allowed. */
export const AI_SHARING_REQUIRED = "ai_sharing_required";

export class AiSharingRequiredError extends Error {
  readonly code = AI_SHARING_REQUIRED;
  constructor(readonly required: AiSharingRecipient) {
    const { name } = required;
    const host = required.host && required.host !== name ? ` (${required.host})` : "";
    super(`This device has not allowed sending to ${name}${host}. Nothing was sent.`);
    this.name = "AiSharingRequiredError";
  }
}

/** The body an HTTP route refuses with, as `command_result` names the refusal. */
export function sharingRefusal(error: AiSharingRequiredError): {
  error: string;
  code: string;
  sharingRequired: AiSharingRecipient;
} {
  return { error: error.message, code: error.code, sharingRequired: error.required };
}

// ─── What a send carries ───

/** Far above any real list; a bound on what one message can make the server store. */
const MAX_ENTRIES = 200;
const MAX_LENGTH = 512;

function readNames(value: unknown, field: string): string[] | undefined {
  if (value === undefined) return undefined;
  const names = Array.isArray(value) ? (value as unknown[]) : undefined;
  if (
    !names ||
    names.length > MAX_ENTRIES ||
    !names.every((name) => typeof name === "string" && name.length <= MAX_LENGTH)
  )
    throw new Error(`Invalid payload: expected ${field}`);
  return names as string[];
}

/** A send's `sharing`; undefined when it has none. A malformed one throws: it allows nothing. */
export function readAiSharing(value: unknown): AiSharing | undefined {
  if (value === undefined) return undefined;
  const record = asRecord(value);
  const providers = record?.providers;
  if (!record || !Array.isArray(providers) || providers.length > MAX_ENTRIES)
    throw new Error("Invalid payload: expected sharing.providers");
  const dictation = readNames(record.dictation, "sharing.dictation");
  const liveVoice = readNames(record.liveVoice, "sharing.liveVoice");
  const speech = readNames(record.speech, "sharing.speech");
  return {
    providers: providers.map((entry) => {
      const provider = asRecord(entry);
      const [id] = readNames([provider?.id], "sharing.providers") ?? [];
      const hosts = readNames(provider?.hosts, "sharing.providers.hosts");
      return { id: id ?? "", ...(hosts?.length ? { hosts } : {}) };
    }),
    ...(dictation ? { dictation } : {}),
    ...(liveVoice ? { liveVoice } : {}),
    ...(speech ? { speech } : {}),
  };
}

// ─── Where a model's requests go ───

type RequestAuth = { auth: { baseUrl?: string }; env?: Record<string, string> } | undefined;
/** What says where a request goes: Pi's model runtime, or a Pi Roam's providers. */
export type RequestModels = {
  /** Whether the provider's sign-in can name an address of its own. */
  isUsingOAuth(provider: string): boolean;
  getAuth(model: Model<Api>, options: { signal: AbortSignal }): Promise<RequestAuth>;
};

const isAzure = (model: Model<Api>): boolean =>
  model.provider === "azure" || model.api.startsWith("azure-");

/**
 * Whether only the credential says where the model's requests go: a sign-in can name its own
 * address (GitHub Copilot for Business), and Azure's is one resource per person. Any other
 * provider is not asked, since resolving its key can run the person's own command.
 */
export function addressNeedsAuth(models: RequestModels, model: Model<Api>): boolean {
  return models.isUsingOAuth(model.provider) || isAzure(model);
}

/**
 * The base URL Pi sends the model's request to: `auth.baseUrl ?? model.baseUrl`, then Azure's.
 * Undefined when only a sign-in says it and that failed: Pi sends nothing then either.
 */
async function requestBaseUrl(
  models: RequestModels,
  model: Model<Api>,
): Promise<string | undefined> {
  if (!addressNeedsAuth(models, model)) return model.baseUrl;
  const auth = await signIn(models, model);
  if (!auth) return undefined;
  const baseUrl = auth.auth.baseUrl ?? model.baseUrl;
  if (!isAzure(model)) return baseUrl;
  try {
    return resolveAzureBaseUrl({ baseUrl }, auth.env ? { env: auth.env } : {});
  } catch {
    return undefined;
  }
}

/** Under the app's 4 s wait for a send's answer: a sign-in can be renewing over the network. */
const SIGN_IN_TIMEOUT_MS = 3_000;

async function signIn(models: RequestModels, model: Model<Api>): Promise<RequestAuth> {
  const signal = AbortSignal.timeout(SIGN_IN_TIMEOUT_MS);
  try {
    return await models.getAuth(model, { signal });
  } catch {
    if (!signal.aborted) return undefined;
    // It may still finish, at an address nobody could check.
    throw new Error(
      `${prettifyProviderName(model.provider)} is taking too long to sign in. Nothing was sent. Try again.`,
    );
  }
}

/**
 * Who gets what is sent to `model` on `models`, the runtime that would send it. Throws when the
 * sign-in that says so takes too long.
 */
export async function modelRecipient(
  models: RequestModels,
  model: Model<Api>,
): Promise<ModelRecipient> {
  const baseUrl = await requestBaseUrl(models, model);
  const host = endpointHost(baseUrl);
  return {
    provider: model.provider,
    name: prettifyProviderName(model.provider),
    ...(host ? { host } : {}),
    destination: destinationForProvider(model.provider, { baseUrl }),
  };
}

/** Who gets what is sent to a model of `provider` this server cannot find: its host is unknown. */
export function providerRecipient(provider: string): ModelRecipient {
  return {
    provider,
    name: prettifyProviderName(provider),
    destination: destinationForProvider(provider),
  };
}

/** A voice service by its `voiceBackends[].target`; undefined when the server cannot name it. */
export function voiceRecipient(
  feature: AiVoiceFeature,
  target: string | undefined,
): VoiceRecipient | undefined {
  if (!target) return undefined;
  const host = endpointHost(target);
  const name = host ?? target;
  return {
    feature,
    target,
    name,
    ...(host ? { host } : {}),
    destination: { kind: isLoopbackBaseUrl(target) ? "host" : "cloud", name },
  };
}

// ─── The check ───

/**
 * Whether `sharing` covers `recipient`. A model needs its provider and host; where one side
 * names no host, the provider decides, as it does in the app.
 */
export function sharingCovers(sharing: AiSharing, recipient: AiSharingRecipient): boolean {
  if ("feature" in recipient)
    return sharing[recipient.feature]?.includes(recipient.target) ?? false;
  const id = recipient.provider.toLowerCase();
  return sharing.providers.some(
    (provider) =>
      provider.id.toLowerCase() === id &&
      (!provider.hosts || !recipient.host || provider.hosts.includes(recipient.host)),
  );
}

/** Which models a side call may give a message to that was sent with `sharing`. */
export function sharedModels(
  models: RequestModels,
  sharing: AiSharing,
): (model: Model<Api>) => Promise<boolean> {
  return async (model) => {
    const recipient = await modelRecipient(models, model).catch(() => undefined);
    return recipient !== undefined && sharingCovers(sharing, recipient);
  };
}

/**
 * An extension of a classic session asks here, with an object of its own, before it sends a
 * message to a model beside the session's: when an app sent the message, `allows` says whether
 * its person allowed that model.
 */
const SIDE_MODEL_CHANNEL = "oppi:side-model";

/** Answers those asks for the newest message, whose sender's permissions `newest` reads. */
export function answerSideModelAsks(
  events: { on(channel: string, handler: (ask: unknown) => void): unknown },
  newest: () => { sharing?: AiSharing; models?: RequestModels },
): void {
  events.on(SIDE_MODEL_CHANNEL, (ask) => {
    const { sharing, models } = newest();
    if (sharing && models && ask && typeof ask === "object")
      Object.assign(ask, { allows: sharedModels(models, sharing) });
  });
}

/** Refuse a send whose person has not allowed `recipient`. One without `sharing` goes on. */
export function requireSharing(
  sharing: AiSharing | undefined,
  recipient: AiSharingRecipient | undefined,
): void {
  if (sharing && recipient && !sharingCovers(sharing, recipient))
    throw new AiSharingRequiredError(recipient);
}

/** `requireSharing` for `model` on `models`, the runtime that would send it. */
export async function requireModelAllowed(
  sharing: AiSharing | undefined,
  models: RequestModels,
  model: Model<Api>,
): Promise<void> {
  if (sharing) requireSharing(sharing, await modelRecipient(models, model));
}
