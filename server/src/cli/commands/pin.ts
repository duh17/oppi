import * as c from "../../ansi.js";
import type { PinAddResponse, PinRoute, PinsResponse, PinWithStatus } from "../../types.js";
import { createLocalApiCommandContext } from "../command-support.js";
import type { LocalApiConnection, LocalApiRequestOptions } from "../local-api-client.js";
import {
  cliJsonErrorFromUnknown,
  exitCli,
  printList,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
} from "../output.js";
import { parsePinTarget } from "../pin-target.js";
import { apiStatus } from "../resources.js";
import { resolveSessionIdTargets } from "../session-id-target.js";

const USAGE =
  "Usage: oppi pin list | add <link|path|url|session> [--label <text>] | rename <pin> <label> | move <pin> --to <position> | remove <pin> [--json]";

/** How many times a change re-reads the list after another device changed it first. */
const PIN_WRITE_ATTEMPTS = 3;

type ApiCall = <T>(path: string, options?: LocalApiRequestOptions) => Promise<T>;
type PinError = Error & { status: number; code: string; hint?: string };

function pinError(message: string, status: number, code: string, hint?: string): PinError {
  return Object.assign(new Error(message), { status, code, ...(hint ? { hint } : {}) });
}

/**
 * The pin `reference` names: its id, then its label, then a unique prefix of its id. An ambiguous
 * or unknown reference names the candidates.
 */
function findPin(pins: readonly PinWithStatus[], reference: string): PinWithStatus {
  const wanted = reference.trim();
  const byId = pins.find((pin) => pin.id === wanted);
  if (byId) return byId;
  const byLabel = pins.filter((pin) => pin.label === wanted);
  const matches = byLabel.length > 0 ? byLabel : pins.filter((pin) => pin.id.startsWith(wanted));
  const [match] = matches;
  if (wanted && match && matches.length === 1) return match;
  if (wanted && matches.length > 1) {
    throw pinError(
      `Ambiguous pin '${wanted}': ${matches.map((pin) => pin.id).join(", ")}`,
      409,
      "pin_ambiguous",
      "Pass the pin's id from `oppi pin list`.",
    );
  }
  throw pinError(
    `Pin not found: ${wanted}`,
    404,
    "pin_not_found",
    "Name a pin by its id, a unique id prefix, or its label; list them with `oppi pin list`.",
  );
}

/**
 * Reads the list, applies `change`, and writes it at that revision. When another device changed
 * the list first (`revision_conflict`), reads it again and reapplies `change`, at most
 * `PIN_WRITE_ATTEMPTS` times in all.
 */
async function changePins(
  call: ApiCall,
  change: (pins: PinWithStatus[]) => PinWithStatus[],
): Promise<PinsResponse> {
  for (let attempt = 1; ; attempt += 1) {
    const current = await call<PinsResponse>("/pins");
    const pins = change([...current.pins]).map((pin) =>
      pin.label === undefined ? { id: pin.id } : { id: pin.id, label: pin.label },
    );
    try {
      return await call<PinsResponse>("/pins", {
        method: "PUT",
        body: { baseRevision: current.revision, pins },
      });
    } catch (error) {
      if ((error as { code?: unknown }).code !== "revision_conflict") throw error;
      if (attempt >= PIN_WRITE_ATTEMPTS) {
        throw pinError(
          `The pins kept changing while this wrote them (${attempt} tries); nothing was changed`,
          409,
          "revision_conflict",
          "Run the command again.",
        );
      }
    }
  }
}

/** The pins with `id` moved to `position` (1-based, as `oppi pin list` numbers them). */
function movePin(pins: PinWithStatus[], id: string, position: number): PinWithStatus[] {
  if (!Number.isSafeInteger(position) || position < 1 || position > pins.length) {
    throw pinError(`--to is a position from 1 to ${pins.length}`, 400, "pin_position_invalid");
  }
  const from = pins.findIndex((pin) => pin.id === id);
  const [pin] = pins.splice(from, 1);
  if (pin) pins.splice(position - 1, 0, pin);
  return pins;
}

/**
 * What a pin's target is, in the words of the app's pin row key (`PaneRoute.pinKey`): a Home path,
 * `<workspace>:<path>`, else `<kind>:<what>`.
 */
function pinTargetText(route: PinRoute): string {
  switch (route.kind) {
    case "files":
      return "origin" in route ? (route.path ?? "~") : `${route.workspace}:${route.path ?? ""}`;
    case "file":
      if (route.origin === "host") return route.path;
      if (route.origin === "session") return `session:${route.session}:${route.path}`;
      return `${route.workspace}${route.worktree ? `@${route.worktree}` : ""}:${route.path}`;
    case "session":
    case "thread":
    case "thing":
      return `${route.kind}:${route.id}`;
    case "sessions":
      return `sessions:${route.workspace ?? "all"}`;
    case "panel":
      return `panel:${route.session ?? (route.workspace ? `workspace:${route.workspace}` : "server")}:${route.id}${route.page ? `:${route.page}` : ""}`;
    case "read":
      return `read:${route.session}:${route.url}`;
    case "browser":
      return `browser:${route.url}`;
    case "stream":
      return `stream:${route.name}`;
  }
}

