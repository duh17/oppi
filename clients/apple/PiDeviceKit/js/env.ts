// pi-durable's ExecutionEnv over one workspace folder. Every path goes through the host (`__native.fs*`), which
// resolves it against the real folder, symbolic links included, and refuses anything outside it. There is no shell.
import type { Context } from "@earendil-works/chord/context";
import {
	type BinaryReader,
	type DirReader,
	type ExecutionEnv,
	ExecutionError,
	err,
	type FileErrorCode,
	FileError,
	type FileInfo,
	LineScanner,
	ok,
	type Result,
	type TextLineReader,
} from "@earendil-works/pi-durable/env";

const SCAN_CHUNK = 64 * 1024;

const fileErrorCodes = new Set<FileErrorCode>([
	"aborted",
	"not_found",
	"permission_denied",
	"not_directory",
	"is_directory",
	"invalid",
	"not_supported",
	"unknown",
]);

function fileError(error: unknown, path?: string): FileError {
	const code = (error as { code?: string }).code;
	const message = error instanceof Error ? error.message : String(error);
	return new FileError(fileErrorCodes.has(code as FileErrorCode) ? (code as FileErrorCode) : "unknown", message, path);
}

function attempt<T>(path: string | undefined, operation: () => T): Result<T, FileError> {
	try {
		return ok(operation());
	} catch (error) {
		return err(fileError(error, path));
	}
}

export class ConfinedEnv implements ExecutionEnv {
	readonly id: string;
	cwd: string;

	/** The host decides the folder; `fsRoot()` is its canonical path. */
	constructor() {
		this.cwd = __native.fsRoot();
		this.id = `pi-device:${this.cwd}`;
	}

	async absolutePath(path: string, _context: Context) {
		return attempt(path, () => __native.fsResolve(this.cwd, path) as string);
	}
	async joinPath(parts: string[], _context: Context) {
		return ok<string, FileError>(parts.filter((part) => part !== "").join("/").replace(/\/{2,}/g, "/"));
	}
	async readTextFile(path: string, _context: Context) {
		return attempt(path, () => new TextDecoder().decode(__native.fsRead(this.cwd, path)));
	}
	async readTextLines(path: string, options: { maxLines?: number } | undefined, context: Context) {
		const text = await this.readTextFile(path, context);
		if (!text.ok) return text;
		const lines = text.value.split("\n");
		return ok<string[], FileError>(options?.maxLines === undefined ? lines : lines.slice(0, options.maxLines));
	}
	async openTextLineReader(path: string, context: Context): Promise<Result<TextLineReader, FileError>> {
		const text = await this.readTextFile(path, context);
		if (!text.ok) return text;
		const lines = text.value.split("\n");
		let index = 0;
		return ok({
			readLine: async () => {
				if (index >= lines.length || (index === lines.length - 1 && lines[index] === "")) return ok(undefined);
				const line = lines[index++] ?? "";
				return ok({ text: line, terminated: index < lines.length });
			},
			close: async () => {},
		});
	}
	async readBinaryFile(path: string, _context: Context) {
		return attempt(path, () => __native.fsRead(this.cwd, path) as Uint8Array);
	}
	async openBinaryReader(
		path: string,
		options: { noFollow?: boolean } | undefined,
		_context: Context,
	): Promise<Result<BinaryReader, FileError>> {
		const opened = attempt(path, () => __native.fsOpen(this.cwd, path, options?.noFollow === true) as number);
		if (!opened.ok) return opened;
		const fd = opened.value;
		const reader: BinaryReader = {
			info: async () => attempt(path, () => __native.fsFdInfo(fd) as FileInfo),
			read: async (offset, length) => attempt(path, () => __native.fsFdRead(fd, offset, length) as Uint8Array),
			scanLines: async (scan) =>
				attempt(path, () => {
					const scanner = new LineScanner(scan.startLine, scan.endLine);
					for (let offset = 0; ; offset += SCAN_CHUNK) {
						const chunk = __native.fsFdRead(fd, offset, SCAN_CHUNK) as Uint8Array;
						if (chunk.length > 0) scanner.push(chunk);
						if (chunk.length < SCAN_CHUNK) break;
					}
					return scanner.finish();
				}),
			close: async () => {
				__native.fsFdClose(fd);
			},
		};
		return ok(reader);
	}
	async writeFile(path: string, content: string | Uint8Array, _context: Context) {
		return attempt(path, () => {
			__native.fsWrite(this.cwd, path, content, false);
		});
	}
	async appendFile(path: string, content: string | Uint8Array, _context: Context) {
		return attempt(path, () => {
			__native.fsWrite(this.cwd, path, content, true);
		});
	}
	async truncateFile(path: string, size: number, _context: Context) {
		return attempt(path, () => {
			__native.fsTruncate(this.cwd, path, size);
		});
	}
	async flushFile(path: string, _context: Context) {
		return attempt(path, () => {
			__native.fsFlush(this.cwd, path);
		});
	}
	async flushDir(path: string, _context: Context) {
		return attempt(path, () => {
			__native.fsFlush(this.cwd, path);
		});
	}
	async renameFile(sourcePath: string, destinationPath: string, _context: Context) {
		return attempt(sourcePath, () => {
			__native.fsRename(this.cwd, sourcePath, destinationPath);
		});
	}
	async fileInfo(path: string, _context: Context) {
		return attempt(path, () => __native.fsInfo(this.cwd, path) as FileInfo);
	}
	async listDir(path: string, _context: Context) {
		return attempt(path, () => __native.fsList(this.cwd, path) as FileInfo[]);
	}
	async openDirReader(path: string, context: Context): Promise<Result<DirReader, FileError>> {
		const listed = await this.listDir(path, context);
		if (!listed.ok) return listed;
		let offset = 0;
		const entries = listed.value;
		return ok({
			next: async (maxEntries: number) => {
				const page = entries.slice(offset, offset + maxEntries);
				offset += page.length;
				return ok({ entries: page, done: offset >= entries.length });
			},
			close: async () => {},
		});
	}
	async watch() {
		return err<never, FileError>(new FileError("not_supported", "PiDeviceKit does not watch files"));
	}
	async canonicalPath(path: string, _context: Context) {
		return attempt(path, () => __native.fsCanonical(this.cwd, path) as string);
	}
	async exists(path: string, _context: Context) {
		return attempt(path, () => __native.fsExists(this.cwd, path) as boolean);
	}
	async createDir(path: string, options: { recursive?: boolean } | undefined, _context: Context) {
		return attempt(path, () => {
			__native.fsMkdir(this.cwd, path, options?.recursive === true);
		});
	}
	async remove(path: string, options: { recursive?: boolean; force?: boolean } | undefined, _context: Context) {
		return attempt(path, () => {
			__native.fsRemove(this.cwd, path, options?.recursive === true, options?.force === true);
		});
	}
	async createTempDir(prefix: string | undefined, _context: Context) {
		return attempt(prefix, () => __native.fsTemp(prefix ?? "tmp-", "", true) as string);
	}
	async createTempFile(options: { prefix?: string; suffix?: string } | undefined, _context: Context) {
		return attempt(options?.prefix, () => __native.fsTemp(options?.prefix ?? "tmp-", options?.suffix ?? "", false) as string);
	}
	async exec() {
		return err<never, ExecutionError>(new ExecutionError("shell_unavailable", "There is no shell on this device"));
	}
	async cleanup() {}
}
