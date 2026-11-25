#!/usr/bin/env bun

/**
 * Generates the iOS app icon from one board description.
 *
 * The icon is the π the sidebar's living mark draws (`LivingPiMarkView`): a
 * frozen Game of Life board whose live cells almost form a pi, mostly
 * monochrome with a few rare bright cells. Every cell of every layer comes
 * from LAYOUT below and lands on one grid, so layers cannot drift apart. The
 * π is unfinished on purpose: the right leg's missing block is half stacked
 * from micro-cells, the mark's two elves (an orange builder and a green
 * fairy) are frozen mid-job beside it, and a little whale swims below.
 *
 * Each cell is a keycap, and no two are alike: SEED gives every cell its own
 * bevel, highlight, tint and engraving, and a faint micro-pixel glyph of what
 * Oppi is for (books, music, code, games, Life). RICHNESS says how much of
 * that shows. Cells also differ in finish: polished, frosted, or chipped.
 *
 * Writes the Icon Composer document, the source layers with a flat preview,
 * the flat fallback PNG, and the README image:
 *
 *   bun clients/apple/icon-layers/generate.ts
 *
 * To try another richness without touching the repo, give it and a scratch
 * directory; only the Icon Composer document is written there:
 *
 *   bun clients/apple/icon-layers/generate.ts 3 /tmp/richest.icon
 *
 * Needs Xcode's Icon Composer (for `ictool`), `rsvg-convert`, and ImageMagick
 * (`magick`).
 */

import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";

const CANVAS = 1024;
const GRID = 8;
const CELL = 85;
const GAP = 12;
const RADIUS = 23;
const PITCH = CELL + GAP;
/** Centers the 8x8 board on the canvas. */
const ORIGIN = (CANVAS - (GRID * PITCH - GAP)) / 2;

const LAYER_NAMES = ["growth", "pi-mono", "warm-detail", "sparks"] as const;
type LayerName = (typeof LAYER_NAMES)[number];

/** Top and bottom colors of a vertical gradient that ends 70% down the canvas. */
type Gradient = readonly [top: string, bottom: string];
const GRADIENT_END = 0.7;

interface LayerStyle {
  description: string;
  /** Color of the cells in the layer's SVG. */
  fill: string;
  opacity: number;
  /** Icon Composer fill that replaces the SVG color in the rendered icon. */
  composerFill?: Gradient | "automatic";
  blendMode?: string;
}

const LAYERS: Record<LayerName, LayerStyle> = {
  growth: {
    description: "mid-depth cells that extend the pi rhythm",
    fill: "#E7ECF7",
    opacity: 0.42,
    composerFill: "automatic",
    blendMode: "lighten",
  },
  "pi-mono": { description: "main neutral pi cells", fill: "#EEF3FF", opacity: 0.92 },
  "warm-detail": {
    description: "tinted secondary cells inside the mark",
    fill: "#E5C8BA",
    opacity: 0.9,
    composerFill: ["extended-srgb:0.00000,0.53333,1.00000,1.00000", "display-p3:0.65245,0.68064,1.00000,1.00000"],
    blendMode: "overlay",
  },
  sparks: { description: "rare vivid cells", fill: "#F5A02C", opacity: 0.96 },
};

/**
 * One letter per kind of cell; `.` is empty. A letter may put a cell on more
 * than one layer: stacked cells sit exactly on top of each other and read as
 * one brighter cell.
 */
const CELL_KINDS: Record<string, { layers: readonly LayerName[]; fill?: string }> = {
  p: { layers: ["pi-mono"] },
  P: { layers: ["growth", "pi-mono"] },
  w: { layers: ["warm-detail"] },
  W: { layers: ["growth", "warm-detail"] },
  "1": { layers: ["sparks"], fill: "#F5A02C" },
  "2": { layers: ["sparks"], fill: "#F05A2D" },
};

/**
 * The seed-42 roll, frozen: the 16 slots `LivingPiPlanner` moves blocks
 * between. The pi occupies columns 1-6 and rows 1-6: a bar, two legs, and a
 * foot that kicks right. Columns 3-4 below the bar are the gap between the
 * legs and must stay empty. The right leg misses a cell, where HALF_BUILT
 * stands.
 */
const LAYOUT = [
  ". . . . . . . .",
  ". 1 2 w p p W .",
  ". . p . . p . .",
  ". . p . . . . .",
  ". . w . . P . .",
  ". . p . . w . .",
  ". . p . . p p .",
  ". . . . . . . .",
];

const MAX_SPARKS = 3;

const SEED = 42;
/** How much per-cell character shows: 1 rich, 2 richer, 3 richest. */
const RICHNESS = 2;
type Richness = 1 | 2 | 3;

/**
 * Micro-pixel glyphs (`#` lit) engraved in place of a cell's seeded Life
 * pattern: what Oppi is for, in the board's own pixels. Faint enough to read
 * as grain on the Home Screen and to show only when the icon is shown large.
 */
const GLYPHS = {
  blinker: ["###"],
  beehive: [".##.", "#..#", ".##."],
  toad: [".###", "###."],
  glider: [".#.", "..#", "###"],
  book: [".##...##.", "#..#.#..#", "#.#.#.#.#", "#...#...#", "#.#.#.#.#", ".###.###."],
  page: ["#####.", "#...##", "#.##.#", "#....#", "#.##.#", "######"],
  notes: ["..#####", "..#...#", "..#...#", "###.###", "###.###"],
  wave: ["...#...", ".#.#.#.", ".#####.", "#######", ".#####.", ".#.#.#.", "...#..."],
  braces: [".##.##.", ".#...#.", "#.....#", ".#...#.", ".##.##."],
  chevrons: ["..#.#..", ".#...#.", "#.....#", ".#...#.", "..#.#.."],
  invader: ["..#.#..", ".#####.", "##.#.##", "#######", "#.#.#.#"],
  dpad: ["..#..", "..#..", "##.##", "..#..", "..#.."],
} satisfies Record<string, string[]>;

/** Cell `column,row` → its glyph. The two sparks keep their gem cut. */
const CELL_GLYPHS: Record<string, keyof typeof GLYPHS> = {
  "3,1": "braces",
  "4,1": "book",
  "5,1": "blinker",
  "6,1": "invader",
  "2,2": "wave",
  "2,3": "beehive",
  "2,4": "dpad",
  "2,5": "page",
  "2,6": "toad",
  "5,2": "chevrons",
  "5,4": "notes",
  "5,5": "glider",
  "5,6": "book",
  "6,6": "invader",
};

interface Cell {
  column: number;
  row: number;
  layer: LayerName;
  fill: string;
  /** The frontmost layer of the board cell this one is stacked in. */
  top: LayerName;
  /** The cell's `GLYPHS` entry, engraved in place of its seeded Life pattern. */
  glyph?: readonly string[];
}

