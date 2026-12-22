# Syntax Highlighting

Architecture and status of syntax highlighting across all supported languages and renderers.

## Architecture

Shared tokens live in OppiCore. Each Apple client paints those tokens itself.

```
OppiCore token provider
  |
  +-- TreeSitterHighlighter     Query-based tokens (bash, JS/JSX, TS/TSX, Python, Go, Rust, C, C++, HTML, CSS, Ruby, Java, YAML, TOML)
  |     +-- GrammarRegistry     Caches Language + compiled highlights Query
  |     +-- highlights.scm      Loaded from each grammar's SPM resource bundle
  |     +-- captureKindMap      Shared @capture-name -> TokenKind table
  |     +-- resolvedTokenRanges / resolvedTokenRangesUTF8
  |
  +-- SyntaxTokenScanner        Fallback for languages without a grammar
  |     +-- truncatedCode       Sole token-work budget (10,000 lines)
  |     +-- scanTokenRangesByCharacter
  |     +-- scanLineRangesSlice / scanLineRangesUTF8Slice
  |     +-- scanJSONRanges / scanXMLRanges / scanDiffRanges
  |
  +-- BashEmbeddedLanguageDetector  Heredocs / inline scripts in bash

Platform painters
  +-- iOS SyntaxHighlighter     Tokens -> NSAttributedString (UIColor, theme cache)
  +-- iOS NativeCodeBlockView   Owns fence highlight scheduling (assistant + fullscreen markdown)
  +-- iOS NativeFullScreenCodeBody  Owns full-file highlight scheduling
  +-- iOS NotebookCellView / ToolRowCodeRenderStrategy / BashToolRowView
  |     Own tool-row highlight scheduling (notebook source, code row, bash command)
  +-- iOS DiffAttributedStringBuilder  Per-hunk projections; cached painter colors
  +-- iOS ToolRowTextRenderer   Guttered tool-row paint from the same tokens/colors

Transport
  +-- SendableNSAttributedString  Immutable NSAttributedString across Task.detached
```

## When Text Is Highlighted

Text still streaming in is shown plain. It is highlighted once, when that piece is complete. The piece is the smallest finished unit, not the turn:

| Piece | Complete when |
|---|---|
| Bash command, script or argument cell | The call starts to run (`ToolArgsStore.isStreaming` turns false), whatever its output still does |
| Written file, edit, read output (code, diff and text rows) | The call is done |
| Code fence | It closes; an open JSON fence is not pretty-printed either |

`StreamingRenderPolicy` decides; call sites pass whether their piece is still streaming. While it streams, `UITextView.showPlainCode` appends only the new tail. The finished highlight goes on with `UITextView.showHighlightedCode`, which changes colors in place, so nothing moves and a selection stays. The full-screen terminal highlights its command once and keeps it while output grows.

ANSI colors in command output come from the program, not from this highlighter, and are drawn as the output streams.

## Entry Points

Token ranges come from OppiCore. Painters and the diff builder consume those ranges;
they do not re-scan or invent a second token→color table.

| Method | Owner | Used by |
|---|---|---|
| `TreeSitterHighlighter.resolvedTokenRanges` | OppiCore | iOS painters, tool-row gutters |
| `TreeSitterHighlighter.resolvedTokenRangesUTF8` | OppiCore | Diff builder (tree-sitter or UTF-8 fallback) |
| `SyntaxHighlighter.highlight` | iOS painter | Called by `NativeCodeBlockView` (fences), `NativeFullScreenCodeBody` (files), notebook/code/bash tool rows, share/export |

`resolvedTokenRanges` uses tree-sitter for registered languages (plain text if the query is missing) and `SyntaxTokenScanner` otherwise. Public `SyntaxTokenRange` offsets are always UTF-16 code units, matching `NSRange`, `NSString`, and tree-sitter captures. Displayed source is the full input; only token work is bounded.

## Token Kinds

Nine token types map to theme colors. Every character gets one of these:

| TokenKind | Theme Color | Purpose |
|---|---|---|
| `.variable` | themeSyntaxVariable | Default/unstyled text |
| `.comment` | themeSyntaxComment | Comments |
| `.keyword` | themeSyntaxKeyword | Language keywords |
| `.string` | themeSyntaxString | String literals, heredocs |
| `.number` | themeSyntaxNumber | Numbers, constants, file descriptors |
| `.type` | themeSyntaxType | Types, variables, properties |
| `.function` | themeSyntaxFunction | Command/function names |
| `.operator` | themeSyntaxOperator | Operators: &&, ||, |, >, etc. |
| `.punctuation` | themeSyntaxPunctuation | Brackets, delimiters |

## Language Status

### tree-sitter (Query-based, conforms to upstream highlights.scm)

