import { readFile } from "node:fs/promises";
import { isBuiltin } from "node:module";
import { basename, dirname, join, resolve } from "node:path";
import { isPathWithinRoot } from "./shared/path-utils.js";

/**
 * The seam rule for an owner's plugin (design rule 1: plugins import `oppi/v1` and nothing
 * upstream): its `server` facet imports only `oppi/v1`, `oppi/v1/schema`, Node's own modules,
 * files in its own folder by a relative path, and the packages its own `package.json` lists in
 * `dependencies` or `optionalDependencies` (a DuckDB plugin's `@duckdb/node-api`), but never an
 * `@earendil-works` package, which only `oppi/v1` hands over. A type-only import loads nothing
 * and is not checked. The plugin host checks the rule before the facet runs, so a plugin that
 * breaks it runs no code and fails to load in these words. Built-ins are held to it by
 * `scripts/architecture-layer-rules.mjs` (`plugin-server-imports`).
 */
const FACET_MODULES = new Set(["oppi/v1", "oppi/v1/schema"]);

/** Why the facet `file` of the plugin in `dir` may not load, or undefined. */
export async function facetImportProblem(file: string, dir: string): Promise<string | undefined> {
  const declared = await declaredDependencies(dir);
  const refused = moduleSpecifiers(await readFile(file, "utf8")).filter(
    (specifier) =>
      !FACET_MODULES.has(specifier) &&
      !isBuiltin(specifier) &&
      !(specifier.startsWith(".") && isPathWithinRoot(resolve(dirname(file), specifier), dir)) &&
      !(!specifier.startsWith("@earendil-works/") && declared.has(packageName(specifier) ?? "")),
  );
  if (refused.length === 0) return undefined;
  const named = [...new Set(refused)].map((specifier) => JSON.stringify(specifier)).join(", ");
  return `${basename(file)} imports ${named}: a plugin's ${basename(file)} imports only oppi/v1, oppi/v1/schema, Node's own modules, its own files and the packages its package.json depends on (never an @earendil-works one)`;
}

/** The package a bare specifier names (`@scope/name/sub` → `@scope/name`); undefined for a path. */
function packageName(specifier: string): string | undefined {
  if (specifier.startsWith(".") || specifier.startsWith("/") || specifier.includes(":"))
    return undefined;
  const parts = specifier.split("/");
  return specifier.startsWith("@") ? parts.slice(0, 2).join("/") : parts[0];
}

/** The names in `dir/package.json`'s `dependencies` and `optionalDependencies`. */
async function declaredDependencies(dir: string): Promise<Set<string>> {
  let manifest: { dependencies?: unknown; optionalDependencies?: unknown };
  try {
    manifest = JSON.parse(await readFile(join(dir, "package.json"), "utf8")) as typeof manifest;
  } catch {
    return new Set();
  }
  const names = (value: unknown): string[] =>
    typeof value === "object" && value !== null && !Array.isArray(value) ? Object.keys(value) : [];
  return new Set([...names(manifest?.dependencies), ...names(manifest?.optionalDependencies)]);
}

type Token =
  | { readonly kind: "name" | "punct"; readonly value: string }
  | { readonly kind: "string"; readonly value: string }
  | { readonly kind: "other" };

/** Names after which a `/` starts a regular expression, not a division. */
const BEFORE_EXPRESSION = new Set([
  "return",
  "typeof",
  "instanceof",
  "in",
  "of",
  "new",
  "delete",
  "void",
  "throw",
  "case",
  "do",
  "else",
  "yield",
  "await",
]);

/**
 * The module specifiers `source` (TypeScript or JavaScript) loads, named as string literals:
 * static imports and re-exports (`import … from "x"`, `import "x"`, `export … from "x"`),
 * `import("x")`, and `require("x")`. A type-only declaration (`import type …`, `export type …
 * from`) loads nothing and is left out; one with some `type` names among values is not. A lexer,
 * not a parser: it skips comments, strings, template literals and regular expressions, so a
 * specifier written inside them is none. A specifier built at run time (`import(name)`) is not
 * seen.
 */
