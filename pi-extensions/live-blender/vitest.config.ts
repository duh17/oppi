import { fileURLToPath } from "node:url";

const server = (path: string): string =>
  fileURLToPath(new URL(`../../server/${path}`, import.meta.url));

// Run with the server's Vitest (`npm test`). The plugin's `oppi/v1` is the server's source, as
// the plugin host hands a loaded plugin the server's own; the server's `.js` imports are `.ts`.
export default {
  resolve: {
    alias: [
      { find: /^oppi\/v1$/, replacement: server("src/oppi-v1.ts") },
      { find: /^oppi\/v1\/schema$/, replacement: server("src/oppi-v1-schema.ts") },
      { find: /^(\..+)\.js$/, replacement: "$1.ts" },
    ],
  },
  test: {
    include: ["*.test.ts"],
    testTimeout: 60_000,
    hookTimeout: 60_000,
  },
};
