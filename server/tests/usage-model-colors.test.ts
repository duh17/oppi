import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import { modelColor } from "../plugins/usage-screen/model-colors.js";

/**
 * The colours for real model ids and every branch of `modelColor`, as the app's former native
 * Usage page painted them (protocol/README.md says how to add one). The Usage sources' `color`
 * column must keep giving them.
 */
const fixture = JSON.parse(
  readFileSync(new URL("../../protocol/model-colors.json", import.meta.url), "utf8"),
) as { models: { model: string; color?: string }[] };

describe("model colours", () => {
  it("paints every model of the fixture its fixture colour", () => {
    const missing = fixture.models.filter((entry) => !entry.color).map((entry) => entry.model);
    expect(missing, "models without a colour: add the one modelColor gives").toEqual([]);
    const differing = fixture.models
      .map(({ model, color }) => ({ model, fixture: color, server: modelColor(model) }))
      .filter((entry) => entry.fixture !== entry.server);
    expect(differing).toEqual([]);
  });
});
