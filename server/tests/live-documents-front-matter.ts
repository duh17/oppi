/**
 * A live document's front matter, as `protocol/live-documents.json` holds it
 * (`document.frontMatter`): the limit, the two things said about a `controls` block as a whole,
 * and documents with what is read from each.
 *
 * Two readers read front matter and must agree: the app's (`LiveDocumentYAML`, over its
 * tree-sitter YAML grammar) and the checker's (`server/src/view-check/controls.ts`, over the text).
 * Each is tested against every case here (`LiveDocumentContractTests`, `check-view.test.ts`),
 * so a document the checker passes is one the app reads the same way. Add the case first when
 * either reader changes.
 */

/** What both readers make of one control. */
interface ReadControl {
  name: string;
  type: "range" | "period" | "pick";
  /** What it opens at; null sends nothing. */
  default: string | null;
  /** The values it offers, as written; a picker's `all` and its source's rows are not among them. */
  options: string[];
  from?: string;
  all?: string;
}

interface FrontMatterCase {
  name: string;
  /** The YAML between the `---` lines. */
  yaml: string;
  /** Null for a document that is not a live document: it draws as it is written. */
  reads: null | { controls: ReadControl[]; problems: string[] };
}

const MAX_BYTES = 4096;
const OUTSIDE = "controls: written in YAML a live document does not read";
const INLINE = "controls: write each control on its own line under it";

const yaml = (...lines: string[]): string => `${lines.join("\n")}\n`;
const oneHour: ReadControl = { name: "range", type: "range", default: "1h", options: ["1h"] };
/** A `controls` block that is YAML, and a mapping, but written in more of YAML than is read. */
const outside = (name: string, ...lines: string[]): FrontMatterCase => ({
  name,
  yaml: yaml(...lines),
  reads: { controls: [], problems: [OUTSIDE] },
});
const notLive = (name: string, ...lines: string[]): FrontMatterCase => ({
  name,
  yaml: yaml(...lines),
  reads: null,
});

