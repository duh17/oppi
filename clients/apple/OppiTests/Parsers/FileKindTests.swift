import Foundation
import Testing
@testable import Oppi

@Suite("FileKind")
struct FileKindTests {

    @Test func detectsSourceLanguagesFromExtensionsAndWellKnownNames() {
        let expectations: [(path: String, language: SyntaxLanguage)] = [
            ("Sources/main.swift", .swift),
            ("src/index.ts", .typescript),
            ("Dockerfile", .shell),
            ("Containerfile", .shell),
            ("Makefile", .shell),
            ("config.xml", .xml),
            ("Info.plist", .xml),
            ("schema.proto", .protobuf),
            ("queries.graphql", .graphql),
            ("schema.gql", .graphql),
            ("changes.diff", .diff),
            ("fix.patch", .diff),
            (".gitignore", .shell),
            (".dockerignore", .shell),
            (".env", .shell),
            (".env.local", .shell),
        ]
        for (path, language) in expectations {
            let kind = FileKind.detect(from: path)
            #expect(kind == .code(language: language), "\(path) detected as \(kind.displayLabel)")
            #expect(kind.codeLanguage == language)
            #expect(kind.previewCategory == .text)
        }
    }

    /// The document renderers and text formats the phone opens as text
    /// (`protocol/formats.json`, below), in any case and under any directory.
    @Test(arguments: [
        ("README.md", FileKind.markdown),
        ("docs/guide.mdx", .markdown),
        ("page.html", .html),
        ("index.htm", .html),
        ("REPORT.HTML", .html),
        ("config.json", .json),
        (".prettierrc", .json),
        (".eslintrc", .json),
        ("document.tex", .latex),
        ("paper.latex", .latex),
        ("src/math/equation.tex", .latex),
        ("notes.org", .orgMode),
        ("docs/TODO.org", .orgMode),
        ("diagram.mmd", .mermaid),
        ("flow.mermaid", .mermaid),
        ("graph.dot", .graphviz),
        ("tree.gv", .graphviz),
        ("export.csv", .csv),
        ("EXPORT.CSV", .csv),
        ("metrics/rides.csv", .csv),
        ("export.tsv", .tsv),
        ("notes.TSV", .tsv),
        ("park.geojson", .geojson),
        ("PARK.GEOJSON", .geojson),
        ("counties.topojson", .topojson),
        ("activity.fit", .fit),
        ("RUN.FIT", .fit),
        ("IMG_0001.HEIC", .image),
        ("models/SCENE.USDZ", .usdz),
        ("scene.usda", .usd),
        ("scene.usdc", .usd),
        ("Scene.reality", .reality),
        ("parts/Bracket.STL", .stl),
        ("mesh.obj", .obj),
        ("scan.ply", .ply),
        ("sim.abc", .alembic),
    ])
    func detectsDocumentKinds(path: String, kind: FileKind) {
        #expect(FileKind.detect(from: path) == kind)
    }

    @Test func jsonBytesSniffFeatureCollectionGeometryCollectionAndTopology() {
        let collection = #"{"type":"FeatureCollection","features":[]}"#
        let geometries = #"{"type":"GeometryCollection","geometries":[]}"#
        let topology = #"{"type":"Topology","objects":{},"arcs":[]}"#
        #expect(FileKind.detect(from: "places.json", content: collection) == .geojson)
        #expect(FileKind.detect(from: "places.json", content: geometries) == .geojson)
        #expect(FileKind.detect(from: "places.json", content: topology) == .topojson)
        #expect(FileKind.detect(from: "places.json") == .json)
        #expect(FileKind.detect(from: "package.json", content: #"{"name":"oppi"}"#) == .json)
    }

    @Test func plainWhenNothingIdentifiesTheFile() {
        #expect(FileKind.detect(from: nil) == .plain)
        #expect(FileKind.detect(from: "file.xyz") == .plain)
        #expect(FileKind.detect(from: "LICENSE") == .plain)
        #expect(FileKind.detect(from: "readme.txt") == .plain)
        #expect(FileKind.detect(from: "scene.glb") == .plain)
        #expect(FileKind.detect(from: "scene.blend") == .plain)
    }

