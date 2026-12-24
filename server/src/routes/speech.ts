import {
  AiSharingRequiredError,
  readAiSharing,
  requireSharing,
  sharingRefusal,
  voiceRecipient,
} from "../shared/ai-sharing.js";
import { createLogger } from "../logger.js";
import type { AiSharing } from "../shared/types/protocol.js";
import { SpeechError, startSpeech } from "../speech-synthesis.js";
import { asRecord } from "../shared/json-shape.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

const log = createLogger({ base: { component: "speech" } });

/**
 * `POST /speech` `{ "text": "<markdown>" }` reads a message aloud with the
 * configured `tts` provider. With `sharing`, 409 `ai_sharing_required` when it does not cover
 * that provider, before any text goes there.
 *
 * The response is raw 16-bit little-endian PCM (`audio/pcm; codecs=s16le`),
 * with `X-Oppi-Sample-Rate` and `X-Oppi-Channels` headers, written as the
 * backend produces it. Headers wait for the first audio, so a
 * provider failure before any audio is a JSON error. A failure later aborts the
 * connection, which the client sees as an incomplete stream rather than a clean
 * end. Closing the request stops synthesis.
 */
export function createSpeechRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, req, res }) => {
    if (path !== "/speech") return false;
    if (method !== "POST") {
      helpers.error(res, 405, "Method not allowed");
      return true;
    }

    const abort = new AbortController();
    const onClose = (): void => {
      if (!res.writableFinished) abort.abort();
    };
    res.on("close", onClose);
    try {
      const body = await helpers
        .parseBody<unknown>(req, { maxBytes: 512 * 1024 })
        .catch((error: unknown) => {
          throw new SpeechError(400, errorMessage(error));
        });
      const record = asRecord(body);
      const text = record?.text;
      if (typeof text !== "string") throw new SpeechError(400, "Expected text");
      let sharing: AiSharing | undefined;
      try {
        sharing = readAiSharing(record?.sharing);
      } catch (error) {
        throw new SpeechError(400, errorMessage(error));
      }
      if (sharing)
        requireSharing(
          sharing,
          voiceRecipient("speech", await ctx.voiceBackendHealth.target("speech")),
        );

      const { asr, tts } = ctx.storage.getConfig();
      const speech = await startSpeech(tts, text, abort.signal, {
        asr,
        getAuth: ctx.getProviderAuth,
        providerBaseUrl: ctx.getProviderBaseUrl,
        observer: ctx.voiceBackendHealth,
      });
      if (abort.signal.aborted) return true;
      res.writeHead(200, {
        "Content-Type": "audio/pcm; codecs=s16le",
        "Cache-Control": "no-store",
        "X-Oppi-Sample-Rate": String(speech.sampleRate),
        "X-Oppi-Channels": String(speech.channels),
      });
      res.write(speech.first);
      try {
        for await (const pcm of speech.rest) {
          if (abort.signal.aborted) break;
          if (!res.write(pcm)) {
            await new Promise<void>((resolve) => {
              const settle = (): void => {
                res.off("drain", settle);
                res.off("close", settle);
                resolve();
              };
              res.once("drain", settle);
              res.once("close", settle);
            });
          }
        }
      } catch (error) {
        if (!abort.signal.aborted) {
          log.warn("speech.stream_failed", { error: errorMessage(error) });
        }
        res.destroy();
        return true;
      }
      res.end();
    } catch (error) {
      if (abort.signal.aborted || res.headersSent) {
        res.destroy();
        return true;
      }
      if (error instanceof AiSharingRequiredError) helpers.json(res, sharingRefusal(error), 409);
      else if (!answerStatusError(helpers, res, error))
        helpers.error(res, 502, errorMessage(error));
    } finally {
      res.off("close", onClose);
    }
    return true;
  };
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
