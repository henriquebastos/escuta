import Testing
@testable import App

@Suite("detectRenderMode")
struct RenderModeTests {
    @Test func jsonForcedAlwaysSelectsJSONL() {
        #expect(detectRenderMode(jsonForced: true) == .jsonl)
    }
}
