// On-device codemode: pi-durable's own `codemode` extension (the server's, `createCodemodeExtension`) over a
// pi-codemode sandbox whose VMs run outside this context. Each script gets a fresh QuickJS VM in its own
// JSVirtualMachine on its own thread (CodemodeWorker.swift); this context only exchanges pi-codemode's protocol
// messages with it as JSON strings through `__native.codemode*`, so a script never blocks Pi's queue and cannot
// reach anything of this context (`__native`, fetch, credentials). Every effect is a nested tool call, which runs
// here through the conversation's tools and is journaled for replay after a kill.
import { CodemodeSandboxBase } from "@earendil-works/pi-codemode/portable";
import type { Extension } from "@earendil-works/pi-durable";
import { CODEMODE_TOOL_NAME, createCodemodeExtension } from "@earendil-works/pi-durable/codemode";

/** The tools a request offers the model while code mode runs; scripts reach every other one. */
export const DIRECT_TOOL_NAMES: ReadonlySet<string> = new Set(["read", "write", "edit", CODEMODE_TOOL_NAME]);

/**
 * `extension` as installed while code mode runs: every tool but `DIRECT_TOOL_NAMES` is script-only
 * (`callers: ["tools"]`), so the model is never offered it and scripts find it with `api()`.
 */
export function scriptOnlyTools(extension: Extension): Extension {
	if (!extension.tools) return extension;
	return {
		...extension,
		tools: extension.tools.map((tool) => (DIRECT_TOOL_NAMES.has(tool.name) ? tool : { ...tool, callers: ["tools"] as const })),
	};
}

/** What the host allows scripts (`PiRuntime.Configuration.codemode`); null when codemode is off. */
export type CodemodeHostConfig = {
	/** QuickJS heap of one script. */
	memoryLimitBytes: number;
	/** Compute time of one script, waiting on tools not counted. */
	computeBudgetMs: number;
	/** Time from a script's start to its end. */
	wallClockLimitMs: number;
	/** Scripts that run at once across the app. */
	maxConcurrent: number;
};

/** Whether codemode runs here, and why not when it does not. */
export type CodemodeStatus = { available: true } | { available: false; reason: string };

type VmLauncher = ConstructorParameters<typeof CodemodeSandboxBase>[1];
type CodemodeError = { kind: "script" | "timeout" | "aborted" | "sandbox"; message: string };

/** Starts each VM through the host; the host enforces its own limits whatever the start data asks for. */
const deviceLauncher: VmLauncher = (data, events) => {
	const id = __native.codemodeStart(
		JSON.stringify(data),
		(json) => events.message(JSON.parse(json)),
		(kind, message) => events.failure({ kind, message } as CodemodeError),
	);
	return {
		post: (message) => __native.codemodePost(id, JSON.stringify(message)),
		stop: async () => __native.codemodeStop(id),
	};
};

class DeviceCodemodeSandbox extends CodemodeSandboxBase {
	constructor(memoryLimitBytes: number) {
		super({ memoryLimitBytes }, deviceLauncher);
	}
}

/** The host's codemode settings, and whether this process can run them (WebAssembly may be disabled, for example in Lockdown Mode). */
export function codemodeStatus(config: CodemodeHostConfig | null): CodemodeStatus {
	if (!config) return { available: false, reason: "Code mode is off for this host." };
	if (typeof WebAssembly === "undefined") {
		return {
			available: false,
			reason: "WebAssembly is unavailable on this device (for example, in Lockdown Mode).",
		};
	}
	return { available: true };
}

/** The `codemode` extension as server sessions install it: no `models.*`. */
export function deviceCodemodeExtension(config: CodemodeHostConfig): Extension {
	return createCodemodeExtension({ sandbox: new DeviceCodemodeSandbox(config.memoryLimitBytes), models: false });
}
