/** `oppi pair --code`: mint, print, or clear the pairing code (`server/src/pairing-code.ts`). */

import * as c from "../../ansi.js";
import { SHORT_INVITE_MAX_TTL_MS } from "../../shared/device-pairing.js";
import { mintPairingCode, resolveInviteHost } from "../../invite.js";
import { DEFAULT_PAIRING_CODE_TTL_MS, MAX_PAIRING_CODE_USES } from "../../pairing-code.js";
import type { CliConfigStorage } from "../connection-config.js";
import { writeHumanLine } from "../output.js";

/** `oppi pair --code` flags; each is the parser's string, "true" for a bare flag. */
export interface PairCodeFlags {
  code?: string;
  preapproved?: string;
  revoke?: string;
  name?: string;
  "max-uses"?: string;
  check?: string;
}

export interface PairCodeRequest {
  revoke: boolean;
  preapproved: boolean;
  label?: string;
  maxUses?: number;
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
    const stray = (["preapproved", "revoke", "name", "max-uses"] as const).find(
      (f) => flags[f] !== undefined,
    );
    if (stray) pairUsageError(`--${stray} works only with --code`);
    return undefined;
  }
  const label = flags.name?.trim();
  if (flags.name !== undefined && (flags.name === "true" || !label)) {
    pairUsageError('--name needs a label, like --name "Alex\'s iPhone"');
  }
  const usesFlag = flags["max-uses"];
  const maxUses = usesFlag === undefined ? undefined : Number(usesFlag);
  if (
    maxUses !== undefined &&
    (!/^\d+$/.test(usesFlag ?? "") || maxUses < 1 || maxUses > MAX_PAIRING_CODE_USES)
  ) {
    pairUsageError(
      `--max-uses takes a whole number from 1 to ${MAX_PAIRING_CODE_USES} (got "${usesFlag}")`,
    );
  }
  return {
    revoke: flags.revoke === "true",
    preapproved: flags.preapproved === "true",
    ...(label ? { label } : {}),
    ...(maxUses !== undefined ? { maxUses } : {}),
  };
}

/**
 * `--code --revoke`: clear the code so it pairs no more devices. Devices it already paired and an
 * outstanding invite link are left alone.
 */
export function clearPairCode(storage: CliConfigStorage, jsonOutput: boolean): void {
  const cleared = storage.clearPairingCode();
  if (jsonOutput) process.stdout.write(JSON.stringify({ cleared }, null, 2) + "\n");
  else if (cleared) {
    writeHumanLine(c.green("  ✓ Cleared the pairing code. Devices it paired stay paired."));
  } else writeHumanLine(c.dim("  No pairing code was outstanding."));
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
      (override, tailnet) => resolveInviteHost(storage.getConfig(), override, tailnet),
      options.shortHostLabel,
      {
        ttlMs,
        hostOverride: options.hostOverride,
        requestedName: options.requestedName,
        preapproved: request.preapproved,
        ...(request.label ? { label: request.label } : {}),
        ...(request.maxUses !== undefined ? { maxUses: request.maxUses } : {}),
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
  const uses = minted.maxUses === 1 ? "Single use" : `Pairs up to ${minted.maxUses} devices`;
  writeHumanLine(c.dim(`  ${uses}. Expires ${new Date(minted.expiresAt).toLocaleString()}.`));
  if (minted.preapproved) {
    writeHumanLine(
      c.yellow(
        minted.maxUses === 1
          ? "  Pre-approved: the device pairs without approval on your other devices."
          : "  Pre-approved: each device pairs without approval on your other devices.",
      ),
    );
  } else if (minted.maxUses > 1) {
    writeHumanLine(
      c.yellow(
        "  Once a device is paired, a paired device must approve each new one within 2 minutes.",
      ),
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
  writeHumanLine(c.dim("  'oppi status' shows its uses left."));
  writeHumanLine("");
}