const CASES: FrontMatterCase[] = [
  {
    name: "one control per line, in braces",
    yaml: yaml(
      "title: Usage",
      "# what the page reads",
      "controls:",
      "  range:  {type: range, default: 7d, options: [24h, 7d, all]}",
      "  period: {type: period, options: [1h, 1d]}  # auto is always offered",
      '  model:  {type: pick, from: "datasource:usage/models.csv?top=5", value: id, title: name, all: All models}',
      "  top:    {type: pick, options: [5, 10], default: 10}",
    ),
    reads: {
      controls: [
        { name: "range", type: "range", default: "7d", options: ["24h", "7d", "all"] },
        { name: "period", type: "period", default: "auto", options: ["auto", "1h", "1d"] },
        {
          name: "model",
          type: "pick",
          default: null,
          options: [],
          from: "datasource:usage/models.csv?top=5",
          all: "All models",
        },
        { name: "top", type: "pick", default: "10", options: ["5", "10"] },
      ],
      problems: [],
    },
  },
  {
    name: "a control as indented lines, a list as items",
    yaml: yaml(
      "controls:",
      "  range:",
      "    type: range",
      "    default: 24h",
      "    options:",
      "      - 1h",
      "      - 24h",
      "  period:",
      "    type: period",
      "    options: [5m, 1h]",
      "  model:",
      "    type: pick",
      "    options:",
      "    - opus   # items may stand under their key",
      '    - "haiku 4"',
      "    all: Every model",
    ),
    reads: {
      controls: [
        { name: "range", type: "range", default: "24h", options: ["1h", "24h"] },
        { name: "period", type: "period", default: "auto", options: ["auto", "5m", "1h"] },
        {
          name: "model",
          type: "pick",
          default: null,
          options: ["opus", "haiku 4"],
          all: "Every model",
        },
      ],
      problems: [],
    },
  },
  {
    name: "a value is text as written, whatever YAML would make of it",
    yaml: yaml(
      "controls:",
      "  top: {type: pick, default: 1.0, options: [5, 1.0, 0x10, 010, 1e3, true, ~, null, 2026-11-28, -5, +5, .5]}",
    ),
    reads: {
      controls: [
        {
          name: "top",
          type: "pick",
          default: "1.0",
          options: [
            "5",
            "1.0",
            "0x10",
            "010",
            "1e3",
            "true",
            "~",
            "null",
            "2026-11-28",
            "-5",
            "+5",
            ".5",
          ],
        },
      ],
      problems: [],
    },
  },
  {
    name: "quoted text holds anything, with YAML's escapes",
    yaml: yaml(
      "controls:",
      '  who: {type: pick, default: "a: b, #1", options: ["a: b, #1", \'it\'\'s {here}\', "tab\\there \\u00e9 \\"q\\" \\x41", ""]}',
    ),
    reads: {
      controls: [
        {
          name: "who",
          type: "pick",
          default: "a: b, #1",
          options: ["a: b, #1", "it's {here}", 'tab\there é "q" A', ""],
        },
      ],
      problems: [],
    },
  },
  {
    name: "plain text in any language",
    yaml: yaml("controls:", "  who: {type: pick, options: [Äiti, 全部, a-b c], all: Kaikki ✓}"),
    reads: {
      controls: [
        {
          name: "who",
          type: "pick",
          default: null,
          options: ["Äiti", "全部", "a-b c"],
          all: "Kaikki ✓",
        },
      ],
      problems: [],
    },
  },
  {
    name: "the other keys may be any YAML; comments, blank lines and unread keys are passed over",
    yaml: yaml(
      "aliases: &names [a, b]",
      "description: |",
      "  Any YAML",
      "  may stand in the other keys.",
      "nested: {deep: [1, [2, {three: *names}]]}",
      "",
      "controls :   # the bar",
      "    # the window",
      "",
      "    range: {type: range, options: [ 1h , 24h, ], default: 24h, }   # opens at a day",
      "    label : {type: pick, options: [a], label: Unread}",
      "tags:",
      "  - live",
    ),
    reads: {
      controls: [
        { name: "range", type: "range", default: "24h", options: ["1h", "24h"] },
        { name: "label", type: "pick", default: "a", options: ["a"] },
      ],
      problems: [],
    },
  },
  {
    name: "carriage returns end lines too",
    yaml: "controls:\r\n  range: {type: range, options: [1h]}\r\n",
    reads: { controls: [oneHour], problems: [] },
  },
  {
    name: "a picker from a source opens at what is written, and its own options are not read",
    yaml: yaml(
      "controls:",
      '  session: {type: pick, from: "datasource:usage/sessions.csv", default: s1, options: [ignored]}',
      '  model: {type: pick, from: "datasource:usage/models.csv"}',
    ),
    reads: {
      controls: [
        {
          name: "session",
          type: "pick",
          default: "s1",
          options: [],
          from: "datasource:usage/sessions.csv",
        },
        {
          name: "model",
          type: "pick",
          default: null,
          options: [],
          from: "datasource:usage/models.csv",
        },
      ],
      problems: [],
    },
  },
  {
    name: "a period always offers auto, first unless written; a range may offer all",
    yaml: yaml(
      "controls:",
      "  range: {type: range, options: [all, 7d]}",
      "  period: {type: period, options: [1h, auto]}",
      "  bucket: {type: period}",
      "  window: {type: range}",
    ),
    reads: {
      controls: [
        { name: "range", type: "range", default: "all", options: ["all", "7d"] },
        { name: "period", type: "period", default: "1h", options: ["1h", "auto"] },
        { name: "bucket", type: "period", default: "auto", options: ["auto"] },
      ],
      problems: ['control "window": it has no options'],
    },
  },
  {
    name: "a control that breaks a rule is left out and named",
    yaml: yaml(
      "controls:",
      "  Range: {type: range, options: [1h]}",
      "  kind: {type: slider}",
      "  range: {type: range, options: [1h, soon]}",
      "  period: {type: period, default: 10m, options: [1m, 5m]}",
      "  pick: {type: pick}",
      '  from: {type: pick, from: "datasource:../x.csv"}',
      '  map: {type: pick, from: "datasource:example/places.geojson"}',
      '  param: {type: pick, from: "datasource:usage/models.csv?default.range=7d"}',
      "  text: pick",
      "  list: [a, b]",
      "  none:",
      ...Array.from({ length: 7 }, (_, index) => `  c${index}: {type: pick, options: [a]}`),
    ),
    reads: {
      controls: Array.from({ length: 6 }, (_, index) => ({
        name: `c${index}`,
        type: "pick" as const,
        default: "a",
        options: ["a"],
      })),
      problems: [
        'control "Range": a control\'s name is a lowercase parameter name',
        'control "kind": its type is range, period or pick',
        'control "range": option "soon" is not a duration (1h, 24h, 7d, 3mo)',
        'control "period": its default "10m" is not one of its options',
        'control "pick": a pick needs options or from',
        'control "from": from datasource:../x.csv names no data source; write datasource:<source>/<dataset>.csv',
        'control "map": from must be a table (.csv)',
        'control "param": from datasource:usage/models.csv?default.range=7d has a parameter default.range; a parameter is a lowercase name',
        'control "text": write {type: range|period|pick, …}',
        'control "list": write {type: range|period|pick, …}',
        'control "none": write {type: range|period|pick, …}',
        'control "c6": a document has at most 6 controls',
      ],
    },
  },
  {
    name: "a name written twice keeps the first",
    yaml: yaml(
      "controls:",
      "  range: {type: range, options: [1h]}",
      "  range: {type: range, options: [7d]}",
    ),
    reads: { controls: [oneHour], problems: ['control "range": it is written twice'] },
  },
  {
    name: "a key written twice in a control",
    yaml: yaml("controls:", "  range: {type: range, type: period, options: [1h]}"),
    reads: { controls: [], problems: ['control "range": "type" is written twice'] },
  },
  {
    name: "controls in braces on the key's own line",
    yaml: yaml("controls: {range: {type: range, options: [1h]}}"),
    reads: { controls: [], problems: [INLINE] },
  },

  // Not YAML, or no mapping of controls: the document draws as it is written.
  notLive("an unclosed list is not YAML", "controls:", "  range: {type: range, options: [1h, 24h"),
  notLive("no controls key", "title: Note", "tags: [a, b]"),
  notLive("controls is a list", "controls:", "  - range"),
  notLive("controls is text", "controls: range"),
  notLive("controls is empty", "controls:", "title: Note"),
  notLive("the front matter is a list", "- controls"),
  notLive("the front matter is in braces", "{controls: {range: {type: range, options: [1h]}}}"),
  notLive(
    "controls written twice",
    "controls:",
    "  range: {type: range, options: [1h]}",
    "controls:",
    "  period: {type: period}",
  ),
  notLive(
    "an alias that names no anchor",
    "tags: *missing",
    "controls:",
    "  range: {type: range, options: [1h]}",
  ),
  notLive("a second document", "controls:", "  range: {type: range, options: [1h]}", "--- more"),
  notLive(
    "an anchor on the controls line",
    "controls: &bar",
    "  range: {type: range, options: [1h]}",
  ),
  notLive(
    "an alias for the controls",
    "base: &bar",
    "  range: {type: range, options: [1h]}",
    "controls: *bar",
  ),
  notLive(
    "an alias under the controls key",
    "base: &bar {range: {type: range, options: [1h]}}",
    "controls:",
    "  *bar",
  ),
  {
    name: "more front matter than is parsed",
    yaml: yaml(
      "controls:",
      "  range: {type: range, options: [1h]}",
      `notes: "${"x".repeat(MAX_BYTES)}"`,
    ),
    reads: null,
  },

  // YAML, and a mapping of controls, in more of YAML than a live document reads.
  outside(
    "an anchor and an alias",
    "controls:",
    "  range: &r {type: range, options: [1h]}",
    "  other: *r",
  ),
  outside("a tag", "controls:", "  range: {type: !!str range, options: [1h]}"),
  outside(
    "an anchor under the controls key",
    "controls:",
    "  &bar",
    "  range: {type: range, options: [1h]}",
  ),
  outside(
    "controls in braces under the key",
    "controls:",
    "  {range: {type: range, options: [1h]}}",
  ),
  outside("a mapping over two lines", "controls:", "  pick: {type: pick,", "    options: [a]}"),
  outside(
    "a list over two lines",
    "controls:",
    "  pick:",
    "    type: pick",
    "    options: [a,",
    "      b]",
  ),
  outside(
    "text over two lines",
    "controls:",
    "  pick:",
    "    type: pick",
    "    all: Every",
    "      one",
    "    options: [a]",
  ),
  outside(
    "a block of text",
    "controls:",
    "  pick:",
    "    type: pick",
    "    all: |",
    "      Everything",
    "    options: [a]",
  ),
  outside("a list in a list", "controls:", "  pick: {type: pick, options: [[a], b]}"),
  outside("a mapping in a list", "controls:", "  pick: {type: pick, options: [a: b]}"),
  outside(
    "a mapping in a control",
    "controls:",
    "  pick:",
    "    type: pick",
    "    options:",
    "      a: b",
  ),
  outside(
    "a list of lists as items",
    "controls:",
    "  pick:",
    "    type: pick",
    "    options:",
    "      - - a",
  ),
  outside("a control that is a list of items", "controls:", "  pick:", "    - a"),
  outside("quoted keys", "controls:", '  pick: {"type": "pick", "options": ["a"]}'),
  outside("a quoted name", "controls:", '  "pick": {type: pick, options: [a]}'),
  outside("a key that is a question", "controls:", "  ? pick", "  : {type: pick, options: [a]}"),
  outside(
    "a colon in plain text",
    "controls:",
    "  model: {type: pick, from: datasource:usage/models.csv}",
  ),
  outside("a hash in plain text", "controls:", "  pick: {type: pick, options: [a#b]}"),
  outside("no space after a colon", "controls:", "  pick: {type:pick}"),
  outside("a key alone in braces", "controls:", "  pick: {type: pick, options}"),
  outside(
    "a key without a value",
    "controls:",
    "  pick:",
    "    type: pick",
    "    default:",
    "    options: [a]",
  ),
  outside("a tab between a key and its value", "controls:", "  pick: {type:\tpick, options: [a]}"),
  outside(
    "a control's value under its name",
    "controls:",
    "  pick:",
    "    {type: pick, options: [a]}",
  ),
];

export const FRONT_MATTER = {
  /** The block between the `---` lines is read up to this many UTF-8 bytes; a longer one is not. */
  maxBytes: MAX_BYTES,
  problems: {
    /** Said in place of the controls when their YAML is more than a live document reads. */
    outside: OUTSIDE,
    /** Said of `controls: {…}` on the key's own line. */
    inline: INLINE,
    /** Said of the second control of one name, after `control "<name>": `. */
    twice: "it is written twice",
    /** Said of a control that writes one key twice. */
    keyTwice: '"{key}" is written twice',
  },
  cases: CASES,
} as const;