export function moduleSpecifiers(source: string): string[] {
  const tokens = tokenize(source);
  const specifiers: string[] = [];
  const stringAt = (index: number): string | undefined => {
    const token = tokens[index];
    return token?.kind === "string" ? token.value : undefined;
  };
  const isPunct = (index: number, value: string): boolean => {
    const token = tokens[index];
    return token?.kind === "punct" && token.value === value;
  };
  const isName = (index: number, value: string): boolean => {
    const token = tokens[index];
    return token?.kind === "name" && token.value === value;
  };
  /** Whether the declaration the next `from` ends began `import type` or `export type`. */
  let typeOnly = false;
  for (let at = 0; at < tokens.length; at++) {
    const token = tokens[at];
    if (token?.kind !== "name" || isPunct(at - 1, ".")) continue;
    let specifier: string | undefined;
    if (token.value === "import" || token.value === "export")
      // `import type from "x"` and `import type, { a }` import a default named `type`.
      typeOnly =
        isName(at + 1, "type") &&
        !isName(at + 2, "from") &&
        !isPunct(at + 2, ",") &&
        !isPunct(at + 2, "=");
    if (token.value === "from") {
      specifier = typeOnly ? undefined : stringAt(at + 1);
      typeOnly = false;
    } else if (token.value === "import")
      specifier = stringAt(at + 1) ?? (isPunct(at + 1, "(") ? stringAt(at + 2) : undefined);
    else if (token.value === "require" && isPunct(at + 1, "(")) specifier = stringAt(at + 2);
    if (specifier !== undefined) specifiers.push(specifier);
  }
  return specifiers;
}

function tokenize(source: string): Token[] {
  const tokens: Token[] = [];
  /** `{` depth, and the depth at each open template `${`, whose `}` resumes the template. */
  let depth = 0;
  const substitutions: number[] = [];
  let at = 0;

  /** Skips template text from `at` to its end or its next `${`. */
  const template = (): void => {
    while (at < source.length) {
      const char = source[at];
      if (char === "\\") at += 2;
      else if (char === "`") {
        at += 1;
        return;
      } else if (char === "$" && source[at + 1] === "{") {
        substitutions.push(depth);
        at += 2;
        return;
      } else at += 1;
    }
  };
  const regexAllowed = (): boolean => {
    const last = tokens.at(-1);
    if (!last) return true;
    if (last.kind === "punct") return !")]}".includes(last.value);
    return last.kind === "name" && BEFORE_EXPRESSION.has(last.value);
  };

  while (at < source.length) {
    const char = source[at] as string;
    const next = source[at + 1];
    if (/\s/.test(char)) at += 1;
    else if (char === "/" && next === "/") {
      const end = source.indexOf("\n", at);
      at = end === -1 ? source.length : end;
    } else if (char === "/" && next === "*") {
      const end = source.indexOf("*/", at + 2);
      at = end === -1 ? source.length : end + 2;
    } else if (char === "'" || char === '"') {
      let value = "";
      at += 1;
      while (at < source.length && source[at] !== char && source[at] !== "\n") {
        if (source[at] === "\\") {
          value += source[at + 1] ?? "";
          at += 2;
        } else value += source[at++];
      }
      at += 1;
      tokens.push({ kind: "string", value });
    } else if (char === "`") {
      at += 1;
      template();
      tokens.push({ kind: "other" });
    } else if (char === "}" && substitutions.at(-1) === depth) {
      substitutions.pop();
      at += 1;
      template();
      tokens.push({ kind: "other" });
    } else if (char === "/" && regexAllowed()) {
      let end = at + 1;
      let inClass = false;
      while (end < source.length && source[end] !== "\n") {
        const each = source[end];
        if (each === "\\") end += 1;
        else if (each === "[") inClass = true;
        else if (each === "]") inClass = false;
        else if (each === "/" && !inClass) break;
        end += 1;
      }
      if (source[end] === "/") {
        at = end + 1;
        while (/[a-z]/i.test(source[at] ?? "")) at += 1;
        tokens.push({ kind: "other" });
      } else {
        at += 1;
        tokens.push({ kind: "punct", value: "/" });
      }
    } else if (/[\p{L}_$]/u.test(char)) {
      const name = /^[\p{L}\p{N}_$]+/u.exec(source.slice(at, at + 256))?.[0] ?? char;
      at += name.length;
      tokens.push({ kind: "name", value: name });
    } else if (/[0-9]/.test(char)) {
      at += /^[0-9a-z_.]+/i.exec(source.slice(at, at + 64))?.[0].length ?? 1;
      tokens.push({ kind: "other" });
    } else {
      if (char === "{") depth += 1;
      else if (char === "}") depth -= 1;
      at += 1;
      tokens.push({ kind: "punct", value: char });
    }
  }
  return tokens;
}
