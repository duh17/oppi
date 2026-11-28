/**
 * A page's accessibility tree (CDP `Accessibility.getFullAXTree`) as the text an agent reads: one
 * line per element, indented by nesting, in the shape browser tools models know (Playwright's
 * snapshots): `- link "Learn more" [ref=e3]`. Each element an agent can act on gets a ref; the refs
 * hold until the next snapshot, and only for this page.
 *
 * Containers with no role of their own (`generic`, `none`) are left out and their children move
 * up, text that only repeats an element's name is dropped, and an element whose children are all
 * text gets that text on its own line. Long pages stop at a line and a character budget.
 */

/** The fields of a CDP `AXNode` this reads. */
export interface AXNode {
  nodeId: string;
  ignored?: boolean;
  role?: { value?: unknown };
  name?: { value?: unknown };
  value?: { value?: unknown };
  properties?: readonly { name: string; value: { value?: unknown } }[];
  childIds?: readonly string[];
  parentId?: string;
  backendDOMNodeId?: number;
}

export interface Snapshot {
  text: string;
  /** Each ref's DOM node, by its `backendNodeId`. */
  refs: Map<string, number>;
}

/** Roles an agent can click, type into, or choose: these get refs. */
const ACTIONABLE = new Set([
  "button",
  "checkbox",
  "combobox",
  "link",
  "listbox",
  "menuitem",
  "menuitemcheckbox",
  "menuitemradio",
  "option",
  "radio",
  "searchbox",
  "slider",
  "spinbutton",
  "switch",
  "tab",
  "textbox",
  "treeitem",
]);
/** Roles whose value is what the agent typed or chose. */
const VALUED = new Set(["combobox", "searchbox", "slider", "spinbutton", "textbox"]);
/** Containers that say nothing themselves: their children take their place. */
const TRANSPARENT = new Set(["generic", "none", "presentation", "LineBreak", "RootWebArea"]);
/** Text runs inside a text node; the text node already says them. */
const DROPPED = new Set(["InlineTextBox", "ListMarker"]);
/** States worth a word, as `[name]` when true or `[name=value]` otherwise. */
const STATES = ["checked", "disabled", "expanded", "pressed", "selected", "required"] as const;

export const MAX_SNAPSHOT_LINES = 500;
export const MAX_SNAPSHOT_CHARS = 24_000;
const MAX_TEXT = 160;

export function formatSnapshot(
  nodes: readonly AXNode[],
  limits: { lines?: number; chars?: number } = {},
): Snapshot {
  const maxLines = limits.lines ?? MAX_SNAPSHOT_LINES;
  const maxChars = limits.chars ?? MAX_SNAPSHOT_CHARS;
  const byId = new Map(nodes.map((node) => [node.nodeId, node]));
  const refs = new Map<string, number>();
  const lines: string[] = [];
  let chars = 0;
  let cut = false;

  const role = (node: AXNode): string =>
    typeof node.role?.value === "string" ? node.role.value : "";
  const text = (value: unknown): string =>
    typeof value === "string" ? value.replace(/\s+/g, " ").trim() : "";
  const passesThrough = (node: AXNode): boolean =>
    node.ignored === true || TRANSPARENT.has(role(node));

  /** The children that show, with see-through containers opened. */
  const shown = (node: AXNode): AXNode[] => {
    const out: AXNode[] = [];
    for (const id of node.childIds ?? []) {
      const child = byId.get(id);
      if (!child || DROPPED.has(role(child))) continue;
      if (passesThrough(child)) out.push(...shown(child));
      else out.push(child);
    }
    return out;
  };

  const emit = (depth: number, line: string): boolean => {
    if (cut) return false;
    const indented = `${"  ".repeat(depth)}${line}`;
    if (lines.length >= maxLines || chars + indented.length + 1 > maxChars) {
      cut = true;
      return false;
    }
    lines.push(indented);
    chars += indented.length + 1;
    return true;
  };

  const visit = (node: AXNode, depth: number): void => {
    if (cut) return;
    const kind = role(node);
    if (kind === "StaticText") {
      const words = text(node.name?.value);
      if (words) emit(depth, `- text: ${quote(words)}`);
      return;
    }
    const name = text(node.name?.value);
    const children = shown(node);
    const allText = children.length > 0 && children.every((child) => role(child) === "StaticText");
    const childText = allText
      ? text(children.map((child) => text(child.name?.value)).join(" "))
      : "";

    let line = `- ${kind || "element"}`;
    if (name) line += ` ${quote(name)}`;
    for (const state of STATES) {
      const value = node.properties?.find((property) => property.name === state)?.value.value;
      if (value === true || value === "true") line += ` [${state}]`;
      else if (value !== undefined && value !== false && value !== "false")
        line += ` [${state}=${String(value)}]`;
    }
    const level = node.properties?.find((property) => property.name === "level")?.value.value;
    if (kind === "heading" && level !== undefined) line += ` [level=${String(level)}]`;
    const ref =
      ACTIONABLE.has(kind) && node.backendDOMNodeId !== undefined ? `e${refs.size + 1}` : undefined;
    if (ref) line += ` [ref=${ref}]`;
    const value = VALUED.has(kind) ? text(node.value?.value) : "";
    if (value) line += `: ${quote(value)}`;
    else if (childText && childText !== name) line += `: ${quote(childText)}`;
    if (!emit(depth, line)) return;
    if (ref) refs.set(ref, node.backendDOMNodeId!);
    if (allText) return;
    for (const child of children) visit(child, depth + 1);
  };

  const root = nodes.find((node) => node.parentId === undefined) ?? nodes[0];
  if (root) {
    if (passesThrough(root)) for (const child of shown(root)) visit(child, 0);
    else visit(root, 0);
  }
  if (cut)
    lines.push(
      `… the page goes on: this snapshot stops at ${maxLines} lines or ${maxChars} characters. Scroll and take another to see more.`,
    );
  return { text: lines.join("\n"), refs };
}

/** Text in double quotes, clipped, with its own quotes and backslashes escaped. */
function quote(value: string): string {
  const clipped = value.length > MAX_TEXT ? `${value.slice(0, MAX_TEXT - 1)}…` : value;
  return JSON.stringify(clipped);
}
