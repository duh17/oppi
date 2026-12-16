// Workspace-confined ls, find, and grep tools over pi-durable's ExecutionEnv.
// Every path resolves through ConfinedEnv -> ConfinedFileSystem; there is no shell and symlinks are never traversed
// out of the workspace.
import type { Context } from "@earendil-works/chord/context";
import { defineTool, type ToolExecutionApi } from "@earendil-works/pi-durable";
import { type ExecutionEnv, getOrThrow } from "@earendil-works/pi-durable/env";
import { bool, num, obj, opt, str } from "@earendil-works/pi-schema";

const DEFAULT_MAX_BYTES = 50 * 1024;
const DEFAULT_LS_LIMIT = 500;
const DEFAULT_FIND_LIMIT = 1000;
const DEFAULT_GREP_LIMIT = 100;
const GREP_MAX_LINE_LENGTH = 500;
const GREP_MAX_FILE_BYTES = 1024 * 1024;
const BINARY_CHECK_BYTES = 8192;
const UNICODE_SPACES = /[\u00A0\u2000-\u200A\u202F\u205F\u3000]/g;

function normalizeToolPath(path: string): string {
	const normalized = path.replace(UNICODE_SPACES, " ");
	return normalized.startsWith("@") ? normalized.slice(1) : normalized;
}

function requireEnv(api: ToolExecutionApi): ExecutionEnv {
	if (!api.env) throw new Error("No execution environment available");
	return api.env;
}

async function resolvePath(env: ExecutionEnv, rawPath: string | undefined, context: Context): Promise<string> {
	return getOrThrow(await env.absolutePath(normalizeToolPath(rawPath && rawPath.length > 0 ? rawPath : "."), context));
}

function checkAborted(context: Context): void {
	if (context.abortSignal?.aborted) throw new Error("Operation aborted");
}

