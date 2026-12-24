// The page's drawings for SF Symbols, by the symbol's name: our own, in the manner of Roam's icons (a 960 grid, lines of
// 72), and Roam's own where it has one. Apple's are not for the web. A symbol without one gets the folder.

import { TerminalIcon } from "@earendil-works/pi-roam/v1/web";
import type { ComponentType, ReactNode } from "react";

const drawing = (children: ReactNode) =>
  function Drawing() {
    return (
      <svg aria-hidden fill="none" focusable="false" height={20} stroke="currentColor" strokeLinejoin="round" strokeWidth={72} viewBox="0 0 960 960" width={20}>
        {children}
      </svg>
    );
  };

const Quote = drawing(
  <>
    <path d="M180 180h600q48 0 48 48v404q0 48-48 48H444L276 822V680h-96q-48 0-48-48V228q0-48 48-48Z" />
    <path d="M436 352v72q0 72-72 96M612 352v72q0 72-72 96" strokeLinecap="round" />
  </>,
);
const Seal = drawing(
  <>
    <path d="M358 186A151 151 0 0 1 602 186A151 151 0 0 1 774 358A151 151 0 0 1 774 602A151 151 0 0 1 602 774A151 151 0 0 1 358 774A151 151 0 0 1 186 602A151 151 0 0 1 186 358A151 151 0 0 1 358 186Z" />
    <path d="M338 488l98 98 188-204" />
  </>,
);
const Game = drawing(
  <path
    d="M306 232h348c92 0 138 62 158 150l50 218c18 80-26 140-90 140-42 0-72-22-96-60l-44-70H328l-44 70c-24 38-54 60-96 60-64 0-108-60-90-140l50-218c20-88 66-150 158-150ZM304 336v62h-62v60h62v62h60v-62h62v-60h-62v-62ZM612 336a44 44 0 1 0 .1 0ZM704 432a44 44 0 1 0 .1 0Z"
    fill="currentColor"
    fillRule="evenodd"
    stroke="none"
  />,
);

/** What the picker offers, by the symbol's name, which the app draws Apple's symbol for. */
export const DRAWINGS = {
  terminal: { Drawing: TerminalIcon, title: "iconTerminal" },
  "quote.bubble": { Drawing: Quote, title: "iconQuote" },
  "checkmark.seal": { Drawing: Seal, title: "iconSeal" },
  "gamecontroller.fill": { Drawing: Game, title: "iconGame" },
} as const;

export const drawingOf = (symbol: string): ComponentType | undefined => (Object.hasOwn(DRAWINGS, symbol) ? DRAWINGS[symbol as keyof typeof DRAWINGS].Drawing : undefined);
