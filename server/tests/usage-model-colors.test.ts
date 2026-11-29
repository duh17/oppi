import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import { modelColor } from "../plugins/usage-screen/model-colors.js";

/**
 * The app's own colours for real model ids and every branch of `modelColor(_:)`, written by the
 * Apple `ModelColorParityTests` (protocol/README.md says how to regenerate). The Usage sources'
 * `color` column must be the colour the native Usage screen paints.
 */
const fixture = JSON.parse(
  readFileSync(new URL("../../protocol/model-colors.json", import.meta.url), "utf8"),
) as { models: { model: string; color?: string }[] };

describe("model colours", () => {
  it("paints every model of the fixture as the app does", () => {
    const missing = fixture.models.filter((entry) => !entry.color).map((entry) => entry.model);
    expect(missing, "models the app has not coloured yet: regenerate the fixture").toEqual([]);
    const differing = fixture.models
      .map(({ model, color }) => ({ model, app: color, server: modelColor(model) }))
      .filter((entry) => entry.app !== entry.server);
    expect(differing).toEqual([]);
  });
});
