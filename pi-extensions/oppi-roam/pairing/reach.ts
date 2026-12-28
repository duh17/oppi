// Whether an address leads to this plugin of this Pi. A question only this Pi can answer goes out to the address and has to
// come back in by the gate: a fresh random value, answered with a code made by a key that is new at each start and never
// leaves this process. What the address answers otherwise is read for its status alone and shown to nobody.

import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { type IncomingMessage, request as plainRequest } from "node:http";
import { type RequestOptions, request } from "node:https";
import type { RegistryTable } from "@earendil-works/pi-roam/v1";
import type { Address } from "../phone/devices.ts";
import { BASE, oppiMobile } from "../plugin.ts";

/**
 * Whether the owner's page tries an address now: the gate is open for `REACH_PATH` alone then, without a saved one too.
 * 0 for no, and another number at each try, so that a gate that couldn't open is opened again.
 */
export const Checking = oppiMobile.registry<number, number>("checking", { version: 1 });
export const composeChecking = (table: RegistryTable<number>) => table[0]?.value ?? 0;

/** How long an answer may take: a first one waits for Tailscale to fetch the address's certificate. */
const ANSWER_MS = 10_000;
const ANSWER_MAX = 1024;

/**
 * What came of a try. `roam`: it leads to Pi Roam's own port. `nothing`: a front answers, with nothing behind it.
 * `elsewhere`: something else answers.
 */
export type Reached = "here" | "name" | "unreachable" | "slow" | "certificate" | "noHttps" | "nothing" | "roam" | "elsewhere";

/** The values now on their way out, each good for one answer. */
export class Questions {
  readonly #key = randomBytes(32);
  readonly #open = new Map<string, { straight: boolean }>();

  /** Lets `work` ask with a value that counts as long as it runs. */
  async during<T>(work: (value: string, question: { readonly straight: boolean }) => Promise<T>): Promise<T> {
    const value = randomBytes(32).toString("base64url");
    const question = { straight: false };
    this.#open.set(value, question);
    try {
      return await work(value, question);
    } finally {
      this.#open.delete(value);
    }
  }

  proof(value: string): string {
    return createHmac("sha256", this.#key).update(`oppi:reach:v1.${value}`).digest("base64url");
  }

  /** The answer to `value`, once, if it was asked just now; undefined for any other. `gated`: it came by the gate. */
  answer(value: string, gated: boolean): string | undefined {
    const question = this.#open.get(value);
    if (question === undefined) return undefined;
    this.#open.delete(value);
    question.straight = !gated;
    return gated ? this.proof(value) : undefined;
  }
}

/** `looks`: its status and its policy for pages, by which Pi Roam's own port is known. */
type Answer = { readonly status: number; readonly body: string; readonly looks: string } | Reached;
const looksOf = ({ statusCode, headers }: IncomingMessage) => {
  const policy = headers["content-security-policy"];
  return policy === undefined ? "" : `${statusCode} ${String(policy).replace(/'nonce-[^']*'/g, "")}`;
};
/** How Pi Roam's port `port` answers what comes to it under the name `host`. */
const roamLooks = (port: number, host: string, path: string) =>
  new Promise<string>((resolve) => {
    const asked = plainRequest({ host: "127.0.0.1", port, path, agent: false, timeout: ANSWER_MS, headers: { host } }, (answer) => {
      resolve(looksOf(answer));
      asked.destroy();
    });
    asked.on("timeout", () => asked.destroy()).on("error", () => resolve("")).end();
  });
const NAMES = new Set(["ENOTFOUND", "EAI_AGAIN", "EAI_NODATA", "EAI_NONAME"]);
const troubleOf = ({ code = "", message }: NodeJS.ErrnoException): Reached => {
  if (NAMES.has(code)) return "name";
  if (/CERT|SELF_SIGNED|UNABLE_TO|ISSUER/.test(code)) return "certificate";
  if (/^ERR_SSL|EPROTO/.test(code) || /ssl|tls/i.test(message)) return "noHttps";
  return "unreachable";
};

/** One plain request: no redirect followed, nothing sent but itself, and little read. */
const get = (url: URL, pin: string | undefined, over: AbortSignal): Promise<Answer> =>
  new Promise((resolve) => {
    if (over.aborted) return resolve("slow");
    const options: RequestOptions = { method: "GET", agent: false, timeout: ANSWER_MS, headers: { accept: "application/json" }, ...(pin === undefined ? {} : { rejectUnauthorized: false }) };
    const asked = request(url, options, (answer) => {
      const chunks: Buffer[] = [];
      let size = 0;
      answer.on("data", (chunk: Buffer) => {
        size += chunk.length;
        if (size > ANSWER_MAX) asked.destroy();
        else chunks.push(chunk);
      });
      answer.on("error", () => {});
      answer.on("close", () => done({ status: answer.statusCode ?? 0, body: Buffer.concat(chunks).toString("utf8"), looks: looksOf(answer) }));
    });
    const done = (value: Answer) => {
      clearTimeout(limit);
      asked.destroy();
      resolve(value);
    };
    const limit = setTimeout(() => done("slow"), ANSWER_MS);
    over.addEventListener("abort", () => done("slow"), { once: true });
    asked.on("socket", (socket) => {
      if (pin === undefined) return;
      socket.once("secureConnect", () => {
        const raw = (socket as { getPeerX509Certificate?(): { raw: Buffer } | undefined }).getPeerX509Certificate?.()?.raw;
        if (raw === undefined || `sha256:${createHash("sha256").update(raw).digest("base64url")}` !== pin) done("certificate");
      });
    });
    asked.on("error", (error) => done(troubleOf(error)));
    asked.end();
  });

/**
 * Asks `address`, by its host and port alone, as an invite has it; `questions` are those the route of the same name
 * answers, `roam` is Pi Roam's own port. `over` ends it early.
 */
export async function reach(address: Address, questions: Questions, roam: number | undefined, over: AbortSignal): Promise<Reached> {
  const pin = address.tlsCertFingerprint;
  const at = (path: string) =>
    questions.during(async (value, question) => {
      const answer = await get(new URL(`${path}/reach/${value}`, new URL(address.url).origin), pin, over);
      if (typeof answer === "string") return answer;
      const [came, right] = [Buffer.from(proofIn(answer.body)), Buffer.from(questions.proof(value))];
      if (came.length === right.length && timingSafeEqual(came, right)) return "here" as const;
      return question.straight ? ("roam" as const) : answer;
    });
  const first = await at("");
  if (typeof first === "string") return first;
  if (first.status >= 502 && first.status <= 504) return "nothing";
  // The same path as Roam's own port has it: what comes that way didn't pass the gate.
  if ((await at(BASE)) === "roam") return "roam";
  // A front that hands on the address's name is refused there, in Roam's own manner.
  const looks = roam === undefined || first.looks === "" ? "" : await roamLooks(roam, new URL(address.url).host, "/reach/");
  return looks !== "" && looks === first.looks ? "roam" : "elsewhere";
}

const proofIn = (body: string): string => {
  try {
    const { proof } = JSON.parse(body) as { proof?: unknown };
    return typeof proof === "string" ? proof : "";
  } catch {
    return "";
  }
};
