// Agents' pictures. They come as bytes through the page's own connection: a plain address answers 401.

import { SmartToyIcon, useAction } from "@earendil-works/pi-roam/v1/web";
import { useCallback, useEffect, useRef, useState, useSyncExternalStore } from "react";
import styles from "./agents.module.css";
import type { AgentsProps } from "./agents-view.tsx";
import type { Agent } from "./contract.ts";

/** An agent's picture; null: it has none, undefined: it is on its way. */
export type PictureOf = (agent: Pick<Agent, "id" | "picture"> | undefined) => Blob | null | undefined;

const keyOf = ({ id, picture }: Pick<Agent, "id" | "picture">) => `${id}/${picture}`;

/** The pictures of `agents`, each asked for once while its bytes stay the same. */
export function usePictures(held: AgentsProps["held"], agents: readonly Agent[] | undefined): PictureOf {
  const { see } = held.can;
  const { overlap } = useAction(held);
  const [pictures, setPictures] = useState<ReadonlyMap<string, Blob | null>>(new Map());
  const asked = useRef(new Set<string>());
  useEffect(() => {
    if (see === undefined) return;
    for (const agent of agents ?? []) {
      const key = keyOf(agent);
      if (agent.picture === null || asked.current.has(key)) continue;
      asked.current.add(key);
      void overlap((ctx) => see.picture({ agent: agent.id }, ctx)).then((result) => {
        // The next list asks again for one that didn't come.
        if (result.kind === "failed") asked.current.delete(key);
        setPictures((before) => new Map(before).set(key, result.kind === "done" ? new Blob([result.value.bytes as Uint8Array<ArrayBuffer>], { type: result.value.type }) : null));
      });
    }
  }, [see, overlap, agents]);
  return useCallback((agent) => (agent === undefined || agent.picture === null ? null : pictures.get(keyOf(agent))), [pictures]);
}

const REDUCED = "(prefers-reduced-motion: reduce)";
const onReduced = (changed: () => void) => {
  const query = matchMedia(REDUCED);
  query.addEventListener("change", changed);
  return () => query.removeEventListener("change", changed);
};

type PictureProps = {
  readonly picture: Blob | null | undefined;
  readonly size: "small" | "medium" | "large";
  /** It may move, unless the person asked for less motion. */
  readonly moves?: boolean;
};

/** Decoration: the agent's name always stands beside it. */
export function Picture({ picture, size, moves = false }: PictureProps) {
  const reduced = useSyncExternalStore(onReduced, () => matchMedia(REDUCED).matches);
  const [broken, setBroken] = useState<Blob>();
  const shown = picture === broken ? null : picture;
  const Drawn = moves && !reduced ? Moving : Still;
  return (
    <span aria-hidden="true" className={`${styles.picture} ${styles[size]}`} data-agent-picture={shown === undefined ? "loading" : shown === null ? "none" : Drawn === Moving ? "moving" : "still"}>
      {shown === null ? <SmartToyIcon /> : shown && <Drawn picture={shown} onBroken={setBroken} />}
    </span>
  );
}

type DrawnProps = { readonly picture: Blob; readonly onBroken: (picture: Blob) => void };

function Moving({ picture, onBroken }: DrawnProps) {
  const [address, setAddress] = useState<string>();
  useEffect(() => {
    const made = URL.createObjectURL(picture);
    setAddress(made);
    return () => URL.revokeObjectURL(made);
  }, [picture]);
  return address && <img alt="" src={address} onError={() => onBroken(picture)} />;
}

/** Its first frame, drawn once: an animated picture in an `img` moves also with Reduce Motion. */
function Still({ picture, onBroken }: DrawnProps) {
  const canvas = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    let current = true;
    createImageBitmap(picture).then(
      (frame) => {
        const element = canvas.current;
        if (current && element !== null) {
          const side = Math.round(element.clientWidth * devicePixelRatio);
          const from = Math.min(frame.width, frame.height);
          element.width = element.height = side;
          const draw = element.getContext("2d")!;
          draw.imageSmoothingQuality = "high";
          draw.drawImage(frame, (frame.width - from) / 2, (frame.height - from) / 2, from, from, 0, 0, side, side);
        }
        frame.close();
      },
      () => current && onBroken(picture),
    );
    return () => {
      current = false;
    };
  }, [picture, onBroken]);
  return <canvas ref={canvas} />;
}
