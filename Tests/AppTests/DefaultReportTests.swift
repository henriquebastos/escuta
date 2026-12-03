import Foundation
import Testing
@testable import App

/// Collects every event reported to the run's reporter while `body` runs. Other tests
/// may report at the same time, so a check looks for its own event.
func collectingRunEvents(_ body: () async throws -> Void) async rethrows -> [Event] {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var events: [Event] = []
    }
    let box = Box()
    let previous = Events.current
    Events.current = EventReporter(output: nil, gates: .none, holdsUntilSession: false, stderr: { _ in }) { event in
        box.lock.withLock { box.events.append(event) }
    }
    defer { Events.current = previous }
    try await body()
    return box.lock.withLock { box.events }
}

@Suite("Default reports", .serialized)
struct DefaultReportTests {
    @Test func aHalfSampleAtTheEndOfStdinIsAWarning() async throws {
        let (r, w) = makePipe()
        defer { close(r) }
        writeAll(w, [0x01, 0x00, 0x7f])
        close(w)
        let events = try await collectingRunEvents {
            let source = try RawPCMSource(fileDescriptor: r, chunkFrames: 100)
            while try await source.nextBuffer() != nil {}
        }
        let warning = try #require(events.first { $0.type == .warning && $0.fields["code"] == "stdin-partial-sample" })
        #expect(warning.channel == .file)
        #expect(warning.text == "stdin ended inside a sample, so its last byte was dropped. --input - takes 16-bit samples.")
        #expect(warning.fields["hint"] != nil)
    }

    @Test func aSkippedSummaryPartIsAWarning() async throws {
        let events = await collectingRunEvents {
            let summarizer = Summarizer(updateIntervalSeconds: 60, maxChunkAttempts: 1, responder: { prompt in
                if prompt.contains("The following is part") { throw AppError.summarizationFailed(reason: "guardrail") }
                return "# Summary"
            })
            for i in 1...25 {
                await summarizer.append(Summarizer.TranscriptLine(timestamp: "10:00:00", channel: "mic", text: "Line \(i)"))
            }
            _ = try? await summarizer.finalize()
        }
        #expect(events.contains { $0.type == .warning && $0.fields["code"] == "summary-chunk-failed" })
    }
}
