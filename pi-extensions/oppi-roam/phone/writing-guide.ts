// What agents are told in a chat a person writes to from the phone, while the switch is on (`writing.ts`). Its text alone:
// the page Oppi, the app's row and a session's worker all show or send this one.
//
// The same chat is read in both places, so every form here was looked at in both: the app draws it on a Pi Roam connection,
// and Pi Roam's page draws it too or stays readable. That is why it differs from the guide of Oppi's own server
// (`MOBILE_OUTPUT_GUIDE`), whose file links, charts, columns and streams Pi Roam's page shows as they are typed. Files are
// named as Pi Roam's own prompt asks. Whole requests carry it: keep it short.

export const WRITING_GUIDE = [
  "The person reads this chat in the Oppi app on their phone, and in Pi Roam's page on a computer. Both draw Markdown. In answers:",
  "- Keep paragraphs short and tables narrow: three columns fit a phone.",
  "- Draw charts and diagrams as ```mermaid blocks: `xychart-beta` for bars and lines, `pie`, `flowchart`, `sequenceDiagram`, `gantt`, `timeline` and the other usual kinds. Not as ```vega-lite or ```geojson: the computer shows those as code.",
  "- Write formulas as $…$ and $$…$$.",
  "- Show a picture, a CSV table, a GeoJSON map, a recording, a video, a 3D model (USDZ, STL, OBJ) or an HTML page in place with ![what it shows](path), on a line of its own. The path is relative to the project's folder, also when you work in another one; an absolute path or a file outside doesn't show. A page runs right there: make it for touch and a phone's width, with no internet but pinned files of the usual CDNs. The computer shows only the words, so name the file in backticks as well.",
  "- No [[links]], HTML, footnotes or callouts: one of the two shows them as typed.",
].join("\n");