function parseLayout(layout: readonly string[]): Cell[] {
  if (layout.length !== GRID) throw new Error(`layout needs ${GRID} rows`);
  const cells: Cell[] = [];
  let sparks = 0;
  layout.forEach((line, row) => {
    const letters = line.trim().split(/\s+/);
    if (letters.length !== GRID) throw new Error(`row ${row} needs ${GRID} cells`);
    letters.forEach((letter, column) => {
      if (letter === ".") return;
      const kind = CELL_KINDS[letter];
      if (!kind) throw new Error(`row ${row}, column ${column}: unknown cell "${letter}"`);
      if ((column === 3 || column === 4) && row >= 2 && row <= 6) {
        throw new Error(`row ${row}, column ${column}: the gap between the legs must stay empty`);
      }
      if (column === HALF_BUILT.column && row === HALF_BUILT.row) {
        throw new Error(`row ${row}, column ${column}: the half-built block stands here`);
      }
      if (kind.layers.includes("sparks")) sparks += 1;
      const top = kind.layers[kind.layers.length - 1];
      const glyphName = CELL_GLYPHS[`${column},${row}`];
      const glyph = glyphName ? { glyph: GLYPHS[glyphName] } : {};
      for (const layer of kind.layers) cells.push({ column, row, layer, fill: kind.fill ?? LAYERS[layer].fill, top, ...glyph });
    });
  });
  if (sparks < 1 || sparks > MAX_SPARKS) throw new Error(`expected 1-${MAX_SPARKS} sparks, found ${sparks}`);
  return cells;
}

// --- Cell detail -----------------------------------------------------------
//
// The detail is drawn over the cells as marks: translucent light and dark
// shapes in cell coordinates (0 to CELL). They never change which cells exist
// or what color a cell is.

const LIGHT = "#FFFFFF";
const DARK = "#0B0C12";
/** Faint washes that lean a neutral cell cool or warm. */
const COOL = "#7FB2FF";
const WARM = "#FFC68F";
/** Marks fade with the cell they sit on, so quiet cells stay quiet. */
const MARK_STRENGTH: Record<LayerName, number> = {
  growth: 0.5,
  "pi-mono": 1,
  "warm-detail": 1,
  sparks: 1,
};

/** Directions the top-face highlight can fall from, as gradient vectors. */
const SHEENS = [
  [0.5, 0, 0.5, 1],
  [0, 0, 0.6, 1],
  [1, 0, 0.4, 1],
  [0.2, 0, 0.8, 1],
  [0.8, 0, 0.2, 1],
] as const;

/** Gradients the marks use; each runs over the shape that references it. */
const MARK_DEFS = [
  '<radialGradient id="glow" cx="0.5" cy="0.5" r="0.5">',
  `  <stop offset="0" stop-color="${LIGHT}" stop-opacity="0.85"/>`,
  `  <stop offset="1" stop-color="${LIGHT}" stop-opacity="0"/>`,
  "</radialGradient>",
  ...SHEENS.flatMap(([x1, y1, x2, y2], index) => [
    `<linearGradient id="sheen-${index}" x1="${x1}" y1="${y1}" x2="${x2}" y2="${y2}">`,
    `  <stop offset="0" stop-color="${LIGHT}" stop-opacity="0.5"/>`,
    `  <stop offset="0.75" stop-color="${LIGHT}" stop-opacity="0"/>`,
    "</linearGradient>",
  ]),
];

/**
 * Engravings on a 3x3 patch of micro-pixels: Game of Life still lifes,
 * oscillators and a glider, plus a few fragments.
 */
const ENGRAVINGS: readonly (readonly (readonly [number, number])[])[] = [
  [[1, 0], [2, 1], [0, 2], [1, 2], [2, 2]], // glider
  [[0, 1], [1, 1], [2, 1]], // blinker
  [[0, 0], [1, 0], [0, 1], [1, 1]], // block
  [[1, 0], [0, 1], [2, 1], [1, 2]], // tub
  [[0, 0], [1, 0], [0, 1], [2, 1], [1, 2]], // boat
  [[0, 0], [1, 0], [0, 1]], // corner
  [[0, 0], [1, 1]], // pair
  [[1, 1]], // lone cell
];
/** Micro-pixels sit on a 5x5 grid centered on the top face. */
const MICRO = 9;
const MICRO_PITCH = 11;
const MICRO_GRID = 5;

/** A small seeded generator (mulberry32), one independent stream per cell. */
function cellRandom(cell: Cell): () => number {
  return mulberry32((SEED * 73856093) ^ (cell.column * 19349663) ^ (cell.row * 83492791));
}

/** A stream per cell and purpose, so a finish never shifts the marks' rolls. */
function purposeRandom(column: number, row: number, salt: number): () => number {
  return mulberry32((salt * 73856093) ^ (column * 100 * 19349663) ^ (row * 100 * 83492791));
}

