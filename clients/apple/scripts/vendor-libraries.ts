#!/usr/bin/env bun
/**
 * Vendors and hashes the libraries the app bundles, as `protocol/libraries.json` lists them:
 * third-party npm packages for JavaScriptCore (`VegaEngine`: `vega`, `vega-lite`, and
 * `vega-interpreter`, the CSP-safe expression evaluator that keeps charts free of `eval` and
 * `Function`) and sandboxed `oppi-view://` web views (`three` + selected addons), plus
 * first-party repo-maintained web helpers (`oppi/stage`, hashed without an npm tarball).
 *
 *   bun clients/apple/scripts/vendor-libraries.ts           # write the files and their hashes
 *   bun clients/apple/scripts/vendor-libraries.ts --check   # exit 1 if a tracked file or hash differs
 *
 * Supply chain: every third-party npm tarball must match the entry's pinned `integrity` before a
 * byte of it is read. Files ship as published or minified with `bun build --minify --no-bundle`,
 * except `vega-interpreter`: it is published only as an ES module that imports three `vega-util`
 * names, so it is wrapped into a classic script that takes them from the `vega` global (the same
 * `vega-util` that `vega.min.js` bundles) and publishes `globalThis.vegaInterpreter`; the wrap
 * asserts the exact import and export lines, so a new upstream shape fails here instead of
 * shipping. The manifest records each shipped file's SHA-256 and size, and every third-party
 * licence file (`VegaEngine-LICENSES.md`, `Three-LICENSES.md`) records versions, hashes and
 * licence texts; all are generated together, so none can drift.
 */
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";

interface LibraryFile {
  /** Path under the manifest's `resources` folder. */
  path: string;
  /** Path inside the npm tarball; omitted for first-party files maintained in the repo. */
  source?: string;
  /** Minify with `bun build --minify --no-bundle --target=browser`. */
  minify?: boolean;
  sha256: string;
  bytes: number;
}

interface Library {
  name: string;
  version: string;
  runtime: "jsc" | "web";
  /** The npm tarball's `dist.integrity`; omitted for first-party libraries. */
  integrity?: string;
  files: LibraryFile[];
  licence?: { spdx: string; file: string };
  importMap: Record<string, string>;
}

interface Manifest {
  /** Repository path the file and licence paths are relative to. */
  resources: string;
  libraries: Library[];
}

const SCRIPT = "clients/apple/scripts/vendor-libraries.ts";
const REPO = join(import.meta.dir, "..", "..", "..");
const MANIFEST_PATH = join(REPO, "protocol", "libraries.json");

/**
 * Packages the two browser bundles compile in (Vega's and Vega-Lite's production dependencies,
 * less their command-line tools), at the versions Vega 6.4 and Vega-Lite 6.5 resolve to. Only
 * their licence texts ship, in `VegaEngine-LICENSES.md`: ISC, MIT and BSD ask for the notice
 * in every copy.
 */
