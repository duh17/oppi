/**
 * Keeps the xAI credential away from an address that belongs to another voice service.
 *
 * `asr.sttEndpoint` and `tts.endpoint` serve every provider, so changing only the provider
 * leaves the old service's address behind. With `xai`, that address may be the person's own
 * proxy, anywhere, so the address alone proves nothing:
 *
 * - `oppi config set <job>.provider` refuses to leave the old address in place.
 * - Before a credential is read, an address is refused when it is known to be Yuwp: another
 *   voice job is set to use it as Yuwp, or it answers `/v1/info` as Yuwp does. What it
 *   answered is remembered in this process, for this check and for voice health alike. Any
 *   other address, or one that does not answer, is let through.
 *
 * An `openai` job needs no check: with `modelProvider` its base URL and key both come from
 * that Pi provider, and without one it sends no credential.
 */

import {
  liveVoiceYuwpEndpoint,
  resolveAsrProvider,
  YUWP_DEFAULT_STT_ENDPOINT,
} from "./dictation-types.js";
import { createLogger } from "./logger.js";
import { isRecord } from "./shared/json-shape.js";
import { untilAborted } from "./stt-provider.js";
import type { ServerConfig } from "./types.js";

const log = createLogger({ base: { component: "xai_address" } });

export type VoiceConfig = Pick<ServerConfig, "asr" | "tts">;
/** The config object of a voice job that takes an address. */
export type VoiceJob = "asr" | "tts";

const ADDRESS_KEY = { asr: "sttEndpoint", tts: "endpoint" } as const;
const PROVIDERS: Record<VoiceJob, readonly string[]> = {
  asr: ["http", "openai", "xai"],
  tts: ["yuwp", "openai", "xai"],
};
const FISH_PLACEHOLDER = "<your Fish Realtime address>";
const INFO_TIMEOUT_MS = 1_500;
const INFO_MAX_BYTES = 64 * 1024;
/** An older answer is asked for again in the background. */
const ANSWER_FRESH_MS = 15_000;
/** How long an address not known to be Yuwp is used without waiting for a new answer. */
const ANSWER_TRUSTED_MS = 10 * 60_000;

function addressOf(job: VoiceJob, voice: VoiceConfig): string | undefined {
  return (job === "asr" ? voice.asr?.sttEndpoint : voice.tts?.endpoint)?.trim() || undefined;
}

function isXaiHost(address: string): boolean {
  return new URL(address).hostname.toLowerCase() === "api.x.ai";
}

/** Both jobs read an address without a provider as xAI's only on xAI's own host. */
function usesXai(job: VoiceJob, voice: VoiceConfig, address: string): boolean {
  const provider = voice[job]?.provider;
  return provider === undefined ? isXaiHost(address) : provider === "xai";
}

/** The address a job on xAI uses instead of xAI's own; undefined for any other job. */
export function xaiProxyAddress(job: VoiceJob, voice: VoiceConfig): string | undefined {
  const address = addressOf(job, voice);
  return address && usesXai(job, voice, address) && !isXaiHost(address) ? address : undefined;
}

/** A service's http(s) base without credentials, query, or the trailing `/v1` some jobs add. */
function serviceBase(address: string): string {
  const url = new URL(address);
  const scheme = url.protocol.replace(/^ws/, "http");
  return `${scheme}//${url.host}${url.pathname.replace(/\/+$/, "").replace(/\/v1$/i, "")}`;
}

function sameService(a: string, b: string): boolean {
  const loopback = (address: string): string =>
    serviceBase(address).replace(/\/\/(localhost|\[::1\])(?=[:/]|$)/, "//127.0.0.1");
  return loopback(a) === loopback(b);
}

/**
 * Whether another voice job is set to use `address` as Yuwp. A keyless OpenAI-compatible
 * server is not counted: one gateway can serve that API and xAI's at the same address.
 */
export function isSetForYuwp(address: string, { asr, tts }: VoiceConfig): boolean {
  const keylessOpenAi = asr?.provider === "openai" && !asr.modelProvider?.trim();
  const yuwp = [
    tts?.provider === "yuwp" ? tts.endpoint : undefined,
    resolveAsrProvider(asr) === "http" ? asr?.sttEndpoint : undefined,
    asr?.liveVoiceBackend === "yuwp" && !keylessOpenAi ? liveVoiceYuwpEndpoint(asr) : undefined,
  ];
  return yuwp.some((other) => other?.trim() && sameService(address, other));
}

interface YuwpAnswer {
  /**
   * `other` is not Yuwp, or silent. `failed` is a refused connection or a broken reply: it
   * usually shows at once, so the next use asks again. Undefined until the first ask ends.
   */
  answer?: "yuwp" | "other" | "failed";
  /** When the last ask ended, on the monotonic clock. */
  askedAt: number;
  asking?: Promise<void>;
}

