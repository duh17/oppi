// A model's colour as the app paints it, so a chart coloured by the usage sources' `color`
// column matches the native Usage screen. A port of `modelColor(_:)` and the id parsing it
// reads (`clients/apple/Shared/Theme/ModelColorHelpers.swift`, `ModelStatsValues.swift`): the
// hue comes from the model's family, its version numbers make a newer version louder, variant
// words (mini, codex, pro, preview) shift it, and Grok stays gray. Provider and date stamps never
// change a colour. Every step keeps Swift's order of operations, so both sides round alike.
//
// The app's Grok gray and its colour for an unknown model follow the theme; a row holds one
// colour, so these are the dark theme's. `protocol/model-colors.json` holds the app's own
// answers for real model ids, and both sides' tests read it (`usage-model-colors.test.ts`,
// Apple `ModelColorParityTests`): change the two together.

/** `.secondaryLabel` in the dark theme: the app's colour for a model it cannot name. */
const UNKNOWN_COLOR = "#ebebf599";

const VARIANT_TOKENS = new Set([
  "beta",
  "codex",
  "coder",
  "experimental",
  "flash",
  "lite",
  "max",
  "mini",
  "nano",
  "preview",
  "pro",
  "small",
  "ultra",
]);

/** Swift's `Int.max`: a longer version number is not one. */
const INT_MAX = 2n ** 63n - 1n;

/** Swift's `split(separator:)`, which drops empty pieces. */
const split = (text: string, separator: string): string[] =>
  text.split(separator).filter((piece) => piece !== "");

/** `ModelToken.isTimestamp`: a run of 8 or more digits is a release stamp, not a version. */
const isTimestamp = (token: string): boolean =>
  Array.from(token).length >= 8 && /^\p{N}+$/u.test(token);

/** `modelDisplayIdentity(_:).normalizedModelID`: the id after its provider, without `claude-` or
 *  a trailing date stamp, lowercased. */
function normalizedModelID(model: string): string {
  const raw = model.trim();
  if (!raw) return "unknown";
  const bare = (split(raw, "/").at(-1) ?? raw).replaceAll("claude-", "");
  const parts = split(bare, "-");
  const tail = parts.at(-1);
  const cleaned =
    tail !== undefined && isTimestamp(tail) ? parts.slice(0, -1).join("-") || bare : bare;
  return cleaned.trim().toLowerCase();
}

const isVersionToken = (token: string): boolean =>
  token !== "" && !isTimestamp(token) && /^[0-9.]+$/.test(token);

/** `4.6` → [4, 6]; `v2` → [2]; a word → []. */
function versionComponents(token: string): bigint[] {
  let candidate = token;
  if (Array.from(token).length > 1 && token.startsWith("v") && isVersionToken(token.slice(1)))
    candidate = token.slice(1);
  if (!isVersionToken(candidate)) return [];
  return split(candidate, ".")
    .map((piece) => BigInt(piece))
    .filter((value) => value <= INT_MAX);
}

const modelVersionComponents = (id: string): bigint[] => split(id, "-").flatMap(versionComponents);

/** A version component capped at 9, as the weights read it. */
const capped = (component: bigint): number => Number(component < 9n ? component : 9n);

/** `gpt-5.3-codex` → `gpt`; `deepseek-v4-flash` → `deepseek-v4`. */
function modelFamilyKey(id: string): string {
  const tokens = split(id, "-");
  if (tokens.length === 0) return id;
  const family: string[] = [];
  for (const token of tokens) {
    if (isVersionToken(token) || isTimestamp(token)) break;
    if (family.length > 0 && VARIANT_TOKENS.has(token)) break;
    family.push(token);
  }
  return family.length === 0 ? (tokens[0] as string) : family.join("-");
}

/** FNV-1a over the UTF-8 bytes, 64-bit. */
function stableHash(text: string): bigint {
  let hash = 1_469_598_103_934_665_603n;
  for (const byte of new TextEncoder().encode(text))
    hash = ((hash ^ BigInt(byte)) * 1_099_511_628_211n) & 0xffff_ffff_ffff_ffffn;
  return hash;
}

const clamp = (value: number, lower: number, upper: number): number =>
  Math.min(Math.max(value, lower), upper);

function wrappedHue(hue: number): number {
  const wrapped = hue % 1;
  return wrapped >= 0 ? wrapped : wrapped + 1;
}

const isClaude = (id: string): boolean =>
  id.includes("sonnet") || id.includes("opus") || id.includes("haiku") || id.includes("claude");

function baseHue(familyKey: string, id: string): number {
  if (
    id.startsWith("gpt") ||
    id.startsWith("o1") ||
    id.startsWith("o3") ||
    id.startsWith("o4") ||
    id.includes("codex")
  )
    return 0.36;
  if (isClaude(id)) return 0.055;
  if (id.includes("deepseek")) return 0.58;
  if (id.includes("gemini")) return 0.55;
  if (id.includes("glm")) return 0.52;
  if (id.includes("mistral") || id.includes("magistral")) return 0.0;
  if (id.includes("llama")) return 0.74;
  const anchors = [0.0, 0.08, 0.14, 0.22, 0.32, 0.4, 0.52, 0.6, 0.72, 0.82];
  return anchors[Number(stableHash(familyKey) % BigInt(anchors.length))] as number;
}

