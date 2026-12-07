import Foundation
import Testing
@testable import Oppi

@Suite("Workspace Session List Models")
struct WorkspaceSessionListModelsTests {
    @Test func decodesWorkspaceSessionCollectionResponseWithTuiRows() throws {
        let json = """
        {
          "workspaceId": "w1",
          "sinceMs": 1778396400000,
          "untilMs": 1778482800000,
          "serverNow": 1778482800000,
          "active": [
            {
              "id": "s-active",
              "workspaceId": "w1",
              "status": "ready",
              "createdAt": 1700000000000,
              "lastActivity": 1700001000000,
              "messageCount": 0,
              "tokens": {"input": 0, "output": 0},
              "cost": 0,
              "pendingAskCount": 2
            },
            {
              "id": "s-null",
              "workspaceId": "w1",
              "status": "ready",
              "createdAt": 1700000000000,
              "lastActivity": 1700001000000,
              "messageCount": 0,
              "tokens": {"input": 0, "output": 0},
              "cost": 0,
              "pendingAskCount": null
            }
          ],
          "stopped": [
            {
              "id": "s-old",
              "workspaceId": "w1",
              "status": "stopped",
              "createdAt": 1700000000000,
              "lastActivity": 1700001000000,
              "messageCount": 0,
              "tokens": {"input": 0, "output": 0},
              "cost": 0
            },
            {
              "id": "/tmp/local.jsonl",
              "source": "tui",
              "status": "stopped",
              "workspaceId": "w1",
              "path": "/tmp/local.jsonl",
              "piSessionId": "pi-1",
              "cwd": "/Users/example/workspace/oppi",
              "name": "Local Session",
              "messageCount": 3,
              "createdAt": 1700001000000,
              "lastModified": 1700002000000,
              "lastActivity": 1700002000000,
              "tokens": {"input": 0, "output": 0},
              "cost": 0
            }
          ]
        }
        """

        let response = try JSONDecoder().decode(
            APIClient.WorkspaceSessionCollectionResponse.self,
            from: Data(json.utf8)
        )

        #expect(response.workspaceId == "w1")
        #expect(response.sessionSummaries.map(\.id) == ["s-active", "s-null", "s-old"])
        #expect(response.importableSessions.map(\.path) == ["/tmp/local.jsonl"])

        // pendingAskCount: present keeps its value, null and absent decode as "not reported".
        let summaries = response.sessionSummaries
        #expect(summaries[0].pendingAskCount == 2)
        #expect(summaries[0].hasPendingAskCount)
        #expect(summaries[1].pendingAskCount == 0)
        #expect(!summaries[1].hasPendingAskCount)
        #expect(summaries[2].pendingAskCount == 0)
        #expect(!summaries[2].hasPendingAskCount)
    }

    private static func session(_ id: String, status: String = "stopped") -> String {
        """
        {"id": "\(id)", "workspaceId": "w1", "status": "\(status)", "createdAt": 1700000000000,
         "lastActivity": 1700001000000, "messageCount": 0, "tokens": {"input": 0, "output": 0}, "cost": 0}
        """
    }

    private static func bucket(_ id: String) -> String {
        """
        {"bucketId": "\(id)", "bucketKind": "day", "startMs": 1700000000000, "endMs": 1700086400000,
         "itemCount": 1, "managedStoppedCount": 1, "importableLocalCount": 0}
        """
    }

    // A row with a field of the wrong type, one without its id, and a value that is not a row at all.
    private static let badSessions = [
        #"{"id": "s-bad", "workspaceId": "w1", "status": "stopped", "createdAt": "yesterday"}"#,
        #"{"workspaceId": "w1"}"#,
        "42",
    ]

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func sessionListsSkipRowsTheyCannotDecode() throws {
        let recent = try Self.decode(
            APIClient.WorkspaceSessionSummariesResponse.self,
            #"{"sessions": [\#(Self.session("s-1")), \#(Self.badSessions.joined(separator: ",")), \#(Self.session("s-2"))]}"#
        )
        #expect(recent.sessionSummaries.map(\.id) == ["s-1", "s-2"])

        let collection = try Self.decode(
            APIClient.WorkspaceSessionCollectionResponse.self,
            """
            {"workspaceId": "w1", "serverNow": 1700002000000,
             "active": [\(Self.badSessions[0]), \(Self.session("s-a", status: "ready"))],
             "stopped": [\(Self.session("s-b")), \(Self.badSessions[2])]}
            """
        )
        #expect(collection.sessionSummaries.map(\.id) == ["s-a", "s-b"])

        let buckets = try Self.decode(
            APIClient.WorkspaceSessionBucketsResponse.self,
            """
            {"workspaceId": "w1", "status": "stopped", "beforeMs": 1700000000000, "serverNow": 1700002000000,
             "buckets": [\(Self.bucket("day-1")), {"bucketId": "day-x", "bucketKind": "week"}, \(Self.bucket("day-2"))]}
            """
        )
        #expect(buckets.buckets.map(\.id) == ["day-1", "day-2"])
    }

    @Test func aListWithOnlyBadRowsIsEmpty() throws {
        let bad = Self.badSessions.joined(separator: ",")
        let recent = try Self.decode(APIClient.WorkspaceSessionSummariesResponse.self, #"{"sessions": [\#(bad)]}"#)
        #expect(recent.sessionSummaries.isEmpty)

        let collection = try Self.decode(
            APIClient.WorkspaceSessionCollectionResponse.self,
            #"{"workspaceId": "w1", "serverNow": 1, "active": [\#(bad)], "stopped": [\#(bad)]}"#
        )
        #expect(collection.sessionSummaries.isEmpty)
        #expect(collection.importableSessions.isEmpty)

        let buckets = try Self.decode(
            APIClient.WorkspaceSessionBucketsResponse.self,
            #"{"workspaceId": "w1", "status": "stopped", "beforeMs": 1, "serverNow": 1, "buckets": [{"bucketId": 7}, null]}"#
        )
        #expect(buckets.buckets.isEmpty)
    }

    @Test(arguments: [
        #"{"sessions": {"id": "s-1"}}"#,
        #"{"sessions": null}"#,
        #"{}"#,
        #"[]"#,
    ])
    func aMalformedRecentEnvelopeStillFails(_ json: String) {
        #expect(throws: DecodingError.self) {
            try Self.decode(APIClient.WorkspaceSessionSummariesResponse.self, json)
        }
    }

    @Test(arguments: [
        #"{"serverNow": 1, "active": []}"#,
        #"{"workspaceId": "w1", "serverNow": 1, "active": "none"}"#,
    ])
    func aMalformedCollectionEnvelopeStillFails(_ json: String) {
        #expect(throws: DecodingError.self) {
            try Self.decode(APIClient.WorkspaceSessionCollectionResponse.self, json)
        }
    }

    @Test(arguments: [
        #"{"workspaceId": "w1", "status": "stopped", "beforeMs": 1, "serverNow": 1}"#,
        #"{"workspaceId": "w1", "status": "stopped", "beforeMs": 1, "serverNow": 1, "buckets": {}}"#,
        #"{"workspaceId": "w1", "status": "stopped", "serverNow": 1, "buckets": []}"#,
    ])
    func aMalformedBucketsEnvelopeStillFails(_ json: String) {
        #expect(throws: DecodingError.self) {
            try Self.decode(APIClient.WorkspaceSessionBucketsResponse.self, json)
        }
    }
}