const BUNDLED: Array<{ name: string; version: string; integrity: string }> = [
  ["d3-array", "3.2.4", "sha512-tdQAmyA18i4J7wprpYq8ClcxZy3SC31QMeByyCFyRt7BVHdREQZ5lpzoe5mFEYZUWe+oq8HBvk9JjpibyEV4Jg=="],
  ["d3-color", "3.1.1", "sha512-lfab8x0Bj0UO7SNsY8dZSbNIA6ipbkE3X0NG9nqjCu6CfCHZseuDnOSJY7hidKrjpP++i1M2qT+FlAdPKYRilA=="],
  ["d3-delaunay", "6.0.6", "sha512-DMQIEvSJhZCB6pwedcXaAlQ+MeKU5LlM2XakKtc73b/VM+RBiI1SRXycOEOKg2jsKj4zZ9F0KGYG6nCGwwWu/g=="],
  ["d3-dispatch", "3.0.2", "sha512-sAzH4Y4nsLo8eSqw5jKiZt+LU2wZmL/qS+OkxQGjhwazB/D7TY34R/QK1eshfGr7cZEKymKZ/Haem7m+lu98Sg=="],
  ["d3-dsv", "3.0.2", "sha512-FUnXhX7I4/AXyRCZzwfZTDGSq8PGZ4oR0tiCBqNGOZMsDrQ+6sIWNQnBzcCGhzJKZ6uCvCezTwflUqI209RRiQ=="],
  ["d3-ease", "3.0.2", "sha512-B5znKqRmKROAN4oHWQ50W/qisVjA9GXh2WMsVKdFVp4DxWmcrOsweqgUOUVsv5th96kwaZlokU6SlV4J3gak1w=="],
  ["d3-force", "3.0.1", "sha512-kAaaHLFebBYwgi5cYBXAI8vKrQFMCD2MEswj2QuPKKbdU1wYLc8WXtS7O8F/b6POCIe3gJjY6hkDstHi1yMETQ=="],
  ["d3-format", "3.1.3", "sha512-+F+/49swqmGuQJmSKnVMIDH/QkEFV5li9QRj0xm/KhyAUBv099O5PrvpQFxBp24PYph17Mnvt9mjKQV0ii0nMA=="],
  ["d3-geo", "3.1.2", "sha512-5R8ZgDQorIxmauv7R6gpE/ndz+Z0qAZssigq0aXFdvPHdY41RqtW02jrRUQAL724NdPABYXo1+gQEGBBr7uKNg=="],
  ["d3-geo-projection", "4.0.0", "sha512-p0bK60CEzph1iqmnxut7d/1kyTmm3UWtPlwdkM31AU+LW+BXazd5zJdoCn7VFxNCHXRngPHRnsNn5uGjLRGndg=="],
  ["d3-hierarchy", "3.1.3", "sha512-GRajN5ZcnEwYFWqqdzhG1qJ3+fDg6WWzk47TJg7ePY7yvYAgRfD2r1mUx+wviBOWuCwamCUzjwMSdato43jbGA=="],
  ["d3-interpolate", "3.0.2", "sha512-IRzGU62DtxhvsnSTWMQIdnoZ6gA+BCWwBon1EJI6SjoN595799b6z/QRBzXfFhE8iupUPp3042yBNo0STPqnzQ=="],
  ["d3-path", "3.1.1", "sha512-jsbgV8zIT38ReB9O7X7gcLndTQRONSqNNd+oGIaTBdUug4r5jFmp0N6RY9R5GWbdUDucn0qoTGyfjapT4tDhcg=="],
  ["d3-quadtree", "3.0.2", "sha512-9Lu9mqJKRbIk0d6mKDjpvPURaPdwHVK5CYbcdd0/4vBgz4ldz/7TIOse3kNERsByGNfld58KEco507AztJWyTQ=="],
  ["d3-scale", "4.0.3", "sha512-66cWobCNzcMvlfoaDHCxuIv9TBUWG1BLOWdv9kHHFuCr1JdqAWPvTmsaEYDD5NRMyWZ5+7u0GqiCDfMXMqh3hg=="],
  ["d3-scale-chromatic", "3.1.1", "sha512-lA5gfN2yMvmChubmptnDiBfeGpHD7Yb1EbvCz0TZE0WHXhyR6W2allPuhKtzV5ILQRqeOdefF0qYtERReLUBDg=="],
  ["d3-shape", "3.2.1", "sha512-dm2o+lbKdzg9tY7GEag/dB9hcbodLfwkE/DkvqbELJXaMz0yKzWWhZqhbI7CKubukA7HnRyz0avdtvi7EPxPvw=="],
  ["d3-time", "3.1.1", "sha512-Ze7rjrhMzdeulh0/hjcfFj7XLAHOfowtEMfsoG6DU866HPynQNW7Wfen6hzXcqKTv8XzxvF6Hzr5XD6bMHr2ug=="],
  ["d3-time-format", "4.1.1", "sha512-22XaqjyCjpqgda20erhsOjGmC3vvYwTNYniKAd45W5UWLDF43moeOuV9qYpRqobIlsnK0UhnKZjUUJm3VgORUA=="],
  ["d3-timer", "3.0.2", "sha512-1Il1aliroVSErrv5aulRBxAY+7+DnaoLIWGd1C6SsBTWDeobWiP/V69vwb8vT6abR1kKwaNe1196pmaQ1fK90A=="],
  ["delaunator", "5.1.0", "sha512-AGrQ4QSgssa1NGmWmLPqN5NY2KajF5MqxetNEO+o0n3ZwZZeTmt7bBnvzHWrmkZFxGgr4HdyFgelzgi06otLuQ=="],
  ["internmap", "2.0.3", "sha512-5Hh7Y1wQbvY5ooGgPbDaL5iYLAPzMTUrjMulskHLH6wnv/A+1q5rgEaiuqEjB+oxGXIVZs1FF+R/KPN3ZSQYYg=="],
  ["json-stringify-pretty-compact", "4.0.0", "sha512-3CNZ2DnrpByG9Nqj6Xo8vqbjT4F6N+tb4Gb28ESAZjYZ5yqvmc56J+/kuIwkaAMOyblTQhUW7PxMkUb8Q36N3Q=="],
  ["robust-predicates", "3.0.3", "sha512-NS3levdsRIUOmiJ8FZWCP7LG3QpJyrs/TE0Zpf1yvZu8cAJJ6QMW92H1c7kWpdIHo8RvmLxN/o2JXTKHp74lUA=="],
  ["topojson-client", "3.1.0", "sha512-605uxS6bcYxGXw9qi62XyrV6Q3xwbndjachmNxu8HWTtVPxZfEJN9fd/SZS1Q54Sn2y0TMyMxFj/cJINqGHrKw=="],
].map(([name, version, integrity]) => ({ name: name ?? "", version: version ?? "", integrity: integrity ?? "" }));