function versionSalience(id: string): number {
  const weights = [0.008, 0.028, 0.01];
  let salience = 0.0;
  modelVersionComponents(id).forEach((component, index) => {
    if (index < weights.length) salience += capped(component) * (weights[index] as number);
  });
  return Math.min(0.24, salience);
}

function versionColorHueOffset(id: string): number {
  const [major, minor, patch] = modelVersionComponents(id);
  if (major === undefined) return 0;
  let offset = 0.0;
  offset += (Number(major % 5n) - 2) * 0.012;
  if (minor !== undefined) offset += (Number(minor % 7n) - 3) * 0.03;
  if (patch !== undefined) offset += (Number(patch % 5n) - 2) * 0.012;
  return isClaude(id) ? clamp(offset, -0.03, 0.03) : clamp(offset, -0.1, 0.1);
}

function variantSeedHueOffset(id: string, familyKey: string): number {
  // `replacingOccurrences(of:with:options: .anchored)` drops the family as often as it leads.
  let suffix = id;
  while (familyKey && suffix.startsWith(familyKey)) suffix = suffix.slice(familyKey.length);
  suffix = suffix.replace(/^-+|-+$/g, "");
  if (!suffix) return 0;
  return (Number(stableHash(suffix) % 5n) - 2) * 0.009;
}

function variantAdjustment(id: string): { hue: number; saturation: number; brightness: number } {
  const tokens = new Set(split(id, "-"));
  const has = (words: readonly string[]): boolean => words.some((word) => tokens.has(word));
  const adjustment = { hue: 0, saturation: 0, brightness: 0 };
  if (has(["mini", "nano", "lite", "flash", "small"])) {
    adjustment.saturation -= 0.14;
    adjustment.brightness += 0.04;
  }
  if (has(["codex", "coder"])) {
    adjustment.hue += 0.045;
    adjustment.saturation += 0.08;
    adjustment.brightness -= 0.03;
  }
  if (has(["pro", "max", "ultra", "opus"])) {
    adjustment.saturation += 0.04;
    adjustment.brightness -= 0.01;
  }
  if (has(["preview", "experimental", "beta"])) {
    adjustment.saturation += 0.03;
    adjustment.brightness += 0.02;
  }
  return adjustment;
}

/** xAI's mark is black and white: Grok is a gray, flagship nearest white on the dark theme. */
function grokColor(id: string): string {
  const familyKey = modelFamilyKey(id);
  let familyStep: number;
  if (familyKey === "grok") familyStep = 0;
  else if (familyKey.includes("code")) familyStep = 0.1;
  else if (
    familyKey.includes("vision") ||
    familyKey.includes("image") ||
    familyKey.includes("imagine")
  )
    familyStep = 0.16;
  else familyStep = 0.08 + Number(stableHash(familyKey) % 3n) * 0.04;

  const [major, minor, patch] = modelVersionComponents(id);
  let versionOffset = 0.0;
  if (major !== undefined) versionOffset += capped(major) * 0.006;
  if (minor !== undefined) versionOffset += capped(minor) * 0.018;
  if (patch !== undefined) versionOffset += capped(patch) * 0.008;
  versionOffset = Math.min(0.16, versionOffset);

  const tokens = new Set(split(id, "-"));
  let variantOffset = 0.0;
  if (["mini", "nano", "lite", "flash", "small", "fast"].some((word) => tokens.has(word)))
    variantOffset -= 0.06;
  if (["pro", "max", "ultra"].some((word) => tokens.has(word))) variantOffset += 0.02;

  const brightness = clamp(0.82 + versionOffset + variantOffset - familyStep, 0.64, 0.98);
  return hex(brightness, brightness, brightness);
}

/** `UIColor(hue:saturation:brightness:alpha:)`'s red, green and blue. */
function hsbToRGB(hue: number, saturation: number, brightness: number): [number, number, number] {
  if (saturation === 0) return [brightness, brightness, brightness];
  const sector = hue * 6;
  const index = Math.floor(sector);
  const fraction = sector - index;
  const p = brightness * (1 - saturation);
  const q = brightness * (1 - saturation * fraction);
  const t = brightness * (1 - saturation * (1 - fraction));
  switch (index % 6) {
    case 0:
      return [brightness, t, p];
    case 1:
      return [q, brightness, p];
    case 2:
      return [p, brightness, t];
    case 3:
      return [p, q, brightness];
    case 4:
      return [t, p, brightness];
    default:
      return [brightness, p, q];
  }
}

const hex = (...components: number[]): string =>
  "#" +
  components
    .map((value) =>
      Math.round(value * 255)
        .toString(16)
        .padStart(2, "0"),
    )
    .join("");

/** The sRGB hex the app paints `model` in, its raw id as a session names it: `#db9626`. */
export function modelColor(model: string): string {
  const id = normalizedModelID(model);
  if (!id || id === "unknown" || id === "other") return UNKNOWN_COLOR;
  if (id.includes("grok")) return grokColor(id);

  const familyKey = modelFamilyKey(id);
  const salience = versionSalience(id);
  const adjustment = variantAdjustment(id);
  const hue = wrappedHue(
    baseHue(familyKey, id) +
      versionColorHueOffset(id) +
      variantSeedHueOffset(id, familyKey) +
      adjustment.hue,
  );
  const saturation = clamp(0.58 + salience * 1.15 + adjustment.saturation, 0.44, 0.96);
  const brightness = clamp(0.68 + salience * 1.05 + adjustment.brightness, 0.54, 0.98);
  return hex(...hsbToRGB(hue, saturation, brightness));
}
