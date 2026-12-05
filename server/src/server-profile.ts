/**
 * Server profiles: one config setting (`profile`) that narrows what a server offers, for a deploy
 * that cannot run all of it (a cloud container with no terminal Pi and no Pi session files).
 * Unset is the full server. Nothing a profile turns off is deleted; dropping the setting and
 * restarting brings it all back. The server reads it once at startup
 * (`SessionManager.durableOnly`); a change applies at the next restart.
 *
 * `durable-only`: Durable is the only engine. Durable Sessions is on whatever
 * `experimental.serverDurable` says; creating, resuming, or importing a classic session, an
 * Incognito session (classic only), and a schedule that names classic are refused; the Oppi Mirror
 * bridge answers 404; the Pi session-file catalog is never scanned; and Pi extensions without a
 * plugin are left out of the extension list, since only the classic engine loads them.
 * `/server/info` says so with `capabilities.sessionEngines.engines: ["durable"]`, and the app hides
 * what the server leaves out.
 */
import { HttpStatusError } from "./http-status-error.js";
import type { ServerConfig, ServerProfile, SessionEngine } from "./types.js";

/** Every profile a config may name. */
export const SERVER_PROFILES = ["durable-only"] as const satisfies readonly ServerProfile[];

export function isServerProfile(value: unknown): value is ServerProfile {
  return typeof value === "string" && (SERVER_PROFILES as readonly string[]).includes(value);
}

export function isDurableOnly(config: Pick<ServerConfig, "profile">): boolean {
  return config.profile === "durable-only";
}

/** What a durable-only server refuses, and why, in the words a client shows. */
export type DurableOnlyRefusal = "classic" | "incognito" | "piSessionImport" | "durableSessionsOff";

const REFUSALS: Record<DurableOnlyRefusal, string> = {
  classic:
    "This server runs only durable sessions (profile durable-only); the classic engine is off",
  incognito:
    "Incognito sessions run only on the classic engine, which is off on this server (profile durable-only)",
  piSessionImport:
    "Imported terminal Pi sessions run only on the classic engine, which is off on this server (profile durable-only)",
  durableSessionsOff:
    "Durable Sessions stays on: this server runs only durable sessions (profile durable-only)",
};

/** A 409 for something a durable-only server does not run. */
export class DurableOnlyError extends HttpStatusError {
  constructor(readonly refusal: DurableOnlyRefusal) {
    super(409, REFUSALS[refusal]);
  }
}

/**
 * Why a durable-only server (`durableOnly`) refuses a session create whose engine is resolved, or
 * undefined when it runs it (or the server has no profile). Incognito and an import name
 * themselves, not the engine, so the error says what the caller asked for.
 */
export function durableOnlyCreateRefusal(
  durableOnly: boolean,
  request: { engine: SessionEngine; ephemeral?: boolean; piSessionFile?: boolean },
): DurableOnlyError | undefined {
  if (!durableOnly) return undefined;
  if (request.ephemeral) return new DurableOnlyError("incognito");
  if (request.piSessionFile) return new DurableOnlyError("piSessionImport");
  if (request.engine === "classic") return new DurableOnlyError("classic");
  return undefined;
}
