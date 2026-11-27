import Foundation
import XCTest

/// Paired-server proof that a note's 3D embed comes back after the reader parks
/// it: the card loads, the page scrolls it away, and scrolling back loads the
/// model again. A parked card used to keep its cancelled download and stay on
/// "Loading 3D scene". Run through `clients/apple/scripts/e2e.sh --native`.
///
/// The embed sits far enough down the note that the reader's first-paint runway
/// does not prepare it: the cell that scrolls it into view owns the card, which
/// is the case whose park cancels the download.
@MainActor
final class NoteModel3DEmbedE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""

    override var e2eLaunchesWorkspaceHomeOnly: Bool { true }

    override var e2eRequiresFreshLaunch: Bool { true }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "note-model-\(suffix)"
        let directoryName = "oppi-e2e-note-model-\(suffix)"
        let fixture = try createLabWorkspaceFileFixture(
            directoryName: directoryName,
            filename: Self.noteName,
            base64: Data(Self.note.utf8).base64EncodedString()
        )
        _ = try createLabWorkspaceFileFixture(
            directoryName: directoryName,
            filename: Self.modelName,
            base64: Self.modelBase64
        )
        _ = try createLabWorkspace(named: workspaceName, hostMount: fixture.hostMount)
    }

    func testTheModelLoadsAgainAfterTheReaderParksTheCard() throws {
        XCTAssertTrue(revealWorkspace(named: workspaceName, timeout: 25), "Seeded workspace did not appear")
        app.buttons["workspace.open.\(workspaceName)"].coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50)).tap()
        XCTAssertTrue(app.buttons["workspace.files.open"].waitForExistence(timeout: 15), "Workspace detail did not load")
        tap(app.buttons["workspace.files.open"], named: "workspace files button")

        let row = app.staticTexts[Self.noteName]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The note is not listed")
        tap(row, named: "note row")

        // The model's size and triangle count are published only while a scene
        // is installed, so this element is the card's scene, not its chrome.
        let scene = app.staticTexts["model3D.info"]
        XCTAssertTrue(scroll(.down, until: scene, maxSwipes: 40), "The 3D model never loaded")
        try saveLabScreenshot(name: "model-loaded")
        hold(1.2)

        // Past the card: the reader recycles the cell and tears its scene down.
        XCTAssertTrue(
            scroll(.up, untilFailing: scene, maxSwipes: 20),
            "The reader never parked the card, so this journey cannot show the reload"
        )
        try saveLabScreenshot(name: "model-away")
        hold(1.2)

        XCTAssertTrue(
            scroll(.down, until: scene, maxSwipes: 40),
            "The returning card never loaded its model again"
        )
        try saveLabScreenshot(name: "model-back")
        hold(1.2)
    }

    /// A recording reads the states only if each one stays on screen long
    /// enough to be seen.
    private func hold(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private enum ScrollDirection { case up, down }

    /// One slow swipe per check. A drag gesture is no good here: the reader's
    /// text is selectable, so a press-and-drag selects instead of scrolling.
    private func scroll(_ direction: ScrollDirection, until element: XCUIElement, maxSwipes: Int) -> Bool {
        for _ in 0..<maxSwipes {
            if element.exists { return true }
            step(direction)
        }
        return element.exists
    }

    /// The same, for the moment the element leaves the reader's tree.
    private func scroll(_ direction: ScrollDirection, untilFailing element: XCUIElement, maxSwipes: Int) -> Bool {
        for _ in 0..<maxSwipes {
            if !element.exists { return true }
            step(direction)
        }
        return !element.exists
    }

    private func step(_ direction: ScrollDirection) {
        if direction == .down {
            app.swipeUp(velocity: .slow)
        } else {
            app.swipeDown(velocity: .slow)
        }
    }

    nonisolated private static let noteName = "engine-note.md"
    nonisolated private static let modelName = "cube.usdz"

    /// The card sits about five screens down, past the reader's first-paint
    /// runway, with more prose below it so it can be scrolled off.
    nonisolated private static let note = """
    # Engine note

    """ + (1...48).map { "Paragraph \($0) fills the page above the model, so the reader has to scroll to reach it." }
        .joined(separator: "\n\n")
        + "\n\n![[cube.usdz]]\n\n"
        + (1...12).map { "Paragraph \($0) below the model, so scrolling on parks the card." }
            .joined(separator: "\n\n")

    /// One cube as a real USDZ (1,806 bytes, zipped by `/usr/bin/usdzip` from the
    /// ASCII layer below), so RealityKit loads it through the app's own
    /// `/files/current` download. Nothing in the fixture is a mock.
    nonisolated private static let modelBase64 = """
    UEsDBAoAAAAAAMCrel12BGagaAYAAGgGAAAJABkAY3ViZS51c2RhhhkVAAAAAAAAAAAAAAAAAAAAAAAAAAAAACN1c2RhIDEuMAoo
    CiAgICBkZWZhdWx0UHJpbSA9ICJDdWJlIgogICAgbWV0ZXJzUGVyVW5pdCA9IDEKICAgIHVwQXhpcyA9ICJZIgopCgpkZWYgWGZv
    cm0gIkN1YmUiICgKICAgIGtpbmQgPSAiY29tcG9uZW50IgopCnsKICAgIGRlZiBNZXNoICJHZW9tZXRyeSIKICAgIHsKICAgICAg
    ICB1bmlmb3JtIGJvb2wgZG91YmxlU2lkZWQgPSAwCiAgICAgICAgaW50W10gZmFjZVZlcnRleENvdW50cyA9IFs0LCA0LCA0LCA0
    LCA0LCA0XQogICAgICAgIGludFtdIGZhY2VWZXJ0ZXhJbmRpY2VzID0gWzAsIDEsIDIsIDMsIDEsIDUsIDYsIDIsIDUsIDQsIDcs
    IDYsIDQsIDAsIDMsIDcsIDMsIDIsIDYsIDcsIDQsIDUsIDEsIDBdCiAgICAgICAgbm9ybWFsM2ZbXSBub3JtYWxzID0gWwogICAg
    ICAgICAgICAoMCwgMCwgMSksICgwLCAwLCAxKSwgKDAsIDAsIDEpLCAoMCwgMCwgMSksCiAgICAgICAgICAgICgxLCAwLCAwKSwg
    KDEsIDAsIDApLCAoMSwgMCwgMCksICgxLCAwLCAwKSwKICAgICAgICAgICAgKDAsIDAsIC0xKSwgKDAsIDAsIC0xKSwgKDAsIDAs
    IC0xKSwgKDAsIDAsIC0xKSwKICAgICAgICAgICAgKC0xLCAwLCAwKSwgKC0xLCAwLCAwKSwgKC0xLCAwLCAwKSwgKC0xLCAwLCAw
    KSwKICAgICAgICAgICAgKDAsIDEsIDApLCAoMCwgMSwgMCksICgwLCAxLCAwKSwgKDAsIDEsIDApLAogICAgICAgICAgICAoMCwg
    LTEsIDApLCAoMCwgLTEsIDApLCAoMCwgLTEsIDApLCAoMCwgLTEsIDApCiAgICAgICAgXSAoCiAgICAgICAgICAgIGludGVycG9s
    YXRpb24gPSAiZmFjZVZhcnlpbmciCiAgICAgICAgKQogICAgICAgIHBvaW50M2ZbXSBwb2ludHMgPSBbCiAgICAgICAgICAgICgt
    MC41LCAtMC41LCAwLjUpLCAoMC41LCAtMC41LCAwLjUpLCAoMC41LCAwLjUsIDAuNSksICgtMC41LCAwLjUsIDAuNSksCiAgICAg
    ICAgICAgICgtMC41LCAtMC41LCAtMC41KSwgKDAuNSwgLTAuNSwgLTAuNSksICgwLjUsIDAuNSwgLTAuNSksICgtMC41LCAwLjUs
    IC0wLjUpCiAgICAgICAgXQogICAgICAgIHRleENvb3JkMmZbXSBwcmltdmFyczpzdCA9IFsKICAgICAgICAgICAgKDAsIDApLCAo
    MSwgMCksICgxLCAxKSwgKDAsIDEpCiAgICAgICAgXSAoCiAgICAgICAgICAgIGludGVycG9sYXRpb24gPSAiZmFjZVZhcnlpbmci
    CiAgICAgICAgKQogICAgICAgIHVuaWZvcm0gdG9rZW4gc3ViZGl2aXNpb25TY2hlbWUgPSAibm9uZSIKICAgICAgICByZWwgbWF0
    ZXJpYWw6YmluZGluZyA9IDwvQ3ViZS9NYXQ+CiAgICB9CgogICAgZGVmIE1hdGVyaWFsICJNYXQiCiAgICB7CiAgICAgICAgdG9r
    ZW4gb3V0cHV0czpzdXJmYWNlLmNvbm5lY3QgPSA8L0N1YmUvTWF0L1ByZXZpZXcub3V0cHV0czpzdXJmYWNlPgoKICAgICAgICBk
    ZWYgU2hhZGVyICJQcmV2aWV3IgogICAgICAgIHsKICAgICAgICAgICAgdW5pZm9ybSB0b2tlbiBpbmZvOmlkID0gIlVzZFByZXZp
    ZXdTdXJmYWNlIgogICAgICAgICAgICBjb2xvcjNmIGlucHV0czpkaWZmdXNlQ29sb3IgPSAoMC4zOCwgMC42MiwgMC45MikKICAg
    ICAgICAgICAgZmxvYXQgaW5wdXRzOm1ldGFsbGljID0gMAogICAgICAgICAgICBmbG9hdCBpbnB1dHM6cm91Z2huZXNzID0gMC4z
    NQogICAgICAgICAgICB0b2tlbiBvdXRwdXRzOnN1cmZhY2UKICAgICAgICB9CiAgICB9Cn0KUEsBAgAACgAAAAAAwKt6XXYEZqBo
    BgAAaAYAAAkAGQAAAAAAAAAAAAAAAAAAAGN1YmUudXNkYYYZFQAAAAAAAAAAAAAAAAAAAAAAAAAAAABQSwUGAAAAAAEAAQBQAAAA
    qAYAAAAA
    """

    /// The layer inside the archive, to rebuild it with
    /// `usdzip cube.usdz cube.usda`:
    ///
    /// #usda 1.0
    /// (
    ///     defaultPrim = "Cube"
    ///     metersPerUnit = 1
    ///     upAxis = "Y"
    /// )
    ///
    /// def Xform "Cube" (
    ///     kind = "component"
    /// )
    /// {
    ///     def Mesh "Geometry"
    ///     {
    ///         uniform bool doubleSided = 0
    ///         int[] faceVertexCounts = [4, 4, 4, 4, 4, 4]
    ///         int[] faceVertexIndices = [0, 1, 2, 3, 1, 5, 6, 2, 5, 4, 7, 6, 4, 0, 3, 7, 3, 2, 6, 7, 4, 5, 1, 0]
    ///         normal3f[] normals = [
    ///             (0, 0, 1), (0, 0, 1), (0, 0, 1), (0, 0, 1),
    ///             (1, 0, 0), (1, 0, 0), (1, 0, 0), (1, 0, 0),
    ///             (0, 0, -1), (0, 0, -1), (0, 0, -1), (0, 0, -1),
    ///             (-1, 0, 0), (-1, 0, 0), (-1, 0, 0), (-1, 0, 0),
    ///             (0, 1, 0), (0, 1, 0), (0, 1, 0), (0, 1, 0),
    ///             (0, -1, 0), (0, -1, 0), (0, -1, 0), (0, -1, 0)
    ///         ] (
    ///             interpolation = "faceVarying"
    ///         )
    ///         point3f[] points = [
    ///             (-0.5, -0.5, 0.5), (0.5, -0.5, 0.5), (0.5, 0.5, 0.5), (-0.5, 0.5, 0.5),
    ///             (-0.5, -0.5, -0.5), (0.5, -0.5, -0.5), (0.5, 0.5, -0.5), (-0.5, 0.5, -0.5)
    ///         ]
    ///         texCoord2f[] primvars:st = [
    ///             (0, 0), (1, 0), (1, 1), (0, 1)
    ///         ] (
    ///             interpolation = "faceVarying"
    ///         )
    ///         uniform token subdivisionScheme = "none"
    ///         rel material:binding = </Cube/Mat>
    ///     }
    ///
    ///     def Material "Mat"
    ///     {
    ///         token outputs:surface.connect = </Cube/Mat/Preview.outputs:surface>
    ///
    ///         def Shader "Preview"
    ///         {
    ///             uniform token info:id = "UsdPreviewSurface"
    ///             color3f inputs:diffuseColor = (0.38, 0.62, 0.92)
    ///             float inputs:metallic = 0
    ///             float inputs:roughness = 0.35
    ///             token outputs:surface
    ///         }
    ///     }
    /// }
}
