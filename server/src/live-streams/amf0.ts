/**
 * AMF0, the value encoding of RTMP commands and FLV metadata (Adobe "Action Message Format --
 * AMF 0"). The ingest reads publishers' commands and `onMetaData` and writes its own answers, so
 * this covers the types those use. AMF3 values, references and typed objects of AMF3 are not
 * read: a value this does not know ends decoding with an error, which fails that one message.
 */

export type Amf0Value =
  number | boolean | string | null | undefined | Date | Amf0Value[] | { [key: string]: Amf0Value };

const NUMBER = 0x00;
const BOOLEAN = 0x01;
const STRING = 0x02;
const OBJECT = 0x03;
const NULL = 0x05;
const UNDEFINED = 0x06;
const ECMA_ARRAY = 0x08;
const OBJECT_END = 0x09;
const STRICT_ARRAY = 0x0a;
const DATE = 0x0b;
const LONG_STRING = 0x0c;
const UNSUPPORTED = 0x0d;
const XML_DOCUMENT = 0x0f;
const TYPED_OBJECT = 0x10;

/** Nesting a command or metadata object needs, with room to spare. */
const MAX_DEPTH = 8;
/** Values in one message, counting nested ones: a bound on what a hostile message costs. */
const MAX_VALUES = 4096;

export class Amf0Error extends Error {}

/** Every value in `bytes`, in order. */
export function decodeAmf0(bytes: Buffer): Amf0Value[] {
  const reader = new Reader(bytes);
  const values: Amf0Value[] = [];
  while (reader.offset < bytes.length) values.push(reader.value(0));
  return values;
}

class Reader {
  offset = 0;
  private count = 0;

  constructor(private readonly bytes: Buffer) {}

  value(depth: number): Amf0Value {
    if (depth > MAX_DEPTH) throw new Amf0Error("AMF0 value nests too deep");
    if (++this.count > MAX_VALUES) throw new Amf0Error("AMF0 message has too many values");
    const marker = this.u8();
    switch (marker) {
      case NUMBER:
        return this.f64();
      case BOOLEAN:
        return this.u8() !== 0;
      case STRING:
        return this.text(this.u16());
      case LONG_STRING:
      case XML_DOCUMENT:
        return this.text(this.u32());
      case OBJECT:
        return this.properties(depth);
      case TYPED_OBJECT:
        this.text(this.u16());
        return this.properties(depth);
      case ECMA_ARRAY:
        // The count is a hint; the pairs end with the object end marker as an object's do.
        this.u32();
        return this.properties(depth);
      case STRICT_ARRAY: {
        const length = this.u32();
        if (length > MAX_VALUES) throw new Amf0Error("AMF0 array is too long");
        const items: Amf0Value[] = [];
        for (let index = 0; index < length; index++) items.push(this.value(depth + 1));
        return items;
      }
      case DATE: {
        const ms = this.f64();
        this.need(2);
        this.offset += 2; // Time zone: reserved, always 0.
        return new Date(ms);
      }
      case NULL:
        return null;
      case UNDEFINED:
      case UNSUPPORTED:
        return undefined;
      default:
        throw new Amf0Error(`AMF0 marker 0x${marker.toString(16)} is not supported`);
    }
  }

  private properties(depth: number): { [key: string]: Amf0Value } {
    const object: { [key: string]: Amf0Value } = Object.create(null) as {
      [key: string]: Amf0Value;
    };
    for (;;) {
      const key = this.text(this.u16());
      if (key.length === 0 && this.bytes[this.offset] === OBJECT_END) {
        this.offset += 1;
        return object;
      }
      object[key] = this.value(depth + 1);
    }
  }

  private need(length: number): void {
    if (this.offset + length > this.bytes.length) throw new Amf0Error("AMF0 value is truncated");
  }

  private u8(): number {
    this.need(1);
    return this.bytes.readUInt8(this.offset++);
  }

  private u16(): number {
    this.need(2);
    const value = this.bytes.readUInt16BE(this.offset);
    this.offset += 2;
    return value;
  }

  private u32(): number {
    this.need(4);
    const value = this.bytes.readUInt32BE(this.offset);
    this.offset += 4;
    return value;
  }

  private f64(): number {
    this.need(8);
    const value = this.bytes.readDoubleBE(this.offset);
    this.offset += 8;
    return value;
  }

  private text(length: number): string {
    this.need(length);
    const value = this.bytes.toString("utf8", this.offset, this.offset + length);
    this.offset += length;
    return value;
  }
}

/** The values the ingest writes: numbers, booleans, strings, null, and plain objects of them. */
export type Amf0Encodable =
  number | boolean | string | null | { [key: string]: number | boolean | string | null };

export function encodeAmf0(values: readonly Amf0Encodable[]): Buffer {
  const parts: Buffer[] = [];
  const string = (text: string): void => {
    const bytes = Buffer.from(text, "utf8");
    const length = Buffer.allocUnsafe(2);
    length.writeUInt16BE(bytes.length);
    parts.push(length, bytes);
  };
  const scalar = (value: number | boolean | string | null): void => {
    if (value === null) {
      parts.push(Buffer.from([NULL]));
    } else if (typeof value === "number") {
      const out = Buffer.allocUnsafe(9);
      out[0] = NUMBER;
      out.writeDoubleBE(value, 1);
      parts.push(out);
    } else if (typeof value === "boolean") {
      parts.push(Buffer.from([BOOLEAN, value ? 1 : 0]));
    } else {
      parts.push(Buffer.from([STRING]));
      string(value);
    }
  };
  for (const value of values) {
    if (value !== null && typeof value === "object") {
      parts.push(Buffer.from([OBJECT]));
      for (const [key, item] of Object.entries(value)) {
        string(key);
        scalar(item);
      }
      parts.push(Buffer.from([0, 0, OBJECT_END]));
    } else {
      scalar(value);
    }
  }
  return Buffer.concat(parts);
}
