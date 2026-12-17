import Foundation

/// The `/dictation/stream` socket one server take talks over (`DictationStreamClient`).
@MainActor
protocol DictationSocket: AnyObject {
    func sendDictation(_ message: ClientMessage) async throws
    func sendDictationAudio(_ data: Data) async throws
    func closeDictationTransport()
}
