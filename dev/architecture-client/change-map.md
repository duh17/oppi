# Oppi client architecture: Renderer change map and cleanup targets

Direction: renderers and viewers stay in the app, on the device alone: they take content and its type, whatever connection it came by. Both servers take their content types from the same `protocol/formats.json`.

Part of [Oppi client architecture](../architecture-client.md).

## Adding a document renderer

A native document renderer draws a file format in the expanded tool row, the full-screen reader, and export (CSV/TSV, GeoJSON/TopoJSON).

A new format of an existing family: its row, a `FormatAdapter` in `FormatAdapters.all` (`OppiCore/Formatting/FormatAdapter.swift`) and a sample in `protocol/fixtures/formats/<id>/` for `FormatFixtureRenderTests`.

1. **Classify:** a row in `protocol/formats.json` (regenerate with `bun clients/apple/scripts/generate-format-table.ts`) and a UI-free parser and plan in `OppiCore/Formatting` with bounds and a described failure. The row's `family` picks its renderer in `RendererRegistry` (`Core/Views/RendererRegistry.swift`), which every surface asks.
2. **One view:** a `UIView` that takes the plan, conforms to `ReaderBody`, shows its own fallback, and exposes `displays(_:)` for reuse.
3. **One renderer:** the family's `NativeDocumentRenderer` (`TableContentRenderer`, `GeoContentRenderer` in `Core/Views/DocumentFamily.swift`) answers the tool row, reader and export through static hooks that take the `DocumentFamily`; a `DocumentFamily` is built only from the registry, so a new family adds its renderer and the one `RendererRegistry` arm. Call sites forward `.document` without naming the kind. A different default is a new `InlineTraits` field, never a per-kind branch at a call site. `ToolContentDescriptorBuilder` resolves the type once; nothing reclassifies it.
4. **Tests:** parser/plan tests, a `DocumentFamilyTests` case, a `ToolPresentationBuilderTests` case yielding `.document`, plus hosted-surface reuse or `FileShareServiceTests` where relevant.

A document renderer does not touch session runtime, transport, the reducer, or surface owners beyond `ToolExpandedHostedSurface.installDocument`. Fenced assistant prose formats (Mermaid, Vega-Lite charts, maps, LaTeX) are Markdown segments plugging into `DocumentRenderPipeline` as `GraphicalDocumentRenderer` ([chart blocks](../vega-lite-views.md)).

## Adding a file viewer format

`FileViewerViewController` keeps loading, errors, size warning, and the text reader and editor (they share the edit owner). It looks a file's format up in `RendererRegistry` by its `formats.json` family: the family's `ContentRenderer` names a `FileRenderer` in `Oppi/Features/FileBrowser/Renderers/` (`fileRenderer(for:)`), or nil and the reader shows the text as `readerContent`, which `FullScreenCodeContent.fromText` also uses.

1. **Table:** a `protocol/formats.json` row maps extensions to the app's kind (`appKind`) and the content type the server serves (`mime`, `sizeClass`); regenerate `FormatTable.generated.swift` with `bun clients/apple/scripts/generate-format-table.ts`. An extension for an existing renderer stops here.
2. **Renderer:** a new kind of page is one renderer file (`load`, `mount`, its required `share`, only the hooks it uses), named by its family's `fileRenderer(for:)`; a new family is a `formats.json` family, which the compiler then flags in `RendererRegistry`. Check the `default:` switches in `MarkdownWikiLink.swift` by hand. It reaches the viewer only through `FileRendererHost`; the viewer names no renderer or extension. A page that is a reader goes through `mountReader`, so the viewer gives that reader the screen's one bar.

## Cleanup targets

- `ServerConnection.swift` stays the composition root; capability, reconnect, and extension-UI policy move into small coordinators as they grow.
- `SessionInboxViewController.swift`, `WorkspaceDetailViewController.swift`: shared list behaviour belongs in `SessionListCollection.swift`; refresh, worktree, archive, and import state move to a small owner as the detail screen grows.
- `ChatViewController.swift` (and its extensions): screen structure only; lifecycle and timeline policy go to `ChatSessionManager`, composer state to `ChatComposerOwner`.
- Tool rows: the row orchestrates and calls `ToolExpandedMarkdownSurface` and `ToolExpandedHostedSurface` directly (no shared surface protocol); format dispatch lives in `RendererRegistry` (`toolContent`) and the `NativeDocumentRenderer` a `DocumentFamily` carries.
