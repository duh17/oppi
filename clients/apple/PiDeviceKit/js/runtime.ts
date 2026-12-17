// The web platform pieces pi-durable, pi-ai and the Anthropic SDK use that a bare JavaScriptCore context lacks,
// written small on top of `__native` (PiRuntime.swift). This module runs before any other in the bundle.

const g = globalThis as Record<string, unknown>;

// MARK: console

function formatValue(value: unknown, depth = 0): string {
	if (typeof value === "string") return value;
	if (value instanceof Error) return value.stack ? `${value.name}: ${value.message}\n${value.stack}` : `${value.name}: ${value.message}`;
	if (typeof value === "function") return `[Function ${value.name || "anonymous"}]`;
	if (typeof value === "bigint") return `${value}n`;
	if (value === null || typeof value !== "object") return String(value);
	if (depth > 2) return "[Object]";
	try {
		return JSON.stringify(value, (_key, item) => (typeof item === "bigint" ? `${item}n` : item));
	} catch {
		return Object.prototype.toString.call(value);
	}
}

function logger(level: number) {
	return (...args: unknown[]) => __native.log(level, args.map((arg) => formatValue(arg)).join(" "));
}

g.console = {
	debug: logger(0),
	log: logger(1),
	info: logger(1),
	warn: logger(2),
	error: logger(3),
	trace: logger(0),
};

// MARK: timers and scheduling

function reportError(error: unknown) {
	__native.log(3, `uncaught: ${formatValue(error)}`);
}
g.reportError = reportError;

const MAX_TIMER_DELAY = 2_147_483_647;
function timerDelay(milliseconds: unknown): number {
	const value = Number(milliseconds);
	if (!Number.isFinite(value) || value < 0) return 0;
	return Math.min(MAX_TIMER_DELAY, Math.trunc(value));
}

function setTimeoutShim(callback: (...args: unknown[]) => void, milliseconds = 0, ...args: unknown[]): number {
	return __native.setTimer(timerDelay(milliseconds), () => {
		try {
			callback(...args);
		} catch (error) {
			reportError(error);
		}
	});
}
const clearTimer = (id: unknown) => {
	if (typeof id === "number") __native.clearTimer(id);
};

// An interval keeps one id for its whole life; each tick schedules the next native timer under it.
const intervals = new Map<number, number>();
let nextIntervalId = -1;
function setIntervalShim(callback: (...args: unknown[]) => void, milliseconds = 0, ...args: unknown[]): number {
	const id = nextIntervalId--;
	const tick = () => {
		intervals.set(id, setTimeoutShim(tick, milliseconds));
		callback(...args);
	};
	intervals.set(id, setTimeoutShim(tick, milliseconds));
	return id;
}
function clearIntervalShim(id: unknown) {
	if (typeof id !== "number") return;
	const timer = intervals.get(id);
	if (timer === undefined) return clearTimer(id);
	intervals.delete(id);
	__native.clearTimer(timer);
}

g.setTimeout = setTimeoutShim;
g.clearTimeout = clearTimer;
g.setInterval = setIntervalShim;
g.clearInterval = clearIntervalShim;
g.setImmediate = (callback: (...args: unknown[]) => void, ...args: unknown[]) => setTimeoutShim(callback, 0, ...args);
g.clearImmediate = clearTimer;
g.queueMicrotask = (callback: () => void) => {
	Promise.resolve()
		.then(callback)
		.catch(reportError);
};
g.performance = {
	now: () => __native.now(),
	timeOrigin: __native.timeOrigin,
};

// MARK: crypto

const hex = Array.from({ length: 256 }, (_, index) => index.toString(16).padStart(2, "0"));
g.crypto = {
	getRandomValues<T extends ArrayBufferView>(array: T): T {
		if (array.byteLength > 65536) throw new DOMException("getRandomValues takes at most 65536 bytes", "QuotaExceededError");
		__native.randomBytes(new Uint8Array(array.buffer, array.byteOffset, array.byteLength));
		return array;
	},
	randomUUID(): string {
		const bytes = new Uint8Array(16);
		__native.randomBytes(bytes);
		bytes[6] = ((bytes[6] ?? 0) & 0x0f) | 0x40;
		bytes[8] = ((bytes[8] ?? 0) & 0x3f) | 0x80;
		const h = Array.from(bytes, (byte) => hex[byte]).join("");
		return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
	},
};

// MARK: errors and events

class DOMExceptionShim extends Error {
	static readonly ABORT_ERR = 20;
	static readonly TIMEOUT_ERR = 23;
	readonly code: number;
	constructor(message = "", name = "Error") {
		super(message);
		this.name = name;
		this.code = name === "AbortError" ? 20 : name === "TimeoutError" ? 23 : 0;
	}
	get [Symbol.toStringTag]() {
		return "DOMException";
	}
}
g.DOMException = DOMExceptionShim;

type Listener = ((event: EventShim) => void) | { handleEvent(event: EventShim): void };

class EventShim {
	readonly type: string;
	readonly timeStamp = __native.now();
	defaultPrevented = false;
	target: unknown = null;
	currentTarget: unknown = null;
	constructor(type: string) {
		this.type = type;
	}
	preventDefault() {
		this.defaultPrevented = true;
	}
	stopPropagation() {}
	stopImmediatePropagation() {}
}

