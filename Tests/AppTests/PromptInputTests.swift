import Darwin
import Foundation
import Testing
@testable import App

/// Serialized because a temp transcript's name holds only the second and the pid, so
/// two tests that open one at once share the file.
@Suite("Transcript prompts with --input -", .serialized)
struct PromptInputTests {
    /// A prompt read takes one line and leaves the bytes after it, so it never eats
    /// input that belongs to someone else.
    @Test func readsOneLineFromADescriptor() throws {
        let (r, w) = makePipe()
        defer { close(r) }
        writeAll(w, Array("first\nsecond".utf8))
        close(w)
        let prompt = PromptInput(fileDescriptor: r)
        #expect(prompt.readLine() == "first")
        #expect(pendingBytes(r) == 6)
        #expect(prompt.readLine() == "second")
        #expect(prompt.readLine() == nil)
        #expect(!prompt.isTerminal)
    }

    @Test func savePolicy() {
        func policy(tty: Bool = true, summary: Bool = false, canPrompt: Bool, stdin: Bool) -> TranscriptSavePolicy {
            transcriptSavePolicy(isTTY: tty, isSummaryView: summary, canPrompt: canPrompt, stdinCarriesAudio: stdin)
        }
        #expect(policy(canPrompt: true, stdin: false) == .ask)
        #expect(policy(canPrompt: true, stdin: true) == .ask)
        #expect(policy(canPrompt: false, stdin: false) == .none)
        #expect(policy(canPrompt: false, stdin: true) == .keep)
        #expect(policy(tty: false, canPrompt: true, stdin: true) == .none)
        #expect(policy(summary: true, canPrompt: true, stdin: true) == .none)
    }

    /// With no terminal to ask, `--input -` keeps the temp transcript and names it.
    @Test func keepsTheTranscriptWhenNobodyCanBeAsked() throws {
        let log = try SessionLog.open(explicitPath: nil)
        defer { log.discard() }
        log.append("{}")
        let status = resolveSessionLog(sessionLog: log, canPrompt: false, prompt: .unavailable, keepUnasked: true)
        #expect(FileManager.default.fileExists(atPath: log.path))
        #expect(log.preservedForRecovery)
        #expect(status?.contains(log.path) == true)
    }

    /// Without `keepUnasked` the unasked temp transcript is still discarded.
    @Test func discardsTheTranscriptOtherwise() throws {
        let log = try SessionLog.open(explicitPath: nil)
        log.append("{}")
        let status = resolveSessionLog(sessionLog: log, canPrompt: false, prompt: .unavailable)
        #expect(status == nil)
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    /// When the run ends before the save prompt (an error), the `.keep` policy keeps
    /// the temp transcript and names it.
    @Test func keepsTheTranscriptOfAFailedRun() throws {
        let log = try SessionLog.open(explicitPath: nil)
        defer { log.discard() }
        log.append("{}")
        let status = releaseUnresolvedSessionLog(log, keep: true)
        #expect(FileManager.default.fileExists(atPath: log.path))
        #expect(log.preservedForRecovery)
        #expect(status?.contains(log.path) == true)
    }

    /// Without `keep`, the unresolved temp transcript of a failed run is discarded, as
    /// before, and an empty one is discarded with `keep` too.
    @Test func discardsTheTranscriptOfAFailedRunOtherwise() throws {
        let log = try SessionLog.open(explicitPath: nil)
        log.append("{}")
        #expect(releaseUnresolvedSessionLog(log, keep: false) == nil)
        #expect(!FileManager.default.fileExists(atPath: log.path))

        let empty = try SessionLog.open(explicitPath: nil)
        #expect(releaseUnresolvedSessionLog(empty, keep: true) == nil)
        #expect(!FileManager.default.fileExists(atPath: empty.path))
    }

    /// The save prompt reads its answer from the prompt input it is given (the
    /// terminal with `--input -`), not from stdin.
    @Test func saveAnswerComesFromThePromptInput() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("escuta-prompt-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("kept.jsonl").path

        let log = try SessionLog.open(explicitPath: nil)
        defer { log.discard() }
        log.append("{\"seq\":0}")
        let answers = Notices()
        let prompt = PromptInput(isTerminal: true, readLine: {
            answers.append("asked")
            return target
        })
        let status = resolveSessionLog(sessionLog: log, canPrompt: true, prompt: prompt)
        #expect(answers.all == ["asked"])
        #expect(status == "Saved transcript: \(target)")
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "{\"seq\":0}\n")
    }
}

@Suite("Overwrite question")
struct OverwriteQuestionTests {
    @Test func jsonlModeAsksOnStderr() {
        #expect(PromptQuestionOutput.forOverwrite(canPrompt: false, isTTY: true) == nil)
        #expect(PromptQuestionOutput.forOverwrite(canPrompt: false, isTTY: false) == nil)
        guard case .standardOutput = PromptQuestionOutput.forOverwrite(canPrompt: true, isTTY: true) else {
            Issue.record("the TTY view asks on stdout")
            return
        }
        guard case .standardError = PromptQuestionOutput.forOverwrite(canPrompt: true, isTTY: false) else {
            Issue.record("JSONL mode asks on stderr")
            return
        }
    }

    @Test(arguments: ["n", "y"])
    func anExistingTranscriptIsOverwrittenOnlyOnYes(_ answer: String) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("escuta-overwrite-\(UUID().uuidString).jsonl").path
        try "old\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        final class Asked: @unchecked Sendable { var questions: [String] = [] }
        let asked = Asked()
        let prompt = PromptInput(isTerminal: true, readLine: { answer })
        if answer == "n" {
            #expect(throws: SessionLogError.self) {
                try SessionLog.open(explicitPath: path, prompt: prompt, question: .custom { asked.questions.append($0) })
            }
            #expect(try String(contentsOfFile: path, encoding: .utf8) == "old\n")
        } else {
            let log = try SessionLog.open(explicitPath: path, prompt: prompt, question: .custom { asked.questions.append($0) })
            log.close()
            #expect(try String(contentsOfFile: path, encoding: .utf8) == "")
        }
        #expect(asked.questions == ["\(path) already exists. Overwrite? [y/N]: "])
    }
}

@Suite("Names of the files and devices a run makes")
struct RunArtifactNameTests {
    @Test func theTempTranscriptAndItsSuggestionAreNamedEscuta() throws {
        let log = try SessionLog.open(explicitPath: nil)
        defer { log.discard() }
        let name = (log.path as NSString).lastPathComponent
        #expect(name.hasPrefix("escuta-"))
        #expect(name.hasSuffix(".jsonl"))
        #expect(log.suggestedPath.hasPrefix("./escuta-"))
    }

    @Test func theAggregateDevicesAreNamedEscuta() {
        let system: String = "escuta-system-tap"
        let app: String = "escuta-app-tap"
        #expect(aggregateDeviceName(appTap: false) == system)
        #expect(aggregateDeviceName(appTap: true) == app)
    }
}
