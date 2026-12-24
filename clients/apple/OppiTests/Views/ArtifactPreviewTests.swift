import Foundation
import os
import Testing
import UIKit

@testable import Oppi

/// What a preview reads, shows and says. The files are the test's own; clips are read by the app's
/// player code, which its own tests cover.
@Suite("Artifact previews")
@MainActor
struct ArtifactPreviewTests {
    /// A place with one file, that counts how often its bytes were sent.
    private final class Place {
        var result: Result<Data, any Error>
        /// Nil for a server that names none.
        var version: String? = "1"
        private(set) var sent = 0
        private(set) var asked = 0

        init(_ result: Result<Data, any Error>) { self.result = result }

        /// Holds each read until it opens.
        var gate: AsyncGate?

        func loader(_ origin: String = UUID().uuidString, media: AuthenticatedMediaSource? = nil) -> ArtifactLoader {
            ArtifactLoader(origin: origin, read: { [self] _, held in
                asked += 1
                await gate?.wait()
                let data = try result.get()
                let now = version.map { FileVersion(location: "https://pi.test/leaf.png", etag: $0) }
                if let now, held == now { return .notModified(now) }
                sent += 1
                return .modified(data, version: now)
            }, media: { _ in
                guard let media else { throw URLError(.unsupportedURL) }
                return media
            })
        }
    }

    /// An image's pixels, to ask for the colour at a place: 0 to 1 from its left and top.
    private struct Pixels {
        let width: Int, height: Int
        private var bytes: [UInt8]

        init(_ image: UIImage) throws {
            let picture = try #require(image.cgImage)
            (width, height) = (picture.width, picture.height)
            bytes = [UInt8](repeating: 0, count: width * height * 4)
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            try bytes.withUnsafeMutableBytes { [width, height] buffer in
                let context = try #require(CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        private func pixel(_ x: Int, _ y: Int) -> [Int] { bytes[((y * width + x) * 4)..<((y * width + x) * 4 + 4)].map(Int.init) }

        func alpha(_ x: Double, _ y: Double) -> Int { pixel(Int(x * Double(width)), Int(y * Double(height)))[3] }

        func isNear(_ color: UIColor, _ x: Double, _ y: Double) -> Bool {
            var parts = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0))
            color.getRed(&parts.r, green: &parts.g, blue: &parts.b, alpha: &parts.a)
            return zip(pixel(Int(x * Double(width)), Int(y * Double(height))), [parts.r, parts.g, parts.b, 1])
                .allSatisfy { abs($0 - Int($1 * 255)) <= 24 }
        }

        /// Whether a pixel of row `y` right of `x` differs from the one at its right end: it has words.
        func hasInk(row y: Int, from x: Int = 0) -> Bool {
            let ground = pixel(width - 1, y)
            return (x..<width).contains { zip(pixel($0, y), ground).contains { abs($0 - $1) > 60 } }
        }

        /// How many lines of words stand over each other.
        var lines: Int {
            let ink = (0..<height).map { hasInk(row: $0) }
            return ink.indices.count { ink[$0] && ($0 == 0 || !ink[$0 - 1]) }
        }
    }

    private static func png(_ side: CGFloat, _ color: UIColor = .green) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private static func file(_ kind: ArtifactFile.Kind = .picture, _ name: String = "leaf.png", size: Int = 1_000) -> ArtifactFile {
        ArtifactFile(kind: kind, name: name, size: size, path: "icons/\(name)")
    }

    private static func preview(_ kind: ArtifactFile.Kind, _ name: String, _ data: Data, pixels: CGFloat = 120) async throws -> UIImage? {
        try await ArtifactPreviews.preview(
            of: file(kind, name, size: data.count), from: Place(.success(data)).loader(), pixels: pixels
        )?.image
    }

    private static func preview(_ kind: ArtifactFile.Kind, _ name: String, _ text: String, pixels: CGFloat = 120) async throws -> UIImage? {
        try await preview(kind, name, Data(text.utf8), pixels: pixels)
    }

    private static var look: ArtifactPreviewView.Look {
        ArtifactPreviewView.Look(backing: .gray, text: .black, sign: .blue, font: .systemFont(ofSize: 12))
    }

