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
