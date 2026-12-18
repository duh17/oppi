/**
 * UTF-8 sizes and cuts of text, with the web's encoder so the same code runs in the server and in
 * the on-device runtime (clients/apple/PiDeviceKit), which has no `Buffer`.
 */
const encoder = new TextEncoder();
// Keeps a leading U+FEFF, as `Buffer` does.
const decoder = new TextDecoder("utf-8", { ignoreBOM: true });
/** Where `utf8ByteLength` encodes, a chunk at a time, so measuring allocates nothing. */
const scratch = new Uint8Array(64 * 1024);

/**
 * The text's size in UTF-8 bytes, as `Buffer.byteLength` counts it: a lone surrogate counts as the
 * 3 bytes of the U+FFFD it encodes to.
 */
export function utf8ByteLength(text: string): number {
  let bytes = 0;
  let rest = text;
  for (;;) {
    // `encodeInto` stops before a character that does not fit, so a chunk never splits one.
    const { read, written } = encoder.encodeInto(rest, scratch);
    bytes += written;
    if (read === rest.length) return bytes;
    rest = rest.slice(read);
  }
}

/** The text as UTF-8 bytes. */
export function utf8Bytes(text: string): Uint8Array {
  return encoder.encode(text);
}

/** The longest prefix of `text` that fits in `maxBytes` UTF-8 bytes, cut on a character. */
export function utf8Prefix(text: string, maxBytes: number): string {
  if (maxBytes <= 0) return "";
  // Every UTF-16 unit takes at least one byte, so the cut lies in the first `maxBytes` units.
  const head = text.length > maxBytes ? text.slice(0, maxBytes) : text;
  const bytes = encoder.encode(head);
  if (bytes.byteLength <= maxBytes) return head;
  return decoder.decode(bytes.subarray(0, maxBytes)).replace(/\uFFFD$/, "");
}
