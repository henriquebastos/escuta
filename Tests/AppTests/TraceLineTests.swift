import Foundation
import Testing
@testable import App

/// The bench scripts and vo-dictate parse these lines, so each one is pinned byte for
/// byte as main writes it.
@Suite("Trace lines")
struct TraceLineTests {
    private let all = TraceGates(trace: true, vad: true, level: true, realtime: true)

    private func lines(_ event: Event, gates: TraceGates) -> [String] {
        event.stderr.compactMap { $0.rendered(gates: gates) }
    }

    @Test func prepared() {
        let event = Event.prepared(engine: "parakeet", seconds: 0.2345)
        #expect(lines(event, gates: all) == ["escuta trace: engine=parakeet prepare=0.234"])
        #expect(lines(event, gates: .none).isEmpty)
        #expect(event.fields["seconds"] == .seconds(0.2345))
    }

    @Test func engineReady() {
        let event = Event.engineReady(engine: "external:engine-rs", channel: .file, seconds: 1.5)
        #expect(lines(event, gates: all) == ["escuta trace: engine=external:engine-rs channel=file ready=1.500"])
        #expect(lines(event, gates: .none).isEmpty)
        #expect(event.type == .trace)
        #expect(event.fields["name"] == "engine-ready")
        #expect(event.channel == .file)
    }

    @Test func drainLineOfEnd() {
        let drained = Event.end(.interrupted, drained: true, drainSeconds: 0.1384)
        #expect(lines(drained, gates: all) == ["escuta trace: drain=0.138 complete=true"])
        #expect(lines(drained, gates: .none).isEmpty)
        let timedOut = Event.end(.interrupted, drained: false, drainSeconds: 3)
        #expect(lines(timedOut, gates: all) == ["escuta trace: drain=3.000 complete=false"])
        // A second interrupt has no drain time, so no drain line.
        #expect(lines(Event.end(.interrupted, drained: false), gates: all).isEmpty)
        #expect(lines(Event.end(.inputEnded, drained: true), gates: all).isEmpty)
    }

    @Test func latency() {
        let event = Event.latency(engine: "parakeet", channel: .file, end: 2.5, latency: 0.3456, eof: false, text: "Hi \"there\"")
        #expect(lines(event, gates: all) == [#"escuta trace: engine=parakeet channel=file realtime end=2.500 latency=0.346 eof=false text="Hi \"there\"""#])
        #expect(lines(event, gates: TraceGates(trace: true, vad: true, level: true, realtime: false)).isEmpty)
        let atEOF = Event.latency(engine: "apple", channel: .file, end: 9, latency: 1, eof: true, text: "")
        #expect(lines(atEOF, gates: all) == [#"escuta trace: engine=apple channel=file realtime end=9.000 latency=1.000 eof=true text="""#])
    }
}
