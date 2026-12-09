import Foundation
import Testing
import UIKit
@testable import Oppi

/// A reply whose pictures land smaller than their 160 pt placeholders shrinks
/// to fit them. The reply in the report numbered its pictures `![1]` … `![5]`,
/// which drew them 1–5 pt wide: the row kept its placeholders' height with its
/// text at the top, and the timeline, at the bottom, showed only blank space.
/// A number under 16 is a label now, so these pictures ask for 20 pt.
@Suite("Layout rows with images")
@MainActor
struct LayoutImageTimelineTests {
    private static let smallPicturesMarkdown = """
    The new set is ready and landed in the review-server repo (`b89bb12`).

    **iPhone**

    ::: {layout-ncol=2}
    ![20](~/shots/iphone-6.9/01-every-step.png)

    ![20](~/shots/iphone-6.9/02-the-prompt.png)

    ![20](~/shots/iphone-6.9/03-what-it-makes.png)

    ![20](~/shots/iphone-6.9/04-pi-extensions.png)

    ![20](~/shots/iphone-6.9/05-your-computer.png)
    :::

    **iPad**

    ::: {layout-ncol=2}
    ![20](~/shots/ipad-13/01-every-step.png)

    ![20](~/shots/ipad-13/02-the-prompt.png)

    ![20](~/shots/ipad-13/03-what-it-makes.png)

    ![20](~/shots/ipad-13/04-pi-extensions.png)

    ![20](~/shots/ipad-13/05-your-computer.png)
    :::
    """

    private static func screenshotPNG(for path: String) throws -> Data {
        let isPhone = path.contains("/iphone-6.9/")
        let width = isPhone ? 1_320 : 2_752
        let height = isPhone ? 2_868 : 2_064
        return try #require(
            solidPNG(width: width, height: height),
            "could not draw \(width)x\(height) for \(path)"
        )
    }

    /// A solid PNG at exact pixel dimensions: small to store, real to decode.
    private static func solidPNG(width: Int, height: Int) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        )
        return renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }.pngData()
    }

    private static func access(
        delay: Duration,
        _ image: @escaping (String) throws -> Data
    ) -> MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: .init(workspaceID: "ws-screenshots", sessionID: "session-screenshots"),
            fetchHostFile: { path, held in
                try await Task.sleep(for: delay)
                return testFileRead(try image(path), at: path, holding: held)
            }
        )
    }

    /// A picture is the image view's own direct child, and shown; a remote
    /// button's icon is a UIImageView too and always has an image.
    private static func pictureLoaded(in view: NativeMarkdownImageView) -> Bool {
        view.subviews.compactMap { $0 as? UIImageView }
            .contains { $0.image != nil && !$0.isHidden }
    }

    private static func loadedPictures(in root: UIView) -> Int {
        timelineAllViews(in: root)
            .compactMap { $0 as? NativeMarkdownImageView }
            .filter(pictureLoaded(in:))
            .count
    }

    @Test(.timeLimit(.minutes(1)))
    func aTimelineAtTheBottomStaysVisibleWhenTheLastReplyShrinks() async throws {
        let hostSize = CGSize(width: 390, height: 844)
        let window = makeTestWindow(frame: CGRect(origin: .zero, size: hostSize))
        defer { hideTestWindow(window) }
        let collectionView = AnchoredCollectionView(
            frame: CGRect(origin: .zero, size: hostSize),
            collectionViewLayout: ChatTimelineController.makeTestLayout()
        )
        // As the chat's timeline has it (`configureDataSource`).
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        window.addSubview(collectionView)

        let items: [(String, AssistantTimelineRowConfiguration)] = [
            (
                "before",
                AssistantTimelineRowConfiguration(
                    text: "The set before the screenshots.",
                    isStreaming: false,
                    canFork: false,
                    onFork: nil
                )
            ),
            (
                "screenshots",
                AssistantTimelineRowConfiguration(
                    text: Self.smallPicturesMarkdown,
                    isStreaming: false,
                    canFork: false,
                    onFork: nil,
                    itemID: "screenshots",
                    resourceAccess: Self.access(delay: .milliseconds(300), Self.screenshotPNG)
                )
            ),
        ]
        let registration = UICollectionView.CellRegistration<SafeSizingCell, String> { cell, _, itemID in
            guard let config = items.first(where: { $0.0 == itemID })?.1 else { return }
            cell.contentConfiguration = config
        }
        let dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: registration, for: ip, item: id)
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(items.map(\.0))
        await dataSource.apply(snapshot, animatingDifferences: false)
        window.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        // The chat lands at the bottom while the pictures are still their
        // 160 pt placeholders.
        let last = IndexPath(item: 1, section: 0)
        collectionView.scrollToItem(at: last, at: .bottom, animated: false)
        collectionView.layoutIfNeeded()
        let placeholderHeight = try #require(
            collectionView.layoutAttributesForItem(at: last)?.frame.height,
            "no screenshot row"
        )
        #expect(
            placeholderHeight > 1_000,
            "the reply must first measure its 160 pt placeholders, then shrink"
        )

        let loaded = await waitForTimelineCondition(timeoutMs: 5_000) { @MainActor in
            guard let cell = collectionView.cellForItem(at: last) else { return false }
            return Self.loadedPictures(in: cell.contentView) == 10
        }
        #expect(loaded, "the screenshot reply never loaded its ten pictures")

        // The test lays nothing out from here: the pictures' own invalidation
        // has to measure the row again.
        let shrank = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            (collectionView.layoutAttributesForItem(at: last)?.frame.height ?? .infinity) < 500
        }
        let rowHeight = collectionView.layoutAttributesForItem(at: last)?.frame.height ?? -1
        #expect(
            shrank,
            "the reply stayed \(rowHeight) pt tall (\(placeholderHeight) pt with placeholders) after its pictures landed 20 pt wide"
        )

        // What the reader sees at the bottom of the chat: the reply itself, not
        // the blank rest of a row still sized for its placeholders.
        let cell = try #require(collectionView.cellForItem(at: last), "the reply is no longer on screen")
        let lastPicture = try #require(
            timelineAllViews(in: cell.contentView)
                .compactMap { $0 as? NativeMarkdownImageView }
                .last,
            "no picture in the reply"
        )
        let pictureFrame = lastPicture.convert(lastPicture.bounds, to: collectionView)
        #expect(
            collectionView.bounds.intersects(pictureFrame),
            "the reply's last picture is at y=\(pictureFrame.minY) pt, off the screen showing \(collectionView.bounds.minY)–\(collectionView.bounds.maxY) pt"
        )
    }
}
