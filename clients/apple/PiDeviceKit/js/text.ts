// UTF-8 `TextEncoder` and `TextDecoder` for a bare JavaScriptCore context, which has neither. Shared by the Pi
// runtime (runtime.ts installs them on globalThis) and the codemode worker (codemode-worker.ts), whose context
// gets nothing else from runtime.ts.

/**
 * Encodes `text` into `target` up to the last whole character that fits, as `TextEncoder.encodeInto` does: `read`
 * UTF-16 units became `written` bytes. A lone surrogate encodes as U+FFFD.
 */
export function encodeUtf8Into(text: string, target: Uint8Array): { read: number; written: number } {
	let written = 0;
	let index = 0;
	while (index < text.length) {
		let code = text.charCodeAt(index);
		let units = 1;
		if (code >= 0xd800 && code <= 0xdbff && index + 1 < text.length) {
			const next = text.charCodeAt(index + 1);
			if (next >= 0xdc00 && next <= 0xdfff) {
				code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
				units = 2;
			}
		}
		if (code >= 0xd800 && code <= 0xdfff) code = 0xfffd;
		const size = code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
		if (written + size > target.length) break;
		if (size === 1) target[written++] = code;
		else if (size === 2) {
			target[written++] = 0xc0 | (code >> 6);
			target[written++] = 0x80 | (code & 0x3f);
		} else if (size === 3) {
			target[written++] = 0xe0 | (code >> 12);
			target[written++] = 0x80 | ((code >> 6) & 0x3f);
			target[written++] = 0x80 | (code & 0x3f);
		} else {
			target[written++] = 0xf0 | (code >> 18);
			target[written++] = 0x80 | ((code >> 12) & 0x3f);
			target[written++] = 0x80 | ((code >> 6) & 0x3f);
			target[written++] = 0x80 | (code & 0x3f);
		}
		index += units;
	}
	return { read: index, written };
}

export function encodeUtf8(text: string): Uint8Array {
	const out = new Uint8Array(text.length * 3);
	return out.slice(0, encodeUtf8Into(text, out).written);
}

export class TextEncoderShim {
	readonly encoding = "utf-8";
	encode(text = ""): Uint8Array {
		return encodeUtf8(String(text));
	}
	encodeInto(text: string, target: Uint8Array) {
		return encodeUtf8Into(String(text), target);
	}
}

export function toBytes(input: unknown): Uint8Array {
	if (input === undefined || input === null) return new Uint8Array(0);
	if (input instanceof Uint8Array) return input;
	if (input instanceof ArrayBuffer) return new Uint8Array(input);
	if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
	throw new TypeError("TextDecoder.decode takes an ArrayBuffer or a view of one");
}

export class TextDecoderShim {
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