/** Keyed by `serviceBase`, so it holds only addresses the config had since the start. */
const answers = new Map<string, YuwpAnswer>();

/** What `address` last answered; one that is not fresh is asked again in the background. */
export function yuwpAnswer(address: string, fetchFn: typeof globalThis.fetch): YuwpAnswer {
  const base = serviceBase(address);
  let entry = answers.get(base);
  if (!entry) {
    entry = { askedAt: -Infinity };
    answers.set(base, entry);
  }
  if (performance.now() - entry.askedAt > ANSWER_FRESH_MS) void ask(base, entry, fetchFn);
  return entry;
}

/** One request at a time per address. Never rejects. */
function ask(base: string, entry: YuwpAnswer, fetchFn: typeof globalThis.fetch): Promise<void> {
  entry.asking ??= requestInfo(base, fetchFn).then(({ answer, complete }) => {
    // Only a complete reply clears Yuwp: a busy or restarting one times out or gets a 502.
    if (complete || entry.answer !== "yuwp") entry.answer = answer;
    entry.askedAt = performance.now();
    entry.asking = undefined;
  });
  return entry.asking;
}

/**
 * Asks, without any credential, whether `base` is Yuwp. `yuwp-tts` names itself; `yuwp-asr`
 * reports its stream's `chunk_sec`, except on its phone port, which answers 401 without a key
 * and is not recognized. The status of a health probe would not do: a proxy to xAI can answer
 * with the same one.
 */
async function requestInfo(
  base: string,
  fetchFn: typeof globalThis.fetch,
): Promise<{ answer: YuwpAnswer["answer"]; complete: boolean }> {
  const timeout = AbortSignal.timeout(INFO_TIMEOUT_MS);
  try {
    const response = await fetchFn(`${base}/v1/info`, { signal: timeout });
    if (!response.ok && (response.status < 400 || response.status >= 500)) {
      await response.body?.cancel();
      return { answer: "failed", complete: false };
    }
    const chunks: Uint8Array[] = [];
    let size = 0;
    for await (const chunk of response.body ?? []) {
      size += chunk.byteLength;
      // Leaving the loop cancels the rest.
      if (size > INFO_MAX_BYTES) return { answer: "other", complete: false };
      chunks.push(chunk);
    }
    const json = response.ok && response.headers.get("content-type")?.includes("json");
    // JSON cut short throws: a broken reply, not another service's.
    const info: unknown = json ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : undefined;
    const yuwp =
      isRecord(info) &&
      (info.service === "yuwp-tts" ||
        (typeof info.chunk_sec === "number" && typeof info.sample_rate === "number"));
    return { answer: yuwp ? "yuwp" : "other", complete: true };
  } catch {
    return { answer: timeout.aborted ? "other" : "failed", complete: false };
  }
}

/**
 * Why a job on xAI may not send its credential, or undefined when it may. Call it before
 * the credential is read. Rejects when `signal` aborts while the address is being asked.
 */
export async function xaiAddressRefusal(
  job: VoiceJob,
  voice: VoiceConfig,
  fetchFn: typeof globalThis.fetch,
  signal?: AbortSignal,
): Promise<string | undefined> {
  const address = xaiProxyAddress(job, voice);
  if (!address) return undefined;
  if (isSetForYuwp(address, voice)) return yuwpAddressRefusal(job, voice, address);
  const entry = yuwpAnswer(address, fetchFn);
  const trusted = entry.answer === "other" && performance.now() - entry.askedAt < ANSWER_TRUSTED_MS;
  if (entry.answer !== "yuwp" && !trusted) {
    const asking = ask(serviceBase(address), entry, fetchFn);
    await (signal ? untilAborted(asking, signal) : asking);
  }
  return entry.answer === "yuwp" ? yuwpAddressRefusal(job, voice, address) : undefined;
}

const logged = new Set<string>();

/** What the person reads when a job on xAI has Yuwp's address; the log gets it once. */
export function yuwpAddressRefusal(job: VoiceJob, voice: VoiceConfig, address: string): string {
  const command = setCommand(job, { ...voice[job], [ADDRESS_KEY[job]]: undefined });
  const message = `${job}.${ADDRESS_KEY[job]} (${withoutSecrets(address)}${hasSecrets(address) ? ", shown without its login or query" : ""}) is Yuwp's address, not xAI's, so your xAI sign-in is not sent there. Run${toFillIn(job, voice)}: ${command}`;
  if (!logged.has(message)) {
    logged.add(message);
    log.warn("voice.xai_address_refused", { job, message });
  }
  return message;
}

