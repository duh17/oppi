import Foundation
import Testing
@testable import Oppi

@Suite("WireGuardConfigParser")
struct WireGuardConfigParserTests {
    // RFC 7748 §6.1: Alice's X25519 private key and the public key it derives.
    private static let alicePrivate = base64(hex: "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    private static let alicePublic = base64(hex: "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    // Bob's, standing in for a peer.
    private static let bobPublic = base64(hex: "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    private static let psk = Data(repeating: 7, count: 32).base64EncodedString()

    private static func base64(hex: String) -> String {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return Data(bytes).base64EncodedString()
    }

    private static let valid = """
        [Interface]
        PrivateKey = \(alicePrivate)
        Address = 10.8.0.2/32
        DNS = 10.8.0.1, home.arpa
        MTU = 1420

        [Peer]
        PublicKey = \(bobPublic)
        PresharedKey = \(psk)
        Endpoint = vpn.example.net:51820
        AllowedIPs = 10.8.0.0/24, 192.168.1.0/24
        PersistentKeepalive = 25
        """

    private func error(_ text: String) -> WireGuardConfigError? {
        do {
            _ = try WireGuardConfigParser.parse(text)
            return nil
        } catch {
            return error as? WireGuardConfigError
        }
    }

    @Test func readsASinglePeerAndDerivesThePublicKey() throws {
        let parsed = try WireGuardConfigParser.parse(Self.valid)
        let configuration = parsed.configuration
        #expect(configuration.privateKey.base64 == Self.alicePrivate)
        #expect(configuration.publicKey.base64 == Self.alicePublic)
        #expect(configuration.addresses.map(\.description) == ["10.8.0.2/32"])
        #expect(configuration.dns == ["10.8.0.1", "home.arpa"])
        #expect(configuration.mtu == 1420)
        #expect(configuration.peers.count == 1)
        let peer = try #require(configuration.peers.first)
        #expect(peer.publicKey.base64 == Self.bobPublic)
        #expect(peer.presharedKey?.base64 == Self.psk)
        #expect(peer.endpoint == WireGuardEndpoint("vpn.example.net:51820"))
        #expect(peer.endpoint.host == "vpn.example.net")
        #expect(peer.endpoint.port == 51_820)
        #expect(peer.allowedIPs.map(\.description) == ["10.8.0.0/24", "192.168.1.0/24"])
        #expect(peer.persistentKeepalive == 25)
        #expect(parsed.ignoredKeys.isEmpty)
    }

    @Test func readsEveryPeerInOrder() throws {
        let text = Self.valid + """

            [Peer]
            PublicKey = \(Self.alicePublic)
            Endpoint = 203.0.113.9:443
            AllowedIPs = 10.9.0.0/16
            """
        let peers = try WireGuardConfigParser.parse(text).configuration.peers
        #expect(peers.map(\.endpoint.description) == ["vpn.example.net:51820", "203.0.113.9:443"])
        #expect(peers[1].presharedKey == nil)
        #expect(peers[1].persistentKeepalive == nil)
    }

    @Test func readsIPv6EndpointsAndAddressesInCanonicalForm() throws {
        let text = """
            [Interface]
            PrivateKey = \(Self.alicePrivate)
            Address = 10.8.0.2/32, FD86:EA04:1115:0:0:0:0:2/128
            Address = fd00::5
            [Peer]
            PublicKey = \(Self.bobPublic)
            Endpoint = [2001:DB8::1]:51820
            AllowedIPs = ::/0, 0.0.0.0/0
            """
        let configuration = try WireGuardConfigParser.parse(text).configuration
        #expect(configuration.addresses.map(\.description) == ["10.8.0.2/32", "fd86:ea04:1115::2/128", "fd00::5/128"])
        #expect(configuration.addresses.map(\.isIPv6) == [false, true, true])
        let peer = try #require(configuration.peers.first)
        #expect(peer.endpoint.host == "2001:DB8::1")
        #expect(peer.endpoint.description == "[2001:DB8::1]:51820")
        #expect(peer.allowedIPs.map(\.description) == ["::/0", "0.0.0.0/0"])
    }

    @Test func toleratesCommentsCaseWhitespaceAndCRLF() throws {
        let text = """
            # A WireGuard configuration
            ; from the router

              [ interface ]   # this device
            privatekey=\(Self.alicePrivate)
               ADDRESS   =   10.8.0.2/32   ; tunnel address

            [PEER]
            publicKEY = \(Self.bobPublic)
            endpoint=vpn.example.net:51820
            allowedips = 10.8.0.0/24
            persistentkeepalive = off
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let configuration = try WireGuardConfigParser.parse(text).configuration
        #expect(configuration.privateKey.base64 == Self.alicePrivate)
        #expect(configuration.addresses.map(\.description) == ["10.8.0.2/32"])
        #expect(configuration.peers.first?.endpoint.description == "vpn.example.net:51820")
        #expect(configuration.peers.first?.persistentKeepalive == nil)
    }

    /// A `.conf` saved with a byte-order mark reads as the same configuration.
    @Test func ignoresALeadingByteOrderMark() throws {
        let parsed = try WireGuardConfigParser.parse("\u{FEFF}" + Self.valid)
        #expect(parsed.configuration == (try WireGuardConfigParser.parse(Self.valid).configuration))
    }

    @Test func skipsWgQuickKeysAndReportsEachOnce() throws {
        let text = Self.valid.replacingOccurrences(of: "MTU = 1420", with: """
            MTU = 1420
            ListenPort = 51820
            PostUp = iptables -A FORWARD -i %i -j ACCEPT
            postup = echo second
            PostDown = iptables -D FORWARD -i %i -j ACCEPT
            PreUp = true
            PreDown = true
            Table = off
            SaveConfig = true
            FwMark = 0x1234
            """)
        let parsed = try WireGuardConfigParser.parse(text)
        #expect(parsed.ignoredKeys == ["ListenPort", "PostUp", "PostDown", "PreUp", "PreDown", "Table", "SaveConfig", "FwMark"])
        #expect(parsed.configuration == (try WireGuardConfigParser.parse(Self.valid).configuration))
    }

    @Test func anUnknownKeyIsAnErrorNamingItsLineAndKey() {
        let text = Self.valid.replacingOccurrences(of: "MTU = 1420", with: "MTU = 1420\nFooBar = 1")
        let failure = error(text)
        #expect(failure?.line == 6)
        #expect(failure?.key == "FooBar")
        #expect(failure?.errorDescription?.contains("FooBar") == true)
        #expect(failure?.errorDescription?.hasPrefix("Line 6:") == true)
        // A wg-quick key is only an [Interface] key.
        let inPeer = error(Self.valid + "\nPostUp = true")
        #expect(inPeer?.key == "PostUp")
    }

    @Test(arguments: [
        "not base64!",
        Data(repeating: 1, count: 31).base64EncodedString(),
        Data(repeating: 1, count: 33).base64EncodedString(),
    ])
    func aPrivateKeyMustBe32BytesOfBase64(_ key: String) {
        let failure = error(Self.valid.replacingOccurrences(of: Self.alicePrivate, with: key))
        #expect(failure?.line == 2)
        #expect(failure?.key == "PrivateKey")
    }

    @Test func aBadPeerKeyNamesItsKey() {
        let failure = error(Self.valid.replacingOccurrences(of: Self.psk, with: "c2hvcnQ="))
        #expect(failure?.line == 9)
        #expect(failure?.key == "PresharedKey")
    }

    @Test(arguments: ["10.0.0.300/24", "10.0.0.1/33", "fd00::1/129", "10.0.0.1/", "10.0.0.1/+8", "example.com/24", "10.0.0.0/8/8"])
    func aBadRangeIsAnError(_ range: String) {
        let failure = error(Self.valid.replacingOccurrences(of: "192.168.1.0/24", with: range))
        #expect(failure?.line == 11)
        #expect(failure?.key == "AllowedIPs")
        #expect(failure?.errorDescription?.contains(range) == true)
    }

    @Test(arguments: ["vpn.example.net", "vpn.example.net:0", "vpn.example.net:70000", "2001:db8::1:51820", "[2001:db8::1]", ":51820"])
    func aBadEndpointIsAnError(_ endpoint: String) {
        let failure = error(Self.valid.replacingOccurrences(of: "vpn.example.net:51820", with: endpoint))
        #expect(failure?.line == 10)
        #expect(failure?.key == "Endpoint")
    }

    @Test func missingPiecesAreNamed() {
        let noPrivateKey = error(Self.valid.replacingOccurrences(of: "PrivateKey = \(Self.alicePrivate)\n", with: ""))
        #expect(noPrivateKey?.key == "PrivateKey")
        #expect(noPrivateKey?.line == nil)

        let noAddress = error(Self.valid.replacingOccurrences(of: "Address = 10.8.0.2/32\n", with: ""))
        #expect(noAddress?.key == "Address")

        let noPublicKey = error(Self.valid.replacingOccurrences(of: "PublicKey = \(Self.bobPublic)\n", with: ""))
        #expect(noPublicKey?.key == "PublicKey")
        #expect(noPublicKey?.line == 7)

        let noEndpoint = error(Self.valid.replacingOccurrences(of: "Endpoint = vpn.example.net:51820\n", with: ""))
        #expect(noEndpoint?.key == "Endpoint")
        #expect(noEndpoint?.line == 7)

        let noPeer = error(Self.valid.components(separatedBy: "[Peer]")[0])
        #expect(noPeer?.errorDescription?.contains("[Peer]") == true)

        #expect(error("")?.errorDescription?.contains("[Interface]") == true)
    }

    @Test func structureErrorsNameTheirLine() {
        #expect(error("Address = 10.0.0.1/32")?.line == 1)
        #expect(error(Self.valid + "\n[Interface]")?.line == 13)
        #expect(error(Self.valid + "\n[Peers]")?.line == 13)
        #expect(error(Self.valid + "\nAllowedIPs")?.line == 13)
        #expect(error(Self.valid + "\nEndpoint = 1.2.3.4:5")?.key == "Endpoint")
        #expect(error(Self.valid.replacingOccurrences(of: "MTU = 1420", with: "MTU = 9"))?.key == "MTU")
        #expect(error(Self.valid.replacingOccurrences(of: "MTU = 1420", with: "DNS ="))?.key == "DNS")
    }

    @Test func keysPrintRedactedAndStoreAsBase64() throws {
        let configuration = try WireGuardConfigParser.parse(Self.valid).configuration
        #expect(!"\(configuration)".contains(Self.alicePrivate))
        #expect(!String(reflecting: configuration).contains(Self.alicePrivate))
        let stored = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(WireGuardConfiguration.self, from: stored) == configuration)
    }
}
