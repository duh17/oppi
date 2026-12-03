#!/usr/bin/env bun
// Compares the Rex on this machine with the API surface the app's Rex client
// was written for (dev/rex.md, "Upstream watch").
//
//   bun clients/apple/scripts/rex-api-watch.ts           # diff; exit 1 on a change
//   bun clients/apple/scripts/rex-api-watch.ts --record  # rewrite the baseline
//
// The methods and terminal events checked are the string literals the client's
// Swift sources name (clients/apple/Oppi/Features/Rex), so a new call is
// checked without editing this script. The baseline keeps each one's schema
// flattened to "path: type" lines, which diff readably.

import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const appleRoot = join(import.meta.dir, "..");
const sources = join(appleRoot, "Oppi/Features/Rex");
const baselinePath = join(appleRoot, "scripts/rex-api-baseline.json");
const appHelper = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex";

type Schema = { type?: string | string[]; properties?: Record<string, Schema>; items?: Schema; required?: string[] };
type Baseline = {
  rexVersion: string;
  apiRevision: number;
  methods: Record<string, string[]>;
  events: Record<string, string[]>;
};

function rexBinary(): string {
  if (process.env.REX) return process.env.REX;
  try {
    return execFileSync("/bin/sh", ["-c", "command -v rex"], { encoding: "utf8" }).trim() || appHelper;
  } catch {
    return appHelper;
  }
}

function rex(...args: string[]): string {
  return execFileSync(rexBinary(), ["--autostart=false", ...args], { encoding: "utf8", maxBuffer: 64 << 20 });
}

/** "path: type" for every property, `*` marking a required one. */
function flatten(schema: Schema | undefined, path = ""): string[] {
  if (!schema) return [];
  const type = Array.isArray(schema.type) ? schema.type.join("|") : (schema.type ?? "any");
  const lines = [`${path || "."}: ${type}`];
  for (const [key, child] of Object.entries(schema.properties ?? {})) {
    const mark = schema.required?.includes(key) ? "*" : "";
    lines.push(...flatten(child, `${path}.${key}${mark}`));
  }
  if (schema.items) lines.push(...flatten(schema.items, `${path}[]`));
  return lines;
}

function swiftLiterals(): Set<string> {
  const found = new Set<string>();
  const walk = (dir: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.name.endsWith(".swift")) {
        for (const match of readFileSync(path, "utf8").matchAll(/"([a-z_][a-z0-9_.]*)"/g)) found.add(match[1]);
      }
    }
  };
  walk(sources);
  return found;
}

function current(): Baseline {
  const version = rex("version");
  const rexVersion = /^rex (\S+)/m.exec(version)?.[1] ?? "unknown";
  const apiRevision = Number(/api: revision (\d+)/.exec(version)?.[1] ?? -1);
  const help = JSON.parse(rex("api", "call", "help.all")) as {
    methods: { name: string; input_schema?: Schema; output_schema?: Schema }[];
    block_types: { creator: string; methods: { invoke: { method: string }; args_schema?: Schema; output_schema?: Schema }[] }[];
  };
  const creators = JSON.parse(rex("api", "call", "block_creator.list")) as {
    creators: { name: string; api?: { events?: Record<string, Schema> } }[];
  };
  const literals = swiftLiterals();
  const methods: Record<string, string[]> = {};
  const describe = (name: string, input: Schema | undefined, output: Schema | undefined) => {
    if (literals.has(name)) methods[name] = [...flatten(input, "in"), ...flatten(output, "out")];
  };
  for (const method of help.methods) describe(method.name, method.input_schema, method.output_schema);
  for (const type of help.block_types) {
    for (const method of type.methods) describe(method.invoke.method, method.args_schema, method.output_schema);
  }
  const events: Record<string, string[]> = {};
  const terminal = creators.creators.find((c) => c.name === "com.superlogical.terminal");
  for (const [name, schema] of Object.entries(terminal?.api?.events ?? {})) {
    if (literals.has(name)) events[name] = flatten(schema);
  }
  return { rexVersion, apiRevision, methods, events };
}

function diff(kind: string, before: Record<string, string[]>, after: Record<string, string[]>): number {
  let changes = 0;
  for (const name of [...new Set([...Object.keys(before), ...Object.keys(after)])].sort()) {
    const was = new Set(before[name] ?? []);
    const now = new Set(after[name] ?? []);
    if (!before[name]) console.log(`+ ${kind} ${name} (newly called, or new in Rex)`);
    else if (!after[name]) console.log(`- ${kind} ${name} (no longer called, or gone from Rex)`);
    const removed = [...was].filter((line) => !now.has(line));
    const added = [...now].filter((line) => !was.has(line));
    if (!removed.length && !added.length && before[name] && after[name]) continue;
    changes++;
    if (before[name] && after[name]) console.log(`~ ${kind} ${name}`);
    for (const line of removed) console.log(`    - ${line}`);
    for (const line of added) console.log(`    + ${line}`);
  }
  return changes;
}

const now = current();
if (process.argv.includes("--record")) {
  writeFileSync(baselinePath, `${JSON.stringify(now, null, 1)}\n`);
  console.log(`Recorded Rex ${now.rexVersion}, API revision ${now.apiRevision}: ${Object.keys(now.methods).length} methods, ${Object.keys(now.events).length} events.`);
  process.exit(0);
}
if (!existsSync(baselinePath)) {
  console.error(`No baseline at ${baselinePath}; run with --record.`);
  process.exit(2);
}
const baseline = JSON.parse(readFileSync(baselinePath, "utf8")) as Baseline;
console.log(`Baseline: Rex ${baseline.rexVersion}, API revision ${baseline.apiRevision}`);
console.log(`This Mac: Rex ${now.rexVersion}, API revision ${now.apiRevision}`);
const changes = diff("method", baseline.methods, now.methods) + diff("event", baseline.events, now.events);
console.log(changes ? `${changes} schema change(s) in what the client uses.` : "No schema change in what the client uses.");
process.exit(changes || now.apiRevision !== baseline.apiRevision ? 1 : 0);
