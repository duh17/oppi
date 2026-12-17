import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("SSH terminal working directory")
struct SSHTerminalWorkingDirectoryTests {
    @Test func osc7FileURLKeepsOnlyThePath() {
        #expect(SSHTerminalWorkingDirectory.path(from: "file://mac-studio/Users/alex/workspace") == "/Users/alex/workspace")
        #expect(SSHTerminalWorkingDirectory.path(from: "file:///Users/alex") == "/Users/alex")
        #expect(SSHTerminalWorkingDirectory.path(from: "FILE://Host/tmp/x") == "/tmp/x")
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/a%20b/c") == "/a b/c")
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/Users/alex/") == "/Users/alex")
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/") == "/")
        #expect(SSHTerminalWorkingDirectory.path(from: "  file://host/tmp  ") == "/tmp")
    }

    @Test func theReportedHostDecidesWhetherTheFolderIsUsable() {
        let first = SSHTerminalWorkingDirectory.report(from: "file://mac-studio/Users/alex/workspace")
        #expect(first == .init(host: "mac-studio", path: "/Users/alex/workspace"))
        #expect(first?.folder(firstHost: nil) == "/Users/alex/workspace")
        #expect(first?.folder(firstHost: "mac-studio") == "/Users/alex/workspace")
        #expect(first?.folder(firstHost: "other-box") == nil, "a nested shell on another host is unknown here")
        // A host that says nothing about the machine is always usable.
        #expect(SSHTerminalWorkingDirectory.report(from: "file:///tmp/x")?.isLocal == true)
        #expect(SSHTerminalWorkingDirectory.report(from: "file://localhost/tmp/x")?.folder(firstHost: "mac-studio") == "/tmp/x")
        #expect(SSHTerminalWorkingDirectory.report(from: "file://Mac-Studio./tmp")?.host == "mac-studio")
    }

    @Test func onlyFileURLsAreAFolder() {
        #expect(SSHTerminalWorkingDirectory.path(from: "") == nil)
        #expect(SSHTerminalWorkingDirectory.path(from: "/Users/alex") == nil, "a bare path is not OSC 7")
        #expect(SSHTerminalWorkingDirectory.path(from: "file:/tmp/x") == "/tmp/x", "a local file URL either way")
        #expect(SSHTerminalWorkingDirectory.path(from: "https://example.com/a") == nil)
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/tmp?x=1") == nil)
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/tmp#y") == nil)
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/a\u{0}b") == nil)
        #expect(SSHTerminalWorkingDirectory.path(from: "file://host/" + String(repeating: "a", count: 5000)) == nil)
    }

    @Test func normalizeCollapsesDotSegmentsAndTrailingSlashes() {
        #expect(SSHTerminalWorkingDirectory.normalize("/a/b/../c") == "/a/c")
        #expect(SSHTerminalWorkingDirectory.normalize("/a/./b") == "/a/b")
        #expect(SSHTerminalWorkingDirectory.normalize("/a//b//") == "/a/b")
        #expect(SSHTerminalWorkingDirectory.normalize("/..") == "/", "never above the root")
        #expect(SSHTerminalWorkingDirectory.normalize("relative/x") == nil)
    }

    @Test @MainActor func enginePublishesTheShellFolderAndClearsItOnReset() throws {
        let engine = try SSHTerminalEngine(geometry: .init(columns: 40, rows: 6)) { _ in }
        #expect(engine.workingDirectory.isEmpty)
        engine.receive(Data("\u{1b}]7;file://mac-studio/Users/alex/workspace/oppi\u{1b}\\".utf8))
        #expect(engine.workingDirectory == "/Users/alex/workspace/oppi")
        engine.receive(Data("\u{1b}]7;file://mac-studio/tmp/a%20b\u{7}".utf8))
        #expect(engine.workingDirectory == "/tmp/a b", "BEL-terminated OSC 7 reads the same")
        // A nested shell on another machine must not resolve this server's paths.
        engine.receive(Data("\u{1b}]7;file://other-box/srv/x\u{1b}\\".utf8))
        #expect(engine.workingDirectory.isEmpty)
        engine.receive(Data("\u{1b}]7;file://mac-studio/tmp/c\u{1b}\\".utf8))
        #expect(engine.workingDirectory == "/tmp/c", "the first host still counts")
        // RIS clears the folder with the title and the program records.
        engine.receive(Data("\u{1b}c".utf8))
        #expect(engine.workingDirectory.isEmpty)
    }
}

