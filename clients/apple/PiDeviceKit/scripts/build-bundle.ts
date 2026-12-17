#!/usr/bin/env bun
// Builds PiDeviceKit's JavaScript bundle and built-in model catalog JSON files: pi-durable, pi-ai
// (Anthropic, OpenAI with Sign in with ChatGPT, OpenRouter, and faux providers) and pi-schema at the versions
// server/package-lock.json pins, the server's node-free modules it imports (server/src/provider-auth and the
// Context panel's stats code), and the device runtime in ../js, as one classic script for JavaScriptCore. Also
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

// pi-ai's ChatGPT sign-in imports `node:http` (its callback server) and `node:crypto` (`randomBytes`); the device
// supplies both from the host (js/node-http.ts, js/node-crypto.ts). Only that flow's imports are mapped.
const deviceNodeModules: Record<string, string> = {
	"node:http": join(packageDir, "js", "node-http.ts"),
	"node:crypto": join(packageDir, "js", "node-crypto.ts"),
};
const oauthNodeShims: import("esbuild").Plugin = {
	name: "oauth-node-shims",
	setup(builder) {
		builder.onResolve({ filter: /^node:(http|crypto)$/ }, (args) =>
			args.importer.endsWith(join("auth", "oauth", "openai-chatgpt.js")) ? { path: deviceNodeModules[args.path] } : undefined,
		);
	},
};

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
		plugins: [oauthNodeShims],
		// Node-only modules sit behind lazy imports the device never takes (OAuth login servers, Bedrock).
		external: ["node:*"],
		// pi-ai resolves OAuth flow files against import.meta.url; the device registers its own flows instead.
		define: { "import.meta.url": JSON.stringify("file:///pi-device.js") },
		legalComments: "none",
		minify,
		logLevel: "warning",
		charset: "utf8",
	});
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
