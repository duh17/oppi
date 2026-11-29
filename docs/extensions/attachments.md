# Attachments

How to show images, audio, and video from a tool result or in a reply. For extension authors and prompt authors.

| You want to show | Use |
|---|---|
| A screenshot or generated image | A stored attachment in `details.image` or `details.media[]` |
| A voice clip | `kind: "audio_presentation"` with `details.audio` |
| A recording or generated video | A stored attachment in `details.media[]`, as H.264 MP4 |
| A PDF or other file | A path or link in `content` or `details.expandedText` |
| An existing project file, in a reply | A [Markdown embed](#markdown-embeds) or a file link |

A stored attachment is metadata in `details` plus bytes the server owns. It stays with its tool result even if the source file changes, and it is deleted with its session. A Markdown embed points at a live file and changes when the file does.

## Store a file

Use the helper when `ctx.attachments` exists. It is an Oppi addition, not a Pi API, so fall back to writing the output path into `content`.

```ts
const video = await ctx.attachments.addFile({
  path: mp4Path,
  kind: "video",
  mimeType: "video/mp4",
  fileName: "browser-run.mp4",
  deleteSource: true,
});

return {
  content: [{ type: "text", text: "Recorded browser run." }],
  details: { media: [video] },
};
```

`addFile()` copies the bytes into the session's storage and returns the metadata:

```ts
type ToolMediaAttachment = {
  kind: "image" | "audio" | "video";
  id: string;                 // session-local ID
  mimeType: string;           // image/png, audio/wav, video/mp4
  fileName?: string;
  sizeBytes?: number;
  width?: number;             // reserves layout for images and video
  height?: number;
  durationSeconds?: number;   // shown before playback
};
```

- **Images:** `details.image`, or entries in `details.media[]`, show as inline previews.
- **Video:** entries in `details.media[]` with `kind: "video"` show as a video card that streams on play.
- **Audio:** only `audio/wav`, and only through `audio_presentation`:

```ts
return {
  content: [{ type: "text", text: "Voice message" }],
  details: {
    kind: "audio_presentation",
    text: "Here is the recorded answer.",
    playbackBehavior: "tapToPlay",
    audio: { kind: "audio", id: "att_voice_wav", mimeType: "audio/wav", durationSeconds: 3.2 },
  },
};
```

Do not inline base64 media in Markdown or `details`, and do not write generated media into the workspace only to make it render.

## Markdown embeds

In a reply and in the Markdown reader, `![[file]]` and `![label](file)` embed an existing image, audio, video, 3D model, table, or map file that Oppi can serve: a workspace or worktree file, or a file on the server's host. `[[file]]` and `[label](file)` stay links. PDFs and other types are always links. In an Org file, a file link without a description (`[[file:laps.csv]]`) embeds the same way.

| Source | Result |
|---|---|
| `![x](images/a.png)`, `![[docs/a.png]]` | A workspace file |
| `![x](../images/a.png)` | Relative to the Markdown file, when its path is known |
| `![x](/abs/a.png)`, `![x](~/a.png)`, `file://` | A file on the server's host |
| `![x](https://example.com/a.png)` | Loads on tap, unless **Settings → Privacy & Security → Load Remote Images** is on |
| `http://`, localhost, LAN addresses, `data:`, remote audio, video, tables, or maps | Not loaded |

- **Size:** `![[a.png|300]]` or `![300](a.png)` draws the image at most 300 points wide. `![[a.png|Chart|300x200]]` fits it in a 300 by 200 box.
- **Video** shows a still frame and a play button. Caption files beside the video (`clip.vtt`, `clip.en.srt`, `.ass`, `.ssa`) overlay playback.
- **Audio** (`wav`, `mp3`, `m4a`, `m4b`, `aac`, `flac`, `ogg`, `opus`, `caf`) shows a player card with the file's cover, its title tag with the artist and album beneath (or its file name when it has no tags), and a waveform to scrub while it plays. The cover is the one the file embeds (ID3, MP4, FLAC, or Ogg picture, JPEG or PNG up to 4 MB); a file without one gets a cover drawn from its title in the theme's colours, the same every time. The app reads the waveform from the file itself: a file over 8 MB gets it once played, and one over 32 MB keeps a plain seek line. Expanding it opens the full-screen player, with the cover large above the title when there are no lyrics, the format and bitrate (`MP3 · 320 kbps`) under the seek bar, and lyrics from a sidecar beside the file (`song.lrc`, `.vtt`, `.srt`, `.ass`, `.ssa`), chapters from M4B metadata, playback speed, and a sleep timer.
- **Scripts:** a WebVTT sidecar that names speakers (`<v Narrator>Night fell.</v>`) is shown as a script with the cast, for audiobooks and audio dramas.
- **3D models** (`usdz`, `usd`, `usda`, `usdc`, `reality`, `stl`, `obj`, `ply`, `abc`) show in the [3D viewer](../viewers.md#3d-models). Tap **Interact** to orbit and zoom, **Expand** for full screen.
- **Tables** (`csv`, `tsv`) show as a grid and **maps** (`geojson`, `topojson`) as a map, linked with the message's or note's charts through shared column names ([Diagrams, maps, and charts](../viewers.md#diagrams-maps-and-charts)). A table file over 5 MB or a map over 2 MB shows **Too large to draw here**.
- In a table cell or a heading, an embed shows as a file link.
- **Live streams:** `![label](stream:name)` or `![[stream:name]]` shows a [live stream](../live-streams.md#watch) of the server in place, by the same rules; an export shows a card.

## Rules

- Treat file names, alt text, and transcripts as untrusted text. Keep tokens, secrets, and private paths out of Markdown and metadata.
- Provide `width`, `height`, and `durationSeconds` when you can, so the layout does not jump.