@Suite("SSH terminal open targets")
struct SSHTerminalOpenResolutionTests {
    private let folder = "/Users/alex/workspace/oppi"

    private func line(_ number: Int) -> SourceLineAnchor? { SourceLineAnchor(startLine: number, endLine: number) }

    @Test func trailingLineAndColumnBecomeTheLineOnlyForPaths() {
        #expect(SSHTerminalOpenResolution.splittingLineColumn("/a/b.swift:42") == ("/a/b.swift", line(42)))
        #expect(SSHTerminalOpenResolution.splittingLineColumn("/a/b.swift:12:3") == ("/a/b.swift", line(12)))
        #expect(SSHTerminalOpenResolution.splittingLineColumn("src/x.swift:1") == ("src/x.swift", line(1)))
        #expect(SSHTerminalOpenResolution.splittingLineColumn("error:") == ("error:", nil))
        #expect(SSHTerminalOpenResolution.splittingLineColumn("a:b") == ("a:b", nil))
        #expect(SSHTerminalOpenResolution.splittingLineColumn("/a/b.swift:0") == ("/a/b.swift", nil), "no line 0")
        // A URL is resolved whole, so its port is not read as a line number.
        #expect(
            SSHTerminalOpenResolution.target(text: "http://localhost:5173", hyperlink: nil, folder: nil)
                == .web(url: URL(string: "http://localhost:5173")!, hostLabel: "localhost")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "https://ex.com:8443/x", hyperlink: nil, folder: nil)
                == .web(url: URL(string: "https://ex.com:8443/x")!, hostLabel: "ex.com")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "/a/b.swift:12:3", hyperlink: nil, folder: nil)
                == .path("/a/b.swift", line: line(12))
        )
    }

    @Test func webLinksOpenOnlyForHTTPAndHTTPS() {
        #expect(
            SSHTerminalOpenResolution.target(text: "https://example.com/a/b?x=1", hyperlink: nil, folder: nil)
                == .web(url: URL(string: "https://example.com/a/b?x=1")!, hostLabel: "example.com")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "http://user@host.test:8080/x", hyperlink: nil, folder: nil)
                == .web(url: URL(string: "http://user@host.test:8080/x")!, hostLabel: "host.test")
        )
        #expect(SSHTerminalOpenResolution.target(text: "mailto:a@b.test", hyperlink: nil, folder: nil) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "ftp://example.com/a", hyperlink: nil, folder: nil) == nil)
    }

    @Test func anOSC8LinkWinsOverItsWordAndOtherSchemesAreNotOpened() {
        #expect(
            SSHTerminalOpenResolution.target(
                text: "the docs", hyperlink: "https://example.com/docs", folder: nil
            ) == .web(url: URL(string: "https://example.com/docs")!, hostLabel: "example.com")
        )
        #expect(
            SSHTerminalOpenResolution.target(
                text: "open", hyperlink: "vscode://file/tmp/x", folder: folder
            ) == nil,
            "a link with another scheme is a Copy, not a fallback to the word"
        )
    }

    @Test func pathsResolveAgainstTheShellFolder() {
        #expect(
            SSHTerminalOpenResolution.target(text: "/usr/local/bin/thing", hyperlink: nil, folder: nil)
                == .path("/usr/local/bin/thing")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "Sources/App.swift", hyperlink: nil, folder: folder)
                == .path("/Users/alex/workspace/oppi/Sources/App.swift")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "../other/x.md", hyperlink: nil, folder: folder)
                == .path("/Users/alex/workspace/other/x.md")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "README.md", hyperlink: nil, folder: folder)
                == .path("/Users/alex/workspace/oppi/README.md")
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "src/x.swift:42", hyperlink: nil, folder: folder)
                == .path("/Users/alex/workspace/oppi/src/x.swift", line: line(42))
        )
        #expect(
            SSHTerminalOpenResolution.target(text: "~/notes.md", hyperlink: nil, folder: nil)
                == .path("~/notes.md"),
            "a home-relative path resolves on the server, which knows its home"
        )
    }

    /// Pi prints `[the event ring](server/src/session-broadcast.ts#L194)` as
    /// an OSC 8 link to that path: it opens relative to the shell's folder,
    /// at the line, like a chat's file link.
    @Test func anOSC8PathLinkOpensAtItsLine() {
        func link(_ address: String, folder: String? = folder) -> SSHTerminalOpenTarget? {
            SSHTerminalOpenResolution.target(
                text: "label", hyperlink: address, folder: folder,
                shellHost: "mac-studio.local", sshHost: "mac-studio.tail1234.ts.net"
            )
        }
        let file = "/Users/alex/workspace/oppi/server/src/session-broadcast.ts"
        #expect(link("server/src/session-broadcast.ts#L194") == .path(file, line: line(194)))
        #expect(link("server/src/session-broadcast.ts:194") == .path(file, line: line(194)))
        #expect(link("server/src/session-broadcast.ts:194:5") == .path(file, line: line(194)))
        #expect(link("server/src/session-broadcast.ts#L194-L200") == .path(file, line: SourceLineAnchor(startLine: 194, endLine: 200)))
        #expect(link("server/src/session-broadcast.ts#intro") == .path(file), "a fragment that is no line opens the file")
        #expect(link("./server/../server/src/session-broadcast.ts") == .path(file))
        #expect(link("/Users/alex/notes.md#L3") == .path("/Users/alex/notes.md", line: line(3)))
        #expect(link("~/notes.md#L3", folder: nil) == .path("~/notes.md", line: line(3)))
        #expect(link("README.md:42") == .path("/Users/alex/workspace/oppi/README.md", line: line(42)), "a line, not a scheme")
        #expect(link("Makefile") == .path("/Users/alex/workspace/oppi/Makefile"), "the program said it is a path")
        #expect(link("docs/a%20b.md") == .path("/Users/alex/workspace/oppi/docs/a b.md"))
        #expect(link("server/src/session-broadcast.ts#L194", folder: nil) == nil, "relative with no folder")
        #expect(link("~/../etc/passwd") == nil, "never above home")
    }

    /// A `file://` link is a path only on this machine: no host, `localhost`,
    /// the shell's own OSC 7 machine, or the SSH host by the paired-server
    /// name rules. Another machine's file is not this server's.
    @Test func aFileURILinkOpensOnlyOnThisMachine() {
        func link(_ address: String) -> SSHTerminalOpenTarget? {
            SSHTerminalOpenResolution.target(
                text: "x", hyperlink: address, folder: folder,
                shellHost: "mac-studio.local", sshHost: "mac-studio.tail1234.ts.net"
            )
        }
        #expect(link("file:///Users/alex/a.swift#L7") == .path("/Users/alex/a.swift", line: line(7)))
        #expect(link("file://localhost/Users/alex/a.swift") == .path("/Users/alex/a.swift"))
        #expect(link("file://Mac-Studio.local/Users/alex/a%20b.swift") == .path("/Users/alex/a b.swift"))
        #expect(link("file://mac-studio/Users/alex/a.swift") == .path("/Users/alex/a.swift"), "the SSH host's short name")
        #expect(link("file://other-box/Users/alex/a.swift") == nil)
        #expect(link("file://mac-studio-2/Users/alex/a.swift") == nil)
        #expect(link("file://host/a?x=1") == nil)
    }

    @Test func anOSC8WebLinkStaysAWebPage() {
        let page = SSHTerminalOpenResolution.target(
            text: "docs", hyperlink: "https://example.com/docs#L5", folder: folder
        )
        #expect(page == .web(url: URL(string: "https://example.com/docs#L5")!, hostLabel: "example.com"))
        #expect(SSHTerminalOpenResolution.target(text: "x", hyperlink: "mailto:a@b.test", folder: folder) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "x", hyperlink: "ftp://example.com/a", folder: folder) == nil)
    }

    @Test func aRelativePathWithNoFolderIsNotOpened() {
        #expect(SSHTerminalOpenResolution.target(text: "Sources/App.swift", hyperlink: nil, folder: nil) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "README.md", hyperlink: nil, folder: nil) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "..", hyperlink: nil, folder: folder) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "", hyperlink: nil, folder: folder) == nil)
        #expect(SSHTerminalOpenResolution.target(text: nil, hyperlink: nil, folder: folder) == nil)
        #expect(
            SSHTerminalOpenResolution.target(text: "two words/x", hyperlink: nil, folder: folder) == nil,
            "a word split by a space is not one path"
        )
    }

    @Test func aHomePathCannotClimbAboveHome() {
        #expect(SSHTerminalOpenResolution.target(text: "~/../x", hyperlink: nil, folder: nil) == nil)
        #expect(SSHTerminalOpenResolution.target(text: "~/a/../b", hyperlink: nil, folder: nil) == .path("~/b"))
        #expect(SSHTerminalPathResolution.normalizingRelative("../x") == nil)
        #expect(SSHTerminalPathResolution.normalizingRelative("a/../../x") == nil)
        #expect(SSHTerminalPathResolution.normalizingRelative("") == nil)
    }

    @Test func aFolderThatIsRelativeIsNotUsableAsABase() {
        #expect(
            SSHTerminalOpenResolution.target(text: "a/b", hyperlink: nil, folder: "relative/folder") == nil
        )
    }
}

