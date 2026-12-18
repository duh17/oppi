/**
 * JSON with object keys sorted. Clients do not promise key order: Apple's `JSONEncoder`
 * orders keys differently from one encode to the next, so a resent attachment ref must
 * not read as a different payload.
 */
export function canonicalJson(value: unknown): string {
  return JSON.stringify(value, (_key, field: unknown) => {
    if (field === null || typeof field !== "object" || Array.isArray(field)) return field;
    const record = field as Record<string, unknown>;
    const sorted: Record<string, unknown> = {};
    for (const key of Object.keys(record).sort()) sorted[key] = record[key];
    return sorted;
  });
}