const CACHE = join(import.meta.dir, "..", ".build", "libraries");

type Pin = { name: string; version: string; integrity: string };

function requirePin(library: Library): Pin {
  if (!library.integrity) {
    throw new Error(`${library.name}@${library.version}: missing tarball integrity`);
  }
  return { name: library.name, version: library.version, integrity: library.integrity };
}

function minifyESM(source: string, filePath: string): string {
  const dir = mkdtempSync(join(tmpdir(), "oppi-vendor-min-"));
  try {
    const input = join(dir, basename(filePath));
    writeFileSync(input, source);
    return execFileSync(
      "bun",
      ["build", "--minify", "--no-bundle", "--target=browser", input],
      { maxBuffer: 16 * 1024 * 1024 },
    ).toString("utf8");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function tarball(pin: Pin): Buffer {
  const path = join(CACHE, `${pin.name}-${pin.version}.tgz`);
  if (!existsSync(path)) {
    mkdirSync(CACHE, { recursive: true });
    const url = `https://registry.npmjs.org/${pin.name}/-/${pin.name}-${pin.version}.tgz`;
    execFileSync("curl", ["-sSfL", "--proto", "=https", "-o", path, url]);
  }
  const bytes = readFileSync(path);
  const integrity = `sha512-${createHash("sha512").update(bytes).digest("base64")}`;
  if (integrity !== pin.integrity) {
    throw new Error(`${pin.name}@${pin.version}: integrity ${integrity} is not the pinned ${pin.integrity}`);
  }
  return bytes;
}

function extract(pin: Pin, member: string): string {
  const path = join(CACHE, `${pin.name}-${pin.version}.tgz`);
  tarball(pin);
  return execFileSync("tar", ["-xzOf", path, member], { maxBuffer: 16 * 1024 * 1024 }).toString("utf8");
}

const INTERPRETER_IMPORT = "import { ascending, isString, DisallowedObjectProperties } from 'vega-util';";
const INTERPRETER_EXPORT = "export { expression as expressionInterpreter };";

/** The ES module as a classic script: `vega-util` from the `vega` global, the result on `globalThis`. */
function wrapInterpreter(source: string, version: string): string {
  const lines = source.split("\n");
  if (lines[0] !== INTERPRETER_IMPORT) throw new Error(`vega-interpreter: unexpected first line ${lines[0]}`);
  const exportIndex = lines.lastIndexOf(INTERPRETER_EXPORT);
  if (exportIndex < 0) throw new Error("vega-interpreter: export line not found");
  if (lines.some((line, index) => index !== 0 && /^\s*(import|export)\b/.test(line) && index !== exportIndex)) {
    throw new Error("vega-interpreter: more imports or exports than the wrap expects");
  }
  const body = lines.slice(1, exportIndex).join("\n");
  return [
    `// vega-interpreter ${version}, wrapped by ${SCRIPT}.`,
    "(function () {",
    "\"use strict\";",
    "const { ascending, isString, DisallowedObjectProperties } = globalThis.vega;",
    body,
    "globalThis.vegaInterpreter = { expressionInterpreter: expression };",
    "})();",
    "",
  ].join("\n");
}

const sha256 = (text: string): string => createHash("sha256").update(text).digest("hex");

const licenceText = (pin: Pin): string => extract(pin, "package/LICENSE").trim();

/** The Vega engine's notice: every library that names it, then the packages the bundles compile in. */
function vegaLicences(libraries: Library[], files: Map<string, string>, manifest: Manifest): string {
  const rows = libraries.flatMap((library) =>
    library.files.map((file) => {
      const text = files.get(join(manifest.resources, file.path)) ?? "";
      return `| \`${basename(file.path)}\` | ${library.name} ${library.version} | ${library.licence?.spdx ?? ""} | ${Buffer.byteLength(text).toLocaleString("en-US")} | \`${sha256(text)}\` |`;
    }),
  );
  const licences = libraries.map(
    (library) => `## ${library.name} ${library.version}\n\n\`\`\`text\n${licenceText(requirePin(library))}\n\`\`\``,
  );
  const bundled = BUNDLED.map((pin) => `### ${pin.name} ${pin.version}\n\n\`\`\`text\n${licenceText(pin)}\n\`\`\``);
  return [
    "# Vega engine licences",
    "",
    "Oppi draws a Vega-Lite chart outside its native subset with the official Vega engine, run",
    "headless in JavaScriptCore (`VegaEngine`). These files ship in the app bundle unchanged from",
    "npm, except `vega-interpreter.js`, which is wrapped into a classic script. Generated by",
    `\`${SCRIPT}\` from \`protocol/libraries.json\`; edit the pins there, never these files.`,
    "",
    "| File | Package | Licence | Bytes | SHA-256 |",
    "|---|---|---|---|---|",
    ...rows,
    "",
    ...licences.flatMap((block) => [block, ""]),
    "## Packages the bundles include",
    "",
    "`vega.min.js` and `vega-lite.min.js` compile in these packages; their notices follow.",
    "",
    ...bundled.flatMap((block) => [block, ""]),
  ].join("\n");
}

/** The three.js notice for bundled web libraries. */
function threeLicences(libraries: Library[], files: Map<string, string>, manifest: Manifest): string {
  const rows = libraries.flatMap((library) =>
    library.files.map((file) => {
      const text = files.get(join(manifest.resources, file.path)) ?? "";
      return `| \`${file.path}\` | ${library.name} ${library.version} | ${library.licence?.spdx ?? ""} | ${Buffer.byteLength(text).toLocaleString("en-US")} | \`${sha256(text)}\` |`;
    }),
  );
  const licences = libraries.map(
    (library) => `## ${library.name} ${library.version}\n\n\`\`\`text\n${licenceText(requirePin(library))}\n\`\`\``,
  );
  return [
    "# three.js licence",
    "",
    "Oppi bundles three.js (`three`, `OrbitControls`, `GLTFLoader` and its addon utilities) for",
    "sandboxed HTML pages (`oppi-view://`). Each file is extracted from the pinned npm tarball",
    "and minified with `bun build --minify --no-bundle --target=browser`. Generated by",
    `\`${SCRIPT}\` from \`protocol/libraries.json\`; edit the pins there, never these files.`,
    "",
    "| File | Package | Licence | Bytes | SHA-256 |",
    "|---|---|---|---|---|",
    ...rows,
    "",
    ...licences.flatMap((block) => [block, ""]),
  ].join("\n");
}

/** How each licence file the manifest names is written, from the libraries that name it. */
const LICENCE_FILES: Record<string, typeof vegaLicences> = {
  "VegaEngine/VegaEngine-LICENSES.md": vegaLicences,
  "Three-LICENSES.md": threeLicences,
};

/** Every file the manifest describes, by repository path, and the manifest with their hashes. */
function render(manifest: Manifest): Map<string, string> {
  const files = new Map<string, string>();
  for (const library of manifest.libraries) {
    if (library.integrity) {
      const pin = requirePin(library);
      for (const file of library.files) {
        if (!file.source) {
          throw new Error(`${library.name}@${library.version}: ${file.path} has no tarball source`);
        }
        const source = extract(pin, file.source);
        let text = source;
        if (library.name === "vega-interpreter") {
          text = wrapInterpreter(source, library.version);
        } else if (file.minify) {
          text = minifyESM(source, file.path);
        }
        files.set(join(manifest.resources, file.path), text);
        file.sha256 = sha256(text);
        file.bytes = Buffer.byteLength(text);
      }
    } else {
      // First-party bundled library maintained directly in the repo: hash the tracked file.
      for (const file of library.files) {
        if (file.source !== undefined || file.minify !== undefined) {
          throw new Error(
            `${library.name}@${library.version}: ${file.path} sets source/minify without tarball integrity`,
          );
        }
        const repoPath = join(manifest.resources, file.path);
        const absPath = join(REPO, repoPath);
        if (!existsSync(absPath)) {
          throw new Error(`${library.name}@${library.version}: missing bundled file ${repoPath}`);
        }
        const text = readFileSync(absPath, "utf8");
        file.sha256 = sha256(text);
        file.bytes = Buffer.byteLength(text);
      }
    }
  }
  const licencePaths = new Set(
    manifest.libraries.flatMap((library) => (library.licence ? [library.licence.file] : [])),
  );
  for (const licence of licencePaths) {
    const write = LICENCE_FILES[licence];
    if (!write) throw new Error(`${licence}: no notice writer in ${SCRIPT}`);
    const libraries = manifest.libraries.filter((library) => library.licence?.file === licence);
    files.set(join(manifest.resources, licence), write(libraries, files, manifest));
  }
  files.set("protocol/libraries.json", `${JSON.stringify(manifest, null, 2)}\n`);
  return files;
}

function main(args: string[]): number {
  const check = args.includes("--check");
  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, "utf8")) as Manifest;
  for (const library of manifest.libraries) {
    if (library.runtime !== "jsc" && library.runtime !== "web") {
      throw new Error(`${library.name}: runtime ${library.runtime} is neither jsc nor web`);
    }
  }
  const files = render(manifest);
  let stale = 0;
  for (const [name, text] of files) {
    const path = join(REPO, name);
    const current = existsSync(path) ? readFileSync(path, "utf8") : undefined;
    if (current === text) continue;
    if (check) {
      console.error(`stale: ${path}`);
      stale++;
    } else {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, text);
      console.log(`wrote ${path} (${Buffer.byteLength(text)} bytes)`);
    }
  }
  if (check && stale === 0) console.log(`Bundled libraries match the manifest (${files.size} files).`);
  return stale === 0 ? 0 : 1;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
