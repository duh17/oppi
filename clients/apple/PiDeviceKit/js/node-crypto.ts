// `node:crypto` for the bundled code that imports it: pi-ai's OAuth login flows (`randomBytes`, whose result they
// turn into text), the server's `durable-request-content.ts` and pi-mcp's tool naming (`naming.js`), both
// `createHash("sha256")` of text, as hex.
// build-bundle.ts maps those modules' imports here; nothing else in the bundle may use it.

class RandomBytes extends Uint8Array {
	override toString(encoding?: string): string {
		if (encoding === "hex") return hex(this);
		const base64 = btoa(String.fromCharCode(...this));
		if (encoding === "base64") return base64;
		if (encoding === "base64url") return base64.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
		throw new Error(`randomBytes().toString supports hex, base64 and base64url, not ${String(encoding)}`);
	}
}

function hex(bytes: Uint8Array): string {
	return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export function randomBytes(size: number): RandomBytes {
	const bytes = new RandomBytes(size);
	crypto.getRandomValues(bytes);
	return bytes;
}

/** SHA-256 over UTF-8 text with the host's digest; `digest("hex")` only. */
export function createHash(algorithm: string) {
	if (algorithm !== "sha256") throw new Error(`createHash supports sha256 only, not ${algorithm}`);
	const encoder = new TextEncoder();
	const parts: Uint8Array[] = [];
	return {
		update(text: string) {
			parts.push(encoder.encode(text));
			return this;
		},
		digest(encoding: string): string {
			if (encoding !== "hex") throw new Error(`digest supports hex only, not ${encoding}`);
			const input = new Uint8Array(parts.reduce((size, part) => size + part.byteLength, 0));
			let offset = 0;
			for (const part of parts) {
				input.set(part, offset);
				offset += part.byteLength;
			}
			return hex(__native.sha256(input));
		},
	};
}
