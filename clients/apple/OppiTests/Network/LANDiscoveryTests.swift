import Foundation
import Testing
@testable import Oppi

@Suite("LANDiscovery")
struct LANDiscoveryTests {
    /// A real browse. Each NetService call waits on mDNSResponder, about half a second on a
    /// simulator, so the caller (the main thread, at launch and for every app intent read)
    /// must not make them.
    @MainActor @Test func startingABrowseDoesNotWaitForBonjour() {
        let discovery = LANDiscovery()
        let clock = ContinuousClock()
        let started = clock.now
        discovery.start()
        let elapsed = clock.now - started
        discovery.stop()
        #expect(elapsed < .milliseconds(100))
    }

    @Test func parseTXTRecordDataDecodesUTF8Fields() {
        let txtData = NetService.data(fromTXTRecord: [
            "v": Data("1".utf8),
            "sid": Data("SERVERPREFIX".utf8),
            "tfp": Data("TLSPREFIX".utf8),
            "ip": Data("192.168.1.42".utf8),
            "p": Data("7749".utf8),
        ])

        let map = LANDiscovery.parseTXTRecordData(txtData)

        #expect(map["v"] == "1")
        #expect(map["sid"] == "SERVERPREFIX")
        #expect(map["tfp"] == "TLSPREFIX")
        #expect(map["ip"] == "192.168.1.42")
        #expect(map["p"] == "7749")
    }

    @Test func endpointFromTXTRecordBuildsEndpoint() {
        let endpoint = LANDiscovery.endpoint(fromTXTRecord: [
            "sid": "SERVERPREFIX",
            "tfp": "TLSPREFIX",
            "ip": "192.168.1.42",
            "p": "7749",
        ])

        #expect(endpoint == LANDiscoveredEndpoint(
            host: "192.168.1.42",
            port: 7749,
            serverFingerprintPrefix: "SERVERPREFIX",
            tlsCertFingerprintPrefix: "TLSPREFIX"
        ))
    }

    @Test func endpointFromTXTRecordRejectsMissingFields() {
        #expect(LANDiscovery.endpoint(fromTXTRecord: [:]) == nil)
        #expect(LANDiscovery.endpoint(fromTXTRecord: ["sid": "SERVER", "ip": "192.168.1.42"]) == nil)
        #expect(LANDiscovery.endpoint(fromTXTRecord: ["sid": "SERVER", "p": "7749"]) == nil)
    }

    @Test func endpointFromTXTRecordRejectsInvalidPort() {
        #expect(LANDiscovery.endpoint(fromTXTRecord: [
            "sid": "SERVER",
            "ip": "192.168.1.42",
            "p": "0",
        ]) == nil)

        #expect(LANDiscovery.endpoint(fromTXTRecord: [
            "sid": "SERVER",
            "ip": "192.168.1.42",
            "p": "99999",
        ]) == nil)
    }
}
