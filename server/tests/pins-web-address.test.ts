import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import { isPinnableURL } from "../src/storage/pins-store.js";

interface LinkVector {
  name: string;
  input: string;
  route?: { kind: string; url?: string };
  error?: { code: string; detail: string };
}

// The app's web-address rules (`PaneWebAddress`) decode these vectors in Apple PaneLinkCodecTests;
// a pin's web page must follow the same rules.
const vectors = (
  JSON.parse(readFileSync(new URL("../../protocol/links.json", import.meta.url), "utf8")) as {
    vectors: LinkVector[];
  }
).vectors.filter(
  (vector) =>
    vector.route?.kind === "browser" ||
    (vector.input.startsWith("oppi://browser") && vector.error?.detail === "url"),
);

describe("a pin's web page follows the browser link vectors", () => {
  it.each(vectors.map((vector) => [vector.name, vector] as const))("%s", (_name, vector) => {
    if (vector.route) {
      expect(isPinnableURL(vector.route.url)).toBe(true);
    } else {
      expect(isPinnableURL(new URL(vector.input).searchParams.get("url"))).toBe(false);
    }
  });
});
