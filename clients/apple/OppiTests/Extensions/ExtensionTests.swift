import Testing
import Foundation
@testable import Oppi

// MARK: - Date+Relative

@Suite("Date+Relative")
struct DateRelativeTests {

    @Test func justNow() {
        let date = Date()
        #expect(date.relativeString() == "just now")
    }

    @Test func secondsAgo() {
        let date = Date().addingTimeInterval(-30)
        #expect(date.relativeString() == "just now")
    }

    @Test func oneMinuteAgo() {
        let date = Date().addingTimeInterval(-60)
        #expect(date.relativeString() == "1m ago")
    }

    @Test func multipleMinutesAgo() {
        let date = Date().addingTimeInterval(-1800) // 30 min
        #expect(date.relativeString() == "30m ago")
    }

    @Test func fiftyNineMinutesAgo() {
        let date = Date().addingTimeInterval(-3540) // 59 min
        #expect(date.relativeString() == "59m ago")
    }

    @Test func oneHourAgo() {
        let date = Date().addingTimeInterval(-3600)
        #expect(date.relativeString() == "1h ago")
    }

    @Test func multipleHoursAgo() {
        let date = Date().addingTimeInterval(-7200) // 2h
        #expect(date.relativeString() == "2h ago")
    }

    @Test func twentyThreeHoursAgo() {
        let date = Date().addingTimeInterval(-82800) // 23h
        #expect(date.relativeString() == "23h ago")
    }

    @Test func oneDayAgo() {
        let date = Date().addingTimeInterval(-86400)
        #expect(date.relativeString() == "1d ago")
    }

    @Test func multipleDaysAgo() {
        let date = Date().addingTimeInterval(-259200) // 3d
        #expect(date.relativeString() == "3d ago")
    }

    @Test func largeDaysValue() {
        let date = Date().addingTimeInterval(-2592000) // 30d
        #expect(date.relativeString() == "30d ago")
    }
}

// MARK: - String+Path

@Suite("String+Path")
struct StringPathTests {

    @Test func absoluteUserPath() {
        let path = "/Users/foo/workspace/project"
        #expect(path.shortenedPath == "~/workspace/project")
    }

    @Test func shortUserPath() {
        let path = "/Users/foo"
        // Only 2 parts after split — not enough to shorten
        #expect(path.shortenedPath == "/Users/foo")
    }

    @Test func nonUserPath() {
        let path = "/var/log/system.log"
        #expect(path.shortenedPath == "/var/log/system.log")
    }

    @Test func emptyString() {
        let path = ""
        #expect(path.shortenedPath.isEmpty)
    }

    @Test func deepNestedPath() {
        let path = "/Users/alice/a/b/c/d"
        #expect(path.shortenedPath == "~/a/b/c/d")
    }

    @Test func usersDirectoryOnly() {
        let path = "/Users/"
        // hasPrefix matches but split produces only ["Users"] which is < 3 parts
        #expect(path.shortenedPath == "/Users/")
    }

    @Test func relativePathPassthrough() {
        let path = "relative/path/file.txt"
        #expect(path.shortenedPath == "relative/path/file.txt")
    }

    @Test func workspaceRelativePathKeepsRelativeInput() {
        let path = "docs/images/screenshot.png"
        #expect(path.workspaceRelativePath(hostMount: "~/workspace/oppi") == "docs/images/screenshot.png")
    }

    @Test func workspaceRelativePathTrimsLeadingDotSlash() {
        let path = "./docs/images/screenshot.png"
        #expect(path.workspaceRelativePath(hostMount: "~/workspace/oppi") == "docs/images/screenshot.png")
    }

    @Test func workspaceRelativePathRelativizesAbsoluteInput() {
        let path = (NSString(string: "~/workspace/oppi/docs/images/screenshot.png").expandingTildeInPath)
        #expect(path.workspaceRelativePath(hostMount: "~/workspace/oppi") == "docs/images/screenshot.png")
    }

    @Test func workspaceRelativePathReturnsRootRelativeFile() {
        let path = (NSString(string: "~/workspace/oppi/README.md").expandingTildeInPath)
        #expect(path.workspaceRelativePath(hostMount: "~/workspace/oppi") == "README.md")
    }

    @Test func workspaceRelativePathRejectsOutsideWorkspace() {
        let path = "/tmp/screenshot.png"
        #expect(path.workspaceRelativePath(hostMount: "~/workspace/oppi") == nil)
    }

    /// A mount the server spells from its own home cannot be expanded on the device, so the
    /// mount's tail is where the workspace starts in the absolute path it reports.
    @Test func serverHomeMountRelativizesAServerAbsolutePath() {
        let path = "/Users/alex/workspace/oppi/dev/architecture.md"
        #expect(path.workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == "dev/architecture.md")
        #expect(path.workspaceRelativePath(serverHomeMount: "/Users/alex/workspace/oppi") == "dev/architecture.md",
                "an absolute mount resolves the strict way first")
    }

    @Test func serverHomeMountKeepsAMountSpelledPath() {
        let path = (NSString(string: "~/workspace/oppi/docs/a.md").expandingTildeInPath)
        #expect(path.workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == "docs/a.md")
    }

    /// Whole components only: a sibling folder, a path outside, and a relative path are no match.
    @Test func serverHomeMountRejectsWhatIsNotInsideIt() {
        #expect("/Users/alex/workspace/oppi-other/a.md".workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == nil)
        #expect("/tmp/notes/a.md".workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == nil)
        #expect("workspace/oppi/a.md".workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == "workspace/oppi/a.md",
                "a relative path is already workspace-relative")
        #expect("/Users/alex/workspace/oppi".workspaceRelativePath(serverHomeMount: "~/workspace/oppi") == nil,
                "the mount itself names no file")
    }
}