function mulberry32(seed: number): () => number {
  let state = seed;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function n(value: number): number {
  return Math.round(value * 10) / 10;
}

function roundedPath(x: number, y: number, size: number, radius: number): string {
  const side = n(size - 2 * radius);
  const r = n(radius);
  return `M${n(x + radius)} ${n(y)}h${side}a${r} ${r} 0 0 1 ${r} ${r}v${side}a${r} ${r} 0 0 1 -${r} ${r}h-${side}a${r} ${r} 0 0 1 -${r} -${r}v-${side}a${r} ${r} 0 0 1 ${r} -${r}z`;
}

function shape(tag: string, attributes: Record<string, string | number>): string {
  const text = Object.entries(attributes)
    .map(([name, value]) => `${name}="${typeof value === "number" ? n(value) : value}"`)
    .join(" ");
  return `<${tag} ${text}/>`;
}

/**
 * The marks for one cell. Every roll is made in the same order at every
 * richness, so a cell keeps its character and only its intensity changes.
 */
function cellMarks(cell: Cell, richness: Richness): string[] {
  const next = cellRandom(cell);
  const between = (low: number, high: number) => low + (high - low) * next();
  const pick = (count: number) => Math.floor(next() * count);
  const level = richness - 1;
  const spark = cell.top === "sparks";
  const neutral = cell.top !== "sparks" && cell.top !== "warm-detail";
  const marks: string[] = [];

  // The keycap: a top face inside a shaded lip. Bevel depth, the lift that
  // thickens the bottom lip, and a slight sideways lean differ per cell.
  const spread = [0.5, 0.8, 1][level];
  const bevel = 8.5 + between(-2, 2) * spread;
  const lift = 3 + between(-1.5, 1.5) * spread;
  const lean = between(-1.5, 1.5) * spread;
  const lipOpacity = 0.2 + between(-0.06, 0.06) * spread;
  const face = { x: bevel + lean, y: bevel - lift + 1, size: CELL - 2 * bevel, radius: RADIUS - bevel + 1 };
  const onFace = { x: face.x, y: face.y, width: face.size, height: face.size, rx: face.radius };

  // Rolled before anything is drawn, so the draws below never shift a roll.
  const glow = { x: between(-5, 5), y: between(-5, 5) };
  const apex = { x: between(0.35, 0.65), y: between(0.35, 0.65) };
  const sheen = pick(SHEENS.length);
  const glint = { x: between(0.22, 0.78), y: between(0.14, 0.4), rx: between(9, 15), ry: between(5, 8) };
  const shade = between(-1, 1);
  const wash = { color: next() < 0.5 ? COOL : WARM, amount: next() };
  const engraving = { roll: next(), kind: pick(ENGRAVINGS.length), turns: pick(4), column: pick(3), row: pick(3) };
  const ghosts = [0, 1].map(() => ({ column: pick(MICRO_GRID), row: pick(MICRO_GRID) }));
  const ring = { roll: next(), inset: between(4, 9) };
  const scan = { roll: next(), top: next() < 0.5, lines: 2 + pick(3) };
  const wear = [0, 1, 2].map(() => ({
    x: between(0.15, 0.85),
    y: between(0.15, 0.85),
    length: between(0, 12),
    angle: between(-70, 70),
  }));

  if (spark) {
    marks.push(shape("rect", { x: 4 + glow.x, y: 1 + glow.y, width: 77, height: 77, rx: 19, fill: "url(#glow)" }));
  }
  marks.push(
    shape("path", {
      "fill-rule": "evenodd",
      fill: DARK,
      "fill-opacity": lipOpacity,
      d: roundedPath(2, 2, CELL - 4, RADIUS - 2) + roundedPath(face.x, face.y, face.size, face.radius),
    }),
  );

  // A per-cell brightness shift, and on neutral cells a faint cool or warm wash.
  const shadeOpacity = Math.abs(shade) * [0.05, 0.08, 0.11][level];
  marks.push(shape("rect", { ...onFace, fill: shade < 0 ? DARK : LIGHT, "fill-opacity": shadeOpacity }));
  if (neutral) {
    marks.push(shape("rect", { ...onFace, fill: wash.color, "fill-opacity": wash.amount * [0.05, 0.08, 0.11][level] }));
  }

  marks.push(shape("rect", { ...onFace, fill: `url(#sheen-${sheen})`, opacity: 0.5 }));

  if (spark) {
    // Sparks are cut like gems: four facets meet at an off-center apex.
    const inset = 6;
    const left = face.x + inset;
    const top = face.y + inset;
    const right = face.x + face.size - inset;
    const bottom = face.y + face.size - inset;
    const ax = n(left + (right - left) * apex.x);
    const ay = n(top + (bottom - top) * apex.y);
    const facet = (x1: number, y1: number, x2: number, y2: number, fill: string, opacity: number) =>
      shape("path", {
        d: `M${n(x1)} ${n(y1)}L${n(x2)} ${n(y2)}L${ax} ${ay}z`,
        fill,
        "fill-opacity": opacity * [0.7, 1, 1.3][level],
      });
    marks.push(
      facet(left, top, right, top, LIGHT, 0.26),
      facet(left, top, left, bottom, LIGHT, 0.08),
      facet(right, top, right, bottom, DARK, 0.03),
      facet(left, bottom, right, bottom, DARK, 0.16),
    );
  } else {
    const center = { x: face.x + face.size / 2, y: face.y + face.size / 2 };
    const micro = (column: number, row: number, fill: string, opacity: number) =>
      shape("rect", {
        x: center.x + (column - MICRO_GRID / 2) * MICRO_PITCH + (MICRO_PITCH - MICRO) / 2,
        y: center.y + (row - MICRO_GRID / 2) * MICRO_PITCH + (MICRO_PITCH - MICRO) / 2,
        width: MICRO,
        height: MICRO,
        rx: 2,
        fill,
        "fill-opacity": opacity,
      });

    if (cell.glyph) {
      // Finer than the seeded patterns and fainter, so it reads only up close:
      // a groove with a faint lit lip below it.
      const pitch = 7;
      const size = 5.6;
      const width = Math.max(...cell.glyph.map((line) => line.length)) * pitch - (pitch - size);
      const height = cell.glyph.length * pitch - (pitch - size);
      cell.glyph.forEach((line, row) =>
        [...line].forEach((letter, column) => {
          if (letter !== "#") return;
          const x = center.x - width / 2 + column * pitch;
          const y = center.y - height / 2 + row * pitch;
          marks.push(
            shape("rect", { x, y: y + 1, width: size, height: size, rx: 1.3, fill: LIGHT, "fill-opacity": 0.08 }),
            shape("rect", { x, y, width: size, height: size, rx: 1.3, fill: DARK, "fill-opacity": [0.07, 0.09, 0.12][level] }),
          );
        }),
      );
    } else if (engraving.roll < [0.55, 0.85, 1][level]) {
      // An engraved Game of Life pattern, turned and placed differently per cell.
      for (let [column, row] of ENGRAVINGS[engraving.kind]) {
        for (let turn = 0; turn < engraving.turns; turn += 1) [column, row] = [2 - row, column];
        marks.push(micro(column + engraving.column, row + engraving.row, DARK, [0.11, 0.16, 0.21][level]));
      }
    }
    // Cells of an earlier generation, still faintly lit.
    for (const ghost of ghosts.slice(0, level)) marks.push(micro(ghost.column, ghost.row, LIGHT, 0.3));

    if (ring.roll < [0, 0.35, 0.6][level]) {
      marks.push(
        shape("rect", {
          x: face.x + ring.inset,
          y: face.y + ring.inset,
          width: face.size - 2 * ring.inset,
          height: face.size - 2 * ring.inset,
          rx: Math.max(3, face.radius - ring.inset),
          fill: "none",
          stroke: DARK,
          "stroke-opacity": 0.13,
          "stroke-width": 2,
        }),
      );
    }
    if (scan.roll < [0, 0.3, 0.55][level]) {
      const start = scan.top ? face.y + 9 : face.y + face.size - 9 - (scan.lines - 1) * 5 - 2;
      for (let line = 0; line < scan.lines; line += 1) {
        marks.push(
          shape("rect", { x: face.x + 9, y: start + line * 5, width: face.size - 18, height: 2, fill: DARK, "fill-opacity": 0.12 }),
        );
      }
    }
  }

  // Wear: specks and short scratches that catch the light.
  for (const mark of wear.slice(0, [0, 1, 3][level])) {
    const x = face.x + face.size * mark.x;
    const y = face.y + face.size * mark.y;
    const radians = (mark.angle * Math.PI) / 180;
    marks.push(
      shape("path", {
        d: `M${n(x)} ${n(y)}l${n(Math.cos(radians) * mark.length)} ${n(Math.sin(radians) * mark.length)}`,
        stroke: LIGHT,
        "stroke-opacity": 0.28,
        "stroke-width": 1.5,
        "stroke-linecap": "round",
        fill: "none",
      }),
    );
  }

  // A small bright glint where the light catches the face.
  marks.push(
    shape("ellipse", {
      cx: face.x + face.size * glint.x,
      cy: face.y + face.size * glint.y,
      rx: glint.rx,
      ry: glint.ry,
      fill: "url(#glow)",
      opacity: [0.3, 0.45, 0.6][level],
    }),
  );
  return marks;
}

/** One group of marks per board cell, moved to the cell and faded to its strength. */
function markGroups(cells: Cell[], richness: Richness): string[] {
  return cells
    .filter((cell) => cell.layer === cell.top)
    .map((cell) => {
      const x = ORIGIN + cell.column * PITCH;
      const y = ORIGIN + cell.row * PITCH;
      const marks = cellMarks(cell, richness).join("");
      return `<g transform="translate(${x} ${y})" opacity="${MARK_STRENGTH[cell.top]}">${marks}</g>`;
    });
}

// --- Finishes --------------------------------------------------------------
//
// Cells differ in finish. A polished cell keeps a sharp specular streak; a
// frosted one carries sandblasted grain on its face; a chipped one has a few
// flat bites knocked out of its edge, cut into the glass layer itself so
// Liquid Glass rims the broken edge.

type Finish = "polished" | "frosted" | "chipped";

const CELL_FINISHES: Record<string, Finish> = {
  "1,1": "polished",
  "2,1": "polished",
  "3,1": "frosted",
  "4,1": "polished",
  "5,1": "chipped",
  "6,1": "frosted",
  "2,2": "frosted",
  "2,3": "polished",
  "2,4": "chipped",
  "2,5": "frosted",
  "2,6": "chipped",
  "5,2": "polished",
  "5,4": "polished",
  "5,5": "chipped",
  "5,6": "frosted",
  "6,6": "polished",
};

const finishOf = (cell: Cell): Finish | undefined => CELL_FINISHES[`${cell.column},${cell.row}`];

/**
 * The frosted grain: light and dark specks over transparency, from the local
 * image model (Draw Things, qwen_image_2.1_turbo_q8p, 1024 px, 8 steps,
 * CFG 1, seed 4242, prompt "extreme macro photograph of a sandblasted
 * frosted glass surface, fine uniform grain with tiny glints, seamless
 * texture, monochrome silver, soft even light, no objects, no text"),
 * high-passed, with brightness choosing white or black and distance from mid
 * grey the alpha, then scaled to 684 px. Tiled over the 2x canvas.
 */
const FROST_GRAIN = "frost-grain.png";
const FROST_FILE = "frost.png";
/** How strongly the grain shows on a frosted face. */
const FROST_OPACITY = 0.42;

/** Points around a rounded square, each with its outward normal. */
function outline(x: number, y: number, size: number, radius: number) {
  const points: { x: number; y: number; nx: number; ny: number }[] = [];
  const sideSteps = 14;
  const cornerSteps = 7;
  const sides = [
    [x + radius, y, x + size - radius, y, 0, -1, x + size - radius, y + radius, -90],
    [x + size, y + radius, x + size, y + size - radius, 1, 0, x + size - radius, y + size - radius, 0],
    [x + size - radius, y + size, x + radius, y + size, 0, 1, x + radius, y + size - radius, 90],
    [x, y + size - radius, x, y + radius, -1, 0, x + radius, y + radius, 180],
  ];
  for (const [x0, y0, x1, y1, nx, ny, cx, cy, a0] of sides) {
    for (let i = 0; i < sideSteps; i += 1) {
      const t = i / sideSteps;
      points.push({ x: x0 + (x1 - x0) * t, y: y0 + (y1 - y0) * t, nx, ny });
    }
    for (let i = 0; i < cornerSteps; i += 1) {
      const a = ((a0 + (90 * i) / cornerSteps) * Math.PI) / 180;
      points.push({ x: cx + radius * Math.cos(a), y: cy + radius * Math.sin(a), nx: Math.cos(a), ny: Math.sin(a) });
    }
  }
  return points;
}

/**
 * A chipped cell's silhouette: the rounded square, faintly rough all round,
 * with two or three flat-bottomed bites (tapered ones melted under the glass).
 */
function chippedEdge(cell: Cell) {
  const next = purposeRandom(cell.column, cell.row, 7);
  const points = outline(ORIGIN + cell.column * PITCH, ORIGIN + cell.row * PITCH, CELL, RADIUS);
  const chips = Array.from({ length: 2 + Math.floor(next() * 2) }, () => ({
    at: Math.floor(next() * points.length),
    half: 1 + Math.floor(next() * 2),
    depth: 3.5 + next() * 3,
  }));
  const depths = points.map((_, i) => {
    let depth = next() * 0.2;
    for (const chip of chips) {
      const away = Math.min(Math.abs(i - chip.at), points.length - Math.abs(i - chip.at));
      if (away <= chip.half) depth = Math.max(depth, chip.depth);
    }
    return depth;
  });
  const cut = points.map((p, i) => ({ x: p.x - p.nx * depths[i], y: p.y - p.ny * depths[i] }));
  return { path: `M${cut.map((p) => `${n(p.x)} ${n(p.y)}`).join("L")}Z`, cut, depths };
}

/** A cell as its layer draws it: a rounded square, or its chipped outline. */
function cellShape(cell: Cell, fill = cell.fill): string {
  if (finishOf(cell) === "chipped") return shape("path", { d: chippedEdge(cell).path, fill });
  return shape("rect", { x: ORIGIN + cell.column * PITCH, y: ORIGIN + cell.row * PITCH, width: CELL, height: CELL, rx: RADIUS, fill });
}

/** The face a finish marks: the keycap's top, inset from the lip. */
function faceOf(cell: Cell) {
  const inset = 8;
  return {
    x: ORIGIN + cell.column * PITCH + inset,
    y: ORIGIN + cell.row * PITCH + inset - 3,
    size: CELL - 2 * inset,
    radius: RADIUS - inset + 1,
  };
}

/** The polished streaks and chipped-edge glints, drawn with the detail. */
function finishMarks(cells: Cell[]): string[] {
  const marks: string[] = [];
  for (const cell of cells.filter((c) => c.layer === c.top)) {
    const finish = finishOf(cell);
    const face = faceOf(cell);
    const next = purposeRandom(cell.column, cell.row, 11);
    if (finish === "polished") {
      // A clean diagonal streak and a sharp pin of light.
      const id = `polish-${cell.column}-${cell.row}`;
      const offset = face.size * (0.18 + next() * 0.3);
      marks.push(
        `<clipPath id="${id}">${shape("rect", { x: face.x, y: face.y, width: face.size, height: face.size, rx: face.radius })}</clipPath>`,
        shape("path", {
          d: `M${n(face.x + offset)} ${n(face.y)}l14 0l-${n(face.size * 0.55)} ${n(face.size)}l-14 0z`,
          fill: LIGHT,
          "fill-opacity": 0.16,
          "clip-path": `url(#${id})`,
        }),
        shape("path", {
          d: `M${n(face.x + offset + 20)} ${n(face.y)}l4 0l-${n(face.size * 0.55)} ${n(face.size)}l-4 0z`,
          fill: LIGHT,
          "fill-opacity": 0.12,
          "clip-path": `url(#${id})`,
        }),
        shape("circle", { cx: face.x + face.size * (0.68 + next() * 0.12), cy: face.y + face.size * 0.2, r: 2.2, fill: LIGHT, "fill-opacity": 0.85 }),
      );
    } else if (finish === "chipped") {
      // Light catches the broken faces of each chip.
      const { cut, depths } = chippedEdge(cell);
      cut.forEach((p, i) => {
        const j = (i + 1) % cut.length;
        if (depths[i] > 1.6 && depths[j] > 1.6) {
          marks.push(
            shape("path", {
              d: `M${n(p.x)} ${n(p.y)}L${n(cut[j].x)} ${n(cut[j].y)}`,
              stroke: LIGHT,
              "stroke-opacity": 0.5,
              "stroke-width": 1.1,
              "stroke-linecap": "round",
            }),
          );
        }
      });
    }
  }
  return marks;
}

/** White frosted faces on transparency: where the grain may show. */
function frostMaskSvg(cells: Cell[]): string {
  const faces = cells
    .filter((cell) => cell.layer === cell.top && finishOf(cell) === "frosted")
    .map((cell) => {
      const face = faceOf(cell);
      return shape("rect", { x: face.x - 4, y: face.y - 3, width: face.size + 8, height: face.size + 8, rx: face.radius + 4, fill: LIGHT });
    });
  return [SVG_OPEN, ...onBoard(faces).map((line) => `  ${line}`), "</svg>", ""].join("\n");
}

/**
 * The frost layer: the grain tiled over a 2x canvas and kept only on frosted
 * faces. Icon Composer places it at half scale, so it lands on the canvas.
 */
function writeFrost(cells: Cell[], grain: string, out: string): void {
  const mask = `${out}.mask.svg`;
  const maskPng = `${out}.mask.png`;
  writeFileSync(mask, frostMaskSvg(cells));
  run("rsvg-convert", ["--width", String(2 * CANVAS), "--height", String(2 * CANVAS), "--output", maskPng, mask]);
  run("magick", [
    "-size", `${2 * CANVAS}x${2 * CANVAS}`, `tile:${grain}`,
    "-channel", "A", "-evaluate", "multiply", String(FROST_OPACITY), "+channel",
    maskPng, "-compose", "DstIn", "-composite",
    // No timestamps, so regenerating leaves the PNG byte for byte the same.
    "-strip", "-define", "png:exclude-chunks=date,time", "-define", "png:compression-level=9",
    out,
  ]);
  rmSync(mask);
  rmSync(maskPng);
}

// --- Half-built block --------------------------------------------------------
//
// The right leg's missing cell is a block still being stacked from 4x4
// micro-cells, bottom up, inside a faint outline of the block to come.

const HALF_BUILT = { column: 5, row: 3 };
/**
 * The block being rebuilt is one of the mark's tinted ones (sky): the living
 * mark's blocks carry their tints wherever the elves move them, and it puts
 * a colour down the right leg.
 */
const BUILD_TINT = "#4397FF";
const STACKED = ["....", ".#..", "###.", "####"];
const MICRO_GAP = 4;
const MICRO_CELL = (CELL - 3 * MICRO_GAP) / 4;

function stackedCells() {
  const cells: { x: number; y: number }[] = [];
  STACKED.forEach((line, r) =>
    [...line].forEach((letter, c) => {
      if (letter !== "#") return;
      cells.push({
        x: ORIGIN + HALF_BUILT.column * PITCH + c * (MICRO_CELL + MICRO_GAP),
        y: ORIGIN + HALF_BUILT.row * PITCH + r * (MICRO_CELL + MICRO_GAP),
      });
    }),
  );
  return cells;
}

function buildShapes(): string[] {
  return stackedCells().map((m) => shape("rect", { x: m.x, y: m.y, width: MICRO_CELL, height: MICRO_CELL, rx: 5, fill: BUILD_TINT }));
}

/** The outline still to fill, and a lit top edge on each placed micro-cell. */
function buildMarks(): string[] {
  const x = ORIGIN + HALF_BUILT.column * PITCH;
  const y = ORIGIN + HALF_BUILT.row * PITCH;
  return [
    shape("rect", {
      x: x + 1,
      y: y + 1,
      width: CELL - 2,
      height: CELL - 2,
      rx: RADIUS,
      fill: "none",
      stroke: LAYERS["pi-mono"].fill,
      "stroke-opacity": 0.2,
      "stroke-width": 1.8,
      "stroke-dasharray": "2.5 5.5",
      "stroke-linecap": "round",
    }),
    ...stackedCells().flatMap((m) => [
      shape("rect", { x: m.x + 3, y: m.y + 2.5, width: MICRO_CELL - 6, height: 2.5, rx: 1.2, fill: LIGHT, "fill-opacity": 0.35 }),
      shape("rect", { x: m.x + 2, y: m.y + MICRO_CELL - 3.5, width: MICRO_CELL - 4, height: 2, rx: 1, fill: DARK, "fill-opacity": 0.14 }),
    ]),
  ];
}

// --- Elves -----------------------------------------------------------------
//
// The living mark's two elves, frozen mid-job: an orange builder by the
// half-built block with his hammer up, and a green fairy zipping in with a
// trail of sparkles. A little blue whale swims in the
// bottom corner. Micro-pixel sprites, each drawn facing right (dir -1
// mirrors it); every letter is a colour in the sprite's palette, and an `e`
// is an eye whose pupil is drawn flat above the glass.

interface Sprite {
  rows: string[];
  pitch: number;
  size: number;
  palette: Record<string, string>;
}

const SPRITES = {
  // In Oppi's own colours: floppy amber cap, coral tunic, periwinkle shield,
  // and a hammer for the next block. A nod to adventure games, not any one
  // character.
  builder: {
    rows: ["hhh.....", ".hhhh...", "..hhhhhm", "..aaaaam", "..kekekx", "..kkkkkx", ".dtttkkx", ".dtttt..", "..tttt..", "..b..b.."],
    pitch: 85 / 15,
    size: 4.94,
    palette: { h: "#F5A02C", a: "#A8744A", k: "#F3D2B3", e: "#F3D2B3", t: "#F05A2D", d: "#86A7FF", m: "#E6ECF8", x: "#B07A4F", b: "#8A5A3C" },
  },
  // A bright orb on two wings: the mark's little dot, with wings, in a soft
  // green (the mark has no green of its own).
  fairy: {
    rows: ["gg.....gg", "ggg.o.ggg", ".g.ooo.g.", "...ooo...", "....o...."],
    pitch: 5.8,
    size: 5,
    palette: { g: "#5FD98E", o: "#EAFFF1" },
  },
  // A little blue whale with a spout.
  whale: {
    rows: ["........s.s", ".........s.", "t...wwwww..", "tt.wwwwwew.", ".twwwwwwwww", "...bbbbbbb."],
    pitch: 4.6,
    size: 4,
    palette: { s: "#BFE3FF", t: "#3D8CF0", w: "#3D8CF0", e: "#3D8CF0", b: "#BFE3FF" },
  },
} satisfies Record<string, Sprite>;

/**
 * Sprites draw this much larger than their pixel pitch says, so the elves
 * read as figures, not specks, at Home Screen size.
 */
const ELF_SCALE = 1.18;

const ELVES: { sprite: keyof typeof SPRITES; column: number; row: number; dir: -1 | 1 }[] = [
  { sprite: "builder", column: 6.3, row: 3, dir: -1 },
  { sprite: "fairy", column: 3.7, row: 2.35, dir: 1 },
  { sprite: "whale", column: 0.75, row: 5.95, dir: 1 },
];

interface Pixel {
  x: number;
  y: number;
  size: number;
  letter: string;
}

const centre = (column: number, row: number) => ({ x: ORIGIN + column * PITCH + CELL / 2, y: ORIGIN + row * PITCH + CELL / 2 });

function elfPixels(elf: (typeof ELVES)[number]): Pixel[] {
  const sprite: Sprite = SPRITES[elf.sprite];
  const pitch = sprite.pitch * ELF_SCALE;
  const size = sprite.size * ELF_SCALE;
  const at = centre(elf.column, elf.row);
  const width = Math.max(...sprite.rows.map((r) => r.length));
  const out: Pixel[] = [];
  sprite.rows.forEach((line, r) =>
    [...line].forEach((letter, c) => {
      if (letter === ".") return;
      const column = elf.dir === 1 ? c : width - 1 - c;
      out.push({
        x: at.x + (column - width / 2) * pitch + (pitch - size) / 2,
        y: at.y + (r - sprite.rows.length / 2) * pitch + (pitch - size) / 2,
        size,
        letter,
      });
    }),
  );
  return out;
}

function pixelRect(p: Pixel, fill: string, opacity = 1): string {
  return shape("rect", { x: p.x, y: p.y, width: p.size, height: p.size, rx: p.size * 0.22, fill, "fill-opacity": opacity });
}

function elfShapes(): string[] {
  return ELVES.flatMap((elf) => {
    const palette: Record<string, string> = SPRITES[elf.sprite].palette;
    return elfPixels(elf).map((p) => pixelRect(p, palette[p.letter]));
  });
}

/** Pupils, and a small lit top edge on every pixel, flat above the glass. */
function elfDetailMarks(): string[] {
  return ELVES.flatMap((elf) =>
    elfPixels(elf).map((p) =>
      p.letter === "e"
        ? pixelRect({ ...p, x: p.x + p.size * 0.18, y: p.y + p.size * 0.1, size: p.size * 0.64 }, DARK, 0.9)
        : shape("rect", {
            x: p.x + p.size * 0.16,
            y: p.y + p.size * 0.13,
            width: p.size * 0.68,
            height: p.size * 0.21,
            rx: p.size * 0.1,
            fill: LIGHT,
            "fill-opacity": 0.5,
          }),
    ),
  );
}

/** Soft light behind each figure, so it stands out from the dark at small sizes. */
const ELF_GLOWS = [
  '<radialGradient id="builder-glow"><stop offset="0" stop-color="#FFC98A" stop-opacity="0.32"/><stop offset="1" stop-color="#FFC98A" stop-opacity="0"/></radialGradient>',
  '<radialGradient id="fairy-glow"><stop offset="0" stop-color="#6FE3A0" stop-opacity="0.7"/><stop offset="1" stop-color="#6FE3A0" stop-opacity="0"/></radialGradient>',
  '<radialGradient id="whale-glow"><stop offset="0" stop-color="#9CC8FF" stop-opacity="0.28"/><stop offset="1" stop-color="#9CC8FF" stop-opacity="0"/></radialGradient>',
];

/** A four-pointed twinkle. */
function twinkle(x: number, y: number, r: number, opacity: number): string {
  const w = r * 0.28;
  const points = [
    [x, y - r], [x + w, y - w], [x + r, y], [x + w, y + w], [x, y + r], [x - w, y + w], [x - r, y], [x - w, y - w],
  ];
  return shape("path", { d: `M${points.map(([px, py]) => `${n(px)} ${n(py)}`).join("L")}Z`, fill: "#9CF2BF", "fill-opacity": opacity });
}

/**
 * Glow behind every figure, a curl of sparkles behind the fairy, and bubbles
 * behind the whale: the only motion a still icon can show.
 */
function motionMarks(): string[] {
  return ELVES.flatMap((elf) => {
    const c = centre(elf.column, elf.row);
    if (elf.sprite === "fairy") {
      const reach = 22 * ELF_SCALE;
      const sparkles = [
        [1.0, -0.35, 5.5, 0.9],
        [1.75, 0.15, 3.6, 0.68],
        [2.4, -0.2, 4.2, 0.5],
        [3.05, 0.35, 2.6, 0.34],
        [3.6, 0.05, 2, 0.2],
      ].map(([back, rise, r, o]) => twinkle(c.x - elf.dir * back * reach, c.y + rise * reach, r * 0.93 * ELF_SCALE, o));
      return [shape("circle", { cx: c.x, cy: c.y + 3, r: 32 * ELF_SCALE, fill: "url(#fairy-glow)" }), ...sparkles];
    }
    const glow = shape("circle", { cx: c.x, cy: c.y, r: 35 * ELF_SCALE, fill: `url(#${elf.sprite}-glow)` });
    if (elf.sprite === "whale") {
      const bubbles = [
        [-1.25, -0.2, 4.2, 0.5],
        [-1.7, -0.55, 3, 0.36],
        [-2.05, -0.95, 2.1, 0.24],
      ].map(([dx, dy, r, o]) =>
        shape("circle", { cx: c.x + elf.dir * dx * 20 * ELF_SCALE, cy: c.y + dy * 20 * ELF_SCALE, r, fill: "none", stroke: "#BFE3FF", "stroke-opacity": o, "stroke-width": 1.6 }),
      );
      return [glow, ...bubbles];
    }
    return [glow];
  });
}

// --- Layers ------------------------------------------------------------------

const SVG_OPEN = `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${CANVAS} ${CANVAS}" width="${CANVAS}" height="${CANVAS}">`;

/**
 * The board is drawn on its 8x8 grid and then scaled about the canvas centre,
 * so the π fills more of the tile at Home Screen size while its corners stay
 * well inside the squircle (about 17% margin at 1.18).
 */
const BOARD_SCALE = 1.18;

function onBoard(body: string[]): string[] {
  const c = CANVAS / 2;
  return [`<g transform="translate(${c} ${c}) scale(${BOARD_SCALE}) translate(-${c} -${c})">`, ...body.map((line) => `  ${line}`), "</g>"];
}

function layerFile(name: LayerName): string {
  return `${LAYER_NAMES.indexOf(name) + 1}-${name}.svg`;
}

/** The layers beyond the cells, numbered after them. */
const DETAIL_FILE = `${LAYER_NAMES.length + 1}-detail.svg`;
const BUILD_FILE = `${LAYER_NAMES.length + 2}-build.svg`;
const MOTION_FILE = `${LAYER_NAMES.length + 3}-motion.svg`;
const ELVES_FILE = `${LAYER_NAMES.length + 4}-elves.svg`;
const ELF_DETAIL_FILE = `${LAYER_NAMES.length + 5}-elf-detail.svg`;

function svgLayer(title: string, description: string, body: string[], defs: string[] = []): string {
  return [
    SVG_OPEN,
    `  <title>${title}</title>`,
    `  <desc>${description}</desc>`,
    ...(defs.length ? ["  <defs>", ...defs.map((line) => `    ${line}`), "  </defs>"] : []),
    ...onBoard(body).map((line) => `  ${line}`),
    "</svg>",
    "",
  ].join("\n");
}

function layerSvg(name: LayerName, cells: Cell[]): string {
  const shapes = cells.filter((cell) => cell.layer === name).map((cell) => `  ${cellShape(cell)}`);
  return svgLayer(`Oppi icon ${name}`, LAYERS[name].description, [`<g opacity="${LAYERS[name].opacity}">`, ...shapes, "</g>"]);
}

/**
 * The marks live in their own layer above the cells. Icon Composer replaces
 * the color of a filled layer, so shading drawn into such a layer would be
 * lost; a separate layer also keeps each cell's glass rim clean.
 */
function detailSvg(marks: string[]): string {
  return svgLayer("Oppi icon detail", "keycap shading, glyphs and finishes drawn over the cells", marks, MARK_DEFS);
}

/** Reads `space:r,g,b,a` or `space:gray,a`; the color space is ignored. */
function svgStop(offset: number, composerColor: string): string {
  const numbers = composerColor.slice(composerColor.indexOf(":") + 1).split(",").map(Number);
  const [r, g, b, a] = numbers.length === 2 ? [numbers[0], numbers[0], numbers[0], numbers[1]] : numbers;
  const channel = (value: number) => Math.round(Math.min(1, Math.max(0, value)) * 255);
  return `<stop offset="${offset}" stop-color="rgb(${channel(r)},${channel(g)},${channel(b)})" stop-opacity="${a}"/>`;
}

/**
 * A flat stand-in for the rendered icon: every layer on the background, back
 * to front, with each Icon Composer gradient fill drawn as a plain SVG
 * gradient and the frost layer at canvas size. No glass, no blend modes.
 */
function previewSvg(cells: Cell[], marks: string[]): string {
  const gradients: string[] = [];
  const groups: string[] = [];
  for (const name of LAYER_NAMES) {
    const style = LAYERS[name];
    const gradient = Array.isArray(style.composerFill) ? (style.composerFill as Gradient) : undefined;
    if (gradient) {
      gradients.push(
        `    <linearGradient id="${name}" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="${CANVAS * GRADIENT_END}">`,
        `      ${svgStop(0, gradient[0])}`,
        `      ${svgStop(1, gradient[1])}`,
        "    </linearGradient>",
      );
    }
    groups.push(
      `  <g id="${name}" opacity="${gradient ? 1 : style.opacity}">`,
      ...cells.filter((cell) => cell.layer === name).map((cell) => `    ${cellShape(cell, gradient ? `url(#${name})` : cell.fill)}`),
      "  </g>",
    );
  }
  const group = (id: string, body: string[], opacity = 1) => [`  <g id="${id}" opacity="${opacity}">`, ...body.map((line) => `    ${line}`), "  </g>"];
  groups.push(...group("build", buildShapes(), LAYERS["pi-mono"].opacity), ...group("detail", marks));
  const elves = [...group("motion", motionMarks()), ...group("elves", elfShapes()), ...group("elf-detail", elfDetailMarks())];
  return [
    SVG_OPEN,
    "  <title>Oppi icon preview</title>",
    "  <desc>All Icon Composer layers flattened onto the background, without Liquid Glass.</desc>",
    "  <defs>",
    '    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">',
    '      <stop offset="0" stop-color="#1B1B25"/>',
    '      <stop offset="1" stop-color="#0C0C12"/>',
    "    </linearGradient>",
    ...gradients,
    ...MARK_DEFS.map((line) => `    ${line}`),
    ...ELF_GLOWS.map((line) => `    ${line}`),
    "  </defs>",
    `  <rect width="${CANVAS}" height="${CANVAS}" fill="url(#bg)"/>`,
    ...onBoard(groups),
    // The frost PNG is already drawn at the board's scale.
    ...group("frost", [shape("image", { href: FROST_FILE, width: CANVAS, height: CANVAS })]),
    ...onBoard(elves),
    "</svg>",
    "",
  ].join("\n");
}

function composerFill(fill: Gradient | "automatic") {
  if (fill === "automatic") return "automatic";
  return {
    "linear-gradient": [...fill],
    orientation: { start: { x: 0.5, y: 0 }, stop: { x: 0.5, y: GRADIENT_END } },
  };
}

// Every layer is registered to the canvas; cell positions live in LAYOUT.
const REGISTERED = { scale: 1, "translation-in-points": [0, 0] };
const FLAT = { shadow: { kind: "neutral", opacity: 0 }, translucency: { enabled: false, value: 0 } };

function layerEntry(name: LayerName) {
  const style = LAYERS[name];
  return {
    ...(style.blendMode ? { "blend-mode": style.blendMode } : {}),
    ...(style.composerFill ? { fill: composerFill(style.composerFill) } : {}),
    glass: true,
    hidden: false,
    "image-name": layerFile(name),
    name,
    position: REGISTERED,
  };
}

function plainLayer(file: string, name: string, glass: boolean, position: unknown = REGISTERED) {
  return { glass, hidden: false, "image-name": file, name, position };
}

function iconDocument() {
  return {
    fill: { "automatic-gradient": "srgb:0.06667,0.06667,0.09412,1.00000" },
    // The first group is the frontmost. actool allows at most four, so a
    // group holds layers that share its shadow and translucency.
    groups: [
      {
        // The figures are glass; their pupils, pixel edges, glow, sparkles
        // and bubbles are flat marks on and behind them.
        layers: [
          plainLayer(ELF_DETAIL_FILE, "elf-detail", false),
          plainLayer(ELVES_FILE, "elves", true),
          plainLayer(MOTION_FILE, "motion", false),
        ],
        // Opaque and well shadowed, so the elves stay bright figures when small.
        shadow: { kind: "neutral", opacity: 0.4 },
        translucency: { enabled: false, value: 0 },
      },
      {
        // Not glass: the marks and grain are shading on the cells, not objects
        // of their own. The frost PNG is drawn at 2x and placed at half scale.
        layers: [
          plainLayer(DETAIL_FILE, "detail", false),
          plainLayer(FROST_FILE, "frost", false, { scale: 0.5, "translation-in-points": [0, 0] }),
        ],
        ...FLAT,
      },
      {
        layers: [layerEntry("growth"), plainLayer(BUILD_FILE, "build", true), layerEntry("pi-mono")],
        shadow: { kind: "neutral", opacity: 0.46 },
        translucency: { enabled: true, value: 0.32 },
      },
      {
        layers: [layerEntry("warm-detail"), layerEntry("sparks")],
        shadow: { kind: "neutral", opacity: 0.36 },
        translucency: { enabled: false, value: 0 },
      },
    ],
    "supported-platforms": { circles: ["watchOS"], squares: "shared" },
  };
}

function meta(cells: Cell[], richness: Richness) {
  return {
    generator: "clients/apple/icon-layers/generate.ts",
    seed: SEED,
    richness,
    canvas: CANVAS,
    grid: { columns: GRID, rows: GRID, cell: CELL, gap: GAP, radius: RADIUS, origin: ORIGIN },
    layout: LAYOUT,
    halfBuilt: `${HALF_BUILT.column},${HALF_BUILT.row}`,
    glyphs: CELL_GLYPHS,
    finishes: CELL_FINISHES,
    elves: ELVES,
    layers: LAYER_NAMES.map((name) => ({
      file: layerFile(name),
      name,
      description: LAYERS[name].description,
      opacity: LAYERS[name].opacity,
      cells: cells.filter((cell) => cell.layer === name).map((cell) => `${cell.column},${cell.row}`),
    })),
  };
}

function json(value: unknown): string {
  return `${JSON.stringify(value, null, 2)}\n`;
}

function run(command: string, args: string[]): void {
  const result = spawnSync(command, args, { encoding: "utf8" });
  if (result.error || result.status !== 0) {
    throw new Error(`${command} failed: ${result.error?.message ?? result.stderr}`);
  }
}

function ictoolPath(): string {
  const developerDir = spawnSync("xcode-select", ["-p"], { encoding: "utf8" }).stdout.trim();
  const path = resolve(developerDir, "../Applications/Icon Composer.app/Contents/Executables/ictool");
  if (!existsSync(path)) throw new Error(`Icon Composer's ictool not found at ${path}`);
  return path;
}

/** Empties a generated directory so a renamed layer leaves nothing behind. */
function resetDirectory(path: string): void {
  mkdirSync(path, { recursive: true });
  for (const entry of readdirSync(path)) rmSync(join(path, entry), { recursive: true });
}

function main(): void {
  const [richnessArgument, scratchDir] = process.argv.slice(2);
  const richness = Number(richnessArgument ?? RICHNESS) as Richness;
  if (![1, 2, 3].includes(richness)) throw new Error(`richness must be 1, 2 or 3, not "${richnessArgument}"`);

  const repo = resolve(import.meta.dir, "../../..");
  const apple = join(repo, "clients/apple");
  const iconDocumentDir = scratchDir ? resolve(scratchDir) : join(apple, "Oppi/Resources/AppIcon.icon");
  const assetsDir = join(iconDocumentDir, "Assets");
  const sourceDir = join(apple, "icon-layers");
  const flatPng = join(apple, "Oppi/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png");
  const readmePng = join(repo, "docs/images/app-icon.png");

  const cells = parseLayout(LAYOUT);
  const marks = [...markGroups(cells, richness), ...finishMarks(cells), ...buildMarks()];
  const files = new Map(LAYER_NAMES.map((name) => [layerFile(name), layerSvg(name, cells)]));
  files.set(DETAIL_FILE, detailSvg(marks));
  files.set(BUILD_FILE, svgLayer("Oppi icon half-built block", "micro-cells stacked into the right leg's missing block", [`<g opacity="${LAYERS["pi-mono"].opacity}">`, ...buildShapes(), "</g>"]));
  files.set(MOTION_FILE, svgLayer("Oppi icon motion", "glow behind the figures, the fairy's sparkles and the whale's bubbles", motionMarks(), ELF_GLOWS));
  files.set(ELVES_FILE, svgLayer("Oppi icon elves", "the builder, the fairy and the whale, in micro-pixels", elfShapes()));
  files.set(ELF_DETAIL_FILE, svgLayer("Oppi icon elf detail", "pupils and lit pixel edges over the elves", elfDetailMarks()));

  resetDirectory(assetsDir);
  for (const [file, svg] of files) writeFileSync(join(assetsDir, file), svg);
  writeFrost(cells, join(sourceDir, FROST_GRAIN), join(assetsDir, FROST_FILE));
  writeFileSync(join(iconDocumentDir, "icon.json"), json(iconDocument()));
  if (scratchDir) {
    console.log(`Wrote the richness ${richness} icon to ${iconDocumentDir}.`);
    return;
  }

  // The source copies: every layer, the frost, and a flat preview of them all.
  for (const entry of readdirSync(sourceDir)) {
    if (/^\d+-.+\.svg$/.test(entry) || entry === FROST_FILE) rmSync(join(sourceDir, entry));
  }
  for (const [file, svg] of files) writeFileSync(join(sourceDir, file), svg);
  copyFileSync(join(assetsDir, FROST_FILE), join(sourceDir, FROST_FILE));
  writeFileSync(join(sourceDir, "meta.json"), json(meta(cells, richness)));
  const previewPath = join(sourceDir, "preview-combined.svg");
  writeFileSync(previewPath, previewSvg(cells, marks));

  // Flat fallback for systems that do not read the Icon Composer document.
  run("rsvg-convert", ["--width", String(CANVAS), "--height", String(CANVAS), "--output", flatPng, previewPath]);
  // The README shows the icon as the system draws it, at 128 pt.
  run(ictoolPath(), [
    iconDocumentDir,
    "--export-image",
    "--output-file",
    readmePng,
    "--platform",
    "iOS",
    "--rendition",
    "Default",
    "--width",
    "512",
    "--height",
    "512",
    "--scale",
    "1",
  ]);
  console.log(`Generated ${cells.length} cells on a ${GRID}x${GRID} grid.`);
}

main();