    @Test("A picture is made as small as it is drawn, and sent again only when it changed")
    func smallAndKept() async throws {
        let place = Place(.success(Self.png(400)))
        let loader = place.loader()
        let first = try #require(try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60))
        #expect(first.image.size.width * first.image.scale == 60)

        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        #expect((place.asked, place.sent) == (2, 1))

        place.version = "2"
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        #expect(place.sent == 2)
    }

    @Test("The same bytes of no version are drawn once, others anew")
    func unversioned() async throws {
        let place = Place(.success(Self.png(80)))
        place.version = nil
        let loader = place.loader()
        let first = try #require(try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)).image
        #expect(try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)?.image === first)
        place.result = .success(Self.png(80, .red))
        #expect(try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)?.image !== first)
    }

    @Test("Two places never share a picture of the same path")
    func placesStayApart() async throws {
        let one = Place(.success(Self.png(80))).loader(), other = Place(.success(Self.png(80))).loader()
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: one, pixels: 60)
        #expect(ArtifactPreviews.last(Self.file(), from: one, pixels: 60) != nil)
        #expect(ArtifactPreviews.last(Self.file(), from: other, pixels: 60) == nil)
    }

    @Test("A refused read says why, and the old picture goes", arguments: [
        (409, ArtifactPreviews.Trouble.changed), (404, .gone), (413, .tooLarge), (500, .failed),
    ])
    func refused(status: Int, trouble: ArtifactPreviews.Trouble) async throws {
        let place = Place(.success(Self.png(80)))
        let loader = place.loader()
        _ = try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60)
        place.result = .failure(APIError.server(status: status, message: "no"))
        await #expect(throws: trouble) { try await ArtifactPreviews.preview(of: Self.file(), from: loader, pixels: 60) }
        #expect(ArtifactPreviews.last(Self.file(), from: loader, pixels: 60) == nil)
    }

    @Test("A file too large for a preview is never read", arguments: [
        (ArtifactFile.Kind.picture, "a.png", ArtifactPreviews.largestPicture), (.document, "a.pdf", ArtifactPreviews.largestDocument),
        (.page, "a.html", ArtifactPreviews.largestPage),
        (.drawing, "a.svg", ArtifactPreviews.largestDrawing), (.model, "a.stl", ArtifactPreviews.largestModel),
    ])
    func tooLarge(kind: ArtifactFile.Kind, name: String, limit: Int) async throws {
        let place = Place(.success(Self.png(80)))
        await #expect(throws: ArtifactPreviews.Trouble.tooLarge) {
            try await ArtifactPreviews.preview(of: Self.file(kind, name, size: limit + 1), from: place.loader(), pixels: 60)
        }
        #expect(place.asked == 0)
    }

    @Test("Of a long table only the beginning is read, to its last whole row")
    func beginning() async throws {
        let ranges = OSAllocatedUnfairLock(initialState: [String?]())
        let row = "North,12\n"
        let whole = Data(String(repeating: row, count: 200_000).utf8)
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        let scope = TestURLProtocol.routeScope { request in
            ranges.withLock { $0.append(request.value(forHTTPHeaderField: "Range")) }
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["ETag": "\"1\""]))
            return (whole.prefix(ArtifactPreviews.beginning), response)
        }
        defer { scope.end() }
        let source = AuthenticatedMediaSource(
            url: try #require(URL(string: "https://pi.test/files/current?path=beds.csv")), authorizationProvider: { "Bearer t" },
            tlsCertFingerprint: nil, contentTypeHint: nil, sourceFileExtension: nil, session: URLSession(configuration: configuration)
        )
        let place = Place(.success(whole))
        let made = try await ArtifactPreviews.preview(
            of: Self.file(.document, "beds.csv", size: whole.count), from: place.loader(media: source), pixels: 120
        )
        #expect(made != nil)
        #expect(ranges.withLock { $0 } == ["bytes=0-\(ArtifactPreviews.beginning - 1)"])
        #expect(place.asked == 0)
        #expect(ArtifactTextDrawing.text(Data("North,12\nSou".utf8), isCut: true) == "North,12")
    }

    @Test("A Word or RTF file keeps its sign, and is never read", arguments: ["a.docx", "a.rtf"])
    func officeDocument(name: String) async throws {
        let place = Place(.success(Data("{\\rtf1 Plan}".utf8)))
        #expect(try await ArtifactPreviews.preview(of: Self.file(.document, name), from: place.loader(), pixels: 60) == nil)
        #expect(place.asked == 0)
    }

    // MARK: Kinds

    @Test("A sender's kind is told apart by the name where the app draws its files differently", arguments: [
        ("document", "beds.csv", ArtifactFile.Kind.table), ("file", "pot.stl", .model), ("picture", "leaf.svg", .drawing),
        ("document", "beds.patch", .diff), ("document", "plan.md", .document), ("page", "map.html", .page), ("hologram", "a.xyz", .file),
    ])
    func kinds(sent: String, name: String, kind: ArtifactFile.Kind) throws {
        let json = #"{"kind":"\#(sent)","name":"\#(name)","size":1,"path":"a/\#(name)"}"#
        #expect(try JSONDecoder().decode(ArtifactFile.self, from: Data(json.utf8)).kind == kind)
    }

    /// A PDF of one page whose forms each draw the next ten times over, `depth` deep.
    private static func nestedPDF(depth: Int) -> Data {
        let forms: [String] = (0...depth).map { level in
            let words: String = level == depth ? "0 0 9 9 re f" : String(repeating: "/F Do ", count: 10)
            let next: String = level == depth ? "" : "/Resources<</XObject<</F \(level + 5) 0 R>>>>"
            return "<</Type/XObject/Subtype/Form/BBox[0 0 99 99]\(next)/Length \(words.utf8.count)>>stream\n\(words)\nendstream"
        }
        var objects: [String] = [
            "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>",
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 99 99]/Contents \(depth + 5) 0 R/Resources<</XObject<</F 4 0 R>>>>>>",
        ]
        objects += forms
        objects.append("<</Length 5>>stream\n/F Do\nendstream")
        var pdf = "%PDF-1.4\n"
        var places: [Int] = []
        for (index, object) in objects.enumerated() {
            places.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\(object)endobj\n"
        }
        let table = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for place in places { pdf += String(format: "%010d 00000 n \n", place) }
        return Data((pdf + "trailer<</Size \(objects.count + 1)/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF").utf8)
    }

    /// One test for both: while the slow PDF goes on, no other is drawn.
    @Test("A PDF shows its first page; one that takes too long keeps its sign and holds up no other kind")
    func pdf() async throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 300)).pdfData { context in
            for (top, bottom) in [(UIColor.red, UIColor.blue), (.green, .green)] {
                context.beginPage()
                top.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 200, height: 150))
                bottom.setFill()
                context.fill(CGRect(x: 0, y: 150, width: 200, height: 150))
            }
        }
        let pixels = try Pixels(#require(try await Self.preview(.document, "plan.pdf", data)))
        #expect(pixels.isNear(.red, 0.5, 0.25))
        #expect(pixels.isNear(.blue, 0.5, 0.75))
        #expect(Double(pixels.width) / Double(pixels.height) < 0.7)
        #expect(try await Self.preview(.document, "broken.pdf", "no PDF") == nil)
        #expect(try await Self.preview(.document, "flat.pdf", Self.nestedPDF(depth: 1)) != nil)

        #expect(try await Self.preview(.document, "deep.pdf", Self.nestedPDF(depth: 7)) == nil)
        // PDFKit is still at it: another PDF waits for a later try, any other kind is made.
        await #expect(throws: ArtifactPreviews.Trouble.failed) { try await Self.preview(.document, "plan.pdf", data) }
        #expect(try await Self.preview(.page, "map.html", "<body><h1>Map</h1></body>") != nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(120)) { !ArtifactStills.isDrawingPDF })
        #expect(try await Self.preview(.document, "plan.pdf", data) != nil)
    }

    @Test("A document shows its first lines as words of a size to read")
    func documentLines() async throws {
        let short = try Pixels(#require(try await Self.preview(.document, "plan.md", "# Plan\n\nSow\n\nWater\n")))
        #expect(short.lines == 3)
        // However long it is: the square has room for about ten lines, never for a page of them.
        let long = "# Plan\n\n" + (1...200).map { "Row \($0)\n\n" }.joined()
        let small = try Pixels(#require(try await Self.preview(.document, "plan.md", long, pixels: 46)))
        #expect((2...6).contains(small.lines))
        #expect(try await Self.preview(.document, "empty.md", "\n \n") == nil)
        #expect(try await Self.preview(.document, "bytes.txt", Data([80, 0, 1, 2])) == nil)
    }

    @Test("A table shows its heads over its first rows")
    func tableRows() async throws {
        let palette = ThemeRuntimeState.currentPalette().ui
        let image = try #require(try await Self.preview(.document, "beds.csv", "Bed,Plants\nNorth,12\nSouth,8\n"))
        let pixels = try Pixels(image)
        #expect(pixels.isNear(palette.bgHighlight, 0.99, 0.02))
        #expect(pixels.alpha(0.99, 0.9) == 0)
        // Heads and two rows, each with its rule under it.
        #expect(pixels.lines >= 3)
        let other = try #require(try await Self.preview(.document, "beds.csv", "Bed,Plants\nEast,12\nSouth,8\n"))
        #expect(image.pngData() != other.pngData())
    }

    @Test("A diff shows its first changes in the diff's colours")
    func diffLines() async throws {
        let colors = DiffAttributedStringBuilder.painterColors()
        let patch = "--- a/beds.md\n+++ b/beds.md\n@@ -1,5 +1,5 @@\n one\n two\n three\n-Leeks\n+Beans\n four\n"
        let pixels = try Pixels(#require(try await Self.preview(.diff, "beds.diff", patch)))
        // One line before the change, then what went and what came: rows of 16 of 120 pixels.
        #expect(pixels.alpha(0.005, 8.0 / 120) == 0)
        #expect(pixels.isNear(colors.removedBar, 0.005, 24.0 / 120))
        #expect(pixels.isNear(colors.addedBar, 0.005, 40.0 / 120))
        #expect(pixels.alpha(0.005, 56.0 / 120) == 0)
    }

    @Test("A drawing shows what the file draws")
    func svg() async throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100">
        <rect width="100" height="100" fill="#ff0000"/><rect x="100" width="100" height="100" fill="#0000ff"/></svg>
        """
        let pixels = try Pixels(#require(try await Self.preview(.drawing, "beds.svg", svg)))
        #expect(pixels.isNear(.red, 0.25, 0.5))
        #expect(pixels.isNear(.blue, 0.75, 0.5))
        // Sharp up to its top: it is drawn where the status bar is.
        #expect(pixels.isNear(.red, 0.47, 0.03))
        #expect(pixels.isNear(.blue, 0.53, 0.03))
        #expect(pixels.width == pixels.height * 2)
        #expect(try await Self.preview(.drawing, "empty.svg", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 9 9"></svg>"#) == nil)
    }

    @Test("A page shows its top as it is written, and none of its scripts ran")
    func page() async throws {
        let html = """
        <!doctype html><html><head><meta http-equiv="refresh" content="0;url=other.html">
        <style>body{margin:0;background:#00ff00}div{height:195px;background:#ff0000}</style></head>
        <body onload="document.body.innerHTML=''"><div></div><noscript>Turn on scripts</noscript>
        <script>document.body.style.background = "#0000ff"; alert("hello")</script></body></html>
        """
        let pixels = try Pixels(#require(try await Self.preview(.page, "map.html", html)))
        #expect(pixels.isNear(.red, 0.5, 0.25))
        #expect(pixels.isNear(.green, 0.5, 0.75))
    }

    @Test("A page that is nothing without its scripts, or without files beside it, has no still", arguments: [
        #"<body><noscript>Turn on scripts</noscript><script>document.body.innerHTML = "<h1>Map</h1>"</script></body>"#,
        #"<head><link rel="stylesheet" href="map.css"></head><body><h1>Map</h1></body>"#,
        #"<body><h1>Map</h1><img src="beds.png"></body>"#,
    ])
    func pageWithoutStill(html: String) async throws {
        #expect(try await Self.preview(.page, "map.html", html) == nil)
    }

    @Test("A page of heads that never end is drawn as fast as any other")
    func endlessHeads() async throws {
        let started = ContinuousClock.now
        let html = "<!doctype html><body><h1>Map</h1></body>" + String(repeating: "<head ", count: 40_000)
        #expect(try await Self.preview(.page, "map.html", html) != nil)
        // Searching it for its head took minutes, on the main thread. The rest is room for a busy machine.
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    @Test("A 3D model shows its shape")
    func model() async throws {
        let obj = """
        v -1 -1 -1\nv 1 -1 -1\nv 1 1 -1\nv -1 1 -1\nv -1 -1 1\nv 1 -1 1\nv 1 1 1\nv -1 1 1
        f 5 6 7 8\nf 2 1 4 3\nf 1 5 8 4\nf 6 2 3 7\nf 8 7 3 4\nf 1 2 6 5
        """
        let pixels = try Pixels(#require(try await Self.preview(.file, "pot.obj", obj)))
        #expect(pixels.alpha(0.5, 0.5) == 255)
        #expect(pixels.alpha(0.02, 0.02) == 0)
        #expect(try await Self.preview(.file, "broken.stl", "no model") == nil)
    }

    // MARK: The view

    /// A window with a preview in it.
    private static func window(_ view: UIView) -> UIWindow {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        window.addSubview(view)
        window.isHidden = false
        return window
    }

    @Test("A still nobody waits for any more is given up, and the next one is made")
    func cancelled() async throws {
        let html = Data("<body style='background:#ff0000'><h1>Map</h1></body>".utf8)
        let loader = Place(.success(html)).loader(), file = Self.file(.page, "map.html", size: html.count)
        let gone = Task { try await ArtifactPreviews.preview(of: file, from: loader, pixels: 60) }
        await Task.yield()
        gone.cancel()
        await #expect(throws: CancellationError.self) { try await gone.value }
        #expect(ArtifactPreviews.last(file, from: loader, pixels: 60) == nil)
        #expect(try await ArtifactPreviews.preview(of: file, from: loader, pixels: 60) != nil)
    }

    @Test("A preview is read while its view is on screen, and again when it comes back unfinished")
    func onScreen() async throws {
        let place = Place(.success(Self.png(80)))
        let gate = AsyncGate()
        place.gate = gate
        let view = ArtifactPreviewView()
        var shown = 0
        view.onTrouble = { if $0 == nil { shown += 1 } }
        view.apply(Self.file(), side: 40, from: place.loader(), look: Self.look)
        await Task.yield()
        #expect(place.asked == 0)

        let window = Self.window(view)
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition { place.asked == 1 })
        view.removeFromSuperview()
        let before = shown
        await gate.open()
        window.addSubview(view)
        #expect(await waitForMainActorCondition { shown == before + 2 && place.asked == 2 && view.trouble == nil })
        view.removeFromSuperview()
        window.addSubview(view)
        await Task.yield()
        #expect(place.asked == 2)
    }

    @Test("A failed picture is read again when its owner asks, a changed one isn't")
    func retry() async {
        let place = Place(.failure(APIError.server(status: 500, message: "no")))
        let view = ArtifactPreviewView()
        var troubles: [ArtifactPreviews.Trouble?] = []
        view.onTrouble = { troubles.append($0) }
        let window = Self.window(view)
        defer { hideTestWindow(window) }
        view.apply(Self.file(), side: 40, from: place.loader(), look: Self.look)
        #expect(await waitForMainActorCondition { view.trouble == .failed })

        place.result = .failure(APIError.server(status: 409, message: "no"))
        view.retry()
        #expect(await waitForMainActorCondition { view.trouble == .changed })

        place.result = .success(Self.png(80))
        view.retry()
        #expect(place.asked == 2)
        #expect(troubles.last == .changed)
    }
}
