// `Buffer` for the pi-mcp modules that use it bare (model content, the output limit, HTTP headers, the Streamable HTTP
// transport's SSE reader): build-bundle.ts prepends an import of it to those modules only, so no other bundled code
// sees a `Buffer` and takes its Node paths. UTF-8 and base64 text to bytes, bytes back to text, and a string's UTF-8
// length; `subarray` keeps the type (the typed array species).

type Encoding = "utf8" | "utf-8" | "base64";

export class Buffer extends Uint8Array {
	static byteLength(value: string): number {
		return new TextEncoder().encode(value).byteLength;
	}

	static override from(value: string, encoding: Encoding = "utf8"): Buffer {
		if (encoding === "base64") {
			const binary = atob(value);
			const bytes = new Buffer(binary.length);
			for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
			return bytes;
		}
		if (encoding !== "utf8" && encoding !== "utf-8") throw new Error(`Buffer.from supports utf8 and base64, not ${String(encoding)}`);
		const encoded = new TextEncoder().encode(value);
		return new Buffer(encoded.buffer, encoded.byteOffset, encoded.byteLength);
	}

	override toString(encoding: Encoding = "utf8"): string {
		if (encoding === "base64") {
			let binary = "";
			for (const byte of this) binary += String.fromCharCode(byte);
			return btoa(binary);
		}
		if (encoding !== "utf8" && encoding !== "utf-8") throw new Error(`Buffer.toString supports utf8 and base64, not ${String(encoding)}`);
		return new TextDecoder().decode(this);
	}
}
