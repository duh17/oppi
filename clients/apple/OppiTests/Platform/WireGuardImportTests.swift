import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Oppi

/// WireGuard QR and file import plumbing: file reading limits, UTF-8 checks,
/// QR payload validation, and opening the review/paste page pre-filled.
@Suite("WireGuard import")
@MainActor
struct WireGuardImportTests {
    private static let validConfig = """
        [Interface]
        PrivateKey = \(Data(repeating: 7, count: 32).base64EncodedString())
        Address = 10.67.0.2/32
        [Peer]
        PublicKey = \(Data(repeating: 8, count: 32).base64EncodedString())
        Endpoint = 127.0.0.1:51820
        AllowedIPs = 10.67.0.0/24
        """

    private func writeTempFile(data: Data, ext: String = "conf") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wg-import-\(UUID().uuidString).\(ext)")
        try data.write(to: url)
        return url
    }

    private func makeHostedSettings(canScan: Bool? = true) -> (UIWindow, WireGuardSettingsViewController) {
        let profiles = WireGuardProfileStore(storage: .memory([]))
        let coordinator = ConnectionCoordinator(serverStore: ServerStore(), wireGuardProfiles: profiles)
        let root = makeTestAppRoot(coordinator: coordinator)
        let settings = WireGuardSettingsViewController(coordinator: coordinator, canScan: canScan)
        settings.traitOverrides.appRootEnvironment = root
        let nav = UINavigationController(rootViewController: settings)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = nav
        window.makeKeyAndVisible()
        settings.loadViewIfNeeded()
        return (window, settings)
    }

    // MARK: - File import

    @Test func readsValidConfFileWithLeadingUTF8BOM() throws {
        let withBOM = "\u{FEFF}" + Self.validConfig
        let url = try writeTempFile(data: Data(withBOM.utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let read = try WireGuardConfigurationImport.readFile(at: url)
        #expect(read == Self.validConfig)
        let parsed = try WireGuardConfigParser.parse(read)
        #expect(parsed.configuration.peers.first?.endpoint.description == "127.0.0.1:51820")
    }

    @Test func refusesOversizedFileWithMessage() throws {
        let oversized = Data(repeating: UInt8(ascii: "A"), count: WireGuardConfigurationImport.maxFileBytes + 1)
        let url = try writeTempFile(data: oversized)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: WireGuardConfigurationImport.ImportError.fileTooLarge(maxBytes: WireGuardConfigurationImport.maxFileBytes)) {
            _ = try WireGuardConfigurationImport.readFile(at: url)
        }
        let message = WireGuardConfigurationImport.ImportError.fileTooLarge(maxBytes: WireGuardConfigurationImport.maxFileBytes).errorDescription ?? ""
        #expect(message.contains("64 KB"))
    }

    @Test func refusesNonUTF8FileWithMessage() throws {
        let binary = Data([0xFF, 0xFE, 0x00, 0x80, 0xC0, 0xAF])
        let url = try writeTempFile(data: binary)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: WireGuardConfigurationImport.ImportError.invalidUTF8) {
            _ = try WireGuardConfigurationImport.readFile(at: url)
        }
        let message = WireGuardConfigurationImport.ImportError.invalidUTF8.errorDescription ?? ""
        #expect(message.contains("UTF-8"))
    }

    @Test func refusesEmptyOrWhitespaceFile() throws {
        let url = try writeTempFile(data: Data("\u{FEFF}   \n\t ".utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: WireGuardConfigurationImport.ImportError.empty) {
            _ = try WireGuardConfigurationImport.readFile(at: url)
        }
    }

    @Test func supportedContentTypesIncludePlainTextAndConf() {
        let types = WireGuardConfigurationImport.supportedContentTypes
        #expect(types.contains(.plainText))
        #expect(types.contains { $0.preferredFilenameExtension == "conf" })
    }

    @Test func importingValidFileOpensPastePagePreFilled() throws {
        let (window, settings) = makeHostedSettings()
        defer { window.isHidden = true }
        let url = try writeTempFile(data: Data(Self.validConfig.utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let result = settings.importFile(at: url)
        #expect(result == .success(Self.validConfig))
        let nav = try #require(settings.presentedViewController as? UINavigationController)
        let add = try #require(nav.topViewController as? WireGuardAddViewController)
        #expect(add.configText == Self.validConfig)
    }

    @Test func importingOversizedFileDoesNotOpenPastePage() throws {
        let (window, settings) = makeHostedSettings()
        defer { window.isHidden = true }
        let oversized = Data(repeating: UInt8(ascii: "x"), count: WireGuardConfigurationImport.maxFileBytes + 10)
        let url = try writeTempFile(data: oversized)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = settings.importFile(at: url)
        #expect(result == .failure(.fileTooLarge(maxBytes: WireGuardConfigurationImport.maxFileBytes)))
        #expect((settings.presentedViewController as? UINavigationController)?.topViewController as? WireGuardAddViewController == nil)
    }

    // MARK: - QR import

    @Test func qrPayloadAcceptsValidConfigAndRefusesNonConfig() throws {
        let accepted = try WireGuardConfigurationImport.validateQRPayload(Self.validConfig)
        #expect(accepted == Self.validConfig)

        // Real wg-quick QRs with an unsupported key or missing Endpoint still
        // look like wg-quick text so they open pre-filled and report the real
        // parser error on the paste page.
        let unsupportedKeyConfig = """
            [Interface]
            PrivateKey = \(Data(repeating: 7, count: 32).base64EncodedString())
            Address = 10.67.0.2/32
            Jc = 4
            [Peer]
            PublicKey = \(Data(repeating: 8, count: 32).base64EncodedString())
            AllowedIPs = 10.67.0.0/24
            """
        #expect(try WireGuardConfigurationImport.validateQRPayload(unsupportedKeyConfig) == unsupportedKeyConfig)

        let peerOnly = "[Peer]\nPublicKey = nope\n"
        #expect(try WireGuardConfigurationImport.validateQRPayload(peerOnly) == peerOnly)

        #expect(throws: WireGuardConfigurationImport.ImportError.notAConfiguration) {
            _ = try WireGuardConfigurationImport.validateQRPayload("https://example.com/not-wireguard")
        }
        #expect(throws: WireGuardConfigurationImport.ImportError.notAConfiguration) {
            _ = try WireGuardConfigurationImport.validateQRPayload("oppi://connect?host=10.0.0.1")
        }
        #expect(throws: WireGuardConfigurationImport.ImportError.notAConfiguration) {
            _ = try WireGuardConfigurationImport.validateQRPayload("# [Interface]\njust a comment")
        }
        #expect(throws: WireGuardConfigurationImport.ImportError.notAConfiguration) {
            _ = try WireGuardConfigurationImport.validateQRPayload("[Other]\nKey = Value")
        }
    }

    @Test func addMenuOmitsScanQRWhenUnsupportedAndIncludesItWhenSupported() {
        let (windowNoScan, noScan) = makeHostedSettings(canScan: false)
        defer { windowNoScan.isHidden = true }
        let noScanIds = noScan.makeAddMenu().children.compactMap { ($0 as? UIAction)?.accessibilityIdentifier }
        #expect(noScanIds == ["settings.wireGuard.add.paste", "settings.wireGuard.add.chooseFile"])

        let (windowWithScan, withScan) = makeHostedSettings(canScan: true)
        defer { windowWithScan.isHidden = true }
        let withScanIds = withScan.makeAddMenu().children.compactMap { ($0 as? UIAction)?.accessibilityIdentifier }
        #expect(withScanIds == [
            "settings.wireGuard.add.paste",
            "settings.wireGuard.add.scanQR",
            "settings.wireGuard.add.chooseFile",
        ])
    }

    @Test func qrScannerRejectsNonConfigThenAcceptsValidConfigAndOpensPreFilledPage() throws {
        let (window, settings) = makeHostedSettings()
        defer { window.isHidden = true }
        let scanner = settings.makeQRScanner(availabilityOverride: .unsupported)
        scanner.loadViewIfNeeded()

        let rejected = scanner.handleScannedPayload("https://example.com")
        #expect(rejected == .reject(WireGuardConfigurationImport.ImportError.notAConfiguration.localizedDescription))
        #expect(settings.presentedViewController == nil)

        let accepted = scanner.handleScannedPayload(Self.validConfig)
        #expect(accepted == .accept)
        let nav = try #require(settings.presentedViewController as? UINavigationController)
        let add = try #require(nav.topViewController as? WireGuardAddViewController)
        #expect(add.configText == Self.validConfig)
    }
}