function printPins(title: string, pins: PinWithStatus[]): void {
  printList(
    title,
    pins.map((pin, index) => ({
      id: pin.id,
      status: pin.status,
      title: `${index + 1}. ${pin.label ?? pinTargetText(pin.target)}`,
      meta: pin.label === undefined ? [] : [pinTargetText(pin.target)],
    })),
    { empty: "No pins. Pin something: oppi pin add <link|path|url|session>" },
  );
}

/** One positional argument, the pin reference, or the usage. */
function onePin(args: string[], extra = 0): string {
  const [reference] = args;
  if (!reference || args.length !== 1 + extra) throw new Error(USAGE);
  return reference;
}

/** The session `word` names; when none does, the error also says nothing is at `path`. */
async function sessionRoute(call: ApiCall, word: string, path: string): Promise<PinRoute> {
  try {
    const [id] = await resolveSessionIdTargets([word], call);
    return { kind: "session", id };
  } catch (error) {
    if (error instanceof Error) error.message = `Nothing at ${path}, and ${error.message}`;
    throw error;
  }
}

/**
 * `oppi pin list|add|rename|move|remove`: the owner's pins (`/pins`), the Pinned list every paired
 * device shows. Adding goes through `POST /pins`, which validates the route and checks the target
 * as it does for the app; the other changes write the whole order at the list's revision.
 */
export async function cmdPin(
  connection: LocalApiConnection,
  action: string | undefined,
  args: string[],
  flags: Record<string, string>,
  cwd: string,
): Promise<void> {
  const json = flags.json === "true";
  const { call, output } = createLocalApiCommandContext(connection, json);
  try {
    switch (action ?? "list") {
      case "list": {
        if (args.length > 0) throw new Error(USAGE);
        const result = await call<PinsResponse>("/pins");
        output({ ...result }, () => printPins(`Pins (${result.pins.length})`, result.pins));
        return;
      }
      case "add": {
        const [input] = args;
        if (input === undefined || args.length !== 1) throw new Error(USAGE);
        const parsed = parsePinTarget(input, cwd);
        const target: PinRoute =
          "route" in parsed ? parsed.route : await sessionRoute(call, parsed.session, parsed.path);
        const label = flags.label;
        const result = await call<PinAddResponse>("/pins", {
          method: "POST",
          body: { target, ...(label !== undefined ? { label } : {}) },
        });
        const pin = result.pins.find((entry) => entry.id === result.pinId);
        output({ ...result }, () => {
          writeHumanLine(
            c.green(
              `  ✓ Pinned ${pin?.label ?? pinTargetText(pin?.target ?? target)}  ${c.dim(result.pinId)}`,
            ),
          );
          writeHumanLine("");
          printPins(`Pins (${result.pins.length})`, result.pins);
        });
        return;
      }
      case "rename": {
        const reference = onePin(args, 1);
        const label = args[1] ?? "";
        let id = "";
        const result = await changePins(call, (pins) => {
          id = findPin(pins, reference).id;
          return pins.map((pin) => (pin.id === id ? { ...pin, label } : pin));
        });
        const saved = result.pins.find((pin) => pin.id === id)?.label ?? label;
        output({ ...result, pinId: id }, () => {
          writeHumanLine(c.green(`  ✓ Renamed ${id} to ${saved}`));
          writeHumanLine("");
          printPins(`Pins (${result.pins.length})`, result.pins);
        });
        return;
      }
      case "move": {
        const reference = onePin(args);
        if (flags.to === undefined || !/^\d+$/.test(flags.to)) {
          throw pinError("--to <position> is required", 400, "pin_position_invalid");
        }
        const position = Number(flags.to);
        let id = "";
        const result = await changePins(call, (pins) =>
          movePin(pins, (id = findPin(pins, reference).id), position),
        );
        output({ ...result, pinId: id }, () => {
          writeHumanLine(c.green(`  ✓ Moved ${id} to position ${position}`));
          writeHumanLine("");
          printPins(`Pins (${result.pins.length})`, result.pins);
        });
        return;
      }
      case "remove": {
        const reference = onePin(args);
        let removed: PinWithStatus | undefined;
        const result = await changePins(call, (pins) => {
          removed = findPin(pins, reference);
          return pins.filter((pin) => pin.id !== removed?.id);
        });
        const name = removed ? (removed.label ?? pinTargetText(removed.target)) : reference;
        output({ ...result, pinId: removed?.id }, () => {
          writeHumanLine(c.green(`  ✓ Unpinned ${name}`));
          writeHumanLine("");
          printPins(`Pins (${result.pins.length})`, result.pins);
        });
        return;
      }
      default:
        throw new Error(USAGE);
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (json) {
      writeJsonEnvelope({
        ok: false,
        error: cliJsonErrorFromUnknown(error, message, apiStatus(error)),
      });
      setCapturedCliExitCode(1);
      return;
    }
    writeHumanLine(c.red(`  Error: ${message}`));
    exitCli(1);
  }
}
