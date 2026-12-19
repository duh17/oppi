// This device's system prompt: what Pi is here, what the runtime can and cannot do, and its tools. The sections use
// the server's base prompt keys (`preamble`, `tools`, `rules`), so the Context sheet lists them under Base prompt
// as it lists Pi's on a server.
import { CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import type { CodemodeHostConfig } from "./codemode.ts";

/** The `preamble` section: who the model is and where it runs. */
export function runtimePreamble(device: string): string {
	return [
		`You are Pi, a helpful assistant running on the user's ${device} inside the Oppi app.`,
		"This runtime is an agent loop inside the app, in JavaScriptCore, not a computer: there is no shell, git, node, package manager or subprocess, and none can be installed. Your files are one workspace folder in the app's sandbox, which is the working directory; use paths relative to it. Work runs slower here than on a computer.",
	].join("\n\n");
}

/** A tool's description up to its first sentence, on one line. */
function firstSentence(description: string): string {
	const line = description.trim().split("\n", 1)[0] ?? "";
	return /^.*?\.(?=\s|$)/.exec(line)?.[0] ?? line;
}

function mebibytes(bytes: number): string {
	return `${Math.round(bytes / (1024 * 1024))} MiB`;
}

function seconds(ms: number): string {
	return `${Math.round(ms / 1000)} s`;
}

/** How code mode works on this device, with the host's limits. */
function codemodeGuide(limits: CodemodeHostConfig): string {
	const [scripts, running] =
		limits.maxConcurrent === 1
			? ["one script runs", "another script is running"]
			: [`${limits.maxConcurrent} scripts run`, `${limits.maxConcurrent} others are running`];
	return [
		"Code mode: `codemode` runs a JavaScript script in a fresh QuickJS sandbox. The tools above are the only direct calls; every other tool, such as `ls`, `find`, `grep` and those in the `codemode` section, is script-only: call it from a script as `await tools.<name>(args)`. `api(\"<tool>\")` or `api({ query })` shows its parameters and what it resolves to: the typed value of a tool with an output type, else its text. A script has no fetch, network, timers, require or file access of its own. Use it to make many tool calls in one step, and to count, filter and transform results before they come back. For example:",
		'```js\nconst hits = await tools.grep({ pattern: "TODO", glob: "*.md" });\nreturn hits.split("\\n").length;\n```',
		`Each script gets ${mebibytes(limits.memoryLimitBytes)} of heap, ${seconds(limits.computeBudgetMs)} of compute (time waiting on tools does not count) and ${seconds(limits.wallClockLimitMs)} from start to end; \`// @options\` cannot raise these. At most ${scripts} at once across the app.`,
		`A script that runs out of time or memory, starts while ${running}, or is stopped because the device ran low on memory fails with an error you read. Then retry with smaller steps: fewer files per script, less held in memory, less returned. If the app leaves the screen while a script runs, it may stop; when the session reopens the script runs again, and the tool calls it already made are replayed from its journal instead of running twice.`,
	].join("\n");
}

/**
 * The `tools` section: the tools offered in this request, one line each, then how code mode works when it is offered.
 * Beside code mode these are only the direct tools (`DIRECT_TOOL_NAMES`); the `codemode` section lists the rest.
 */
export function runtimeTools(
	tools: readonly { name: string; description: string }[],
	codemode: CodemodeHostConfig | undefined,
): string {
	const lines = ["Available tools:", ...tools.map((tool) => `- ${tool.name}: ${firstSentence(tool.description)}`)];
	if (codemode && tools.some((tool) => tool.name === CODEMODE_TOOL_NAME)) lines.push("", codemodeGuide(codemode));
	return lines.join("\n");
}

/** The `rules` section: what this runtime cannot do, and how to answer within it. */
export const RUNTIME_RULES = [
	"- This build has no web access: no browsing, search or downloads. You cannot run programs, open other apps or their data, or reach anything outside the workspace.",
	"- When a request needs something you cannot do here, say so plainly and offer what you can do instead. Never claim to have done what you could not.",
	"- Be concise and useful within these limits.",
].join("\n");