@Suite("SSH terminal paired server match")
struct SSHTerminalServerMatchTests {
    private let paired: [(id: String, host: String)] = [
        (id: "studio", host: "mac-studio.tail1234.ts.net"),
        (id: "mini", host: "mac-mini"),
        (id: "box", host: "192.0.2.10"),
    ]

    @Test func hostAndTailnetNameAreTheSameMachine() {
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio", paired: paired) == "studio")
        #expect(SSHTerminalServerMatch.serverId(forHost: "Mac-Studio", paired: paired) == "studio")
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio.tail1234.ts.net", paired: paired) == "studio")
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio.tail1234.ts.net.", paired: paired) == "studio")
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-mini.", paired: paired) == "mini")
        #expect(SSHTerminalServerMatch.serverId(forHost: "192.0.2.10", paired: paired) == "box")
    }

    /// A Headscale name under the learned suffix shortens like a ts.net name;
    /// with nothing learned it is just another name.
    @Test func learnedTailnetNameAndShortNameAreTheSameMachine() {
        let paired: [(id: String, host: String)] = [(id: "studio", host: "mac-studio.oppi.test")]
        let headscale = TailnetHostMatch(learnedSuffix: "oppi.test")
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio", paired: paired, hostMatch: headscale) == "studio")
        #expect(SSHTerminalServerMatch.serverId(
            forHost: "mac-studio.oppi.test", paired: [(id: "short", host: "mac-studio")], hostMatch: headscale
        ) == "short")
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio", paired: paired, hostMatch: .tailscale) == nil)
    }

    @Test func twoServersWithTheSameShortNameMatchNothing() {
        let ambiguous: [(id: String, host: String)] = [
            (id: "a", host: "mac-studio.a1.ts.net"),
            (id: "b", host: "mac-studio.b2.ts.net"),
        ]
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio", paired: ambiguous) == nil)
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-studio.a1.ts.net", paired: ambiguous) == "a")
    }

    @Test func anotherMachineOrAShorterNameDoesNotMatch() {
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac-mini", paired: [(id: "x", host: "mac-mini-2")]) == nil)
        #expect(SSHTerminalServerMatch.serverId(forHost: "mac", paired: paired) == nil)
        #expect(SSHTerminalServerMatch.serverId(forHost: "192.0.2.11", paired: paired) == nil)
        #expect(SSHTerminalServerMatch.serverId(forHost: "", paired: paired) == nil)
        #expect(SSHTerminalServerMatch.serverId(forHost: "box.local", paired: paired) == nil)
        #expect(
            SSHTerminalServerMatch.serverId(
                forHost: "pc", paired: [(id: "y", host: "pc.example.com")]
            ) == nil,
            "only a tailnet FQDN is the same machine as its short name"
        )
    }
}

