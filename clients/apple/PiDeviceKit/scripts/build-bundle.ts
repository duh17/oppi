#!/usr/bin/env bun
// Builds PiDeviceKit's JavaScript bundle and built-in model catalog JSON files: pi-durable, pi-ai
// (Anthropic, OpenRouter, and faux providers) and pi-schema at the versions server/package-lock.json pins,
// plus the device runtime in ../js, as one classic script for JavaScriptCore.
//
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts          write Sources/PiDeviceKit/Resources/pi-device.js,
//                                                                  <provider>-models.json, and ../bundle.lock
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check  rebuild in memory; exit 1 when the checked-in
//                                                                  bundle, any catalog, or lock differs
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
const lockPath = join(packageDir, "bundle.lock");

// Packages whose code lands in the bundle; each must match server/package-lock.json.
const pinned = [
	"@earendil-works/pi-durable",
	"@earendil-works/pi-ai",
	"@earendil-works/pi-schema",
	"@earendil-works/chord",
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
const piAiOpenRouter = (await import(
	join(serverModules, "@earendil-works", "pi-ai", "dist", "providers", "openrouter.js")
)) as { openrouterProvider: ProviderFactory };

const builtInProviders: ReadonlyArray<{ id: string; factory: ProviderFactory }> = [
	{ id: "anthropic", factory: piAiAnthropic.anthropicProvider },
	{ id: "openrouter", factory: piAiOpenRouter.openrouterProvider },
];

async function build(minify: boolean): Promise<string> {
	const result = await esbuild.build({
		absWorkingDir: repoRoot,
		entryPoints: [join(packageDir, "js", "entry.ts")],
		bundle: true,
		write: false,
		format: "iife",
		platform: "neutral",
		target: "safari26",
		mainFields: ["module", "main"],
		conditions: ["import", "default"],
		nodePaths: [serverModules],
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

const raw = await build(false);
const minified = await build(true);
const sha256 = createHash("sha256").update(minified).digest("hex");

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
	if (current !== minified || catalogStale || currentLock !== lock) {
		fail("the checked-in bundle or model catalog is stale; run bun clients/apple/PiDeviceKit/scripts/build-bundle.ts");
	}
	process.stdout.write(`bundle up to date: sha256 ${sha256}\n`);
} else {
	writeFileSync(bundlePath, minified);
	for (const catalog of builtCatalogs) {
		writeFileSync(catalog.path, catalog.content);
	}
	writeFileSync(lockPath, lock);
	process.stdout.write(lock);
}
