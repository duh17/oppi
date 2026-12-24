import { describe, expect, it } from "vitest";

import { serializeSessionTree } from "../src/session-tree.js";
import { withPromptContext } from "../src/shared/prompt-context.js";

/** The outline's preview of one user message, read through the tree serializer. */
function previewFor(content: string): string | undefined {
  const entry = {
    id: "user-1",
    parentId: null,
    type: "message",
    timestamp: "2026-01-01T00:00:00.000Z",
    message: { role: "user", content },
  };
  return serializeSessionTree(
    {
      getTree: () => [{ entry, children: [] }],
      getLeafId: () => "user-1",
      getEntry: (id: string) => (id === "user-1" ? entry : undefined),
    },
    "default",
  ).nodes[0]?.textPreview;
}

describe("a classic message in the session tree", () => {
  it("previews what the person typed, not the model-only block", () => {
    const placed = withPromptContext("Please fix these.", [
      {
        source: "file",
        path: "Sources/App.swift",
        startLine: 12,
        quote: "let total = items.count",
        note: "Rename total.",
      },
    ]);

    expect(previewFor(placed.text)).toBe("Please fix these.");
    // Comments alone are a message too: the tree shows no text for it, never the block.
    expect(previewFor(withPromptContext("", [{ source: "file", path: "a.ts" }]).text)).toBeUndefined();
    // A message with no block previews as it always did.
    expect(previewFor("A plain question")).toBe("A plain question");
  });
});