@Suite("SSH terminal host path plan")
struct SSHTerminalHostPathPolicyTests {
    private let home = "/Users/alex"

    private func status(
        _ path: String, exists: Bool = true, directory: Bool = false, file: Bool = true
    ) -> HostPathStatus {
        HostPathStatus(
            path: path, resolvedPath: path, exists: exists,
            isDirectory: directory, isFile: file, issue: nil, message: nil
        )
    }

    @Test func insideHomeMeansTheHomeFolderOrBelowIt() {
        #expect(SSHTerminalHostPathPolicy.isInside(home: home, path: "/Users/alex"))
        #expect(SSHTerminalHostPathPolicy.isInside(home: home, path: "/Users/alex/"))
        #expect(SSHTerminalHostPathPolicy.isInside(home: home, path: "/Users/alex/workspace/x"))
        #expect(!SSHTerminalHostPathPolicy.isInside(home: home, path: "/Users/alex2/x"))
        #expect(!SSHTerminalHostPathPolicy.isInside(home: home, path: "/opt/homebrew/bin/brew"))
        #expect(!SSHTerminalHostPathPolicy.isInside(home: home, path: "/Users"))
        #expect(!SSHTerminalHostPathPolicy.isInside(home: "/", path: "/Users/alex/x"), "never every path")
        #expect(!SSHTerminalHostPathPolicy.isInside(home: "relative", path: "relative/x"))
    }

