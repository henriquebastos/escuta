import Foundation
import Testing
@testable import App

@Suite("Closed stdout", .serialized)
struct ClosedStdoutTests {
    /// A reader that closed the pipe gets nothing more, and the reporter still finishes.
    /// SIGPIPE keeps its default action meanwhile, as in Escuta, so a write that raised it
    /// would end the test process.
    @Test func aClosedReaderEndsTheWritesWithoutSIGPIPE() throws {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        close(fds[0])
        defer { close(fds[1]) }
        let previous = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, previous) }

        let reporter = EventReporter(output: FileDescriptorEventOutput(descriptor: fds[1]), gates: .none, holdsUntilSession: false, stderr: { _ in })
        for index in 0..<10 { reporter.report(Event(type: .segment, fields: ["i": .int(index)])) }
        reporter.report(Event(type: .end))
        #expect(reporter.finish(timeout: .seconds(5)))
    }
}
