// The codemode worker's first module: quickjs-wasi builds a TextEncoder and TextDecoder when it loads, and a bare
// JavaScriptCore context has neither, so the shims go on globalThis before any other module runs.
import { TextDecoderShim, TextEncoderShim } from "./text.ts";

const g = globalThis as Record<string, unknown>;
g.TextEncoder = TextEncoderShim;
g.TextDecoder = TextDecoderShim;