    @Test func extensionlessScriptsAreDetectedFromTheirShebang() {
        let expectations: [(content: String, language: SyntaxLanguage)] = [
            ("#!/bin/bash\necho hi", .shell),
            ("#!/usr/bin/env -S bash -eu\necho hi", .shell),
            ("#!/usr/bin/env python3\nprint('hi')", .python),
            ("#!/usr/bin/ruby\nputs 'hi'", .ruby),
            ("#!/usr/bin/env node\nconsole.log('hi')", .javascript),
        ]
        for (content, language) in expectations {
            #expect(FileKind.detect(from: "scripts/run", content: content) == .code(language: language), "\(content)")
        }
    }

    @Test func extensionTakesPrecedenceOverShebang() {
        #expect(FileKind.detect(from: "README.md", content: "#!/bin/bash\necho hi") == .markdown)
    }

    @Test func displayLabels() {
        #expect(FileKind.markdown.displayLabel == "Markdown")
        #expect(FileKind.html.displayLabel == "HTML")
        #expect(FileKind.json.displayLabel == "JSON")
        #expect(FileKind.image.displayLabel == "Image")
        #expect(FileKind.audio.displayLabel == "Audio")
        #expect(FileKind.plain.displayLabel == "Text")
        #expect(FileKind.csv.displayLabel == "CSV")
        #expect(FileKind.tsv.displayLabel == "TSV")
        #expect(FileKind.geojson.displayLabel == "GeoJSON")
        #expect(FileKind.topojson.displayLabel == "TopoJSON")
        #expect(FileKind.fit.displayLabel == "FIT")
        #expect(FileKind.latex.displayLabel == "LaTeX")
        #expect(FileKind.orgMode.displayLabel == "Org")
        #expect(FileKind.mermaid.displayLabel == "Mermaid")
        #expect(FileKind.graphviz.displayLabel == "Graphviz")
        #expect(FileKind.video.displayLabel == "Video")
        #expect(FileKind.pdf.displayLabel == "PDF")
        #expect(FileKind.usdz.displayLabel == "USDZ")
        #expect(FileKind.binary.displayLabel == "Binary")
        #expect(FileKind.code(language: .swift).displayLabel == "Swift")
        #expect(FileKind.code(language: .xml).displayLabel == "XML")
        #expect(FileKind.code(language: .protobuf).displayLabel == "Protobuf")
        #expect(FileKind.code(language: .graphql).displayLabel == "GraphQL")
        #expect(FileKind.code(language: .diff).displayLabel == "Diff")
    }

    @Test func detectBinary() {
        for path in [
            "archive.gz", "bundle.zip", "blob.bin", "disk.dmg", "assets.car", "view.nib",
            "cert.mobileprovision", "lib.dylib", "font.woff2",
        ] {
            #expect(FileKind.detect(from: path) == .binary, "\(path)")
        }
    }

    @Test func syntaxLanguageProjectionCoversFencesAndPaths() {
        #expect(FileKind.detect(from: "a.swift").syntaxLanguage == .swift)
        #expect(FileKind.detect(from: "config.json").syntaxLanguage == .json)
        #expect(FileKind.detect(from: "rows.jsonl").syntaxLanguage == .json)
        #expect(FileKind.json.syntaxLanguage == .json)
        #expect(FileKind.json != .code(language: .json))
        #expect(FileKind.detect(from: "page.html").syntaxLanguage == .html)
        #expect(FileKind.detect(from: "Makefile").syntaxLanguage == .shell)
        #expect(FileKind.detect(from: "scripts/run", content: "#!/bin/bash\necho hi").syntaxLanguage == .shell)
        #expect(FileKind.detect(from: "LICENSE").syntaxLanguage == nil)
        #expect(FileKind.detect(from: "graph.dot").syntaxLanguage == .dot)
        #expect(FileKind.detect(from: "README.md").syntaxLanguage == nil)
        #expect(FileKind.detect(from: "notes.org").syntaxLanguage == .orgMode)
        #expect(FileKind.detect(from: "export.csv").syntaxLanguage == nil)
        #expect(FileKind.detect(from: "export.tsv").syntaxLanguage == nil)
        #expect(FileKind.detect(from: "park.geojson").syntaxLanguage == .json)
        #expect(FileKind.detect(from: "arcs.topojson").syntaxLanguage == .json)
        #expect(FileKind.detect(from: "scene.usdz").syntaxLanguage == nil)
        #expect(FileKind.latex.syntaxLanguage == .latex)
        #expect(FileKind.mermaid.syntaxLanguage == .mermaid)
        #expect(FileKind.html.syntaxLanguage == .html)
    }
}

