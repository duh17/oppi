/**
 * Status-line sidecar helper for `agy` panes.
 *
 * `agy` pipes statusLine JSON on stdin; this script keeps only an allow-list of
 * non-private fields (`conversationId`, `model`, `contextUsedPercent`) in the
 * pane's 0700 folder (0600 file, atomic rename), writing only when the first
 * conversation id, the model, or the rounded context percentage changes. It never
 * prints and never throws.
 */
import { Buffer } from "node:buffer";
import { chmodSync, existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import process from "node:process";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_STDIN_BYTES = 256 * 1024;

function isUuid(value) {
  return typeof value === "string" && UUID.test(value);
}

function modelOf(value) {
  if (typeof value === "string") {
    const trimmed = value.trim();
    return trimmed || undefined;
  }
  if (!value || typeof value !== "object") return undefined;
  const candidate = value.display_name ?? value.id;
  if (typeof candidate !== "string") return undefined;
  const trimmed = candidate.trim();
  return trimmed || undefined;
}

function contextPercentOf(value) {
  if (!value || typeof value !== "object") return undefined;
  const pct = value.used_percentage;
  if (typeof pct !== "number" || !Number.isFinite(pct)) return undefined;
  return Math.min(100, Math.max(0, pct));
}

function roundedPercent(value) {
  return value === undefined ? undefined : Math.round(value);
}

function readExisting(file) {
  try {
    const parsed = JSON.parse(readFileSync(file, "utf8"));
    if (!parsed || typeof parsed !== "object") return undefined;
    if (!isUuid(parsed.conversationId)) return undefined;
    const pct =
      typeof parsed.contextUsedPercent === "number" && Number.isFinite(parsed.contextUsedPercent)
        ? Math.min(100, Math.max(0, parsed.contextUsedPercent))
        : undefined;
    return {
      conversationId: parsed.conversationId,
      model: typeof parsed.model === "string" ? parsed.model : undefined,
      contextUsedPercent: pct,
    };
  } catch {
    return undefined;
  }
}

async function readStdin() {
  const chunks = [];
  let total = 0;
  for await (const chunk of process.stdin) {
    const buf = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk;
    if (total + buf.length > MAX_STDIN_BYTES) {
      chunks.push(buf.subarray(0, MAX_STDIN_BYTES - total));
      break;
    }
    chunks.push(buf);
    total += buf.length;
  }
  return Buffer.concat(chunks).toString("utf8");
}

async function main() {
  const target = process.argv[2];
  if (!target) return;
  if (!existsSync(dirname(target))) return;

  const raw = await readStdin();
  if (!raw.trim()) return;

  const data = JSON.parse(raw);
  if (!data || typeof data !== "object") return;

  const conversationId = data.conversation_id;
  if (!isUuid(conversationId)) return;

  const model = modelOf(data.model);
  const contextUsedPercent = contextPercentOf(data.context_window);

  const existing = readExisting(target);
  if (existing) {
    // Keep the first valid conversation id recorded for this pane.
    if (existing.conversationId !== conversationId) return;
    // Rewrite only when the model or rounded contextUsedPercent changed.
    if (
      existing.model === model &&
      roundedPercent(existing.contextUsedPercent) === roundedPercent(contextUsedPercent)
    ) {
      return;
    }
  }

  const next = {
    conversationId,
    ...(model !== undefined ? { model } : {}),
    ...(contextUsedPercent !== undefined ? { contextUsedPercent } : {}),
  };

  const temp = `${target}.${process.pid}.${Date.now()}.tmp`;
  try {
    writeFileSync(temp, `${JSON.stringify(next)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, target);
  } catch {
    try {
      rmSync(temp, { force: true });
    } catch {
      // Ignore cleanup failures.
    }
  }
}

try {
  await main();
} catch {
  // Never throw or print on failure.
}
