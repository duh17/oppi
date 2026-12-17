// Codemode worker: runs one model-written script in a QuickJS VM (quickjs-wasi) inside its own JSVirtualMachine
// and JSContext, on a thread of its own (CodemodeWorker.swift). pi-codemode's `startVm` drives the VM, as it does
// in the server's worker threads; this file only connects it to the Swift host.
//
// The context holds the ECMAScript built-ins, WebAssembly, the text shims below, and `__codemodeHost`; nothing of
// the Pi context (`__native`, fetch, credentials, files, SQLite). The script itself runs inside QuickJS and sees
// none of this context either. Messages cross to the Pi context as JSON strings (pi-codemode's protocol.ts).
// Not a package export: `startVm` is the VM driver every pi-codemode transport shares (worker thread, inline,
// remote); the portable entry only exposes the sandboxes built on it.
import "./codemode-worker-globals.ts";
import { QuickJS } from "quickjs-wasi";
import { startVm } from "../../../../server/node_modules/@earendil-works/pi-codemode/dist/runtime/vm.js";

type CodemodeHost = {
	/** One protocol message, JSON. Called synchronously from inside the VM; must not re-enter it. */
	post(json: string): void;
	/** Polled by QuickJS while the script runs: true stops it with an uncatchable error. */
	shouldInterrupt(): boolean;
	/** The script starts or stops computing; the compute budget only runs in between. */
	sliceBegin(): void;
	sliceEnd(): void;
	/** quickjs.wasm. */
	wasm(): Uint8Array;
	/** Milliseconds on a monotonic clock. */
	now(): number;
	/** The host's heap cap: a script never gets more, whatever its start data asks for. */
	memoryLimitBytes(): number;
	/** The worker failed outside the VM's protocol (it could not start). */
	crash(message: string): void;
};

declare const __codemodeHost: CodemodeHost;

const g = globalThis as Record<string, unknown>;
const host = __codemodeHost;
delete g.__codemodeHost;

/** Allows recursion about 1,000 calls deep, as pi-codemode's inline and remote launchers set it. */
const MAX_STACK_SIZE = 256 * 1024;

let module: WebAssembly.Module | undefined;
let compileMs: number | undefined;
let session: Awaited<ReturnType<typeof startVm>> | undefined;
let disposed = false;

/** Synchronous: the worker thread may have no run loop to resolve `WebAssembly.compile`. */
function compiled(): WebAssembly.Module {
	if (!module) {
		const started = host.now();
		module = new WebAssembly.Module(host.wasm());
		compileMs = host.now() - started;
	}
	return module;
}

function message(error: unknown): string {
	return error instanceof Error ? `${error.name}: ${error.message}` : String(error);
}

g.__codemodeWorker = {
	start(dataJson: string): void {
		let wasm: WebAssembly.Module;
		try {
			wasm = compiled();
		} catch (error) {
			host.crash(`Failed to load QuickJS: ${message(error)}`);
			return;
		}
		host.sliceBegin();
		const data = JSON.parse(dataJson) as { memoryLimitBytes?: number };
		const limit = host.memoryLimitBytes();
		data.memoryLimitBytes = Math.min(data.memoryLimitBytes ?? limit, limit);
		startVm({
			data: data as Parameters<typeof startVm>[0]["data"],
			wasm,
			maxStackSize: MAX_STACK_SIZE,
			shouldInterrupt: () => host.shouldInterrupt(),
			post: (value) => host.post(JSON.stringify(value)),
		}).then(
			(started) => {
				host.sliceEnd();
				session = started;
				if (disposed) started.dispose();
			},
			(error) => {
				host.sliceEnd();
				host.crash(`Failed to start QuickJS: ${message(error)}`);
			},
		);
	},
	deliver(json: string): void {
		if (!session || disposed) return;
		host.sliceBegin();
		try {
			session.deliver(JSON.parse(json));
		} finally {
			host.sliceEnd();
		}
	},
	dispose(): void {
		disposed = true;
		session?.dispose();
		session = undefined;
	},
	/** Speed test: compiles quickjs.wasm and creates one VM with `memoryLimit`, then disposes it. */
	async probe(memoryLimit: number): Promise<string> {
		const wasm = compiled();
		const started = host.now();
		const vm = await QuickJS.create({ wasm, memoryLimit, maxStackSize: MAX_STACK_SIZE });
		const createMs = host.now() - started;
		vm.dispose();
		return JSON.stringify({ compileMs, createMs });
	},
};