| Language | SyntaxLanguage | SPM Package | Perf (100 calls, sim) | Tests | Status |
|---|---|---|---|---|---|
| Bash/Shell | `.shell` | tree-sitter-bash 0.25.0 | 0.07ms/call typical, 0.98ms/5K | 49 | Shipped |
| JavaScript | `.javascript` | tree-sitter-javascript 0.23.1 | — | substitution | Shipped |
| JSX | `.jsx` | tree-sitter-javascript 0.23.1 + highlights-jsx.scm | — | not a JS alias | Shipped |
| TypeScript | `.typescript` | tree-sitter-typescript 0.23.2 + JS queries | — | substitution | Shipped |
| TSX | `.tsx` | tree-sitter-typescript 0.23.2 (TSX lang) + JS/JSX queries | — | not a TS alias | Shipped |
| Python | `.python` | tree-sitter-python 0.23.6 | — | substitution | Shipped |
| Go | `.go` | tree-sitter-go 0.25.0 | — | substitution | Shipped |
| Rust | `.rust` | tree-sitter-rust 0.24.2 | — | substitution | Shipped |
| C | `.c` | tree-sitter-c 0.24.2 | — | substitution | Shipped |
| C++ | `.cpp` | tree-sitter-cpp 0.23.4 + C queries | — | substitution | Shipped |
| HTML | `.html` | tree-sitter-html 0.23.2 | — | substitution; XML stays on scanXMLRanges | Shipped |
| CSS | `.css` | tree-sitter-css 0.23.2 | — | substitution | Shipped |
| Ruby | `.ruby` | tree-sitter-ruby 0.23.1 | — | substitution | Shipped |
| Java | `.java` | tree-sitter-java 0.23.5 | — | substitution | Shipped |
| YAML | `.yaml` | zed-industries/tree-sitter-yaml (MIT) | — | substitution; Zed's ikatyang fork | Shipped |
| TOML | `.toml` | tree-sitter-toml 0.7.0 (MIT) | — | substitution; nvim/Helix grammar | Shipped |

### Hand-written scanner (line-by-line keyword/comment/string detection)

| Language | SyntaxLanguage | Approach | Notes |
|---|---|---|---|
| Swift | `.swift` | keywords + comment + string | No official tree-sitter-swift SPM package |
| Kotlin | `.kotlin` | keywords + comment + string | |
| Zig | `.zig` | keywords + comment + string | |
| SQL | `.sql` | keywords + -- comment | Case-insensitive |
| Protobuf | `.protobuf` | keywords + comment | |
| GraphQL | `.graphql` | keywords + comment | |

### Dedicated scanners

| Language | SyntaxLanguage | Scanner | Notes |
|---|---|---|---|
| JSON | `.json` | `scanJSONRanges` | Do not register a tree-sitter JSON grammar |
| XML | `.xml` | `scanXMLRanges` | HTML uses tree-sitter; XML stays here |
| Diff | `.diff` | `scanDiffRanges` | +/- lines, @@ headers |

### Document renderers (separate rendering pipeline, not token-based)

| Format | SyntaxLanguage | Renderer | Notes |
|---|---|---|---|
| LaTeX | `.latex` | `MathCoreGraphicsRenderer` | CGContext-based math rendering |
| Mermaid | `.mermaid` | `MermaidFlowchartRenderer` et al. | Multiple diagram types |
| Graphviz | `.dot` | Graphviz renderer | Graph layout via SugiyamaLayout |

## Adding a tree-sitter Grammar

### 1. Add SPM dependency

```yaml
# project.yml packages:
tree-sitter-python:
  url: https://github.com/tree-sitter/tree-sitter-python
  exactVersion: "0.23.6"
```

```yaml
# Oppi target dependencies:
- package: tree-sitter-python
  product: TreeSitterPython
```

### 2. Register the grammar

```swift
// TreeSitterHighlighter.swift — GrammarRegistry.registerAll()
import TreeSitterPython
// ...
register(
    .python,
    tsLanguage: tree_sitter_python(),
    queryResources: [QueryResource(bundleName: python, fileName: "highlights.scm")]
)
```

### 3. Add conformance tests

Create `OppiTests/Parsers/TreeSitter<Lang>HighlightTests.swift` with:
- Basic constructs: keywords, strings, comments, functions
- Multi-line constructs (the whole point of tree-sitter)
- Real-world code snippets from actual agent sessions
- Integration test: `SyntaxHighlighter.highlight()` produces expected colors

### 4. Add performance benchmark

Add to `OppiPerfTests/TreeSitterPerfTests.swift`:
- Typical input (~100 chars): target <0.1ms/call
- Large input (~5K chars): target <1ms/call
- End-to-end `highlight()`: target <0.2ms/call

