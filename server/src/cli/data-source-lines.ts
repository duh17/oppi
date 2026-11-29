import type { SourceDescription } from "../types/sources.js";

/**
 * A data source in words, as `oppi datasource list` prints it and as `oppi render`
 * (`view-check/check-view.ts`) prints it under a path it refuses: the path to write, the description, each
 * parameter with its values and default, and the columns a chart's fields name. Plain text with
 * no imports beyond types, so the checker can load it without the server's packages.
 */
export function dataSourceLines(source: SourceDescription): string[] {
  const properties = Object.entries(
    (source.params as { properties?: Record<string, Record<string, unknown>> }).properties ?? {},
  );
  const required = (source.params as { required?: unknown }).required;
  const lines = [
    dataSourcePath(source),
    `  ${source.description}`,
    `  ${KIND_WORDS[source.kind] ?? source.kind} · extension ${source.extension}`,
  ];
  if (properties.length === 0) lines.push("  params: none");
  else lines.push("  params:");
  const paramWidth = Math.max(0, ...properties.map(([name]) => name.length));
  for (const [name, schema] of properties) {
    const facts = [paramValues(schema)];
    if (schema.default !== undefined) facts.push(`default ${String(schema.default)}`);
    if (Array.isArray(required) && required.includes(name)) facts.push("required");
    const words = typeof schema.description === "string" ? ` — ${schema.description}` : "";
    lines.push(`    ${name.padEnd(paramWidth)}  ${facts.join("; ")}${words}`);
  }
  const columns = Object.entries(source.columns);
  if (columns.length > 0) {
    lines.push("  columns:");
    const columnWidth = Math.max(...columns.map(([name]) => name.length));
    for (const [name, words] of columns) lines.push(`    ${name.padEnd(columnWidth)}  ${words}`);
  }
  return lines;
}

/** What each kind of data source answers, in words. */
const KIND_WORDS: Readonly<Record<SourceDescription["kind"], string>> = {
  rows: "table (CSV)",
  geojson: "map (GeoJSON)",
  audio: "audio (a track the app plays)",
};

/** The extension a document writes for each kind: `.csv`, `.geojson` for a map, `.audio`. */
const KIND_EXTENSIONS: Readonly<Record<SourceDescription["kind"], string>> = {
  rows: "csv",
  geojson: "geojson",
  audio: "audio",
};

/** What a document writes to read it: `datasource:usage/daily.csv`, `example/places.geojson`. */
function dataSourcePath(source: Pick<SourceDescription, "name" | "kind">): string {
  return `datasource:${source.name}.${KIND_EXTENSIONS[source.kind] ?? "csv"}`;
}

/** A parameter's values in words: `one of auto | 1m | 5m`, `whole number 1–100`, `text`. */
function paramValues(schema: Record<string, unknown>): string {
  if (schema.type === "array") {
    const items = schema.items;
    return `comma-separated list of ${typeof items === "object" && items !== null ? paramValues(items as Record<string, unknown>) : "values"}`;
  }
  if (Array.isArray(schema.enum)) return `one of ${schema.enum.map(String).join(" | ")}`;
  const bounds =
    schema.minimum !== undefined || schema.maximum !== undefined
      ? ` ${String(schema.minimum ?? "")}–${String(schema.maximum ?? "")}`
      : "";
  switch (schema.type) {
    case "integer":
      return `whole number${bounds}`;
    case "number":
      return `number${bounds}`;
    case "boolean":
      return "true | false";
    default: {
      const facts = [
        typeof schema.pattern === "string" ? `matching ${schema.pattern}` : "",
        typeof schema.maxLength === "number" ? `up to ${schema.maxLength} characters` : "",
      ].filter(Boolean);
      return `text${facts.length > 0 ? ` ${facts.join(", ")}` : ""}`;
    }
  }
}
