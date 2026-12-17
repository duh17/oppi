// `node:crypto` for pi-ai's OAuth login flows: only `randomBytes`, whose result they turn into text.
// build-bundle.ts maps the import of the flows it bundles here; nothing else in the bundle may use it.

class RandomBytes extends Uint8Array {
	override toString(encoding?: string): string {
		if (encoding === "hex") return Array.from(this, (byte) => byte.toString(16).padStart(2, "0")).join("");
		const base64 = btoa(String.fromCharCode(...this));
		if (encoding === "base64") return base64;
		if (encoding === "base64url") return base64.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
		throw new Error(`randomBytes().toString supports hex, base64 and base64url, not ${String(encoding)}`);
	}
}

export function randomBytes(size: number): RandomBytes {
	const bytes = new RandomBytes(size);
	crypto.getRandomValues(bytes);
	return bytes;
}
