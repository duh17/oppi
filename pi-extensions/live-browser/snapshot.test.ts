import { describe, expect, it } from "vitest";
import { formatSnapshot, type AXNode } from "./snapshot.ts";

/** A CDP AX node: role, name, children; `extra` for value, properties, ignored. */
function node(
  nodeId: string,
  role: string,
  name: string,
  childIds: string[] = [],
  extra: Partial<AXNode> = {},
): AXNode {
  return {
    nodeId,
    role: { value: role },
    name: { value: name },
    childIds,
    backendDOMNodeId: Number(nodeId) + 100,
    ...extra,
  };
}

/** A search page as Chromium reports it: the root, see-through wrappers, text runs. */
const PAGE: AXNode[] = [
  { ...node("1", "RootWebArea", "Search"), parentId: undefined, childIds: ["2"] },
  node("2", "generic", "", ["3", "6", "9", "12", "14"], { parentId: "1" }),
  node("3", "heading", "Find a park", ["4"], {
    parentId: "2",
    properties: [{ name: "level", value: { value: 1 } }],
  }),
  node("4", "StaticText", "Find a park", ["5"], { parentId: "3" }),
  node("5", "InlineTextBox", "Find a park", [], { parentId: "4" }),
  node("6", "paragraph", "", ["7", "8"], { parentId: "2" }),
  node("7", "StaticText", "Trails near", [], { parentId: "6" }),
  node("8", "StaticText", "Issaquah.", [], { parentId: "6" }),
  node("9", "none", "", ["10", "11"], { parentId: "2", ignored: true }),
  node("10", "textbox", "Park name", [], { parentId: "9", value: { value: "Tiger Mountain" } }),
  node("11", "checkbox", "Dogs allowed", [], {
    parentId: "9",
    properties: [{ name: "checked", value: { value: "true" } }],
  }),
  node("12", "link", "Map", ["13"], { parentId: "2" }),
  node("13", "StaticText", "Map", [], { parentId: "12" }),
  node("14", "button", "Search", [], {
    parentId: "2",
    properties: [{ name: "disabled", value: { value: true } }],
  }),
];

describe("formatSnapshot", () => {
  it("writes one line per element, with refs on what an agent can act on", () => {
    const snapshot = formatSnapshot(PAGE);

    expect(snapshot.text.split("\n")).toEqual([
      '- heading "Find a park" [level=1]',
      '- paragraph: "Trails near Issaquah."',
      '- textbox "Park name" [ref=e1]: "Tiger Mountain"',
      '- checkbox "Dogs allowed" [checked] [ref=e2]',
      '- link "Map" [ref=e3]',
      '- button "Search" [disabled] [ref=e4]',
    ]);
    // Each ref is its element's DOM node, for clicking and typing.
    expect([...snapshot.refs]).toEqual([
      ["e1", 110],
      ["e2", 111],
      ["e3", 112],
      ["e4", 114],
    ]);
  });

  it("indents an element's children and gives mixed text its own lines", () => {
    const nodes: AXNode[] = [
      { ...node("1", "RootWebArea", "List"), childIds: ["2"] },
      node("2", "list", "", ["3"], { parentId: "1" }),
      node("3", "listitem", "", ["4", "5"], { parentId: "2" }),
      node("4", "StaticText", "Read the", [], { parentId: "3" }),
      node("5", "link", "guide", [], { parentId: "3" }),
    ];

    expect(formatSnapshot(nodes).text.split("\n")).toEqual([
      "- list",
      "  - listitem",
      '    - text: "Read the"',
      '    - link "guide" [ref=e1]',
    ]);
  });

  it("stops at its budget, says so, and gives refs only to the elements it shows", () => {
    const links = Array.from({ length: 50 }, (_, index) =>
      node(String(index + 2), "link", `Result ${index + 1}`, [], { parentId: "1" }),
    );
    const nodes: AXNode[] = [
      { ...node("1", "RootWebArea", "Results"), childIds: links.map((link) => link.nodeId) },
      ...links,
    ];

    const snapshot = formatSnapshot(nodes, { lines: 10 });

    const lines = snapshot.text.split("\n");
    expect(lines).toHaveLength(11);
    expect(lines[9]).toBe('- link "Result 10" [ref=e10]');
    expect(lines[10]).toMatch(/^… the page goes on/);
    expect(snapshot.refs.size).toBe(10);
  });
});
