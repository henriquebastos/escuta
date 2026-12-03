import Foundation
import Testing
@testable import App

/// Events a component reports, kept in order.
final class EventList: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [Event] = []
    var report: @Sendable (Event) -> Void { { event in self.lock.withLock { self.kept.append(event) } } }
    var all: [Event] { lock.withLock { kept } }
}

private struct Missing: Dependency {
    let name: String
    func check() async throws -> Bool { false }
    func fetch() async throws {}
}

private struct Present: Dependency {
    let name: String
    func check() async throws -> Bool { true }
}

private struct OpenFailure: Error {}

private final class Attempts: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

@Suite("Lifecycle events")
struct LifecycleEventTests {
    @Test func aDownloadReportsItsStartAndEnd() async throws {
        let events = EventList()
        try await resolveDependencies([Missing(name: "a"), Present(name: "b"), Missing(name: "c")], notify: events.report)
        #expect(events.all.map(\.type) == [.download, .download])
        #expect(events.all[0].fields["state"] == "start")
        #expect(events.all[0].fields["dependencies"] == .array(["a", "c"]))
        #expect(events.all[0].stderr == [.notice(.info, "Downloading a and c… (first run only)", code: "download")])
        #expect(events.all[1].fields["state"] == "end")
        #expect(events.all[1].fields["seconds"] != nil)
        #expect(events.all[1].stderr.isEmpty)
    }

    @Test func nothingToDownloadReportsNothing() async throws {
        let events = EventList()
        try await resolveDependencies([Present(name: "b")], notify: events.report)
        #expect(events.all.isEmpty)
    }

    @Test func aReopenReportsEachAttemptAndOneRetryNotice() async {
        let events = EventList()
        let attempts = Attempts()
        let stream = await reopenCapture(
            channel: .mic, change: .device, events: events.report, maxAttempts: 5, backoff: { _ in .zero }
        ) {
            if attempts.next() < 3 { throw OpenFailure() }
            return AsyncStream { $0.finish() }
        }
        #expect(stream != nil)
        let records = events.all
        #expect(records.map { $0.fields["state"] } == ["reopening", "reopening", "reopening", "opened"])
        #expect(records.map { $0.fields["attempt"] } == [.int(1), .int(2), .int(3), .int(3)])
        #expect(records.allSatisfy { $0.type == .capture && $0.channel == .mic && $0.fields["change"] == "device" })
        // One warning per outage, at the second attempt, and the notice that it is back.
        #expect(records.flatMap(\.stderr) == [
            .notice(.warning, "The microphone input device changed but the new default could not be opened yet. Retrying…", code: "capture-reopening"),
            .notice(.info, "The microphone input device is back. Following the new default.", code: "capture-reopened"),
        ])
    }

    @Test func aReopenThatNeverSucceedsIsLost() async {
        let events = EventList()
        let stream = await reopenCapture(
            channel: .speaker, change: .speakerApps, events: events.report, maxAttempts: 2, backoff: { _ in .zero }
        ) { throw OpenFailure() }
        #expect(stream == nil)
        let lost = events.all.last
        #expect(lost?.fields["state"] == "lost")
        #expect(lost?.fields["change"] == "speaker-app")
        #expect(lost?.fields["reason"] != nil && lost?.fields["reason"] != .null)
        #expect(lost?.stderr.first.map { if case .notice(.warning, _, "capture-lost") = $0 { true } else { false } } == true)
    }
}

@Suite("Trace events")
struct TraceEventTests {
    @Test func aLevelWindowIsALevelRecordWithItsTraceLine() {
        let events = EventList()
        let analyzer = LevelTraceAnalyzer(engine: "parakeet", channel: .mic, write: events.report)
        analyzer.analyze(InputWindow(start: 1.024, samples: [0.3, 0.4]))
        let level = events.all.first
        #expect(level?.type == .level)
        #expect(level?.channel == .mic)
        #expect(level?.fields == ["start": .seconds(1.024), "rms": .number(Double(windowRMS([0.3, 0.4])), places: 5)])
        #expect(level?.stderr == [.trace(.level, "escuta trace level: engine=parakeet channel=mic start=1.024 rms=0.35355")])
        #expect(level.map { $0.jsonLine.contains("\"rms\":0.35355") } == true)
    }

    @Test func aScoredWindowIsAVADRecordWithItsTraceLine() {
        let events = EventList()
        let analyzer = VADTraceAnalyzer(engine: "parakeet", channel: .speaker, report: events.report)
        analyzer.analyze(AnalyzedWindow(start: 0.032, samples: [0.3, 0.4], speechProbability: 0.97))
        let vad = events.all.first
        #expect(vad?.type == .vad)
        #expect(vad?.channel == .speaker)
        #expect(vad?.fields["p"] == .number(0.97, places: 3))
        #expect(vad?.stderr == [.trace(.vad, "escuta trace vad: engine=parakeet channel=speaker start=0.032 p=0.970 rms=0.35355")])
    }

    @Test func anUtteranceTraceIsAnUtteranceRecordWithItsTraceLine() {
        let utterance = Utterance(samples: [], startSample: 1600, endSample: 16000, decidedAtSample: 24000, cut: .silence, sampleRate: 16000)
        let trace = UtteranceTrace(utterance: utterance, speechEnd: 0.9, recognizeSeconds: 0.2, text: "")
        let event = trace.event(engine: "parakeet", channel: .file)
        #expect(event.type == .utterance)
        #expect(event.fields["cut"] == "silence")
        #expect(event.fields["text"] == "")
        #expect(event.fields["est_live"] == .seconds(trace.estimatedLiveLatency))
        #expect(event.stderr == [.trace(.trace, trace.line(engine: "parakeet", channel: .file))])
    }
}