    @Test func aFileOpensInTheViewerAndAFolderInTheBrowser() {
        #expect(
            SSHTerminalHostPathPolicy.plan(status: status("/Users/alex/notes.md"), home: home)
                == .file("/Users/alex/notes.md")
        )
        #expect(
            SSHTerminalHostPathPolicy.plan(status: status("/Users/alex/workspace", directory: true), home: home)
                == .folder("/Users/alex/workspace")
        )
    }

    @Test func pathsOutsideHomeMissingOnesAndOddOnesAreRefused() {
        #expect(
            SSHTerminalHostPathPolicy.plan(status: status("/opt/homebrew/bin/brew"), home: home)
                == .refused("Files open inside the server's home folder.")
        )
        #expect(
            SSHTerminalHostPathPolicy.plan(status: status("/Users/alex/x", exists: false, file: false), home: home)
                == .refused("That path is not on the host.")
        )
        #expect(
            SSHTerminalHostPathPolicy.plan(status: status("/Users/alex/x", file: false), home: home)
                == .refused("That path is not a file or a folder.")
        )
    }

    @Test func browseFilesHereOpensOnlyInsideHome() {
        #expect(SSHTerminalHostPathPolicy.browse(folder: "/Users/alex/workspace", home: home) == .folder("/Users/alex/workspace"))
        #expect(
            SSHTerminalHostPathPolicy.browse(folder: "/opt/homebrew", home: home)
                == .refused("Files open inside the server's home folder.")
        )
    }

    /// The Files browser names host folders home-relative with a trailing
    /// slash; a wrong mapping opens the wrong folder.
    @Test func aFolderMapsToTheBrowsersHomeRelativePath() {
        #expect(SSHTerminalHostPathPolicy.browserPath(folder: "/Users/alex", home: home) == "")
        #expect(SSHTerminalHostPathPolicy.browserPath(folder: "/Users/alex", home: "/Users/alex/") == "")
        #expect(SSHTerminalHostPathPolicy.browserPath(folder: "/Users/alex/workspace/oppi", home: home) == "workspace/oppi/")
        #expect(SSHTerminalHostPathPolicy.browserPath(folder: "/Users/alex/workspace/", home: "/Users/alex/") == "workspace/")
    }

    @Test func aHomeThatIsNotAbsoluteRootsNothing() throws {
        #expect(try SSHTerminalHostPathPolicy.home(status("/Users/alex", directory: true, file: false)) == home)
        #expect(throws: SSHTerminalHostFilesError.self) {
            try SSHTerminalHostPathPolicy.home(status("~", directory: true, file: false))
        }
    }

    /// An OSC 8 path gets the same gate as a word: Open only on a paired
    /// server and inside its home; a web page needs neither.
    @Test func openIsOfferedOnlyForAPairedServersHome() {
        let inside = SSHTerminalOpenTarget.path("/Users/alex/a.swift", line: SourceLineAnchor(startLine: 3, endLine: 3))
        #expect(SSHTerminalHostPathPolicy.offers(inside, isPairedServer: true, home: home))
        #expect(SSHTerminalHostPathPolicy.offers(.path("~/a.swift"), isPairedServer: true, home: home))
        #expect(!SSHTerminalHostPathPolicy.offers(.path("/etc/hosts"), isPairedServer: true, home: home))
        #expect(!SSHTerminalHostPathPolicy.offers(inside, isPairedServer: false, home: home), "another host")
        #expect(SSHTerminalHostPathPolicy.offers(.path("/etc/hosts"), isPairedServer: true, home: nil), "the server decides once asked")
        let page = SSHTerminalOpenTarget.web(url: URL(string: "https://example.com")!, hostLabel: "example.com")
        #expect(SSHTerminalHostPathPolicy.offers(page, isPairedServer: false, home: nil))
    }
}

