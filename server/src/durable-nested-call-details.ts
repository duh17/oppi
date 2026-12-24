import type { JsonValue } from "@earendil-works/chord/json";
import { NestedCallDoc, type Extension } from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import { utf8ByteLength } from "./shared/utf8.js";
import { sanitizeToolResultDetails } from "./shared/visual-schema.js";

/** One call's details larger than this as JSON stay out of the result: clients show none either. */
const MAX_CALL_DETAILS_BYTES = 8 * 1024;
/** All calls' details together, at most; the call that would pass it and later ones get none. */
const MAX_DETAILS_BYTES = 32 * 1024;
/** Calls whose details are read, at most: clients show no more calls of a script than these. */
const MAX_DETAILS_ROWS = 256;

/**
 * pi-durable's `codemode` with each script call's own result details on its row of the result's
 * `details.calls` (`details`), so a client finds what a nested call reported (a spawned child's
 * conversation, say) after the call ended, as it does for a model-issued call. Read from the
 * call's `NestedCallDoc` before the script's call settles and retires it. Stored sanitized, as
 * clients get the result's details whole.
 */
export function withNestedCallDetails(extension: Extension): Extension {
  return {
    ...extension,
    tools: extension.tools?.map((tool) =>
      tool.name !== CODEMODE_TOOL_NAME
        ? tool
        : {
            ...tool,
            execute: async (args, api, context) => {
              const result = await tool.execute(args, api, context);
              // A park has no details.
              if ("kind" in result) return result;
              const details = result.details as Record<string, JsonValue> | undefined;
              const calls = details?.calls;
              if (!details || !Array.isArray(calls) || calls.length === 0) return result;
              let budget = MAX_DETAILS_BYTES;
              const rows: JsonValue[] = [];
              for (const row of calls) {
                // Spent or past what clients show: the rest keep their rows without a read.
                if (budget < 0 || rows.length === MAX_DETAILS_ROWS) {
                  rows.push(...calls.slice(rows.length));
                  break;
                }
                const id = (row as { id?: unknown } | null)?.id;
                const nested =
                  typeof id === "number"
                    ? await api.snapshot(NestedCallDoc, api.taskId, `c${id}`, context)
                    : undefined;
                const own = nested?.result?.details;
                const sanitized =
                  own === undefined || own === null
                    ? undefined
                    : (sanitizeToolResultDetails(own).details as JsonValue);
                const bytes =
                  sanitized === undefined ? 0 : utf8ByteLength(JSON.stringify(sanitized));
                if (sanitized === undefined || bytes > MAX_CALL_DETAILS_BYTES) {
                  rows.push(row);
                  continue;
                }
                budget -= bytes;
                if (budget < 0) {
                  rows.push(row);
                  continue;
                }
                rows.push({ ...(row as Record<string, JsonValue>), details: sanitized });
              }
              return { ...result, details: { ...details, calls: rows } };
            },
          },
    ),
  };
}
