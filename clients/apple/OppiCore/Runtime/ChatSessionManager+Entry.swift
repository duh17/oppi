import Foundation

extension ChatSessionManager {
    /// Pages back, as an outline jump does, until the replica reaches the conversation's entry `entry`, and
    /// answers the row that shows it. An entry that shows no row (a hidden one, a number between two) is not
    /// in the history. Only a durable session has entries a link can name.
    func loadOlderHistory(throughEntry entry: Int) async -> (outcome: OlderHistoryJump, rowId: String?) {
        while let replica = conversationStream?.replica, let oldest = replica.oldestEntryId {
            if entry >= oldest || !replica.hasOlder {
                let rowId = rowId(ofEntry: entry, in: replica)
                return (rowId == nil ? .notInHistory : .reached, rowId)
            }
            guard await loadOlderHistoryPage(jump: true), conversationStream?.replica.oldestEntryId != oldest else { break }
        }
        return (.failed, nil)
    }

    private func rowId(ofEntry id: Int, in replica: ConversationReplica) -> String? {
        guard let entry = replica.entries.first(where: { $0.id == id }) else { return nil }
        // A result shows in its call's row, a landed answer in the row it streamed in.
        let rows = ConversationTraceProjector.traceEvents(from: [entry]).map { reducer.timelineItemID(for: $0.toolCallId ?? $0.id) }
        return rows.first { row in reducer.items.contains { $0.id == row } }
    }
}
