#!/usr/bin/env bun
// Builds PiDeviceKit's JavaScript bundle and built-in model catalog JSON files: pi-durable, pi-ai
// (Anthropic, OpenAI with Sign in with ChatGPT, OpenRouter, and faux providers), pi-schema and pi-mcp's client and
// Streamable HTTP transport at the versions server/package-lock.json pins, the server's node-free modules it imports (server/src/provider-auth, the Context
// panel's stats code, and the session socket's conversation stream, classic events and session protocol), and the
// device runtime in ../js, as one classic script for JavaScriptCore. Also
// builds the codemode worker (pi-codemode's VM driver and quickjs-wasi, run in a separate JSVirtualMachine) and
// copies quickjs-wasi's quickjs.wasm, pinned by SHA-256 in bundle.lock.
//
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts          write Sources/PiDeviceKit/Resources/pi-device.js,
//                                                                  codemode-worker.js, quickjs.wasm,
//                                                                  <provider>-models.json, and ../bundle.lock
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check  rebuild in memory; exit 1 when a checked-in
//                                                                  bundle, the wasm, any catalog, or lock differs
//
// Run `node server/scripts/ensure-installed-deps.mjs` first: the bundle comes from server/node_modules.
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const packageDir = join(dirname(fileURLToPath(import.meta.url)), "..");
const repoRoot = join(packageDir, "..", "..", "..");
const serverModules = join(repoRoot, "server", "node_modules");
const resourcesDir = join(packageDir, "Sources", "PiDeviceKit", "Resources");
const bundlePath = join(resourcesDir, "pi-device.js");
const workerPath = join(resourcesDir, "codemode-worker.js");
const wasmPath = join(resourcesDir, "quickjs.wasm");
const lockPath = join(packageDir, "bundle.lock");

// Packages whose code lands in the bundle; each must match server/package-lock.json.
const pinned = [
	"@earendil-works/pi-durable",
	"@earendil-works/pi-ai",
	"@earendil-works/pi-schema",
	"@earendil-works/chord",
	"@earendil-works/pi-codemode",
	"@earendil-works/pi-mcp",
	"quickjs-wasi",
	"@anthropic-ai/sdk",
	"openai",
];

function fail(message: string): never {
	process.stderr.write(`build-bundle: ${message}\n`);
	process.exit(1);
}

if (!existsSync(join(serverModules, "@earendil-works", "pi-durable"))) {
	fail(`${serverModules} has no pi-durable; run node server/scripts/ensure-installed-deps.mjs`);
}

const lockfile = JSON.parse(readFileSync(join(repoRoot, "server", "package-lock.json"), "utf8")) as {
	packages: Record<string, { version?: string }>;
};
const versions: Record<string, string> = {};
for (const name of pinned) {
	const locked = lockfile.packages[`node_modules/${name}`]?.version;
	const installed = (JSON.parse(readFileSync(join(serverModules, name, "package.json"), "utf8")) as { version: string })
		.version;
	if (!locked) fail(`${name} is not in server/package-lock.json`);
	if (installed !== locked) fail(`${name} ${installed} is installed but the lockfile pins ${locked}`);
	versions[name] = locked;
}

type ProviderFactory = () => {
	getModels: () => Array<{
		id: string;
		name: string;
		provider: string;
		contextWindow?: number;
	}>;
};

const esbuild = (await import(join(serverModules, "esbuild", "lib", "main.js"))) as typeof import("esbuild");
const piAi = (await import(join(serverModules, "@earendil-works", "pi-ai", "dist", "index.js"))) as {
	getSupportedThinkingLevels: (model: unknown) => string[];
};
const piAiAnthropic = (await import(
	join(serverModules, "@earendil-works", "pi-ai", "dist", "providers", "anthropic.js")
)) as { anthropicProvider: ProviderFactory };
const piAiOpenAI = (await import(
	join(serverModules, "@earendil-works", "pi-ai", "dist", "providers", "openai.js")
)) as { openaiProvider: ProviderFactory };
const piAiOpenRouter = (await import(
	join(serverModules, "@earendil-works", "pi-ai", "dist", "providers", "openrouter.js")
)) as { openrouterProvider: ProviderFactory };

const builtInProviders: ReadonlyArray<{ id: string; factory: ProviderFactory }> = [
	{ id: "anthropic", factory: piAiAnthropic.anthropicProvider },
	{ id: "openai", factory: piAiOpenAI.openaiProvider },
	{ id: "openrouter", factory: piAiOpenRouter.openrouterProvider },
];

