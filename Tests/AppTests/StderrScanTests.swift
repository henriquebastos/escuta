import Foundation
import Testing
@testable import App

private let sourcesDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/App")

/// Each Swift source of Escuta, without its comment lines.
private func sources() throws -> [(name: String, lines: [String])] {
    let names = try FileManager.default.contentsOfDirectory(atPath: sourcesDirectory.path)
        .filter { $0.hasSuffix(".swift") }
        .sorted()
    return try names.map { name in
        let text = try String(contentsOf: sourcesDirectory.appendingPathComponent(name), encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        return (name, lines)
    }
}

@Suite("No report goes only to stderr")
struct StderrScanTests {
    /// Only the reporter writes stderr. The device picker and the transcript question
    /// are for humans only, and the re-exec launcher's lost-child notice comes while the
    /// child owns stdout (docs/componentization.md, 7.2.7).
    static let allowed: [String: Int] = [
        // writeStandardError, its write, and the reporter's default stderr.
        "Events.swift": 3,
        "DeviceSelection.swift": 1,
        "SessionLog.swift": 1,
        "Responsibility.swift": 1,
    ]

    @Test func onlyTheReporterWritesStderr() throws {
        let writers = [
            "FileHandle.standardError", "fputs(", "write(STDERR_FILENO", "write(2,", "writeStandardError",
            "emitProgress(", "emitTrace(",
        ]
        var found: [String: Int] = [:]
        for (name, lines) in try sources() {
            for line in lines where writers.contains(where: { line.contains($0) }) {
                found[name, default: 0] += 1
            }
        }
        #expect(found == Self.allowed)
    }

    /// A message never carries the prefix itself, because the reporter adds it and
    /// `toolName` is the one place that names the tool.
    @Test func noLiteralStartsWithThePrefix() throws {
        var found: [String] = []
        for (name, lines) in try sources() {
            for line in lines where line.contains("\"escuta: ") {
                found.append("\(name): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(found.isEmpty, "\(found)")
    }

    /// Every code a source names is in the code tables of the contract.
    @Test func everyCodeInTheSourcesIsDocumented() throws {
        let documented = try documentedEventCodes()
        let patterns = [
            #"\.warning\(\s*"([a-z0-9-]+)""#,
            #"code: "([a-z0-9-]+)""#,
            #"\[([a-z0-9-]+)\]\\n""#,
        ].map { try! NSRegularExpression(pattern: $0) }
        var codes: Set<String> = []
        for (_, lines) in try sources() {
            for line in lines {
                let range = NSRange(line.startIndex..., in: line)
                for pattern in patterns {
                    for match in pattern.matches(in: line, range: range) {
                        codes.insert(String(line[Range(match.range(at: 1), in: line)!]))
                    }
                }
            }
        }
        // The multi-line warnings name their code on the next line.
        for (_, lines) in try sources() {
            for (index, line) in lines.enumerated() where line.hasSuffix(".warning(") && index + 1 < lines.count {
                let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("\""), let end = next.dropFirst().firstIndex(of: "\"") {
                    codes.insert(String(next[next.index(after: next.startIndex)..<end]))
                }
            }
        }
        #expect(codes.count > 30)
        #expect(codes.subtracting(documented).isEmpty, "undocumented: \(codes.subtracting(documented).sorted())")
    }
}