@Suite("File preview category")
struct FilePreviewCategoryTests {
    @Test func textLikeFilesStayText() {
        for path in [
            "runtime-update.ts", "README.md", "index.html", "data.json", "diagram.mmd",
            "export.csv", "export.tsv", "park.geojson", "arcs.topojson",
        ] {
            #expect(FileKind.detect(from: path).previewCategory == .text, "\(path)")
        }
    }
}

@Suite("File kind table")
struct FileKindTableTests {
    /// `protocol/formats.json`: every extension the phone opens as something other
    /// than text, the server serves as the same kind (its `sizeClass`), so the phone
    /// fetches it with the right cap (`server/tests/formats.test.ts` holds the
    /// server to each row's content type and class).
    @Test func everyExtensionThePhoneOpensAsMediaIsServedAsThatKind() throws {
        struct Formats: Decodable {
            struct Row: Decodable { let extensions: [String]; let appKind: String?; let sizeClass: String? }
            let formats: [Row]
        }
        let table = try JSONDecoder().decode(Formats.self, from: ProtocolFixtures.data("formats.json"))
        let sizeClasses: [FilePreviewCategory: String] = [
            .image: "image", .audio: "audio", .video: "video", .pdf: "pdf", .model3D: "model3d", .book: "book",
        ]
        var opened: Set<FilePreviewCategory> = []
        for row in table.formats where row.appKind != nil {
            for ext in row.extensions {
                let category = FileKind.detect(from: "file.\(ext)").previewCategory
                guard let sizeClass = sizeClasses[category] else { continue }
                opened.insert(category)
                #expect(row.sizeClass == sizeClass, "\(ext)")
            }
        }
        #expect(opened == Set(sizeClasses.keys))
    }

    @Test func onlyHTMLAndSVGLoadAsWebStrings() {
        #expect(FileKindTable.rendersAsWebString(path: "page.html"))
        #expect(FileKindTable.rendersAsWebString(path: "PAGE.HTM"))
        #expect(FileKindTable.rendersAsWebString(path: "shape.svg"))
        #expect(!FileKindTable.rendersAsWebString(path: "photo.png"))
        #expect(!FileKindTable.rendersAsWebString(path: "notes.md"))
        #expect(!FileKindTable.rendersAsWebString(path: "Makefile"))
    }

    @Test func mimeTypesAreAnsweredPerPlayerCategory() {
        #expect(FileKindTable.mimeType(forExtension: "M4A", prefix: "audio/") == "audio/mp4")
        #expect(FileKindTable.mimeType(forExtension: "m4v", prefix: "video/") == "video/mp4")
        #expect(FileKindTable.mimeType(forExtension: "jpeg", prefix: "image/") == "image/jpeg")
        // Asking for another category's extension answers nothing.
        #expect(FileKindTable.mimeType(forExtension: "mp4", prefix: "audio/") == nil)
        #expect(FileKindTable.mimeType(forExtension: "swift", prefix: "image/") == nil)
        #expect(FileKindTable.mimeType(forExtension: nil, prefix: "image/") == nil)
    }

    @Test func everyExtensionIsListedOnce() {
        let all = FileKindTable.rows.flatMap(\.extensions)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { $0 == $0.lowercased() && !$0.hasPrefix(".") })
    }

    /// A linked row with no data kind would draw its fences and files as code
    /// and links: every linked row is one kind, under each of its fences.
    @Test func everyLinkedRowDrawsAsADataKind() {
        let linked = FileKindTable.rows.filter(\.isLinked)
        #expect(Set(linked.compactMap(MarkdownDataKind.init(row:))) == Set(MarkdownDataKind.allCases))
        for row in linked {
            #expect(MarkdownDataKind(row: row) != nil, "\(row.id)")
            for fence in row.fences {
                #expect(MarkdownDataKind(fence: fence) == MarkdownDataKind(row: row), "\(fence)")
            }
        }
    }

    /// A block draws as its row's family does: a table row as rows in a grid,
    /// a geo row as the map of its format, which an adapter reads.
    @Test func everyLinkedRowDrawsAsItsFamily() throws {
        for row in FileKindTable.rows where row.isLinked {
            let kind = try #require(MarkdownDataKind(row: row), "\(row.id)")
            switch row.family {
            case .table:
                #expect(kind.presentation == .table, "\(row.id)")
            case .geo:
                #expect(FormatAdapters.geo(for: row.id) != nil, "\(row.id) has no map adapter")
                #expect(kind.presentation == .map(row.id), "\(row.id)")
            default:
                Issue.record("\(row.id) is linked in family \(row.family), which draws no block")
            }
        }
    }
}
