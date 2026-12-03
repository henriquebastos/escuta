import Foundation
import Testing
@testable import App

@Suite("ESCUTA_TAP_EXCLUDE_PIDS")
struct TapExcludeTests {
    @Test func unsetMeansNoExclusion() {
        #expect(parseTapExcludedPIDs(nil) == [])
        #expect(parseTapExcludedPIDs("") == [])
    }

    @Test func parsesCommaSeparatedPIDsAndDropsJunk() {
        #expect(parseTapExcludedPIDs("123, 456,abc,,0,-4") == [123, 456])
    }
}

@Suite("Names of the environment variables")
struct EnvironmentNameTests {
    @Test func tapExcludeReadsItsEscutaName() {
        let expected: [pid_t] = [123, 456]
        let empty: [pid_t] = []
        #expect(tapExcludedPIDs(environment: ["ESCUTA_TAP_EXCLUDE_PIDS": "123,456"]) == expected)
        #expect(tapExcludedPIDs(environment: ["VO_TAP_EXCLUDE_PIDS": "123,456"]) == empty)
    }

    @Test(arguments: [
        ("ESCUTA_TRACE", TraceGates(trace: true)),
        ("ESCUTA_TRACE_VAD", TraceGates(vad: true)),
        ("ESCUTA_TRACE_LEVEL", TraceGates(level: true)),
        ("ESCUTA_TRACE_REALTIME", TraceGates(realtime: true)),
    ])
    func eachTraceVariableOpensItsGate(name: String, gates: TraceGates) {
        let read = TraceGates(environment: [name: "1"])
        #expect(read == gates)
    }

    @Test func theOldVOConfigIsIgnored() {
        let expected: String = "/Users/someone/.config/escuta/config.json"
        let path = engineConfigFilePath(environment: ["VO_CONFIG": "/y/vo.json"], homeDirectory: "/Users/someone")
        #expect(path == expected)
    }

    @Test func theOldVONamesOpenNoGate() {
        let old: [String: String] = ["VO_TRACE": "1", "VO_TRACE_VAD": "1", "VO_TRACE_LEVEL": "1", "VO_TRACE_REALTIME": "1"]
        let read = TraceGates(environment: old)
        #expect(read == TraceGates.none)
    }
}
