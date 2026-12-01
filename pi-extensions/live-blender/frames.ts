/**
 * The frame listener: one loopback port per stream, where `viewport.py` in Blender connects and
 * sends `<token> <width> <height> <transfer>\n`, then raw RGBA frames of that size. It takes the first
 * connection from 127.0.0.1 that sends this run's token, then stops listening; any other
 * connection is closed unread past its first line.
 */
import { timingSafeEqual } from "node:crypto";
import { createServer, type Server, type Socket } from "node:net";

const HEADER_MAX = 128;
const HEADER_TIMEOUT_MS = 5_000;
/** A 3D view as large as an 8K display. */
const LARGEST = 8_192;

/** How the frames' colour is encoded: for display, or scene-linear (the viewport's buffer). */
export type Transfer = "display" | "linear";

export interface FrameSource {
  readonly width: number;
  readonly height: number;
  readonly transfer: Transfer;
  /** The frames, paused, from the first byte after the header line. */
  readonly socket: Socket;
}

export class FrameListener {
  /** Settles with the first connection that sends the token, or rejects once closed without one. */
  readonly accepted: Promise<FrameSource>;
  private resolve!: (source: FrameSource) => void;
  private reject!: (error: Error) => void;
  private settled = false;

  private constructor(
    private readonly server: Server,
    private readonly token: Buffer,
  ) {
    this.accepted = new Promise((resolve, reject) => {
      this.resolve = resolve;
      this.reject = reject;
    });
    // A caller that gave up on it must not see an unhandled rejection.
    this.accepted.catch(() => {});
    server.on("connection", (socket) => this.connection(socket));
  }

  /** Listens on an ephemeral port of 127.0.0.1 for a connection that sends `token`. */
  static open(token: string): Promise<FrameListener> {
    const server = createServer();
    const listener = new FrameListener(server, Buffer.from(token, "utf8"));
    return new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => {
        server.off("error", reject);
        resolve(listener);
      });
    });
  }

  get port(): number {
    const address = this.server.address();
    return typeof address === "object" && address ? address.port : 0;
  }

  /** Stops listening; `accepted` rejects if nothing connected with the token yet. */
  close(): void {
    if (this.server.listening) this.server.close();
    if (!this.settled) {
      this.settled = true;
      this.reject(new Error("Blender never connected to the frame listener"));
    }
  }

  private connection(socket: Socket): void {
    // Bound to 127.0.0.1, so only this Mac reaches it; the token tells Blender from the rest.
    if (this.settled || socket.remoteAddress !== "127.0.0.1") {
      socket.destroy();
      return;
    }
    let head = Buffer.alloc(0);
    const timer = setTimeout(() => socket.destroy(), HEADER_TIMEOUT_MS);
    socket.on("error", () => {});
    const onData = (chunk: Buffer): void => {
      head = Buffer.concat([head, chunk]);
      const end = head.indexOf(0x0a);
      if (end < 0) {
        if (head.length > HEADER_MAX) socket.destroy();
        return;
      }
      clearTimeout(timer);
      socket.pause();
      socket.off("data", onData);
      const size = this.header(head.subarray(0, end).toString("latin1"));
      if (!size || this.settled) {
        socket.destroy();
        return;
      }
      const rest = head.subarray(end + 1);
      if (rest.length > 0) socket.unshift(rest);
      this.settled = true;
      if (this.server.listening) this.server.close();
      this.resolve({ ...size, socket });
    };
    socket.on("data", onData);
  }

  /** The frame size a header line with this run's token names. */
  private header(line: string): { width: number; height: number; transfer: Transfer } | undefined {
    const [token, w, h, transfer, ...more] = line.split(" ");
    const given = Buffer.from(token ?? "", "utf8");
    if (
      more.length > 0 ||
      given.length !== this.token.length ||
      !timingSafeEqual(given, this.token)
    )
      return undefined;
    const width = Number(w);
    const height = Number(h);
    const valid = (n: number) => Number.isInteger(n) && n >= 2 && n <= LARGEST && n % 2 === 0;
    if (transfer !== "display" && transfer !== "linear") return undefined;
    return valid(width) && valid(height) ? { width, height, transfer } : undefined;
  }
}
