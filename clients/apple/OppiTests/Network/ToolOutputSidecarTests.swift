import Foundation
import Testing
@testable import Oppi

@Suite("Tool-output sidecar complete text")
struct ToolOutputSidecarTests {
    @Test func loadCompleteTextJoinsMultipleUTF8WindowsInOrder() async throws {
        let first = "héllo "
        let middle = "世界\n"
        let tail = "done!"
        let firstEnd = first.utf8.count
        let middleEnd = firstEnd + middle.utf8.count
        let total = middleEnd + tail.utf8.count

        let requestedOffsets = OffsetRecorder()
        let source = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: first, endByteOffset: firstEnd, totalBytes: total)
            },
            loadNext: { offset in
                await requestedOffsets.record(offset)
                if offset == firstEnd {
                    return ToolOutputSidecarWindow(text: middle, endByteOffset: middleEnd, totalBytes: total)
                }
                if offset == middleEnd {
                    return ToolOutputSidecarWindow(text: tail, endByteOffset: total, totalBytes: total)
                }
                return nil
            }
        )

        let complete = try await source.loadCompleteText()
        #expect(complete == first + middle + tail)
        #expect(await requestedOffsets.values == [firstEnd, middleEnd])
    }

    @Test func loadCompleteTextReturnsSingleWindowWithoutCallingLoadNext() async throws {
        let text = "single window"
        let requestedOffsets = OffsetRecorder()
        let source = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: text, endByteOffset: text.utf8.count, totalBytes: text.utf8.count)
            },
            loadNext: { offset in
                await requestedOffsets.record(offset)
                return nil
            }
        )

        let complete = try await source.loadCompleteText()
        #expect(complete == text)
        #expect(await requestedOffsets.values.isEmpty)
    }

    @Test func loadCompleteTextReturnsNilWhenFirstOrNextWindowIsMissing() async throws {
        let unavailable = ToolOutputSidecarWindowSource(
            loadFirst: { nil },
            loadNext: { _ in nil }
        )
        #expect(try await unavailable.loadCompleteText() == nil)

        let gap = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
            },
            loadNext: { _ in nil }
        )
        #expect(try await gap.loadCompleteText() == nil)
    }

    @Test func loadCompleteTextReturnsNilWhenTotalChangesMidRead() async throws {
        let source = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
            },
            loadNext: { _ in
                ToolOutputSidecarWindow(text: "tail", endByteOffset: 8, totalBytes: 12)
            }
        )

        #expect(try await source.loadCompleteText() == nil)
    }

    @Test(arguments: [4, 2])
    func loadCompleteTextReturnsNilOnNonAdvancingWindow(nextOffset: Int) async throws {
        let source = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
            },
            loadNext: { _ in
                ToolOutputSidecarWindow(text: "tail", endByteOffset: nextOffset, totalBytes: 8)
            }
        )

        #expect(try await source.loadCompleteText() == nil)
    }

    @Test func loadCompleteTextReturnsNilOnByteCountMismatchOrOvershootingOffset() async throws {
        let shortText = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
            },
            loadNext: { _ in
                ToolOutputSidecarWindow(text: "tl", endByteOffset: 8, totalBytes: 8)
            }
        )
        #expect(try await shortText.loadCompleteText() == nil)

        let overshootingOffset = ToolOutputSidecarWindowSource(
            loadFirst: {
                ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
            },
            loadNext: { _ in
                ToolOutputSidecarWindow(text: "tail", endByteOffset: 9, totalBytes: 8)
            }
        )
        #expect(try await overshootingOffset.loadCompleteText() == nil)
    }

    @Test func loadCompleteTextReturnsNilWhenCancelled() async throws {
        let cancelledBeforeStart = Task<String?, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            let source = ToolOutputSidecarWindowSource(
                loadFirst: {
                    Issue.record("loadFirst must not run after cancellation")
                    return ToolOutputSidecarWindow(text: "a", endByteOffset: 1, totalBytes: 1)
                },
                loadNext: { _ in nil }
            )
            return try await source.loadCompleteText()
        }
        #expect(try await cancelledBeforeStart.value == nil)

        let cancelledMidRead = Task<String?, Error> {
            let source = ToolOutputSidecarWindowSource(
                loadFirst: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return ToolOutputSidecarWindow(text: "head", endByteOffset: 4, totalBytes: 8)
                },
                loadNext: { _ in
                    Issue.record("loadNext must not run after cancellation")
                    return ToolOutputSidecarWindow(text: "tail", endByteOffset: 8, totalBytes: 8)
                }
            )
            return try await source.loadCompleteText()
        }
        #expect(try await cancelledMidRead.value == nil)
    }
}

private actor OffsetRecorder {
    private(set) var values: [Int] = []

    func record(_ offset: Int) {
        values.append(offset)
    }
}
