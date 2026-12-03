import ArgumentParser
import Foundation
import Testing
@testable import App

private struct Underlying: LocalizedError {
    var errorDescription: String? { "disk on fire" }
}

/// One value of every `AppError` case.
private let everyAppError: [AppError] = [
    .noCompatibleAudioFormat,
    .unsupportedSpeechLocale(Locale(identifier: "en-XX"), supported: ["en-US", "en-GB"]),
    .translationModelNotInstalled(source: Locale(identifier: "en-US"), target: Locale(identifier: "ja-JP")),
    .unsupportedTranslationPair(source: Locale(identifier: "en-US"), target: Locale(identifier: "xx")),
    .inputFileOpenFailed(url: URL(fileURLWithPath: "/tmp/a.wav"), underlying: Underlying()),
    .inputFileReadFailed(url: URL(fileURLWithPath: "/tmp/a.wav"), underlying: Underlying()),
    .standardInputReadFailed(underlying: Underlying()),
    .standardInputSetupFailed(underlying: Underlying()),
    .audioDeviceNotReady(channel: .mic, format: "0 ch, 0 Hz"),
    .audioTapInstallFailed(channel: .speaker, underlying: Underlying()),
    .foundationModelNotAvailable(reason: "off"),
    .summarizationFailed(reason: "busy"),
    .invalidConfigFile(path: "/c.json", reason: "bad"),
    .externalEngineNotFound(command: "eng", searchedPATH: true),
    .externalEngineNotExecutable(path: "/eng"),
    .externalEngineStartFailed(path: "/eng", reason: "no"),
    .externalEngineFailed(engine: "external:eng", channel: .file, reason: "exited with status 3", stderrTail: ["a", "b"]),
    .dependencyUnreachable(name: "Silero VAD", underlying: URLError(.notConnectedToInternet)),
    .dependencyUnavailable(name: "Silero VAD", reason: "checksum"),
    .textFilterNotFound(command: "f", searchedPATH: false),
    .textFilterNotExecutable(path: "/f"),
    .textFilterFailed(filter: "f", reason: "exited with status 1", stderrTail: []),
    .audioRecordingFailed(path: "/r/mic.wav", reason: "exists"),
]

/// The codes in the code tables of the event contract.
func documentedEventCodes() throws -> Set<String> {
    let docs = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/componentization.md")
    let text = try String(contentsOf: docs, encoding: .utf8)
    let section = try #require(text.range(of: "##### Codes"))
    let rest = text[section.upperBound...]
    let end = rest.range(of: "\n#")?.lowerBound ?? rest.endIndex
    var codes: Set<String> = []
    for line in rest[..<end].split(separator: "\n") where line.hasPrefix("| `") {
        let code = line.dropFirst(3).prefix { $0 != "`" }
        codes.insert(String(code))
    }
    return codes
}

@Suite("Error reports")
struct ErrorReportTests {
    @Test func everyAppErrorHasAStableDocumentedCode() throws {
        let documented = try documentedEventCodes()
        let codes = everyAppError.map(\.errorReport.code)
        #expect(Set(codes).count == codes.count)
        for code in codes { #expect(documented.contains(code), "\(code) is not in the code table") }
    }

    @Test func theAdviceMovesToTheHint() {
        let report = AppError.translationModelNotInstalled(source: Locale(identifier: "en-US"), target: Locale(identifier: "ja-JP")).errorReport
        #expect(report.message == "Translation model for en-US → ja-JP is not installed.")
        #expect(report.hint?.contains("System Settings > General > Language & Region > Translation Languages") == true)
        let locale = AppError.unsupportedSpeechLocale(Locale(identifier: "en-XX"), supported: ["en-US", "en-GB", "ja-JP"]).errorReport
        #expect(locale.hint == "Try one of these regional variants: en-GB, en-US.")
    }

    @Test func aChildFailureCarriesItsStderrLines() throws {
        let event = Event.failure(AppError.externalEngineFailed(engine: "external:eng", channel: .mic, reason: "exited with status 3", stderrTail: ["boom", "bang"]))
        let record = try #require(JSONSerialization.jsonObject(with: Data(event.jsonLine.utf8)) as? [String: Any])
        #expect(record["type"] as? String == "error")
        #expect(record["code"] as? String == "external-engine-failed")
        #expect(record["message"] as? String == "Engine external:eng on the mic channel exited with status 3.")
        #expect(record["stderr"] as? [String] == ["boom", "bang"])
        #expect(event.stderr.first?.rendered(gates: .none) == "escuta: error: Engine external:eng on the mic channel exited with status 3. Its last stderr lines are in the stderr field and on stderr. [external-engine-failed]")
    }

    @Test func otherErrorsGetTheirOwnCodes() throws {
        let documented = try documentedEventCodes()
        let validation = errorReport(for: ValidationError("--no-mic has no meaning with --input."))
        #expect(validation == ErrorReport(code: "invalid-arguments", message: "--no-mic has no meaning with --input.", hint: "Run escuta --help."))
        let other = errorReport(for: Underlying())
        #expect(other.code == "unexpected-error")
        #expect(other.message == "disk on fire")
        for code in [validation.code, other.code, errorReport(for: CoreAudioError(code: -1, op: "x")).code,
                     SessionLogError.overwriteDeclined(path: "/t").errorReport.code,
                     SessionLogError.createFailed(path: "/t").errorReport.code,
                     SessionLogError.destinationIsDirectory(path: "/t").errorReport.code] {
            #expect(documented.contains(code), "\(code) is not in the code table")
        }
    }
}
