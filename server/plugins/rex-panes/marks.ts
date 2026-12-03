/**
 * The icon a pane's row leads with, by the harness `harness.ts` found in it. Two sets, kept
 * apart: a harness's own mark (Claude Code's Claude icon, pi's logo) and, for a harness with no
 * published mark of its own, its vendor's provider icon (OpenAI for Codex, Kimi, xAI). A plain shell gets a terminal tile; any
 * other program the bare terminal symbol. Sources and rights for every file: NOTICE.txt.
 */
import { defineImage, type PluginImage, type ViewItemRow } from "oppi/v1";

const image = (file: string): PluginImage =>
  defineImage(new URL(`./marks/${file}`, import.meta.url));

/** Harness marks, `marks/harness/`, by harness id. */
const HARNESS_MARKS: Readonly<Record<string, PluginImage>> = {
  claude: image("harness/claude-code.png"),
  pi: image("harness/pi.png"),
  agy: image("harness/antigravity.png"),
  "cursor-agent": image("harness/cursor.png"),
  herdr: image("harness/herdr.png"),
  gemini: image("harness/gemini.png"),
  opencode: image("harness/opencode.png"),
  amp: image("harness/amp.png"),
  droid: image("harness/droid.png"),
  copilot: image("harness/copilot.png"),
  qwen: image("harness/qwen-code.png"),
  crush: image("harness/crush.png"),
};

/** Provider icons, `marks/providers/`, for a harness with no mark of its own, by harness id. */
const PROVIDER_ICONS: Readonly<Record<string, PluginImage>> = {
  codex: image("providers/openai.png"),
  kimi: image("providers/kimi.png"),
  grok: image("providers/xai.png"),
  vibe: image("providers/mistral.png"),
};

/** Every image a row may show, for `definePlugin({ images })`. */
export const MARKS: readonly PluginImage[] = [
  ...Object.values(HARNESS_MARKS),
  ...Object.values(PROVIDER_ICONS),
];

/**
 * What a pane's row leads with: its harness's mark, else that harness's provider icon, else a
 * terminal tile for a shell; every row keeps the terminal symbol for an app that draws no icon.
 */
export function paneIcon(harness: string | undefined): Pick<ViewItemRow, "icon" | "symbol"> {
  const mark =
    harness === undefined ? undefined : (HARNESS_MARKS[harness] ?? PROVIDER_ICONS[harness]);
  if (mark) return { icon: mark.icon, symbol: "terminal" };
  if (harness === "shell")
    return { icon: { kind: "symbol", name: "terminal" }, symbol: "terminal" };
  return { symbol: "terminal" };
}