class EventTargetShim {
	#listeners = new Map<string, { listener: Listener; once: boolean }[]>();
	addEventListener(type: string, listener: Listener | null, options?: boolean | { once?: boolean; signal?: AbortSignalShim }) {
		if (!listener) return;
		const list = this.#listeners.get(type) ?? [];
		if (list.some((item) => item.listener === listener)) return;
		const once = typeof options === "object" && options.once === true;
		list.push({ listener, once });
		this.#listeners.set(type, list);
		if (typeof options === "object" && options.signal) {
			options.signal.addEventListener("abort", () => this.removeEventListener(type, listener), { once: true });
		}
	}
	removeEventListener(type: string, listener: Listener | null) {
		const list = this.#listeners.get(type);
		if (!list) return;
		const index = list.findIndex((item) => item.listener === listener);
		if (index >= 0) list.splice(index, 1);
	}
	dispatchEvent(event: EventShim): boolean {
		event.target = this;
		event.currentTarget = this;
		const handler = (this as Record<string, unknown>)[`on${event.type}`];
		if (typeof handler === "function") {
			try {
				handler.call(this, event);
			} catch (error) {
				reportError(error);
			}
		}
		for (const item of [...(this.#listeners.get(event.type) ?? [])]) {
			if (item.once) this.removeEventListener(event.type, item.listener);
			try {
				if (typeof item.listener === "function") item.listener.call(this, event);
				else item.listener.handleEvent(event);
			} catch (error) {
				reportError(error);
			}
		}
		return !event.defaultPrevented;
	}
}
g.Event = EventShim;
g.EventTarget = EventTargetShim;

class AbortSignalShim extends EventTargetShim {
	aborted = false;
	reason: unknown = undefined;
	onabort: ((event: EventShim) => void) | null = null;

	throwIfAborted() {
		if (this.aborted) throw this.reason;
	}

	static abort(reason?: unknown): AbortSignalShim {
		const signal = new AbortSignalShim();
		signal.aborted = true;
		signal.reason = reason ?? new DOMExceptionShim("This operation was aborted", "AbortError");
		return signal;
	}

	static timeout(milliseconds: number): AbortSignalShim {
		const controller = new AbortControllerShim();
		setTimeoutShim(() => controller.abort(new DOMExceptionShim("The operation timed out.", "TimeoutError")), milliseconds);
		return controller.signal;
	}

	static any(signals: Iterable<AbortSignalShim>): AbortSignalShim {
		const controller = new AbortControllerShim();
		for (const signal of signals) {
			if (signal.aborted) {
				controller.abort(signal.reason);
				break;
			}
			signal.addEventListener("abort", () => controller.abort(signal.reason), { once: true, signal: controller.signal });
		}
		return controller.signal;
	}
}

class AbortControllerShim {
	readonly signal = new AbortSignalShim();
	abort(reason?: unknown) {
		const signal = this.signal;
		if (signal.aborted) return;
		signal.aborted = true;
		signal.reason = reason ?? new DOMExceptionShim("This operation was aborted", "AbortError");
		signal.dispatchEvent(new EventShim("abort"));
	}
}
g.AbortSignal = AbortSignalShim;
g.AbortController = AbortControllerShim;

// MARK: text encoding

function encodeUtf8(text: string): Uint8Array {
	const out = new Uint8Array(text.length * 3);
	let length = 0;
	for (let index = 0; index < text.length; index++) {
		let code = text.charCodeAt(index);
		if (code >= 0xd800 && code <= 0xdbff && index + 1 < text.length) {
			const next = text.charCodeAt(index + 1);
			if (next >= 0xdc00 && next <= 0xdfff) {
				code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
				index++;
			}
		}
		if (code >= 0xd800 && code <= 0xdfff) code = 0xfffd;
		if (code < 0x80) out[length++] = code;
		else if (code < 0x800) {
			out[length++] = 0xc0 | (code >> 6);
			out[length++] = 0x80 | (code & 0x3f);
		} else if (code < 0x10000) {
			out[length++] = 0xe0 | (code >> 12);
			out[length++] = 0x80 | ((code >> 6) & 0x3f);
			out[length++] = 0x80 | (code & 0x3f);
		} else {
			out[length++] = 0xf0 | (code >> 18);
			out[length++] = 0x80 | ((code >> 12) & 0x3f);
			out[length++] = 0x80 | ((code >> 6) & 0x3f);
			out[length++] = 0x80 | (code & 0x3f);
		}
	}
	return out.slice(0, length);
}

class TextEncoderShim {
	readonly encoding = "utf-8";
	encode(text = ""): Uint8Array {
		return encodeUtf8(String(text));
	}
	encodeInto(text: string, target: Uint8Array) {
		const bytes = encodeUtf8(text);
		// Never split a character: back off to the last lead byte that fits whole.
		let written = Math.min(bytes.length, target.length);
		while (written < bytes.length && written > 0 && ((bytes[written] ?? 0) & 0xc0) === 0x80) written--;
		target.set(bytes.subarray(0, written));
		const read = new TextDecoderShim().decode(bytes.subarray(0, written)).length;
		return { read, written };
	}
}

function toBytes(input: unknown): Uint8Array {
	if (input === undefined || input === null) return new Uint8Array(0);
	if (input instanceof Uint8Array) return input;
	if (input instanceof ArrayBuffer) return new Uint8Array(input);
	if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
	throw new TypeError("TextDecoder.decode takes an ArrayBuffer or a view of one");
}

class TextDecoderShim {
	readonly encoding = "utf-8";
	readonly fatal: boolean;
	readonly ignoreBOM: boolean;
	#pending: Uint8Array | undefined;
	#bomSeen = false;

	constructor(label = "utf-8", options?: { fatal?: boolean; ignoreBOM?: boolean }) {
		if (!/^\s*(utf-?8|unicode-1-1-utf-8)\s*$/i.test(label)) throw new RangeError(`unsupported encoding ${label}`);
		this.fatal = options?.fatal === true;
		this.ignoreBOM = options?.ignoreBOM === true;
	}

	decode(input?: unknown, options?: { stream?: boolean }): string {
		const stream = options?.stream === true;
		let bytes = toBytes(input);
		if (this.#pending) {
			const joined = new Uint8Array(this.#pending.length + bytes.length);
			joined.set(this.#pending);
			joined.set(bytes, this.#pending.length);
			bytes = joined;
			this.#pending = undefined;
		}
		let start = 0;
		if (!this.#bomSeen && !this.ignoreBOM) {
			if (bytes.length < 3 && stream && bytes.every((byte, index) => byte === [0xef, 0xbb, 0xbf][index])) {
				this.#pending = bytes.slice();
				return "";
			}
			if (bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) start = 3;
		}
		if (bytes.length > 0) this.#bomSeen = true;
		const { text, rest } = this.#decode(bytes, start, stream);
		if (rest < bytes.length) this.#pending = bytes.slice(rest);
		if (!stream) this.#bomSeen = false;
		return text;
	}

	#decode(bytes: Uint8Array, start: number, stream: boolean): { text: string; rest: number } {
		const units: number[] = [];
		let text = "";
		const flush = () => {
			text += String.fromCharCode.apply(null, units);
			units.length = 0;
		};
		const invalid = () => {
			if (this.fatal) throw new TypeError("The encoded data was not valid utf-8");
			units.push(0xfffd);
		};
		let index = start;
		while (index < bytes.length) {
			if (units.length > 8192) flush();
			const lead = bytes[index] ?? 0;
			if (lead < 0x80) {
				units.push(lead);
				index++;
				continue;
			}
			let need: number;
			let code: number;
			let lower = 0x80;
			let upper = 0xbf;
			if (lead >= 0xc2 && lead <= 0xdf) {
				need = 1;
				code = lead & 0x1f;
			} else if (lead >= 0xe0 && lead <= 0xef) {
				need = 2;
				code = lead & 0x0f;
				if (lead === 0xe0) lower = 0xa0;
				if (lead === 0xed) upper = 0x9f;
			} else if (lead >= 0xf0 && lead <= 0xf4) {
				need = 3;
				code = lead & 0x07;
				if (lead === 0xf0) lower = 0x90;
				if (lead === 0xf4) upper = 0x8f;
			} else {
				invalid();
				index++;
				continue;
			}
			let cursor = index + 1;
			let valid = true;
			for (let seen = 0; seen < need; seen++, cursor++) {
				if (cursor >= bytes.length) {
					if (stream) {
						flush();
						return { text, rest: index };
					}
					valid = false;
					break;
				}
				const byte = bytes[cursor] ?? 0;
				if (byte < lower || byte > upper) {
					valid = false;
					break;
				}
				lower = 0x80;
				upper = 0xbf;
				code = (code << 6) | (byte & 0x3f);
			}
			if (!valid) {
				invalid();
				index = cursor;
				continue;
			}
			if (code >= 0x10000) {
				code -= 0x10000;
				units.push(0xd800 + (code >> 10), 0xdc00 + (code & 0x3ff));
			} else units.push(code);
			index = cursor;
		}
		flush();
		return { text, rest: bytes.length };
	}
}
g.TextEncoder = TextEncoderShim;
g.TextDecoder = TextDecoderShim;

// MARK: base64

const BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const BASE64_INDEX = new Map(Array.from(BASE64, (char, index) => [char, index]));
g.btoa = (input: string): string => {
	const text = String(input);
	let out = "";
	for (let index = 0; index < text.length; index += 3) {
		const a = text.charCodeAt(index);
		const b = text.charCodeAt(index + 1);
		const c = text.charCodeAt(index + 2);
		if (a > 255 || b > 255 || c > 255) throw new DOMExceptionShim("btoa takes Latin-1 text", "InvalidCharacterError");
		const triple = (a << 16) | ((b || 0) << 8) | (c || 0);
		out += BASE64[(triple >> 18) & 63];
		out += BASE64[(triple >> 12) & 63];
		out += Number.isNaN(b) ? "=" : BASE64[(triple >> 6) & 63];
		out += Number.isNaN(c) ? "=" : BASE64[triple & 63];
	}
	return out;
};
g.atob = (input: string): string => {
	const text = String(input).replace(/[\t\n\f\r ]/g, "").replace(/={1,2}$/, "");
	let out = "";
	let buffer = 0;
	let bits = 0;
	for (const char of text) {
		const value = BASE64_INDEX.get(char);
		if (value === undefined) throw new DOMExceptionShim("atob takes base64 text", "InvalidCharacterError");
		buffer = (buffer << 6) | value;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			out += String.fromCharCode((buffer >> bits) & 0xff);
		}
	}
	return out;
};

// MARK: structuredClone

function cloneValue(value: unknown, seen: Map<object, unknown>): unknown {
	if (value === null || typeof value !== "object") {
		if (typeof value === "function" || typeof value === "symbol") {
			throw new DOMExceptionShim(`${String(value)} could not be cloned.`, "DataCloneError");
		}
		return value;
	}
	const existing = seen.get(value);
	if (existing !== undefined) return existing;
	if (value instanceof Date) return new Date(value.getTime());
	if (value instanceof RegExp) return new RegExp(value.source, value.flags);
	if (value instanceof ArrayBuffer) return value.slice(0);
	if (ArrayBuffer.isView(value)) {
		const view = value as unknown as { slice(): unknown };
		return view.slice();
	}
	if (value instanceof Map) {
		const copy = new Map();
		seen.set(value, copy);
		for (const [key, item] of value) copy.set(cloneValue(key, seen), cloneValue(item, seen));
		return copy;
	}
	if (value instanceof Set) {
		const copy = new Set();
		seen.set(value, copy);
		for (const item of value) copy.add(cloneValue(item, seen));
		return copy;
	}
	if (value instanceof Error) {
		const copy = new (value.constructor as ErrorConstructor)(value.message);
		seen.set(value, copy);
		if (value.stack) copy.stack = value.stack;
		return copy;
	}
	const copy: Record<string, unknown> | unknown[] = Array.isArray(value) ? [] : {};
	seen.set(value, copy);
	for (const key of Object.keys(value)) {
		(copy as Record<string, unknown>)[key] = cloneValue((value as Record<string, unknown>)[key], seen);
	}
	return copy;
}
g.structuredClone = (value: unknown) => cloneValue(value, new Map());

// MARK: URL

const SPECIAL_PORTS: Record<string, string> = { "http:": "80", "https:": "443", "ws:": "80", "wss:": "443", "ftp:": "21", "file:": "" };
const ABSOLUTE = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/s;
const AUTHORITY = /^\/\/([^/?#]*)(.*)$/s;

function percentEncode(text: string, keep: RegExp): string {
	let out = "";
	for (const char of text) {
		if (keep.test(char)) out += char;
		else for (const byte of encodeUtf8(char)) out += `%${(hex[byte] ?? "").toUpperCase()}`;
	}
	return out;
}
// Characters each component keeps as they are; everything else, spaces and non-ASCII included, is percent-encoded.
const PATH_KEEP = /^[A-Za-z0-9\-._~!$&'()*+,;=:@/%]$/;
const QUERY_KEEP = /^[A-Za-z0-9\-._~!$&'()*+,;=:@/?%]$/;
const FRAGMENT_KEEP = /^[A-Za-z0-9\-._~!$&'()*+,;=:@/?%#]$/;
const USERINFO_KEEP = /^[A-Za-z0-9\-._~!$&'()*+,;=%]$/;

function removeDotSegments(path: string): string {
	const output: string[] = [];
	const segments = path.split("/");
	for (let index = 0; index < segments.length; index++) {
		const segment = segments[index];
		if (segment === "." || segment === "%2e" || segment === "%2E") {
			if (index === segments.length - 1) output.push("");
		} else if (segment === ".." || /^(\.|%2e){2}$/i.test(segment ?? "")) {
			if (output.length > 1) output.pop();
			if (index === segments.length - 1) output.push("");
		} else output.push(segment ?? "");
	}
	return output.join("/");
}

type UrlParts = {
	protocol: string;
	username: string;
	password: string;
	hostname: string;
	port: string;
	pathname: string;
	search: string;
	hash: string;
	special: boolean;
	opaque: boolean;
};

function splitTail(rest: string): { path: string; search: string; hash: string } {
	let hash = "";
	const hashAt = rest.indexOf("#");
	if (hashAt >= 0) {
		hash = rest.slice(hashAt);
		rest = rest.slice(0, hashAt);
	}
	let search = "";
	const searchAt = rest.indexOf("?");
	if (searchAt >= 0) {
		search = rest.slice(searchAt);
		rest = rest.slice(0, searchAt);
	}
	return { path: rest, search, hash };
}

function parseAuthority(parts: UrlParts, authority: string) {
	const at = authority.lastIndexOf("@");
	if (at >= 0) {
		const userinfo = authority.slice(0, at);
		authority = authority.slice(at + 1);
		const colon = userinfo.indexOf(":");
		parts.username = percentEncode(colon >= 0 ? userinfo.slice(0, colon) : userinfo, USERINFO_KEEP);
		parts.password = colon >= 0 ? percentEncode(userinfo.slice(colon + 1), USERINFO_KEEP) : "";
	}
	const match = /^(\[[^\]]*\]|[^:]*)(?::(\d*))?$/.exec(authority);
	if (!match) throw new TypeError(`Invalid URL authority: ${authority}`);
	parts.hostname = (match[1] ?? "").toLowerCase();
	const port = match[2] ?? "";
	parts.port = port === SPECIAL_PORTS[parts.protocol] ? "" : port;
	if (parts.special && parts.protocol !== "file:" && parts.hostname === "") throw new TypeError("Invalid URL: missing host");
}

function finishPath(parts: UrlParts, path: string, search: string, hash: string) {
	if (parts.special) path = path.replace(/\\/g, "/");
	if (!parts.opaque) {
		path = removeDotSegments(path);
		if (parts.special && !path.startsWith("/")) path = `/${path}`;
	}
	parts.pathname = parts.opaque ? percentEncode(path, QUERY_KEEP) : percentEncode(path, PATH_KEEP);
	parts.search = search === "?" ? "" : percentEncode(search, QUERY_KEEP);
	parts.hash = hash === "#" ? "" : percentEncode(hash, FRAGMENT_KEEP);
}

function parseUrl(input: string, base?: UrlParts): UrlParts {
	input = input.replace(/^[\u0000-\u0020]+|[\u0000-\u0020]+$/g, "").replace(/[\t\n\r]/g, "");
	const absolute = ABSOLUTE.exec(input);
	if (absolute) {
		const protocol = `${(absolute[1] ?? "").toLowerCase()}:`;
		const special = protocol in SPECIAL_PORTS;
		let rest = absolute[2] ?? "";
		if (special) rest = rest.replace(/\\/g, "/");
		// "http:path" relative to an http base is a relative reference, as browsers read it.
		if (special && base && base.protocol === protocol && !rest.startsWith("/")) return parseUrl(rest, base);
		const parts: UrlParts = { protocol, username: "", password: "", hostname: "", port: "", pathname: "", search: "", hash: "", special, opaque: false };
		if (special && !rest.startsWith("//")) rest = `//${rest.replace(/^\/*/, "")}`;
		const authority = AUTHORITY.exec(rest);
		if (authority) {
			parseAuthority(parts, authority[1] ?? "");
			rest = authority[2] ?? "";
		} else if (!rest.startsWith("/")) parts.opaque = true;
		const tail = splitTail(rest);
		finishPath(parts, tail.path, tail.search, tail.hash);
		return parts;
	}
	if (!base) throw new TypeError(`Invalid URL: ${input}`);
	if (base.opaque) {
		if (!input.startsWith("#")) throw new TypeError(`Invalid URL: ${input}`);
		return { ...base, hash: percentEncode(input, FRAGMENT_KEEP) };
	}
	const parts: UrlParts = { ...base };
	if (base.special) input = input.replace(/\\/g, "/");
	if (input.startsWith("//")) return parseUrl(`${base.protocol}${input}`);
	const tail = splitTail(input);
	if (tail.path === "") {
		finishPath(parts, base.pathname, tail.search || (input.startsWith("#") ? base.search : ""), tail.hash);
		if (!input.startsWith("?") && !input.startsWith("#") && input !== "") return parts;
		if (input === "") parts.hash = "";
		return parts;
	}
	const path = tail.path.startsWith("/") ? tail.path : `${base.pathname.slice(0, base.pathname.lastIndexOf("/") + 1)}${tail.path}`;
	finishPath(parts, path, tail.search, tail.hash);
	return parts;
}

class URLSearchParamsShim {
	#list: [string, string][] = [];
	#onChange: (() => void) | undefined;

	constructor(init?: string | Record<string, string> | Iterable<[string, string]> | URLSearchParamsShim) {
		if (typeof init === "string") this.#parse(init);
		else if (init && typeof (init as Iterable<unknown>)[Symbol.iterator] === "function") {
			for (const pair of init as Iterable<[string, string]>) this.#list.push([String(pair[0]), String(pair[1])]);
		} else if (init && typeof init === "object") {
			for (const [key, value] of Object.entries(init)) this.#list.push([key, String(value)]);
		}
	}

	/** @internal Ties these parameters to a URL's `search`. */
	static link(params: URLSearchParamsShim, search: string, onChange: () => void) {
		params.#list = [];
		params.#parse(search);
		params.#onChange = onChange;
	}

	#parse(text: string) {
		const decode = (part: string) => {
			try {
				return decodeURIComponent(part.replace(/\+/g, " "));
			} catch {
				return part;
			}
		};
		for (const pair of text.replace(/^\?/, "").split("&")) {
			if (pair === "") continue;
			const equals = pair.indexOf("=");
			this.#list.push(equals >= 0 ? [decode(pair.slice(0, equals)), decode(pair.slice(equals + 1))] : [decode(pair), ""]);
		}
	}
	#changed() {
		this.#onChange?.();
	}
	get size() {
		return this.#list.length;
	}
	append(name: string, value: string) {
		this.#list.push([String(name), String(value)]);
		this.#changed();
	}
	delete(name: string, value?: string) {
		this.#list = this.#list.filter(([key, item]) => key !== name || (value !== undefined && item !== String(value)));
		this.#changed();
	}
	get(name: string): string | null {
		return this.#list.find(([key]) => key === name)?.[1] ?? null;
	}
	getAll(name: string): string[] {
		return this.#list.filter(([key]) => key === name).map(([, value]) => value);
	}
	has(name: string, value?: string): boolean {
		return this.#list.some(([key, item]) => key === name && (value === undefined || item === String(value)));
	}
	set(name: string, value: string) {
		const index = this.#list.findIndex(([key]) => key === name);
		if (index < 0) this.#list.push([String(name), String(value)]);
		else {
			this.#list[index] = [String(name), String(value)];
			this.#list = this.#list.filter(([key], position) => key !== name || position === index);
		}
		this.#changed();
	}
	sort() {
		this.#list.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
		this.#changed();
	}
	forEach(callback: (value: string, key: string, parent: URLSearchParamsShim) => void, thisArg?: unknown) {
		for (const [key, value] of this.#list) callback.call(thisArg, value, key, this);
	}
	*entries(): IterableIterator<[string, string]> {
		for (const [key, value] of this.#list) yield [key, value];
	}
	*keys(): IterableIterator<string> {
		for (const [key] of this.#list) yield key;
	}
	*values(): IterableIterator<string> {
		for (const [, value] of this.#list) yield value;
	}
	[Symbol.iterator]() {
		return this.entries();
	}
	toString(): string {
		const encode = (text: string) =>
			encodeURIComponent(text)
				.replace(/%20/g, "+")
				.replace(/[!'()~]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`);
		return this.#list.map(([key, value]) => `${encode(key)}=${encode(value)}`).join("&");
	}
}

class URLShim {
	#parts: UrlParts;
	#params: URLSearchParamsShim | undefined;

	constructor(input: string | URLShim, base?: string | URLShim) {
		const baseParts = base === undefined ? undefined : parseUrl(String(base));
		this.#parts = parseUrl(String(input), baseParts);
	}

	static canParse(input: string, base?: string) {
		try {
			new URLShim(input, base);
			return true;
		} catch {
			return false;
		}
	}
	static parse(input: string, base?: string) {
		try {
			return new URLShim(input, base);
		} catch {
			return null;
		}
	}

	get protocol() {
		return this.#parts.protocol;
	}
	set protocol(value: string) {
		const protocol = `${value.replace(/:.*$/, "").toLowerCase()}:`;
		if ((protocol in SPECIAL_PORTS) === this.#parts.special) this.#parts.protocol = protocol;
	}
	get username() {
		return this.#parts.username;
	}
	set username(value: string) {
		this.#parts.username = percentEncode(value, USERINFO_KEEP);
	}
	get password() {
		return this.#parts.password;
	}
	set password(value: string) {
		this.#parts.password = percentEncode(value, USERINFO_KEEP);
	}
	get hostname() {
		return this.#parts.hostname;
	}
	set hostname(value: string) {
		this.#parts.hostname = value.toLowerCase();
	}
	get port() {
		return this.#parts.port;
	}
	set port(value: string | number) {
		const port = String(value);
		this.#parts.port = port === SPECIAL_PORTS[this.#parts.protocol] ? "" : port;
	}
	get host() {
		return this.#parts.port ? `${this.#parts.hostname}:${this.#parts.port}` : this.#parts.hostname;
	}
	set host(value: string) {
		parseAuthority(this.#parts, value);
	}
	get origin() {
		return this.#parts.special && this.#parts.protocol !== "file:" ? `${this.#parts.protocol}//${this.host}` : "null";
	}
	get pathname() {
		return this.#parts.pathname;
	}
	set pathname(value: string) {
		finishPath(this.#parts, value, this.#parts.search, this.#parts.hash);
	}
	get search() {
		return this.#parts.search;
	}
	set search(value: string) {
		const search = value === "" || value === "?" ? "" : value.startsWith("?") ? value : `?${value}`;
		this.#parts.search = percentEncode(search, QUERY_KEEP);
		if (this.#params) URLSearchParamsShim.link(this.#params, this.#parts.search, () => this.#syncSearch());
	}
	get searchParams(): URLSearchParamsShim {
		if (!this.#params) {
			this.#params = new URLSearchParamsShim();
			URLSearchParamsShim.link(this.#params, this.#parts.search, () => this.#syncSearch());
		}
		return this.#params;
	}
	#syncSearch() {
		const query = this.#params?.toString() ?? "";
		this.#parts.search = query ? `?${query}` : "";
	}
	get hash() {
		return this.#parts.hash;
	}
	set hash(value: string) {
		const hash = value === "" || value === "#" ? "" : value.startsWith("#") ? value : `#${value}`;
		this.#parts.hash = percentEncode(hash, FRAGMENT_KEEP);
	}
	get href() {
		const parts = this.#parts;
		if (parts.opaque) return `${parts.protocol}${parts.pathname}${parts.search}${parts.hash}`;
		const userinfo = parts.username || parts.password ? `${parts.username}${parts.password ? `:${parts.password}` : ""}@` : "";
		const authority = parts.special || parts.hostname || userinfo ? `//${userinfo}${this.host}` : "";
		return `${parts.protocol}${authority}${parts.pathname}${parts.search}${parts.hash}`;
	}
	set href(value: string) {
		this.#parts = parseUrl(value);
		if (this.#params) URLSearchParamsShim.link(this.#params, this.#parts.search, () => this.#syncSearch());
	}
	toString() {
		return this.href;
	}
	toJSON() {
		return this.href;
	}
}
g.URL = URLShim;
g.URLSearchParams = URLSearchParamsShim;

// MARK: streams

type StreamSource = {
	start?(controller: StreamController): void | Promise<void>;
	pull?(controller: StreamController): void | Promise<void>;
	cancel?(reason?: unknown): void | Promise<void>;
};
type StreamController = {
	enqueue(chunk: unknown): void;
	close(): void;
	error(reason?: unknown): void;
	readonly desiredSize: number;
};
type ReadResult = { done: false; value: unknown } | { done: true; value: undefined };

/**
 * The part of WHATWG `ReadableStream` the SDKs read: a default reader, async iteration, cancel and tee. A source's
 * `pull` runs when a read finds the queue empty; chunks a source pushes on its own queue without limit.
 */
class ReadableStreamShim {
	#queue: unknown[] = [];
	#waiting: { resolve(result: ReadResult): void; reject(reason: unknown): void }[] = [];
	#closedWaiters: { resolve(): void; reject(reason: unknown): void }[] = [];
	#state: "readable" | "closed" | "errored" = "readable";
	#error: unknown;
	#source: StreamSource;
	#pulling = false;
	#reader: object | undefined;
	#controller: StreamController;

	constructor(source: StreamSource = {}) {
		this.#source = source;
		const stream = this;
		this.#controller = {
			enqueue: (chunk) => stream.#enqueue(chunk),
			close: () => stream.#close(),
			error: (reason) => stream.#fail(reason),
			get desiredSize() {
				return stream.#state === "readable" ? Math.max(0, 1 - stream.#queue.length) : 0;
			},
		};
		try {
			const started = source.start?.(this.#controller);
			if (started instanceof Promise) started.catch((error) => this.#fail(error));
		} catch (error) {
			this.#fail(error);
		}
	}

	static from(iterable: AsyncIterable<unknown> | Iterable<unknown>): ReadableStreamShim {
		const iterator =
			Symbol.asyncIterator in iterable
				? (iterable as AsyncIterable<unknown>)[Symbol.asyncIterator]()
				: (iterable as Iterable<unknown>)[Symbol.iterator]();
		return new ReadableStreamShim({
			async pull(controller) {
				const next = await iterator.next();
				if (next.done) controller.close();
				else controller.enqueue(next.value);
			},
			async cancel() {
				await iterator.return?.();
			},
		});
	}

	#enqueue(chunk: unknown) {
		if (this.#state !== "readable") return;
		const waiter = this.#waiting.shift();
		if (waiter) waiter.resolve({ done: false, value: chunk });
		else this.#queue.push(chunk);
	}
	#close() {
		if (this.#state !== "readable") return;
		this.#state = "closed";
		if (this.#queue.length === 0) {
			for (const waiter of this.#waiting.splice(0)) waiter.resolve({ done: true, value: undefined });
			for (const waiter of this.#closedWaiters.splice(0)) waiter.resolve();
		}
	}
	#fail(reason: unknown) {
		if (this.#state !== "readable") return;
		this.#state = "errored";
		this.#error = reason;
		this.#queue = [];
		for (const waiter of this.#waiting.splice(0)) waiter.reject(reason);
		for (const waiter of this.#closedWaiters.splice(0)) waiter.reject(reason);
	}
	#pull() {
		if (this.#pulling || !this.#source.pull || this.#state !== "readable") return;
		this.#pulling = true;
		Promise.resolve()
			.then(() => this.#source.pull?.(this.#controller))
			.then(
				() => {
					this.#pulling = false;
					if (this.#waiting.length > 0) this.#pull();
				},
				(error) => {
					this.#pulling = false;
					this.#fail(error);
				},
			);
	}
	#read(): Promise<ReadResult> {
		if (this.#queue.length > 0) {
			const value = this.#queue.shift();
			if (this.#state === "closed" && this.#queue.length === 0) {
				for (const waiter of this.#waiting.splice(0)) waiter.resolve({ done: true, value: undefined });
				for (const waiter of this.#closedWaiters.splice(0)) waiter.resolve();
			}
			return Promise.resolve({ done: false, value });
		}
		if (this.#state === "closed") return Promise.resolve({ done: true, value: undefined });
		if (this.#state === "errored") return Promise.reject(this.#error);
		const result = new Promise<ReadResult>((resolve, reject) => this.#waiting.push({ resolve, reject }));
		this.#pull();
		return result;
	}

	get locked() {
		return this.#reader !== undefined;
	}

	async cancel(reason?: unknown): Promise<void> {
		if (this.#state !== "readable") {
			this.#queue = [];
			return;
		}
		this.#queue = [];
		this.#close();
		await this.#source.cancel?.(reason);
	}

	getReader() {
		if (this.#reader) throw new TypeError("ReadableStream is locked");
		const stream = this;
		let released = false;
		const reader = {
			read: () => (released ? Promise.reject(new TypeError("reader released")) : stream.#read()),
			releaseLock: () => {
				released = true;
				if (stream.#reader === reader) stream.#reader = undefined;
			},
			cancel: (reason?: unknown) => stream.cancel(reason),
			get closed() {
				if (stream.#state === "closed" && stream.#queue.length === 0) return Promise.resolve();
				if (stream.#state === "errored") return Promise.reject(stream.#error);
				return new Promise<void>((resolve, reject) => {
					stream.#closedWaiters.push({ resolve, reject });
				});
			},
		};
		this.#reader = reader;
		return reader;
	}

	tee(): [ReadableStreamShim, ReadableStreamShim] {
		const reader = this.getReader();
		const controllers: StreamController[] = [];
		const branches = [0, 1].map(
			() =>
				new ReadableStreamShim({
					start(controller) {
						controllers.push(controller);
					},
				}),
		) as [ReadableStreamShim, ReadableStreamShim];
		(async () => {
			try {
				for (;;) {
					const { done, value } = await reader.read();
					if (done) break;
					for (const controller of controllers) controller.enqueue(value);
				}
				for (const controller of controllers) controller.close();
			} catch (error) {
				for (const controller of controllers) controller.error(error);
			}
		})();
		return branches;
	}

	async *[Symbol.asyncIterator]() {
		const reader = this.getReader();
		try {
			for (;;) {
				const { done, value } = await reader.read();
				if (done) return;
				yield value;
			}
		} finally {
			reader.releaseLock();
		}
	}
}
g.ReadableStream = ReadableStreamShim;

// MARK: Headers, Request, Response

type HeadersInit = HeadersShim | Record<string, string> | Iterable<[string, string]> | undefined;

class HeadersShim {
	#map = new Map<string, { name: string; values: string[] }>();

	constructor(init?: HeadersInit) {
		if (!init) return;
		if (init instanceof HeadersShim) {
			for (const [name, value] of init) this.append(name, value);
		} else if (typeof (init as Iterable<unknown>)[Symbol.iterator] === "function") {
			for (const [name, value] of init as Iterable<[string, string]>) this.append(name, value);
		} else {
			for (const [name, value] of Object.entries(init)) if (value !== undefined) this.append(name, value);
		}
	}
	append(name: string, value: string) {
		const key = String(name).toLowerCase();
		const entry = this.#map.get(key);
		const cleaned = String(value).trim();
		if (entry) entry.values.push(cleaned);
		else this.#map.set(key, { name: key, values: [cleaned] });
	}
	set(name: string, value: string) {
		const key = String(name).toLowerCase();
		this.#map.set(key, { name: key, values: [String(value).trim()] });
	}
	get(name: string): string | null {
		const entry = this.#map.get(String(name).toLowerCase());
		return entry ? entry.values.join(", ") : null;
	}
	getSetCookie(): string[] {
		return this.#map.get("set-cookie")?.values.slice() ?? [];
	}
	has(name: string) {
		return this.#map.has(String(name).toLowerCase());
	}
	delete(name: string) {
		this.#map.delete(String(name).toLowerCase());
	}
	forEach(callback: (value: string, name: string, headers: HeadersShim) => void, thisArg?: unknown) {
		for (const [name, value] of this) callback.call(thisArg, value, name, this);
	}
	*entries(): IterableIterator<[string, string]> {
		for (const key of [...this.#map.keys()].sort()) {
			const entry = this.#map.get(key);
			if (entry) yield [key, entry.values.join(", ")];
		}
	}
	*keys() {
		for (const [name] of this.entries()) yield name;
	}
	*values() {
		for (const [, value] of this.entries()) yield value;
	}
	[Symbol.iterator]() {
		return this.entries();
	}
}
g.Headers = HeadersShim;

// Minimal constructors so `instanceof FormData` / `instanceof Blob` / `instanceof File` checks in provider SDKs succeed.
class FormDataShim {
	#entries: [string, unknown][] = [];
	append(name: string, value: unknown) {
		this.#entries.push([String(name), value]);
	}
	get(name: string) {
		return this.#entries.find(([key]) => key === name)?.[1] ?? null;
	}
	getAll(name: string) {
		return this.#entries.filter(([key]) => key === name).map(([, value]) => value);
	}
	has(name: string) {
		return this.#entries.some(([key]) => key === name);
	}
	delete(name: string) {
		this.#entries = this.#entries.filter(([key]) => key !== name);
	}
	set(name: string, value: unknown) {
		this.delete(name);
		this.append(name, value);
	}
	*entries(): IterableIterator<[string, unknown]> {
		for (const entry of this.#entries) yield entry;
	}
	[Symbol.iterator]() {
		return this.entries();
	}
}
if (typeof g.FormData === "undefined") g.FormData = FormDataShim;

type BodyInit = string | Uint8Array | ArrayBuffer | ArrayBufferView | URLSearchParamsShim | ReadableStreamShim | null | undefined;

function bodyStream(body: BodyInit): { stream: ReadableStreamShim | null; contentType?: string } {
	if (body === null || body === undefined) return { stream: null };
	if (body instanceof ReadableStreamShim) return { stream: body };
	let bytes: Uint8Array;
	let contentType: string | undefined;
	if (typeof body === "string") {
		bytes = encodeUtf8(body);
		contentType = "text/plain;charset=UTF-8";
	} else if (body instanceof URLSearchParamsShim) {
		bytes = encodeUtf8(body.toString());
		contentType = "application/x-www-form-urlencoded;charset=UTF-8";
	} else bytes = toBytes(body);
	return {
		stream: new ReadableStreamShim({
			start(controller) {
				if (bytes.length > 0) controller.enqueue(bytes);
				controller.close();
			},
		}),
		contentType,
	};
}

async function readAll(stream: ReadableStreamShim | null): Promise<Uint8Array> {
	if (!stream) return new Uint8Array(0);
	const chunks: Uint8Array[] = [];
	let length = 0;
	const reader = stream.getReader();
	try {
		for (;;) {
			const { done, value } = await reader.read();
			if (done) break;
			const chunk = typeof value === "string" ? encodeUtf8(value) : toBytes(value);
			chunks.push(chunk);
			length += chunk.length;
		}
	} finally {
		reader.releaseLock();
	}
	if (chunks.length === 1) return chunks[0] as Uint8Array;
	const out = new Uint8Array(length);
	let offset = 0;
	for (const chunk of chunks) {
		out.set(chunk, offset);
		offset += chunk.length;
	}
	return out;
}

class BodyShim {
	#stream: ReadableStreamShim | null;
	#used = false;
	constructor(stream: ReadableStreamShim | null) {
		this.#stream = stream;
	}
	get body() {
		return this.#stream;
	}
	get bodyUsed() {
		return this.#used;
	}
	protected takeStream(): ReadableStreamShim | null {
		if (this.#used) throw new TypeError("Body has already been consumed");
		this.#used = true;
		return this.#stream;
	}
	protected replaceStream(stream: ReadableStreamShim | null) {
		this.#stream = stream;
	}
	async bytes(): Promise<Uint8Array> {
		return readAll(this.takeStream());
	}
	async arrayBuffer(): Promise<ArrayBuffer> {
		const bytes = await this.bytes();
		return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
	}
	async text(): Promise<string> {
		return new TextDecoderShim().decode(await this.bytes());
	}
	async json(): Promise<unknown> {
		return JSON.parse(await this.text());
	}
	async blob(): Promise<never> {
		throw new TypeError("Blob bodies are not supported in PiDeviceKit");
	}
	async formData(): Promise<never> {
		throw new TypeError("FormData bodies are not supported in PiDeviceKit");
	}
}

type RequestInit = {
	method?: string;
	headers?: HeadersInit;
	body?: BodyInit;
	signal?: AbortSignalShim | null;
	redirect?: string;
	[key: string]: unknown;
};

class RequestShim extends BodyShim {
	readonly url: string;
	readonly method: string;
	readonly headers: HeadersShim;
	readonly signal: AbortSignalShim;
	readonly redirect: string;
	/** @internal The body as given, for fetch to send without reading a stream. */
	readonly source: BodyInit;

	constructor(input: string | URLShim | RequestShim, init: RequestInit = {}) {
		const from = input instanceof RequestShim ? input : undefined;
		const source = init.body !== undefined ? init.body : from?.source;
		const { stream, contentType } = bodyStream(source);
		super(stream);
		this.source = source;
		this.url = from ? from.url : new URLShim(String(input)).href;
		this.method = (init.method ?? from?.method ?? "GET").toUpperCase();
		this.headers = new HeadersShim(init.headers ?? from?.headers);
		if (contentType && !this.headers.has("content-type")) this.headers.set("content-type", contentType);
		this.signal = init.signal ?? from?.signal ?? new AbortControllerShim().signal;
		this.redirect = init.redirect ?? from?.redirect ?? "follow";
		if ((this.method === "GET" || this.method === "HEAD") && source !== null && source !== undefined) {
			throw new TypeError("Request with GET/HEAD method cannot have body.");
		}
	}
	clone(): RequestShim {
		return new RequestShim(this);
	}
}
g.Request = RequestShim;

type ResponseInit = { status?: number; statusText?: string; headers?: HeadersInit };

class ResponseShim extends BodyShim {
	readonly status: number;
	readonly statusText: string;
	readonly headers: HeadersShim;
	readonly type: string = "default";
	url = "";
	redirected = false;

	constructor(body?: BodyInit, init: ResponseInit = {}) {
		const { stream, contentType } = bodyStream(body);
		super(stream);
		this.status = init.status ?? 200;
		this.statusText = init.statusText ?? "";
		this.headers = new HeadersShim(init.headers);
		if (contentType && !this.headers.has("content-type")) this.headers.set("content-type", contentType);
	}
	get ok() {
		return this.status >= 200 && this.status < 300;
	}
	clone(): ResponseShim {
		const stream = this.body;
		let copy: ReadableStreamShim | null = null;
		if (stream) {
			const [mine, theirs] = stream.tee();
			this.replaceStream(mine);
			copy = theirs;
		}
		const response = new ResponseShim(copy, { status: this.status, statusText: this.statusText, headers: this.headers });
		response.url = this.url;
		return response;
	}
	static json(data: unknown, init: ResponseInit = {}) {
		const headers = new HeadersShim(init.headers);
		if (!headers.has("content-type")) headers.set("content-type", "application/json");
		return new ResponseShim(JSON.stringify(data), { ...init, headers });
	}
	static error() {
		return new ResponseShim(null, { status: 0 });
	}
}
g.Response = ResponseShim;

// MARK: fetch

function flatHeaders(headers: HeadersShim): string[] {
	const flat: string[] = [];
	for (const [name, value] of headers) flat.push(name, value);
	return flat;
}

async function requestBody(request: RequestShim): Promise<string | Uint8Array | null> {
	const source = request.source;
	if (source === null || source === undefined) return null;
	if (typeof source === "string") return source;
	if (source instanceof URLSearchParamsShim) return source.toString();
	if (source instanceof ReadableStreamShim) return request.bytes();
	return toBytes(source);
}

/**
 * `fetch` over the host's URLSession. The response resolves at the headers; its body streams chunk by chunk as
 * URLSession delivers them, so server-sent events reach the reader as they arrive.
 */
type EndpointHostClass =
	| "loopback"
	| "tailscaleIP"
	| "tailscaleMagicDNS"
	| "rfc1918"
	| "linkLocal"
	| "dotLocal"
	| "unqualifiedName"
	| "publicHost";

const TAILSCALE_MAGIC_DNS_SUFFIXES = [".ts.net", ".beta.tailscale.net"];

function normalizeEndpointHost(rawHost: string): string {
	let host = rawHost.trim().toLowerCase();
	if (host.startsWith("[") && host.endsWith("]")) host = host.slice(1, -1);
	while (host.endsWith(".")) host = host.slice(0, -1);
	return host;
}

function parseStrictIPv4(host: string): [number, number, number, number] | undefined {
	const parts = host.split(".");
	if (parts.length !== 4) return undefined;
	const out: number[] = [];
	for (const part of parts) {
		if (!/^(0|[1-9]\d{0,2})$/.test(part)) return undefined;
		const value = Number(part);
		if (value > 255) return undefined;
		out.push(value);
	}
	return [out[0]!, out[1]!, out[2]!, out[3]!];
}

function parseStrictIPv6(host: string): Uint8Array | undefined {
	if (!host.includes(":")) return undefined;
	const doubleColon = host.indexOf("::");
	if (doubleColon !== -1 && host.indexOf("::", doubleColon + 2) !== -1) return undefined;

	const parseSide = (side: string, allowTrailingIPv4: boolean): number[] | undefined => {
		if (side === "") return [];
		const parts = side.split(":");
		const words: number[] = [];
		for (let i = 0; i < parts.length; i++) {
			const part = parts[i]!;
			if (allowTrailingIPv4 && i === parts.length - 1 && part.includes(".")) {
				const v4 = parseStrictIPv4(part);
				if (!v4) return undefined;
				words.push((v4[0] << 8) | v4[1], (v4[2] << 8) | v4[3]);
			} else {
				if (!/^[0-9a-f]{1,4}$/.test(part)) return undefined;
				words.push(parseInt(part, 16));
			}
		}
		return words;
	};

	let words: number[];
	if (doubleColon !== -1) {
		const left = parseSide(host.slice(0, doubleColon), false);
		const right = parseSide(host.slice(doubleColon + 2), true);
		if (!left || !right) return undefined;
		const missing = 8 - (left.length + right.length);
		if (missing < 1) return undefined;
		words = [...left, ...new Array<number>(missing).fill(0), ...right];
	} else {
		const full = parseSide(host, true);
		if (!full || full.length !== 8) return undefined;
		words = full;
	}

	const bytes = new Uint8Array(16);
	for (let i = 0; i < 8; i++) {
		bytes[i * 2] = (words[i]! >> 8) & 0xff;
		bytes[i * 2 + 1] = words[i]! & 0xff;
	}
	return bytes;
}

function classifyIPv4(v4: [number, number, number, number]): EndpointHostClass {
	const [b0, b1] = v4;
	if (b0 === 127) return "loopback";
	if (b0 === 100 && (b1 & 0xc0) === 64) return "tailscaleIP";
	if (b0 === 10 || (b0 === 172 && b1 >= 16 && b1 <= 31) || (b0 === 192 && b1 === 168)) return "rfc1918";
	if (b0 === 169 && b1 === 254) return "linkLocal";
	return "publicHost";
}

function classifyIPv6(bytes: Uint8Array): EndpointHostClass {
	let isV4Mapped = true;
	for (let i = 0; i < 10; i++) if (bytes[i] !== 0) isV4Mapped = false;
	if (isV4Mapped && bytes[10] === 0xff && bytes[11] === 0xff) {
		return classifyIPv4([bytes[12]!, bytes[13]!, bytes[14]!, bytes[15]!]);
	}
	let isLoopback = true;
	for (let i = 0; i < 15; i++) if (bytes[i] !== 0) isLoopback = false;
	if (isLoopback && bytes[15] === 1) return "loopback";
	if (
		bytes[0] === 0xfd &&
		bytes[1] === 0x7a &&
		bytes[2] === 0x11 &&
		bytes[3] === 0x5c &&
		bytes[4] === 0xa1 &&
		bytes[5] === 0xe0
	) {
		return "tailscaleIP";
	}
	if (bytes[0] === 0xfe && (bytes[1]! & 0xc0) === 0x80) return "linkLocal";
	if ((bytes[0]! & 0xfe) === 0xfc) return "rfc1918";
	return "publicHost";
}

function classifyEndpointHost(rawHost: string): EndpointHostClass | undefined {
	const host = normalizeEndpointHost(rawHost);
	if (!host || host.includes("%")) return undefined;
	for (let i = 0; i < host.length; i++) {
		const code = host.charCodeAt(i);
		if (code <= 0x20 || code === 0x7f) return undefined;
	}
	const v4 = parseStrictIPv4(host);
	if (v4) return classifyIPv4(v4);
	const v6 = parseStrictIPv6(host);
	if (v6) return classifyIPv6(v6);
	if (host.includes(":")) return undefined;
	if (host === "localhost") return "loopback";
	for (const suffix of TAILSCALE_MAGIC_DNS_SUFFIXES) {
		if (host.endsWith(suffix) && host.length > suffix.length) return "tailscaleMagicDNS";
	}
	if (host.endsWith(".local") && host.length > ".local".length) return "dotLocal";
	if (!host.includes(".")) return "unqualifiedName";
	return "publicHost";
}

export function validateFetchURL(url: string): { ok: true; host: string; hostClass: EndpointHostClass } | { ok: false; message: string } {
	let parsed: URLShim;
	try {
		parsed = new URLShim(url);
	} catch {
		return { ok: false, message: "Enter a valid URL starting with https:// (or http:// for Tailscale IP addresses and localhost)." };
	}
	if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
		return { ok: false, message: "Only https:// URLs are allowed (or http:// for Tailscale IP addresses and localhost)." };
	}
	const hostClass = classifyEndpointHost(parsed.hostname);
	if (!hostClass) {
		return { ok: false, message: "Enter a valid host name or IP address." };
	}
	const host = normalizeEndpointHost(parsed.hostname);
	if (parsed.protocol === "http:" && hostClass !== "loopback" && hostClass !== "tailscaleIP") {
		if (hostClass === "tailscaleMagicDNS") {
			return {
				ok: false,
				message: `Plain HTTP is not allowed for MagicDNS names (${host}). Use https:// (for example with tailscale serve) or a Tailscale IP address.`,
			};
		}
		if (hostClass === "rfc1918" || hostClass === "linkLocal" || hostClass === "dotLocal" || hostClass === "unqualifiedName") {
			return {
				ok: false,
				message: `Plain HTTP is not allowed for local network hosts (${host}). Use https:// or connect over Tailscale.`,
			};
		}
		return {
			ok: false,
			message: `Plain HTTP is not allowed for ${host}. Use https:// or connect over Tailscale.`,
		};
	}
	return { ok: true, host, hostClass };
}

async function fetchShim(input: string | URLShim | RequestShim, init?: RequestInit): Promise<ResponseShim> {
	const request = input instanceof RequestShim && init === undefined ? input : new RequestShim(input, init);
	const checked = validateFetchURL(request.url);
	if (!checked.ok) {
		throw new TypeError(checked.message);
	}
	const signal = request.signal;
	signal.throwIfAborted();
	const body = await requestBody(request);
	signal.throwIfAborted();
	return new Promise<ResponseShim>((resolve, reject) => {
		let controller: StreamController | undefined;
		let settled = false;
		let finished = false;
		const stream = new ReadableStreamShim({
			start(streamController) {
				controller = streamController;
			},
			cancel() {
				if (!finished) __native.fetchCancel(id);
				finished = true;
			},
		});
		const onAbort = () => {
			if (finished) return;
			finished = true;
			__native.fetchCancel(id);
			if (!settled) {
				settled = true;
				reject(signal.reason);
			} else controller?.error(signal.reason);
		};
		const id = __native.fetchStart(request.method, request.url, flatHeaders(request.headers), body, {
			response(status, statusText, headers, url) {
				if (settled) return;
				settled = true;
				const pairs: [string, string][] = [];
				for (let index = 0; index + 1 < headers.length; index += 2) pairs.push([headers[index] ?? "", headers[index + 1] ?? ""]);
				const response = new ResponseShim(request.method === "HEAD" ? null : stream, { status, statusText, headers: pairs });
				response.url = url;
				response.redirected = url !== request.url;
				resolve(response);
			},
			chunk(bytes) {
				controller?.enqueue(bytes);
			},
			end(error) {
				signal.removeEventListener("abort", onAbort);
				if (finished) return;
				finished = true;
				if (error === null) controller?.close();
				else {
					const failure = new TypeError(`fetch failed: ${error}`);
					if (!settled) {
						settled = true;
						reject(failure);
					} else controller?.error(failure);
				}
			},
		});
		signal.addEventListener("abort", onAbort, { once: true });
	});
}
g.fetch = fetchShim;