// pi-ai's ChatGPT sign-in imports `node:http` (its callback server) and `node:crypto` (`randomBytes`), and the
// server's durable-request-content.ts and pi-mcp's tool naming import `node:crypto` (`createHash`); the device supplies
// both from the host (js/node-http.ts, js/node-crypto.ts). Only those modules' imports are mapped. pi-mcp's stdio
// transport, which the device never runs (it has no processes), imports `cross-spawn`: it resolves to a stub that
// throws, and the transport is tree-shaken out. pi-mcp's modules that use Node's `Buffer` bare get js/node-buffer.ts's
// as an import; the device has no global `Buffer`, and other bundled code must keep seeing none. pi-mcp's OAuth
// (`oauth/*`, its token store and sign-in) must never be bundled: on the device the host app signs in and adds the
// tokens, so this context never holds one (`refuseMcpOAuth`).
const deviceNodeModules: Record<string, string> = {
	"node:http": join(packageDir, "js", "node-http.ts"),
	"node:crypto": join(packageDir, "js", "node-crypto.ts"),
};
const deviceNodeImporters = [
	join("auth", "oauth", "openai-chatgpt.js"),
	join("server", "src", "durable-request-content.ts"),
	join("pi-mcp", "dist", "naming.js"),
];
const crossSpawnImporter = join("pi-mcp", "dist", "transports", "stdio.js");
const bufferUsers =
	/[\\/]pi-mcp[\\/]dist[\\/](model-content|output-limit|protocol[\\/]http-headers|transports[\\/]streamable-http)\.js$/;
const deviceNodeShims: import("esbuild").Plugin = {
	name: "device-node-shims",
	setup(builder) {
		builder.onResolve({ filter: /^node:(http|crypto)$/ }, (args) =>
			deviceNodeImporters.some((importer) => args.importer.endsWith(importer))
				? { path: deviceNodeModules[args.path] }
				: undefined,
		);
		builder.onResolve({ filter: /^cross-spawn$/ }, (args) =>
			args.importer.endsWith(crossSpawnImporter) ? { path: "cross-spawn", namespace: "device-stub" } : undefined,
		);
		builder.onLoad({ filter: /.*/, namespace: "device-stub" }, () => ({
			contents: 'export default () => { throw new Error("This device runs no processes"); };',
			loader: "js",
		}));
		builder.onLoad({ filter: bufferUsers }, (args) => ({
			contents: `import { Buffer } from ${JSON.stringify(join(packageDir, "js", "node-buffer.ts"))};\n${readFileSync(args.path, "utf8")}`,
			loader: "js",
			resolveDir: dirname(args.path),
		}));
	},
};

// Node globals a bundled server module may not use bare. `process` and `Buffer` may appear only behind a check that
// they exist: `typeof X` (with the one use it guards, `typeof X !== "undefined" && X.`), `globalThis.X?.`, and
// `if (globalThis.X) X.`. Only that guard text is removed before a line is read, so any other use on it still counts.
const nodeGuards =
	/\btypeof (process|Buffer) !== "undefined" (?:&&|\?) \1\.|\bif \(globalThis\.(process|Buffer)\) \2\.|\bglobalThis\.(?:process|Buffer)\?\.|\btypeof (?:process|Buffer)\b/g;