@Suite("SSH terminal menu header")
struct SSHTerminalMenuHeaderTests {
    @Test func theHeaderNamesTheScreenAndTheFolder() {
        #expect(SSHTerminalMenuHeader.text(title: "pi", folder: "") == "pi")
        #expect(SSHTerminalMenuHeader.text(title: "", folder: "") == "Terminal")
        #expect(SSHTerminalMenuHeader.text(title: "pi", folder: "/Users/alex/workspace") == "pi — /Users/alex/workspace")
        #expect(SSHTerminalMenuHeader.text(title: "  pi  ", folder: "  /tmp  ") == "pi — /tmp")
    }

    @Test func theHostLabelsRequestedFolderIsDroppedOnceTheShellReportsItsOwn() {
        let label = "alex@mac-studio \u{00B7} ~/workspace/oppi"
        // Before the shell reports a folder, the label's own folder is all there is.
        #expect(SSHTerminalMenuHeader.name(shellTitle: "", hostLabel: label, hostName: "alex@mac-studio", shellFolder: "") == label)
        // After, the OSC 7 folder follows the name, so the requested one must not repeat.
        let name = SSHTerminalMenuHeader.name(
            shellTitle: "", hostLabel: label, hostName: "alex@mac-studio", shellFolder: "/Users/alex/workspace/oppi"
        )
        #expect(name == "alex@mac-studio")
        #expect(
            SSHTerminalMenuHeader.text(title: name, folder: "/Users/alex/workspace/oppi")
                == "alex@mac-studio — /Users/alex/workspace/oppi"
        )
        // A title the shell set wins, and no host at all keeps the generic name.
        #expect(SSHTerminalMenuHeader.name(shellTitle: " pi ", hostLabel: label, hostName: nil, shellFolder: "/tmp") == "pi")
        #expect(SSHTerminalMenuHeader.name(shellTitle: "", hostLabel: "", hostName: nil, shellFolder: "") == "Terminal")
        // Without a profile name (a preview), the label stays.
        #expect(SSHTerminalMenuHeader.name(shellTitle: "", hostLabel: "host", hostName: nil, shellFolder: "/tmp") == "host")
    }

    @Test func aLongFolderKeepsItsTail() {
        let long = "/Users/alex/" + Array(repeating: "a-very-long-folder", count: 8).joined(separator: "/")
        let header = SSHTerminalMenuHeader.text(title: "pi", folder: long)
        #expect(header.count <= SSHTerminalMenuHeader.maximumLength)
        #expect(header.hasPrefix("pi — "))
        #expect(header.hasSuffix("a-very-long-folder"))
        #expect(header.contains("…"))
    }
}

