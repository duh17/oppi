import { createFitImagesExtension } from "@earendil-works/pi-durable/images/fit";
import { createNodePhotonImages } from "@earendil-works/pi-durable/images/node";
import { createCodingTools, type ImageProcessor } from "@earendil-works/pi-durable/tools";

/**
 * Longest edge of an image the model gets. Without a processor, `read` sent every image up to
 * 2000x2000 at its full file size and refused larger ones; a session that read a few dozen
 * photos carried tens of MB of base64 in every request. 1568 px is the standard vision tier's
 * native size; high-resolution models (Claude 4.7 and later) could take up to 2576 px, at
 * roughly 1.5x the tokens for a 1920x1080 image.
 */
export const IMAGE_MAX_EDGE = 1568;

let photon: Promise<ImageProcessor> | undefined;

/**
 * The one image processor of durable sessions, for `read`, other tools' results (`FitImages`),
 * and the phone's attachments. Photon, loaded on the first image and run in a worker thread that
 * exits when idle. It scales an image down to `IMAGE_MAX_EDGE` (and the model's own limits) and
 * re-encodes it, JPEG at quality 80 first; an image already within them is sent as it is.
 */
export const modelImages: ImageProcessor = {
  async prepare(bytes, mimeType, limits) {
    photon ??= createNodePhotonImages();
    // The worker transfers the backing store of what it gets. A `Buffer` view (the sandbox's
    // reader slices one) would detach the reader's whole file, and a pooled small Buffer cannot
    // be transferred at all, so it gets a copy of its own.
    return (await photon).prepare(new Uint8Array(bytes), mimeType, {
      ...limits,
      maxWidth: Math.min(limits.maxWidth, IMAGE_MAX_EDGE),
      maxHeight: Math.min(limits.maxHeight, IMAGE_MAX_EDGE),
    });
  },
};

/** pi-durable's `read`, `write`, `edit`, and `bash`, with images shrunk on read. */
export const CodingTools = createCodingTools({ images: modelImages });

/**
 * pi-durable's `fit-images`: fits the images of every tool result the model gets (an MCP tool,
 * code mode's `image()`) with `modelImages`. `read`'s images come back already fitted, so it
 * only decodes them again and keeps them as they are. Hooks of extensions installed before it
 * see results unfitted; no Oppi extension has an `afterTool` hook today, so its place in the
 * install order and in each selection has no effect yet.
 */
export const FitImages = createFitImagesExtension(modelImages);
