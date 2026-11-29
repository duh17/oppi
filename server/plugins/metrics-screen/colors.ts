/**
 * Each chart's own colour, as the native page gave its cards (the dark theme's accents): a
 * meaning per chart, so set in the spec rather than left to the document's palette, which
 * runs out of distinct colours before nine series. A second line is a quiet grey. The charts
 * page (`pages.ts`) and the live document (`document.ts`) draw the same series alike.
 */
export const COLORS = {
  blue: "#7AA2F7",
  yellow: "#D4B06A",
  purple: "#A08FD4",
  orange: "#D8A86C",
  green: "#8FBE78",
  cyan: "#78C8F2",
  red: "#E07A8C",
  grey: "#98A4C4",
} as const;
