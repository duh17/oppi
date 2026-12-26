import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { decodePaneLink, pinLinkProblem } from "../src/shared/pane-link.js";

type Vector = {
  name: string;
  input: string;
  server?: string | null;
  at?: number;
  route?: Record<string, unknown>;
  canonical?: string;
  error?: { code: string; detail?: string };
  notPaneLink?: true;
};

const { vectors } = JSON.parse(
  readFileSync(new URL("../../protocol/links.json", import.meta.url), "utf8"),
) as { vectors: Vector[] };

// Apple PaneLinkCodecTests decodes the same vectors: the two decoders read every link alike.
describe("the server reads pane links as the app does", () => {
  it.each(vectors.map((vector) => [vector.name, vector] as const))("%s", (_name, vector) => {
    const { server, at, route, error, canonical } = vector;
    const expected = vector.notPaneLink
      ? undefined
      : error
        ? { ok: false, error }
        : { ok: true, link: { server, route, ...(at === undefined ? {} : { at }) } };
    expect(decodePaneLink(vector.input)).toEqual(expected);
    if (canonical) expect(decodePaneLink(canonical)).toEqual(expected);
  });

  it("names no thing in a pin or a tile", () => {
    expect(pinLinkProblem("oppi://thing/0197c2e4")).toBe("link names a route a pin cannot name");
  });
});
