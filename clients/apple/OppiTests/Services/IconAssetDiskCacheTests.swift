import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The bytes `IconAssetCache` keeps on this device: what a relaunch, a reconnect,
/// or a switch between a LAN and a tailnet endpoint draws from without waiting for
/// a fetch, and what a removed server takes with it.
///
/// Most tests here draw through `IconChoiceUIView`, a row's first configure, so the
/// artwork they expect is the artwork a person sees in the first frame.
@MainActor
@Suite("Icon assets kept on the device")
struct IconAssetDiskCacheTests {
    private static let studio = "sha256:studio"
    private static let laptop = "sha256:laptop"

    // MARK: - Fixtures

    /// A real PNG, so the production decoder is what accepts it.
    private func artworkPNG(_ colour: UIColor = .systemPink, side: CGFloat = 64) -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            colour.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return image.pngData() ?? Data()
    }

    private func temporaryCaches() throws -> URL {
        let caches = FileManager.default.temporaryDirectory
            .appending(path: "oppi-icon-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        return caches
    }

    private func store(
        _ serverId: String = studio,
        in caches: URL,
        maximumBytes: Int = IconAssetCache.DiskStore.maximumBytes
    ) -> IconAssetCache.DiskStore {
        IconAssetCache.DiskStore(serverId: serverId, caches: caches, maximumBytes: maximumBytes)
    }

    private func cache(
        _ client: APIClient,
        _ disk: IconAssetCache.DiskStore?
    ) -> IconAssetCache {
        IconAssetCache(fetch: { try await client.fetchIconAsset(assetId: $0) }, disk: disk)
    }

    private var assetId: String { "ia_" + String(repeating: "A", count: 43) }

    /// Plans the icon route for this test, counting the requests that reach it.
    private func iconRoute(
        _ bytes: Data,
        requests: IconAssetRequests
    ) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            requests.record(url)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/png"]
            ))
            return (bytes, response)
        }
    }

    /// Waits for the off-main write rather than guessing at it.
    private func waitUntilStored(
        _ assetId: String,
        in disk: IconAssetCache.DiskStore
    ) async throws {
        for _ in 0..<200 {
            if disk.read(assetId) != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the fetched bytes never reached the device")
    }

    // MARK: - Relaunch

    @Test func aFetchedIconDrawsOnTheNextLaunchesFirstDrawWithoutAFetch() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let client = makeTestURLProtocolClient()

        let first = cache(client, store(in: caches))
        let fetched = try await first.image(assetId: assetId, size: 32)
        #expect(fetched.size.width > 0)
        try await waitUntilStored(assetId, in: store(in: caches))
        #expect(requests.count == 1)

        // The next launch: new memory, this device's bytes, nothing asked of the server.
        let relaunched = cache(client, store(in: caches))
        let drawn = try #require(relaunched.cachedImage(assetId: assetId, size: 32))
        #expect(drawn.size.width > 0)
        #expect(requests.count == 1, "the device's copy answered the first draw")
    }

    /// The owner's report: a row showed the fallback person symbol until the fetch
    /// finished. After a relaunch the row's first configure has nowhere to wait, so
    /// the icon has to come from the device.
    @Test func aRowsFirstConfigureShowsTheStoredArtworkNotTheFallbackSymbol() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        store(in: caches).write(assetId: assetId, data: artworkPNG(.systemPink))
        // No route is planned: a request would fail the run rather than pass this.
        let scope = TestURLProtocol.routeScope { _ in
            throw TestURLProtocol.UnplannedRoute(route: "icon asset")
        }
        defer { scope.end() }
        let client = makeTestURLProtocolClient()
        // A size no other test draws, because `EntityIcon` keeps one process-wide
        // raster cache keyed by the cache's identity, the size, and the theme.
        let icon = IconChoiceUIView(frameSize: 41)

        icon.apply(
            .choice(.image(assetId: assetId), purpose: .agent, sandbox: false),
            assetCache: cache(client, store(in: caches))
        )

        #expect(try shows(icon, mostly: .systemPink), "the row drew the artwork, not the person symbol")
    }

    @Test func aServerKeepsItsArtworkThroughARouteTeardownAndReinstall() async throws {
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let serverId = Self.studio + "-route"
        defer { IconAssetCache.DiskStore.removeBytes(for: serverId) }
        let connection = ServerConnection()

        // A launch lists cached rows before its first route commits.
        connection.setPreviewServerId(serverId)
        let cache = try #require(connection.iconAssetCache, "the server's artwork exists before its first client")
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "route-one.test"))
        #expect(connection.iconAssetCache === cache, "a route install keeps the server's cache")

        _ = try await cache.image(assetId: assetId, size: 32)
        try await waitUntilStored(assetId, in: IconAssetCache.DiskStore(serverId: serverId))
        #expect(requests.hosts == ["route-one.test"])

        // Foreground recovery and network path changes tear the route down first.
        connection.setAPIClientForTesting(nil)
        #expect(connection.iconAssetCache === cache, "a teardown frame still draws from the server's cache")
        #expect(cache.cachedImage(assetId: assetId, size: 41) != nil, "the device's bytes answer in that frame")

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "route-two.test"))
        #expect(connection.iconAssetCache === cache)
        #expect(cache.cachedImage(assetId: assetId, size: 32) != nil)
        let secondAssetId = "ia_" + String(repeating: "B", count: 43)
        _ = try await cache.image(assetId: secondAssetId, size: 32)
        #expect(requests.hosts == ["route-one.test", "route-two.test"], "the cache asks the route installed when it fetches")
        #expect(requests.count == 2, "no other route change fetched artwork")
    }

    /// A cold launch draws its cached rows before a route exists, so their
    /// fetches fail with no client. The cache now outlives the route, so that
    /// failure must not hold the row until its retry ladder next fires: the
    /// route that installs asks the icon again at once.
    @Test func installingARouteRetriesIconsThatCouldNotFetchBeforeIt() async throws {
        let retriedAssetId = "ia_" + String(repeating: "K", count: 43)
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let serverId = Self.studio + "-cold-route"
        defer { IconAssetCache.DiskStore.removeBytes(for: serverId) }
        let connection = ServerConnection()
        connection.setPreviewServerId(serverId)
        let cache = try #require(connection.iconAssetCache)

        await #expect(throws: (any Error).self) {
            _ = try await cache.image(assetId: retriedAssetId, size: 32)
        }
        #expect(cache.hasFailedLoad(assetId: retriedAssetId))
        #expect(cache.canRetryLoad(assetId: retriedAssetId), "no route yet is not a missing icon")
        #expect(requests.count == 0, "no client meant no request")

        let generation = EntityIcon.loadGeneration
        try await confirmation("the route tells the rows that drew a fallback to redraw", expectedCount: 1) { redraw in
            let observer = NotificationCenter.default.addObserver(
                forName: .oppiEntityIconDidLoad,
                object: retriedAssetId,
                queue: nil
            ) { _ in redraw() }
            defer { NotificationCenter.default.removeObserver(observer) }
            connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "route-after-launch.test"))
        }

        #expect(!cache.hasFailedLoad(assetId: retriedAssetId), "the route clears a failure asking again can fix")
        #expect(EntityIcon.loadGeneration > generation, "the redraw is announced")

        // The redraw's ask goes through the installed route, not the ladder.
        let entity = IconEntity.agent(.image(assetId: retriedAssetId))
        _ = EntityIcon.image(entity, size: 36, assets: cache)
        for _ in 0..<200 where requests.count == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(requests.hosts == ["route-after-launch.test"], "the installed route answered at once")
        try await waitUntilStored(retriedAssetId, in: IconAssetCache.DiskStore(serverId: serverId))
    }

    /// A cache that outlives the server it was made for never asks the next
    /// server's route: its fetch is cancelled instead.
    @Test func aCacheForOneServerNeverFetchesThroughAnothersClient() async throws {
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let leftServerId = Self.studio + "-left"
        let joinedServerId = Self.studio + "-joined"
        defer {
            IconAssetCache.DiskStore.removeBytes(for: leftServerId)
            IconAssetCache.DiskStore.removeBytes(for: joinedServerId)
        }
        let connection = ServerConnection()
        connection.setPreviewServerId(leftServerId)
        let leftCache = try #require(connection.iconAssetCache)

        connection.setPreviewServerId(joinedServerId)
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "other-server.test"))

        await #expect(throws: CancellationError.self) {
            _ = try await leftCache.image(assetId: assetId, size: 32)
        }
        #expect(requests.count == 0, "the server it was made for is not the one asking")
        #expect(try #require(connection.iconAssetCache) !== leftCache, "the new server has its own cache")
    }

    // MARK: - Damage and separation

    @Test func aStoredFileThatWillNotDecodeIsDeletedAndFetchedAgain() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let disk = store(in: caches)
        disk.write(assetId: assetId, data: Data([0, 1, 2, 3]))
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let client = makeTestURLProtocolClient()
        let launched = cache(client, store(in: caches))

        #expect(launched.cachedImage(assetId: assetId, size: 32) == nil, "bytes that will not decode draw nothing")
        #expect(disk.read(assetId) == nil, "and they are gone, so the server is asked again")

        let refetched = try await launched.image(assetId: assetId, size: 32)
        #expect(refetched.size.width > 0)
        #expect(requests.count == 1)
        try await waitUntilStored(assetId, in: disk)
    }

    @Test func oneServersIconsAreNotAnotherServers() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let requests = IconAssetRequests()
        let scope = iconRoute(artworkPNG(), requests: requests)
        defer { scope.end() }
        let client = makeTestURLProtocolClient()

        let studio = cache(client, store(Self.studio, in: caches))
        _ = try await studio.image(assetId: assetId, size: 32)
        try await waitUntilStored(assetId, in: store(Self.studio, in: caches))
        #expect(requests.count == 1)

        // Another server's cache holds nothing for the same id and asks its own server.
        let laptop = cache(client, store(Self.laptop, in: caches))
        #expect(laptop.cachedImage(assetId: assetId, size: 32) == nil)
        _ = try await laptop.image(assetId: assetId, size: 32)
        #expect(requests.count == 2)
    }

    @Test func removingAServerDeletesItsIconsAndKeepsAnotherServers() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        store(Self.studio, in: caches).write(assetId: assetId, data: artworkPNG())
        store(Self.laptop, in: caches).write(assetId: assetId, data: artworkPNG())

        IconAssetCache.DiskStore.removeBytes(for: Self.studio, caches: caches)

        #expect(store(Self.studio, in: caches).assetIds().isEmpty)
        #expect(store(Self.laptop, in: caches).assetIds() == [assetId])
    }

    // MARK: - Bound

    @Test func theStoreEvictsTheOldestBytesBeyondItsBound() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let bound = 64 * 1024
        let disk = store(in: caches, maximumBytes: bound)
        let ids = ["A", "B", "C"].map { "ia_" + String(repeating: $0, count: 43) }

        for assetId in ids {
            disk.write(assetId: assetId, data: Data(repeating: 0, count: 30_000))
            // Distinct write times, so "oldest" is not a tie between two files.
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(disk.read(ids[0]) == nil, "the oldest bytes went to stay inside the bound")
        #expect(disk.assetIds() == [ids[1], ids[2]])
    }

    /// The owner's 25 session icons and 15 Agent icons are about 8.5 MB, over the
    /// 8 MB the store used to keep, so active icons were dropped and fetched again.
    @Test func theDefaultBoundHoldsAServersWholeArtworkSet() throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let disk = IconAssetCache.DiskStore(serverId: "sha256:whole-set", caches: caches)
        let ids = (0..<9).map { "ia_" + String(repeating: String($0), count: 43) }

        for assetId in ids {
            disk.write(assetId: assetId, data: Data(repeating: 0, count: 1_048_576))
        }

        #expect(disk.assetIds().count == ids.count, "nine megabytes of artwork all stay")
    }

    /// A drawn icon is in use, so the next fetch's trim must not make it the one
    /// that goes: reads refresh recency, not only writes.
    @Test func aDrawnAssetIsNotTheNextOneEvicted() async throws {
        let caches = try temporaryCaches()
        defer { try? FileManager.default.removeItem(at: caches) }
        let disk = store(in: caches, maximumBytes: 64 * 1024)
        let ids = ["A", "B", "C"].map { "ia_" + String(repeating: $0, count: 43) }

        disk.write(assetId: ids[0], data: Data(repeating: 0, count: 30_000))
        try await Task.sleep(for: .milliseconds(20))
        disk.write(assetId: ids[1], data: Data(repeating: 0, count: 30_000))
        try await Task.sleep(for: .milliseconds(20))
        #expect(disk.read(ids[0]) != nil, "drawing A reads it")
        try await Task.sleep(for: .milliseconds(20))

        disk.write(assetId: ids[2], data: Data(repeating: 0, count: 30_000))

        #expect(disk.read(ids[0]) != nil, "A was drawn, so B is the least recently used")
        #expect(disk.read(ids[1]) == nil)
        #expect(disk.read(ids[2]) != nil)
    }

    // MARK: - Drawing

    private func shownImage(_ icon: IconChoiceUIView) -> UIImage? {
        icon.subviews.compactMap { $0 as? UIImageView }.first?.image
    }

    private func shows(_ icon: IconChoiceUIView, mostly colour: UIColor) throws -> Bool {
        let shown = try #require(shownImage(icon))
        let average = try #require(averageColour(shown))
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard colour.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return false }
        return average.a > 0.5
            && abs(average.r - red) < 0.12
            && abs(average.g - green) < 0.12
            && abs(average.b - blue) < 0.12
    }

    private func averageColour(_ image: UIImage) -> AverageColour? {
        var pixels = [UInt8](repeating: 0, count: 4)
        let drawn = pixels.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(
                data: storage.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let cgImage = image.cgImage else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        return AverageColour(
            r: CGFloat(pixels[0]) / 255,
            g: CGFloat(pixels[1]) / 255,
            b: CGFloat(pixels[2]) / 255,
            a: CGFloat(pixels[3]) / 255
        )
    }
}

/// The hosts a test's icon requests reached, counted where URLSession runs them.
private final class IconAssetRequests: @unchecked Sendable {
    private let answered = OSAllocatedUnfairLock(initialState: [String]())

    func record(_ url: URL) {
        answered.withLock { $0.append(url.host ?? "") }
    }

    var count: Int {
        answered.withLock { $0.count }
    }

    var hosts: [String] {
        answered.withLock { $0 }
    }
}