const nodeGlobals: ReadonlyArray<{ name: string; use: RegExp }> = [
	{ name: "Buffer", use: /(?<![\w$."'`<])Buffer\b/ },
	{ name: "process", use: /(?<![\w$."'`])process\b/ },
	{ name: "globalThis.Buffer", use: /\bglobalThis\.Buffer\./ },
	{ name: "globalThis.process", use: /\bglobalThis\.process\./ },
	{ name: "__dirname", use: /(?<![\w$.])__dirname\b/ },
	{ name: "require", use: /(?<![\w$.])require\s*\(/ },
];

// The server's own modules run here as they run on the server, so none may import a Node built-in or use a Node
// global: JavaScriptCore has none, and a top-level import fails the whole bundle at load while a global fails only
// when its line runs, partway through a turn. Third-party packages keep theirs behind lazy imports.
async function refuseServerNodeUse(metafile: import("esbuild").Metafile): Promise<void> {
	const offenders: string[] = [];
	for (const [path, input] of Object.entries(metafile.inputs)) {
		if (!path.startsWith("server/src/") && !path.startsWith("server/plugins/")) continue;
		for (const imported of input.imports)
			if (imported.external && imported.path.startsWith("node:")) offenders.push(`${path} imports ${imported.path}`);
		// esbuild drops the comments and types, so only code is left to read.
		const { code } = await esbuild.transform(readFileSync(join(repoRoot, path), "utf8"), {
			loader: path.endsWith(".ts") ? "ts" : "js",
			legalComments: "none",
		});
		for (const line of code.split("\n")) {
			const unguarded = line.replace(nodeGuards, "");
			for (const global of nodeGlobals)
				if (global.use.test(unguarded)) offenders.push(`${path} uses ${global.name}: ${line.trim()}`);
		}
	}
	if (offenders.length) fail(`bundled server modules use Node:\n  ${offenders.join("\n  ")}`);
}

/** pi-mcp's OAuth keeps tokens in JavaScript; the device's tokens stay in the host app. */
function refuseMcpOAuth(metafile: import("esbuild").Metafile): void {
	const bundled = Object.keys(metafile.inputs).filter((path) => /[\\/]pi-mcp[\\/]dist[\\/](oauth[\\/]|auth-provider\.js)/.test(path));
	if (bundled.length) fail(`pi-mcp's OAuth must not be bundled:\n  ${bundled.join("\n  ")}`);
}

async function build(entry: string, minify: boolean): Promise<string> {
	const result = await esbuild.build({
		absWorkingDir: repoRoot,
		entryPoints: [join(packageDir, "js", entry)],
		bundle: true,
		write: false,
		format: "iife",
		platform: "neutral",
		target: "safari26",
		mainFields: ["module", "main"],
		conditions: ["import", "default"],
		nodePaths: [serverModules],
		plugins: [deviceNodeShims],
		metafile: true,
		// Node-only modules sit behind lazy imports the device never takes (OAuth login servers, Bedrock).
		external: ["node:*"],
		// pi-ai resolves OAuth flow files against import.meta.url; the device registers its own flows instead.
		define: { "import.meta.url": JSON.stringify("file:///pi-device.js") },
		legalComments: "none",
		minify,
		logLevel: "warning",
		charset: "utf8",
	});
	await refuseServerNodeUse(result.metafile);
	refuseMcpOAuth(result.metafile);
	return result.outputFiles[0]?.text ?? fail("esbuild produced no output");
}

function buildCatalog(factory: ProviderFactory): string {
	const models = factory()
		.getModels()
		.map((model) => {
			const thinkingLevels = piAi.getSupportedThinkingLevels(model);
			return {
				id: model.id,
				name: model.name,
				provider: model.provider,
				contextWindow: model.contextWindow ?? 200_000,
				...(thinkingLevels.length > 0 ? { thinkingLevels } : {}),
			};
		})
		.sort((a, b) => a.id.localeCompare(b.id));
	return `${JSON.stringify({ models }, null, "\t")}\n`;
}

function sha256Of(content: string | Uint8Array): string {
	return createHash("sha256").update(content).digest("hex");
}

const raw = await build("entry.ts", false);
const minified = await build("entry.ts", true);
const sha256 = sha256Of(minified);
const worker = await build("codemode-worker.ts", true);
const wasm = readFileSync(join(serverModules, "quickjs-wasi", "quickjs.wasm"));

const builtCatalogs: Array<{ id: string; path: string; content: string; sha256: string; bytes: number }> = [];
const catalogLocks: Record<string, { sha256: string; bytes: number }> = {};
for (const entry of builtInProviders) {
	const content = buildCatalog(entry.factory);
	const catalogSha256 = createHash("sha256").update(content).digest("hex");
	const bytes = Buffer.byteLength(content);
	builtCatalogs.push({
		id: entry.id,
		path: join(resourcesDir, `${entry.id}-models.json`),
		content,
		sha256: catalogSha256,
		bytes,
	});
	catalogLocks[entry.id] = { sha256: catalogSha256, bytes };
}

const lock = `${JSON.stringify(
	{
		sha256,
		bytes: Buffer.byteLength(minified),
		unminifiedBytes: Buffer.byteLength(raw),
		catalogs: catalogLocks,
		codemode: {
			worker: { sha256: sha256Of(worker), bytes: Buffer.byteLength(worker) },
			quickjsWasm: { sha256: sha256Of(wasm), bytes: wasm.byteLength },
		},
		esbuild: esbuild.version,
		versions,
	},
	null,
	"\t",
)}\n`;

if (process.argv.includes("--check")) {
	const current = existsSync(bundlePath) ? readFileSync(bundlePath, "utf8") : "";
	const currentLock = existsSync(lockPath) ? readFileSync(lockPath, "utf8") : "";
	const catalogStale = builtCatalogs.some((catalog) => {
		const existing = existsSync(catalog.path) ? readFileSync(catalog.path, "utf8") : "";
		return existing !== catalog.content;
	});
	const currentWorker = existsSync(workerPath) ? readFileSync(workerPath, "utf8") : "";
	const currentWasm = existsSync(wasmPath) ? readFileSync(wasmPath) : Buffer.alloc(0);
	if (current !== minified || currentWorker !== worker || !currentWasm.equals(wasm) || catalogStale || currentLock !== lock) {
		fail(
			"the checked-in bundle, codemode worker, quickjs.wasm, or model catalog is stale; run bun clients/apple/PiDeviceKit/scripts/build-bundle.ts",
		);
	}
	process.stdout.write(`bundle up to date: sha256 ${sha256}\n`);
} else {
	writeFileSync(bundlePath, minified);
	writeFileSync(workerPath, worker);
	writeFileSync(wasmPath, wasm);
	for (const catalog of builtCatalogs) {
		writeFileSync(catalog.path, catalog.content);
	}
	writeFileSync(lockPath, lock);
	process.stdout.write(lock);
}
