const MASK = 0x2a; // "*"

/**
 * Removes a real secret from bytes the proxy relays back to the client: every copy, as sent or
 * as JSON writes it, becomes asterisks of the same length, so Content-Length stays valid. A copy
 * can straddle two reads, so `push` holds back a tail that could start one until the next read
 * or `end`; a tail that cannot start a copy goes out at once, so streamed events are not delayed.
 */
export class SecretScrubber {
  private readonly needles: Buffer[];
  private held: Buffer = Buffer.alloc(0);

  constructor(secret: string) {
    const forms = new Set([
      secret,
      JSON.stringify(secret).slice(1, -1),
      secret.replaceAll("/", "\\/"),
    ]);
    this.needles = [...forms].map((form) => Buffer.from(form, "utf8"));
  }

  /** Masks every whole copy inside `buffer`, in place, and returns it. */
  scrub(buffer: Buffer): Buffer {
    for (const needle of this.needles) {
      let index = buffer.indexOf(needle);
      while (index >= 0) {
        buffer.fill(MASK, index, index + needle.length);
        index = buffer.indexOf(needle, index + needle.length);
      }
    }
    return buffer;
  }

  /** The scrubbed bytes that are safe to send now; a tail that may start a copy waits. */
  push(chunk: Buffer): Buffer {
    const buffer = this.scrub(this.held.length > 0 ? Buffer.concat([this.held, chunk]) : chunk);
    const cut = buffer.length - this.partialCopyLength(buffer);
    this.held = buffer.subarray(cut);
    return buffer.subarray(0, cut);
  }

  /** The held tail at the end of a body or message; it never completed a copy. */
  end(): Buffer {
    const rest = this.held;
    this.held = Buffer.alloc(0);
    return rest;
  }

  /** Length of the longest tail of `buffer` that is the start of a copy, shorter than a copy. */
  private partialCopyLength(buffer: Buffer): number {
    let longest = 0;
    for (const needle of this.needles) {
      for (let length = Math.min(needle.length - 1, buffer.length); length > longest; length -= 1) {
        if (buffer.compare(needle, 0, length, buffer.length - length) === 0) {
          longest = length;
          break;
        }
      }
    }
    return longest;
  }
}