### 5. Verify

```bash
# Conformance tests
sim-pool.sh run -- xcodebuild ... -scheme OppiUnitTests test -only-testing:OppiTests/TreeSitter<Lang>Tests

# Perf tests
sim-pool.sh run -- xcodebuild ... test -only-testing:OppiPerfTests/TreeSitterPerfTests

# Full regression
sim-pool.sh run -- xcodebuild ... -scheme OppiUnitTests test -only-testing:OppiTests
```

## tree-sitter Capture Name Mapping

The `captureKindMap` in `TreeSitterHighlighter` maps standard tree-sitter capture names
to our `TokenKind`. This table is shared across all languages:

```
@comment        -> .comment
@string         -> .string
@keyword        -> .keyword
@function       -> .function
@function.call  -> .function
@variable       -> .variable
@property       -> .type
@type           -> .type
@number         -> .number
@constant       -> .number
@operator       -> .operator
@punctuation    -> .punctuation
@tag            -> .keyword
@tag.attribute  -> .type
```

Dotted names fall back to their parent: `@keyword.function` tries exact match first,
then falls back to `@keyword`. Unmapped captures get no color (default foreground).

## Supplementary Patterns

Some upstream `highlights.scm` files are incomplete. We append supplementary
patterns after loading the upstream query. These are clearly commented:

```scheme
;; Oppi supplements -- operators missing from upstream highlights.scm
["||" "|&" "<<<" ">|" "&>" "&>>" ";;" ";&" ";;&"] @operator
```

Supplements should be minimal and tracked. If upstream adds the pattern later,
our supplement becomes a no-op (duplicate patterns are harmless in tree-sitter).

## Performance Budget

Tool rows and markdown fences color small content on the main thread and move larger content off it (`Task.detached`). The full-screen file reader highlights off the main thread. Export paints synchronously on the caller. Targets:

| Input size | Target per-call | Notes |
|---|---|---|
| Typical (50-200 chars) | <0.2ms | Most bash commands, code snippets |
| Medium (500-2K chars) | <0.5ms | Scripts, file contents |
| Large (5K+ chars) | <2ms | Full file highlighting |
| Token work budget | 10,000 lines | `SyntaxTokenScanner.truncatedCode`; display is not truncated |

Measured on simulator (M-series Mac). iPhone is ~2-4x slower.
All current tree-sitter grammars meet these targets. Painters keep complete source; the tail past the budget stays the base (variable) color.

## Files

| File | Purpose |
|---|---|
| `OppiCore/Formatting/TreeSitterHighlighter.swift` | Query-based tree-sitter highlighting + registry |
| `OppiCore/Formatting/SyntaxTokenScanner.swift` | Hand-written fallback + UTF-8 scanners + token budget |
| `Oppi/Core/Formatting/SyntaxHighlighter.swift` | iOS painter: theme colors + NSAttributedString |
| `Oppi/Features/Chat/Timeline/Assistant/NativeCodeBlockView.swift` | `NativeCodeBlockView` owns markdown fence highlight scheduling |
| `Oppi/Core/Views/Reader/NativeFullScreenCodeBody.swift` | `NativeFullScreenCodeBody` owns full-file highlight scheduling |
| `Oppi/Features/Chat/Timeline/Tool/NotebookCellView.swift` | Notebook source highlight scheduling |
| `Oppi/Features/Chat/Timeline/Tool/ToolRowCodeRenderStrategy.swift` | Expanded code-row highlight scheduling |
| `Oppi/Features/Chat/Timeline/Tool/BashToolRowView.swift` | Bash command highlight scheduling |
| `Oppi/Features/Chat/Timeline/Tool/StreamingRenderPolicy.swift` | Decides plain, deferred or immediate highlighting |
| `Oppi/Features/Chat/Timeline/Tool/UITextView+CodeText.swift` | Appends streaming text plain; colors finished text in place |
| `Oppi/Core/Views/Reader/NativeFullScreenTerminalBody.swift` | Full-screen terminal command highlight |
| `OppiCore/Formatting/SyntaxKeywords.swift` | Keyword sets for hand-written scanners |
| `OppiCore/Formatting/BashEmbeddedLanguageDetector.swift` | Heredoc/inline script detection |
| `Oppi/Core/Formatting/FullScreenCodeHighlighter.swift` | `SendableNSAttributedString` transport |
| `ANSIParser.swift` | ANSI escape code -> attributed string |
| `TreeSitterBashHighlightTests.swift` | Bash conformance tests (49 tests) |
| `TreeSitterPerfTests.swift` | Performance benchmarks |
| `SyntaxHighlighterTests.swift` | iOS painter + scanner integration tests |
