/** `oppi pair --code`: mint, print, or clear the pairing code (`server/src/pairing-code.ts`). */

import * as c from "../../ansi.js";
import { SHORT_INVITE_MAX_TTL_MS } from "../../device-pairing.js";
import { mintPairingCode, resolveInviteHost } from "../../invite.js";
import { DEFAULT_PAIRING_CODE_TTL_MS } from "../../pairing-code.js";
import type { CliConfigStorage } from "../connection-config.js";
import { writeHumanLine } from "../output.js";

/** `oppi pair --code` flags; each is the parser's string, "true" for a bare flag. */
export interface PairCodeFlags {
  code?: string;
  preapproved?: string;
  revoke?: string;
  name?: string;
}

export interface PairCodeRequest {
  revoke: boolean;
  preapproved: boolean;
  label?: string;
}

function pairUsageError(message: string): never {
  process.stderr.write(`Error: ${message}\n`);
  process.exit(1);
}

/** Validate the code flags; `undefined` when this is not a `--code` run. */
export function pairCodeRequest(flags: PairCodeFlags): PairCodeRequest | undefined {
  for (const flag of ["code", "preapproved", "revoke"] as const) {
    if (flags[flag] !== undefined && flags[flag] !== "true") {
      pairUsageError(`--${flag} takes no value (got "${flags[flag]}")`);
    }
  }
  if (flags.code === undefined) {
    const stray = (["preapproved", "revoke", "name"] as const).find((f) => flags[f] !== undefined);
    if (stray) pairUsageError(`--${stray} works only with --code`);
    return undefined;
  }
  const label = flags.name?.trim();
  if (flags.name !== undefined && (flags.name === "true" || !label)) {
    pairUsageError('--name needs a label, like --name "Alex\'s iPhone"');
  }
  return {
    revoke: flags.revoke === "true",
    preapproved: flags.preapproved === "true",
    ...(label ? { label } : {}),
  };
}

/** `--code --revoke`: clear the unused code; an outstanding invite link is left alone. */
export function clearPairCode(storage: CliConfigStorage, jsonOutput: boolean): void {
  const cleared = storage.clearPairingCode();
  if (jsonOutput) process.stdout.write(JSON.stringify({ cleared }, null, 2) + "\n");
  else if (cleared) writeHumanLine(c.green("  ✓ Cleared the unused pairing code."));
  else writeHumanLine(c.dim("  No pairing code was outstanding."));
}

export function cmdPairCode(
  storage: CliConfigStorage,
  request: PairCodeRequest,
  options: {
    requestedName: string | undefined;
    hostOverride: string | undefined;
    jsonOutput: boolean;
    ttlMs: number | undefined;
    shortHostLabel: (host: string) => string;
  },
): void {
  const { jsonOutput, ttlMs } = options;
  // The code pairs a device on its own: print it only where a person reads it, never into a
  // log a pipe or service captures, as with first-run invites. `--json` is an explicit ask.
  if (!jsonOutput && !process.stdout.isTTY) {
    pairUsageError("Not a terminal, so no code was minted. Run it in a terminal, or add --json.");
  }
  let minted;
  try {
    minted = mintPairingCode(
      storage,
      (override) => resolveInviteHost(storage.getConfig(), override),
      options.shortHostLabel,
      {
        ttlMs,
        hostOverride: options.hostOverride,
        requestedName: options.requestedName,
        preapproved: request.preapproved,
        ...(request.label ? { label: request.label } : {}),
      },
    );
  } catch (err: unknown) {
    pairUsageError(err instanceof Error ? err.message : String(err));
  }
  if (jsonOutput) {
    process.stdout.write(JSON.stringify(minted, null, 2) + "\n");
    return;
  }
  writeHumanLine("");
  writeHumanLine("  In Oppi, pair with a code and type:");
  writeHumanLine(`  Server:  ${c.bold(minted.address)}`);
  writeHumanLine(`  Code:    ${c.bold(minted.code)}`);
  writeHumanLine("");
  writeHumanLine(c.dim(`  Single use. Expires ${new Date(minted.expiresAt).toLocaleString()}.`));
  if (minted.preapproved) {
    writeHumanLine(
      c.yellow("  Pre-approved: the device pairs without approval on your other devices."),
    );
  } else if (
    storage.isPaired() &&
    (ttlMs ?? DEFAULT_PAIRING_CODE_TTL_MS) > SHORT_INVITE_MAX_TTL_MS
  ) {
    writeHumanLine(
      c.yellow("  A paired device must approve the new device within 2 minutes of it pairing."),
    );
  }
  writeHumanLine(c.dim("  A new code replaces this one; 'oppi pair --code --revoke' clears it."));
  writeHumanLine("");
}
