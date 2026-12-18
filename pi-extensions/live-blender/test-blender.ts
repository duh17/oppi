/**
 * Tests only: a stand-in for the Blender MCP add-on on an ephemeral port of 127.0.0.1. It speaks
 * the add-on's protocol (one JSON command, one JSON reply) and, for the `start(...)` call that
 * `viewport.py` ends with, does what that Python does in Blender: connects to the frame listener,
 * sends the header with the call's token, and sends RGBA frames until the connection closes,
 * none while the plugin has it paused (`0` on the connection, until `1`).
 */
import { createServer, connect, type Server, type Socket } from "node:net";

/** The 3D view's size, small to keep the tests quick. */
const REGION = { width: 320, height: 180 };

export interface TestBlenderOptions {
  /** The reply to an `execute_code` command instead of starting, such as a Python error. */
  readonly error?: string;
  /** How long it takes to answer, as a Blender busy with other work does. */
  readonly delayMs?: number;
}

export class TestBlender {
  /** Frame connections it opened, and whether each is still open. */
  readonly frames: { socket: Socket; open: boolean; paused: boolean }[] = [];
  /** `execute_code` commands it received. */
  readonly commands: string[] = [];

  private constructor(
    private readonly server: Server,
    private readonly options: TestBlenderOptions,
  ) {}

  static async launch(options: TestBlenderOptions = {}): Promise<TestBlender> {
    const server = createServer();
    const blender = new TestBlender(server, options);
    server.on("connection", (socket) => blender.client(socket));
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    return blender;
  }

  get port(): number {
    const address = this.server.address();
    return typeof address === "object" && address ? address.port : 0;
  }

  /** Ends the frame connections, as Blender does when its 3D view changes size. */
  endFrames(): void {
    for (const frame of this.frames) frame.socket.end();
  }

  /** Whether it is connected to a stream now, drawing or paused. */
  get drawing(): boolean {
    return this.frames.some((frame) => frame.open);
  }

  /** Whether it sends frames now: connected and not paused. */
  get capturing(): boolean {
    return this.frames.some((frame) => frame.open && !frame.paused);
  }

  async close(): Promise<void> {
    for (const frame of this.frames) frame.socket.destroy();
    await new Promise<void>((resolve) => this.server.close(() => resolve()));
  }

  private client(socket: Socket): void {
    let buffer = "";
    socket.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      let command: { type?: string; params?: { code?: string } };
      try {
        command = JSON.parse(buffer) as typeof command;
      } catch {
        return;
      }
      buffer = "";
      void this.execute(command).then((reply) => socket.write(JSON.stringify(reply)));
    });
    socket.on("error", () => {});
  }

  private async execute(command: { type?: string; params?: { code?: string } }) {
    const code = command.params?.code ?? "";
    this.commands.push(code);
    if (this.options.delayMs)
      await new Promise((resolve) => setTimeout(resolve, this.options.delayMs));
    if (command.type !== "execute_code") return { status: "error", message: "Unknown command" };
    if (this.options.error) return { status: "error", message: this.options.error };
    const call =
      /start\(port=(\d+), token="([0-9a-f]+)", fps=(\d+), width=(\d+), capture="(viewport|offscreen)"\)\)\)\s*$/.exec(
        code,
      );
    if (!call) return { status: "error", message: "No start call" };
    const [, port, token, fps, width, capture] = call;
    // A viewport capture is the region's size and scene-linear; an off-screen one is `width` wide.
    const w = capture === "viewport" ? REGION.width : Number(width);
    const h = capture === "viewport" ? REGION.height : Math.round((w * 9) / 16 / 2) * 2;
    const transfer = capture === "viewport" ? "linear" : "display";
    const socket = connect({ host: "127.0.0.1", port: Number(port) });
    await new Promise<void>((resolve, reject) => {
      socket.once("connect", resolve);
      socket.once("error", reject);
    });
    socket.on("error", () => {});
    socket.write(`${token} ${w} ${h} ${transfer}\n`);
    // It starts paused, as `viewport.py` does.
    const entry = { socket, open: true, paused: true };
    this.frames.push(entry);
    // The plugin's pause and resume, as `viewport.py` reads them.
    socket.on("data", (control: Buffer) => (entry.paused = control.at(-1) === 0x30));
    let shade = 0;
    const timer = setInterval(
      () => {
        if (entry.paused) return;
        shade = (shade + 8) % 256;
        socket.write(Buffer.alloc(w * h * 4, shade));
      },
      1_000 / Number(fps),
    );
    socket.once("close", () => {
      entry.open = false;
      clearInterval(timer);
    });
    return {
      status: "success",
      result: { executed: true, result: `${JSON.stringify({ width: w, height: h })}\n` },
    };
  }
}
