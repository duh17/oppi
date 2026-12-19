import Foundation

// One server as `PhoneToolsRelay` talks to it: whether it offers phone tools, and its app-event stream for the
// `phone_tools_provider` and `phone_mcp` client frames.
extension ServerConnection: PhoneToolsServer {
    var offersPhoneTools: Bool { serverCapabilities?.phoneTools?.version ?? 0 >= 1 }

    func sendPhoneToolsFrame(_ text: String) async -> Bool {
        guard appEventStreamTransportState == .connected else { return false }
        return await appEventStreamCoordinator.send(text)
    }
}