@Suite("SSH terminal hold menu title")
@MainActor
struct SSHTerminalHoldMenuTitleTests {
    @Test func openNamesWhereItGoes() {
        #expect(
            SSHTerminalGridView.openTitle(for: .web(url: URL(string: "https://example.com/a")!, hostLabel: "example.com"))
                == "Open example.com"
        )
        #expect(SSHTerminalGridView.openTitle(for: .path("/Users/alex/notes.md")) == "Open notes.md")
        #expect(SSHTerminalGridView.openTitle(for: .path("/")) == "Open")
    }

    @Test func aLinkPathOrURLHoldsOpenCopyAndPaste() throws {
        let held = SSHTerminalHeldCell(text: "src/x.swift:42", spans: [], hyperlink: nil)
        let menu = try #require(SSHTerminalGridView.holdMenu(
            held: held,
            target: .path("/Users/alex/src/x.swift"),
            canPaste: true,
            open: { _ in },
            copy: {},
            copyLink: {},
            paste: {}
        ))
        #expect(menu.children.map(\.title) == ["Open x.swift", "Copy", "Paste"])
        #expect(menu.children.allSatisfy { $0 is UIAction })
    }

    @Test func aWordWithNothingToOpenStillGetsCopyAndPaste() throws {
        // An unpaired host, or a path outside its home: the owner has no
        // target, and Copy must still be there.
        let word = SSHTerminalHeldCell(text: "/opt/homebrew/bin/brew", spans: [], hyperlink: nil)
        let menu = try #require(SSHTerminalGridView.holdMenu(
            held: word,
            target: nil,
            canPaste: true,
            open: { _ in }, copy: {}, copyLink: {}, paste: {}
        ))
        #expect(menu.children.map(\.title) == ["Copy", "Paste"])
        let noClipboard = try #require(SSHTerminalGridView.holdMenu(
            held: word, target: nil, canPaste: false, open: { _ in }, copy: {}, copyLink: {}, paste: {}
        ))
        #expect(noClipboard.children.map(\.title) == ["Copy"])
    }

    @Test func aHiddenLinkAddressIsCopyLinkAndTheVisibleTextIsCopy() throws {
        // OSC 8: the text says "docs", the address is somewhere else.
        let held = SSHTerminalHeldCell(text: "docs", spans: [], hyperlink: "https://example.com/a")
        #expect(SSHTerminalGridView.copyText(for: held) == "docs", "Copy is what the person sees")
        #expect(SSHTerminalGridView.linkText(for: held) == "https://example.com/a")
        #expect(SSHTerminalGridView.copyLinkTitle(for: "https://example.com/a") == "Copy Link to example.com")
        let menu = try #require(SSHTerminalGridView.holdMenu(
            held: held,
            target: .web(url: URL(string: "https://example.com/a")!, hostLabel: "example.com"),
            canPaste: false,
            open: { _ in }, copy: {}, copyLink: {}, paste: {}
        ))
        #expect(menu.children.map(\.title) == ["Open example.com", "Copy Link to example.com", "Copy"])
    }

    @Test func aLinkOnABlankCellOffersOnlyCopyLinkAndLinkTextIsNotCopiedTwice() throws {
        let blank = SSHTerminalHeldCell(text: "", spans: [], hyperlink: "https://example.com/a")
        #expect(SSHTerminalGridView.copyText(for: blank) == nil)
        let menu = try #require(SSHTerminalGridView.holdMenu(
            held: blank, target: nil, canPaste: false, open: { _ in }, copy: {}, copyLink: {}, paste: {}
        ))
        #expect(menu.children.map(\.title) == ["Copy Link to example.com"])

        // The text is the address itself: one item says it.
        let bare = SSHTerminalHeldCell(text: "https://example.com/a", spans: [], hyperlink: "https://example.com/a")
        let bareMenu = try #require(SSHTerminalGridView.holdMenu(
            held: bare, target: nil, canPaste: false, open: { _ in }, copy: {}, copyLink: {}, paste: {}
        ))
        #expect(bareMenu.children.map(\.title) == ["Copy Link to example.com"])

        #expect(SSHTerminalGridView.copyLinkTitle(for: "not a url") == "Copy Link")
        #expect(SSHTerminalGridView.copyText(for: SSHTerminalHeldCell(text: "notes.md", spans: [], hyperlink: nil)) == "notes.md")
        #expect(SSHTerminalGridView.linkText(for: SSHTerminalHeldCell(text: "notes.md", spans: [], hyperlink: nil)) == nil)
    }

    /// A held word can be commented on: the mic and Comment come after Open and
    /// Copy Link and before Copy. In a program that takes the mouse (pi's full
    /// screen view), a drag goes to the program, so Select Text is the way to a
    /// range to comment on: it leads the menu, where a phone's edit menu shows
    /// it without the overflow arrow, even on a blank cell.
    @Test func aHeldWordOffersCommentBeforeCopyAndAMouseProgramOffersSelectText() throws {
        let comment: [UIMenuElement] = [UIAction(title: "") { _ in }, UIAction(title: "Comment") { _ in }]
        let word = SSHTerminalHeldCell(text: "build.log", spans: [], hyperlink: "https://example.com/build.log")
        let menu = try #require(SSHTerminalGridView.holdMenu(
            held: word,
            target: .web(url: URL(string: "https://example.com/build.log")!, hostLabel: "example.com"),
            comment: comment,
            canPaste: true,
            open: { _ in }, copy: {}, copyLink: {}, paste: {},
            selectText: {}
        ))
        #expect(menu.children.map(\.title) == [
            "Select Text", "Open example.com", "Copy Link to example.com", "", "Comment", "Copy", "Paste",
        ])

        // Nothing to comment on in a blank cell; Select Text still shows.
        let blank = try #require(SSHTerminalGridView.holdMenu(
            held: SSHTerminalHeldCell(text: "", spans: [], hyperlink: nil),
            target: nil, comment: comment, canPaste: true,
            open: { _ in }, copy: {}, copyLink: {}, paste: {}, selectText: {}
        ))
        #expect(blank.children.map(\.title) == ["Select Text", "Paste"])

        // A dragged selection: the mic and Comment, then Copy. Nothing else.
        #expect(SSHTerminalGridView.selectionMenu(comment: comment, copy: {}).children.map(\.title) == ["", "Comment", "Copy"])
    }

    /// UIKit asks the delegate for the menu through the protocol's own selector; a
    /// method that only looks like it is never called, and the hold showed Paste alone.
    @Test func theGridAnswersUIKitsMenuRequest() throws {
        let grid = SSHTerminalGridView(channel: try SSHTerminalChannel(), paste: { _ in }, followChanged: { _ in })
        #expect(grid.responds(to: #selector(UIEditMenuInteractionDelegate.editMenuInteraction(_:menuFor:suggestedActions:))))
    }

    @Test func aPlainCellKeepsTheSystemMenu() {
        #expect(
            SSHTerminalGridView.holdMenu(
                held: SSHTerminalHeldCell(text: "", spans: [], hyperlink: nil),
                target: nil,
                canPaste: true,
                open: { _ in }, copy: {}, copyLink: {}, paste: {}
            ) == nil,
            "nothing to open and nothing to copy keeps the system's Paste menu"
        )
    }
}
