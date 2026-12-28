import assert from "node:assert/strict";
import { it } from "node:test";
import { namedProviders } from "../phone/provider-ids.ts";

// The same rows in the tests of all three plugins that name providers to the app.

/** `rows`, nearest first, as `[provider's kind, its own name]`. */
const idsOf = (...rows: [string, string][]) => namedProviders(rows.toReversed().map(([providerName, name]) => ({ providerName, name }))).map(({ id, formerId }) => (formerId ? [id, formerId] : [id]));
const ENDPOINT = "Compatible endpoint";

it("numbers endpoints of one name, past a name that looks numbered", () => {
  assert.deepEqual(idsOf([ENDPOINT, "omlx 2"], [ENDPOINT, "omlx"], [ENDPOINT, "omlx"]), [["omlx-2", "compatible-endpoint"], ["omlx", "compatible-endpoint-2"], ["omlx-3", "compatible-endpoint-3"]]);
});

it("numbers the real providers first, and gives an endpoint no built-in provider's id", () => {
  assert.deepEqual(idsOf([ENDPOINT, "anthropic"], ["Anthropic", "Work"], ["Anthropic", "Home"]), [["anthropic-3", "compatible-endpoint"], ["anthropic"], ["anthropic-2"]]);
  // Not signed in, by its name or its type.
  assert.deepEqual(idsOf([ENDPOINT, "Anthropic"], [ENDPOINT, "xAI"], [ENDPOINT, "Z.AI"], [ENDPOINT, "zai"]).map(([id]) => id), ["anthropic-2", "xai-2", "z-ai-2", "zai-2"]);
});

it("calls an endpoint whose name has no letter or digit of a-z by its kind", () => {
  assert.deepEqual(idsOf([ENDPOINT, "omlx"], [ENDPOINT, "本地"], [ENDPOINT, "本地"]), [["omlx", "compatible-endpoint"], ["compatible-endpoint-2"], ["compatible-endpoint-3"]]);
});
