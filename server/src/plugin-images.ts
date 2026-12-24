import { readFileSync } from "node:fs";
import { defineRegistry } from "@earendil-works/chord";
import { isRecord } from "./shared/json-shape.js";
import { iconAssetIdOf, sniffIconAsset } from "./storage/icon-asset-store.js";

/**
 * Images a plugin ships (`oppi/v1`): PNG or WebP files beside its code that its view rows show as
 * their `icon`. While the plugin is loaded the server keeps each one in its icon store, where the
 * app fetches it; an image no loaded plugin offers is left to the store's usual cleanup.
 */

/** An image file a plugin ships, as `defineImage` read it. */
export interface PluginImage {
  /** The item icon that shows it: put it in a view row's `icon`. */
  readonly icon: { readonly kind: "image"; readonly assetId: string };
  /** The file's bytes, which the server stores under `icon.assetId`. */
  readonly bytes: Buffer;
}

/**
 * Read an image the plugin ships: a PNG or WebP file of at most 1 MiB, usually
 * `new URL("./mark.png", import.meta.url)`. Its asset id is the hash of its bytes, so a changed
 * file is a new image after the plugin reloads. Throws, failing the plugin's load, when the file
 * is missing or not such an image.
 * @public
 */
export function defineImage(file: string | URL): PluginImage {
  const bytes = readFileSync(file);
  let type: string;
  try {
    type = sniffIconAsset(bytes);
  } catch (error) {
    throw new Error(`Image ${String(file)}: ${(error as Error).message}`, { cause: error });
  }
  if (type !== "image/png" && type !== "image/webp")
    throw new Error(`Image ${String(file)}: an image must be PNG or WebP`);
  return { icon: { kind: "image", assetId: iconAssetIdOf(bytes) }, bytes };
}

/**
 * Oppi's registry of plugin images. A plugin contributes its images as one list; the plugin host
 * composes every loaded plugin's into one, each asset once.
 */
export const Images = defineRegistry<readonly PluginImage[], readonly PluginImage[]>(
  "oppi.images",
  { version: 1 },
);

/** Why `value` is not an image `defineImage` made; undefined when it is one. */
export function imageProblem(value: unknown): string | undefined {
  if (!isRecord(value) || !Buffer.isBuffer(value.bytes) || !isRecord(value.icon))
    return "it is not an image from defineImage";
  if (value.icon.kind !== "image" || value.icon.assetId !== iconAssetIdOf(value.bytes))
    return "its icon does not name its bytes";
  return undefined;
}