function escapeRegExp(text: string): string {
	return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/** Converts a glob pattern (`*`, `**`, `?`, `{a,b}`, `[...]`) into a RegExp. */
function compileGlob(pattern: string): { match: (relativePath: string, name: string) => boolean } {
	const normalized = pattern.replace(/\\/g, "/").replace(/^\.\//, "");
	const matchBasename = !normalized.includes("/");
	let regex = "^";
	let i = 0;
	while (i < normalized.length) {
		const ch = normalized[i]!;
		if (ch === "*") {
			if (normalized[i + 1] === "*") {
				if (normalized[i + 2] === "/") {
					regex += "(?:.*/)?";
					i += 3;
				} else {
					regex += ".*";
					i += 2;
				}
			} else {
				regex += "[^/]*";
				i++;
			}
		} else if (ch === "?") {
			regex += "[^/]";
			i++;
		} else if (ch === "{") {
			const end = normalized.indexOf("}", i + 1);
			if (end > i + 1) {
				const parts = normalized
					.slice(i + 1, end)
					.split(",")
					.map((part) => escapeRegExp(part));
				regex += `(?:${parts.join("|")})`;
				i = end + 1;
			} else {
				regex += "\\{";
				i++;
			}
		} else if (ch === "[") {
			const end = normalized.indexOf("]", i + 1);
			if (end > i + 1) {
				let cls = normalized.slice(i + 1, end);
				if (cls.startsWith("!")) cls = `^${cls.slice(1)}`;
				regex += `[${cls}]`;
				i = end + 1;
			} else {
				regex += "\\[";
				i++;
			}
		} else {
			regex += escapeRegExp(ch);
			i++;
		}
	}
	regex += "$";
	const compiled = new RegExp(regex);
	return {
		match(relativePath: string, name: string) {
			return matchBasename ? compiled.test(name) : compiled.test(relativePath);
		},
	};
}

function utf8ByteLength(text: string): number {
	return new TextEncoder().encode(text).length;
}

function truncateLinesByBytes(lines: string[], maxBytes: number): { text: string; truncated: boolean } {
	const kept: string[] = [];
	let bytes = 0;
	let truncated = false;
	for (const line of lines) {
		const size = utf8ByteLength(line) + (kept.length > 0 ? 1 : 0);
		if (bytes + size > maxBytes) {
			truncated = true;
			break;
		}
		kept.push(line);
		bytes += size;
	}
	return { text: kept.join("\n"), truncated };
}

function truncateLine(line: string, maxChars: number): string {
	return line.length <= maxChars ? line : `${line.slice(0, maxChars)}... [truncated]`;
}

function isProbablyBinary(bytes: Uint8Array): boolean {
	const limit = Math.min(bytes.length, BINARY_CHECK_BYTES);
	for (let i = 0; i < limit; i++) {
		if (bytes[i] === 0) return true;
	}
	return false;
}

async function walkFiles(
	env: ExecutionEnv,
	rootDir: string,
	context: Context,
	onFile: (fullPath: string, relativePath: string, name: string) => Promise<boolean> | boolean,
): Promise<void> {
	async function visit(dir: string, prefix: string): Promise<boolean> {
		checkAborted(context);
		const entries = getOrThrow(await env.listDir(dir, context));
		entries.sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
		for (const entry of entries) {
			checkAborted(context);
			if (entry.name === ".git") continue;
			const relative = prefix ? `${prefix}/${entry.name}` : entry.name;
			const fullPath = `${dir}/${entry.name}`;
			if (entry.kind === "directory") {
				const keepGoing = await visit(fullPath, relative);
				if (!keepGoing) return false;
			} else if (entry.kind === "file") {
				const keepGoing = await onFile(fullPath, relative, entry.name);
				if (!keepGoing) return false;
			}
			// Never follow symlinks while walking a tree: prevents loops and any outside escape.
		}
		return true;
	}
	await visit(rootDir, "");
}

const lsSchema = obj(
	{
		path: opt(str({ description: "Directory to list (default: current directory)" })),
		limit: opt(num({ description: "Maximum number of entries to return (default: 500)" })),
	},
	{ open: true },
);

export function createLsTool() {
	return defineTool({
		name: "ls",
		description: `List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to ${DEFAULT_LS_LIMIT} entries or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first).`,
		parameters: lsSchema,
		async execute(args, api, context) {
			checkAborted(context);
			const env = requireEnv(api);
			const dirPath = await resolvePath(env, args.path, context);
			const effectiveLimit = Math.max(1, Math.floor(args.limit ?? DEFAULT_LS_LIMIT));
			const entries = getOrThrow(await env.listDir(dirPath, context));
			entries.sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
			if (entries.length === 0) {
				return { output: [{ type: "text", text: "(empty directory)" }] };
			}
			const limitReached = entries.length > effectiveLimit;
			const formatted = entries
				.slice(0, effectiveLimit)
				.map((entry) => (entry.kind === "directory" ? `${entry.name}/` : entry.name));
			const { text, truncated } = truncateLinesByBytes(formatted, DEFAULT_MAX_BYTES);
			const notices: string[] = [];
			if (limitReached) notices.push(`${effectiveLimit} entries limit reached. Use limit=${effectiveLimit * 2} for more`);
			if (truncated) notices.push(`${DEFAULT_MAX_BYTES / 1024}KB limit reached`);
			const outputText = notices.length > 0 ? `${text}\n\n[${notices.join(". ")}]` : text;
			return { output: [{ type: "text", text: outputText }] };
		},
	});
}

const findSchema = obj(
	{
		pattern: str({
			description: "Glob pattern relative to the search directory, e.g. 'src/**/*.ts'. Without '/', e.g. '*.ts', it matches file names at any depth",
		}),
		path: opt(str({ description: "Directory to search in (default: current directory)" })),
		limit: opt(num({ description: "Maximum number of results (default: 1000)" })),
	},
	{ open: true },
);

export function createFindTool() {
	return defineTool({
		name: "find",
		description: `Search for files by glob pattern. Returns matching file paths relative to the search directory. Output is truncated to ${DEFAULT_FIND_LIMIT} results or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first).`,
		parameters: findSchema,
		async execute(args, api, context) {
			checkAborted(context);
			const env = requireEnv(api);
			const searchDir = await resolvePath(env, args.path, context);
			const effectiveLimit = Math.max(1, Math.floor(args.limit ?? DEFAULT_FIND_LIMIT));
			const matcher = compileGlob(args.pattern);
			const results: string[] = [];
			let limitReached = false;
			await walkFiles(env, searchDir, context, (_fullPath, relative, name) => {
				if (matcher.match(relative, name)) {
					if (results.length >= effectiveLimit) {
						limitReached = true;
						return false;
					}
					results.push(relative);
				}
				return true;
			});
			if (results.length === 0) {
				return { output: [{ type: "text", text: "No files found matching pattern" }] };
			}
			const { text, truncated } = truncateLinesByBytes(results, DEFAULT_MAX_BYTES);
			const notices: string[] = [];
			if (limitReached) notices.push(`${effectiveLimit} results limit reached. Use limit=${effectiveLimit * 2} for more, or refine pattern`);
			if (truncated) notices.push(`${DEFAULT_MAX_BYTES / 1024}KB limit reached`);
			const outputText = notices.length > 0 ? `${text}\n\n[${notices.join(". ")}]` : text;
			return { output: [{ type: "text", text: outputText }] };
		},
	});
}

const grepSchema = obj(
	{
		pattern: str({ description: "Search pattern (regex or literal string)" }),
		path: opt(str({ description: "Directory or file to search (default: current directory)" })),
		glob: opt(
			str({
				description: "Filter files by glob pattern relative to path, e.g. 'src/**/*.ts'. Without '/', e.g. '*.ts', it matches file names at any depth",
			}),
		),
		ignoreCase: opt(bool({ description: "Case-insensitive search (default: false)" })),
		literal: opt(bool({ description: "Treat pattern as literal string instead of regex (default: false)" })),
		context: opt(num({ description: "Number of lines to show before and after each match (default: 0)" })),
		limit: opt(num({ description: "Maximum number of matches to return (default: 100)" })),
	},
	{ open: true },
);

export function createGrepTool() {
	return defineTool({
		name: "grep",
		description: `Search file contents for a pattern. Returns matching lines with file paths and line numbers. Output is truncated to ${DEFAULT_GREP_LIMIT} matches or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). Long lines are truncated to ${GREP_MAX_LINE_LENGTH} chars.`,
		parameters: grepSchema,
		async execute(args, api, context) {
			checkAborted(context);
			const env = requireEnv(api);
			const targetPath = await resolvePath(env, args.path, context);
			const effectiveLimit = Math.max(1, Math.floor(args.limit ?? DEFAULT_GREP_LIMIT));
			const contextLines = Math.max(0, Math.floor(args.context ?? 0));
			const flags = args.ignoreCase ? "i" : "";
			const source = args.literal ? escapeRegExp(args.pattern) : args.pattern;
			let matcher: RegExp;
			try {
				matcher = new RegExp(source, flags);
			} catch (error) {
				throw new Error(`Invalid grep pattern: ${error instanceof Error ? error.message : String(error)}`);
			}
			const globMatcher = args.glob ? compileGlob(args.glob) : undefined;
			const decoder = new TextDecoder();
			const info = getOrThrow(await env.fileInfo(targetPath, context));
			const outputLines: string[] = [];
			let matchCount = 0;
			let limitReached = false;

			const searchFile = async (fullPath: string, displayPath: string): Promise<boolean> => {
				checkAborted(context);
				const fileInfo = await env.fileInfo(fullPath, context);
				if (!fileInfo.ok) {
					if (info.kind !== "directory") throw fileInfo.error;
					return true;
				}
				if (fileInfo.value.kind !== "file" || fileInfo.value.size > GREP_MAX_FILE_BYTES) return true;
				const opened = await env.openBinaryReader(fullPath, { noFollow: true }, context);
				if (!opened.ok) {
					if (info.kind !== "directory") throw opened.error;
					return true;
				}
				const reader = opened.value;
				try {
					const head = await reader.read(0, BINARY_CHECK_BYTES, context);
					if (!head.ok) {
						if (info.kind !== "directory") throw head.error;
						return true;
					}
					if (isProbablyBinary(head.value)) return true;
				} finally {
					await reader.close(context);
				}
				const readResult = await env.readBinaryFile(fullPath, context);
				if (!readResult.ok) {
					if (info.kind !== "directory") throw readResult.error;
					return true;
				}
				const text = decoder.decode(readResult.value);
				const lines = text.split(/\r?\n/);
				const matchedIndices: number[] = [];
				for (let index = 0; index < lines.length; index++) {
					if (matcher.test(lines[index] ?? "")) {
						matchedIndices.push(index);
						matchCount++;
						if (matchCount >= effectiveLimit) {
							limitReached = true;
							break;
						}
					}
				}
				if (matchedIndices.length === 0) return true;
				if (contextLines === 0) {
					for (const index of matchedIndices) {
						outputLines.push(`${displayPath}:${index + 1}: ${truncateLine(lines[index] ?? "", GREP_MAX_LINE_LENGTH)}`);
					}
				} else {
					const matchedSet = new Set(matchedIndices);
					const included = new Set<number>();
					for (const index of matchedIndices) {
						const start = Math.max(0, index - contextLines);
						const end = Math.min(lines.length - 1, index + contextLines);
						for (let cursor = start; cursor <= end; cursor++) included.add(cursor);
					}
					for (const index of [...included].sort((a, b) => a - b)) {
						const sep = matchedSet.has(index) ? ":" : "-";
						outputLines.push(`${displayPath}${sep}${index + 1}${sep} ${truncateLine(lines[index] ?? "", GREP_MAX_LINE_LENGTH)}`);
					}
				}
				return !limitReached;
			};

			if (info.kind === "directory") {
				await walkFiles(env, targetPath, context, async (fullPath, relative, name) => {
					if (globMatcher && !globMatcher.match(relative, name)) return true;
					return searchFile(fullPath, relative);
				});
			} else {
				const displayPath = args.path && args.path.length > 0 ? args.path : info.name;
				await searchFile(targetPath, displayPath);
			}

			if (outputLines.length === 0) {
				return { output: [{ type: "text", text: "No matches found" }] };
			}
			const { text, truncated } = truncateLinesByBytes(outputLines, DEFAULT_MAX_BYTES);
			const notices: string[] = [];
			if (limitReached) notices.push(`${effectiveLimit} matches limit reached. Use limit=${effectiveLimit * 2} for more, or refine pattern`);
			if (truncated) notices.push(`${DEFAULT_MAX_BYTES / 1024}KB limit reached`);
			const outputText = notices.length > 0 ? `${text}\n\n[${notices.join(". ")}]` : text;
			return { output: [{ type: "text", text: outputText }] };
		},
	});
}