/**
 * Why `<job>.provider` alone may not change to `provider`: the address in place was set for
 * the service being left, and one side of the change is xAI. Undefined when it may change.
 */
export function providerChangeRefusal(
  job: VoiceJob,
  voice: VoiceConfig,
  provider: unknown,
): string | undefined {
  const address = addressOf(job, voice);
  // An unknown provider gets config validation's own error.
  if (!address || typeof provider !== "string" || !PROVIDERS[job].includes(provider)) {
    return undefined;
  }
  const toXai = provider === "xai";
  if (toXai === usesXai(job, voice, address) || (toXai && isXaiHost(address))) return undefined;

  const key = ADDRESS_KEY[job];
  const shown = withoutSecrets(address);
  // The other keys (model, voice, language) belong to the service being left.
  const modelProvider = provider === "openai" ? voice[job]?.modelProvider : undefined;
  const newAddress = !toXai && !modelProvider;
  const live = job === "asr" ? liveVoiceAfter(voice.asr, toXai, newAddress) : undefined;
  const command = setCommand(job, {
    provider,
    modelProvider,
    ...(modelProvider && job === "tts" ? { model: voice.tts?.model } : {}),
    ...(newAddress ? { [key]: "<address>" } : {}),
    ...live?.settings,
  });
  return [
    `Not changed: ${job}.${key} is still ${shown}, set for ${toXai ? "the service you are leaving, and your xAI sign-in would be sent there" : "xAI"}. Set the whole ${job} object instead${newAddress ? `, with the new service's address (${shown} again if it is right)` : ""}${toFillIn(job, voice)}:`,
    `    ${command}`,
    ...(live?.note ? [`  ${live.note}`] : []),
    ...(toXai
      ? [`  If ${shown} is your own proxy to xAI, add it to that object as "${key}".`]
      : []),
    ...(hasSecrets(address)
      ? [
          `  ${shown} is shown without its login or query. Add what is missing if you use that address again.`,
        ]
      : []),
  ].join("\n");
}

/** Live Voice's settings after the change, and what to say when it would stop or move. */
function liveVoiceAfter(
  asr: VoiceConfig["asr"],
  toXai: boolean,
  newAddress: boolean,
): { settings: VoiceConfig["asr"]; note?: string } {
  const { liveVoiceBackend, fishRealtimeEndpoint } = asr ?? {};
  const settings = { liveVoiceBackend, fishRealtimeEndpoint };
  const endpoint = liveVoiceYuwpEndpoint(asr);
  if (!endpoint || (liveVoiceBackend ?? "yuwp") !== "yuwp") return { settings };
  if (!toXai) {
    if (!newAddress) return { settings };
    return {
      settings,
      note: `Live Voice moves from ${withoutSecrets(endpoint)} to that address too. To keep it off that address, set "liveVoiceBackend":"grok-voice" in that object.`,
    };
  }
  // With dictation on xAI, Live Voice finds only a default Yuwp, and only when it is named.
  if (sameService(endpoint, YUWP_DEFAULT_STT_ENDPOINT)) {
    return { settings: { ...settings, liveVoiceBackend: "yuwp" } };
  }
  return {
    settings: { fishRealtimeEndpoint },
    note: `Live Voice uses this address too, and this command turns Live Voice off. To keep it, add "liveVoiceBackend":"grok-voice" to that object, or "liveVoiceBackend":"yuwp" if a Yuwp runs at ${YUWP_DEFAULT_STT_ENDPOINT}.`,
  };
}

function hasSecrets(address: string): boolean {
  return withoutSecrets(address) !== address;
}

/** Said before a command in which `setCommand` had to leave a placeholder. */
function toFillIn(job: VoiceJob, { asr }: VoiceConfig): string {
  return job === "asr" && asr?.fishRealtimeEndpoint && hasSecrets(asr.fishRealtimeEndpoint)
    ? `, with your own address in place of ${FISH_PLACEHOLDER}`
    : "";
}

/** The command that sets a whole job. Config validation refuses its placeholders as they are. */
function setCommand(job: VoiceJob, settings: Record<string, unknown>): string {
  const { provider, fishRealtimeEndpoint: fish, ...rest } = settings;
  const value = {
    provider,
    ...rest,
    fishRealtimeEndpoint: typeof fish === "string" && hasSecrets(fish) ? FISH_PLACEHOLDER : fish,
  };
  return `oppi config set ${job} '${JSON.stringify(value).replaceAll("'", `'\\''`)}'`;
}

/** Messages reach the log and About This Server, so an address loses its login and query. */
function withoutSecrets(address: string): string {
  const url = new URL(address);
  if (!url.username && !url.password && !url.search) return address;
  url.username = "";
  url.password = "";
  url.search = "";
  return url.toString();
}
