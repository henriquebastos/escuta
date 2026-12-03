import ArgumentParser
import Foundation
import Testing
@testable import App

@Suite("CLI summary options")
struct SummaryOptionsTests {
    @Test func summaryFlagWithoutValue() throws {
        let cli = try CLI.parse(["--summary"])
        #expect(cli.summary == "")
    }

    @Test func summaryOptionWithValue() throws {
        let cli = try CLI.parse(["--summary", "min.md"])
        #expect(cli.summary == "min.md")
    }

    @Test func summaryOptionWithEqualSign() throws {
        let cli = try CLI.parse(["--summary=min.md"])
        #expect(cli.summary == "min.md")
    }

    @Test func summaryWithoutValueFollowedByAnotherFlag() throws {
        let cli = try CLI.parse(["--summary", "--json"])
        #expect(cli.summary == "")
        #expect(cli.json == true)
    }

    @Test func summaryNotSpecified() throws {
        let cli = try CLI.parse([])
        #expect(cli.summary == nil)
    }
}
